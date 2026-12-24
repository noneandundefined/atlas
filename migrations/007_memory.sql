BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=7) AS installed \gset
\if :installed
\else

ALTER TABLE topics ADD COLUMN project text NOT NULL DEFAULT 'личное'
    CHECK (length(project) BETWEEN 1 AND 48);

CREATE TABLE memory_spaces (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    topic_id bigint NOT NULL,
    project text NOT NULL,
    provider_id uuid NOT NULL,
    generation bigint NOT NULL DEFAULT 1,
    notes jsonb NOT NULL DEFAULT '{}',
    UNIQUE (bot_id,owner_id,topic_id,project,provider_id),
    FOREIGN KEY (bot_id,owner_id,topic_id) REFERENCES topics,
    FOREIGN KEY (bot_id,owner_id,provider_id) REFERENCES provider_profiles ON DELETE CASCADE
);

ALTER TABLE updates ADD COLUMN memory_id bigint REFERENCES memory_spaces ON DELETE SET NULL;
ALTER TABLE updates ADD COLUMN memory_generation bigint;
ALTER TABLE updates ADD COLUMN memory_data boolean NOT NULL DEFAULT false;

-- Only pending work needs a context when upgrading an existing deployment.
-- Do not import pre-upgrade conversations into model memory.
INSERT INTO memory_spaces(bot_id,owner_id,topic_id,project,provider_id)
    SELECT DISTINCT u.bot_id,u.owner_id,u.topic_id,t.project,p.id
    FROM updates u JOIN jobs j USING(bot_id,update_id)
    JOIN topics t USING(bot_id,owner_id,topic_id)
    JOIN profile_versions v ON (v.bot_id,v.owner_id,v.revision)=(u.bot_id,u.owner_id,u.profile_revision)
    JOIN provider_profiles p ON (p.bot_id,p.owner_id,p.id)=(u.bot_id,u.owner_id,(v.profile->>'id')::uuid)
    WHERE j.state IN ('queued','retry_wait','running','waiting_approval');

UPDATE updates u SET memory_id=m.id, memory_generation=m.generation
    FROM memory_spaces m,profile_versions v,jobs j
    WHERE (m.bot_id,m.owner_id,m.topic_id)=(u.bot_id,u.owner_id,u.topic_id)
      AND (v.bot_id,v.owner_id,v.revision)=(u.bot_id,u.owner_id,u.profile_revision)
      AND m.provider_id=(v.profile->>'id')::uuid
      AND (j.bot_id,j.update_id)=(u.bot_id,u.update_id)
      AND j.state IN ('queued','retry_wait','running','waiting_approval');

CREATE TABLE memory_turns (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    question text NOT NULL,
    answer text NOT NULL,
    expires_at timestamptz NOT NULL DEFAULT now()+interval '30 days'
);
CREATE INDEX memory_recent ON memory_turns(space_id,job_id DESC);
CREATE INDEX memory_expiry ON memory_turns(expires_at);
CREATE INDEX memory_payloads ON updates(memory_id,received_at) WHERE memory_data;

CREATE FUNCTION redact_memory(p_space bigint, p_before timestamptz)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    WITH cleared AS (
        UPDATE updates SET event=event-'text',memory_data=false
          WHERE memory_data AND (p_space IS NULL OR memory_id=p_space) AND received_at<=p_before
          RETURNING bot_id,update_id
    )
    UPDATE outbox o SET payload=(payload-'text'-'rich_message') ||
        CASE WHEN o.delivery_after IS NULL THEN '{}'::jsonb
             ELSE jsonb_build_object('text','Запись памяти удалена.') END
      FROM jobs j JOIN cleared c USING(bot_id,update_id)
      WHERE o.job_id=j.id AND o.kind IN ('local.sendMessage','local.sendMessageDraft','local.sendRichMessageDraft');
END $$;

-- AFTER binding the profile in the earlier BEFORE INSERT trigger (alphabetical
-- order). The worker must not re-read a different project after a switch.
CREATE FUNCTION bind_memory() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    selected uuid;
    project_name text;
BEGIN
    SELECT (v.profile->>'id')::uuid INTO selected FROM profile_versions v
      WHERE (v.bot_id,v.owner_id,v.revision)=(NEW.bot_id,NEW.owner_id,NEW.profile_revision);
    IF selected IS NULL THEN
        RETURN NEW;
    END IF;

    SELECT t.project INTO STRICT project_name FROM topics t
      WHERE (t.bot_id,t.owner_id,t.topic_id)=(NEW.bot_id,NEW.owner_id,NEW.topic_id);

    INSERT INTO memory_spaces(bot_id,owner_id,topic_id,project,provider_id)
        VALUES (NEW.bot_id,NEW.owner_id,NEW.topic_id,project_name,selected) ON CONFLICT DO NOTHING;
    SELECT id,generation INTO STRICT NEW.memory_id,NEW.memory_generation FROM memory_spaces
      WHERE (bot_id,owner_id,topic_id,project,provider_id)=
            (NEW.bot_id,NEW.owner_id,NEW.topic_id,project_name,selected);
    RETURN NEW;
