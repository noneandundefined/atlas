BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=83) AS installed \gset
\if :installed
\else

-- Keep one complete logical answer for memory, menus, reply context and
-- erasure. Only the delivery cursor and receipts are per Telegram fragment.
ALTER TABLE outbox ADD COLUMN message_offset integer NOT NULL DEFAULT 0 CHECK (message_offset>=0);
CREATE TABLE telegram_message_parts (
    id bigint GENERATED ALWAYS AS IDENTITY (START WITH 1000000000000) PRIMARY KEY,
    outbox_id bigint NOT NULL REFERENCES outbox ON DELETE CASCADE,
    start_units integer NOT NULL CHECK (start_units>=0),
    attempt integer NOT NULL CHECK (attempt BETWEEN 1 AND 5),
    end_units integer CHECK (end_units>start_units),
    message_id bigint CHECK (message_id>0),
    visible jsonb,
    state text NOT NULL DEFAULT 'unknown' CHECK (state IN ('unknown','sent','simulated','retry','failed')),
    UNIQUE(outbox_id,start_units,attempt)
);
CREATE INDEX telegram_message_receipts ON telegram_message_parts(message_id)
    WHERE state IN ('sent','simulated');

CREATE FUNCTION telegram_long_text(body text) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN length(body)>4096 THEN true
                WHEN length(body)>2048 THEN telegram_units(body)>4096
                ELSE false END
$$;

-- Do not resume a redacted answer at an offset computed for the old payload.
CREATE FUNCTION telegram_stop_parts() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.delivery_after := NULL;
    RETURN NEW;
END $$;
CREATE TRIGGER telegram_stop_parts BEFORE UPDATE OF payload ON outbox FOR EACH ROW
    WHEN (OLD.message_offset>0 AND OLD.payload IS DISTINCT FROM NEW.payload)
    EXECUTE FUNCTION telegram_stop_parts();

CREATE FUNCTION telegram_reserve_part(delivery bigint,position_units integer,attempt_no integer)
RETURNS bigint LANGUAGE sql AS $$
    INSERT INTO telegram_message_parts(outbox_id,start_units,attempt)
        VALUES(delivery,position_units,attempt_no) RETURNING id
$$;

-- The one outbox row serializes all sends, including retries. An ambiguous
-- remote result leaves delivery_after NULL and cannot unlock the next part.
CREATE FUNCTION telegram_finish_part(part_id bigint,until_units integer,is_last boolean,
    outcome text,receipt bigint,retry_delay integer,ranges jsonb) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    part telegram_message_parts;
    jid bigint;
    advance boolean := NOT is_last AND outcome IN ('sent','simulated');
BEGIN
    UPDATE telegram_message_parts SET message_id=receipt,end_units=NULLIF(until_units,0),visible=ranges,
        state=CASE WHEN retry_delay IS NULL THEN outcome WHEN attempt<5 THEN 'retry' ELSE 'failed' END
      WHERE id=part_id AND state='unknown' AND end_units IS NULL RETURNING * INTO part;
    IF NOT FOUND THEN
        RETURN false;
    END IF;
    UPDATE outbox SET delivery_after=CASE WHEN advance THEN clock_timestamp()
            WHEN part.state='retry' THEN clock_timestamp()+make_interval(secs=>retry_delay) END,
        message_offset=CASE WHEN advance THEN part.end_units ELSE message_offset END,
        delivery_attempts=CASE WHEN advance THEN 0 ELSE delivery_attempts END
      WHERE id=part.outbox_id AND message_offset=part.start_units AND delivery_attempts=part.attempt
        AND kind='local.sendMessage' AND telegram_long_text(payload->>'text')
      RETURNING job_id INTO jid;
    IF NOT FOUND THEN
        RETURN false;
    END IF;
    UPDATE external_operations SET
        state=CASE WHEN advance OR part.state='retry' THEN 'pending' ELSE part.state END,
        external_id=CASE WHEN is_last THEN receipt::text END
      WHERE job_id=jid AND operation='local.sendMessage';
    RETURN FOUND;
END $$;

-- Check the complete source before quoting a single fragment. Keep the
-- existing size restriction for ordinary replies and the fragment itself.
CREATE FUNCTION reply_source_safe(body text) RETURNS boolean LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT owner_lower(body) !~ (
        '(^|[[:space:]])/[a-z]|api[ _-]?key|token[ :=]|[a-z]+[ _-]?token|bearer |authorization|password|session|secret|'
        'tc_(test|live)_|gh[pousr]_|(^|[^a-z])sk-|aiza|private key|ключ доступа|парол|секрет|токен доступа|сид[ -]фраз|код подтверждения|'
        '[a-z0-9_=-]{32,}|[0-9]{9,}|[[:alnum:]._%+-]+@[[:alnum:].-]+|https?://[^[:space:]]*[?@#]|'
        'wallet|walt|mcp|кошелек|кошельк|баланс счета|мой счет|на счете|мои позиции|моя позиция|открытые позиции|'
        'активные заявки|номер карты|мой портфель|маржа|размер позиции|account balance|my portfolio|my positions')
