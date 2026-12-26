BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=66) AS installed \gset
\if :installed
\else

-- The router chooses the tool. Only verify the structure, ticker and literal
-- numerical inputs here, without attempting to classify the user's prose.
CREATE FUNCTION outlook_terms(question text,terms jsonb) RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    pair text := upper(terms->>'pair');
    key_name text;
    value_text text;
    numbers numeric[];
    used_index integer;
    safe jsonb;
BEGIN
    IF jsonb_typeof(terms) IS DISTINCT FROM 'object' OR jsonb_typeof(terms->'pair') IS DISTINCT FROM 'string'
       OR terms-ARRAY['pair','side','margin','leverage','target_pct','stop_pct','goal','days']<>'{}'
       OR pair !~ '^[A-Z0-9]{1,15}([/-]?USD[CT])?$'
       OR regexp_replace(pair,'[/-]?USD[CT]$','') !~ '^[A-Z0-9]{1,15}$'
       OR COALESCE(upper(question),'') !~ ('(^|[^A-Z0-9])'||pair||'([^A-Z0-9]|$)') THEN
        RETURN NULL;
    END IF;
    safe := jsonb_build_object('pair',pair);
    IF terms ? 'side' AND (terms->>'side' IS NULL OR terms->>'side' NOT IN ('long','short')) THEN
        RETURN safe;
    END IF;
    SELECT array_agg(replace(m[1],',','.')::numeric) INTO numbers
      FROM regexp_matches(replace(upper(question),pair,''),'([0-9]+(?:[.,][0-9]+)?)','g') m
      WHERE length(m[1])<=24;
    FOR key_name,value_text IN SELECT key,value FROM jsonb_each_text(terms-'pair'-'side') LOOP
        IF jsonb_typeof(terms->key_name) NOT IN ('string','number')
           OR value_text !~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN
            RETURN safe;
        END IF;
        IF value_text::numeric<=0 OR NOT COALESCE(value_text::numeric=ANY(numbers),false)
           OR (key_name IN ('leverage','days') AND value_text::numeric<>trunc(value_text::numeric)) THEN
            RETURN safe;
        END IF;
        terms := jsonb_set(terms,ARRAY[key_name],to_jsonb(trim_scale(value_text::numeric)::text));
        used_index := array_position(numbers,value_text::numeric);
        numbers[used_index] := NULL;
    END LOOP;
    RETURN terms||safe;
END $$;

