-- The timeline never contains the uploaded bytes. Keep a fingerprint so a
-- request can still be retried after the worker has disposed of the files.
ALTER TABLE chat
    ADD COLUMN attachments jsonb NOT NULL DEFAULT '[]' CHECK (jsonb_array_length(attachments) <= 4),
    ADD COLUMN attachment_digest bytea,
    ADD COLUMN attachment_error text;

CREATE TABLE chat_uploads (
    chat_id bigint PRIMARY KEY REFERENCES chat ON DELETE CASCADE,
    files json NOT NULL CHECK (octet_length(files::text) <= 9 * 1024 * 1024)
);

CREATE FUNCTION chat_message(p_row chat)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT to_jsonb(p_row) - 'attachment_digest'
$$;

CREATE FUNCTION enqueue_chat(p_request text, p_message text, p_metadata jsonb, p_files text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    item chat;
    fingerprint bytea := sha256(convert_to(p_files,'UTF8'));
BEGIN
    IF NOT pg_input_is_valid(p_request,'uuid') THEN
        RETURN NULL;
    END IF;

    -- Serialize concurrent requests for the last queue slot. A retry of an
    -- accepted request is a read, even when the queue has since filled up.
    PERFORM pg_advisory_xact_lock(41525803);
    SELECT * INTO item FROM chat WHERE request_id=p_request::uuid;
    IF FOUND THEN
        IF item.message=p_message AND item.attachment_digest IS NOT DISTINCT FROM fingerprint THEN
            RETURN chat_message(item);
        END IF;
        RETURN NULL;
    END IF;
    IF NOT EXISTS(SELECT FROM assignments WHERE task='chat') OR
       (SELECT count(*) FROM chat WHERE status='queued') >= 20 THEN
        RETURN NULL;
    END IF;

    INSERT INTO chat(request_id,message,attachments,attachment_digest)
    VALUES(p_request::uuid,p_message,p_metadata,fingerprint)
    RETURNING * INTO item;
    IF p_files IS NOT NULL THEN
        INSERT INTO chat_uploads(chat_id,files) VALUES(item.id,p_files::json);
    END IF;
    RETURN chat_message(item);
END $$;

-- Covers cancellation, credential revocation and stale worker recovery.
CREATE FUNCTION discard_chat_uploads()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM chat_uploads WHERE chat_id=NEW.id;
    RETURN NULL;
END $$;

CREATE TRIGGER discard_chat_uploads AFTER UPDATE OF status ON chat
FOR EACH ROW WHEN (NEW.status NOT IN ('running','queued') AND OLD.attachment_digest IS NOT NULL)
EXECUTE FUNCTION discard_chat_uploads();
