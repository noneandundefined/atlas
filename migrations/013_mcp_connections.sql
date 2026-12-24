BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=13) AS installed \gset
\if :installed
\else

CREATE TABLE mcp_connections (
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    connection_id text NOT NULL,
    enabled boolean NOT NULL,
    revision bigint NOT NULL DEFAULT 1,
    changed_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (bot_id,owner_id,connection_id),
    FOREIGN KEY (bot_id,owner_id) REFERENCES owners
);

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_mcp;
CREATE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,
                              p_reply jsonb,p_ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    change jsonb := p_reply->'mcp_change';
BEGIN
    IF NOT finish_before_mcp(p_bot,p_owner,p_job,p_attempt,p_reply-'mcp_change',p_ttl) THEN
        RETURN false;
    END IF;
    IF change IS NOT NULL THEN
        INSERT INTO mcp_connections(bot_id,owner_id,connection_id,enabled)
            VALUES (p_bot,p_owner,change->>'id',(change->>'enabled')::boolean)
            ON CONFLICT (bot_id,owner_id,connection_id) DO UPDATE SET enabled=excluded.enabled,
                revision=mcp_connections.revision+1,changed_at=now();
    END IF;
    RETURN true;
END $$;

INSERT INTO atlas_migrations(version) VALUES (13);
\endif
COMMIT;
