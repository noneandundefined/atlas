BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=48) AS installed \gset
\if :installed
\else

CREATE TABLE tooken_keys (
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    secret_ref uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
    sealed bytea NOT NULL CHECK (octet_length(sealed) BETWEEN 44 AND 1052),
    changed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (bot_id,owner_id),
    FOREIGN KEY (bot_id,owner_id) REFERENCES owners
);

-- Only an opaque receipt enters the inbox. Claim the current prompt and write the
-- ciphertext in the same transaction so a duplicate cannot rotate the key.
CREATE FUNCTION accept_tooken(b bigint,o bigint,receipt jsonb,queue_limit integer,
                              expected bigint,cipher bytea)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    topic bigint := (receipt->>'topic_id')::bigint;
    outcome text := receipt->>'tooken_key';
BEGIN
    IF receipt ? 'text' OR receipt->>'kind' IS DISTINCT FROM 'text'
       OR outcome IS NULL OR outcome NOT IN ('saved','invalid','cancelled','unavailable')
       OR (outcome='saved') IS DISTINCT FROM (cipher IS NOT NULL) THEN
        RETURN false;
    END IF;
    PERFORM 1 FROM topics t JOIN prompts p ON p.job_id=t.current_menu
      WHERE (t.bot_id,t.owner_id,t.topic_id)=(b,o,topic)
        AND p.job_id=expected AND p.action='tooken_input' AND p.expires_at>clock_timestamp()
        AND p.selection->>'base_url'='https://tooken.club/v1'
        AND p.selection->>'protocol'='chat_completions'
      FOR UPDATE OF t,p;
    IF NOT FOUND THEN
        RETURN false;
    END IF;
    IF NOT enqueue(b,o,receipt,queue_limit) THEN
        RETURN false;
    END IF;
    DELETE FROM prompts WHERE job_id=expected;
    UPDATE topics SET current_menu=NULL WHERE (bot_id,owner_id,topic_id)=(b,o,topic);
    IF outcome='saved' THEN
        INSERT INTO tooken_keys(bot_id,owner_id,sealed) VALUES (b,o,cipher)
        ON CONFLICT (bot_id,owner_id) DO UPDATE
           SET sealed=excluded.sealed,changed_at=clock_timestamp();
    END IF;
    RETURN true;
END $$;

INSERT INTO atlas_migrations(version) VALUES (48);
\endif
COMMIT;
