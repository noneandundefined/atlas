BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=68) AS installed \gset
\if :installed
\else

CREATE OR REPLACE FUNCTION walt_projection(snapshot jsonb,symbol text) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    contract jsonb := snapshot->'contract';
    rate jsonb := snapshot->'rate';
    balance jsonb;
    stamp numeric := walt_amount(COALESCE(rate->>'timestamp_ms',rate->>'timestamp'));
    current_price numeric := walt_amount(COALESCE(rate->>'price',rate->>'rate'));
    mark numeric := walt_amount(rate->>'mark_price');
    available numeric;
    max_leverage numeric := walt_amount(contract->>'max_leverage');
    floor_amount numeric := walt_amount(COALESCE(contract->>'min_margin_quote',contract->>'min_margin'));
    positions jsonb := snapshot->'positions';
    orders jsonb := snapshot->'orders';
    results jsonb := snapshot->'results';
    active_orders int;
    opened int;
    filled numeric;
    age numeric;
BEGIN
    -- Perps latest_rate may omit time. Only the executor can attach a candle
    -- witness after matching the contract, current server minute and close.
    -- The timestamp is the start of that minute, never the local read time.
    IF (rate ? 'candle_interval' AND
        (rate->>'candle_interval' IS DISTINCT FROM '1m' OR stamp IS NULL
         OR stamp IS DISTINCT FROM walt_amount(rate->>'timestamp_ms') OR mod(stamp,60000)<>0
         OR stamp<>floor(extract(epoch FROM clock_timestamp())/60)*60000))
       OR (rate ? 'price' AND rate ? 'rate'
           AND walt_amount(rate->>'price') IS DISTINCT FROM walt_amount(rate->>'rate'))
       OR (rate ? 'contractId' AND rate->>'contractId' IS DISTINCT FROM COALESCE(contract->>'contract_id',contract->>'id'))
       OR (rate ? 'contract_id' AND rate->>'contract_id' IS DISTINCT FROM COALESCE(contract->>'contract_id',contract->>'id')) THEN
        RETURN NULL;
    END IF;
    IF jsonb_typeof(snapshot->'accounts') IS DISTINCT FROM 'array' OR
       jsonb_typeof(positions) IS DISTINCT FROM 'array' OR jsonb_typeof(orders) IS DISTINCT FROM 'array' OR
       jsonb_typeof(results) IS DISTINCT FROM 'object' OR
       COALESCE(contract->>'contract_name',contract->>'name') IS DISTINCT FROM symbol OR
       COALESCE(contract->>'contract_id',contract->>'id') IS NULL OR
       COALESCE(rate->>'contract_id',rate->>'contractId',contract->>'contract_id',contract->>'id')
            IS DISTINCT FROM COALESCE(contract->>'contract_id',contract->>'id') THEN
        RETURN NULL;
    END IF;
    IF jsonb_array_length(snapshot->'accounts')=0 THEN
        available := 0;
    ELSE
        SELECT a INTO balance FROM jsonb_array_elements(snapshot->'accounts') a
          WHERE COALESCE(a->>'type','agent') IN ('agent','perps','agentic') AND
                COALESCE(a->>'currency',a->>'asset')='USDT';
        IF balance IS NULL OR (SELECT count(*) FROM jsonb_array_elements(snapshot->'accounts') a
           WHERE COALESCE(a->>'type','agent') IN ('agent','perps','agentic') AND
                 COALESCE(a->>'currency',a->>'asset')='USDT')<>1 THEN
            RETURN NULL;
        END IF;
        available := walt_amount(COALESCE(balance->>'available',balance->>'available_balance',balance->>'balance'));
    END IF;
    IF available IS NULL OR available<0 OR COALESCE(current_price,0)<=0 OR
       COALESCE(max_leverage,0)<=0 OR stamp IS NULL THEN
        RETURN NULL;
    END IF;
    IF stamp<100000000000 THEN
        stamp := stamp*1000;
    END IF;
    age := extract(epoch FROM clock_timestamp())-stamp/1000;
    IF age < -2 OR age>60 THEN
        RETURN NULL;
    END IF;

    SELECT count(*) INTO active_orders FROM jsonb_array_elements(orders) a
      WHERE a->>'status' IN ('pending','processing','processed');
    SELECT count(*) INTO opened FROM jsonb_array_elements(positions) a WHERE a->>'status'<>'closed';
    SELECT walt_amount(a->>'filled_price') INTO filled FROM jsonb_array_elements(orders) a
      WHERE a->>'status' IN ('filled','partially_filled') AND walt_amount(a->>'filled_price')>0 LIMIT 1;
    RETURN jsonb_build_object('price',current_price,'mark',mark,'filled',filled,'available',available,
        'leverage',max_leverage,'minimum',floor_amount,'active',active_orders,'opened',opened,'age',age,
        'stamp',stamp,'result',walt_amount(COALESCE(results->>'net_pnl_quote',results->>'net_result_quote')),
        'issues',(snapshot#>>'{readiness,issues}')::int);
END $$;

CREATE OR REPLACE FUNCTION wallet_margin(snap jsonb,symbol text,stop numeric,requested numeric,adjust text,limits jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    q jsonb := walt_projection(snap,symbol);
    contract jsonb := snap->'contract';
    price numeric := (q->>'price')::numeric;
    available numeric := (q->>'available')::numeric;
    inclusive boolean := COALESCE(contract->'wallet_amount'='true'::jsonb,false);
    ceiling numeric := walt_amount(contract->>'max_margin_quote');
    places numeric := walt_amount(contract->>'size_decimals');
    unit numeric;
    factor numeric;
    fee numeric := walt_amount(contract->>'taker_fee_rate');
    lot numeric := walt_amount(contract->>'min_size');
    step numeric := walt_amount(contract->>'step_size');
    nominal numeric := walt_amount(contract->>'min_notional');
    collateral numeric := (q->>'minimum')::numeric;
    maintenance numeric := walt_amount(contract->>'maintenance_margin_rate');
    reserve numeric := greatest(0.01,(limits->>'reserve')::numeric);
    cap int := least(20,floor((q->>'leverage')::numeric),(limits->>'leverage')::numeric);
    fee_rate numeric;
    buffer_rate numeric;
    lower_bound numeric;
    upper_bound numeric;
    minimum numeric;
    wanted numeric := requested;
    chosen numeric;
    leverage integer;
    candidate numeric;
    key text;
BEGIN
    IF q IS NULL OR price<=0 OR COALESCE(fee,-1)<0 OR fee>=1 OR cap<1 OR COALESCE(stop,0)<=0 OR
       (limits IS NOT NULL AND limits->>'symbol' IS DISTINCT FROM symbol) THEN
        RETURN NULL;
    END IF;
    FOREACH key IN ARRAY ARRAY['min_size','step_size','min_notional','min_margin_quote','maintenance_margin_rate'] LOOP
        IF contract ? key AND COALESCE(walt_amount(contract->>key),-1)<0 THEN
            RETURN NULL;
        END IF;
    END LOOP;
    IF greatest(lot,nominal,collateral,0)<=0 OR maintenance>=1 THEN
        RETURN NULL;
    END IF;
    -- In the public protocol the committed USDT amount includes the opening
    -- fee. min_size_quote and max_size_quote bound that amount, not notional.
    IF inclusive THEN
        IF COALESCE(step,0)<=0 OR (contract ? 'max_margin_quote' AND COALESCE(ceiling,0)<=0)
           OR (contract ? 'size_decimals' AND (places IS NULL OR places<>trunc(places) OR places NOT BETWEEN 0 AND 12)) THEN
            RETURN NULL;
        END IF;
        IF places IS NOT NULL THEN
            unit := 1/power(10::numeric,places::int);
            IF mod(greatest(step,unit),least(step,unit))<>0 THEN
                RETURN NULL;
            END IF;
            step := greatest(step,unit);
        END IF;
    END IF;
    IF step>0 THEN
        lot := greatest(step,ceil(greatest(lot,nominal/price,0)/step)*step);
    END IF;
    nominal := greatest(lot*price,nominal,0);
    fee_rate := fee*(price+stop)/price;
    -- Allow two basis points per side for slippage. Require at least
    -- twice the estimated loss and maintenance at the stop in collateral.
    buffer_rate := abs(price-stop)/price+fee_rate+0.0004+
                   COALESCE(maintenance,0)*greatest(price,stop)/price;
    IF adjust='minus' THEN
        wanted := requested-0.01;
    ELSIF adjust='plus' THEN
        wanted := requested+0.01;
    END IF;

    FOR n IN 1..cap LOOP
        EXIT WHEN n*buffer_rate*2>=1;
        -- N = committed amount * leverage / (1 + leverage * taker rate).
        -- Allow the same 2 bp sizing cushion as the stop stress calculation.
        -- Reserve both fees on legacy contracts, only the close on inclusive ones.
        factor := CASE WHEN inclusive THEN 1+n*fee ELSE 1 END;
        lower_bound := ceil(greatest(collateral,
            nominal*factor*(CASE WHEN inclusive THEN 1.0002 ELSE 1 END)/n,0.01)*100)/100;
        upper_bound := floor(least((available-reserve)*factor/(1+n*fee_rate),
            (limits->>'exposure')::numeric*factor/n,CASE WHEN inclusive THEN ceiling END)*100)/100;
        IF lower_bound>upper_bound THEN
            CONTINUE;
        END IF;
        minimum := least(minimum,lower_bound);
        IF adjust='open' THEN
            -- Start at the smallest exposure for the lowest feasible leverage.
            candidate := lower_bound;
        ELSIF adjust='max' THEN
            candidate := upper_bound;
        ELSIF adjust='min' THEN
            candidate := lower_bound;
        ELSE
            candidate := greatest(lower_bound,least(upper_bound,wanted));
        END IF;
        IF chosen IS NULL OR (adjust='min' AND candidate<chosen) OR
           (adjust='max' AND candidate>chosen) OR (adjust NOT IN ('min','max','open')
                AND abs(candidate-wanted)<abs(chosen-wanted)) THEN
            chosen := candidate;
            leverage := n;
        END IF;
    END LOOP;
    IF chosen IS NULL THEN
        RETURN jsonb_build_object('error','funds','available',available);
    END IF;
    RETURN (CASE WHEN inclusive THEN jsonb_build_object('wallet_amount',true,'unit',trim_scale(step)::text)
                 ELSE '{}'::jsonb END)||jsonb_build_object('available',trim_scale(available)::text,'minimum',trim_scale(minimum)::text,
        'margin',trim_scale(chosen)::text,'leverage',leverage::text,'min_notional',trim_scale(nominal)::text,
        'min_size',trim_scale(lot)::text,'price',trim_scale(price)::text);
END $$;

CREATE OR REPLACE FUNCTION walt_entry_check(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    cfg walt_settings;
    p jsonb;
    policy jsonb;
    snap jsonb := input->'snapshot';
    quote jsonb;
    price numeric;
    margin numeric;
    leverage numeric;
    observation numeric;
    tp numeric;
    sl numeric;
    direction int;
    fee_rate numeric := walt_amount(snap#>>'{contract,taker_fee_rate}');
    step numeric := walt_amount(snap#>>'{contract,tick_size}');
    losses numeric := walt_amount(snap#>>'{results,daily_loss_quote}');
    exposure numeric;
    inclusive boolean := COALESCE(snap#>'{contract,wallet_amount}'='true'::jsonb,false);
    buffer numeric := walt_amount(snap#>>'{contract,tpsl_buffer_pct}');
    unit numeric;
    qty numeric;
    notional numeric;
    fee numeric;
    closing_fee numeric;
    opening_fee numeric;
    details jsonb := '{}';
    risk numeric;
    deny jsonb := '{"error":"policy"}'::jsonb;
BEGIN
    SELECT r.proposal INTO p FROM walt_requests r JOIN jobs j ON j.id=r.job_id
      JOIN updates u USING(bot_id,update_id)
      WHERE j.id=(input->>'job')::bigint AND j.bot_id=b AND u.owner_id=o AND r.started AND
        j.state='running' AND j.attempt=(input->>'attempt')::int AND j.lease_until>now()
        AND r.proposal->>'op'='preview';
    SELECT * INTO cfg FROM walt_settings WHERE space_id=(p->>'space')::bigint;
    policy := cfg.policy;
    IF NOT FOUND OR cfg.mode NOT IN ('confirm','auto') OR NOT cfg.trading OR cfg.version<>(p->>'version')::bigint
       OR policy->>'symbol' IS DISTINCT FROM p->>'symbol'
       OR NOT (policy ?& ARRAY['symbol','leverage','risk','daily_loss','exposure','positions','reserve','age','deviation'])
       OR EXISTS (SELECT FROM jsonb_each_text(policy) WHERE key<>'symbol' AND COALESCE(walt_amount(value),0)<=0) THEN
        RETURN deny;
    END IF;
    quote := walt_projection(snap,p->>'symbol');
    IF quote IS NULL OR (quote->>'issues')::int IS DISTINCT FROM 0 OR snap#>>'{readiness,ready}' IS DISTINCT FROM 'true'
       OR (quote->>'age')::numeric>(policy->>'age')::int OR (quote->>'active')::int<>0
       OR (quote->>'opened')::int>=(policy->>'positions')::int OR
       fee_rate IS NULL OR fee_rate<0 OR fee_rate>=1 OR losses IS NULL OR losses<0 OR COALESCE(step,0)<=0
       OR COALESCE((quote->>'minimum')::numeric,0)<=0 OR
       EXISTS (SELECT FROM jsonb_array_elements(snap->'positions') a WHERE a->>'status' IS DISTINCT FROM 'closed'
               AND (a->>'contract_name' IS NULL OR a->>'contract_name'=p->>'symbol'
                    OR COALESCE(walt_amount(a->>'notional_quote'),0)<=0)) THEN
        RETURN deny;
    END IF;

    price := (quote->>'price')::numeric;
    observation := walt_amount(p->>'observed');
    margin := walt_amount(p->>'margin');
    leverage := walt_amount(p->>'leverage');
    tp := walt_amount(p->>'target');
    sl := walt_amount(p->>'stop');
    direction := CASE p->>'side' WHEN 'long' THEN 1 WHEN 'short' THEN -1 END;
    IF direction IS NULL OR COALESCE(observation,0)<=0 OR COALESCE(margin,0)<=0 OR
       COALESCE(leverage,0)<1 OR leverage<>trunc(leverage) OR COALESCE(tp,0)<=0 OR COALESCE(sl,0)<=0
       OR mod(tp,step)<>0 OR mod(sl,step)<>0 OR (tp-price)*direction<=0 OR (price-sl)*direction<=0
       OR leverage>least((policy->>'leverage')::numeric,(quote->>'leverage')::numeric)
       OR margin<(quote->>'minimum')::numeric
       OR abs(observation-price)*10000>observation*(policy->>'deviation')::int THEN
        RETURN deny;
    END IF;

    SELECT COALESCE(sum(walt_amount(a->>'notional_quote')),0) INTO exposure
        FROM jsonb_array_elements(snap->'positions') a WHERE a->>'status'<>'closed';
    -- The public Wallet amount already contains the entry fee. Compute risk
    -- using the full notional before base rounding, and show size as an estimate.
    notional := margin*leverage;
    IF inclusive THEN
        unit := walt_amount(p->>'unit');
        IF p->'wallet' IS DISTINCT FROM 'true'::jsonb OR p->'wallet_amount' IS DISTINCT FROM 'true'::jsonb
           OR COALESCE(unit,0)<=0 OR COALESCE(walt_amount(p->>'min_size'),0)<=0
           OR (snap->'contract' ? 'tpsl_buffer_pct' AND (COALESCE(buffer,-1)<0 OR buffer>=1))
           OR least(abs(tp-price),abs(sl-price))<price*buffer THEN
            RETURN deny;
        END IF;
        qty := div(notional,(1+leverage*fee_rate)*price*1.0002*unit)*unit;
        IF qty<walt_amount(p->>'min_size') THEN
            RETURN deny;
        END IF;
        notional := notional/(1+leverage*fee_rate);
        opening_fee := ceil(notional*fee_rate*1e8)*1e-8;
        closing_fee := ceil(notional*fee_rate*sl/price*1e8)*1e-8;
        fee := opening_fee+closing_fee;
        details := jsonb_build_object('wallet_amount',true,'quantity',trim_scale(qty)::text,
            'notional',trim_scale(trunc(notional,8))::text,'fee_rate',trim_scale(fee_rate)::text,
            'entry_fee',trim_scale(opening_fee)::text,'exit_fee',trim_scale(closing_fee)::text);
    ELSE
        IF p ? 'wallet_amount' THEN
            RETURN deny;
        END IF;
        fee := ceil(notional*fee_rate*(price+sl)/price*1e8)*1e-8;
    END IF;
    risk := ceil(notional*abs(price-sl)/price*1e8)*1e-8+fee;
    IF risk>(policy->>'risk')::numeric OR risk>=margin OR losses+risk>(policy->>'daily_loss')::numeric
       OR notional+exposure>(policy->>'exposure')::numeric
       OR (quote->>'available')::numeric-margin-COALESCE(closing_fee,fee)<(policy->>'reserve')::numeric THEN
        RETURN deny;
    END IF;

    RETURN details||jsonb_build_object('fee',trim_scale(fee),'risk',trim_scale(risk),'version',cfg.version,
      'arguments',jsonb_build_object('contractId',COALESCE(snap#>'{contract,contract_id}',snap#>'{contract,id}'),
            'side',p->>'side','margin',margin::text,'leverage',leverage::int,'price',price::text,
            'takeProfit',tp::text,'stopLoss',sl::text));
END $$;

CREATE OR REPLACE FUNCTION walt_gate(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    jid bigint := (input->>'job')::bigint;
    p jsonb;
    size jsonb;
    cfg walt_settings;
    card market_runs;
    deny jsonb := '{"error":"policy"}';
BEGIN
    SELECT r.proposal INTO p FROM walt_requests r WHERE r.job_id=jid;
    IF NOT COALESCE(p ? 'wallet',false) THEN
        IF p ? 'signal_job' AND EXISTS (SELECT FROM walt_executors WHERE bot_id=b AND owner_id=o
            AND transport='direct' AND pid=pg_backend_pid()) THEN
            RETURN deny;
        END IF;
        RETURN gate_before_wallet(b,o,input);
    END IF;
    IF p->'autonomous' IS DISTINCT FROM 'false'::jsonb OR
       (p ? 'review' AND COALESCE(p->>'decision','') NOT IN ('approve','inspect')) THEN
        RETURN deny;
    END IF;
    IF p ? 'review' THEN
        SELECT s.* INTO cfg FROM walt_settings s WHERE s.space_id=(p->>'space')::bigint;
        size := wallet_margin(input->'snapshot',p->>'symbol',walt_amount(p->>'stop'),
                              walt_amount(p->>'margin'),'refresh',cfg.wallet_limits);
        IF size IS NULL OR size ? 'error' OR size->>'margin' IS DISTINCT FROM p->>'margin' OR
           size->>'leverage' IS DISTINCT FROM p->>'leverage' OR
           size->>'available' IS DISTINCT FROM p->>'available' OR
           size->'wallet_amount' IS DISTINCT FROM p->'wallet_amount' OR
           size->'unit' IS DISTINCT FROM p->'unit' OR
           (p ? 'wallet_amount' AND size->'min_size' IS DISTINCT FROM p->'min_size') THEN
            RETURN deny;
        END IF;
        input := jsonb_set(input,'{snapshot,contract,min_margin_quote}',size->'minimum');
        RETURN gate_before_wallet(b,o,input);
    END IF;

    SELECT s.* INTO cfg FROM walt_requests r JOIN jobs j ON j.id=r.job_id
      JOIN updates u USING(bot_id,update_id)
      JOIN topics t USING(bot_id,owner_id,topic_id)
      JOIN walt_settings s ON s.space_id=u.memory_id AND s.space_id=r.space_id
      JOIN walt_executors e ON e.connected_space=s.space_id AND e.pid=pg_backend_pid()
      JOIN buttons bt ON bt.reserved_by=j.id AND bt.job_id=t.current_menu AND bt.action='mcp_walt'
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND e.bot_id=b AND e.owner_id=o
        AND s.mode='confirm' AND s.trading AND s.version=(p->>'version')::bigint
        AND s.control_revision=(p->>'revision')::bigint AND r.started AND j.state='running'
        AND j.attempt=(input->>'attempt')::int AND j.lease_until>clock_timestamp()
        AND bt.job_id=(p->>'signal_job')::bigint AND bt.selection->>'op'='signal_rate'
        AND bt.selection->>'adjust'=p->>'adjust' AND bt.used_at IS NULL AND bt.expires_at>clock_timestamp()
      FOR UPDATE OF j,t,s;
    IF NOT FOUND THEN
        RETURN deny;
    END IF;
    SELECT * INTO card FROM market_runs WHERE job_id=(p->>'signal_job')::bigint
        AND space_id=cfg.space_id AND valid_until>clock_timestamp() FOR UPDATE;
    IF NOT FOUND THEN
        RETURN deny;
    END IF;
    size := wallet_size(card,p->>'adjust',input->'snapshot',cfg);
    IF size IS NULL OR size ? 'error' THEN
        RETURN COALESCE(size,deny);
    END IF;

    -- With no standing policy the envelope covers only the exact proposed
    -- margin and exposure. A smaller previous owner limit remains binding.
    p := (p-'adjust')||size;
    -- The shared entry check expects an explicit collateral floor.
    input := jsonb_set(input,'{snapshot,contract,min_margin_quote}',size->'minimum');
    UPDATE walt_settings SET policy=COALESCE(wallet_limits,jsonb_build_object('symbol',p->>'symbol',
        'leverage',p->>'leverage','risk',p->>'margin','daily_loss',p->>'margin',
        'exposure',trim_scale((p->>'margin')::numeric*(p->>'leverage')::int),
        'positions',1,'reserve','0.01',
        'age',CASE WHEN p ? 'wallet_amount' AND input#>>'{snapshot,rate,candle_interval}'='1m' THEN 60 ELSE 30 END,
        'deviation',50)) WHERE space_id=cfg.space_id;
    UPDATE market_runs SET wallet_order=p WHERE job_id=card.job_id;
    UPDATE walt_requests SET proposal=p WHERE job_id=jid;
    RETURN gate_before_wallet(b,o,input);
END $$;

CREATE OR REPLACE FUNCTION wallet_ticket(scope bigint,jid bigint,p jsonb,r jsonb,fixture boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    original jsonb;
    summary text := r->>'wallet_summary';
    inclusive boolean := COALESCE(r->'wallet_amount'='true'::jsonb,false);
    a jsonb := r->'arguments';
    price numeric := (a->>'price')::numeric;
    exposure numeric := (a->>'margin')::numeric*(a->>'leverage')::int;
    amount text := wallet_money((a->>'margin')::numeric);
    short boolean := a->>'side'='short';
    title text := CASE WHEN short THEN '↘️ Шорт ' ELSE '↗️ Лонг ' END||split_part(p->>'symbol','-',1);
    deadline timestamptz;
    body text;
    warnings text;
    submit jsonb;
BEGIN
    IF r ? 'wallet_summary' AND
       (jsonb_typeof(r->'wallet_summary') IS DISTINCT FROM 'string' OR length(btrim(summary))=0 OR
        octet_length(summary)>1024 OR strpos(summary,chr(96))>0 OR replace(summary,E'\n','') ~ '[[:cntrl:]]') THEN
        RETURN '{"text":"Не удалось показать условия Wallet целиком. Заявка не отправлена."}';
    END IF;
    IF inclusive THEN
        exposure := walt_amount(r->>'notional');
        IF COALESCE(exposure,0)<=0 OR (summary IS NULL AND NOT r ? 'app_required') THEN
            RETURN '{"text":"Wallet не вернул условия для подтверждения. Заявка не отправлена."}';
        END IF;
    END IF;
    -- The raw summary stays with the single-use token in the executor.
    -- The copy shown in Telegram must not enter the stored risk projection.
    original := walt_preview(scope,jid,p,r-'wallet_summary');
    SELECT expires_at INTO deadline FROM walt_previews WHERE job_id=jid AND space_id=scope;
    IF NOT FOUND THEN
        RETURN original;
    END IF;
    INSERT INTO market_runs(job_id,space_id,mode,source_job,snapshot,decision,shown,valid_until)
      SELECT jid,scope,'signal',source_job,snapshot,decision,true,valid_until FROM market_runs
        WHERE job_id=(p->>'signal_job')::bigint AND space_id=scope AND valid_until>clock_timestamp();
    IF NOT FOUND THEN
        UPDATE walt_previews SET state='expired' WHERE job_id=jid;
        RETURN '{"text":"Сигнал устарел. Запроси свежий расчёт."}';
    END IF;

    body := CASE WHEN fixture THEN E'🧪 Эмулятор Wallet\n' ELSE '' END||'**'||title||'**'||
        CASE WHEN short THEN E'\nШорт приносит прибыль при падении цены.' ELSE E'\nЛонг приносит прибыль при росте цены.' END||
        format(E'\n\nДоступно %s USDT (минимум %s)\n',
            wallet_money(trunc((p->>'available')::numeric,2)),wallet_money((p->>'minimum')::numeric))||
        CASE WHEN inclusive THEN format('Сумма с комиссией за вход **%s** · USDT',amount)
             ELSE format('Сумма сделки **%s** · маржа USDT',amount) END||
        format(E'\nРасчётное плечо **%s×** · объём %s\nРыночный вход ≈ %s USDC',
            a->>'leverage',wallet_money(exposure),a->>'price');
    IF r ? 'candle_ms' THEN
        body := body||E'\nЦена сверена со свечой Wallet за '||
            to_char(('epoch'::timestamptz+(r->>'candle_ms')::bigint*interval '1 millisecond')
                    AT TIME ZONE 'UTC','HH24:MI')||' UTC.';
    END IF;
    body := body||format(E'\nЦель (TP) %s · +%s\nСтоп (SL) %s · −%s\nДо комиссий.',
        a->>'takeProfit',wallet_money(exposure*abs((a->>'takeProfit')::numeric-price)/price),
        a->>'stopLoss',wallet_money(exposure*abs((a->>'stopLoss')::numeric-price)/price));
    IF inclusive THEN
        body := body||format(E'\n\nСтавка taker %s%%. Вход ≈ %s USDC, выход по стопу ≈ %s USDC.',
            trim_scale((r->>'fee_rate')::numeric*100),r->>'entry_fee',r->>'exit_fee');
    END IF;
    body := body||format(E'\nКомиссии до стопа ≈ %s USDC. Риск с комиссией ≈ %s USDC.\nЦена исполнения и убыток могут отличаться. Подтверди до %s UTC.',
        r->>'fee',r->>'risk',to_char(deadline AT TIME ZONE 'UTC','HH24:MI:SS'));
    IF walt_amount(p->>'min_notional')>0 THEN
        body := body||E'\nМин. объём '||(p->>'min_notional')||' USDC'||
            COALESCE(' · '||(p->>'min_size')||' '||split_part(p->>'symbol','-',1),'');
    END IF;
    IF r ? 'liquidation_price' THEN
        body := body||E'\nЦена ликвидации по данным Wallet ≈ '||(r->>'liquidation_price')||' USDC.';
    END IF;
    body := body||E'\nПлечо зависит от суммы. Стоп не исключает ликвидацию.';
    SELECT string_agg(value,E'\n⚠️ ') INTO warnings FROM jsonb_array_elements_text(r->'warnings');
    IF warnings IS NOT NULL THEN
        body := body||E'\n⚠️ '||warnings;
    END IF;
    IF r ? 'renewed' THEN
        body := body||E'\nУсловия изменились. Проверь новый расчёт.';
    END IF;
    IF summary IS NOT NULL THEN
        body := body||E'\n\n**Предпросмотр Wallet**\n'||chr(96)||summary||chr(96);
    END IF;
    submit := original#>'{buttons,0}';
    IF r ? 'app_required' THEN
        body := body||E'\nWallet запросил дополнительное подтверждение в приложении.';
    ELSE
        submit := jsonb_set(submit,'{text}',to_jsonb(title||' — '||amount));
    END IF;
    RETURN jsonb_build_object('text',body,'ticket',true,'buttons',jsonb_build_array(
        wallet_button('Min','signal_rate',jid,'min'),wallet_button('−','signal_rate',jid,'minus'),
        wallet_button(amount,'signal_rate',jid,'refresh'),wallet_button('+','signal_rate',jid,'plus'),
        wallet_button('Max','signal_rate',jid,'max'),
        submit,wallet_button('⬅️ Назад','refresh',jid)));
END $$;

CREATE OR REPLACE FUNCTION wallet_outlook(snap jsonb,symbol text,terms jsonb,limits jsonb)
RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
    c jsonb := snap->'contract';
    undated boolean;
    problem text;
    max_leverage numeric := walt_amount(c->>'max_leverage');
    active integer;
    positions jsonb := CASE WHEN jsonb_typeof(snap->'positions')='array' THEN snap->'positions' END;
    base text := split_part(symbol,'-',1);
    pair text := terms->>'pair';
    side text := terms->>'side';
    direction numeric := CASE side WHEN 'long' THEN 1 WHEN 'short' THEN -1 END;
    budget numeric := walt_amount(terms->>'margin');
    mult numeric := walt_amount(terms->>'leverage');
    target_pct numeric := walt_amount(terms->>'target_pct');
    stop_pct numeric := walt_amount(terms->>'stop_pct');
    goal numeric := walt_amount(terms->>'goal');
    days numeric := walt_amount(terms->>'days');
    step numeric := walt_amount(c->>'step_size');
    tick numeric := walt_amount(c->>'tick_size');
    fee numeric := walt_amount(c->>'taker_fee_rate');
    inclusive boolean := c->'wallet_amount'='true'::jsonb;
    entry_factor numeric := 1;
    max_margin numeric := walt_amount(c->>'max_margin_quote');
    floor_margin numeric := walt_amount(c->>'min_margin_quote');
    reserve numeric := greatest(0.01,walt_amount(limits->>'reserve'));
    price numeric;
    available numeric;
    cap numeric;
    minimum numeric;
    lot numeric;
    required numeric;
    qty numeric;
    nominal numeric;
    tp numeric;
    sl numeric;
    profit numeric;
    loss numeric;
    tp_fee numeric;
    sl_fee numeric;
    numerator numeric;
    denominator numeric;
    goal_price numeric;
    pos jsonb;
    open_count integer;
    exposure numeric;
    body text;
    question text;
    invalid constant text := 'Не могу сверить параметры. Какой контракт и условия ты имеешь в виду?';
BEGIN
    IF COALESCE(symbol,'') !~ '^[A-Z0-9]{1,15}-USDC$' OR jsonb_typeof(terms) IS DISTINCT FROM 'object'
       OR jsonb_typeof(terms->'pair') IS DISTINCT FROM 'string'
       OR (pair<>base AND regexp_replace(pair,'[/-]?USD[CT]$','')<>base) THEN
        RETURN invalid;
    END IF;
    IF terms-ARRAY['pair','side','margin','leverage','target_pct','stop_pct','goal','days']<>'{}'
       OR EXISTS (SELECT FROM jsonb_each(terms) WHERE jsonb_typeof(value)<>'string'
         OR (key NOT IN ('pair','side') AND COALESCE(walt_amount(terms->>key),0)<=0))
       OR (terms ? 'side' AND direction IS NULL) OR days<>trunc(days) OR mult<>trunc(mult)
       OR (direction=1 AND stop_pct>=100) OR (direction=-1 AND target_pct>=100) THEN
        RETURN invalid;
    END IF;
    SELECT v.price,v.undated,v.problem INTO price,undated,problem
      FROM wallet_outlook_price(c,snap->'rate',symbol) v;
    IF problem IS NOT NULL THEN
        RETURN problem;
    END IF;
    IF jsonb_typeof(snap->'accounts')='array' THEN
        SELECT CASE WHEN count(*)=1 THEN
            max(walt_amount(COALESCE(a->>'available',a->>'available_balance',a->>'balance'))) END
          INTO available FROM jsonb_array_elements(snap->'accounts') a
          WHERE COALESCE(a->>'type','agent') IN ('agent','perps','agentic')
            AND COALESCE(a->>'currency',a->>'asset')='USDT';
    END IF;
    IF available<0 THEN
        available := NULL;
    END IF;
    body := format(E'📊 **%s · Wallet MCP**\n%s %s USDC',symbol,
        CASE WHEN undated THEN 'Ориентир' ELSE 'Цена' END,price)||
        COALESCE(' · доступно '||available||' USDT','');
    IF undated THEN
        body := body||E'\nWallet не указал время котировки. Свежесть цены проверить нельзя.';
    END IF;
    IF right(pair,4)='USDT' THEN
        body := body||E'\nВ Wallet котировка в USDC. У пары в USDT цена может отличаться.';
    END IF;
    IF available IS NULL AND inclusive AND snap->'accounts'='[]'::jsonb THEN
        available := 0;
        body := body||E'\nНа агентском счёте пока нет доступных средств.';
    ELSIF available IS NULL THEN
        body := body||E'\nДоступный баланс не подтверждён.';
    END IF;
    IF EXISTS (SELECT FROM unnest(ARRAY['min_size','step_size','min_notional',
            'min_margin_quote','tick_size']) k WHERE c ? k AND COALESCE(walt_amount(c->>k),0)<=0)
       OR (c ? 'taker_fee_rate' AND (COALESCE(fee,-1)<0 OR fee>=1))
       OR COALESCE(max_leverage,0)<1 THEN
        RETURN body||E'\nНекорректные параметры контракта Wallet. Уровни не рассчитываю.';
    END IF;
    cap := least(20,floor(max_leverage),floor(walt_amount(limits->>'leverage')));
    minimum := greatest(walt_amount(c->>'min_size')*price,walt_amount(c->>'min_notional'));
    IF inclusive AND step IS NOT NULL AND walt_amount(c->>'size_decimals') BETWEEN 0 AND 8 THEN
        step := greatest(step,1/power(10::numeric,(c->>'size_decimals')::int));
    END IF;
    IF step IS NOT NULL AND minimum IS NOT NULL THEN
        lot := step*(div(minimum,price*step)+CASE WHEN mod(minimum,price*step)>0 THEN 1 ELSE 0 END);
        minimum := lot*price;
    END IF;

    body := body||E'\n'||COALESCE('Мин. объём '||trim_scale(minimum)||' USDC','Wallet не указал минимальный объём')||
        COALESCE(' ('||trim_scale(lot)||' '||base||')','')||
        COALESCE(' · мин. маржа '||floor_margin||' USDT','')||
        ' · до '||max_leverage||'× по контракту.';
    IF step IS NOT NULL AND minimum IS NULL THEN
        body := body||format(E'\nШаг объёма %s %s.',step,base);
    END IF;
    IF fee IS NULL THEN
        body := body||E'\nСтавка комиссии неизвестна.';
    END IF;
    IF jsonb_typeof(snap->'orders')='array' THEN
        SELECT count(*) INTO active FROM jsonb_array_elements(snap->'orders') a
          WHERE a->>'status' IN ('pending','processing','processed');
    END IF;
    SELECT count(*),CASE WHEN count(walt_amount(p->>'notional_quote'))=count(*)
           THEN sum(walt_amount(p->>'notional_quote')) END INTO open_count,exposure
      FROM jsonb_array_elements(positions) p WHERE p->>'status'='open';
    SELECT p INTO pos FROM jsonb_array_elements(positions) p WHERE p->>'status'='open'
        AND p->>'contract_name' ~ '^[A-Z0-9]{1,15}-USDC$' AND p->>'side' IN ('long','short')
        ORDER BY (p->>'contract_name'=symbol) DESC,p->>'contract_name' LIMIT 1;
    IF pos IS NOT NULL THEN
        body := body||format(E'\nУ тебя %s %s%s%s. ',CASE pos->>'side' WHEN 'long' THEN 'лонг' ELSE 'шорт' END,
            pos->>'contract_name',COALESCE(' от '||walt_amount(pos->>'avg_entry_price')||' USDC',''),
            CASE WHEN open_count>1 THEN ' и ещё '||(open_count-1)||' поз.' ELSE '' END)||
            CASE WHEN pos->>'contract_name'=symbol THEN 'Учти уже открытую позицию по этому контракту.'
                 ELSE 'Даже другой контракт увеличит общую нагрузку на счёт.' END;
    END IF;
    IF active>0 THEN
        body := body||E'\nАктивных заявок по контракту — '||active||'.';
    END IF;
    IF terms-'pair'='{}' THEN
        IF available IS NOT NULL AND (available<=reserve OR floor_margin>available-reserve OR minimum>cap*(available-reserve)) THEN
            RETURN body||E'\n**Мой вывод** — свободных средств с учётом резерва не хватит даже на минимальную позицию.';
        END IF;
        IF fee IS NOT NULL THEN
            body := body||format(E'\nКомиссия taker за вход и выход при той же цене ≈ %s%% объёма.',
                trim_scale(fee*200));
        END IF;
        RETURN body||format(E'\n**Риск** — при %s× движение на 1%% против тебя съест около %s%% начальной маржи до расходов.',
            max_leverage,max_leverage);
    END IF;

    IF limits IS NOT NULL AND (jsonb_typeof(limits)<>'object'
        OR (limits ? 'symbol' AND limits->>'symbol' IS DISTINCT FROM symbol)
        OR EXISTS (SELECT FROM unnest(ARRAY['leverage','reserve','risk','exposure','positions']) k
            WHERE limits ? k AND COALESCE(walt_amount(limits->>k),-1)<0)) THEN
        RETURN body||E'\nЛимиты счёта не подтверждены для этого контракта.';
    END IF;
    IF mult IS NOT NULL AND (mult<1 OR mult>cap) THEN
        RETURN body||format(E'\nПлечо %s× выше доступного лимита %s×. Какое плечо взять для расчёта?',mult,cap);
    END IF;
    IF inclusive THEN
        IF fee IS NULL THEN
            RETURN body||E'\nБез ставки комиссии не могу определить доступный объём.';
        END IF;
        IF max_margin IS NOT NULL AND budget>max_margin THEN
            RETURN body||E'\nУказанная сумма превышает максимум контракта.';
        END IF;
        -- The opening fee is taken out of the committed amount. Estimate
        -- quantity using the same two-basis-point cushion as the ticket.
        entry_factor := (1+mult*fee)*1.0002;
        body := body||E'\nКомиссия за вход входит в сумму сделки.';
    END IF;
    IF mult IS NOT NULL AND minimum IS NOT NULL THEN
        required := greatest(ceil(floor_margin*100),div(minimum*entry_factor*100,mult)+
            CASE WHEN mod(minimum*entry_factor*100,mult)>0 THEN 1 ELSE 0 END)*0.01;
        body := body||format(E'\nПри %s× потребуется от %s USDT%s.',mult,trim_scale(required),
            CASE WHEN inclusive THEN ' с учётом комиссии за вход' ELSE ' маржи до комиссий' END);
    END IF;
    IF budget IS NULL THEN
        RETURN body||E'\nКакую сумму маржи в USDT заложить в расчёт?';
    ELSIF budget<greatest(required,floor_margin) THEN
        RETURN body||E'\nУказанная маржа меньше минимума контракта.';
    ELSIF budget+reserve>available THEN
        RETURN body||format(E'\nНа маржу %s USDT с резервом %s USDT не хватает свободного остатка.',budget,reserve);
    ELSIF mult IS NULL THEN
        RETURN body||E'\nКакое плечо использовать для расчёта?';
    ELSIF direction IS NULL THEN
        RETURN body||E'\nКакое направление рассчитать — лонг или шорт?';
    ELSIF step IS NULL OR tick IS NULL THEN
        RETURN body||E'\nДля расчёта не хватает шага цены или объёма.';
    END IF;

    qty := div(budget*mult,entry_factor*price*step)*step;
    nominal := price*qty;
    IF qty<=0 OR nominal<minimum THEN
        RETURN body||E'\nПосле округления до шага лота объём меньше минимума.';
    END IF;
    IF undated OR available IS NULL OR minimum IS NULL OR fee IS NULL THEN
        body := body||E'\nУсловный расчёт. Возможность входа не проверена.';
    END IF;
    body := body||format(E'\n\n🧮 **%s · %s×** · бюджет маржи %s USDT\nОбъём %s %s ≈ %s USDC.',
        CASE direction WHEN 1 THEN 'Лонг' ELSE 'Шорт' END,mult,budget,trim_scale(qty),base,trim_scale(nominal));
    -- Round targets toward entry and stops away from entry. Fees are assessed
    -- at both notional values. Round losses up and gains down, in USDC.
    IF target_pct IS NOT NULL THEN
        tp := price*(100+direction*target_pct)*0.01;
        tp := (div(tp,tick)+CASE WHEN direction=-1 AND mod(tp,tick)>0 THEN 1 ELSE 0 END)*tick;
        IF (tp-price)*direction<=0 THEN
            RETURN body||E'\nЦель ближе одного шага цены. На сколько процентов сдвинуть цель?';
        END IF;
        tp_fee := ceil(qty*(price+tp)*fee*1e8)*1e-8;
        profit := floor(qty*abs(tp-price)*1e8)*1e-8;
        IF tp_fee IS NULL THEN
            body := body||format(E'\nЦель %s → %s USDC до комиссий.',trim_scale(tp),trim_scale(profit));
        ELSE
            profit := profit-tp_fee;
            body := body||format(E'\nЦель %s → %s USDC после комиссий %s USDC.',
                trim_scale(tp),trim_scale(profit),trim_scale(tp_fee));
        END IF;
    END IF;
    IF stop_pct IS NOT NULL THEN
        sl := price*(100-direction*stop_pct)*0.01;
        sl := (div(sl,tick)+CASE WHEN direction=-1 AND mod(sl,tick)>0 THEN 1 ELSE 0 END)*tick;
        IF sl<=0 OR (price-sl)*direction<=0 THEN
            RETURN body||E'\nСтоп не укладывается в шаг цены. Какой процент движения до стопа взять?';
        END IF;
        sl_fee := ceil(qty*(price+sl)*fee*1e8)*1e-8;
        loss := ceil(qty*abs(price-sl)*1e8)*1e-8;
        IF sl_fee IS NULL THEN
            body := body||format(E'\nСтоп %s → убыток %s USDC до комиссий.',trim_scale(sl),trim_scale(loss));
        ELSE
            loss := loss+sl_fee;
            body := body||format(E'\nСтоп %s → убыток %s USDC с комиссиями %s USDC.',
                trim_scale(sl),trim_scale(loss),trim_scale(sl_fee));
        END IF;
    ELSE
        question := 'Какое движение цены в процентах заложить до стопа?';
    END IF;

    IF profit<=0 AND fee IS NULL THEN
        body := body||E'\nДвижение меньше точности расчёта.';
    ELSIF profit<=0 THEN
        body := body||E'\n⚠️ Цель не покрывает обе комиссии.';
    ELSIF loss IS NOT NULL AND profit IS NOT NULL THEN
        body := body||format(E'\nНа 1 USDC риска приходится ≈ %s USDC возможной прибыли%s.',
            trim_scale(round(profit/loss,3)),CASE WHEN fee IS NULL THEN ' до комиссий' ELSE '' END);
        IF loss>profit THEN
            body := body||E' Потеря по стопу больше прибыли у цели.';
        END IF;
    ELSIF target_pct IS NULL AND goal IS NULL AND loss IS NOT NULL THEN
        question := 'Какое движение цены в процентах взять за цель?';
    END IF;

    IF goal IS NOT NULL AND fee IS NULL THEN
        body := body||E'\nДля расчёта чистой цели нужна ставка комиссии.';
    ELSIF goal IS NOT NULL THEN
        -- Solve qty * (direction * (exit - entry) - fee * (entry + exit)) >= goal.
        numerator := nominal*(1+direction*fee)+direction*goal;
        denominator := qty*(1-direction*fee)*tick;
        goal_price := tick*(div(numerator,denominator)+CASE
            WHEN direction=1 AND mod(numerator,denominator)>0 THEN 1 ELSE 0 END);
        body := body||format(E'\nДля прибыли %s USDC%s ',goal,COALESCE(' за '||days||' д.',''))||
            CASE WHEN goal_price<=0 THEN 'даже падения до минимальной цены недостаточно.'
                 ELSE format('нужно %s ≈ %s%% до %s USDC.',
                    CASE direction WHEN 1 THEN 'повышение' ELSE 'снижение' END,
                    trim_scale(round(abs(goal_price-price)*100/price,4)),trim_scale(goal_price)) END;
    END IF;
    IF loss>=budget THEN
        body := body||E'\n⚠️ Убыток достигает маржи. Ликвидация возможна раньше стопа.';
    ELSIF available-budget-reserve<greatest(tp_fee,sl_fee)-
            (CASE WHEN inclusive THEN floor(qty*price*fee*1e8)*1e-8 ELSE 0 END) THEN
        body := body||E'\n⚠️ Остатка с учётом резерва не хватит на комиссии.';
    ELSIF loss>walt_amount(limits->>'risk') OR open_count>=walt_amount(limits->>'positions')
       OR nominal+COALESCE(exposure,0)>walt_amount(limits->>'exposure') THEN
        body := body||E'\n⚠️ Сценарий выходит за твои лимиты риска.';
    ELSIF open_count>0 AND exposure IS NULL AND limits ? 'exposure' THEN
        body := body||E'\n⚠️ Общий объём уже открытых позиций сверить не удалось.';
    END IF;
    IF length(body)>1140 THEN
        RETURN split_part(body,E'\n\n🧮',1)||E'\nРасчёт слишком длинный. Уточни сумму маржи и цель.';
    END IF;
    RETURN body||E'\nСценарий без фандинга. Проскальзывание может изменить результат. Стоп не гарантирует цену выхода.'||
        COALESCE(E'\n'||question,'');
END $$;

INSERT INTO atlas_migrations(version) VALUES(68);
\endif
COMMIT;
