BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=9) AS installed \gset
\if :installed
\else

CREATE TABLE schedule_settings (
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    zone text NOT NULL,
    PRIMARY KEY (bot_id,owner_id),
    FOREIGN KEY (bot_id,owner_id) REFERENCES owners
);

CREATE TABLE schedules (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    topic_id bigint NOT NULL,
    kind text NOT NULL CHECK (kind IN ('daily','once','market')),
    zone text NOT NULL,
    local_time time,
    market_event text,
    message text NOT NULL CHECK (length(message) BETWEEN 1 AND 500),
    next_at timestamptz,
    late_limit interval NOT NULL DEFAULT interval '15 minutes' CHECK (late_limit>=interval '0'),
    enabled boolean NOT NULL DEFAULT true,
    FOREIGN KEY (bot_id,owner_id,topic_id) REFERENCES topics,
    FOREIGN KEY (bot_id,owner_id) REFERENCES schedule_settings,
    CHECK ((kind='market')=(market_event IS NOT NULL)),
    CHECK ((kind='daily')=(local_time IS NOT NULL)),
    CHECK ((kind='market')=(next_at IS NULL))
);
CREATE INDEX schedules_due ON schedules(bot_id,owner_id,next_at) WHERE enabled;
CREATE SEQUENCE scheduled_update_ids;

CREATE TABLE schedule_runs (
    schedule_id bigint NOT NULL REFERENCES schedules,
    planned_at timestamptz NOT NULL,
    origin text NOT NULL CHECK (origin IN ('clock','manual','market')),
    job_id bigint UNIQUE REFERENCES jobs,
    skipped boolean NOT NULL,
    PRIMARY KEY (schedule_id,planned_at),
    CHECK (skipped OR job_id IS NOT NULL)
);

-- Compute the next wall-clock time in the selected zone, not a fixed 24-hour offset.
CREATE FUNCTION next_daily(p_zone text,p_time time,p_clock timestamptz)
RETURNS timestamptz LANGUAGE plpgsql STABLE STRICT AS $$
DECLARE
    day date := (p_clock AT TIME ZONE p_zone)::date;
    candidate timestamptz := (day+p_time) AT TIME ZONE p_zone;
BEGIN
    IF candidate<=p_clock THEN
        candidate := ((day+1)+p_time) AT TIME ZONE p_zone;
    END IF;
    RETURN candidate;
END $$;

