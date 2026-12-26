BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=44) AS installed \gset
\if :installed
\else

-- A prompt never grants access to the project or the providers. Compare both
-- snapshots again when the new job actually runs, including after a restart.
ALTER TABLE prompts ADD COLUMN resumed_by bigint UNIQUE REFERENCES jobs;

CREATE FUNCTION close_waiting_dialog() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE dialog_runs SET phase='cancelled',changed_at=clock_timestamp()
      WHERE job_id=OLD.current_menu AND phase='waiting';
    RETURN NEW;
END $$;
CREATE TRIGGER close_waiting_dialog AFTER UPDATE OF current_menu ON topics FOR EACH ROW
    WHEN (OLD.current_menu IS NOT NULL AND NEW.current_menu IS DISTINCT FROM OLD.current_menu)
    EXECUTE FUNCTION close_waiting_dialog();

ALTER FUNCTION enqueue(bigint,bigint,jsonb,integer) RENAME TO enqueue_before_zone;
CREATE FUNCTION enqueue(p_bot bigint,p_owner bigint,p_event jsonb,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    original text;
BEGIN
    IF p_event->>'kind'='text' AND p_event ? 'prompt_id' THEN
        SELECT u.event->>'text' INTO original FROM prompts p JOIN jobs j ON j.id=p.job_id
          JOIN updates u USING(bot_id,update_id) JOIN topics t ON t.current_menu=j.id
          WHERE p.job_id=(p_event->>'prompt_id')::bigint AND p.action='learn_zone'
            AND (t.bot_id,t.owner_id,t.topic_id)=(p_bot,p_owner,(p_event->>'topic_id')::bigint)
            AND p.expires_at>now() AND j.state='succeeded';
        IF FOUND AND original IS NOT NULL THEN
            p_event := p_event||jsonb_build_object('text',original,'requested_zone',p_event->>'text');
        END IF;
    END IF;
    RETURN enqueue_before_zone(p_bot,p_owner,p_event,p_limit);
END $$;

CREATE FUNCTION learning_request(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,selection jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    plan jsonb := learning_input(p_bot,p_owner,p_job,p_attempt,selection);
    src updates;
    previous prompts;
    zone_name text;
    prompt jsonb;
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j;
    IF NOT FOUND THEN
        RETURN '{"text":"Задание остановлено."}';
    END IF;
    zone_name := src.event->>'requested_zone';
    IF plan->'assignment' IS DISTINCT FROM 'true'::jsonb THEN
        IF zone_name IS NOT NULL THEN
            RETURN '{"text":"Материалы или права изменились. Поручение остановлено."}';
        END IF;
        RETURN plan;
    END IF;
    IF zone_name IS NULL AND EXISTS (SELECT FROM schedule_settings WHERE bot_id=p_bot AND owner_id=p_owner) THEN
        RETURN plan;
    END IF;

    UPDATE updates SET memory_data=true WHERE bot_id=p_bot AND update_id=src.update_id;
    prompt := jsonb_build_object('prompt','learn_zone','selection',jsonb_build_object('sources',plan#>'{lesson,sources}'),
        'buttons','[{"text":"Отмена","action":"tool_decline"}]'::jsonb,'text',
        'Какой часовой пояс сохранить для расписания? Ответь «пояс Asia/Yekaterinburg» или «пояс UTC». Продолжу с теми же файлами.');
    IF zone_name IS NULL THEN
        RETURN prompt;
    END IF;

    SELECT p.* INTO previous FROM prompts p JOIN jobs j ON j.id=p.job_id
      JOIN updates u USING(bot_id,update_id) JOIN topics t ON t.current_menu=j.id
      WHERE p.job_id=(src.event->>'prompt_id')::bigint AND p.action='learn_zone' AND p.expires_at>now()
        AND (t.bot_id,t.owner_id,t.topic_id)=(p_bot,p_owner,src.topic_id)
        AND u.memory_id=src.memory_id AND u.memory_generation=src.memory_generation
        AND u.profile_revision=src.profile_revision AND u.task_profiles=src.task_profiles
        AND p.selection->'sources'=plan#>'{lesson,sources}' AND (p.resumed_by IS NULL OR p.resumed_by=p_job)
      FOR UPDATE OF p,t;
    IF NOT FOUND THEN
        RETURN '{"text":"Поручение уже продолжено или контекст изменился. Проверь /progress."}';
    END IF;
    IF NOT (zone_name='UTC' OR zone_name ~ '^[A-Za-z]+/[A-Za-z0-9_+/-]+$')
        OR NOT EXISTS (SELECT FROM pg_timezone_names WHERE name=zone_name) THEN
        RETURN prompt||jsonb_build_object('text','Неизвестный часовой пояс. Попробуй «пояс Asia/Yekaterinburg».');
    END IF;
    INSERT INTO schedule_settings(bot_id,owner_id,zone) VALUES(p_bot,p_owner,zone_name) ON CONFLICT DO NOTHING;
    IF NOT EXISTS (SELECT FROM schedule_settings WHERE bot_id=p_bot AND owner_id=p_owner AND zone=zone_name) THEN
        RETURN '{"text":"Часовой пояс изменился. Проверь /timezone и повтори поручение."}';
    END IF;
    UPDATE prompts SET resumed_by=p_job WHERE job_id=previous.job_id;
    RETURN plan;
END $$;

INSERT INTO atlas_migrations(version) VALUES (44);
\endif
COMMIT;