-- Render the personal part only inside the executor's response transaction.
-- No position, account balance or order identifier enters a model request.
CREATE FUNCTION wallet_outlook(snap jsonb,symbol text,terms jsonb,limits jsonb)
RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
    c jsonb := snap->'contract';
    q jsonb;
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
    stale constant text := 'Wallet MCP не подтвердил свежую цену и условия контракта. Расчёт пропущен.';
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
    IF (snap#>>'{readiness,issues}') IS NOT NULL AND snap#>>'{readiness,issues}' !~ '^[0-9]{1,9}$' THEN
        RETURN stale;
    END IF;
    q := walt_projection(snap,symbol);
    IF q IS NULL OR EXISTS (SELECT FROM unnest(ARRAY['min_size','step_size','min_notional',
            'min_margin_quote','tick_size']) k WHERE c ? k AND COALESCE(walt_amount(c->>k),0)<=0)
       OR (c ? 'taker_fee_rate' AND (COALESCE(fee,-1)<0 OR fee>=1)) THEN
        RETURN stale;
    END IF;
    price := (q->>'price')::numeric;
    available := (q->>'available')::numeric;
    cap := least(20,floor((q->>'leverage')::numeric),floor(walt_amount(limits->>'leverage')));
    minimum := greatest(walt_amount(c->>'min_size')*price,walt_amount(c->>'min_notional'));
    IF step IS NOT NULL AND minimum IS NOT NULL THEN
        -- Exact ceiling in lot units, including a notional just above a step.
        lot := step*(div(minimum,price*step)+CASE WHEN mod(minimum,price*step)>0 THEN 1 ELSE 0 END);
        minimum := lot*price;
    END IF;

    body := format(E'📊 **%s · Wallet MCP**\nЦена %s USDC · доступно %s USDT',
        symbol,price,available);
    IF right(pair,4)='USDT' THEN
        body := body||E'\nВ Wallet котировка в USDC. У пары в USDT цена может отличаться.';
    END IF;
    body := body||E'\n'||COALESCE('Мин. объём '||trim_scale(minimum)||' USDC','Минимум объёма не указан')||
        COALESCE(' ('||trim_scale(lot)||' '||base||')','')||
        COALESCE(' · мин. маржа '||floor_margin||' USDT','')||
        ' · до '||(q->>'leverage')||'× по контракту.';

    SELECT count(*),CASE WHEN count(walt_amount(p->>'notional_quote'))=count(*)
           THEN sum(walt_amount(p->>'notional_quote')) END INTO open_count,exposure
      FROM jsonb_array_elements(snap->'positions') p WHERE p->>'status'='open';
    SELECT p INTO pos FROM jsonb_array_elements(snap->'positions') p WHERE p->>'status'='open'
        AND p->>'contract_name' ~ '^[A-Z0-9]{1,15}-USDC$' AND p->>'side' IN ('long','short')
        ORDER BY (p->>'contract_name'=symbol) DESC,p->>'contract_name' LIMIT 1;
    IF pos IS NOT NULL THEN
        body := body||format(E'\nУ тебя %s %s%s%s. ',CASE pos->>'side' WHEN 'long' THEN 'лонг' ELSE 'шорт' END,
            pos->>'contract_name',COALESCE(' от '||walt_amount(pos->>'avg_entry_price')||' USDC',''),
            CASE WHEN open_count>1 THEN ' и ещё '||(open_count-1)||' поз.' ELSE '' END)||
            CASE WHEN pos->>'contract_name'=symbol THEN 'Учти уже открытую позицию по этому контракту.'
                 ELSE 'Даже другой контракт увеличит общую нагрузку на счёт.' END;
    END IF;
    IF (q->>'active')::integer>0 THEN
        body := body||E'\nАктивных заявок по контракту — '||(q->>'active')||'.';
    END IF;
    IF terms-'pair'='{}' THEN
        IF available<=reserve OR floor_margin>available-reserve OR minimum>cap*(available-reserve) THEN
            RETURN body||E'\n**Мой вывод** — свободных средств с учётом резерва не хватит даже на минимальную позицию.';
        END IF;
        IF fee IS NOT NULL THEN
            body := body||format(E'\nКомиссия taker за вход и выход при той же цене ≈ %s%% объёма.',
                trim_scale(fee*200));
        END IF;
        RETURN body||format(E'\n**Риск** — при %s× движение на 1%% против тебя съест около %s%% начальной маржи до расходов.',
            q->>'leverage',q->>'leverage');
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
    IF mult IS NOT NULL AND minimum IS NOT NULL THEN
        required := greatest(ceil(floor_margin*100),div(minimum*100,mult)+
            CASE WHEN mod(minimum*100,mult)>0 THEN 1 ELSE 0 END)*0.01;
        body := body||format(E'\nПри %s× потребуется от %s USDT маржи до комиссий.',mult,trim_scale(required));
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
    ELSIF step IS NULL OR tick IS NULL OR fee IS NULL OR (minimum IS NULL AND floor_margin IS NULL) THEN
        RETURN body||E'\nWallet не указал все шаги, минимумы или ставку комиссии. Точный расчёт недоступен.';
    END IF;

    qty := div(budget*mult,price*step)*step;
    nominal := price*qty;
    IF qty<=0 OR nominal<minimum THEN
        RETURN body||E'\nПосле округления до шага лота объём меньше минимума.';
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
        profit := floor(qty*abs(tp-price)*1e8)*1e-8-tp_fee;
        body := body||format(E'\nЦель %s → %s USDC после комиссий %s USDC.',
            trim_scale(tp),trim_scale(profit),trim_scale(tp_fee));
    END IF;
    IF stop_pct IS NOT NULL THEN
        sl := price*(100-direction*stop_pct)*0.01;
        sl := (div(sl,tick)+CASE WHEN direction=-1 AND mod(sl,tick)>0 THEN 1 ELSE 0 END)*tick;
        IF sl<=0 OR (price-sl)*direction<=0 THEN
            RETURN body||E'\nСтоп не укладывается в шаг цены. Какой процент движения до стопа взять?';
        END IF;
        sl_fee := ceil(qty*(price+sl)*fee*1e8)*1e-8;
        loss := ceil(qty*abs(price-sl)*1e8)*1e-8+sl_fee;
        body := body||format(E'\nСтоп %s → убыток %s USDC с комиссиями %s USDC.',
            trim_scale(sl),trim_scale(loss),trim_scale(sl_fee));
    ELSE
        question := 'Какое движение цены в процентах заложить до стопа?';
    END IF;

    IF profit<=0 THEN
        body := body||E'\n⚠️ Цель не покрывает обе комиссии.';
    ELSIF loss IS NOT NULL AND profit IS NOT NULL THEN
        body := body||format(E'\nНа 1 USDC риска приходится ≈ %s USDC возможной прибыли.',
            trim_scale(round(profit/loss,3)));
        IF loss>profit THEN
            body := body||E' Потеря по стопу больше прибыли у цели.';
        END IF;
    ELSIF target_pct IS NULL AND goal IS NULL AND loss IS NOT NULL THEN
        question := 'Какое движение цены в процентах взять за цель?';
    END IF;

    IF goal IS NOT NULL THEN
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
    ELSIF available-budget-reserve<greatest(tp_fee,sl_fee) THEN
        body := body||E'\n⚠️ Остатка с учётом резерва не хватит на комиссии.';
    ELSIF loss>walt_amount(limits->>'risk') OR open_count>=walt_amount(limits->>'positions')
       OR nominal+COALESCE(exposure,0)>walt_amount(limits->>'exposure') THEN
        body := body||E'\n⚠️ Сценарий выходит за твои лимиты риска.';
    ELSIF open_count>0 AND exposure IS NULL AND limits ? 'exposure' THEN
        body := body||E'\n⚠️ Общий объём уже открытых позиций сверить не удалось.';
    END IF;
    IF length(body)>1140 THEN
        RETURN 'Числа слишком велики для компактного расчёта. Уточни сумму маржи и цель.';
    END IF;
    RETURN body||E'\nСценарий без фандинга и проскальзывания. Стоп не гарантирует цену выхода.'||
        COALESCE(E'\n'||question,'');
END $$;

-- Reuse the existing scoped, metered read. No market data or account details
-- are available to the public search, router, or conversational history.
ALTER FUNCTION assistant_decide(bigint,bigint,bigint,integer,jsonb) RENAME TO decide_before_outlook;
CREATE FUNCTION assistant_decide(b bigint,o bigint,jid bigint,attempt_no integer,request jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    d jsonb := request->'intent';
    terms jsonb;
    analysis jsonb;
    result jsonb;
BEGIN
    IF request ? 'outlook' AND d->>'action'='answer' AND d-'action'-'text'='{}'
       AND jsonb_typeof(d->'text')='string' AND length(btrim(d->>'text')) BETWEEN 1 AND 2050 THEN
        SELECT outlook_terms(u.event->>'text',request->'outlook') INTO terms
          FROM jobs j JOIN updates u USING(bot_id,update_id)
          WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.attempt=attempt_no
            AND u.event->>'kind'='assistant';
    END IF;
    IF terms IS NULL THEN
        RETURN decide_before_outlook(b,o,jid,attempt_no,request-'outlook');
    END IF;

    analysis := jsonb_build_object('terms',terms,'public',d->>'text',
        'symbol',regexp_replace(terms->>'pair','[/-]?USD[CT]$','')||'-USDC');
    result := decide_before_outlook(b,o,jid,attempt_no,
        jsonb_set(request-'outlook','{intent}','{"action":"walt_positions"}'));
    IF result#>>'{event,assistant_action}' IS DISTINCT FROM 'walt_positions' THEN
        RETURN result;
    END IF;
    UPDATE updates u SET event=u.event||jsonb_build_object('market_outlook',analysis)
      FROM jobs j WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o
        AND (j.bot_id,j.update_id)=(u.bot_id,u.update_id);
    RETURN result;
END $$;

CREATE FUNCTION clear_market_outlook() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.event := NEW.event-'market_outlook';
    RETURN NEW;
END $$;
CREATE TRIGGER clear_market_outlook BEFORE UPDATE OF event ON updates
    FOR EACH ROW WHEN (NEW.event ? 'market_outlook' AND NOT NEW.event ? 'text')
    EXECUTE FUNCTION clear_market_outlook();

ALTER FUNCTION wallet_dispatch(updates,bigint,integer,boolean) RENAME TO dispatch_before_outlook;
CREATE FUNCTION wallet_dispatch(src updates,jid bigint,attempt_no integer,live boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    analysis jsonb := src.event->'market_outlook';
    reply jsonb := dispatch_before_outlook(src,jid,attempt_no,live);
    note text;
BEGIN
    IF analysis IS NULL OR src.event->>'assistant_action' IS DISTINCT FROM 'walt_positions'
       OR src.event->>'text' IS DISTINCT FROM '/walt positions' THEN
        RETURN reply;
    END IF;
    IF reply->'queued'='true'::jsonb THEN
        -- The default positions view uses the last market. Pin this read to
        -- the requested contract before the executor can claim the job.
        UPDATE walt_requests SET proposal=proposal||jsonb_build_object('symbol',analysis->>'symbol','outlook',true)
          WHERE job_id=jid AND attempt=attempt_no AND space_id=src.memory_id AND NOT started
            AND proposal->>'op'='positions' AND proposal->'wallet'='true'::jsonb;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Missing scoped market read';
        END IF;
        RETURN reply;
    END IF;
    note := CASE WHEN reply#>>'{buttons,0,action}'='mcp_walt'
        THEN 'Для проверки цены, минимального лота и твоих позиций подключи Wallet MCP в этой теме.'
        ELSE reply->>'text' END;
    RETURN reply||jsonb_build_object('text',concat_ws(E'\n\n',analysis->>'public',note));
END $$;

ALTER FUNCTION walt_summary(bigint,bigint,jsonb,jsonb,boolean) RENAME TO summary_before_outlook;
CREATE FUNCTION walt_summary(scope bigint,jid bigint,p jsonb,r jsonb,fixture boolean)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    analysis jsonb;
    limits jsonb;
    personal text;
BEGIN
    IF p->'outlook' IS DISTINCT FROM 'true'::jsonb OR p->>'op' IS DISTINCT FROM 'positions' THEN
        RETURN summary_before_outlook(scope,jid,p,r,fixture);
    END IF;
    SELECT u.event->'market_outlook',s.wallet_limits INTO STRICT analysis,limits
      FROM jobs j JOIN updates u USING(bot_id,update_id) JOIN walt_settings s ON s.space_id=u.memory_id
      WHERE j.id=jid AND u.memory_id=scope AND u.memory_generation=(p->>'generation')::bigint
        AND u.event#>>'{market_outlook,symbol}'=p->>'symbol';
    IF r ? 'error' THEN
        personal := summary_before_outlook(scope,jid,p,r,fixture);
        IF r->>'error'='schema' THEN
            personal := format('В Wallet MCP не удалось проверить %s. Котировку и расчёт пропускаю.',p->>'symbol');
        ELSE
            personal := replace(replace(personal,'/walt connect','«Подключи Wallet»'),'/walt account','«Покажи счёт»');
        END IF;
    ELSE
        personal := wallet_outlook(r->'snapshot',p->>'symbol',analysis->'terms',limits);
        IF fixture THEN
            personal := E'🧪 Синтетические данные\n'||personal;
        END IF;
    END IF;
    RETURN concat_ws(E'\n\n',analysis->>'public',personal);
END $$;

INSERT INTO atlas_migrations(version) VALUES(66);
\endif
COMMIT;
