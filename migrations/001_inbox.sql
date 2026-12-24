BEGIN;
SELECT pg_advisory_xact_lock(721565003);
CREATE TABLE IF NOT EXISTS atlas_migrations (
    version integer PRIMARY KEY,
    applied_at timestamptz NOT NULL DEFAULT now()
);

SELECT EXISTS (SELECT FROM atlas_migrations WHERE version = 1) AS installed \gset
\if :installed
\else

CREATE TABLE owners (
    bot_id bigint NOT NULL CHECK (bot_id > 0),
    owner_id bigint NOT NULL CHECK (owner_id > 0),
    chat_id bigint NOT NULL CHECK (chat_id = owner_id),
    PRIMARY KEY (bot_id, owner_id)
);

CREATE TABLE topics (
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    topic_id bigint NOT NULL CHECK (topic_id >= 0),
    current_menu bigint,
    PRIMARY KEY (bot_id, owner_id, topic_id),
    FOREIGN KEY (bot_id, owner_id) REFERENCES owners
);

CREATE TABLE chat_profiles (
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    profile jsonb NOT NULL,
    revision bigint NOT NULL DEFAULT 1,
    PRIMARY KEY (bot_id, owner_id),
    FOREIGN KEY (bot_id, owner_id) REFERENCES owners
);

CREATE TABLE updates (
    bot_id bigint NOT NULL,
    update_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    topic_id bigint NOT NULL,
    received_at timestamptz NOT NULL DEFAULT now(),
    event jsonb NOT NULL,
    PRIMARY KEY (bot_id, update_id),
    FOREIGN KEY (bot_id, owner_id, topic_id) REFERENCES topics
);

CREATE TABLE jobs (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    bot_id bigint NOT NULL,
    update_id bigint NOT NULL,
    fast boolean NOT NULL,
    state text NOT NULL DEFAULT 'queued'
        CHECK (state IN ('queued', 'running', 'retry_wait', 'succeeded', 'cancelled', 'failed')),
    reason text NOT NULL DEFAULT 'accepted',
    available_at timestamptz NOT NULL DEFAULT now(),
    attempt integer NOT NULL DEFAULT 0,
    lease_until timestamptz,
    draft_id bigint CHECK (draft_id > 0),
    target_id bigint REFERENCES jobs,
    trace_id uuid NOT NULL DEFAULT gen_random_uuid(),
    UNIQUE (bot_id, update_id),
    FOREIGN KEY (bot_id, update_id) REFERENCES updates,
    CHECK ((state = 'running') = (lease_until IS NOT NULL))
);

CREATE INDEX jobs_ready ON jobs (bot_id, fast, available_at, id)
    WHERE state IN ('queued', 'retry_wait');
CREATE INDEX jobs_expired ON jobs (bot_id, fast, lease_until) WHERE state = 'running';
CREATE UNIQUE INDEX jobs_active_draft ON jobs (bot_id, draft_id)
    WHERE state = 'running' AND draft_id IS NOT NULL;

CREATE TABLE attempts (
    job_id bigint NOT NULL REFERENCES jobs,
    attempt integer NOT NULL,
    started_at timestamptz NOT NULL DEFAULT now(),
    finished_at timestamptz,
    outcome text,
    PRIMARY KEY (job_id, attempt)
);

