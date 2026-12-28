BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=22) AS installed \gset
\if :installed
\else

CREATE TABLE market_snapshots (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    instrument jsonb NOT NULL,
    metrics jsonb NOT NULL,
    parameters jsonb NOT NULL,
    input_version bytea NOT NULL CHECK (octet_length(input_version)=32),
    candles jsonb NOT NULL CHECK (jsonb_array_length(candles)<=101),
    observed_ms bigint NOT NULL,
    closed_ms bigint,
    reason text NOT NULL CHECK (reason IN ('ready','session_closed','clock_skew','gap','stale','warmup')),
    incomplete int NOT NULL,
    duplicates int NOT NULL,
    expires_at timestamptz NOT NULL DEFAULT now()+interval '24 hours'
);
CREATE INDEX recent_market ON market_snapshots(space_id,job_id DESC);
CREATE INDEX expired_market ON market_snapshots(expires_at);

CREATE FUNCTION clear_market() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM market_snapshots WHERE space_id=NEW.id;
    RETURN NEW;
END $$;
CREATE TRIGGER forget_market AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION clear_market();

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_market;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_market();
    DELETE FROM market_snapshots WHERE expires_at<=now();
END $$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_market;
CREATE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,
                              p_reply jsonb,p_ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    snapshot jsonb := p_reply->'market_snapshot';
    context_id bigint;
    version bytea;
BEGIN
    IF snapshot IS NULL THEN
        RETURN finish_before_market(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
    END IF;
    SELECT m.id INTO context_id FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON p.bot_id=m.bot_id AND p.owner_id=m.owner_id AND p.profile->>'id'=m.provider_id::text
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j,m;
    IF NOT FOUND THEN
        RETURN finish_before_market(p_bot,p_owner,p_job,p_attempt,
            jsonb_build_object('text','Контекст изменился. Повтори /market.'),p_ttl);
    END IF;
    IF NOT finish_before_market(p_bot,p_owner,p_job,p_attempt,p_reply-'market_snapshot',p_ttl) THEN
        RETURN false;
    END IF;
    version := sha256(convert_to((snapshot-'duplicates'-'incomplete'-'observed_ms')::text,'UTF8'));
    INSERT INTO market_snapshots(job_id,space_id,instrument,metrics,parameters,input_version,candles,
                                observed_ms,closed_ms,reason,incomplete,duplicates)
      VALUES (p_job,context_id,snapshot->'instrument',snapshot->'metrics',snapshot->'parameters',version,
              snapshot->'candles',(snapshot->>'observed_ms')::bigint,(snapshot->>'closed_ms')::bigint,
              snapshot->>'reason',(snapshot->>'incomplete')::int,(snapshot->>'duplicates')::int);
    UPDATE updates u SET memory_data=true FROM jobs j WHERE j.id=p_job AND (u.bot_id,u.update_id)=(j.bot_id,j.update_id);
    RETURN true;
END $$;

INSERT INTO atlas_migrations(version) VALUES (22);
\endif
COMMIT;
