BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=20) AS installed \gset
\if :installed
\else

ALTER TABLE schedules ADD COLUMN owner_paused boolean NOT NULL DEFAULT false
    CHECK (NOT (enabled AND owner_paused));

-- Replacing a schedule or removing its scope invalidates its old resume button.
CREATE FUNCTION invalidate_schedule_pause() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF OLD.owner_paused THEN
        NEW.owner_paused := false;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER invalidate_pause BEFORE UPDATE OF enabled,space_id ON schedules
    FOR EACH ROW EXECUTE FUNCTION invalidate_schedule_pause();

CREATE FUNCTION running_button(caption text,op text,number bigint) RETURNS jsonb
LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_array(jsonb_build_object('text',caption,'action','running_menu',
        'selection',jsonb_build_object('op',op,'number',number)))
$$;

CREATE FUNCTION running_history(task schedules,amount integer) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT COALESCE(string_agg(format('%s · %s · %s',
        to_char(r.planned_at AT TIME ZONE task.zone,'DD.MM.YYYY HH24:MI'),
        CASE r.origin WHEN 'manual' THEN 'вручную' WHEN 'market' THEN 'по событию' ELSE 'по времени' END,
        CASE WHEN r.skipped THEN 'пропущено'
             WHEN r.state='succeeded' AND r.status<>0 THEN 'ошибка инструмента '||r.status
             WHEN r.state='succeeded' AND task.purpose='automation' AND r.status IS NULL THEN 'инструмент недоступен'
             WHEN r.state='succeeded' THEN 'выполнено'
             WHEN r.state='running' THEN 'в работе'
             WHEN r.state='queued' THEN 'в очереди'
             ELSE r.state||' · '||r.reason END),E'\n' ORDER BY r.planned_at DESC),'запусков ещё нет')
      FROM (SELECT sr.planned_at,sr.origin,sr.skipped,j.state,j.reason,c.status
            FROM schedule_runs sr LEFT JOIN jobs j ON j.id=sr.job_id LEFT JOIN tool_calls c ON c.job_id=j.id
            WHERE sr.schedule_id=task.id ORDER BY sr.planned_at DESC LIMIT amount) r
$$;

CREATE FUNCTION running_card(task schedules,model_name text) RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
    reason text;
    source_name text;
    tool jsonb;
    due text;
BEGIN
    IF task.purpose='automation' THEN
        SELECT definition->'entry' INTO tool FROM automation_versions
            WHERE job_id=task.active_version AND space_id=task.space_id AND approved_at IS NOT NULL;
        source_name := COALESCE(tool->>'tool','версия не найдена');
        IF tool IS NULL OR EXISTS (SELECT FROM module_decisions d WHERE d.bot_id=task.bot_id
            AND d.owner_id=task.owner_id AND d.module=tool->>'module' AND NOT d.enabled) THEN
            reason := 'версия или модуль отключены';
        END IF;
    ELSIF task.purpose='edition' THEN
        SELECT 'редакция · источников '||jsonb_array_length(news_feeds(task.space_id,c)),
          CASE WHEN c.paused THEN 'пауза канала'
               WHEN news_feeds(task.space_id,c)='[]'::jsonb THEN 'нет разрешённых источников' END
          INTO source_name,reason FROM channel_policies c WHERE c.schedule_id=task.id;
    ELSIF task.purpose='report' THEN
        source_name := 'отчёт по задачам и публикациям';
    ELSIF task.purpose IN ('digest','goal') THEN
        source_name := 'цель и память проекта';
        IF task.purpose='goal' AND NOT EXISTS (SELECT FROM memory_spaces WHERE id=task.space_id AND notes ? 'goal') THEN
            reason := 'цель удалена';
        END IF;
    ELSIF task.kind='market' THEN
        source_name := 'рыночное событие · '||task.market_event;
        reason := 'источник рынка не подключён';
    ELSE
        source_name := 'личное напоминание';
    END IF;
    IF task.owner_paused THEN
        reason := 'пауза владельца';
    ELSIF NOT task.enabled THEN
        reason := 'расписание отключено';
    ELSIF task.held_at IS NOT NULL THEN
        reason := 'отложено до выхода из тихих часов';
    END IF;
    due := CASE WHEN NOT task.enabled THEN 'не назначен'
                WHEN task.kind='market' AND task.resume_at IS NULL THEN 'по событию'
                ELSE to_char(COALESCE(task.resume_at,task.next_at) AT TIME ZONE task.zone,'DD.MM.YYYY HH24:MI')||' '||task.zone END;
    RETURN format(E'#%s · %s\nСледующий запуск — %s\nПоследний — %s\nИсточник — %s\nМодель чата — %s. Запуск без модели.\nСостояние — %s',
        task.id,left(task.message,64),due,running_history(task,1),COALESCE(source_name,'не подключён'),
        COALESCE(left(model_name,70),'не задана'),COALESCE(reason,'активно'));
