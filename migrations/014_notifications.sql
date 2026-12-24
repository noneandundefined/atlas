BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=14) AS installed \gset
\if :installed
\else

DROP INDEX notice_day;
ALTER TABLE schedule_settings DROP COLUMN daily_limit;
UPDATE schedules SET resume_at=now() WHERE enabled AND held_at IS NOT NULL;

ALTER TABLE schedules DROP CONSTRAINT schedules_purpose_check,
    ADD CHECK (purpose IN ('reminder','goal','digest','automation','report')),
    ADD COLUMN weekday smallint CHECK (weekday IS NULL OR (weekday BETWEEN 1 AND 7 AND purpose='report'));

-- Align new daily candidates in local calendar time, including zone changes.
CREATE FUNCTION weekly_date() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    local_day date := (NEW.next_at AT TIME ZONE NEW.zone)::date;
    days integer := (NEW.weekday-extract(isodow FROM local_day)::integer+7)%7;
BEGIN
    IF days>0 AND (OLD.weekday IS NULL OR NEW.zone<>OLD.zone OR
        (NEW.next_at AT TIME ZONE NEW.zone)::time=NEW.local_time) THEN
        NEW.next_at := (local_day+days+NEW.local_time) AT TIME ZONE NEW.zone;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER align_weekly BEFORE UPDATE OF weekday,next_at,zone ON schedules
    FOR EACH ROW WHEN (NEW.weekday IS NOT NULL) EXECUTE FUNCTION weekly_date();

