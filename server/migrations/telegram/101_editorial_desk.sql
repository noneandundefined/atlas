BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=101) AS installed \gset
\if :installed
\else

\ir editorial/voice.sql
\ir editorial/stories.sql
\ir editorial/column.sql
\ir editorial/desk.sql

INSERT INTO atlas_migrations(version) VALUES(101);
\endif
COMMIT;
