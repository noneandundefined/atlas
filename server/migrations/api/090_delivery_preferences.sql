-- Producers include both the C workers and media jobs created directly in SQL.
CREATE FUNCTION notification_delivery_policy() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (SELECT FROM owner_preferences WHERE notifications FOR SHARE) THEN
        NEW.delivery := 'internal';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER notification_delivery BEFORE INSERT ON notifications
FOR EACH ROW WHEN (NEW.delivery='pending') EXECUTE FUNCTION notification_delivery_policy();

CREATE FUNCTION reset_delivery_permissions() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    moved boolean := OLD.channel_id IS DISTINCT FROM NEW.channel_id;
BEGIN
    IF OLD.notifications AND NOT NEW.notifications THEN
        UPDATE notifications SET delivery='internal' WHERE delivery='pending';
    END IF;

    -- Consent for an old channel cannot authorize a different destination.
    IF moved THEN
        NEW.automatic := false;
    END IF;

    IF moved OR (OLD.publishing AND NOT NEW.publishing) OR
       (OLD.automatic AND NOT NEW.automatic) THEN
        UPDATE posts SET status='draft',version=version+1,ready_at=NULL,due_at=NULL,
            auto_publish=false,channel_id=NULL,threads_rev=NULL,updated_at=now(),
            error=CASE WHEN moved THEN 'channel_changed' ELSE 'review_required' END
        WHERE status IN ('review','scheduled') AND (
            (moved AND channels ? 'telegram') OR
            (NOT NEW.publishing AND status='scheduled') OR
            (NOT NEW.automatic AND auto_publish)
        );

        IF NOT NEW.automatic THEN
            UPDATE automations SET auto_publish=false WHERE auto_publish;
            UPDATE media_settings SET auto_release=false WHERE auto_release;
            UPDATE media_jobs SET auto_release=false
            WHERE auto_release AND state IN ('queued','rendering','review','approved');
        END IF;

        IF NOT NEW.publishing THEN
            UPDATE media_jobs SET state='review'
            WHERE kind='studio' AND state='approved' AND destination<>'';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER preferences_delivery BEFORE UPDATE ON owner_preferences
FOR EACH ROW EXECUTE FUNCTION reset_delivery_permissions();
