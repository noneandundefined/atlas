BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=10) AS installed \gset
\if :installed
\else

ALTER TABLE schedule_settings
    ADD COLUMN quiet_from time,
    ADD COLUMN quiet_to time,
    ADD COLUMN daily_limit integer NOT NULL DEFAULT 12 CHECK (daily_limit BETWEEN 1 AND 100),
    ADD COLUMN urgent_risk boolean NOT NULL DEFAULT false,
    ADD COLUMN urgent_failure boolean NOT NULL DEFAULT false,
    ADD CHECK ((quiet_from IS NULL AND quiet_to IS NULL) OR
               (quiet_from IS NOT NULL AND quiet_to IS NOT NULL AND quiet_from<>quiet_to));

ALTER TABLE schedules
    ADD COLUMN priority text NOT NULL DEFAULT 'normal' CHECK (priority IN ('normal','high','risk','failure')),
    ADD COLUMN purpose text NOT NULL DEFAULT 'reminder' CHECK (purpose IN ('reminder','goal','digest','automation')),
    ADD COLUMN space_id bigint REFERENCES memory_spaces ON DELETE SET NULL,
    ADD COLUMN active_version bigint REFERENCES jobs,
    ADD COLUMN held_at timestamptz,
    ADD COLUMN resume_at timestamptz,
    ADD CHECK ((held_at IS NULL)=(resume_at IS NULL));
ALTER TABLE schedule_runs ADD COLUMN dispatched_at timestamptz, ADD COLUMN urgent boolean NOT NULL DEFAULT false;
CREATE INDEX notice_day ON schedule_runs(dispatched_at,schedule_id) WHERE dispatched_at IS NOT NULL AND NOT urgent;

CREATE FUNCTION active_space(p_task schedules) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT p_task.purpose='reminder' OR EXISTS (
        SELECT FROM memory_spaces m JOIN topics t USING(bot_id,owner_id,topic_id,project)
        JOIN chat_profiles p USING(bot_id,owner_id)
        WHERE m.id=p_task.space_id AND (m.bot_id,m.owner_id,m.topic_id)=(p_task.bot_id,p_task.owner_id,p_task.topic_id)
          AND m.provider_id::text=p.profile->>'id')
$$;