END $$;
CREATE TRIGGER z_memory BEFORE INSERT ON updates FOR EACH ROW EXECUTE FUNCTION bind_memory();

-- A bounded extract of older turns is rebuilt on demand. No summary cache can
-- outlive the source text or cross a project, topic or provider boundary.
CREATE FUNCTION read_memory(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    WITH scope AS (
        SELECT m.* FROM jobs j JOIN updates u USING (bot_id,update_id)
          JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
        WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
          AND j.state='running' AND j.lease_until>now()
          AND (m.bot_id,m.owner_id,m.topic_id)=(u.bot_id,u.owner_id,u.topic_id)
    ), recent AS (
        SELECT t.job_id,t.question,t.answer,row_number() OVER (ORDER BY t.job_id DESC) AS position
        FROM memory_turns t JOIN scope m ON m.id=t.space_id
        WHERE t.job_id<p_job AND t.expires_at>now() ORDER BY t.job_id DESC LIMIT 16
    )
    SELECT jsonb_build_object('id',id,'generation',generation,'project',project,'notes',notes,
        'preview',COALESCE((SELECT jsonb_agg(jsonb_build_object('question',left(question,64),
            'answer',left(answer,64)) ORDER BY job_id) FROM recent WHERE position<=6),'[]'),
        'history',COALESCE((SELECT jsonb_agg(jsonb_build_object('question',left(question,1000),
            'answer',left(answer,1000)) ORDER BY job_id) FROM recent WHERE position<=6),'[]'),
        'digest',COALESCE((SELECT string_agg(left(question,72)||' → '||left(answer,72),E'\n' ORDER BY job_id)
            FROM recent WHERE position>6),'')) FROM scope;
$$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_memory;
CREATE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,
                              p_reply jsonb,p_ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    source updates;
    memory jsonb := p_reply->'memory';
    operation text := memory->>'operation';
    recording boolean := COALESCE((p_reply->>'record_turn')::boolean,false);
    valid boolean;
BEGIN
    IF memory IS NULL AND NOT recording THEN
        RETURN finish_before_memory(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
    END IF;

    SELECT u.* INTO STRICT source FROM jobs j JOIN updates u USING (bot_id,update_id)
      WHERE j.bot_id=p_bot AND u.owner_id=p_owner AND j.id=p_job;
    PERFORM 1 FROM memory_spaces m WHERE m.id=source.memory_id
        AND m.generation=source.memory_generation AND m.bot_id=p_bot AND m.owner_id=p_owner
        AND m.topic_id=source.topic_id FOR UPDATE;
    valid := FOUND;
    IF NOT valid OR (operation='clear' AND
        (source.memory_id,source.memory_generation) IS DISTINCT FROM
        ((memory->>'id')::bigint,(memory->>'generation')::bigint)) THEN
        RETURN finish_before_memory(p_bot,p_owner,p_job,p_attempt,
            jsonb_build_object('text','Контекст изменился. Повтори запрос в нужном проекте.'),p_ttl);
    END IF;

    IF NOT finish_before_memory(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl) THEN
        RETURN false;
    END IF;

    IF recording OR operation IN ('view','preference','goal','policy') THEN
        UPDATE updates SET memory_data=true WHERE (bot_id,update_id)=(p_bot,source.update_id);
    END IF;

    IF recording THEN
        INSERT INTO memory_turns(job_id,space_id,question,answer)
            VALUES (p_job,source.memory_id,source.event->>'text',p_reply->>'text');
    ELSIF operation='project' THEN
        UPDATE topics SET project=memory->>'value'
          WHERE (bot_id,owner_id,topic_id)=(p_bot,p_owner,source.topic_id);
    ELSIF operation IN ('preference','goal','policy') THEN
        UPDATE memory_spaces SET notes=jsonb_set(notes,ARRAY[operation],memory->'value')
          WHERE id=source.memory_id;
    ELSIF operation='clear' THEN
        DELETE FROM memory_turns WHERE space_id=source.memory_id;
        UPDATE memory_spaces SET notes='{}',generation=generation+1 WHERE id=source.memory_id;
        PERFORM redact_memory(source.memory_id,'infinity');
    END IF;
    RETURN true;
END $$;

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_memory;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_memory();
    DELETE FROM memory_turns WHERE expires_at<=now();
    PERFORM redact_memory(NULL,now()-interval '30 days');
END $$;

INSERT INTO atlas_migrations (version) VALUES (7);
\endif
COMMIT;
