BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=105) AS installed \gset
\if :installed
\else
\ir studio/explainer.sql
INSERT INTO atlas_migrations(version) VALUES(105);
\endif
COMMIT;
