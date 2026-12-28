CREATE TABLE market_access (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    epoch bigint NOT NULL DEFAULT 1,
    state text NOT NULL DEFAULT 'disconnected'
        CHECK (state IN ('disconnected','connecting','consent','connected','failed')),
    trade boolean NOT NULL DEFAULT false,
    demo boolean NOT NULL DEFAULT false,
    login_url text,
    sealed text,
    checked_at timestamptz,
    catalog_version uuid NOT NULL DEFAULT gen_random_uuid(),
    refresh_after timestamptz NOT NULL DEFAULT now(),
    refreshed_at timestamptz,
    account jsonb,
    error text
);
INSERT INTO market_access DEFAULT VALUES;

CREATE TABLE market_contracts (
    symbol text PRIMARY KEY CHECK (symbol ~ '^[A-Z0-9]{1,15}-USDC$'),
    epoch bigint NOT NULL,
    quote jsonb NOT NULL,
    observed_at timestamptz NOT NULL DEFAULT now(),
    requested_at timestamptz,
    scan_after timestamptz NOT NULL DEFAULT now(),
    scanned_at timestamptz,
    error text,
    analysis jsonb,
    orders jsonb
);
CREATE INDEX market_scan ON market_contracts(epoch,scan_after);
CREATE TABLE market_favorites (symbol text PRIMARY KEY REFERENCES market_contracts(symbol));
CREATE FUNCTION market_invalidate_catalog() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE market_access SET catalog_version=gen_random_uuid();
    RETURN NULL;
END
$$;
CREATE TRIGGER market_catalog_changed AFTER INSERT OR UPDATE OR DELETE ON market_contracts
FOR EACH STATEMENT EXECUTE FUNCTION market_invalidate_catalog();
CREATE TRIGGER market_favorites_changed AFTER INSERT OR UPDATE OR DELETE ON market_favorites
FOR EACH STATEMENT EXECUTE FUNCTION market_invalidate_catalog();
CREATE TABLE market_signals (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    symbol text NOT NULL REFERENCES market_contracts(symbol),
    data jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    notified boolean NOT NULL DEFAULT false,
    UNIQUE (symbol,expires_at)
);

CREATE TABLE market_trades (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    epoch bigint NOT NULL,
    demo boolean NOT NULL,
    request_id text UNIQUE NOT NULL,
    proposal jsonb NOT NULL,
    review jsonb,
    state text NOT NULL CHECK (state IN (
        'preparing','waiting_walt','review','confirmed','cancelled','expired',
        'changed','rejected','unknown','pending','filled','partially_filled','failed','canceled'
    )),
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL DEFAULT now()+interval '60 seconds',
    confirmed_at timestamptz,
    submitted_at timestamptz,
    order_id text UNIQUE,
    checked_at timestamptz,
    protection boolean,
    receipt jsonb
);
-- The executor holds exactly one single-use capability in private memory.
CREATE UNIQUE INDEX market_one_preview ON market_trades ((true))
    WHERE state IN ('preparing','waiting_walt','review','confirmed','unknown','pending');
CREATE VIEW market_public_trades AS
SELECT id::text AS id, demo, request_id, proposal, review,
       CASE WHEN state IN ('preparing','waiting_walt','review','confirmed') AND expires_at<=now()
            THEN 'expired' ELSE state END AS state,
       created_at, expires_at, confirmed_at, submitted_at, order_id, checked_at, protection, receipt
FROM market_trades;

CREATE TABLE market_capital (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    request_id text UNIQUE NOT NULL,
    recorded_at timestamptz NOT NULL DEFAULT now(),
    currency text NOT NULL CHECK (currency ~ '^[A-Z]{3,6}$'),
    target numeric(24,8) NOT NULL CHECK (target>0),
    capital numeric(24,8) NOT NULL CHECK (capital>=0),
    infrastructure numeric(24,8) NOT NULL CHECK (infrastructure>=0),
    income numeric(24,8) CHECK (income>=0)
);

-- Preserve missing results. Never infer net PnL from a closing-order ROI.
CREATE FUNCTION market_decimal(value text) RETURNS numeric
LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE WHEN value ~ '^-?[0-9]{1,18}([.][0-9]{1,18})?$' THEN value::numeric END
$$;

CREATE VIEW market_performance AS
WITH fills AS (
    SELECT o->>'position_id' AS position_id,
           count(*) FILTER (WHERE o->>'category'='open') AS entries,
           count(*) FILTER (WHERE o->>'category'='close') AS exits,
           bool_and(market_decimal(o->>'total_fee_charged') IS NOT NULL AND
                (o->>'category'='open' OR market_decimal(o->>'pnl_quote') IS NOT NULL)) AS settled,
           sum(market_decimal(o->>'total_fee_charged')) AS fees,
           sum(market_decimal(o->>'pnl_quote')) FILTER (WHERE o->>'category'='close') AS gross,
           sum(market_decimal(o->>'filled_base_amount')) FILTER (WHERE o->>'category'='open') AS opened,
           sum(market_decimal(o->>'filled_base_amount')) FILTER (WHERE o->>'category'='close') AS closed
    FROM market_access a JOIN market_contracts c USING(epoch)
    CROSS JOIN LATERAL jsonb_array_elements(c.orders) o
    WHERE a.state='connected' AND o->>'status' IN ('filled','partially_filled')
    GROUP BY o->>'position_id'
), positions AS (
    SELECT p->>'id' AS position_id, p->>'contract_name' AS symbol,
           p->>'side' AS side, p->>'status' AS status,
           CASE WHEN p->>'closed_at' ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T'
                THEN left(p->>'closed_at',10) END AS day,
           market_decimal(p->>'funding_paid_quote') AS funding
    FROM market_access a CROSS JOIN LATERAL jsonb_array_elements(a.account->'positions') p
    WHERE a.state='connected'
)
SELECT position_id, symbol, side, status, day, fees::text, gross::text, funding::text,
       CASE WHEN status='closed' AND entries>0 AND exits>0 AND opened=closed AND settled
            THEN (gross - fees + funding)::text END AS net
