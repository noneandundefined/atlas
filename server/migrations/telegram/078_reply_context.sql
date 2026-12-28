BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=78) AS installed \gset
\if :installed
\else

CREATE INDEX reply_owner_message ON updates(memory_id,memory_generation,(event->>'message_id'))
    WHERE update_id>=0 AND event ? 'message_id';
CREATE INDEX reply_sent_message ON external_operations(external_id)
    WHERE operation IN ('local.sendMessage','local.sendPhoto') AND state IN ('sent','simulated');

-- Only ordinary conversation and public news can be quoted. The allowlist
-- below excludes commands, account screens and setup flows even after their
-- buttons have expired. Reject sensitive text before limiting its length.
CREATE FUNCTION reply_text_allowed(body text) RETURNS boolean LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT length(btrim(body)) BETWEEN 1 AND 8192 AND owner_lower(body) !~ (
        '(^|[[:space:]])/[a-z]|api[ _-]?key|token[ :=]|[a-z]+[ _-]?token|bearer |authorization|password|session|secret|'
        'tc_(test|live)_|gh[pousr]_|(^|[^a-z])sk-|aiza|private key|ключ доступа|парол|секрет|токен доступа|сид[ -]фраз|код подтверждения|'
        '[a-z0-9_=-]{32,}|[0-9]{9,}|[[:alnum:]._%+-]+@[[:alnum:].-]+|https?://[^[:space:]]*[?@#]|'
        'wallet|walt|mcp|кошелек|кошельк|баланс счета|мой счет|на счете|мои позиции|моя позиция|открытые позиции|'
        'активные заявки|номер карты|мой портфель|маржа|размер позиции|account balance|my portfolio|my positions')
$$;

-- Telegram may omit the nested sender in a minimal envelope. Require one
-- unambiguous original in the current bot, owner, topic, project and generation.
-- No text, filename, attachment or forward metadata is read from the reply.
CREATE FUNCTION assistant_reply_context(src updates,jid bigint) RETURNS jsonb
LANGUAGE plpgsql STABLE AS $$
DECLARE
    parent text := src.event->>'reply_to';
    original updates;
    original_job bigint;
    author text;
    method text;
    payload jsonb;
    body text;
    kind text := 'message';
