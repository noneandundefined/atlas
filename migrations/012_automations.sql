BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=12) AS installed \gset
\if :installed
\else

CREATE TABLE automation_versions (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    name text NOT NULL CHECK (name ~ '^[A-Za-z][A-Za-z0-9_-]{0,31}$'),
    local_time time NOT NULL,
    definition jsonb NOT NULL,
    previous bigint REFERENCES automation_versions ON DELETE SET NULL,
    approved_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    CHECK (definition ?& ARRAY['entry','input'])
);
CREATE INDEX automation_history ON automation_versions(space_id,name,job_id DESC);
CREATE UNIQUE INDEX personal_automation ON schedules(space_id,message)
    WHERE enabled AND purpose='automation';

CREATE FUNCTION forget_automations() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM automation_versions WHERE space_id=NEW.id;
    RETURN NEW;
END $$;
CREATE TRIGGER forget_automations AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION forget_automations();

-- Queued runs bind to the exact approved version, including the input schema,
-- permissions and arguments from its dry run. Never silently upgrade in flight.
CREATE FUNCTION automation_input(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT a.definition FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN schedules s ON s.id=(u.event->>'schedule_id')::bigint
      JOIN automation_versions a ON a.job_id=s.active_version AND a.space_id=s.space_id
      JOIN memory_spaces m ON m.id=s.space_id AND m.generation=u.memory_generation
    WHERE j.bot_id=p_bot AND u.owner_id=p_owner AND j.id=p_job AND j.attempt=p_attempt
      AND j.state='running' AND j.lease_until>now() AND u.event->>'kind'='automation'
      AND (s.bot_id,s.owner_id,s.topic_id,s.space_id)=(p_bot,p_owner,u.topic_id,u.memory_id)
      AND a.approved_at IS NOT NULL AND s.active_version=(u.event->>'version')::bigint
      AND s.enabled AND s.purpose='automation' AND active_space(s);
$$;

CREATE FUNCTION automation_reply(p_source updates,p_job bigint,p_reply jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    command jsonb := p_reply->'automation';
    operation text := command->>'op';
    label text := command->>'name';
    scope bigint := p_source.memory_id;
    draft automation_versions;
    task schedules;
    selected text;
    summary text;
    result jsonb := p_reply-'automation';
    created bigint;
BEGIN
    IF operation='spec' THEN
        summary := 'Нужен инструмент «'||(command->>'tool')||'» для сценария «'||label||'». '||
            'Вход — '||left(command->>'input',200)||'. Ежедневно в '||(command->>'time')||'.';
        PERFORM record_idea(scope,'spec',summary,
            'Реализовать адаптер с проверяемой схемой, минимальными правами и тестом результата без внешней записи.',60,'planned');
        RETURN jsonb_build_object('text','Инструмент недоступен для автоматизации. В /plan сохранена спецификация.'||
             E'\n'||summary||E'\nПриёмка — проверка схемы, прав и пробный запуск без внешних записей.');
    END IF;
    IF operation='list' THEN
        SELECT string_agg('#'||s.id||' · '||a.name||' · версия '||a.job_id||' · '||
              to_char(a.local_time,'HH24:MI')||' · '||(a.definition#>>'{entry,tool}'),E'\n' ORDER BY s.id)
          INTO summary FROM schedules s JOIN automation_versions a ON s.active_version=a.job_id
            WHERE s.space_id=scope AND s.enabled;
        RETURN jsonb_build_object('text',COALESCE(summary,'Активных автоматизаций в проекте нет.')||
            E'\n/automate имя ЧЧ:ММ команда текст\n/rollback имя · /unschedule ID');
    END IF;

    SELECT zone INTO selected FROM schedule_settings
        WHERE bot_id=p_source.bot_id AND owner_id=p_source.owner_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('text','Выбери часовой пояс через /timezone и повтори запрос.');
    END IF;
    IF operation='enable' THEN
        SELECT a.* INTO draft FROM automation_versions a JOIN buttons b ON b.job_id=a.job_id
          WHERE a.space_id=scope AND b.token::text=p_source.event->>'button' AND b.action='auto_enable'
            AND a.approved_at IS NULL AND a.definition->'entry'=command->'entry' FOR UPDATE OF a;
        IF NOT FOUND THEN
            RETURN jsonb_build_object('text','Черновик недоступен. Повтори /automate.');
        END IF;
        label := draft.name;
    END IF;
    SELECT * INTO task FROM schedules WHERE space_id=scope AND enabled AND purpose='automation'
        AND message=label FOR UPDATE;
    IF operation='draft' THEN
        IF NOT EXISTS (SELECT FROM tool_calls t WHERE t.job_id=p_job AND t.preview
            AND t.tool=command#>>'{entry,tool}' AND t.version=command#>>'{entry,version}') OR
           p_reply->>'tool_status' IS DISTINCT FROM '0' THEN
            RETURN jsonb_build_object('text','Нет успешной пробы. Подключение остановлено.');
        END IF;
        INSERT INTO automation_versions(job_id,space_id,name,local_time,definition,previous)
          VALUES (p_job,scope,label,(command->>'time')::time,command-'op',task.active_version);
        RETURN result||jsonb_build_object('text',format(E'Черновик «%s» · ежедневно в %s · %s\n%s\nВход — %s',
                    label,command->>'time',selected,left(result->>'text',2400),command#>>'{input,text}'),
            'buttons',jsonb_build_array(
                jsonb_build_object('text','Подключить','action','auto_enable','selection',command->'entry'),
                jsonb_build_object('text','Отмена','action','auto_cancel')));
    END IF;
    IF operation='rollback' THEN
        IF task.id IS NULL THEN
            RETURN jsonb_build_object('text','Активная автоматизация не найдена.');
        END IF;
        SELECT earlier.* INTO draft FROM automation_versions current_version
          JOIN automation_versions earlier ON earlier.job_id=current_version.previous
          WHERE current_version.job_id=task.active_version AND earlier.space_id=scope
            AND earlier.approved_at IS NOT NULL;
        IF NOT FOUND THEN
            UPDATE schedules SET enabled=false WHERE id=task.id;
            RETURN jsonb_build_object('text','Первую версию отключил. Активных запусков по ней больше не будет.');
        END IF;
    ELSIF operation<>'enable' OR task.active_version IS DISTINCT FROM draft.previous THEN
        RETURN jsonb_build_object('text','Активная версия изменилась. Повтори пробу.');
    END IF;
    IF task.id IS NULL THEN
        created := daily_personal(p_source,'automation',draft.local_time,label,now(),draft.job_id);
        IF created IS NULL THEN
            RETURN jsonb_build_object('text','Достигнут предел расписаний. Сначала отключи лишние.');
        END IF;
    ELSE
        UPDATE schedules SET active_version=draft.job_id,local_time=draft.local_time,held_at=NULL,resume_at=NULL,
              next_at=next_daily(zone,draft.local_time,now()) WHERE id=task.id;
        created := task.id;
    END IF;
    UPDATE automation_versions SET approved_at=COALESCE(approved_at,now()) WHERE job_id=draft.job_id;
    RETURN jsonb_build_object('text',format('%s «%s» · версия %s · расписание #%s. Проверить /automations.',
        CASE WHEN operation='rollback' THEN 'Восстановлено' ELSE 'Подключено' END,label,draft.job_id,created),
        'buttons','[]'::jsonb);
END $$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_automation;
CREATE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,
                              p_reply jsonb,p_ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    source updates;
    answer jsonb;
BEGIN
    IF NOT (p_reply ? 'automation' OR p_reply ? 'automatic_result') THEN
        RETURN finish_before_automation(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
    END IF;
    SELECT u.* INTO STRICT source FROM jobs j JOIN updates u USING(bot_id,update_id)
        WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner;
    PERFORM 1 FROM memory_spaces m JOIN topics t USING(bot_id,owner_id,topic_id,project)
        JOIN chat_profiles c USING(bot_id,owner_id)
        WHERE m.id=source.memory_id AND m.generation=source.memory_generation
          AND (m.bot_id,m.owner_id,m.topic_id)=(p_bot,p_owner,source.topic_id)
          AND c.profile->>'id'=m.provider_id::text FOR UPDATE OF m;
    IF NOT FOUND THEN
        answer := jsonb_build_object('text','Контекст изменился. Открой /automations.');
    ELSIF p_reply ? 'automatic_result' THEN
        answer := p_reply-'automatic_result';
        IF automation_input(p_bot,p_owner,p_job,p_attempt) IS NULL THEN
            answer := jsonb_build_object('text','Версия автоматизации изменилась. Результат не отправлен.');
        END IF;
    ELSE
        answer := automation_reply(source,p_job,p_reply);
    END IF;
    IF NOT finish_before_automation(p_bot,p_owner,p_job,p_attempt,answer,p_ttl) THEN
        RAISE SQLSTATE 'A0102';
    END IF;
    UPDATE updates SET memory_data=true,event=event-'text'
        WHERE bot_id=p_bot AND update_id=source.update_id;
    RETURN true;
EXCEPTION WHEN SQLSTATE 'A0102' THEN
    RETURN finish_before_automation(p_bot,p_owner,p_job,p_attempt,jsonb_build_object('text','Действие устарело.'),p_ttl);
END $$;

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_automation;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_automation();
    DELETE FROM automation_versions a WHERE approved_at IS NULL
        AND created_at<now()-interval '1 day' AND NOT EXISTS (SELECT FROM buttons b WHERE b.job_id=a.job_id);
END $$;

INSERT INTO atlas_migrations(version) VALUES (12);
\endif
COMMIT;
