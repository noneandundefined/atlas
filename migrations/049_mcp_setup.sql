BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=49) AS installed \gset
\if :installed
\else

-- A volatile claim can see a newly committed update that the outer SELECT's
-- earlier snapshot cannot. Read the context after the claim inside the same
-- transaction so an immediate reply never has to wait for lease recovery.
CREATE FUNCTION claim_with_context(b bigint,o bigint,quick boolean,lease integer,attempts_limit integer)
RETURNS TABLE(job_id bigint, generation integer, payload jsonb, action text, selection jsonb,
              profile jsonb, trace_id uuid, task_profiles jsonb)
LANGUAGE plpgsql AS $$
DECLARE
    c record;
BEGIN
    SELECT * INTO c FROM claim_job(b,o,quick,lease,attempts_limit);
    IF NOT FOUND THEN
        RETURN;
    END IF;
    RETURN QUERY SELECT c.job_id,c.generation,c.payload,COALESCE(p.action,c.button_action),
        COALESCE(p.selection,c.selection),COALESCE(v.profile,'{}'),j.trace_id,active_task_profiles(u)
      FROM jobs j JOIN updates u USING(bot_id,update_id)
      LEFT JOIN profile_versions v ON v.bot_id=u.bot_id AND v.owner_id=u.owner_id AND v.revision=u.profile_revision
      LEFT JOIN prompts p ON p.job_id=(c.payload->>'prompt_id')::bigint AND p.expires_at>now()
      WHERE j.id=c.job_id AND j.bot_id=b AND u.owner_id=o;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Missing claimed job context';
    END IF;
END $$;

-- Owner-added connections never change the operator's module grants.
CREATE TABLE mcp_endpoints (
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    endpoint text NOT NULL CHECK (length(endpoint) BETWEEN 1 AND 240),
    revision bigint NOT NULL UNIQUE,
    enabled boolean NOT NULL DEFAULT true,
    catalog jsonb NOT NULL CHECK (jsonb_typeof(catalog)='object'),
    sealed bytea CHECK (octet_length(sealed) BETWEEN 29 AND 4124),
    PRIMARY KEY (bot_id,owner_id,endpoint),
    FOREIGN KEY (bot_id,owner_id) REFERENCES owners
);

-- A failed probe must not overwrite previously working credentials.
CREATE TABLE mcp_pending (
    prompt_id bigint PRIMARY KEY REFERENCES prompts ON DELETE CASCADE,
    update_id bigint NOT NULL,
    sealed bytea NOT NULL CHECK (octet_length(sealed) BETWEEN 29 AND 4124)
);

-- The callback can only deposit a sealed code. It never has a token or a
-- network path to the OAuth provider. One pending login per owner topic.
CREATE TABLE mcp_logins (
    menu bigint PRIMARY KEY REFERENCES jobs ON DELETE CASCADE,
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    topic_id bigint NOT NULL,
    endpoint text NOT NULL,
    issuer text NOT NULL,
    token_url text NOT NULL,
    client_id text NOT NULL,
    state text NOT NULL UNIQUE,
    verifier bytea NOT NULL,
    code bytea,
    consumed_by bigint UNIQUE REFERENCES jobs ON DELETE CASCADE,
    sealed bytea,
    expires_at timestamptz NOT NULL DEFAULT clock_timestamp()+interval '3 minutes',
    UNIQUE(bot_id,owner_id,topic_id),
    FOREIGN KEY(bot_id,owner_id,topic_id) REFERENCES topics ON DELETE CASCADE
);

CREATE FUNCTION mcp_login_cleanup() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM mcp_logins WHERE menu=OLD.current_menu OR expires_at<=clock_timestamp();
    RETURN NEW;
END $$;
CREATE TRIGGER mcp_login_cleanup AFTER UPDATE OF current_menu ON topics
    FOR EACH ROW WHEN (OLD.current_menu IS DISTINCT FROM NEW.current_menu)
    EXECUTE FUNCTION mcp_login_cleanup();

CREATE FUNCTION accept_mcp_key(b bigint,o bigint,receipt jsonb,capacity integer,
                               url text,cipher bytea)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    prompt bigint := (receipt->>'prompt_id')::bigint;
