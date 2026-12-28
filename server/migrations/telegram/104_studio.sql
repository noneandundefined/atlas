BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=104) AS installed \gset
\if :installed
\else
\ir studio/projects.sql
\ir studio/render.sql
\ir studio/releases.sql
\ir studio/metrics.sql
\ir studio/platforms.sql
\ir studio/menu.sql
\ir studio/audio.sql
\ir studio/routes.sql
INSERT INTO atlas_migrations(version) VALUES(104);
\endif
COMMIT;
