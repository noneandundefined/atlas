BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=3) AS installed \gset
\if :installed
\else

CREATE TABLE module_decisions (
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    module text NOT NULL,
    version text NOT NULL,
    enabled boolean NOT NULL,
    job_id bigint NOT NULL REFERENCES jobs,
    PRIMARY KEY (bot_id,owner_id,module),
    FOREIGN KEY (bot_id,owner_id) REFERENCES owners
);

CREATE TABLE tool_calls (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    tool text NOT NULL,
    version text NOT NULL,
    template_version text NOT NULL,
    preview boolean NOT NULL,
    status integer,
    retryable boolean,
    cost_microusd bigint CHECK (cost_microusd >= 0)
);

CREATE FUNCTION finish_dialog(p_bot bigint, p_owner bigint, p_job bigint, p_attempt integer,
                              p_reply jsonb, p_ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    decision jsonb := p_reply->'decision';
BEGIN
    IF NOT finish_job(p_bot, p_owner, p_job, p_attempt, p_reply, p_ttl) THEN
        RETURN false;
    END IF;
    IF decision IS NOT NULL THEN
        INSERT INTO module_decisions VALUES
            (p_bot,p_owner,decision->>'module',decision->>'version',(decision->>'enabled')::boolean,p_job)
        ON CONFLICT (bot_id,owner_id,module) DO UPDATE SET enabled=excluded.enabled,
            version=excluded.version,job_id=excluded.job_id;
    END IF;
    IF p_reply ? 'tool_status' THEN
        UPDATE tool_calls SET status=(p_reply->>'tool_status')::int,
            retryable=(p_reply->>'retryable')::boolean,cost_microusd=(p_reply->>'cost_microusd')::bigint
            WHERE job_id=p_job;
    END IF;
    RETURN true;
END $$;

INSERT INTO atlas_migrations (version) VALUES (3);
\endif
COMMIT;
