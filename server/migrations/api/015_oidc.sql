-- Only hashes of unexpired challenges are needed. Never persist an ID token.
CREATE TABLE oidc_challenges (
    digest text PRIMARY KEY CHECK (digest ~ '^[0-9a-f]{64}$'),
    issued_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL DEFAULT now()+interval '5 minutes'
);

CREATE FUNCTION oidc_offer(nonce_digest text) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(41525815);
    DELETE FROM oidc_challenges WHERE expires_at<=now();
    IF (SELECT count(*) FROM oidc_challenges)>=512 THEN RETURN false; END IF;
    INSERT INTO oidc_challenges(digest) VALUES(nonce_digest);
    RETURN true;
END;
$$;
