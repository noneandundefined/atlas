\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts=on;

DO $$
DECLARE
    c jsonb := '{"contract_id":"test","contract_name":"LINK-USDC","min_size":"0.1",
        "step_size":"0.001","tick_size":"0.01","taker_fee_rate":"0.0005","max_leverage":"20",
        "min_notional":"4.0001","min_margin_quote":"0.20"}';
    snap jsonb := jsonb_build_object('contract',c,'rate',jsonb_build_object('contract_id','test',
          'timestamp_ms',floor(extract(epoch FROM clock_timestamp())*1000)::text,'price','40'),
        'accounts','[{"type":"agent","available":"1.32","currency":"USDT"}]'::jsonb,
        'positions','[{"contract_name":"ETH-USDC","status":"open","side":"long",
          "avg_entry_price":"3100","notional_quote":"30"}]'::jsonb,
        'results','{}'::jsonb,'orders','[]'::jsonb);
    symbol text := 'LINK-USDC';
    pair jsonb := '{"pair":"LINKUSDT"}';
    params jsonb := pair||'{"margin":"1","leverage":"5","side":"short","target_pct":"1",
                           "stop_pct":"3","goal":"60","days":"8"}'::jsonb;
    body text;
    malformed jsonb;
    compact jsonb;
    native jsonb;
    sized jsonb;
