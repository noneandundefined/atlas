BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=57) AS installed \gset
\if :installed
\else
\ir routes/channel_help.sql
INSERT INTO atlas_migrations(version) VALUES(57);
\endif
COMMIT;
