BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=87) AS installed \gset
\if :installed
\else

-- A background scan is a read. Quiet hours, deduplication, emergency
-- halt and the delivery limit are enforced by the existing pulse.
ALTER TABLE wallet_notifications ADD COLUMN muted_by_owner boolean NOT NULL DEFAULT false;
UPDATE wallet_notifications SET muted_by_owner=true WHERE NOT enabled;

ALTER FUNCTION walt_pulse(bigint,bigint,integer,text,bigint,bigint,text,boolean,boolean) RENAME TO pulse_before_default_signals;
CREATE FUNCTION walt_pulse(b bigint,o bigint,capacity int,ceiling_mode text,scope bigint,gen bigint,
    adapter text,connected boolean,autonomous boolean) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    IF connected AND ceiling_mode IN ('readonly','confirm') AND scope>0 THEN
        INSERT INTO wallet_notifications(space_id,enabled,next_at)
          SELECT s.space_id,true,now()+interval '15 minutes' FROM walt_settings s
          JOIN memory_spaces m ON m.id=s.space_id
          JOIN walt_executors e ON (e.bot_id,e.owner_id,e.connected_space)=(m.bot_id,m.owner_id,m.id)
          WHERE (m.bot_id,m.owner_id,m.id,m.generation)=(b,o,scope,gen) AND s.mode IN ('readonly','confirm')
            AND e.pid=pg_backend_pid()
            AND NOT EXISTS (SELECT FROM wallet_notifications n WHERE n.space_id=s.space_id
                            AND (n.enabled OR n.muted_by_owner))
          ON CONFLICT(space_id) DO UPDATE SET enabled=true,next_at=excluded.next_at
            WHERE NOT wallet_notifications.enabled AND NOT wallet_notifications.muted_by_owner;
    END IF;
    RETURN pulse_before_default_signals(b,o,capacity,ceiling_mode,scope,gen,adapter,connected,autonomous);
END $$;

-- Use the minimum affordable quantity with the lowest usable leverage.
-- These assumptions apply to a calculation and never become trade limits.
CREATE FUNCTION walt_calculation_price(snap jsonb,symbol text) RETURNS numeric LANGUAGE sql STABLE AS $$
    SELECT v.price FROM wallet_outlook_price(snap->'contract',snap->'rate',symbol) v WHERE v.problem IS NULL
$$;

