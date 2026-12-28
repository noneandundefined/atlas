BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=15) AS installed \gset
\if :installed
\else

CREATE TABLE office_settings (
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    board text NOT NULL DEFAULT 'github' CHECK (board IN ('github','notion','trello')),
    disabled text[] NOT NULL DEFAULT '{}',
    PRIMARY KEY (bot_id,owner_id),
    FOREIGN KEY (bot_id,owner_id) REFERENCES owners
);

CREATE TABLE work_items (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    service text NOT NULL CHECK (service IN ('github','trello','notion','calendar')),
    task_key text NOT NULL,
    fields text[] NOT NULL,
    target text NOT NULL,
    remote_id text,
    link text,
    stage text CHECK (stage IN ('idea','planned','doing','done','event')),
    checked_at timestamptz,
    UNIQUE (space_id,task_key)
);

CREATE TABLE report_snapshots (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    data jsonb NOT NULL,
    expires_at timestamptz NOT NULL DEFAULT now()+interval '24 hours'
);

CREATE FUNCTION clear_office() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM report_snapshots WHERE space_id=NEW.id;
    DELETE FROM work_items WHERE space_id=NEW.id;
    UPDATE schedules SET enabled=false WHERE space_id=NEW.id AND purpose='report';
    UPDATE updates SET event=event-'text' WHERE memory_id=NEW.id AND event->>'text' ~ '^/(task|event|sheet|drive|figma) ';
    RETURN NEW;
END $$;
CREATE TRIGGER forget_office AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION clear_office();

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_office;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_office();
    DELETE FROM report_snapshots WHERE expires_at<=now();
END $$;

CREATE FUNCTION office_settings_command(src updates) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    args text[] := regexp_split_to_array(btrim(src.event->>'text'),' +');
    names text[] := ARRAY['github','notion','trello','calendar','sheets','drive','figma'];
    cfg office_settings;
    slot bigint;
    weekly boolean := args[2]='weekly';
    at_time text := args[CASE WHEN weekly THEN 4 ELSE 3 END];
