CREATE TABLE owner_preferences (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    news boolean NOT NULL,
    notifications boolean NOT NULL,
    publishing boolean NOT NULL,
    automatic boolean NOT NULL DEFAULT false,
    channel_id text CHECK (channel_id ~ '^-100[0-9]{1,13}$'),
    trading boolean NOT NULL,
    margin_limit text CHECK (margin_limit ~ '^[0-9]+([.][0-9]{1,8})?$' AND margin_limit::numeric > 0),
    loss_limit text CHECK (loss_limit ~ '^[0-9]+([.][0-9]{1,8})?$' AND loss_limit::numeric > 0),
    CHECK ((margin_limit IS NULL) = (loss_limit IS NULL)),
    CHECK (NOT automatic OR publishing)
);

-- A paused feed retains its history. Resume immediately, including after an upgrade.
CREATE FUNCTION reset_news_clock() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP='INSERT' OR OLD.news IS DISTINCT FROM NEW.news THEN
        UPDATE content_clock SET error=NULL,next_at=now() WHERE task='feeds';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER preferences_news AFTER INSERT OR UPDATE OF news ON owner_preferences
    FOR EACH ROW EXECUTE FUNCTION reset_news_clock();
