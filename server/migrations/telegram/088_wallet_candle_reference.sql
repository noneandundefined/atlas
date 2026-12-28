BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=88) AS installed \gset
\if :installed
\else

CREATE FUNCTION walt_closed_reference_price(snap jsonb,symbol text) RETURNS numeric LANGUAGE sql STABLE AS $$
    SELECT price
    FROM (SELECT walt_amount(snap#>>'{reference_rate,price}') AS price,
                 walt_amount(snap#>>'{reference_rate,close_ms}') AS stamp,
                 CASE snap#>>'{reference_rate,interval}' WHEN '1m' THEN 60000 WHEN '15m' THEN 900000 END AS width) ref
    WHERE price>0 AND mod(stamp,width)=0
      AND extract(epoch FROM statement_timestamp())*1000-stamp BETWEEN 0 AND 2*width
      AND COALESCE(snap#>>'{contract,contract_name}',snap#>>'{contract,name}')=symbol
$$;

CREATE OR REPLACE FUNCTION walt_calculation_price(snap jsonb,symbol text) RETURNS numeric LANGUAGE sql STABLE AS $$
    SELECT COALESCE(walt_closed_reference_price(snap,symbol),(SELECT v.price
        FROM wallet_outlook_price(snap->'contract',snap->'rate',symbol) v WHERE v.problem IS NULL))
$$;

ALTER FUNCTION wallet_outlook_with_terms(jsonb,text,jsonb,jsonb) RENAME TO wallet_outlook_latest_rate;
CREATE FUNCTION wallet_outlook_with_terms(snap jsonb,symbol text,terms jsonb,limits jsonb)
RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
    r jsonb := snap->'reference_rate';
    frame text := r->>'interval';
    stamp numeric := walt_amount(r->>'close_ms');
    price numeric := walt_closed_reference_price(snap,symbol);
    result text;
    note text;
BEGIN
    -- This response is read-only. No reference candle can end up in the
    -- executor's walt_projection(), price gate or order preview.
    IF price IS NULL THEN
        RETURN wallet_outlook_latest_rate(snap,symbol,terms,limits);
    END IF;

    note := format('Закрытие свечи Wallet %s · %s UTC. По этой цене можно оценить сценарий.',
        frame,to_char(('epoch'::timestamptz+stamp*interval '1 millisecond') AT TIME ZONE 'UTC',
            'DD.MM.YYYY HH24:MI'));
    result := wallet_outlook_latest_rate(
        jsonb_set(snap,'{rate}',jsonb_build_object('price',trim_scale(price)::text)),symbol,terms,limits);
    RETURN replace(result,'Wallet не указал время котировки. Свежесть цены проверить нельзя.',note);
END $$;

INSERT INTO atlas_migrations(version) VALUES(88);
\endif
COMMIT;
