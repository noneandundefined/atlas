BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=2) AS installed \gset
\if :installed
\else

CREATE TABLE prompts (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    action text NOT NULL,
    selection jsonb NOT NULL,
    expires_at timestamptz NOT NULL
);
ALTER TABLE buttons ADD COLUMN reserved_by bigint REFERENCES jobs;
ALTER TABLE outbox ADD COLUMN delivery_after timestamptz DEFAULT now();
ALTER TABLE outbox ADD COLUMN delivery_attempts integer NOT NULL DEFAULT 0;
UPDATE outbox SET delivery_after = NULL;
CREATE UNIQUE INDEX callback_ack ON outbox (job_id) WHERE kind='local.answerCallbackQuery';
CREATE INDEX pending_delivery ON outbox (delivery_after, id)
    WHERE delivery_after IS NOT NULL AND kind IN ('local.sendMessage','local.answerCallbackQuery');
CREATE INDEX button_message ON buttons(job_id);
CREATE INDEX prompt_expiry ON prompts(expires_at);
CREATE INDEX button_expiry ON buttons(expires_at);

CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM prompts WHERE expires_at<=now();
    DELETE FROM buttons WHERE expires_at<=now();
    UPDATE updates u SET event = event - 'text' FROM jobs j
        WHERE j.bot_id=u.bot_id AND j.update_id=u.update_id AND u.event ? 'prompt_id'
          AND u.event ? 'text' AND j.state IN ('succeeded','cancelled','failed');
END $$;

-- Fence the final answer in the same transaction that accepts cancellation.
CREATE FUNCTION fence_cancel() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.target_id IS NOT NULL THEN
        UPDATE jobs j SET state='cancelled', lease_until=NULL, reason='owner_cancel'
            FROM updates u, updates incoming
            WHERE j.id=NEW.target_id AND NOT j.fast AND j.bot_id=NEW.bot_id
              AND (j.bot_id,j.update_id)=(u.bot_id,u.update_id)
              AND (NEW.bot_id,NEW.update_id)=(incoming.bot_id,incoming.update_id)
              AND (u.owner_id,u.topic_id)=(incoming.owner_id,incoming.topic_id)
              AND j.state IN ('queued','retry_wait','running')
              AND (incoming.event->>'kind'='cancel' OR
                   (j.state='running' AND j.draft_id=(incoming.event->>'draft_id')::bigint));
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER cancel_target AFTER INSERT ON jobs FOR EACH ROW EXECUTE FUNCTION fence_cancel();

-- Reserve a button once and release the fast consumer before requesting a model.
CREATE FUNCTION defer_callback(p_bot bigint, p_owner bigint, p_job bigint, p_attempt integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    incoming updates;
BEGIN
    SELECT u.* INTO STRICT incoming FROM jobs j JOIN updates u USING (bot_id,update_id)
        WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.fast
        AND j.attempt=p_attempt AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j;
    UPDATE buttons b SET reserved_by=p_job FROM topics t
        WHERE b.token::text=incoming.event->>'button' AND b.job_id=t.current_menu
        AND t.bot_id=p_bot AND t.owner_id=p_owner AND t.topic_id=incoming.topic_id
        AND b.job_id=(incoming.event->>'message_id')::bigint AND b.used_at IS NULL
        AND b.reserved_by IS NULL AND b.expires_at>now();
    IF NOT FOUND THEN
        UPDATE jobs SET state='cancelled', reason='stale_button', lease_until=NULL WHERE id=p_job;
        RETURN false;
    END IF;
    INSERT INTO outbox (job_id, kind, payload) VALUES
        (p_job,'local.answerCallbackQuery',jsonb_build_object('callback_query_id',incoming.event->>'callback_id'));
    UPDATE jobs SET fast=false, state='queued', lease_until=NULL, reason='callback_accepted'
        WHERE id=p_job;
    RETURN true;
END $$;

CREATE OR REPLACE FUNCTION finish_job(p_bot bigint, p_owner bigint, p_job bigint, p_attempt integer,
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

    PERFORM 1 FROM topics WHERE bot_id = p_bot AND owner_id = p_owner
        AND topic_id = source.topic_id FOR UPDATE;
    IF source.event ? 'prompt_id' AND NOT EXISTS (
        SELECT 1 FROM prompts p JOIN topics t ON t.current_menu = p.job_id
            WHERE t.bot_id = p_bot AND t.owner_id = p_owner AND t.topic_id = source.topic_id
            AND p.job_id = (source.event->>'prompt_id')::bigint AND p.expires_at > clock_timestamp()
    ) THEN
        UPDATE jobs SET state='cancelled', reason='expired_prompt', lease_until=NULL WHERE id=p_job;
        RETURN false;
    END IF;

    IF source.event->>'kind' = 'callback' THEN
        UPDATE buttons b SET used_at = now() FROM jobs j JOIN updates u USING (bot_id, update_id)
            JOIN topics t USING (bot_id, owner_id, topic_id)
            WHERE b.token::text = source.event->>'button' AND b.job_id = j.id
              AND t.current_menu = j.id
              AND j.bot_id = p_bot AND u.owner_id = p_owner AND u.topic_id = source.topic_id
              AND j.id = (source.event->>'message_id')::bigint
              AND (b.reserved_by IS NULL OR b.reserved_by = p_job) AND b.used_at IS NULL AND b.expires_at > clock_timestamp();
        IF NOT FOUND THEN
            UPDATE jobs SET state = 'cancelled', reason = 'stale_button', lease_until = NULL
                WHERE id = p_job;
            RETURN false;
        END IF;
        INSERT INTO outbox (job_id, kind, payload) VALUES
            (p_job, 'local.answerCallbackQuery', jsonb_build_object('callback_query_id', source.event->>'callback_id')) ON CONFLICT DO NOTHING;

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
        IF p_reply ? 'prompt' THEN
            INSERT INTO prompts (job_id, action, selection, expires_at) VALUES
                (p_job, p_reply->>'prompt', p_reply->'selection', now() + make_interval(secs => p_ttl));
        END IF;
        IF p_reply ? 'buttons' THEN
            UPDATE topics SET current_menu = p_job WHERE bot_id = p_bot AND owner_id = p_owner
                AND topic_id = source.topic_id;
        END IF;
        INSERT INTO outbox (job_id, kind, payload) VALUES
            (p_job, 'local.sendMessage', jsonb_strip_nulls(jsonb_build_object(
                'chat_id', p_owner, 'message_thread_id', NULLIF(source.topic_id, 0),
                'text', p_reply->>'text', 'reply_markup', CASE WHEN keyboard <> '[]'
                    THEN jsonb_build_object('inline_keyboard', keyboard) END)));
        INSERT INTO external_operations VALUES (p_job, 'local.sendMessage', NULL, 'pending');
    END IF;

    UPDATE jobs SET state = 'succeeded', reason = 'local_complete', lease_until = NULL WHERE id = p_job;
    RETURN true;
END $$;


INSERT INTO atlas_migrations (version) VALUES (2);
\endif
COMMIT;
