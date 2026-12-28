BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=38) AS installed \gset
\if :installed
\else
ALTER TABLE market_snapshots DROP CONSTRAINT market_snapshots_candles_check,
    ADD CONSTRAINT market_snapshots_candles_check CHECK (jsonb_array_length(candles)<=301);
INSERT INTO atlas_migrations(version) VALUES (38);
\endif
COMMIT;
