-- No preview made using the old policy may execute under the new one.
UPDATE market_trades SET state='cancelled'
WHERE state IN ('preparing','waiting_walt','review','confirmed');

DROP TRIGGER market_trading_guard ON owner_preferences;
DROP FUNCTION market_preferences_changed();
ALTER TABLE owner_preferences DROP COLUMN margin_limit, DROP COLUMN loss_limit;

CREATE FUNCTION market_trading_disabled() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE market_access SET state='disconnected',epoch=epoch+1,trade=false,
        login_url=NULL,sealed=NULL,error=NULL,account=NULL,checked_at=NULL,refreshed_at=NULL
    WHERE singleton AND trade;
    UPDATE market_trades SET state='cancelled'
    WHERE state IN ('preparing','waiting_walt','review','confirmed');
    RETURN NEW;
END;
$$;
CREATE TRIGGER market_trading_guard AFTER UPDATE OF trading ON owner_preferences
FOR EACH ROW WHEN (OLD.trading AND NOT NEW.trading) EXECUTE FUNCTION market_trading_disabled();

-- Market prices and order amounts are decimal strings. ATR is in thousandths
-- of a tick. The 1:3 ratio refers to distances from the quoted entry price.
CREATE FUNCTION market_size_order(snapshot jsonb, intent jsonb, analysis jsonb)
RETURNS jsonb LANGUAGE plpgsql STRICT AS $$
DECLARE
    c jsonb := snapshot->'contract';
    side text := intent->>'side';
    direction integer := CASE side WHEN 'long' THEN 1 WHEN 'short' THEN -1 END;
    price numeric := market_decimal(coalesce(snapshot#>>'{rate,price}',snapshot#>>'{rate,rate}'));
    tick numeric := market_decimal(c->>'tick_size');
    fee numeric := market_decimal(c->>'taker_fee_rate');
    buffer numeric := coalesce(market_decimal(c->>'tpsl_buffer_pct'),0);
    atr numeric := market_decimal(analysis#>>'{decision,indicators,atr}');
    closed numeric := market_decimal(analysis#>>'{snapshot,closed_ms}');
    day_loss numeric := market_decimal(snapshot#>>'{results,daily_loss_quote}');
    balance numeric;
    distance numeric;
    budget numeric;
    margin numeric;
    proposal jsonb;
    checked jsonb;
BEGIN
    SELECT min(market_decimal(coalesce(a->>'available_balance',a->>'available'))) INTO balance
    FROM jsonb_array_elements(snapshot->'accounts') a
    WHERE coalesce(a->>'currency',a->>'asset')='USDT' AND coalesce(a->>'type','agent')='agent'
    HAVING count(*)=1;

    IF (direction IS NOT NULL AND price>0 AND tick>0 AND mod(price,nullif(tick,0))=0
        AND fee BETWEEN 0 AND 0.1 AND buffer>=0 AND balance>0 AND day_loss>=0 AND atr>0
        AND analysis->>'symbol'=intent->>'symbol' AND analysis#>>'{snapshot,reason}'='ready'
        AND analysis#>>'{decision,indicators,precision}'='1000'
        AND market_decimal(analysis#>>'{snapshot,instrument,step_units}')=tick*100000000
        AND closed=extract(epoch FROM date_trunc('hour',clock_timestamp()))*1000-1
        AND jsonb_typeof(snapshot->'positions')='array' AND jsonb_typeof(snapshot->'orders')='array'
    ) IS NOT TRUE THEN
        RETURN NULL;
    END IF;

    distance := tick*greatest(ceil(2*atr/1000),ceil(price*0.005/tick),floor(price*buffer/tick)+1);
    IF distance<=price*fee*2 OR price-direction*distance<=0 OR price+direction*3*distance<=0 THEN
        RETURN NULL;
    END IF;

    -- One unlevered position. Include both taker fees and the higher short
    -- closing notional. Never round up to satisfy a venue minimum.
    budget := trunc(balance*0.0025,8);
    margin := trunc(least(balance*0.10, budget/(distance/price+fee*(2+distance/price)),
                          market_decimal(c->>'max_margin_quote')), 6);
    IF margin<=0 THEN
        RETURN NULL;
    END IF;

    proposal := jsonb_build_object('symbol',intent->>'symbol','side',side,'leverage',1,
        'amount',trim_scale(margin)::text,
        'stop_loss',trim_scale(price-direction*distance)::text,
        'take_profit',trim_scale(price+direction*3*distance)::text);
    checked := market_check_order(snapshot,proposal,margin,day_loss+budget);
    IF checked IS NULL THEN
        RETURN NULL;
    END IF;

    RETURN checked || jsonb_build_object('available_usdt',trim_scale(balance)::text,
        'risk_budget_usdc',trim_scale(budget)::text,'closed_ms',closed::bigint,
        'loss_at_stop_usdc',trim_scale(ceil(margin*(distance/price+fee*(2+distance/price))*100000000)/100000000)::text,
        'atr_ticks',atr::text,'ratio','1:3');
END;
$$;