$$;
CREATE OR REPLACE FUNCTION reply_text_allowed(body text) RETURNS boolean LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT length(btrim(body)) BETWEEN 1 AND 8192 AND reply_source_safe(body)
$$;

ALTER FUNCTION assistant_reply_context(updates,bigint) RENAME TO reply_context_before_parts;
CREATE FUNCTION assistant_reply_context(src updates,jid bigint) RETURNS jsonb
LANGUAGE plpgsql STABLE AS $$
DECLARE
    parent text := src.event->>'reply_to';
    hits integer;
    receipt bigint;
    original text;
    stamp timestamptz;
    spans jsonb;
    units integer;
    excerpt text;
BEGIN
    IF parent IS NULL OR parent !~ '^[1-9][0-9]{0,17}$' OR src.event->>'reply_from'=src.owner_id::text THEN
        RETURN reply_context_before_parts(src,jid);
    END IF;
    SELECT count(*),max(p.id) INTO hits,receipt FROM telegram_message_parts p
      JOIN outbox o ON o.id=p.outbox_id JOIN jobs j ON j.id=o.job_id JOIN updates u USING(bot_id,update_id)
      WHERE p.message_id=parent::bigint AND p.state IN ('sent','simulated')
        AND j.bot_id=src.bot_id AND u.owner_id=src.owner_id;
    IF hits=0 THEN
        RETURN reply_context_before_parts(src,jid);
    END IF;
    IF hits<>1 OR reply_text_allowed(src.event->>'text') IS NOT TRUE
        OR (src.event ? 'reply_from' AND src.event->>'reply_from' IS DISTINCT FROM src.bot_id::text)
        OR (NOT src.event ? 'reply_from' AND EXISTS (
            SELECT FROM updates u WHERE u.update_id>=0 AND u.event ? 'message_id' AND u.event->>'message_id'=parent
              AND u.memory_id=src.memory_id AND u.memory_generation=src.memory_generation)) THEN
        RETURN NULL;
    END IF;

    SELECT t.answer,u.received_at,p.visible,p.end_units-p.start_units INTO original,stamp,spans,units
      FROM telegram_message_parts p JOIN outbox o ON o.id=p.outbox_id
      JOIN jobs j ON j.id=o.job_id JOIN updates u USING(bot_id,update_id)
      JOIN external_operations e ON e.job_id=j.id AND e.operation=o.kind
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN memory_turns t ON t.job_id=j.id AND t.space_id=m.id AND t.expires_at>now()
      WHERE p.id=receipt AND o.kind='local.sendMessage' AND e.state IN ('sent','simulated')
        AND j.id<jid AND j.state='succeeded' AND t.answer=o.payload->>'text'
        AND o.payload->>'chat_id'=src.owner_id::text AND COALESCE(o.payload->>'message_thread_id','0')=src.topic_id::text
        AND (u.bot_id,u.owner_id,u.topic_id,u.memory_id,u.memory_generation)=
            (src.bot_id,src.owner_id,src.topic_id,src.memory_id,src.memory_generation)
        AND u.received_at>now()-interval '30 days' AND u.received_at<=src.received_at
        AND u.memory_data AND u.event->>'kind'='text' AND COALESCE(u.event->>'assistant_action','answer')='answer'
        AND NOT u.event ?| ARRAY['market_outlook','walt_request','review_question','editorial_note','input_skipped']
        AND reply_text_allowed(u.event->>'text') AND NOT EXISTS (SELECT FROM post_versions WHERE id=j.id)
        AND NOT EXISTS (SELECT FROM external_operations x JOIN jobs other ON other.id=x.job_id
            WHERE x.external_id=parent AND x.operation IN ('local.sendMessage','local.sendPhoto')
              AND x.state IN ('sent','simulated') AND other.bot_id=j.bot_id AND (x.job_id,x.operation)<>(j.id,o.kind));
    IF NOT FOUND OR NOT reply_source_safe(original) THEN
        RETURN NULL;
    END IF;

    -- Store only byte offsets, never copies of the text. Reconstruct the
    -- visible portion without Markdown delimiters or hidden link targets.
    SELECT convert_from(string_agg(substring(convert_to(original,'UTF8') FROM (span->>0)::int+1
        FOR (span->>1)::int),''::bytea ORDER BY n),'UTF8') INTO excerpt
      FROM jsonb_array_elements(spans) WITH ORDINALITY AS piece(span,n);
    IF excerpt IS NULL OR NOT reply_text_allowed(excerpt) OR telegram_units(excerpt)<>units THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object('author','assistant','kind','message','text',excerpt,
        'sent_utc',to_char(stamp AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI'));
END $$;

INSERT INTO atlas_migrations(version) VALUES(83);
\endif
COMMIT;
