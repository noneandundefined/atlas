CREATE TABLE telegram_login_codes (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    challenge_hash text NOT NULL UNIQUE CHECK (challenge_hash ~ '^[0-9a-f]{64}$'),
    code_hash text NOT NULL CHECK (code_hash ~ '^[0-9a-f]{64}$'),
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL DEFAULT now() + interval '5 minutes',
    attempts integer NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND 5),
    consumed_at timestamptz
);

-- A single installation has one owner. Serialize issuance across all browsers.
-- Commit this reservation before contacting Telegram, even on a delivery failure.
CREATE FUNCTION telegram_login_reserve(browser_digest text, code_digest text)
RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(41525860);
    DELETE FROM telegram_login_codes WHERE created_at <= now() - interval '15 minutes';
    IF EXISTS (SELECT FROM telegram_login_codes WHERE created_at > now() - interval '60 seconds')
        OR (SELECT count(*) FROM telegram_login_codes) >= 6 THEN
        RETURN false;
    END IF;

    UPDATE telegram_login_codes SET consumed_at = now() WHERE consumed_at IS NULL;
    INSERT INTO telegram_login_codes(challenge_hash, code_hash) VALUES(browser_digest, code_digest);
    RETURN true;
END;
$$;

-- The row lock covers the attempt count, consumption and creation of the session.
CREATE FUNCTION telegram_login_redeem(browser_digest text, candidate_digest text, session_digest text)
RETURNS json LANGUAGE plpgsql AS $$
DECLARE
    pending telegram_login_codes%ROWTYPE;
    deadline timestamptz;
BEGIN
    SELECT * INTO pending FROM telegram_login_codes WHERE challenge_hash = browser_digest FOR UPDATE;
    IF NOT FOUND OR pending.consumed_at IS NOT NULL OR pending.attempts >= 5
        OR pending.expires_at <= clock_timestamp() THEN
        RETURN json_build_object('error', 'code_expired');
    END IF;

    IF pending.code_hash IS DISTINCT FROM candidate_digest THEN
        UPDATE telegram_login_codes SET attempts = attempts + 1 WHERE id = pending.id;
        RETURN json_build_object('error', 'invalid_login_code');
    END IF;

    UPDATE telegram_login_codes SET consumed_at = now() WHERE id = pending.id;
    INSERT INTO sessions(digest, proof, mini, expires_at)
    VALUES(session_digest, 'telegram-code:' || browser_digest, false, now() + interval '8 hours')
    RETURNING expires_at INTO deadline;

    RETURN json_build_object('mini', false, 'expires_at', deadline);
END;
$$;
