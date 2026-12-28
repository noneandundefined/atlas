-- This compatible update also runs on installations pinned to the study-book
-- release. No change to the worker or executor database contract is required.
BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT to_regprocedure('post_plan_before_index_requests(updates,bigint)') IS NOT NULL AS installed \gset
\if :installed
\else
\ir index_requests.sql
ALTER FUNCTION assistant_reply_context(updates,bigint) RENAME TO reply_context_before_owner;
\ir official_feeds.sql
\endif
SELECT to_regprocedure('owner_reply_tool_upgrade(jsonb,jsonb)') IS NOT NULL AS installed \gset
\if :installed
\else
\ir owner_reply.sql
\endif
SELECT to_regprocedure('editorial_tools()') IS NOT NULL AS installed \gset
\if :installed
\else
\ir natural_settings.sql
\ir dialog_tools.sql
\endif
COMMIT;
