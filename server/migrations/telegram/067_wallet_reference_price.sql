BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=67) AS installed \gset
\if :installed
\else

-- perps_latest_rate is scoped by contractId. A reply can consist solely of
-- {"rate":"..."}. This reader accepts it as an undated reference for the
-- owner's analysis, never as an execution quote. Do not synthesize a time,
-- a fee, a minimum lot or a cash balance for walt_projection / walt_gate.
CREATE FUNCTION wallet_outlook_price(contract jsonb,rate jsonb,symbol text,
    OUT price numeric,OUT undated boolean,OUT problem text)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    cid text := COALESCE(contract->>'contract_id',contract->>'id');
    stamp numeric;
    age numeric;
BEGIN
    IF COALESCE(contract->>'contract_name',contract->>'name') IS DISTINCT FROM symbol
       OR NULLIF(cid,'') IS NULL OR COALESCE(rate->>'contract_id',cid)<>cid
       OR COALESCE(rate->>'contractId',cid)<>cid THEN
        problem := 'В ответе Wallet не совпадает контракт. Цену и уровни не показываю.';
        RETURN;
    END IF;
    price := walt_amount(COALESCE(rate->>'price',rate->>'rate'));
    IF jsonb_typeof(rate) IS DISTINCT FROM 'object' OR COALESCE(price,0)<=0
       OR (rate ? 'price' AND rate ? 'rate' AND walt_amount(rate->>'rate') IS DISTINCT FROM price) THEN
        problem := 'Wallet не вернул однозначную цену для '||symbol||'.';
        RETURN;
    END IF;
    undated := NOT (rate ? 'timestamp_ms' OR rate ? 'timestamp');
    IF undated THEN
        RETURN;
    END IF;

    stamp := walt_amount(COALESCE(rate->>'timestamp_ms',rate->>'timestamp'));
    IF stamp IS NULL OR stamp<=0 THEN
        problem := 'Не удалось прочитать время котировки Wallet. Расчёт остановлен.';
        RETURN;
    END IF;
    IF stamp<100000000000 THEN
        stamp := stamp*1000;
    END IF;
    age := extract(epoch FROM clock_timestamp())-stamp/1000;
    IF age < -2 THEN
        problem := 'Время котировки Wallet опережает часы сервера. Расчёт остановлен.';
    ELSIF age>60 THEN
        problem := 'Котировка Wallet старше минуты. Для расчёта нужна новая цена.';
    END IF;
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
    IF available IS NULL THEN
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
    ELSIF step IS NULL OR tick IS NULL THEN
        RETURN body||E'\nДля расчёта не хватает шага цены или объёма.';
    END IF;

    qty := div(budget*mult,price*step)*step;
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
    ELSIF available-budget-reserve<greatest(tp_fee,sl_fee) THEN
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
    RETURN body||E'\nСценарий без фандинга и проскальзывания. Стоп не гарантирует цену выхода.'||
        COALESCE(E'\n'||question,'');
END $$;

INSERT INTO atlas_migrations(version) VALUES(67);
\endif
COMMIT;