BEGIN
    IF parent IS NULL OR parent='0' OR NOT reply_text_allowed(src.event->>'text') THEN
        RETURN NULL;
    END IF;
    WITH matches AS (
        SELECT j.id,'owner' AS role,NULL::text AS operation,NULL::jsonb AS data
          FROM updates u JOIN jobs j USING(bot_id,update_id)
          WHERE u.update_id>=0 AND u.event ? 'message_id' AND u.event->>'message_id'=parent
            AND u.event->>'kind' IN ('text','photo','document','voice')
            AND NOT u.event ?| ARRAY['prompt_id','shortcut','callback_id','button']
            AND (u.bot_id,u.owner_id,u.topic_id,u.memory_id,u.memory_generation)=
                (src.bot_id,src.owner_id,src.topic_id,src.memory_id,src.memory_generation)
            AND (NOT src.event ? 'reply_from' OR src.event->>'reply_from'=src.owner_id::text)
        UNION ALL
        SELECT e.job_id,'assistant',e.operation,o.payload
          FROM external_operations e JOIN jobs j ON j.id=e.job_id JOIN updates u USING(bot_id,update_id)
          JOIN outbox o ON o.job_id=e.job_id AND o.kind=e.operation
          WHERE e.external_id=parent AND e.state IN ('sent','simulated')
            AND e.operation IN ('local.sendMessage','local.sendPhoto')
            AND o.payload->>'chat_id'=src.owner_id::text AND COALESCE(o.payload->>'message_thread_id','0')=src.topic_id::text
            AND (u.bot_id,u.owner_id,u.topic_id,u.memory_id,u.memory_generation)=
                (src.bot_id,src.owner_id,src.topic_id,src.memory_id,src.memory_generation)
            AND (NOT src.event ? 'reply_from' OR src.event->>'reply_from'=src.bot_id::text)
    )
    SELECT id,role,operation,data INTO original_job,author,method,payload
      FROM (SELECT *,count(*) OVER () AS total FROM matches) m WHERE total=1 AND id<jid;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    SELECT u.* INTO original FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE j.id=original_job AND j.state='succeeded' AND u.received_at>now()-interval '30 days'
        AND u.received_at<=src.received_at
        AND NOT u.event ?| ARRAY['market_outlook','walt_request','review_question','editorial_note','input_skipped'];
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    IF author='owner' AND original.event->>'kind' IN ('photo','document','voice') THEN
        IF original.received_at<=now()-interval '24 hours' OR NOT original.event ? 'file_id' THEN
            RETURN NULL;
        END IF;
        body := original.event->>'text';
        kind := 'caption';
    ELSIF author='assistant' AND original.event->>'kind'='market_news_scan' AND original.update_id<0
          AND original.memory_data AND original.event ? 'web_checked' AND method='local.sendMessage'
          AND original.event->>'text'=payload->>'text' THEN
        body := payload->>'text';
        kind := 'news';
    ELSIF author='assistant' AND EXISTS (
            SELECT FROM post_versions WHERE id=original_job AND space_id=src.memory_id) THEN
        -- A preview also contains internal controls. Use the actual article.
        SELECT v.body INTO body FROM post_versions v JOIN news_observations n ON n.id=v.observation_id
          WHERE v.id=original_job AND v.space_id=src.memory_id AND n.kind IN ('api','rss','search','dialogue')
            AND v.note IS NULL AND v.public_payload IS NOT NULL
            AND (method='local.sendPhoto' OR strpos(payload->>'text',v.body)>0);
        kind := CASE WHEN method='local.sendPhoto' THEN 'caption' ELSE 'message' END;
    ELSIF original.event->>'kind'='text' AND original.memory_data AND
          COALESCE(original.event->>'assistant_action','answer') IN ('answer','draft','photo_post')
          AND (original.event->>'assistant_action'='photo_post' OR reply_text_allowed(original.event->>'text')) THEN
        IF author='owner' THEN
            SELECT question INTO body FROM memory_turns WHERE job_id=original_job AND space_id=src.memory_id
              AND expires_at>now() AND question=original.event->>'text';
        ELSIF method='local.sendMessage' THEN
            SELECT answer INTO body FROM memory_turns WHERE job_id=original_job AND space_id=src.memory_id
              AND expires_at>now() AND answer=payload->>'text';
        ELSIF method='local.sendPhoto' THEN
            SELECT d.body INTO body FROM dialogue_posts d JOIN memory_turns t USING(job_id)
              WHERE d.job_id=original_job AND d.space_id=src.memory_id AND d.has_image AND t.expires_at>now();
            kind := 'caption';
        END IF;
    END IF;
    IF body IS NULL OR NOT reply_text_allowed(body) THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object('author',author,'kind',kind,'text',left(body,4096),
        'sent_utc',to_char(original.received_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI'));
END $$;

ALTER FUNCTION assistant_context(bigint,bigint,bigint,integer) RENAME TO context_before_replies;
CREATE FUNCTION assistant_context(b bigint,o bigint,jid bigint,attempt_no integer)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN ctx='{}' OR NOT u.event ? 'reply_to' THEN ctx
        ELSE ctx||jsonb_build_object('reply_context',assistant_reply_context(u,jid)) END
      FROM (SELECT context_before_replies(b,o,jid,attempt_no) ctx) previous
      JOIN jobs j ON j.id=jid AND j.bot_id=b JOIN updates u USING(bot_id,update_id) WHERE u.owner_id=o
$$;

-- Recheck after generation. Quoted data never authorizes tools, web requests
-- or publication. Preserve explicit rescheduling and image edits by reference.
ALTER FUNCTION assistant_decide(bigint,bigint,bigint,integer,jsonb) RENAME TO decide_before_replies;
CREATE FUNCTION assistant_decide(b bigint,o bigint,jid bigint,attempt_no integer,request jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    op text := request#>>'{intent,action}';
    prompt text := request#>>'{intent,prompt}';
    line text;
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.attempt=attempt_no
        AND u.event->>'kind'='assistant' AND u.event ? 'reply_to';
    IF FOUND THEN
        IF assistant_reply_context(src,jid) IS NULL THEN
            RETURN '{"blocked":true}';
        END IF;
        line := owner_lower(src.event->>'text');
        IF NOT COALESCE(
            (op IN ('answer','draft') AND reply_text_allowed(request#>>'{intent,text}')) OR
            (op='photo_post' AND line ~ '(пост|канал|публикаци)' AND line ~ '(фото|фотк|обложк|картинк|иллюстраци)'
                AND reply_text_allowed(request#>>'{intent,text}')
                AND reply_text_allowed(prompt) AND prompt !~* '(https?://|www\.|@)') OR
            (op='schedule_post' AND line ~ 'завтра' AND strpos(line,request#>>'{intent,time}')>0) OR
            (op='redraw' AND line ~ '(измен|обнов|замен|перерис|сделай фон)'
                AND reply_text_allowed(prompt) AND prompt !~* '(https?://|www\.|@)'),false) THEN
            RETURN '{"invalid":true}';
        END IF;
    END IF;
    RETURN decide_before_replies(b,o,jid,attempt_no,request);
END $$;

INSERT INTO atlas_migrations(version) VALUES(78);
\endif
COMMIT;
