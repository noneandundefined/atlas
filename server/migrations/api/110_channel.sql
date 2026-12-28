-- Leave earlier settings intact, including while editing unrelated switches.
-- New bindings must identify a Telegram supergroup/channel in Bot API notation.
ALTER TABLE owner_preferences DROP CONSTRAINT owner_preferences_channel_id_check;

CREATE FUNCTION check_channel_binding() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.channel_id IS NULL OR (TG_OP='UPDATE' AND NEW.channel_id IS NOT DISTINCT FROM OLD.channel_id) THEN
        RETURN NEW;
    END IF;
    IF NEW.channel_id !~ '^-[0-9]{13}$' OR NEW.channel_id::bigint NOT BETWEEN -1997852516352 AND -1000000000001 THEN
        RAISE EXCEPTION 'Invalid channel ID' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER channel_binding BEFORE INSERT OR UPDATE OF channel_id ON owner_preferences
FOR EACH ROW EXECUTE FUNCTION check_channel_binding();