END $$;

CREATE FUNCTION running_command(src updates,run_id bigint,capacity integer,at_time timestamptz)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    spec jsonb;
    op text := 'list';
    target text;
    task schedules;
    cfg schedule_settings;
    model_name text;
    page int := 0;
    count_rows int := 0;
    fields text[] := regexp_split_to_array(src.event->>'text',' +');
    summary text := '';
    buttons jsonb := '[]';
    new_time time;
    tip text;
BEGIN
    SELECT zone INTO cfg.zone FROM schedule_settings WHERE bot_id=src.bot_id AND owner_id=src.owner_id FOR UPDATE;
    SELECT profile->>'model' INTO model_name FROM chat_profiles WHERE bot_id=src.bot_id AND owner_id=src.owner_id;
    IF src.event->>'kind'='callback' THEN
        SELECT b.selection INTO spec FROM buttons b JOIN topics t ON b.job_id=t.current_menu
            WHERE t.bot_id=src.bot_id AND t.owner_id=src.owner_id AND t.topic_id=src.topic_id
              AND b.token::text=src.event->>'button' AND b.action='running_menu' AND b.reserved_by=run_id
              AND b.used_at IS NULL AND b.expires_at>now() FOR UPDATE OF b,t;
        IF NOT FOUND THEN
            RETURN jsonb_build_object('text','Меню устарело. Открой /running.');
        END IF;
        op := spec->>'op';
        IF op='list' THEN
            page := (spec->>'number')::int;
        ELSE
            target := spec->>'number';
        END IF;
    ELSIF fields[1]='/retime' THEN
        op := 'set';
        target := fields[2];
    ELSIF fields[1]='/running' AND fields[2] IS NOT NULL THEN
        op := 'open';
        target := fields[2];
    END IF;

    IF op='list' THEN
        FOR task IN SELECT * FROM schedules s WHERE (s.bot_id,s.owner_id,s.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
                AND s.kind<>'once' AND (s.enabled OR s.owner_paused) AND active_space(s)
                AND (s.space_id IS NULL OR s.space_id=src.memory_id)
                ORDER BY s.id LIMIT 5 OFFSET page*4 LOOP
            count_rows := count_rows+1;
            IF count_rows>4 THEN
                buttons := buttons||running_button('Дальше','list',page+1);
                EXIT;
            END IF;
            summary := summary||E'\n\n'||running_card(task,model_name);
            buttons := buttons||running_button('Управление #'||task.id,'open',task.id);
        END LOOP;
        IF page>0 THEN
            buttons := buttons||running_button('Назад','list',page-1);
        END IF;
        IF count_rows<>1 OR page>0 THEN
            RETURN jsonb_build_object('text','Регулярные задания этой темы'||
                CASE WHEN count_rows=0 THEN E'\nЗаданий нет. Создай /daily или /automate.' ELSE summary END,'buttons',buttons);
        END IF;
        target := buttons#>>'{0,selection,number}';
        op := 'open';
        summary := '';
        buttons := '[]';
    END IF;

    SELECT * INTO task FROM schedules s WHERE s.id::text=target AND s.kind<>'once'
      AND (s.bot_id,s.owner_id,s.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
      AND active_space(s) AND (s.space_id IS NULL OR s.space_id=src.memory_id) FOR UPDATE;
    IF NOT FOUND OR (NOT task.enabled AND NOT task.owner_paused AND op NOT IN ('history','open')) THEN
        RETURN jsonb_build_object('text','Расписание недоступно в этой теме. Открой /running.');
    END IF;

    IF op='run' AND task.enabled THEN
        IF task.purpose='edition' AND EXISTS (SELECT FROM channel_policies WHERE schedule_id=task.id AND paused) THEN
            summary := 'Канал на паузе.';
        ELSIF dispatch_reminder(task,src.received_at,'manual',false,capacity) THEN
            summary := CASE WHEN task.purpose='edition' THEN 'Запрошен ручной черновик. Отправки нет.'
                            ELSE 'Запуск поставлен в очередь.' END;
        ELSE
            summary := 'Задание пропущено. Проверь источник и историю.';
        END IF;
    ELSIF op='pause' AND task.enabled THEN
        UPDATE schedules SET owner_paused=true,enabled=false,held_at=NULL,resume_at=NULL WHERE id=task.id
            RETURNING * INTO task;
    ELSIF op='resume' AND task.owner_paused THEN
        IF (SELECT count(*) FROM schedules WHERE bot_id=src.bot_id AND owner_id=src.owner_id AND enabled)>=24
           OR (task.purpose='automation' AND NOT EXISTS (SELECT FROM automation_versions WHERE job_id=task.active_version
               AND space_id=src.memory_id AND approved_at IS NOT NULL))
           OR (task.purpose='edition' AND NOT EXISTS (SELECT FROM channel_policies WHERE schedule_id=task.id))
           OR (task.space_id IS NOT NULL AND EXISTS (SELECT FROM schedules s WHERE s.space_id=task.space_id
               AND s.purpose=task.purpose AND s.message=task.message AND s.enabled)) THEN
            RETURN jsonb_build_object('text','Проверь действующие версии и свободное место через /schedule.');
        END IF;
        UPDATE schedules SET enabled=true,owner_paused=false,zone=cfg.zone,
            next_at=next_daily(cfg.zone,local_time,at_time) WHERE id=task.id RETURNING * INTO task;
        summary := 'Возобновлено без запуска пропущенных заданий.';
    ELSIF op IN ('edit','set') THEN
        tip := '/retime '||task.id||CASE WHEN task.kind='market' THEN ' событие' ELSE ' ЧЧ:ММ' END;
        IF op='set' AND cardinality(fields)=3 AND task.kind='daily' AND fields[3] ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' THEN
            new_time := fields[3]::time;
            UPDATE schedules SET local_time=new_time,zone=cfg.zone,held_at=NULL,resume_at=NULL,
                next_at=next_daily(cfg.zone,new_time,at_time) WHERE id=task.id RETURNING * INTO task;
            summary := 'Новое время — '||fields[3]||' '||cfg.zone;
        ELSIF op='set' AND cardinality(fields)=3 AND task.kind='market' AND fields[3] ~ '^[a-z][a-z0-9_.-]{0,47}$' THEN
            UPDATE schedules SET market_event=fields[3],held_at=NULL,resume_at=NULL
                WHERE id=task.id RETURNING * INTO task;
            summary := 'Событие изменено.';
        ELSE
            summary := 'Отправь команду с новым значением — '||tip;
        END IF;
    ELSIF op='history' THEN
        summary := 'Последние запуски · '||task.zone||E'\n'||running_history(task,8);
    END IF;
    IF task.enabled THEN
        buttons := running_button('Выполнить сейчас','run',task.id)||running_button('Изменить','edit',task.id)
                   ||running_button('Пауза','pause',task.id);
    ELSIF task.owner_paused THEN
        buttons := running_button('Возобновить','resume',task.id)||running_button('Изменить','edit',task.id);
    END IF;
    buttons := buttons||running_button('История','history',task.id)||running_button('Все задания','list',0);
    RETURN jsonb_build_object('text',concat_ws(E'\n\n',NULLIF(summary,''),running_card(task,model_name)),'buttons',buttons);
EXCEPTION WHEN raise_exception THEN
    IF SQLERRM='queue_full' THEN
        RETURN jsonb_build_object('text','Очередь заполнена. Повтори запуск позже.');
    END IF;
    RAISE;
END $$;

-- A manual request for a scheduled edition must follow the manual draft path,
-- even when automatic publication was enabled for clock-triggered editions.
CREATE FUNCTION manual_edition() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT FROM schedules WHERE id=NEW.schedule_id AND purpose='edition') THEN
        UPDATE updates u SET event=(u.event-'planned_at')||'{"kind":"text","text":"/post new"}'::jsonb
            FROM jobs j WHERE j.id=NEW.job_id AND (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
            AND u.event->>'kind'='edition';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER manual_edition_draft AFTER INSERT ON schedule_runs
    FOR EACH ROW WHEN (NEW.origin='manual' AND NOT NEW.skipped) EXECUTE FUNCTION manual_edition();

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_running;
CREATE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,
                              p_reply jsonb,p_ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    src updates;
BEGIN
    IF p_reply ? 'running_limit' THEN
        SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
          JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
          JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
          WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
            AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j,t;
        IF FOUND THEN
            p_reply := running_command(src,p_job,(p_reply->>'running_limit')::int,now());
            UPDATE updates SET memory_data=true WHERE bot_id=p_bot AND update_id=src.update_id;
        ELSE
            p_reply := jsonb_build_object('text','Контекст изменился. Открой /running.');
        END IF;
    END IF;
    RETURN finish_before_running(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
END $$;

INSERT INTO atlas_migrations(version) VALUES (20);
\endif
COMMIT;
