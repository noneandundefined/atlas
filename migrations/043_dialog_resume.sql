BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=43) AS installed \gset
\if :installed
\else

-- The job owns one billed segment. A clarification starts another segment
-- linked to the same root. Calling is an uncertainty fence, never a retry point.
CREATE TABLE dialog_runs (
    job_id bigint PRIMARY KEY REFERENCES jobs ON DELETE CASCADE,
    root_id bigint NOT NULL REFERENCES jobs,
    parent_id bigint UNIQUE REFERENCES jobs,
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    phase text NOT NULL CHECK (phase IN ('ready','calling','waiting','continued','done','cancelled')),
    data jsonb NOT NULL,
    changed_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE FUNCTION clear_dialog_runs() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM dialog_runs WHERE space_id=NEW.id;
    RETURN NEW;
END $$;
CREATE TRIGGER clear_dialog_runs AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION clear_dialog_runs();

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_resume;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_resume();
    DELETE FROM dialog_runs WHERE changed_at<now()-interval '24 hours';
END $$;

CREATE FUNCTION dialog_transition(b bigint,o bigint,jid bigint,attempt_no integer,op text,payload jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    run dialog_runs;
    previous dialog_runs;
    parent bigint;
    initial jsonb;
    ordinal integer;
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.attempt=attempt_no
        AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j;
    IF NOT FOUND THEN
        RETURN '{"blocked":true}';
    END IF;
    SELECT * INTO run FROM dialog_runs WHERE job_id=jid FOR UPDATE;
    IF op='open' THEN
        IF FOUND THEN
            IF run.phase<>'ready' THEN
                RETURN '{"unknown":true}';
            END IF;
            UPDATE model_usage SET attempt=attempt_no WHERE job_id=jid;
            RETURN run.data;
        END IF;
        parent := (src.event->>'prompt_id')::bigint;
        IF parent IS NOT NULL THEN
            SELECT d.* INTO previous FROM dialog_runs d JOIN jobs j ON j.id=d.job_id
              JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
              JOIN prompts p ON p.job_id=d.job_id JOIN topics t ON t.current_menu=d.job_id
              WHERE d.job_id=parent AND d.phase='waiting' AND d.space_id=src.memory_id
                AND (t.bot_id,t.owner_id,t.topic_id)=(b,o,src.topic_id) AND u.profile_revision=src.profile_revision
                AND u.memory_generation=src.memory_generation AND p.action='dialog_argument' AND p.expires_at>now()
                AND j.state='succeeded' FOR UPDATE OF d;
            IF NOT FOUND THEN
                RETURN '{"blocked":true}';
            END IF;
            initial := previous.data-'usage';
        ELSE
            initial := jsonb_build_object('query',src.event->>'text','steps','[]'::jsonb);
        END IF;

        INSERT INTO model_usage(job_id,attempt) VALUES(jid,attempt_no) ON CONFLICT DO NOTHING;
        IF NOT FOUND THEN
            RETURN '{"unknown":true}';
        END IF;
        IF parent IS NOT NULL THEN
            UPDATE dialog_runs SET phase='continued',changed_at=clock_timestamp() WHERE job_id=parent;
        END IF;
        INSERT INTO dialog_runs(job_id,root_id,parent_id,space_id,phase,data)
            VALUES(jid,COALESCE(previous.root_id,jid),parent,src.memory_id,'ready',initial);
        UPDATE updates SET memory_data=true WHERE (bot_id,update_id)=(b,src.update_id);
        RETURN initial;
    END IF;

    IF run.job_id IS NULL OR run.space_id<>src.memory_id THEN
        RETURN '{"blocked":true}';
    END IF;
    IF op='calling' AND run.phase='ready' THEN
        UPDATE dialog_runs SET phase='calling',changed_at=clock_timestamp() WHERE job_id=jid;
    ELSIF op IN ('ready','waiting') AND run.phase IN ('ready','calling') THEN
        ordinal := jsonb_array_length(payload->'steps');
        IF ordinal NOT BETWEEN 0 AND 4 OR (op='ready' AND ordinal<>jsonb_array_length(run.data->'steps')+1) THEN
            RETURN '{"blocked":true}';
        END IF;
        IF op='ready' THEN
            INSERT INTO dialog_steps(job_id,ordinal,space_id,step)
                VALUES(jid,ordinal,src.memory_id,payload->'steps'->(ordinal-1));
        END IF;
        UPDATE dialog_runs SET phase=op,data=payload,changed_at=clock_timestamp() WHERE job_id=jid;
    ELSE
        RETURN '{"blocked":true}';
    END IF;
    RETURN '{"ok":true}';
END $$;

CREATE FUNCTION finish_dialog_run() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE dialog_runs SET phase=CASE WHEN NEW.state='succeeded' THEN 'done' ELSE 'cancelled' END,
      changed_at=clock_timestamp() WHERE job_id=NEW.id AND (phase<>'waiting' OR NEW.state<>'succeeded');
    RETURN NEW;
END $$;
CREATE TRIGGER finish_dialog_run AFTER UPDATE OF state ON jobs FOR EACH ROW
    WHEN (NEW.state IN ('succeeded','cancelled','failed','unknown')) EXECUTE FUNCTION finish_dialog_run();

INSERT INTO atlas_migrations(version) VALUES (43);
\endif
COMMIT;