BEGIN
    INSERT INTO office_settings(bot_id,owner_id) VALUES(src.bot_id,src.owner_id) ON CONFLICT DO NOTHING;
    SELECT * INTO STRICT cfg FROM office_settings WHERE bot_id=src.bot_id AND owner_id=src.owner_id FOR UPDATE;
    IF args[1]='/service' THEN
        IF cardinality(args)<>3 OR NOT args[2]=ANY(names) OR args[3] NOT IN ('on','off') THEN
            RETURN 'Укажи подключение и режим, например /service github off. Список — /services.';
        END IF;
        UPDATE office_settings SET disabled=array_remove(disabled,args[2])||
            CASE WHEN args[3]='off' THEN ARRAY[args[2]] ELSE '{}'::text[] END
            WHERE bot_id=src.bot_id AND owner_id=src.owner_id RETURNING * INTO cfg;
    ELSIF args[1]='/board' THEN
        IF cardinality(args)<>2 OR args[2] NOT IN ('github','trello','notion') OR args[2]=ANY(cfg.disabled) THEN
            RETURN 'Выбери включённую доску через /board github, /board trello или /board notion.';
        END IF;
        UPDATE office_settings SET board=args[2] WHERE bot_id=src.bot_id AND owner_id=src.owner_id RETURNING * INTO cfg;
    ELSIF args[1]='/reports' THEN
        IF NOT COALESCE(((weekly AND cardinality(args)=4 AND args[3] ~ '^[1-7]$') OR
             (args[2]='daily' AND cardinality(args)=3)) AND at_time ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$',false) THEN
            RETURN 'Примеры — /reports daily 22:00 и /reports weekly 7 22:00. Пн — 1, Вс — 7.';
        END IF;
        IF NOT EXISTS (SELECT FROM schedule_settings WHERE bot_id=src.bot_id AND owner_id=src.owner_id) THEN
            RETURN 'Сначала задай часовой пояс через /timezone.';
        END IF;
        UPDATE schedules SET enabled=false WHERE space_id=src.memory_id AND purpose='report'
            AND (weekday IS NOT NULL)=weekly AND enabled;
        slot := daily_personal(src,'report',at_time::time,
            CASE WHEN weekly THEN 'Недельный обзор' ELSE 'Дневной отчёт' END,now());
        IF weekly THEN
            UPDATE schedules SET weekday=args[3]::smallint WHERE id=slot;
        END IF;
        RETURN COALESCE('Расписание отчёта #'||slot||' · '||at_time,'Достигнут предел расписаний.');
    END IF;
    RETURN format(E'Доска — %s\n%s\n/service github off · /board github · /task · /sync\n/event · /sheet · /drive · /figma · /report week · /reports',
        cfg.board,(SELECT string_agg(n||CASE WHEN n=ANY(cfg.disabled) THEN ' выключен' ELSE ' включён' END,E'\n')
                   FROM unnest(names) n));
END $$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_office;
CREATE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,
                              p_reply jsonb,p_ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    src updates;
BEGIN
    IF p_reply ? 'office_settings' THEN
        SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
          JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
          WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
            AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j,m;
        IF NOT FOUND THEN
            RETURN false;
        END IF;
        p_reply := jsonb_build_object('text',office_settings_command(src));
    END IF;
    RETURN finish_before_office(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
END $$;

CREATE FUNCTION stage_label(code text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE code WHEN 'idea' THEN 'Идеи' WHEN 'planned' THEN 'Запланировано'
        WHEN 'doing' THEN 'В работе' WHEN 'done' THEN 'Готово' ELSE 'нет данных' END
$$;

CREATE FUNCTION office_report(src updates,p_job bigint,weekly boolean,fixture boolean,checked bigint[])
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    tz text := COALESCE((SELECT zone FROM schedule_settings WHERE bot_id=src.bot_id AND owner_id=src.owner_id),'UTC');
    local_now timestamp := now() AT TIME ZONE tz;
    first_day date := local_now::date-CASE WHEN weekly THEN 6 ELSE 0 END;
    counts integer[];
    lines text[];
    details text[];
    failed text;
    costs text;
    result jsonb;
BEGIN
    SELECT CASE WHEN count(cost_microusd)=0 THEN 'нет данных'
           ELSE round(sum(cost_microusd)/1000000::numeric,6)||' USD'||
              CASE WHEN bool_or(estimated) THEN ' (оценка)' ELSE '' END END||
           format(' · учтено %s из %s',count(cost_microusd),count(*))
      INTO costs FROM model_usage mu JOIN jobs j ON j.id=mu.job_id JOIN updates u USING(bot_id,update_id)
      WHERE u.memory_id=src.memory_id AND mu.started_at>=first_day::timestamp AT TIME ZONE tz AND mu.started_at<=now();

    SELECT ARRAY[count(*) FILTER(WHERE stage='idea'),count(*) FILTER(WHERE stage='planned'),
                 count(*) FILTER(WHERE stage='doing'),count(*) FILTER(WHERE stage='done')],
           string_agg(DISTINCT service,', ') FILTER(WHERE NOT job_id=ANY(checked)),
           array_agg(format('%s · %s · %s · %s · %s · %s',service,task_key,fields[2],
                    stage_label(stage),fields[5],fields[6])||
                    CASE WHEN NOT job_id=ANY(checked) THEN ' (без сверки)' ELSE '' END ORDER BY job_id)
        INTO counts,failed,details FROM work_items WHERE space_id=src.memory_id AND service<>'calendar';

    lines := ARRAY[
        CASE WHEN fixture THEN 'Демо · ' ELSE '' END||CASE WHEN weekly THEN 'Недельный обзор' ELSE 'Дневной отчёт' END||
            ' · текущий проект',
        first_day::text||' 00:00 — '||to_char(local_now,'YYYY-MM-DD HH24:MI:SS')||' '||tz,
        'Расчёт '||to_char(now() AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI:SS')||' UTC · покрытие неполное',
        'Модели (Atlas) — '||costs,
        'Сервисы, курс RUB — нет данных',
        'Канал, публикации, стратегии — нет данных',
        format('Доски на момент расчёта · Идеи %s · Запланировано %s · В работе %s · Готово %s',
               counts[1],counts[2],counts[3],counts[4]),
        'Предложения (Atlas), открыто — '||(SELECT count(*) FROM ideas WHERE space_id=src.memory_id AND state='open'),
        CASE WHEN failed IS NULL THEN 'Источники — журнал Atlas и подключённые доски'
             ELSE 'Не удалось сверить '||failed||' · показаны последние известные стадии' END
    ];
    result := jsonb_build_object('lines',lines,'details',COALESCE(details,'{}'::text[]),'counts',counts,
        'from',first_day::timestamp AT TIME ZONE tz,'calculated_at',now(),'zone',tz);
    INSERT INTO report_snapshots(job_id,space_id,data) VALUES (p_job,src.memory_id,result)
        ON CONFLICT DO NOTHING;
    RETURN (SELECT data FROM report_snapshots WHERE job_id=p_job AND space_id=src.memory_id);
END $$;

-- One short transaction per transition. The worker performs HTTP between calls.
CREATE FUNCTION office_step(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,req jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    op text := req->>'op';
    line text;
    cmd text;
    args text;
    cfg office_settings;
    chosen text;
    parts text[];
    item work_items;
    weekly boolean;
    previous_write boolean;
    result jsonb;
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON p.bot_id=m.bot_id AND p.owner_id=m.owner_id AND p.profile->>'id'=m.provider_id::text
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j,m;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('text','Контекст изменился. Открой проект и повтори команду.');
    END IF;
    SELECT * INTO cfg FROM office_settings WHERE bot_id=p_bot AND owner_id=p_owner;
    cfg.disabled := COALESCE(cfg.disabled,'{}');
    cfg.board := COALESCE(cfg.board,'github');
    line := btrim(src.event->>'text');
    cmd := split_part(line,' ',1);
    args := btrim(substr(line,length(cmd)+1));

    IF op='allow' THEN
        RETURN jsonb_build_object('allowed',NOT (req->>'service')=ANY(cfg.disabled));
    ELSIF op='save' THEN
        UPDATE work_items SET stage=req->>'stage',remote_id=req->>'remote_id',link=req->>'link',checked_at=now()
         WHERE job_id=(req->>'id')::bigint AND space_id=src.memory_id AND target=req->>'target'
            AND NOT service=ANY(cfg.disabled) RETURNING * INTO item;
        IF FOUND THEN
            UPDATE external_operations SET external_id=item.remote_id,
                state=CASE WHEN item.target LIKE 'fixture/%' THEN 'simulated' ELSE 'confirmed' END
             WHERE (job_id=item.job_id AND operation=item.service||'.create')
                OR (job_id=p_job AND operation=item.service||'.move');
            RETURN jsonb_build_object('text',item.task_key||' · '||
              CASE WHEN item.service='calendar' THEN 'Событие' ELSE stage_label(item.stage) END||E'\n'||item.link);
        END IF;
        RETURN NULL;
    ELSIF op='export' THEN
        SELECT data INTO result FROM report_snapshots WHERE job_id=(req->>'id')::bigint
            AND space_id=src.memory_id AND expires_at>now();
        RETURN COALESCE(result,jsonb_build_object('text','Отчёт недоступен. Запроси /report day.'));
    ELSIF op='snapshot' THEN
        RETURN office_report(src,p_job,(req->>'weekly')::boolean,(req->>'fixture')::boolean,
            ARRAY(SELECT value::bigint FROM jsonb_array_elements_text(req->'checked')));
    END IF;

    IF src.event->>'kind'='report' THEN
        SELECT weekday IS NOT NULL INTO weekly FROM schedules WHERE id=(src.event->>'schedule_id')::bigint
           AND purpose='report' AND enabled AND space_id=src.memory_id AND active_space(schedules);
        IF NOT FOUND THEN
            RETURN jsonb_build_object('text','Расписание отключено.');
        END IF;
        cmd := '/report';
    ELSIF cmd='/report' THEN
        IF args NOT IN ('','day','week') THEN
            RETURN jsonb_build_object('text','Выбери /report day или /report week.');
        END IF;
        weekly := args='week';
    END IF;

    IF cmd IN ('/report','/sync') THEN
        SELECT jsonb_agg(to_jsonb(w) ORDER BY checked_at NULLS FIRST,job_id) INTO result
            FROM (SELECT * FROM work_items WHERE space_id=src.memory_id AND service<>'calendar'
                  AND remote_id IS NOT NULL AND NOT service=ANY(cfg.disabled)
                  ORDER BY checked_at NULLS FIRST,job_id LIMIT 40) w;
        RETURN jsonb_build_object('items',COALESCE(result,'[]'),'weekly',weekly,'report',cmd='/report');
    ELSIF cmd='/move' THEN
        parts := regexp_match(args,'^([a-zA-Z0-9_-]{1,48}) (idea|planned|doing|done)$');
        SELECT * INTO item FROM work_items WHERE space_id=src.memory_id AND task_key=parts[1] AND service<>'calendar';
        IF NOT FOUND OR item.remote_id IS NULL THEN
            RETURN jsonb_build_object('text','Проверь ключ и стадию. Пример — /move atlas-1 doing. Для сверки — /sync.');
        END IF;
        IF item.service=ANY(cfg.disabled) OR req->'targets'->>item.service IS DISTINCT FROM item.target THEN
            RETURN jsonb_build_object('text','Сервис выключен, изменился адресат или запись запрещена.');
        END IF;
        -- A reclaimed move job may read back the current stage, never issue a second write.
        INSERT INTO external_operations VALUES (p_job,item.service||'.move',item.remote_id,'unknown')
            ON CONFLICT DO NOTHING;
        previous_write := NOT FOUND;
        RETURN jsonb_build_object('item',to_jsonb(item),'move',CASE WHEN NOT previous_write THEN parts[2] END);
    ELSIF cmd IN ('/sheet','/drive','/figma') THEN
        IF (cmd='/sheet' AND args ~ '^[A-Za-z]{1,3}[1-9][0-9]{0,5}(:[A-Za-z]{1,3}[1-9][0-9]{0,5})?$') OR
            (cmd<>'/sheet' AND args ~ '^[A-Za-z0-9_-]{1,128}$') THEN
            RETURN jsonb_build_object('service',CASE WHEN cmd='/sheet' THEN 'sheets' ELSE substr(cmd,2) END,'value',args);
        END IF;
        RETURN jsonb_build_object('text','Примеры — /sheet A1:B5, /drive ID, /figma KEY.');
    END IF;

    parts := regexp_split_to_array(args,' *\| *');
    IF cmd='/task' THEN
        IF cardinality(parts)<>6 OR parts[1] !~ '^[a-zA-Z0-9_-]{1,48}$' OR length(parts[2]) NOT BETWEEN 1 AND 120
          OR length(parts[3]) NOT BETWEEN 1 AND 800 OR length(parts[4]) NOT BETWEEN 1 AND 500
          OR parts[5] NOT IN ('low','normal','high') OR parts[6] !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
          OR NOT pg_input_is_valid(parts[6],'date') THEN
            RETURN jsonb_build_object('text','/task ключ | название | описание | критерии готовности | high | 2030-01-30');
        END IF;
        chosen := cfg.board;
    ELSIF cmd='/event' THEN
        IF cardinality(parts)<>4 OR parts[1] !~ '^[a-zA-Z0-9_-]{1,48}$' OR length(parts[2]) NOT BETWEEN 1 AND 120
          OR parts[3] !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:00Z$'
          OR parts[4] !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:00Z$'
          OR NOT pg_input_is_valid(parts[3],'timestamptz') OR NOT pg_input_is_valid(parts[4],'timestamptz')
          OR parts[4]<=parts[3] THEN
            RETURN jsonb_build_object('text','/event ключ | название | 2030-01-30T12:00:00Z | 2030-01-30T13:00:00Z');
        END IF;
        chosen := 'calendar';
    ELSE
        RETURN jsonb_build_object('text','Список команд — /services.');
    END IF;

    SELECT * INTO item FROM work_items WHERE space_id=src.memory_id AND task_key=parts[1];
    IF FOUND THEN
        IF item.fields<>parts THEN
            RETURN jsonb_build_object('text','Этот ключ уже занят другой задачей или событием.');
        END IF;
        IF item.link IS NOT NULL THEN
            RETURN jsonb_build_object('text',CASE WHEN item.target LIKE 'fixture/%' THEN 'Демо · ' ELSE '' END||
                'Уже зарегистрировано · '||item.service||E'\n'||item.link);
        END IF;
        IF item.service IN ('notion','trello') THEN
            RETURN jsonb_build_object('text','Статус неизвестен. Проверь доску вручную. Создание с этим ключом заблокировано.');
        END IF;
        RETURN jsonb_build_object('item',to_jsonb(item),'fresh',false);
    END IF;
    IF chosen=ANY(cfg.disabled) OR NOT req->'targets' ? chosen THEN
        RETURN jsonb_build_object('text','Сервис выключен или запись запрещена. Проверь /services.');
    END IF;
    INSERT INTO work_items(job_id,space_id,service,task_key,fields,target)
        VALUES(p_job,src.memory_id,chosen,parts[1],parts,req->'targets'->>chosen)
        ON CONFLICT DO NOTHING RETURNING * INTO item;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('text','Задача уже регистрируется. Проверь /sync.');
    END IF;
    INSERT INTO external_operations VALUES (p_job,chosen||'.create',NULL,'unknown');
    RETURN jsonb_build_object('item',to_jsonb(item),'fresh',true);
END $$;

INSERT INTO atlas_migrations(version) VALUES (15);
\endif
COMMIT;
