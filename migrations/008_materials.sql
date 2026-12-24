BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=8) AS installed \gset
\if :installed
\else

CREATE TABLE model_usage (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    attempt integer NOT NULL,
    input_tokens bigint,
    output_tokens bigint,
    cost_microusd bigint,
    estimated boolean NOT NULL DEFAULT true,
    started_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE materials (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    caption text NOT NULL,
    facts jsonb NOT NULL CHECK (jsonb_typeof(facts)='array'),
    filename text,
    content bytea CHECK (octet_length(content)<=5*1024*1024),
    saved boolean NOT NULL DEFAULT false,
    expires_at timestamptz NOT NULL DEFAULT now()+interval '24 hours'
);
CREATE INDEX material_owner ON materials(space_id,job_id DESC);
CREATE INDEX material_expiry ON materials(expires_at);

-- enqueue already serializes acceptance per bot and lane. A late part after
-- dispatch opens a fresh batch rather than modifying in-flight worker input.
ALTER TABLE jobs ADD COLUMN album_parent bigint REFERENCES jobs;
CREATE INDEX album_members ON jobs(album_parent) WHERE album_parent IS NOT NULL;
CREATE FUNCTION join_album() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    incoming updates;
    leader bigint;
BEGIN
    SELECT * INTO STRICT incoming FROM updates
        WHERE bot_id=NEW.bot_id AND update_id=NEW.update_id;
    IF incoming.memory_id IS NULL OR NOT incoming.event ? 'media_group_id' THEN
        RETURN NEW;
    END IF;

    SELECT j.id INTO leader FROM jobs j JOIN updates u USING(bot_id,update_id)
        WHERE j.bot_id=NEW.bot_id AND j.state='queued' AND NOT j.fast AND j.album_parent IS NULL
          AND u.memory_id=incoming.memory_id AND u.memory_generation=incoming.memory_generation
          AND u.profile_revision=incoming.profile_revision
          AND u.event->>'media_group_id'=incoming.event->>'media_group_id'
          AND u.received_at>now()-interval '5 seconds'
        ORDER BY j.id DESC LIMIT 1 FOR UPDATE OF j;
    IF FOUND THEN
        IF (SELECT count(*) FROM jobs WHERE album_parent=leader)>=10 THEN
            NEW.state := 'failed';
            NEW.reason := 'album_limit';
            RETURN NEW;
        END IF;
        UPDATE jobs SET available_at=clock_timestamp()+interval '800 milliseconds' WHERE id=leader;
        NEW.album_parent := leader;
        NEW.state := 'succeeded';
        NEW.reason := 'album_joined';
    ELSE
        NEW.available_at := clock_timestamp()+interval '800 milliseconds';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER album_group BEFORE INSERT ON jobs FOR EACH ROW EXECUTE FUNCTION join_album();

CREATE FUNCTION material_input(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object(
        'parts',COALESCE((SELECT jsonb_agg(part.event ORDER BY (part.event->>'message_id')::bigint)
            FROM jobs a JOIN updates part USING(bot_id,update_id)
            WHERE (a.id=j.id OR a.album_parent=j.id) AND part.memory_id=u.memory_id
                AND part.owner_id=p_owner AND part.event ? 'file_id'),'[]'::jsonb),
        'previous', (SELECT jsonb_build_object('id',m.job_id,'facts',m.facts,'saved',m.saved)
            FROM materials m WHERE m.space_id=u.memory_id AND m.expires_at>now() AND m.job_id<p_job
            ORDER BY job_id DESC LIMIT 1)
    ) FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces s ON s.id=u.memory_id AND s.generation=u.memory_generation
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now();
$$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_materials;
CREATE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,
                              p_reply jsonb,p_ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    item jsonb := p_reply->'material';
    usage jsonb := p_reply->'usage';
    scope bigint;
    method text;
BEGIN
    IF item IS NOT NULL OR p_reply ? 'save' THEN
        SELECT s.id INTO scope FROM jobs j JOIN updates u USING(bot_id,update_id)
          JOIN memory_spaces s ON s.id=u.memory_id AND s.generation=u.memory_generation
          WHERE j.bot_id=p_bot AND u.owner_id=p_owner AND j.id=p_job
          FOR UPDATE OF s;
        IF NOT FOUND THEN
            RETURN finish_before_materials(p_bot,p_owner,p_job,p_attempt,
                jsonb_build_object('text','Контекст изменился. Пришли материал заново.'),p_ttl);
        END IF;
        IF p_reply ? 'save' THEN
            PERFORM 1 FROM materials WHERE job_id=(p_reply->>'save')::bigint
                AND space_id=scope AND expires_at>now() FOR UPDATE;
            IF NOT FOUND THEN
                RETURN finish_before_materials(p_bot,p_owner,p_job,p_attempt,
                    jsonb_build_object('text','Срок хранения материала истёк.'),p_ttl);
            END IF;
        END IF;
    END IF;

    IF NOT finish_before_materials(p_bot,p_owner,p_job,p_attempt,p_reply-'material'-'usage',p_ttl) THEN
        RETURN false;
    END IF;
    IF usage IS NOT NULL THEN
        UPDATE model_usage SET input_tokens=(usage->>'input')::bigint,output_tokens=(usage->>'output')::bigint,
            cost_microusd=(usage->>'microusd')::bigint,estimated=(usage->>'estimated')::boolean
          WHERE job_id=p_job AND attempt=p_attempt;
    END IF;
    IF p_reply ? 'save' THEN
        UPDATE materials SET saved=true,expires_at=now()+interval '90 days'
          WHERE job_id=(p_reply->>'save')::bigint AND space_id=scope;
    END IF;
    IF item IS NOT NULL THEN
        INSERT INTO materials(job_id,space_id,caption,facts,filename,content)
            VALUES (p_job,scope,item->>'caption',item->'facts',item->>'name',decode(item->>'data','base64'));
        IF item ? 'data' THEN
            method := CASE WHEN item->>'kind'='photo' THEN 'local.sendPhoto' ELSE 'local.sendDocument' END;
            UPDATE outbox SET kind=method,payload=(payload-'text')||jsonb_build_object('caption',payload->>'text')
              WHERE job_id=p_job AND kind='local.sendMessage';
            UPDATE external_operations SET operation=method WHERE job_id=p_job AND operation='local.sendMessage';
        END IF;
    END IF;
    RETURN true;
END $$;

-- Also redact cached replies on profile deletion or explicit memory clearing.
CREATE FUNCTION redact_material() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE outbox SET payload=payload-'text'-'caption',delivery_after=NULL
        WHERE job_id=OLD.job_id AND kind IN ('local.sendMessage','local.sendPhoto','local.sendDocument');
    UPDATE updates u SET event=u.event-'file_id'-'file_name'-'text' FROM jobs j
        WHERE (j.bot_id,j.update_id)=(u.bot_id,u.update_id) AND (j.id=OLD.job_id OR j.album_parent=OLD.job_id);
    RETURN OLD;
END $$;
CREATE TRIGGER material_redaction BEFORE DELETE ON materials FOR EACH ROW EXECUTE FUNCTION redact_material();

CREATE FUNCTION clear_temporary_materials() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM materials WHERE space_id=NEW.id AND NOT saved;
    RETURN NEW;
END $$;
CREATE TRIGGER clear_materials AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION clear_temporary_materials();

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_materials;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_materials();
    UPDATE updates u SET event=u.event-'file_id'-'file_name'-'text' FROM jobs j
        WHERE (j.bot_id,j.update_id)=(u.bot_id,u.update_id) AND u.received_at<=now()-interval '24 hours'
          AND u.event ? 'file_id' AND j.state IN ('succeeded','cancelled','failed');
    DELETE FROM materials WHERE expires_at<=now();
END $$;

INSERT INTO atlas_migrations(version) VALUES (8);
\endif
COMMIT;