FROM positions LEFT JOIN fills USING(position_id);

-- Compute in PostgreSQL numeric. Null data, conflicting orders and excessive risk all fail closed.
CREATE FUNCTION market_check_order(snapshot jsonb, proposal jsonb, cap numeric, loss_limit numeric)
RETURNS jsonb LANGUAGE sql STABLE STRICT AS $$
WITH spec AS (
    SELECT snapshot->'contract' AS c, snapshot->'rate' AS rate,
           market_decimal(proposal->>'amount') AS margin,
           market_decimal(proposal->>'take_profit') AS tp,
           market_decimal(proposal->>'stop_loss') AS sl,
           (proposal->>'leverage')::integer AS lev,
           proposal->>'side' AS side
), numbers AS (
    SELECT *, market_decimal(coalesce(rate->>'price',rate->>'rate')) AS price,
           market_decimal(c->>'tick_size') AS tick,
           market_decimal(c->>'taker_fee_rate') AS fee,
           market_decimal(c->>'step_size') AS lot,
           market_decimal(c->>'min_size') AS min_size,
           market_decimal(c->>'maintenance_margin_rate') AS maintenance,
           coalesce((c->>'wallet_amount')::boolean,false) AS wallet,
           (SELECT market_decimal(coalesce(b->>'available_balance',b->>'available'))
            FROM jsonb_array_elements(snapshot->'accounts') b
            WHERE coalesce(b->>'currency',b->>'asset')='USDT' AND coalesce(b->>'type','agent')='agent') AS balance
    FROM spec
), sized AS (
    SELECT *, margin * lev / nullif(1+CASE WHEN wallet THEN lev*fee ELSE 0 END,0) AS notional
    FROM numbers
)
SELECT jsonb_build_object(
    'arguments',jsonb_build_object('contractId',coalesce(c->'contract_id',c->'id'),'side',side,
        'leverage',lev,'margin',proposal->>'amount','price',price::text,
        'takeProfit',proposal->>'take_profit','stopLoss',proposal->>'stop_loss'),
    'wallet_amount',wallet,'contract',c,'fee_estimate_usdc',round(notional*fee,8)::text,
    'loss_at_stop_usdc',round(notional*(abs(price-sl)/nullif(price,0)+2*fee),8)::text,
    'margin_currency','USDT','price_currency','USDC')
FROM sized
WHERE snapshot#>>'{readiness,ready}'='true' AND snapshot#>>'{readiness,issues}'='0'
  AND market_decimal(rate->>'timestamp_ms') BETWEEN extract(epoch FROM clock_timestamp())*1000-60000
                                               AND extract(epoch FROM clock_timestamp())*1000+2000
  AND coalesce(c->>'contract_name',c->>'name')=proposal->>'symbol'
  AND lev BETWEEN 1 AND least(5,market_decimal(c->>'max_leverage'))
  AND market_decimal(c->>'max_leverage') IS NOT NULL
  AND margin BETWEEN market_decimal(c->>'min_margin_quote') AND cap
  AND (c->>'max_margin_quote' IS NULL OR margin<=market_decimal(c->>'max_margin_quote'))
  AND fee BETWEEN 0 AND 0.1 AND price>0 AND tp>0 AND sl>0 AND tick>0
  AND mod(tp,nullif(tick,0))=0 AND mod(sl,nullif(tick,0))=0
  AND ((side='long' AND sl<price AND price<tp) OR (side='short' AND tp<price AND price<sl))
  AND balance>=margin+CASE WHEN wallet THEN 0 ELSE fee*notional END
  AND (lot IS NULL OR (lot>0 AND floor(notional/nullif(price*lot,0))*lot>=min_size))
  AND (c->>'min_notional' IS NULL OR notional>=market_decimal(c->>'min_notional'))
  AND (NOT wallet OR (min_size>0 AND lot>0 AND market_decimal(c->>'max_margin_quote')>0))
  AND abs(price-sl)/nullif(price,0)+coalesce(maintenance,0.05)+2*fee<1.0/lev
  AND least(abs(tp-price),abs(sl-price))>=price*coalesce(market_decimal(c->>'tpsl_buffer_pct'),0)
  AND market_decimal(snapshot#>>'{results,daily_loss_quote}')>=0
  AND market_decimal(snapshot#>>'{results,daily_loss_quote}')+
      notional*(abs(price-sl)/nullif(price,0)+2*fee)<=loss_limit
  AND NOT EXISTS (SELECT FROM jsonb_array_elements(snapshot->'orders') o
                  WHERE coalesce(o->>'status','unknown') NOT IN ('filled','partially_filled','failed','canceled'))
  AND NOT EXISTS (SELECT FROM jsonb_array_elements(snapshot->'positions') p
                  WHERE coalesce(p->>'status','unknown')<>'closed')
$$;