-- Runs, inbox entries and the schedule cursor share the caller's transaction.
-- Negative IDs are reserved for internal events. Telegram IDs are nonnegative.
CREATE FUNCTION dispatch_reminder(p_task schedules,p_at timestamptz,p_origin text,
                                  p_skip boolean,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    incoming bigint;
    created bigint;
BEGIN
    IF NOT p_task.enabled OR EXISTS (
        SELECT FROM schedule_runs WHERE schedule_id=p_task.id AND planned_at=p_at) THEN
        RETURN false;
    END IF;
    IF NOT p_skip THEN
        incoming := -nextval('scheduled_update_ids');
        IF NOT enqueue(p_task.bot_id,p_task.owner_id,jsonb_build_object(
            'kind','reminder','topic_id',p_task.topic_id,'update_id',incoming,
            'schedule_id',p_task.id,'reminder',p_task.message),p_limit) THEN
            RAISE EXCEPTION 'scheduled_update_conflict';
        END IF;
        SELECT id INTO STRICT created FROM jobs WHERE bot_id=p_task.bot_id AND update_id=incoming;
    END IF;
    INSERT INTO schedule_runs(schedule_id,planned_at,origin,job_id,skipped)
        VALUES (p_task.id,p_at,p_origin,created,p_skip);
    RETURN NOT p_skip;
END $$;

CREATE FUNCTION schedule_tick(p_bot bigint,p_owner bigint,p_clock timestamptz,p_limit integer)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
    task schedules;
    dispatched integer := 0;
BEGIN
    FOR task IN SELECT * FROM schedules WHERE bot_id=p_bot AND owner_id=p_owner
          AND enabled AND next_at<=p_clock ORDER BY next_at,id LIMIT 16 FOR UPDATE SKIP LOCKED LOOP
        BEGIN
            IF dispatch_reminder(task,task.next_at,'clock',p_clock-task.next_at>task.late_limit,p_limit) THEN
                dispatched := dispatched+1;
            END IF;
        EXCEPTION WHEN raise_exception THEN
            IF SQLERRM='queue_full' THEN
                EXIT;
            END IF;
            RAISE;
        END;
        IF task.kind='daily' THEN
            UPDATE schedules SET next_at=next_daily(task.zone,task.local_time,p_clock) WHERE id=task.id;
        ELSE
            UPDATE schedules SET enabled=false WHERE id=task.id;
        END IF;
    END LOOP;
    RETURN dispatched;
END $$;

-- A trusted market integration supplies a stable UTC event instant. Never
-- interpret text in an attachment, reminder or model answer as an event.
CREATE FUNCTION schedule_market(p_bot bigint,p_owner bigint,p_name text,p_at timestamptz,
                                p_clock timestamptz,p_limit integer)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
    task schedules;
    dispatched integer := 0;
BEGIN
    IF p_at IS NULL OR p_at>p_clock THEN
        RETURN 0;
    END IF;
    FOR task IN SELECT * FROM schedules WHERE bot_id=p_bot AND owner_id=p_owner
          AND enabled AND kind='market' AND market_event=p_name ORDER BY id FOR UPDATE LOOP
        IF dispatch_reminder(task,p_at,'market',p_clock-p_at>task.late_limit,p_limit) THEN
            dispatched := dispatched+1;
        END IF;
    END LOOP;
    RETURN dispatched;
END $$;

CREATE FUNCTION schedule_command(p_source updates,p_clock timestamptz,p_limit integer)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    message_text text := btrim(p_source.event->>'text');
    cmd text := split_part(message_text,' ',1);
    args text := btrim(substr(message_text,length(cmd)+1));
    selected text;
    task schedules;
    fields text[];
    moment timestamp;
    result text;
BEGIN
    PERFORM 1 FROM owners WHERE bot_id=p_source.bot_id AND owner_id=p_source.owner_id FOR UPDATE;
    SELECT zone INTO selected FROM schedule_settings
        WHERE bot_id=p_source.bot_id AND owner_id=p_source.owner_id;

    IF cmd='/timezone' AND args<>'' THEN
        IF NOT (args='UTC' OR args ~ '^[A-Za-z]+/[A-Za-z0-9_+/-]+$') OR
            NOT EXISTS (SELECT FROM pg_timezone_names WHERE name=args) THEN
            RETURN 'Неизвестный часовой пояс. Пример команды /timezone Asia/Yekaterinburg';
        END IF;
        INSERT INTO schedule_settings VALUES (p_source.bot_id,p_source.owner_id,args)
            ON CONFLICT (bot_id,owner_id) DO UPDATE SET zone=excluded.zone;
        UPDATE schedules SET zone=args,
            next_at=CASE WHEN kind='daily' THEN next_daily(args,local_time,p_clock) ELSE next_at END
          WHERE bot_id=p_source.bot_id AND owner_id=p_source.owner_id AND enabled;
        RETURN 'Часовой пояс сохранён — '||args||'. Разовые напоминания сохраняют свой момент.';
    END IF;
    IF selected IS NULL OR cmd='/timezone' THEN
        RETURN COALESCE('Сейчас выбран '||selected||E'.\n','')||
            'Укажи часовой пояс IANA, например /timezone Asia/Yekaterinburg';
    END IF;

    IF cmd='/schedule' THEN
        SELECT string_agg('#'||id||' · '||
              CASE WHEN kind='market' THEN 'событие '||market_event
                   WHEN kind='daily' THEN 'ежедневно '||to_char(local_time,'HH24:MI')
                   ELSE to_char(next_at AT TIME ZONE selected,'YYYY-MM-DD HH24:MI') END||
              ' · '||left(message,80),E'\n' ORDER BY id) INTO result FROM schedules
          WHERE bot_id=p_source.bot_id AND owner_id=p_source.owner_id
            AND topic_id=p_source.topic_id AND enabled;
        RETURN selected||E'\n'||COALESCE(result,'В этой теме нет расписаний.')||
            E'\n/daily 09:00 Обзор\n/remind ГГГГ-ММ-ДД ЧЧ:ММ Текст\n/onmarket событие Текст\n/run ID · /unschedule ID';
    END IF;

    IF cmd IN ('/unschedule','/run') THEN
        SELECT * INTO task FROM schedules WHERE bot_id=p_source.bot_id AND owner_id=p_source.owner_id
            AND topic_id=p_source.topic_id AND id::text=args AND enabled FOR UPDATE;
        IF NOT FOUND THEN
            RETURN 'Расписание не найдено в этой теме. Проверь /schedule.';
        END IF;
        IF cmd='/unschedule' THEN
            UPDATE schedules SET enabled=false WHERE id=task.id;
            RETURN 'Расписание отключено.';
        END IF;
        IF dispatch_reminder(task,p_source.received_at,'manual',false,p_limit) THEN
            RETURN 'Напоминание поставлено в очередь. Расписание сохранено.';
        END IF;
        RETURN 'Напоминание уже зарегистрировано.';
    END IF;

    IF (SELECT count(*) FROM schedules WHERE bot_id=p_source.bot_id
        AND owner_id=p_source.owner_id AND enabled)>=24 THEN
        RETURN 'Уже есть 24 активных расписания. Отключи лишние через /unschedule ID.';
    END IF;
    IF cmd='/daily' THEN
        fields := regexp_match(args,'^([01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) +(.+)$');
        IF fields IS NOT NULL THEN
            task.kind := 'daily';
            task.local_time := fields[1]::time;
            task.next_at := next_daily(selected,task.local_time,p_clock);
        END IF;
    ELSIF cmd='/remind' THEN
        fields := regexp_match(args,'^([0-9]{4}-[0-9]{2}-[0-9]{2} (?:[01][0-9]|2[0-3]):[0-5][0-9]) +(.+)$');
        IF fields IS NOT NULL THEN
            task.kind := 'once';
            moment := fields[1]::timestamp;
            task.next_at := moment AT TIME ZONE selected;
            IF task.next_at<=p_clock OR task.next_at AT TIME ZONE selected<>moment THEN
                RETURN 'Укажи существующие дату и время в будущем.';
            END IF;
        END IF;
    ELSIF cmd='/onmarket' THEN
        fields := regexp_match(args,'^([a-z][a-z0-9_.-]{0,47}) +(.+)$');
        IF fields IS NOT NULL THEN
            task.kind := 'market';
            task.market_event := fields[1];
        END IF;
    END IF;
    IF fields IS NULL OR length(btrim(fields[2])) NOT BETWEEN 1 AND 500 THEN
        RETURN 'Проверь формат в /schedule. Текст напоминания — до 500 символов.';
    END IF;

    INSERT INTO schedules(bot_id,owner_id,topic_id,kind,zone,local_time,market_event,message,next_at)
        VALUES (p_source.bot_id,p_source.owner_id,p_source.topic_id,task.kind,selected,
                task.local_time,task.market_event,btrim(fields[2]),task.next_at) RETURNING id INTO task.id;
    RETURN 'Добавлено расписание #'||task.id||' · '||selected||' · '||
        COALESCE(to_char(task.next_at AT TIME ZONE selected,'YYYY-MM-DD HH24:MI'),
            'событие '||task.market_event||'. В деморежиме источник рынка не подключён.');
EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
    RETURN 'Проверь дату и время в /schedule.';
WHEN raise_exception THEN
    IF SQLERRM='queue_full' THEN
        RETURN 'Очередь заполнена. Повтори запуск позже.';
    END IF;
    RAISE;
END $$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_schedule;
CREATE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,
                              p_reply jsonb,p_ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    source updates;
    answer text;
BEGIN
    IF NOT (p_reply ? 'schedule_limit') THEN
        RETURN finish_before_schedule(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
    END IF;
    SELECT u.* INTO STRICT source FROM jobs j JOIN updates u USING(bot_id,update_id)
        WHERE j.bot_id=p_bot AND u.owner_id=p_owner AND j.id=p_job AND u.event->>'kind'='text';
    IF NOT finish_before_schedule(p_bot,p_owner,p_job,p_attempt,p_reply-'schedule_limit',p_ttl) THEN
        RETURN false;
    END IF;
    answer := schedule_command(source,now(),(p_reply->>'schedule_limit')::integer);
    UPDATE outbox SET payload=jsonb_set(payload,'{text}',to_jsonb(answer))
        WHERE job_id=p_job AND kind='local.sendMessage';
    RETURN true;
END $$;

INSERT INTO atlas_migrations(version) VALUES (9);
\endif
COMMIT;