BEGIN
    IF receipt ? 'text' OR receipt->>'kind' IS DISTINCT FROM 'text'
       OR receipt->>'mcp_key' IS DISTINCT FROM 'pending' OR cipher IS NULL THEN
        RETURN false;
    END IF;
    PERFORM 1 FROM topics t JOIN prompts p ON p.job_id=t.current_menu
      WHERE (t.bot_id,t.owner_id,t.topic_id)=(b,o,(receipt->>'topic_id')::bigint)
        AND p.job_id=prompt AND p.action='mcp_key' AND p.expires_at>clock_timestamp()
        AND p.selection->>'url'=url FOR UPDATE OF t,p;
    IF NOT FOUND OR EXISTS (SELECT FROM mcp_pending WHERE prompt_id=prompt) THEN
        RETURN false;
    END IF;
    IF NOT enqueue(b,o,receipt,capacity) THEN
        RETURN false;
    END IF;
    INSERT INTO mcp_pending VALUES(prompt,(receipt->>'update_id')::bigint,cipher);
    RETURN true;
END $$;

-- Use the same scoped executor queue as /walt. Never interpret a button label
-- or client-supplied command as an executor operation.
ALTER FUNCTION walt_decide(updates,bigint) RENAME TO walt_decide_before_mcp;
CREATE FUNCTION walt_decide(src updates,jid bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    operation text;
    body text;
    generation integer;
BEGIN
    SELECT b.selection->>'op',j.attempt INTO operation,generation
      FROM buttons b JOIN topics t ON b.job_id=t.current_menu JOIN jobs j ON j.id=b.reserved_by
      WHERE b.reserved_by=jid AND b.action='mcp_walt' AND b.token::text=src.event->>'button'
        AND b.expires_at>clock_timestamp() AND b.used_at IS NULL
        AND (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
        AND b.job_id=(src.event->>'message_id')::bigint
        AND b.selection->>'op' IN ('connect','account','positions','disconnect')
      FOR UPDATE OF b,t;
    IF NOT FOUND THEN
        RETURN walt_decide_before_mcp(src,jid);
    END IF;
    src.event := jsonb_build_object('kind','text','text','/walt '||operation);
    body := walt_submit(src,jid,generation);
    IF body IS NULL THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object('text',body);
END $$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_mcp_setup;
CREATE FUNCTION finish_dialog(b bigint,o bigint,jid bigint,attempt_no integer,answer jsonb,ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    change jsonb := answer->'mcp_endpoint';
    op text := change->>'op';
    url text := change->>'url';
    previous bigint := (change->>'rev')::bigint;
    current_rev bigint;
    src updates;
    cipher bytea;
    stale boolean;
BEGIN
    IF change IS NULL THEN
        RETURN finish_before_mcp_setup(b,o,jid,attempt_no,answer,ttl);
    END IF;
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.attempt=attempt_no
        AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j;
    IF NOT FOUND THEN
        RETURN false;
    END IF;
    PERFORM 1 FROM owners WHERE bot_id=b AND owner_id=o FOR UPDATE;
    SELECT revision,sealed INTO current_rev,cipher FROM mcp_endpoints
      WHERE bot_id=b AND owner_id=o AND endpoint=url FOR UPDATE;
    stale := current_rev IS DISTINCT FROM previous;
    IF src.event ? 'mcp_key' THEN
        DELETE FROM mcp_pending WHERE prompt_id=(src.event->>'prompt_id')::bigint
            AND update_id=src.update_id RETURNING sealed INTO cipher;
        stale := stale OR cipher IS NULL;
    ELSIF change->>'auth'='oauth' THEN
        DELETE FROM mcp_logins WHERE consumed_by=jid AND endpoint=url AND bot_id=b AND owner_id=o
          AND expires_at>clock_timestamp() RETURNING sealed INTO cipher;
        stale := stale OR cipher IS NULL;
    END IF;
    IF stale THEN
        answer := jsonb_build_object('text','Подключение уже изменилось. Открой /mcp заново.');
    END IF;
    IF NOT finish_before_mcp_setup(b,o,jid,attempt_no,answer-'mcp_endpoint',ttl) THEN
        RETURN false;
    END IF;
    IF stale OR op='discard' THEN
        RETURN true;
    ELSIF op='save' THEN
        INSERT INTO mcp_endpoints(bot_id,owner_id,endpoint,revision,catalog,sealed)
          VALUES(b,o,url,jid,change->'catalog',cipher)
          ON CONFLICT(bot_id,owner_id,endpoint) DO UPDATE SET revision=jid,
             enabled=true,catalog=excluded.catalog,sealed=excluded.sealed;
    ELSIF op='disable' THEN
        UPDATE mcp_endpoints SET enabled=false,revision=jid
          WHERE bot_id=b AND owner_id=o AND endpoint=url;
    ELSIF op='remove' THEN
        DELETE FROM mcp_endpoints WHERE bot_id=b AND owner_id=o AND endpoint=url;
    ELSE
        RAISE EXCEPTION 'Invalid MCP action';
    END IF;
    RETURN true;
END $$;

INSERT INTO atlas_migrations(version) VALUES(49);
\endif
COMMIT;