CREATE FUNCTION wallet_calculation_defaults(snap jsonb,symbol text,terms jsonb,limits jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    c jsonb := snap->'contract';
    price numeric := walt_calculation_price(snap,symbol);
    min_margin numeric := walt_amount(c->>'min_margin_quote');
    max_margin numeric := walt_amount(c->>'max_margin_quote');
    lot numeric := walt_amount(c->>'min_size');
    step numeric := walt_amount(c->>'step_size');
    notional numeric := walt_amount(c->>'min_notional');
    tick numeric := walt_amount(c->>'tick_size');
    fee numeric := walt_amount(c->>'taker_fee_rate');
    native boolean := c->'wallet_amount'='true'::jsonb;
    leverage numeric := walt_amount(terms->>'leverage');
    margin numeric := walt_amount(terms->>'margin');
    available numeric;
    reserve numeric := greatest(0.01,walt_amount(limits->>'reserve'));
    cap integer := least(20,floor(walt_amount(c->>'max_leverage')),floor(walt_amount(limits->>'leverage')));
    factor numeric := 1;
    stop_pct numeric := walt_amount(terms->>'stop_pct');
    required numeric;
    buffer numeric;
    result jsonb := terms;
BEGIN
    IF COALESCE(price,0)<=0 THEN
        RETURN NULL;
    END IF;

    -- Add illustrative levels only where the owner supplied none.
    IF stop_pct IS NULL AND tick>0 THEN
        stop_pct := greatest(1,ceil(tick*10000/price)/100);
        result := result||jsonb_build_object('stop_pct',trim_scale(stop_pct)::text);
    END IF;
    IF tick>0 AND NOT terms ?| ARRAY['goal','target_pct'] THEN
        result := result||jsonb_build_object('target_pct',trim_scale(stop_pct*2)::text);
    END IF;
    IF terms ? 'margin' AND terms ? 'leverage' THEN
        RETURN result;
    END IF;
    IF COALESCE(step,0)<=0 OR COALESCE(cap,0)<1 OR
       (native AND (fee IS NULL OR fee<0 OR fee>=1)) OR (leverage IS NOT NULL AND
       (leverage<>trunc(leverage) OR leverage NOT BETWEEN 1 AND cap)) THEN
        RETURN NULL;
    END IF;
    IF native AND walt_amount(c->>'size_decimals') BETWEEN 0 AND 8 THEN
        step := greatest(step,1/power(10::numeric,walt_amount(c->>'size_decimals')::int));
    END IF;
    IF margin IS NULL AND greatest(lot,notional,min_margin,0)<=0 THEN
        RETURN NULL;
    END IF;
    lot := ceil(greatest(step,lot,notional/price)/step)*step;
    IF jsonb_typeof(snap->'accounts')='array' THEN
        SELECT CASE WHEN count(*)=1 THEN max(walt_amount(COALESCE(a->>'available',
                 a->>'available_balance',a->>'balance'))) END INTO available
          FROM jsonb_array_elements(snap->'accounts') a
          WHERE COALESCE(a->>'type','agent') IN ('agent','perps','agentic')
            AND COALESCE(a->>'currency',a->>'asset')='USDT';
        IF available IS NULL AND native AND snap->'accounts'='[]' THEN
            available := 0;
        END IF;
    END IF;
    buffer := COALESCE(stop_pct,1)/100+2*COALESCE(fee,0)+0.0004+greatest(0,walt_amount(c->>'maintenance_margin_rate'));
    FOR n IN COALESCE(leverage::integer,1)..COALESCE(leverage::integer,cap) LOOP
        IF leverage IS NULL AND n*buffer*2>=1 THEN
            EXIT;
        END IF;
        IF native THEN
            factor := (1+n*fee)*1.0002;
        END IF;
        required := ceil(greatest(min_margin,price*lot*factor/n,0.01)*100)/100;
        IF COALESCE(margin,required)<required OR COALESCE(margin,required)>max_margin OR
           (available>=0 AND COALESCE(margin,required)+reserve>available) THEN
            CONTINUE;
        END IF;
        RETURN jsonb_build_object('leverage',n::text,'margin',trim_scale(required)::text)||result;
    END LOOP;
    RETURN NULL;
END $$;

DELETE FROM prompts WHERE action='wallet_outlook';

ALTER FUNCTION wallet_outlook(jsonb,text,jsonb,jsonb) RENAME TO wallet_outlook_with_terms;
CREATE FUNCTION wallet_outlook(snap jsonb,symbol text,terms jsonb,limits jsonb)
RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
    calc jsonb;
    body text;
    alternative text;
    detail text;
    assumptions text;
BEGIN
    IF NOT terms ? 'pair' OR terms-'pair'='{}' THEN
        RETURN wallet_outlook_with_terms(snap,symbol,terms,limits);
    END IF;
    calc := wallet_calculation_defaults(snap,symbol,terms,limits);
    IF calc IS NULL THEN
        body := wallet_outlook_with_terms(snap,symbol,terms,limits);
        RETURN regexp_replace(body,'(\nКакую сумму маржи[^\n]*|\nКакое плечо[^\n]*|\. Какое плечо[^\n]*)$','')||
            E'\nПодобрать сумму и плечо по доступным данным Wallet не удалось.';
    END IF;
    body := wallet_outlook_with_terms(snap,symbol,calc||jsonb_build_object('side',COALESCE(calc->>'side','long')),limits);
    IF NOT terms ? 'side' THEN
        alternative := wallet_outlook_with_terms(snap,symbol,calc||'{"side":"short"}',limits);
        IF alternative IS DISTINCT FROM body AND strpos(alternative,E'\n\n🧮')>0 THEN
            body := body||E'\n\n🧮'||split_part(alternative,E'\n\n🧮',2);
        END IF;
    END IF;
    FOREACH detail IN ARRAY ARRAY['margin','leverage','stop_pct','target_pct'] LOOP
        IF calc ? detail AND NOT terms ? detail THEN
            assumptions := concat_ws(', ',assumptions,CASE detail
                WHEN 'margin' THEN 'минимальная маржа '||(calc->>detail)||' USDT'
                WHEN 'leverage' THEN 'плечо '||(calc->>detail)||'×'
                WHEN 'stop_pct' THEN 'условный стоп '||(calc->>detail)||'%'
                WHEN 'target_pct' THEN 'условная цель '||(calc->>detail)||'%' END);
        END IF;
    END LOOP;
    IF assumptions IS NOT NULL OR NOT terms ? 'side' THEN
        body := body||E'\n\nПредварительный расчёт. '||COALESCE('Допущения — '||assumptions||'. ','')||
            'Заявка не создавалась.';
    END IF;
    RETURN regexp_replace(body,
        '(\nКак(ое|ой|ую) [^\n?]*\?| Какое плечо взять для расчёта\?| На сколько процентов сдвинуть цель\?|\nРасчёт слишком длинный\. Уточни сумму маржи и цель\.)','','g');
END $$;

CREATE OR REPLACE FUNCTION walt_summary(scope bigint,jid bigint,p jsonb,r jsonb,fixture boolean)
RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    RETURN replace(summary_before_clarification(scope,jid,p,r,fixture),
        'Для уведомления — /walt watch.','Фоновые сигналы доступны с подключённым Wallet.');
END $$;

-- The calculation button pins a read-only request to the live card, never
-- creates a preview or changes the owner-approved policy.
ALTER FUNCTION wallet_dispatch(updates,bigint,integer,boolean) RENAME TO dispatch_before_signal_calculation;
CREATE FUNCTION wallet_dispatch(src updates,jid bigint,attempt_no integer,live boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    card market_runs;
    analysis jsonb;
    reply jsonb;
    op text;
    entry numeric;
    target numeric;
    stop numeric;
    direction integer;
    symbol text;
BEGIN
    IF src.event->>'kind'='callback' AND EXISTS (SELECT FROM buttons b WHERE b.reserved_by=jid AND b.action='mcp_walt'
          AND b.selection->>'op'='signal_calc') THEN
        SELECT c.* INTO card FROM buttons b JOIN topics t ON t.current_menu=b.job_id
          JOIN market_runs c ON c.job_id=b.job_id AND c.job_id::text=b.selection->>'id'
          WHERE b.reserved_by=jid AND b.token::text=src.event->>'button' AND b.used_at IS NULL
            AND b.job_id::text=src.event->>'message_id' AND b.expires_at>clock_timestamp()
            AND (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
            AND b.action='mcp_walt' AND b.selection->>'op'='signal_calc'
            AND c.mode='signal' AND c.shown AND c.space_id=src.memory_id AND c.valid_until>clock_timestamp()
            AND c.decision->>'status'='candidate' AND c.snapshot#>>'{instrument,venue}'='Wallet MCP · Walt'
            AND c.snapshot#>>'{instrument,mode}'=CASE WHEN live THEN 'direct' ELSE 'fixture' END
          FOR UPDATE OF b,c;
        IF NOT FOUND THEN
            RETURN '{"text":"Сигнал устарел. Запроси свежую карточку."}';
        END IF;
        symbol := card.snapshot#>>'{instrument,contract}';
        entry := walt_amount(card.decision#>>'{levels,entry}');
        target := walt_amount(card.decision#>>'{levels,target}');
        stop := walt_amount(card.decision#>>'{levels,stop}');
        direction := CASE card.decision#>>'{levels,side}' WHEN 'long' THEN 1 WHEN 'short' THEN -1 END;
        IF COALESCE(symbol,'') !~ '^[A-Z0-9]{1,15}-USDC$' OR COALESCE(entry,0)<=0
           OR COALESCE(stop,0)<=0 OR COALESCE(target,0)<=0 OR direction IS NULL
           OR (target-entry)*direction<=0 OR (entry-stop)*direction<=0 THEN
            RETURN '{"text":"Не удалось сверить уровни карточки. Запроси свежий сигнал."}';
        END IF;
        analysis := jsonb_build_object('symbol',symbol,'public',
            '🧮 **Предварительный расчёт карточки**'||E'\nОтступы до цели и стопа взяты из сигнала и применены к цене расчёта.',
            'terms',jsonb_build_object('pair',symbol,'side',card.decision#>>'{levels,side}',
                'target_pct',trim_scale(round(abs(target-entry)*100/entry,8))::text,
                'stop_pct',trim_scale(round(abs(entry-stop)*100/entry,8))::text));
        src.event := src.event||jsonb_build_object('kind','text','text','/walt positions',
            'assistant_action','walt_positions','market_outlook',analysis);
        reply := dispatch_before_signal_calculation(src,jid,attempt_no,live);
        IF reply->'queued'='true'::jsonb THEN
            -- The outlook erasure trigger ties its lifetime to text.
            -- Store a server command until the Wallet reply clears both.
            UPDATE updates SET event=event||jsonb_build_object('text','/walt positions','market_outlook',analysis)
              WHERE (bot_id,update_id,owner_id,memory_id,memory_generation)=
                    (src.bot_id,src.update_id,src.owner_id,src.memory_id,src.memory_generation);
        END IF;
        RETURN reply;
    END IF;

    reply := dispatch_before_signal_calculation(src,jid,attempt_no,live);
    op := split_part(src.event->>'text',' ',2);
    IF src.event->>'kind'='text' AND split_part(src.event->>'text',' ',1)='/walt' THEN
        IF op='signals_off' AND reply->>'text' LIKE '🔕%' THEN
            INSERT INTO wallet_notifications(space_id,enabled,muted_by_owner) VALUES(src.memory_id,false,true)
              ON CONFLICT(space_id) DO UPDATE SET enabled=false,muted_by_owner=true;
        ELSIF op='signals_on' AND reply->>'text' LIKE '🔔%' THEN
            UPDATE wallet_notifications SET muted_by_owner=false WHERE space_id=src.memory_id;
        END IF;
    END IF;
    RETURN reply;
END $$;

ALTER FUNCTION wallet_chart_reply(updates,bigint,jsonb) RENAME TO chart_before_signal_calculation;
CREATE FUNCTION wallet_chart_reply(src updates,jid bigint,answer jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    reply jsonb := chart_before_signal_calculation(src,jid,answer);
    card market_runs;
    label text;
    caption text;
BEGIN
    IF reply#>>'{buttons,0,selection,op}'='next' THEN
        SELECT * INTO STRICT card FROM market_runs WHERE job_id=jid AND space_id=src.memory_id;
        label := CASE card.decision#>>'{levels,side}' WHEN 'long' THEN '↗️ Лонг ' ELSE '↘️ Шорт ' END||
            (card.snapshot#>>'{instrument,base}')||' · расчёт';
        caption := replace(reply->>'text',E'\nДля предпросмотра задай лимиты через /walt limits и запроси новый сигнал.',
            E'\nДля заявок нужны отдельные лимиты контракта.');
        caption := replace(caption,E'\nТолько чтение. Подготовка и отправка заявок отключены.',
            E'\nТолько чтение. Доступен предварительный расчёт.');
        RETURN reply||jsonb_build_object('text',caption,'buttons',
            jsonb_build_array(wallet_button(label,'signal_calc',jid))||(reply->'buttons'));
    END IF;
    RETURN reply;
END $$;

ALTER FUNCTION walt_complete_login(bigint,bigint,jsonb) RENAME TO login_before_default_signals;
CREATE FUNCTION walt_complete_login(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    reply jsonb := login_before_default_signals(b,o,input);
    body text;
BEGIN
    IF reply->'valid'='true' AND input @> '{"success":true,"trade":true}' THEN
        UPDATE outbox x SET payload=jsonb_set(payload,'{text}',to_jsonb(replace(payload->>'text',
            'Напиши «Дай сигнал» или «Присылай сильные сигналы».','Сильные сигналы будут приходить автоматически.')))
          FROM jobs j JOIN updates u USING(bot_id,update_id)
          WHERE x.job_id=j.id AND x.kind='local.sendMessage' AND (u.bot_id,u.owner_id)=(b,o)
            AND u.event->>'kind'='walt_connected' AND u.event->'login_job'=input->'job'
            AND payload->>'text' LIKE '%«Присылай сильные сигналы»%'
          RETURNING x.payload->>'text' INTO body;
        IF FOUND THEN
            reply := reply||jsonb_build_object('message',body);
        END IF;
    END IF;
    RETURN reply;
END $$;

INSERT INTO atlas_migrations(version) VALUES(87);
\endif
COMMIT;
