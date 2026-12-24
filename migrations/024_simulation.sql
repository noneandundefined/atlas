BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=24) AS installed \gset
\if :installed
\else

-- The two simulated modes have independent, reproducible execution records.
-- Manual entries live in spot_journal and cannot be written by either path.
ALTER TABLE market_runs ADD COLUMN execution_policy text,
    ADD COLUMN period_start_ms bigint, ADD COLUMN period_end_ms bigint;
UPDATE market_runs SET execution_policy=CASE WHEN mode='backtest' THEN execution->>'execution' ELSE 'observation_v1' END,
    period_start_ms=(snapshot#>>'{candles,0,0}')::bigint,period_end_ms=(snapshot->>'closed_ms')::bigint;
ALTER TABLE market_runs ALTER COLUMN execution_policy SET NOT NULL;

-- One independent virtual entry using the observed best price. No real
-- account, wallet, order queue or HTTP operation exists in this function.
CREATE FUNCTION paper_entry(snap jsonb,d jsonb) RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    levels jsonb := d->'levels';
    book jsonb := snap#>'{metrics,liquidity}';
    limits jsonb := snap#>'{instrument,limits}';
    tick numeric := (snap#>>'{instrument,step_units}')::numeric/100000000;
    step_qty numeric := (limits->>'lot')::numeric/100000000;
    min_qty numeric := (limits->>'minimum')::numeric/100000000;
    max_qty numeric := (limits->>'maximum')::numeric/100000000;
    cap numeric := (limits->>'cap')::numeric/100000000;
    min_value numeric := (limits->>'notional')::numeric/100000000;
    side text := levels->>'side';
    quote_side text := CASE side WHEN 'long' THEN 'ask' ELSE 'bid' END;
    quote_ticks numeric := (book->>quote_side)::numeric;
    available numeric := (book->>(quote_side||'_units'))::numeric/100000000;
    amount numeric;
    price numeric;
    expenses numeric;
    rate numeric := ((d#>>'{rules,fee_bps}')::numeric+(d#>>'{rules,slippage_bps}')::numeric)/10000;
BEGIN
    IF d->>'status'<>'candidate' THEN
        RETURN jsonb_build_object('state','rejected','reason',d->>'reason');
    END IF;
    IF step_qty IS NULL OR quote_ticks IS NULL OR available IS NULL OR
       quote_ticks<=least((levels->>'stop')::numeric,(levels->>'target')::numeric) OR
       quote_ticks>=greatest((levels->>'stop')::numeric,(levels->>'target')::numeric) THEN
        RETURN '{"state":"rejected","reason":"quote_or_limits"}'::jsonb;
    END IF;
    price := quote_ticks*tick;
    amount := step_qty*greatest(ceil(min_qty/step_qty),ceil(min_value/(price*step_qty)));
    IF amount>available OR amount>max_qty OR amount*price<min_value OR (cap>0 AND amount*price>cap) THEN
        RETURN '{"state":"rejected","reason":"quantity"}'::jsonb;
    END IF;
    expenses := ceil(quote_ticks*rate)*tick*amount;
    RETURN jsonb_build_object('state','virtual_entry','side',side,'quote',quote_side,'price',trim_scale(price)::text,
        'quantity',trim_scale(amount)::text,'entry_cost',trim_scale(expenses)::text);
END $$;

CREATE FUNCTION simulation_record() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.period_start_ms := (NEW.snapshot#>>'{candles,0,0}')::bigint;
    NEW.period_end_ms := (NEW.snapshot->>'closed_ms')::bigint;
    IF NEW.mode='backtest' THEN
        NEW.execution_policy := NEW.execution->>'execution';
        NEW.period_start_ms := (NEW.snapshot->'candles'->((NEW.execution->>'split')::int)->>0)::bigint;
    ELSIF NEW.mode='paper' THEN
        NEW.execution_policy := 'virtual_best_quote_minimum_lot_v1';
        NEW.execution := paper_entry(NEW.snapshot,NEW.decision);
    ELSE
        NEW.execution_policy := 'observation_v1';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER store_simulation BEFORE INSERT ON market_runs FOR EACH ROW EXECUTE FUNCTION simulation_record();

ALTER FUNCTION spot_command(updates,bigint) RENAME TO portfolio_before_modes;
CREATE FUNCTION spot_command(src updates,jid bigint) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    line text := btrim(src.event->>'text');
    requested text := split_part(line,' ',2);
    history text;
BEGIN
    IF line='/history real' THEN
        SELECT string_agg(to_char(recorded_at AT TIME ZONE 'UTC','DD.MM HH24:MI')||' · '||records.line,
            E'\n' ORDER BY job_id DESC) INTO history
          FROM (SELECT * FROM spot_journal WHERE space_id=src.memory_id AND kind<>'note' ORDER BY job_id DESC LIMIT 12) records;
        RETURN E'Личный счёт · ручные записи UTC · биржей не подтверждены\n'||COALESCE(history,'Нет записей.');
    ELSIF line IN ('/history paper','/history backtest') THEN
        SELECT string_agg(format('#%s · %s · %s %s · %s',job_id,to_char(created_at AT TIME ZONE 'UTC','DD.MM HH24:MI'),
            snapshot#>>'{instrument,contract}',snapshot#>>'{parameters,interval}',
            CASE WHEN mode='backtest' THEN 'закрыто '||(execution->>'closed')||' · итог в тиках '||(execution->>'net_ticks')
                 WHEN execution->>'state'='virtual_entry' THEN 'виртуальный вход '||(execution->>'quantity')||' по '||(execution->>'price')
                 ELSE 'пропуск · '||(execution->>'reason') END),E'\n' ORDER BY job_id DESC) INTO history
          FROM (SELECT * FROM market_runs WHERE space_id=src.memory_id AND mode=requested ORDER BY job_id DESC LIMIT 12) records;
        RETURN 'Симуляция · '||requested||E' · UTC\n'||COALESCE(history,'Нет запусков.');
    END IF;
    RETURN portfolio_before_modes(src,jid);
END $$;

INSERT INTO atlas_migrations(version) VALUES (24);
\endif
COMMIT;
