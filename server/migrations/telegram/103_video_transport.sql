BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=103) AS installed \gset
\if :installed
\else

-- A video cannot be resent as a document using the same file_id. Local and
-- production transports must not share receipts even for identical bot IDs.
CREATE TABLE studio_telegram_files (
    bot_id bigint NOT NULL CHECK (bot_id>0),
    transport text NOT NULL CHECK (transport IN ('direct','fixture','emulator')),
    artifact uuid NOT NULL,
    version integer NOT NULL CHECK (version>0),
    sha256 text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    kind text NOT NULL CHECK (kind IN ('video','document')),
    file_id text NOT NULL CHECK (length(file_id)<=1024 AND file_id ~ '^[a-zA-Z0-9_-]+$'),
    -- A channel upload alone never proves that the owner saw a preview.
    preview_job bigint REFERENCES jobs,
    updated_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (bot_id,transport,artifact,version,sha256,kind)
);

CREATE INDEX studio_pending_delivery ON outbox (delivery_after,id)
    WHERE delivery_after IS NOT NULL AND payload ? 'studio';
CREATE INDEX studio_action_receipt ON outbox (job_id,kind);
CREATE INDEX studio_cached_artifact ON studio_telegram_files (artifact);
CREATE INDEX studio_cache_retention ON studio_telegram_files (updated_at);

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_video;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_video();
    DELETE FROM studio_telegram_files WHERE updated_at<=now()-interval '30 days';
END $$;

-- This transport has no authority to send on its own. The version registry
-- installs the scoped authorization predicate in the following migration.
CREATE FUNCTION studio_video_allowed(p_job bigint,p_payload jsonb)
RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT false $$;

CREATE FUNCTION studio_video_enqueue(p_job bigint,p_kind text,p_payload jsonb)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF p_kind IS NULL OR p_kind NOT IN ('local.sendVideo','local.sendDocument')
       OR jsonb_typeof(p_payload->'studio') IS DISTINCT FROM 'object'
       OR jsonb_typeof(p_payload->'caption') IS DISTINCT FROM 'string'
       OR char_length(p_payload->>'caption')>1024
       OR NOT EXISTS (
           SELECT FROM jobs j JOIN updates u USING (bot_id,update_id)
           WHERE j.id=p_job AND u.owner_id=(p_payload->>'chat_id')::bigint
             AND u.topic_id=coalesce((p_payload->>'message_thread_id')::bigint,0)
       ) THEN
        RAISE EXCEPTION 'Invalid private video destination or envelope';
    END IF;

    INSERT INTO external_operations (job_id,operation,state)
        VALUES (p_job,p_kind,'pending') ON CONFLICT DO NOTHING;
    IF FOUND THEN
        INSERT INTO outbox (job_id,kind,payload) VALUES (p_job,p_kind,p_payload);
    END IF;
END $$;

-- A status message and a later video may share a job. A callback from that
-- status must not borrow a button from the video's keyboard or vice versa.
CREATE OR REPLACE FUNCTION telegram_enqueue(p_bot bigint,p_owner bigint,p_event jsonb,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    menu bigint;
BEGIN
    IF p_event->>'kind'='callback' THEN
        SELECT j.id INTO menu FROM external_operations e JOIN jobs j ON j.id=e.job_id
            JOIN updates u USING(bot_id,update_id) JOIN buttons b ON b.job_id=j.id
          WHERE j.bot_id=p_bot AND u.owner_id=p_owner AND u.topic_id=(p_event->>'topic_id')::bigint
            AND e.state='sent' AND e.operation IN ('local.sendMessage','local.sendPhoto','local.sendDocument','local.sendVideo')
            AND e.external_id=p_event->>'message_id' AND b.token::text=p_event->>'button'
            AND (NOT EXISTS (SELECT FROM outbox v WHERE v.job_id=j.id AND v.payload ? 'studio')
                 OR EXISTS (SELECT FROM outbox v WHERE v.job_id=j.id AND v.kind=e.operation
                     AND v.payload#>'{reply_markup,inline_keyboard}' @>
                         jsonb_build_array(jsonb_build_array(jsonb_build_object('callback_data',b.token)))));
        IF NOT FOUND THEN
            RETURN false;
        END IF;
        p_event := jsonb_set(p_event,'{message_id}',to_jsonb(menu));
    END IF;
    RETURN enqueue(p_bot,p_owner,p_event,p_limit);
END $$;

INSERT INTO atlas_migrations(version) VALUES (103);
\endif
COMMIT;
