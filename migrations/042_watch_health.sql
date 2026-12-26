BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=42) AS installed \gset
\if :installed
\else

-- Missing observations have no candle timestamp. Keep the outage latch
-- separate from scan_last, so recovery cannot duplicate a candle alert.
ALTER TABLE schedules ADD COLUMN scan_outage boolean NOT NULL DEFAULT false;
ALTER FUNCTION scan_notify(updates,bigint,jsonb,jsonb) RENAME TO scan_before_health;
CREATE FUNCTION scan_notify(src updates,jid bigint,snap jsonb,d jsonb) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    task schedules;
    cfg schedule_settings;
BEGIN
    SELECT s.* INTO task FROM schedules s JOIN schedule_runs r ON r.schedule_id=s.id
      WHERE r.job_id=jid AND s.space_id=src.memory_id AND s.purpose='scan' AND s.enabled
        AND s.active_version=(src.event->>'version')::bigint AND s.scan_since<=src.received_at FOR UPDATE OF s;
    IF NOT FOUND THEN
        RETURN false;
    END IF;
    IF snap IS NOT NULL AND (task.scan_symbol IS DISTINCT FROM snap#>>'{instrument,contract}'
       OR task.scan_frame IS DISTINCT FROM snap#>>'{parameters,interval}') THEN
        RETURN false;
    END IF;
    IF snap->>'reason'='ready' THEN
        IF task.scan_outage THEN
            UPDATE schedules SET scan_outage=false WHERE id=task.id;
        END IF;
        RETURN scan_before_health(src,jid,snap,d);
    END IF;
    IF EXISTS (SELECT FROM schedule_runs WHERE job_id=jid AND origin='manual') THEN
        RETURN true;
    END IF;
    SELECT * INTO cfg FROM schedule_settings WHERE bot_id=src.bot_id AND owner_id=src.owner_id;
    IF NOT FOUND OR quiet_end(cfg,now())>now() OR task.scan_outage THEN
        RETURN false;
    END IF;
    UPDATE schedules SET scan_outage=true WHERE id=task.id;
    RETURN true;
END $$;

INSERT INTO atlas_migrations(version) VALUES (42);
\endif
COMMIT;
