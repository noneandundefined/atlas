-- A preview belongs to the limits under which it was reviewed. A submission
-- already reserved by the executor must still be reconciled with Walt.
CREATE FUNCTION market_preferences_changed() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NOT NEW.trading OR NEW.margin_limit IS NULL OR NEW.loss_limit IS NULL THEN
        UPDATE market_access SET
            state='disconnected', epoch=epoch+1, trade=false,
            login_url=NULL, sealed=NULL, error=NULL, account=NULL,
            checked_at=NULL, refreshed_at=NULL
        WHERE singleton AND trade;
    END IF;

    UPDATE market_trades SET state='cancelled'
    WHERE state IN ('preparing','waiting_walt','review','confirmed');
    RETURN NEW;
END;
$$;

CREATE TRIGGER market_trading_guard
AFTER UPDATE OF trading, margin_limit, loss_limit ON owner_preferences
FOR EACH ROW
WHEN (OLD.trading IS DISTINCT FROM NEW.trading
   OR OLD.margin_limit::numeric IS DISTINCT FROM NEW.margin_limit::numeric
   OR OLD.loss_limit::numeric IS DISTINCT FROM NEW.loss_limit::numeric)
EXECUTE FUNCTION market_preferences_changed();