-- Payloads are built from trusted schedule records. Reminder text is never
-- interpreted as a bot command. A changed scope cannot receive a private digest.
CREATE OR REPLACE FUNCTION dispatch_reminder(p_task schedules,p_at timestamptz,p_origin text,
                                             p_skip boolean,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    incoming bigint;
    created bigint;
    content text := p_task.message;
    payload jsonb;
BEGIN
    IF NOT p_task.enabled OR EXISTS (
        SELECT FROM schedule_runs WHERE schedule_id=p_task.id AND planned_at=p_at) THEN
        RETURN false;
    END IF;
    IF p_task.purpose='goal' THEN
        SELECT 'Цель — '||(notes->>'goal') INTO content FROM memory_spaces WHERE id=p_task.space_id;
    END IF;
    p_skip := p_skip OR NOT active_space(p_task) OR content IS NULL;
    IF NOT p_skip THEN
        incoming := -nextval('scheduled_update_ids');
        payload := jsonb_build_object('kind',CASE WHEN p_task.purpose='goal' THEN 'reminder' ELSE p_task.purpose END,
            'topic_id',p_task.topic_id,'update_id',incoming,'priority',p_task.priority,
            'schedule_id',p_task.id,'planned_at',p_at,'version',p_task.active_version,'space',p_task.space_id);
        IF p_task.purpose IN ('reminder','goal') THEN
            payload := payload||jsonb_build_object('reminder',content);
        END IF;
        IF NOT enqueue(p_task.bot_id,p_task.owner_id,payload,p_limit) THEN
            RAISE EXCEPTION 'scheduled_update_conflict';
        END IF;
        SELECT id INTO STRICT created FROM jobs WHERE bot_id=p_task.bot_id AND update_id=incoming;
    END IF;
    INSERT INTO schedule_runs(schedule_id,planned_at,origin,job_id,skipped)
        VALUES (p_task.id,p_at,p_origin,created,p_skip);
    RETURN NOT p_skip;
END $$;

CREATE FUNCTION quiet_end(p_settings schedule_settings,p_clock timestamptz)
RETURNS timestamptz LANGUAGE plpgsql STABLE AS $$
DECLARE
    local_now time := (p_clock AT TIME ZONE p_settings.zone)::time;
    start_time time := p_settings.quiet_from;
    end_time time := p_settings.quiet_to;
BEGIN
    IF (start_time<end_time AND local_now>=start_time AND local_now<end_time) OR
       (start_time>end_time AND (local_now>=start_time OR local_now<end_time)) THEN
        RETURN next_daily(p_settings.zone,end_time,p_clock);
    END IF;
    RETURN p_clock;
END $$;

-- The caller locks the owner's settings before claiming schedules. This also
-- serializes quota reservations across market events and independent clocks.
CREATE FUNCTION due_notice(p_task schedules,p_settings schedule_settings,p_at timestamptz,
                           p_clock timestamptz,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    origin text := CASE WHEN p_task.kind='market' THEN 'market' ELSE 'clock' END;
    bypass boolean := (p_task.priority='risk' AND p_settings.urgent_risk) OR
                      (p_task.priority='failure' AND p_settings.urgent_failure);
    day date := (p_clock AT TIME ZONE p_settings.zone)::date;
    release_at timestamptz := p_clock;
    late boolean := p_clock-COALESCE(p_task.resume_at,p_at)>p_task.late_limit;
    sent boolean;
BEGIN
    IF (p_task.held_at IS NOT NULL AND p_at<>p_task.held_at) OR
       EXISTS (SELECT FROM schedule_runs WHERE schedule_id=p_task.id AND planned_at=p_at) THEN
        RETURN false;
    END IF;
    IF NOT bypass AND NOT late THEN
        IF (SELECT count(*) FROM schedule_runs r JOIN schedules s ON s.id=r.schedule_id
             WHERE (s.bot_id,s.owner_id)=(p_task.bot_id,p_task.owner_id) AND NOT r.urgent
               AND r.dispatched_at>=day::timestamp AT TIME ZONE p_settings.zone
               AND r.dispatched_at<(day+1)::timestamp AT TIME ZONE p_settings.zone)>=p_settings.daily_limit THEN
            release_at := (day+1)::timestamp AT TIME ZONE p_settings.zone;
        END IF;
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

CREATE OR REPLACE FUNCTION schedule_tick(p_bot bigint,p_owner bigint,p_clock timestamptz,p_limit integer)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
    task schedules;
    settings schedule_settings;
    dispatched integer := 0;
BEGIN
    SELECT * INTO settings FROM schedule_settings WHERE bot_id=p_bot AND owner_id=p_owner FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN
        RETURN 0;
    END IF;
    FOR task IN SELECT * FROM schedules WHERE bot_id=p_bot AND owner_id=p_owner AND enabled
          AND COALESCE(resume_at,next_at)<=p_clock
          ORDER BY CASE priority WHEN 'normal' THEN 2 WHEN 'high' THEN 1 ELSE 0 END,
                   COALESCE(resume_at,next_at),id LIMIT 24 FOR UPDATE SKIP LOCKED LOOP
        BEGIN
            IF due_notice(task,settings,COALESCE(task.held_at,task.next_at),p_clock,p_limit) THEN
                dispatched := dispatched+1;
            END IF;
        EXCEPTION WHEN raise_exception THEN
            IF SQLERRM='queue_full' THEN
                EXIT;
            END IF;
            RAISE;
        END;
    END LOOP;
    RETURN dispatched;
END $$;

CREATE OR REPLACE FUNCTION schedule_market(p_bot bigint,p_owner bigint,p_name text,p_at timestamptz,
                                          p_clock timestamptz,p_limit integer)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
    task schedules;
    settings schedule_settings;
    dispatched integer := 0;
BEGIN
    SELECT * INTO settings FROM schedule_settings WHERE bot_id=p_bot AND owner_id=p_owner FOR UPDATE;
    IF NOT FOUND OR p_at IS NULL OR p_at>p_clock THEN
        RETURN 0;
    END IF;
    FOR task IN SELECT * FROM schedules WHERE bot_id=p_bot AND owner_id=p_owner
          AND enabled AND kind='market' AND market_event=p_name AND held_at IS NULL
          ORDER BY (priority='normal'),id FOR UPDATE LOOP
        IF due_notice(task,settings,p_at,p_clock,p_limit) THEN
            dispatched := dispatched+1;
        END IF;
    END LOOP;
    RETURN dispatched;
END $$;

CREATE FUNCTION daily_personal(p_source updates,p_kind text,p_time time,p_title text,p_clock timestamptz,
                               p_version bigint DEFAULT NULL)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    selected text;
    created bigint;
BEGIN
    SELECT zone INTO selected FROM schedule_settings
     WHERE bot_id=p_source.bot_id AND owner_id=p_source.owner_id FOR UPDATE;
    IF NOT FOUND OR (SELECT count(*) FROM schedules WHERE bot_id=p_source.bot_id
        AND owner_id=p_source.owner_id AND enabled)>=24 THEN
        RETURN NULL;
    END IF;
    INSERT INTO schedules(bot_id,owner_id,topic_id,kind,zone,local_time,message,next_at,purpose,space_id,active_version)
      VALUES (p_source.bot_id,p_source.owner_id,p_source.topic_id,'daily',selected,p_time,p_title,
              next_daily(selected,p_time,p_clock),p_kind,p_source.memory_id,p_version) RETURNING id INTO created;
    RETURN created;
END $$;

ALTER FUNCTION schedule_command(updates,timestamptz,integer) RENAME TO schedule_basic;
CREATE FUNCTION schedule_command(p_source updates,p_clock timestamptz,p_limit integer)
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
        RETURN format(E'Пояс %s · лимит %s в день\nТишина %s\nСрочно при риске — %s, при сбое — %s\n/quiet 22:00 08:00 · /quiet off\n/limit 8 · /urgent risk on · /urgent failure off\n/priority ID high · /snooze ID 30',
            settings.zone,settings.daily_limit,COALESCE(to_char(settings.quiet_from,'HH24:MI')||'–'||to_char(settings.quiet_to,'HH24:MI'),'выкл'),
            CASE WHEN settings.urgent_risk THEN 'да' ELSE 'нет' END,
            CASE WHEN settings.urgent_failure THEN 'да' ELSE 'нет' END);
    ELSIF cmd='/quiet' THEN
        fields := regexp_match(args,'^((?:[01][0-9]|2[0-3]):[0-5][0-9]) ((?:[01][0-9]|2[0-3]):[0-5][0-9])$');
        IF args<>'off' AND (fields IS NULL OR fields[1]=fields[2]) THEN
            RETURN 'Укажи интервал /quiet 22:00 08:00 или /quiet off.';
        END IF;
        UPDATE schedule_settings SET quiet_from=fields[1]::time,quiet_to=fields[2]::time
            WHERE bot_id=p_source.bot_id AND owner_id=p_source.owner_id;
    ELSIF cmd='/limit' THEN
        IF args !~ '^([1-9][0-9]?|100)$' THEN
            RETURN 'Укажи дневной предел от 1 до 100.';
        END IF;
        UPDATE schedule_settings SET daily_limit=args::integer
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
                   ELSE CASE WHEN kind='daily' THEN 'ежедневно ' ELSE '' END||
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

INSERT INTO atlas_migrations(version) VALUES (10);
\endif
COMMIT;