CREATE OR REPLACE FUNCTION due_notice(p_task schedules,p_settings schedule_settings,p_at timestamptz,
                           p_clock timestamptz,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    origin text := CASE WHEN p_task.kind='market' THEN 'market' ELSE 'clock' END;
    bypass boolean := (p_task.priority='risk' AND p_settings.urgent_risk) OR
                      (p_task.priority='failure' AND p_settings.urgent_failure);
    release_at timestamptz := p_clock;
    late boolean := p_clock-COALESCE(p_task.resume_at,p_at)>p_task.late_limit;
    sent boolean;
BEGIN
    IF (p_task.held_at IS NOT NULL AND p_at<>p_task.held_at) OR
       EXISTS (SELECT FROM schedule_runs WHERE schedule_id=p_task.id AND planned_at=p_at) THEN
        RETURN false;
    END IF;
    IF NOT bypass AND NOT late THEN
        release_at := quiet_end(p_settings,release_at);
    END IF;
    IF release_at>p_clock THEN
        UPDATE schedules SET held_at=p_at,resume_at=release_at WHERE id=p_task.id;
        RETURN false;
    END IF;

    sent := dispatch_reminder(p_task,p_at,origin,late,p_limit);
    IF sent THEN
        UPDATE schedule_runs SET dispatched_at=p_clock,urgent=bypass
            WHERE schedule_id=p_task.id AND planned_at=p_at;
    END IF;
    UPDATE schedules SET held_at=NULL,resume_at=NULL,enabled=kind<>'once',
        next_at=CASE WHEN kind='daily' THEN next_daily(zone,local_time,p_clock) ELSE next_at END
      WHERE id=p_task.id;
    RETURN sent;
END $$;

CREATE OR REPLACE FUNCTION schedule_command(p_source updates,p_clock timestamptz,p_limit integer)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    line text := btrim(p_source.event->>'text');
    cmd text := split_part(line,' ',1);
    args text := btrim(substr(line,length(cmd)+1));
    settings schedule_settings;
    task schedules;
    fields text[];
    created bigint;
    result text;
BEGIN
    PERFORM 1 FROM owners WHERE bot_id=p_source.bot_id AND owner_id=p_source.owner_id FOR UPDATE;
    SELECT * INTO settings FROM schedule_settings
        WHERE bot_id=p_source.bot_id AND owner_id=p_source.owner_id FOR UPDATE;
    IF NOT FOUND OR cmd='/timezone' THEN
        IF cmd<>'/timezone' THEN
            RETURN 'Укажи часовой пояс IANA, например /timezone Asia/Yekaterinburg';
        END IF;
        result := schedule_basic(p_source,p_clock,p_limit);
        IF args<>'' AND EXISTS (SELECT FROM schedule_settings WHERE bot_id=p_source.bot_id
                                 AND owner_id=p_source.owner_id AND zone=args) THEN
            UPDATE schedules SET resume_at=p_clock WHERE bot_id=p_source.bot_id
                AND owner_id=p_source.owner_id AND held_at IS NOT NULL AND enabled;
        END IF;
        RETURN result;
    END IF;

    IF cmd='/alerts' THEN
        RETURN format(E'Пояс %s\nТишина %s\nСрочно при риске — %s, при сбое — %s\n/quiet 22:00 08:00 · /quiet off\n/urgent risk on · /urgent failure off\n/priority ID high · /snooze ID 30',
            settings.zone,COALESCE(to_char(settings.quiet_from,'HH24:MI')||'–'||to_char(settings.quiet_to,'HH24:MI'),'выкл'),
            CASE WHEN settings.urgent_risk THEN 'да' ELSE 'нет' END,
            CASE WHEN settings.urgent_failure THEN 'да' ELSE 'нет' END);
    ELSIF cmd='/quiet' THEN
        fields := regexp_match(args,'^((?:[01][0-9]|2[0-3]):[0-5][0-9]) ((?:[01][0-9]|2[0-3]):[0-5][0-9])$');
        IF args<>'off' AND (fields IS NULL OR fields[1]=fields[2]) THEN
            RETURN 'Укажи интервал /quiet 22:00 08:00 или /quiet off.';
        END IF;
        UPDATE schedule_settings SET quiet_from=fields[1]::time,quiet_to=fields[2]::time
            WHERE bot_id=p_source.bot_id AND owner_id=p_source.owner_id;
    ELSIF cmd='/urgent' THEN
        fields := regexp_match(args,'^(risk|failure) (on|off)$');
        IF fields IS NULL THEN
            RETURN 'Примеры команд /urgent risk on и /urgent failure off.';
        END IF;
        UPDATE schedule_settings SET
            urgent_risk=CASE WHEN fields[1]='risk' THEN fields[2]='on' ELSE urgent_risk END,
            urgent_failure=CASE WHEN fields[1]='failure' THEN fields[2]='on' ELSE urgent_failure END
          WHERE bot_id=p_source.bot_id AND owner_id=p_source.owner_id;
    ELSIF cmd='/priority' OR cmd='/snooze' THEN
        fields := regexp_match(args,'^([0-9]+) ([a-z0-9]+)$');
        SELECT * INTO task FROM schedules WHERE bot_id=p_source.bot_id AND owner_id=p_source.owner_id
            AND topic_id=p_source.topic_id AND id::text=fields[1] AND active_space(schedules)
            AND (enabled OR (cmd='/snooze' AND kind='once' AND EXISTS (
                SELECT FROM schedule_runs r JOIN jobs j ON j.id=r.job_id
                WHERE r.schedule_id=schedules.id AND r.planned_at=schedules.next_at AND j.state='succeeded')))
            FOR UPDATE;
        IF NOT FOUND THEN
            RETURN 'Проверь номер активного расписания в этой теме через /schedule.';
        END IF;
        IF cmd='/priority' THEN
            IF fields[2] NOT IN ('normal','high','risk','failure') THEN
                RETURN 'Выбери normal, high, risk или failure.';
            END IF;
            UPDATE schedules SET priority=fields[2],resume_at=CASE WHEN held_at IS NOT NULL THEN p_clock END WHERE id=task.id;
            RETURN 'Важность обновлена.';
        END IF;
        IF fields[2] !~ '^[1-9][0-9]{0,3}$' OR task.kind='market' THEN
            RETURN 'Для разового или ежедневного запуска укажи задержку от 1 до 9999 минут.';
        END IF;
        IF NOT task.enabled AND (SELECT count(*) FROM schedules WHERE bot_id=p_source.bot_id
            AND owner_id=p_source.owner_id AND enabled)>=24 THEN
            RETURN 'Достигнут предел расписаний.';
        END IF;
        UPDATE schedules SET enabled=true,next_at=greatest(p_clock,next_at)+make_interval(mins=>fields[2]::int),
            held_at=NULL,resume_at=NULL WHERE id=task.id;
        RETURN 'Следующий запуск отложен на '||fields[2]||' мин.';
    ELSIF cmd IN ('/goalremind','/digest') THEN
        IF args !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' THEN
            RETURN 'Укажи местное время, например '||cmd||' 09:00.';
        END IF;
        IF NOT EXISTS (SELECT FROM memory_spaces WHERE id=p_source.memory_id AND generation=p_source.memory_generation
                      AND (cmd='/digest' OR notes ? 'goal')) THEN
            RETURN 'Сначала задай цель через /goal в этом проекте.';
        END IF;
        created := daily_personal(p_source,CASE WHEN cmd='/digest' THEN 'digest' ELSE 'goal' END,
                       args::time,CASE WHEN cmd='/digest' THEN 'Дайджест идей' ELSE 'Цель проекта' END,p_clock);
        RETURN COALESCE('Добавлено расписание #'||created||' · '||args,'Достигнут предел расписаний.');
    ELSIF cmd='/schedule' THEN
        SELECT string_agg('#'||id||' · '||priority||' · '||
              CASE WHEN resume_at IS NOT NULL THEN 'отложено до '||to_char(resume_at AT TIME ZONE settings.zone,'YYYY-MM-DD HH24:MI')
                   WHEN kind='market' THEN 'событие '||market_event
                   ELSE CASE WHEN weekday IS NOT NULL THEN 'еженедельно ' WHEN kind='daily' THEN 'ежедневно ' ELSE '' END||
                        to_char(next_at AT TIME ZONE settings.zone,'YYYY-MM-DD HH24:MI') END||
              ' · '||left(message,70),E'\n' ORDER BY id) INTO result FROM schedules
          WHERE bot_id=p_source.bot_id AND owner_id=p_source.owner_id
            AND topic_id=p_source.topic_id AND enabled AND active_space(schedules);
        RETURN settings.zone||E'\n'||COALESCE(result,'В этой теме нет расписаний.')||
            E'\n/daily 09:00 Обзор · /remind ГГГГ-ММ-ДД ЧЧ:ММ Текст\n/onmarket событие Текст\n/run ID · /unschedule ID · /alerts';
    ELSE
        IF cmd IN ('/run','/unschedule') AND EXISTS (
            SELECT FROM schedules WHERE bot_id=p_source.bot_id AND owner_id=p_source.owner_id
              AND id::text=args AND NOT active_space(schedules)) THEN
            RETURN 'Расписание не найдено в этом проекте.';
        END IF;
        RETURN schedule_basic(p_source,p_clock,p_limit);
    END IF;

    UPDATE schedules SET resume_at=p_clock WHERE bot_id=p_source.bot_id AND owner_id=p_source.owner_id
        AND held_at IS NOT NULL AND enabled;
    RETURN 'Настройки уведомлений обновлены. Проверить — /alerts.';
END $$;

INSERT INTO atlas_migrations(version) VALUES (14);
\endif
COMMIT;
