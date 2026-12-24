BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=4) AS installed \gset
\if :installed
\else

-- Snapshot only non-secret settings. An accepted update must never go to
-- a different provider solely because its worker started later.
CREATE TABLE profile_versions (
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    revision bigint NOT NULL,
    profile jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (bot_id, owner_id, revision),
    FOREIGN KEY (bot_id, owner_id) REFERENCES owners,
    CHECK (NOT (profile ?| ARRAY['secret','api_key','token','authorization']))
);

INSERT INTO profile_versions (bot_id, owner_id, revision, profile)
    SELECT bot_id, owner_id, revision, profile FROM chat_profiles;

CREATE FUNCTION archive_profile() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO profile_versions (bot_id, owner_id, revision, profile)
        VALUES (NEW.bot_id, NEW.owner_id, NEW.revision, NEW.profile);
    RETURN NEW;
END $$;
CREATE TRIGGER profile_history AFTER INSERT OR UPDATE OF profile ON chat_profiles
    FOR EACH ROW EXECUTE FUNCTION archive_profile();

ALTER TABLE updates ADD COLUMN profile_revision bigint;
UPDATE updates u SET profile_revision=p.revision FROM chat_profiles p
    WHERE p.bot_id=u.bot_id AND p.owner_id=u.owner_id;
ALTER TABLE updates ADD FOREIGN KEY (bot_id,owner_id,profile_revision) REFERENCES profile_versions;

CREATE FUNCTION bind_profile() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    SELECT revision INTO NEW.profile_revision FROM chat_profiles
        WHERE bot_id=NEW.bot_id AND owner_id=NEW.owner_id;
    RETURN NEW;
END $$;
CREATE TRIGGER update_profile BEFORE INSERT ON updates FOR EACH ROW EXECUTE FUNCTION bind_profile();

INSERT INTO atlas_migrations (version) VALUES (4);
\endif
COMMIT;