CREATE TABLE audit (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_id bigint NOT NULL REFERENCES jobs,
    state text NOT NULL,
    reason text NOT NULL,
    at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE TABLE outbox (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_id bigint NOT NULL REFERENCES jobs,
    kind text NOT NULL,
    payload jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE external_operations (
    job_id bigint NOT NULL REFERENCES jobs,
    operation text NOT NULL,
    external_id text,
    state text NOT NULL,
    PRIMARY KEY (job_id, operation)
);

-- In local transport the job ID is the synthetic Telegram response message ID.
CREATE TABLE buttons (
    token uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    job_id bigint NOT NULL REFERENCES jobs,
    action text NOT NULL,
    selection jsonb NOT NULL,
    expires_at timestamptz NOT NULL,
    used_at timestamptz
);

CREATE VIEW exhausted_jobs AS
    SELECT id, bot_id, update_id, attempt, reason FROM jobs WHERE state = 'failed';

CREATE FUNCTION record_transition() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO audit (job_id, state, reason) VALUES (NEW.id, NEW.state, NEW.reason);
    INSERT INTO outbox (job_id, kind, payload)
        VALUES (NEW.id, 'job.state', jsonb_build_object('state', NEW.state, 'reason', NEW.reason));

    IF NEW.state = 'running' THEN
        INSERT INTO attempts (job_id, attempt) VALUES (NEW.id, NEW.attempt);
    ELSIF TG_OP = 'UPDATE' AND OLD.state = 'running' THEN
        UPDATE attempts SET finished_at = now(), outcome = NEW.reason
            WHERE job_id = NEW.id AND attempt = OLD.attempt;
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER job_history AFTER INSERT OR UPDATE OF state ON jobs
    FOR EACH ROW EXECUTE FUNCTION record_transition();

CREATE FUNCTION enqueue(p_bot bigint, p_owner bigint, p_event jsonb, p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    topic bigint := (p_event->>'topic_id')::bigint;
    incoming bigint := (p_event->>'update_id')::bigint;
    kind text := p_event->>'kind';
    urgent boolean := kind IN ('callback', 'stop', 'cancel');
    target bigint;
BEGIN
    IF kind IN ('stop', 'cancel') THEN
        SELECT j.id INTO target FROM jobs j JOIN updates u USING (bot_id, update_id)
            WHERE j.bot_id = p_bot AND u.owner_id = p_owner AND u.topic_id = topic
              AND NOT j.fast AND j.state IN ('queued', 'retry_wait', 'running')
              AND (kind = 'cancel' OR
                   (j.state = 'running' AND j.lease_until > now()
                    AND j.draft_id = (p_event->>'draft_id')::bigint))
            ORDER BY j.id DESC LIMIT 1;
        IF NOT FOUND THEN
            RETURN false;
        END IF;
    ELSIF kind = 'callback' THEN
        PERFORM 1 FROM buttons b JOIN jobs j ON j.id = b.job_id
            JOIN updates u USING (bot_id, update_id)
            JOIN topics t USING (bot_id, owner_id, topic_id)
            WHERE b.token::text = p_event->>'button' AND b.used_at IS NULL AND t.current_menu = j.id
              AND b.expires_at > now() AND j.bot_id = p_bot AND u.owner_id = p_owner
              AND u.topic_id = topic AND j.id = (p_event->>'message_id')::bigint;
        IF NOT FOUND THEN
            RETURN false;
        END IF;
    END IF;

    INSERT INTO owners VALUES (p_bot, p_owner, p_owner) ON CONFLICT DO NOTHING;
    INSERT INTO topics (bot_id, owner_id, topic_id) VALUES (p_bot, p_owner, topic) ON CONFLICT DO NOTHING;
    INSERT INTO updates (bot_id, update_id, owner_id, topic_id, event)
        VALUES (p_bot, incoming, p_owner, topic, p_event) ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN
        RETURN false;
    END IF;

    -- Bound each lane independently. Duplicates always succeed even when a lane is full.
    PERFORM pg_advisory_xact_lock(hashtextextended(p_bot::text, urgent::int));
    IF (SELECT count(*) FROM jobs WHERE bot_id = p_bot AND fast = urgent
        AND state IN ('queued', 'running', 'retry_wait')) >= p_limit THEN
        RAISE EXCEPTION 'queue_full';
    END IF;

    INSERT INTO jobs (bot_id, update_id, fast, target_id)
        VALUES (p_bot, incoming, urgent, target);
    RETURN true;
END $$;

CREATE FUNCTION claim_job(p_bot bigint, p_owner bigint, p_fast boolean,
                          p_lease integer, p_limit integer)
RETURNS TABLE (job_id bigint, generation integer, payload jsonb, button_action text,
               selection jsonb, active_profile jsonb)
LANGUAGE plpgsql AS $$
DECLARE
    selected bigint;
BEGIN
    WITH expired AS (
        SELECT j.id FROM jobs j JOIN updates u USING (bot_id, update_id)
            WHERE j.bot_id = p_bot AND u.owner_id = p_owner AND j.fast = p_fast
              AND j.state = 'running' AND j.lease_until <= now()
            ORDER BY j.lease_until LIMIT 32 FOR UPDATE OF j SKIP LOCKED
    )
    UPDATE jobs j SET state = CASE WHEN attempt >= p_limit THEN 'failed' ELSE 'retry_wait' END,
        lease_until = NULL, draft_id = NULL, reason = 'lease_expired', available_at = now()
        FROM expired e WHERE j.id = e.id;

    SELECT j.id INTO selected FROM jobs j JOIN updates u USING (bot_id, update_id)
        WHERE j.bot_id = p_bot AND u.owner_id = p_owner AND j.fast = p_fast
          AND j.state IN ('queued', 'retry_wait') AND j.available_at <= now()
        ORDER BY j.available_at, j.id LIMIT 1 FOR UPDATE OF j SKIP LOCKED;
    IF NOT FOUND THEN
        RETURN;
    END IF;

    UPDATE jobs SET state = 'running', reason = 'claimed', attempt = attempt + 1,
        lease_until = now() + make_interval(secs => p_lease) WHERE id = selected;
    RETURN QUERY
        SELECT j.id, j.attempt, u.event, b.action, COALESCE(b.selection, '{}'),
               COALESCE(p.profile, '{}') FROM jobs j
        JOIN updates u USING (bot_id, update_id)
        LEFT JOIN chat_profiles p USING (bot_id, owner_id)
        LEFT JOIN buttons b ON b.token::text = u.event->>'button'
        WHERE j.id = selected;
END $$;

CREATE FUNCTION finish_job(p_bot bigint, p_owner bigint, p_job bigint, p_attempt integer,
                           p_reply jsonb, p_ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    task jobs;
    source updates;
    choice jsonb;
    keyboard jsonb := '[]';
    token_id uuid;
BEGIN
    SELECT * INTO task FROM jobs WHERE id = p_job AND bot_id = p_bot
        AND state = 'running' AND attempt = p_attempt AND lease_until > now() FOR UPDATE;
    IF NOT FOUND THEN
        RETURN false;
    END IF;
    SELECT * INTO STRICT source FROM updates WHERE bot_id = p_bot
        AND update_id = task.update_id AND owner_id = p_owner;

    IF source.event->>'kind' = 'callback' THEN
        PERFORM 1 FROM topics WHERE bot_id = p_bot AND owner_id = p_owner
            AND topic_id = source.topic_id FOR UPDATE;
        UPDATE buttons b SET used_at = now() FROM jobs j JOIN updates u USING (bot_id, update_id)
            JOIN topics t USING (bot_id, owner_id, topic_id)
            WHERE b.token::text = source.event->>'button' AND b.job_id = j.id
              AND t.current_menu = j.id
              AND j.bot_id = p_bot AND u.owner_id = p_owner AND u.topic_id = source.topic_id
              AND j.id = (source.event->>'message_id')::bigint
              AND b.used_at IS NULL AND b.expires_at > clock_timestamp();
        IF NOT FOUND THEN
            UPDATE jobs SET state = 'cancelled', reason = 'stale_button', lease_until = NULL
                WHERE id = p_job;
            RETURN false;
        END IF;
        INSERT INTO outbox (job_id, kind, payload) VALUES
            (p_job, 'local.answerCallbackQuery', jsonb_build_object('callback_query_id', source.event->>'callback_id'));

        IF p_reply ? 'activate' THEN
            INSERT INTO chat_profiles (bot_id, owner_id, profile)
                VALUES (p_bot, p_owner, p_reply->'activate')
                ON CONFLICT (bot_id, owner_id) DO UPDATE SET profile = excluded.profile,
                    revision = chat_profiles.revision + 1;
        END IF;
    END IF;

    IF task.target_id IS NOT NULL THEN
        UPDATE jobs j SET state = 'cancelled', reason = 'owner_cancel', lease_until = NULL
            FROM updates u WHERE j.id = task.target_id AND NOT j.fast
              AND j.bot_id = p_bot AND j.bot_id = u.bot_id AND j.update_id = u.update_id
              AND u.owner_id = p_owner AND u.topic_id = source.topic_id
              AND j.state IN ('queued', 'retry_wait', 'running')
              AND (source.event->>'kind' = 'cancel' OR
                   (j.state = 'running' AND j.draft_id = (source.event->>'draft_id')::bigint));
    ELSE
        FOR choice IN SELECT * FROM jsonb_array_elements(p_reply->'buttons') LOOP
            INSERT INTO buttons (job_id, action, selection, expires_at)
                VALUES (p_job, choice->>'action', COALESCE(choice->'selection', '{}'),
                        now() + make_interval(secs => p_ttl))
                RETURNING token INTO token_id;
            keyboard := keyboard || jsonb_build_array(jsonb_build_array(
                jsonb_build_object('text', choice->>'text', 'callback_data', token_id)));
        END LOOP;
        IF p_reply ? 'buttons' THEN
            UPDATE topics SET current_menu = p_job WHERE bot_id = p_bot AND owner_id = p_owner
                AND topic_id = source.topic_id;
        END IF;
        INSERT INTO outbox (job_id, kind, payload) VALUES
            (p_job, 'local.sendMessage', jsonb_strip_nulls(jsonb_build_object(
                'chat_id', p_owner, 'message_thread_id', NULLIF(source.topic_id, 0),
                'text', p_reply->>'text', 'reply_markup', CASE WHEN keyboard <> '[]'
                    THEN jsonb_build_object('inline_keyboard', keyboard) END)));
        INSERT INTO external_operations VALUES (p_job, 'local.sendMessage', p_job::text, 'simulated');
    END IF;

    UPDATE jobs SET state = 'succeeded', reason = 'local_complete', lease_until = NULL WHERE id = p_job;
    RETURN true;
END $$;

INSERT INTO atlas_migrations (version) VALUES (1);
\endif
COMMIT;