BEGIN
    ASSERT outlook_terms('что скажешь про linkusdt?',pair)=pair;
    ASSERT outlook_terms('как тебе LINKUSDT?',params)=pair;
    ASSERT outlook_terms('как тебе BLINKUSDT?',pair) IS NULL;
    ASSERT outlook_terms('LINKUSDT',pair||'{"op":"trade"}') IS NULL;
    ASSERT outlook_terms('LINKUSDT 0,5 и 1,3',pair||'{"margin":"5"}')=pair;
    ASSERT outlook_terms('LINKUSDT 1,3 и 5',pair||'{"margin":1.3,"leverage":"5"}')=
        pair||'{"margin":"1.3","leverage":"5"}';
    ASSERT outlook_terms('LINKUSDT 5',pair||'{"margin":"5","leverage":"5"}')=pair;
    ASSERT outlook_terms('LINKUSDT шорт 1 x5, 1%, 3%, 60 за 8 дней',params)=params;

    body := wallet_outlook(snap,symbol,pair,NULL);
    ASSERT body LIKE '%LINK-USDC · Wallet MCP%' AND body LIKE '%доступно 1.32 USDT%',body;
    ASSERT body LIKE '%4.04 USDC (0.101 LINK)%' AND body LIKE '%20× по контракту%',body;
    ASSERT body LIKE '%лонг ETH-USDC от 3100 USDC%' AND body NOT LIKE '%бюджет маржи%',body;
    ASSERT body LIKE '%при той же цене ≈ 0.1% объёма%' AND body LIKE '%около 20% начальной маржи%',body;
    ASSERT wallet_outlook(jsonb_set(snap,'{accounts,0,available}','"0"'),symbol,pair,NULL) LIKE '%не хватит даже%';
    ASSERT wallet_outlook(snap||'{"accounts":[]}',symbol,pair,NULL) LIKE '%баланс не подтверждён%';

    -- At 40 USDC a budget of 1 USDT at 5x buys 0.125 units. The fee on
    -- the closing leg varies with the exit price, even at a flat taker rate.
    body := wallet_outlook(snap,symbol,params,NULL);
    ASSERT body LIKE '%0.125 LINK ≈ 5 USDC%' AND body LIKE '%от 0.81 USDT%',body;
    ASSERT body LIKE '%Цель 39.6 → 0.045025 USDC после комиссий 0.004975 USDC%',body;
    ASSERT body LIKE '%Стоп 41.2 → убыток 0.155075 USDC с комиссиями 0.005075 USDC%',body;
    ASSERT body LIKE '%60 USDC за 8 д.%недостаточно%' AND length(body)<=1300,body;
    ASSERT body LIKE '%Потеря по стопу больше прибыли у цели%',body;

    body := wallet_outlook(snap,symbol,params||'{"side":"long","goal":"0.05"}',NULL);
    ASSERT body LIKE '%Цель 40.4 → 0.044975 USDC после комиссий 0.005025 USDC%',body;
    ASSERT body LIKE '%Стоп 38.8 → убыток 0.154925 USDC с комиссиями 0.004925 USDC%',body;
    ASSERT body LIKE '%повышение ≈ 1.125% до 40.45 USDC%',body;
    body := wallet_outlook(snap,symbol,params||'{"goal":"0.05"}',NULL);
    ASSERT body LIKE '%снижение ≈ 1.1% до 39.56 USDC%',body;

    body := wallet_outlook(snap,symbol,params-'margin',NULL);
    ASSERT body LIKE '%Какую сумму маржи%' AND body NOT LIKE '%бюджет маржи%',body;
    ASSERT wallet_outlook(snap,symbol,params-'leverage',NULL) LIKE '%Какое плечо%';
    ASSERT wallet_outlook(snap,symbol,params-'side',NULL) LIKE '%Какое направление%';
    ASSERT wallet_outlook(snap,symbol,params-'stop_pct',NULL) LIKE '%до стопа?';
    ASSERT wallet_outlook(snap,symbol,params||'{"margin":"0.80"}',NULL) LIKE '%меньше минимума%';
    ASSERT wallet_outlook(snap,symbol,params||'{"margin":"1.32"}',NULL) LIKE '%не хватает%';
    ASSERT wallet_outlook(snap,symbol,params,'{"symbol":"LINK-USDC","leverage":3}') LIKE '%выше доступного лимита 3×%';
    ASSERT wallet_outlook(snap,symbol,params,'{"risk":"0.10"}') LIKE '%за твои лимиты%';
    ASSERT wallet_outlook(snap,symbol,params,'{"exposure":"34"}') LIKE '%за твои лимиты%';
    ASSERT wallet_outlook(snap,symbol,params||'{"target_pct":"0.05"}',NULL) LIKE '%не покрывает обе комиссии%';
    ASSERT wallet_outlook(snap,symbol,params||'{"stop_pct":"20"}',NULL) LIKE '%Ликвидация возможна%';

    ASSERT wallet_outlook(snap-'rate',symbol,params,NULL) LIKE '%не вернул однозначную цену%';
    ASSERT wallet_outlook(jsonb_set(snap,'{rate,timestamp_ms}','"1"'),symbol,params,NULL) LIKE '%старше минуты%';
    ASSERT wallet_outlook(snap#-'{contract,taker_fee_rate}',symbol,params,NULL) LIKE '%до комиссий%';
    ASSERT wallet_outlook(jsonb_set(snap,'{contract,step_size}','"0"'),symbol,params,NULL) LIKE '%Некорректные параметры%';

    -- The public contract may have lot and tick steps without specifying
    -- minima or fees. A missing timestamp never qualifies for trading.
    compact := snap||jsonb_build_object('contract',c-ARRAY['min_size','min_notional','min_margin_quote','taker_fee_rate'],
        'rate','{"rate":"40"}'::jsonb,'accounts','[]'::jsonb);
    ASSERT walt_projection(compact,symbol) IS NULL;
    ASSERT wallet_margin(compact,symbol,41.2,1,'open',NULL) IS NULL;
    body := wallet_outlook(compact,symbol,pair,NULL);
    ASSERT body LIKE '%Ориентир 40 USDC%время котировки%не указал минимальный объём%20× по контракту%',body;
    ASSERT body NOT LIKE '%доступно 0%' AND body LIKE '%ETH-USDC%',body;
    body := wallet_outlook(compact,symbol,params,NULL);
    ASSERT body LIKE '%Цель 39.6 → 0.05 USDC до комиссий%',body;
    ASSERT body LIKE '%Стоп 41.2 → убыток 0.15 USDC до комиссий%',body;
    ASSERT body NOT LIKE '%после комиссий%' AND body NOT LIKE '%не хватит%'
        AND body LIKE '%Для расчёта чистой цели нужна ставка комиссии%',body;
    ASSERT wallet_outlook(compact||'{"rate":{"rate":"40","timestamp":"bad"}}',symbol,params,NULL) LIKE '%прочитать время%';
    ASSERT wallet_outlook(compact||'{"rate":{"rate":"40","timestamp_ms":null}}',symbol,params,NULL) LIKE '%прочитать время%';
    ASSERT wallet_outlook(compact||'{"rate":{"rate":"40","timestamp_ms":9999999999999}}',symbol,params,NULL) LIKE '%опережает%';
    ASSERT wallet_outlook(compact||'{"rate":{"rate":"40","contractId":"other"}}',symbol,params,NULL) LIKE '%не совпадает контракт%';
    ASSERT wallet_outlook(compact||'{"rate":{"rate":"40","price":"42"}}',symbol,params,NULL) LIKE '%однозначную цену%';
    ASSERT wallet_outlook(compact||'{"rate":{"rate":"0"}}',symbol,params,NULL) LIKE '%однозначную цену%';
    ASSERT wallet_outlook(compact#-'{contract,tick_size}',symbol,params,NULL) LIKE '%не хватает шага%';
    ASSERT wallet_outlook(snap||'{"accounts":[{"type":"main","currency":"USDT","available":"99999"}]}',symbol,pair,NULL)
        NOT LIKE '%99999%';
    -- Four times one dollar no longer buys 0.1 units at 40 when the
    -- opening fee comes out of that dollar. Respect the per-order ceiling.
    native := snap||jsonb_build_object('contract',(c-'min_notional')||
        '{"wallet_amount":true,"min_margin_quote":"1","max_margin_quote":"1","size_decimals":3}'::jsonb);
    sized := wallet_margin(native,symbol,41.2,NULL,'open',NULL);
    ASSERT sized @> '{"margin":"1","leverage":"5","wallet_amount":true}',sized;
    ASSERT wallet_margin(jsonb_set(native,'{contract,max_margin_quote}','"0.99"'),symbol,41.2,NULL,'open',NULL)
        ->>'error'='funds';
    body := wallet_outlook(native,symbol,params-'goal'-'days',NULL);
    ASSERT body LIKE '%Комиссия за вход входит%0.124 LINK%4.96 USDC%',body;
    ASSERT wallet_outlook(native,symbol,params||'{"leverage":"4"}',NULL) LIKE '%меньше минимума%';
    ASSERT walt_projection(native||'{"rate":{"rate":"40","timestamp_ms":1,"candle_interval":"1m"}}',symbol) IS NULL;
    ASSERT walt_projection(native||'{"rate":{"rate":"40","candle_interval":"1m"}}',symbol) IS NULL;
    ASSERT walt_projection(jsonb_set(native,'{rate,rate}','"39"'),symbol) IS NULL;
    FOR malformed IN SELECT value FROM jsonb_array_elements('[
        {"margin":"NaN"},{"leverage":"3.1"},{"margin":"0"},{"margin":1},{"stop_pct":"-1"},
        {"pair":"AVAXUSDT"},{"side":"invalid"},{"days":"2.1"},{"goal":null},{"action":"trade"}
    ]') LOOP
        ASSERT wallet_outlook(snap,symbol,params||malformed,NULL) LIKE '%Не могу сверить параметры%';
    END LOOP;
END $$;
ROLLBACK;
\echo 'Wallet outlook: lot, fees, gross movement, net goal, position, limits and invalid input ok'
