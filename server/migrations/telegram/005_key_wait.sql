BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=5) AS installed \gset
\if :installed
\else

ALTER TABLE jobs DROP CONSTRAINT jobs_state_check;
ALTER TABLE jobs ADD CONSTRAINT jobs_state_check
    CHECK (state IN ('queued','running','retry_wait','waiting_approval','succeeded','cancelled','failed'));

-- Keep the original profile. Changing a key must never automatically replay a private message.
CREATE FUNCTION pause_for_key(p_bot bigint, p_owner bigint, p_job bigint, p_attempt integer,
                              p_notice text)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    topic bigint;
BEGIN
    UPDATE jobs j SET state='waiting_approval', reason='key_unavailable',
        lease_until=NULL, draft_id=NULL FROM updates u
        WHERE (j.bot_id,j.update_id)=(u.bot_id,u.update_id)
          AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.id=p_job
          AND j.attempt=p_attempt AND j.state='running' AND j.lease_until>now()
          AND u.event->>'kind'='text' AND u.profile_revision IS NOT NULL
        RETURNING u.topic_id INTO topic;
    IF NOT FOUND THEN
        RETURN false;
    END IF;

    INSERT INTO outbox (job_id,kind,payload) VALUES
        (p_job,'local.sendMessage',jsonb_strip_nulls(jsonb_build_object(
            'chat_id',p_owner,'message_thread_id',NULLIF(topic,0),'text',p_notice)));
    INSERT INTO external_operations VALUES (p_job,'local.sendMessage',NULL,'pending');
    RETURN true;
END $$;

-- /cancel includes suspended jobs in this topic. They do not occupy the runnable
-- queue, so the owner can still open /providers when the queue limit is one.
CREATE OR REPLACE FUNCTION enqueue(p_bot bigint, p_owner bigint, p_event jsonb, p_limit integer)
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
              AND NOT j.fast AND j.state IN ('queued', 'retry_wait', 'running', 'waiting_approval')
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

CREATE OR REPLACE FUNCTION fence_cancel() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.target_id IS NOT NULL THEN
        UPDATE jobs j SET state='cancelled', lease_until=NULL, reason='owner_cancel'
            FROM updates u, updates incoming
            WHERE j.id=NEW.target_id AND NOT j.fast AND j.bot_id=NEW.bot_id
              AND (j.bot_id,j.update_id)=(u.bot_id,u.update_id)
              AND (NEW.bot_id,NEW.update_id)=(incoming.bot_id,incoming.update_id)
              AND (u.owner_id,u.topic_id)=(incoming.owner_id,incoming.topic_id)
              AND j.state IN ('queued','retry_wait','running','waiting_approval')
              AND (incoming.event->>'kind'='cancel' OR
                   (j.state='running' AND j.draft_id=(incoming.event->>'draft_id')::bigint));
    END IF;
    RETURN NEW;
END $$;

INSERT INTO atlas_migrations (version) VALUES (5);
\endif
COMMIT;
