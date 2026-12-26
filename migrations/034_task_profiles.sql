BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=34) AS installed \gset
\if :installed
\else

-- Resolve all non-chat routes at admission. A later model decision may select
-- a task, but cannot select a destination or inherit a newly granted route.
ALTER TABLE updates ADD COLUMN task_profiles jsonb NOT NULL DEFAULT '{}';

CREATE FUNCTION capture_task_profiles() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    SELECT COALESCE(jsonb_object_agg(task,profile) FILTER (WHERE profile IS NOT NULL),'{}')
      INTO NEW.task_profiles
      FROM (SELECT task,provider_for_task(NEW.bot_id,NEW.owner_id,task) AS profile
            FROM provider_routes WHERE bot_id=NEW.bot_id AND owner_id=NEW.owner_id AND task<>'chat') routes;
    RETURN NEW;
END $$;
CREATE TRIGGER pin_task_profiles BEFORE INSERT ON updates
    FOR EACH ROW EXECUTE FUNCTION capture_task_profiles();

-- Changing the default does not invalidate already queued work. Disabling a
-- profile or revoking its credential does.
CREATE FUNCTION active_task_profiles(src updates) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT COALESCE(jsonb_object_agg(r.key,r.value),'{}')
    FROM jsonb_each(src.task_profiles) r JOIN provider_profiles p
      ON p.bot_id=src.bot_id AND p.owner_id=src.owner_id AND p.id=(r.value->>'id')::uuid
      AND p.enabled AND p.settings->>'secret_ref'=r.value->>'secret_ref';
$$;

CREATE TABLE dialog_steps (
    job_id bigint REFERENCES jobs ON DELETE CASCADE,
    ordinal integer CHECK (ordinal BETWEEN 1 AND 4),
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    step jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (job_id,ordinal)
);

CREATE FUNCTION forget_dialog_steps() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM dialog_steps WHERE space_id=NEW.id;
    RETURN NEW;
END $$;
CREATE TRIGGER forget_steps AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION forget_dialog_steps();

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_steps;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_steps();
    DELETE FROM dialog_steps WHERE created_at<now()-interval '24 hours';
END $$;

INSERT INTO atlas_migrations(version) VALUES (34);
\endif
COMMIT;
