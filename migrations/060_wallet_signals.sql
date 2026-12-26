BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=60) AS installed \gset
\if :installed
\else

-- A notification is never a grant to open a position. Retire the old
-- scan-to-order trigger even on an installation upgraded in place.
DROP TRIGGER walt_scan_ready ON market_runs;
UPDATE walt_settings SET mode='off',trading=false WHERE mode='auto';
UPDATE walt_previews SET state='expired' WHERE state='waiting_approval';
UPDATE jobs SET state='cancelled',reason='wallet_upgrade',lease_until=NULL
  WHERE id IN (SELECT job_id FROM walt_requests WHERE proposal ? 'signal_job')
    AND NOT EXISTS (SELECT FROM walt_intents WHERE job_id=jobs.id) AND state='running';

CREATE TABLE wallet_notifications (
    space_id bigint PRIMARY KEY REFERENCES walt_settings ON DELETE CASCADE,
    enabled boolean NOT NULL DEFAULT false,
    next_at timestamptz NOT NULL DEFAULT now(),
    last_sent timestamptz,
    last_close_ms bigint,
    pending bigint REFERENCES jobs
);
ALTER TABLE market_runs ADD COLUMN wallet_order jsonb;
ALTER TABLE walt_settings ADD COLUMN wallet_limits jsonb;
-- Preserve previously configured owner limits when upgrading.
UPDATE walt_settings SET wallet_limits=policy WHERE policy IS NOT NULL;

-- A conversation may refer to a connection without exposing account data.
CREATE FUNCTION wallet_context(scope bigint) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('connected',EXISTS (
        SELECT FROM walt_settings s JOIN memory_spaces m ON m.id=s.space_id
          JOIN walt_executors e ON (e.bot_id,e.owner_id,e.connected_space)=(m.bot_id,m.owner_id,m.id)
          JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
          WHERE m.id=scope AND s.mode='confirm' AND s.trading AND e.ceiling='confirm'
            AND e.checked_at>now()-interval '10 seconds'),
        'strong_signals_enabled',EXISTS (SELECT FROM wallet_notifications WHERE space_id=scope AND enabled))
$$;

CREATE FUNCTION wallet_can_notify(scope bigint) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (
        SELECT FROM wallet_notifications n JOIN memory_spaces m ON m.id=n.space_id
          JOIN topics t USING(bot_id,owner_id,topic_id,project)
          JOIN chat_profiles p ON p.bot_id=m.bot_id AND p.owner_id=m.owner_id AND p.profile->>'id'=m.provider_id::text
          JOIN walt_settings s ON s.space_id=m.id AND s.mode='confirm' AND s.trading
          JOIN walt_executors e ON (e.bot_id,e.owner_id,e.connected_space)=(m.bot_id,m.owner_id,m.id)
          LEFT JOIN schedule_settings z ON (z.bot_id,z.owner_id)=(m.bot_id,m.owner_id)
        WHERE n.space_id=scope AND n.enabled AND (n.last_sent IS NULL OR n.last_sent<=now()-interval '4 hours')
          AND (z.bot_id IS NULL OR quiet_end(z,now())<=now())
          AND NOT EXISTS (SELECT FROM action_policies a WHERE (a.bot_id,a.owner_id)=(m.bot_id,m.owner_id) AND a.paused)
          AND NOT EXISTS (SELECT FROM walt_halts h WHERE (h.bot_id,h.owner_id)=(m.bot_id,m.owner_id) AND h.resumed_by IS NULL)
          AND NOT EXISTS (SELECT FROM walt_previews v WHERE v.space_id=scope AND v.state='waiting_approval' AND v.expires_at>now())
          AND NOT EXISTS (SELECT FROM prompts WHERE job_id=t.current_menu AND expires_at>now())
    )
$$;

CREATE OR REPLACE FUNCTION walt_pulse(b bigint,o bigint,capacity int,ceiling_mode text,scope bigint,gen bigint,
    adapter text,connected boolean,autonomous boolean) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    valid boolean := walt_pulse(b,o,capacity,ceiling_mode,scope,gen,adapter,connected);
    incoming bigint;
    jid bigint;
    topic bigint;
BEGIN
    UPDATE walt_executors SET unattended=false WHERE bot_id=b AND owner_id=o AND pid=pg_backend_pid();
    IF NOT valid OR NOT connected OR ceiling_mode<>'confirm' OR scope=0 THEN
        RETURN valid;
    END IF;
    SELECT m.topic_id INTO topic FROM wallet_notifications n JOIN memory_spaces m ON m.id=n.space_id
      WHERE m.id=scope AND n.enabled AND n.next_at<=now() AND m.generation=gen
        AND NOT EXISTS (SELECT FROM jobs WHERE id=n.pending AND state IN ('queued','retry_wait','running'))
        AND (SELECT count(*) FROM jobs WHERE bot_id=b AND state IN ('queued','retry_wait','running'))<capacity
      FOR UPDATE OF n SKIP LOCKED;
    IF NOT FOUND THEN
        RETURN valid;
    END IF;
    UPDATE wallet_notifications SET next_at=now()+interval '15 minutes' WHERE space_id=scope;
    IF NOT wallet_can_notify(scope) THEN
        RETURN valid;
    END IF;

    incoming := -nextval('scheduled_update_ids');
    INSERT INTO updates(bot_id,owner_id,topic_id,update_id,event,memory_data)
      VALUES(b,o,topic,incoming,jsonb_build_object('kind','wallet_scan','topic_id',topic,'update_id',incoming),true);
    INSERT INTO jobs(bot_id,update_id,fast,state,reason,attempt,lease_until)
      VALUES(b,incoming,false,'running','walt_pending',1,clock_timestamp()+interval '30 seconds') RETURNING id INTO jid;
    INSERT INTO walt_requests VALUES(jid,1,scope,jsonb_build_object('wallet',true,'space',scope,'generation',gen,
        'op','signal','symbol','','interval','1h','background',true),false);
    UPDATE wallet_notifications SET pending=jid WHERE space_id=scope;
    RETURN valid;
END $$;

ALTER FUNCTION walt_signal_plan(market_runs,boolean) RENAME TO previous_signal_plan;
CREATE FUNCTION walt_signal_plan(card market_runs,automatic boolean) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT previous_signal_plan(card,false) WHERE NOT automatic AND card.wallet_order IS NULL
        AND card.snapshot#>>'{instrument,venue}' IS DISTINCT FROM 'Wallet MCP · Walt'
    UNION ALL
    SELECT card.wallet_order FROM walt_settings s JOIN memory_spaces m ON m.id=s.space_id
      JOIN walt_executors e ON (e.bot_id,e.owner_id,e.connected_space)=(m.bot_id,m.owner_id,m.id)
      JOIN jobs j ON j.id=card.job_id AND j.bot_id=m.bot_id
      JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
      WHERE NOT automatic AND m.id=card.space_id AND (u.owner_id,u.topic_id,u.memory_id,u.memory_generation)=
          (m.owner_id,m.topic_id,m.id,m.generation)
        AND s.mode='confirm' AND s.trading AND e.ceiling='confirm' AND e.pid=pg_backend_pid()
        AND e.transport=card.snapshot#>>'{instrument,mode}' AND card.snapshot->>'reason'='ready'
        AND card.snapshot#>>'{instrument,venue}'='Wallet MCP · Walt'
        AND card.snapshot#>>'{instrument,price_type}'='mark' AND card.decision->>'status'='candidate'
        AND card.mode='signal' AND card.shown AND card.valid_until>clock_timestamp()
        AND card.wallet_order @> jsonb_build_object('wallet',true,'space',m.id,'generation',m.generation,
            'version',s.version,'revision',s.control_revision,'op','preview','signal_job',card.job_id,
            'symbol',card.snapshot#>>'{instrument,contract}','side',card.decision#>>'{levels,side}',
            'close_ms',card.period_end_ms,'autonomous',false)
        AND NOT EXISTS (SELECT FROM walt_intents i WHERE i.space_id=m.id AND i.symbol=card.wallet_order->>'symbol'
                        AND i.signal_close_ms=card.period_end_ms)
        AND NOT EXISTS (SELECT FROM walt_halts h WHERE (h.bot_id,h.owner_id)=(m.bot_id,m.owner_id)
                        AND (h.resumed_by IS NULL OR h.resumed_by>=j.id))
        AND NOT EXISTS (SELECT FROM action_policies ap WHERE (ap.bot_id,ap.owner_id)=(m.bot_id,m.owner_id) AND ap.paused)
$$;

ALTER FUNCTION walt_signal_prices(jsonb,jsonb) RENAME TO previous_signal_prices;
CREATE FUNCTION walt_signal_prices(plan jsonb,snap jsonb) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN plan ? 'wallet' THEN '{}'::jsonb ELSE previous_signal_prices(plan,snap) END
$$;

-- A market may specify a minimum lot, a minimum quote notional, a
-- collateral floor or a combination. Prices and quantities stay decimal.
-- Enumerate integer leverage so the fee reserve still holds at each step.
CREATE FUNCTION wallet_margin(snap jsonb,symbol text,stop numeric,requested numeric,adjust text,limits jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    q jsonb := walt_projection(snap,symbol);
    contract jsonb := snap->'contract';
    price numeric := (q->>'price')::numeric;
    available numeric := (q->>'available')::numeric;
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
    IF q IS NULL OR price<=0 OR COALESCE(fee,-1)<0 OR cap<1 OR COALESCE(stop,0)<=0 OR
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
        lower_bound := ceil(greatest(collateral,nominal/n,0.01)*100)/100;
        upper_bound := floor(least((available-reserve)/(1+n*fee_rate),
                                  (limits->>'exposure')::numeric/n)*100)/100;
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
    RETURN jsonb_build_object('available',trim_scale(available)::text,'minimum',trim_scale(minimum)::text,
        'margin',trim_scale(chosen)::text,'leverage',leverage::text,'min_notional',trim_scale(nominal)::text,
        'min_size',trim_scale(lot)::text,'price',trim_scale(price)::text);
END $$;

CREATE FUNCTION wallet_size(card market_runs,adjust text,snap jsonb,cfg walt_settings)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    symbol text := card.snapshot#>>'{instrument,contract}';
    tick numeric := (card.snapshot#>>'{instrument,step_units}')::numeric/100000000;
    entry numeric := (card.decision#>>'{levels,entry}')::numeric*tick;
    target numeric := (card.decision#>>'{levels,target}')::numeric*tick;
    stop numeric := (card.decision#>>'{levels,stop}')::numeric*tick;
    previous numeric;
    size jsonb;
BEGIN
    IF COALESCE(entry,0)<=0 OR tick IS DISTINCT FROM walt_amount(snap#>>'{contract,tick_size}') OR
       COALESCE(adjust,'') NOT IN ('open','min','minus','refresh','plus','max') THEN
        RETURN NULL;
    END IF;
    IF adjust<>'open' THEN
        SELECT walt_amount(projection#>>'{arguments,margin}') INTO previous FROM walt_previews
          WHERE job_id=card.job_id AND space_id=cfg.space_id AND version=cfg.version AND proposal ? 'wallet'
            AND state IN ('waiting_approval','expired');
        IF previous IS NULL THEN
            RETURN NULL;
        END IF;
    END IF;
    size := wallet_margin(snap,symbol,stop,previous,adjust,cfg.wallet_limits);
    IF size IS NULL OR size ? 'error' THEN
        RETURN size;
    END IF;
    IF abs((size->>'price')::numeric-entry)*200>entry THEN
        RETURN NULL;
    END IF;
    RETURN (size-'price')||jsonb_build_object('close_ms',card.period_end_ms,
        'observed',trim_scale(entry)::text,'stop',trim_scale(stop)::text,'target',trim_scale(target)::text);
END $$;

ALTER FUNCTION walt_gate(bigint,bigint,jsonb) RENAME TO gate_before_wallet;
CREATE FUNCTION walt_gate(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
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
           size->>'available' IS DISTINCT FROM p->>'available' THEN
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
        'positions',1,'reserve','0.01','age',30,'deviation',50)) WHERE space_id=cfg.space_id;
    UPDATE market_runs SET wallet_order=p WHERE job_id=card.job_id;
    UPDATE walt_requests SET proposal=p WHERE job_id=jid;
    RETURN gate_before_wallet(b,o,input);
END $$;

CREATE FUNCTION wallet_button(label text,op text,jid bigint,adjust text DEFAULT '')
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_object('text',label,'action','mcp_walt',
        'selection',jsonb_build_object('id',jid,'op',op,'adjust',adjust))
$$;

CREATE FUNCTION wallet_connect_hint(op text) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_object('text',
        CASE op WHEN 'orders' THEN 'Чтобы получить активные заявки,'
                WHEN 'positions' THEN 'Чтобы показать открытые позиции,'
                WHEN 'account' THEN 'Чтобы проверить баланс,'
                WHEN 'signals_on' THEN 'Чтобы присылать сильные сигналы,'
                ELSE 'Для сигналов и торговли' END||
        E' нужно подключить Wallet MCP.\n\nНажми кнопку ниже и открой ссылку на компьютере с Docker. '||
        'В Walt выбери агентский субсчёт и разреши доступ к фьючерсам (perps.trade). '||
        'Когда подключение будет проверено, я сообщу об этом здесь. Каждую сделку подтверждаешь ты.',
        'buttons','[{"text":"🔌 Подключить Wallet","action":"mcp_walt","selection":{"op":"connect"}}]'::jsonb)
$$;

CREATE FUNCTION wallet_money(value numeric) RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT '$'||round(value,2)::text
$$;

CREATE FUNCTION wallet_ticket(scope bigint,jid bigint,p jsonb,r jsonb,fixture boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    original jsonb := walt_preview(scope,jid,p,r);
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
        format(E'\n\nДоступно %s USDT (минимум %s)\nСумма сделки **%s** · маржа USDT\nРасчётное плечо **%s×** · объём %s\nРыночный вход ≈ %s USDC\nЦель (TP) %s · +%s\nСтоп (SL) %s · −%s',
            wallet_money(trunc((p->>'available')::numeric,2)),wallet_money((p->>'minimum')::numeric),amount,
            a->>'leverage',wallet_money(exposure),a->>'price',a->>'takeProfit',
            wallet_money(exposure*abs((a->>'takeProfit')::numeric-price)/price),a->>'stopLoss',
            wallet_money(exposure*abs((a->>'stopLoss')::numeric-price)/price))||
        format(E'\n\nКомиссии до стопа ≈ %s USDC. Риск с комиссией ≈ %s USDC.\nЦена исполнения и убыток могут отличаться. До %s UTC.',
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

CREATE FUNCTION wallet_rows(rows jsonb) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_array((rows->0)||(rows->1)||(rows->2)||(rows->3)||(rows->4),rows->5,rows->6)
$$;

CREATE FUNCTION wallet_dispatch(src updates,jid bigint,attempt_no integer,live boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    scope bigint := src.memory_id;
    words text[] := string_to_array(src.event->>'text',' ');
    op text;
    symbol text := '';
    excluded text := '';
    bt buttons;
    cfg walt_settings;
    engine walt_executors;
    card market_runs;
    p jsonb;
    body text;
    stale jsonb := '{"text":"Сигнал устарел. Попроси свежий сигнал."}';
    invalid jsonb := '{"text":"Открой свежий сигнал и выбери направление на карточке."}';
    queued jsonb := '{"queued":true}';
BEGIN
    IF src.event->>'kind'='callback' THEN
        SELECT k.* INTO bt FROM buttons k JOIN topics t ON t.current_menu=k.job_id
          WHERE k.reserved_by=jid AND k.token::text=src.event->>'button' AND k.used_at IS NULL
            AND k.job_id=(src.event->>'message_id')::bigint AND k.expires_at>clock_timestamp()
            AND (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
          FOR UPDATE OF k;
        IF NOT FOUND THEN
            RETURN stale;
        END IF;
        IF bt.action='walt_decide' AND EXISTS (SELECT FROM walt_previews v WHERE v.job_id=bt.job_id
                AND v.space_id=scope AND v.proposal ? 'wallet') THEN
            RETURN COALESCE(walt_decide(src,jid),queued);
        END IF;
        IF bt.action<>'mcp_walt' THEN
            RETURN invalid;
        END IF;
        op := bt.selection->>'op';
    ELSIF src.event->>'kind'='text' AND words[1]='/walt' THEN
        op := words[2];
        IF op='halt' AND src.event->>'assistant_action'='walt_halt' THEN
            -- The explicit emergency command still works at intake without AI.
            -- A delayed model response cannot supersede a newer halt or release.
            INSERT INTO walt_halts VALUES(src.bot_id,src.owner_id,jid,NULL)
              ON CONFLICT(bot_id,owner_id) DO UPDATE SET job_id=excluded.job_id,resumed_by=NULL
              WHERE COALESCE(walt_halts.resumed_by,walt_halts.job_id)<excluded.job_id;
            IF NOT FOUND THEN
                RETURN '{"text":"Есть более новое решение по торговле. Проверь состояние бота."}';
            END IF;
            UPDATE walt_settings s SET mode='readonly' FROM memory_spaces m WHERE s.space_id=m.id
                AND m.bot_id=src.bot_id AND m.owner_id=src.owner_id AND s.mode IN ('confirm','auto');
            UPDATE walt_previews v SET state='expired' FROM memory_spaces m WHERE v.space_id=m.id
                AND m.bot_id=src.bot_id AND m.owner_id=src.owner_id AND v.state='waiting_approval';
            RETURN jsonb_build_object('text',format(E'⛔ Новые входы запрещены во всех темах. Открытые позиции и отправленные заявки остаются.\nСнять запрет — /walt resume %s',jid));
        END IF;
        IF op IN ('resume','journal') THEN
            body := walt_submit(src,jid,attempt_no);
            body := replace(body,'ДЕМО · журнал Walt','Журнал Wallet');
            RETURN jsonb_build_object('text',replace(body,'отдельно включи /walt mode confirm','подключи Wallet'));
        END IF;
        IF op IN ('signal','orders') AND words[3] IS NOT NULL AND cardinality(words)=3 THEN
            symbol := words[3];
            IF symbol ~ '^[A-Z0-9]{1,15}$' THEN
                symbol := symbol||'-USDC';
            END IF;
            IF symbol !~ '^[A-Z0-9]{1,15}-USDC$' THEN
                RETURN invalid;
            END IF;
        ELSIF cardinality(words)<>2 OR op NOT IN
              ('signal','connect','disconnect','signals_on','signals_off','account','positions','orders','reconcile') THEN
            RETURN invalid;
        END IF;
    ELSE
        RETURN invalid;
    END IF;

    INSERT INTO walt_settings(space_id) VALUES(scope) ON CONFLICT DO NOTHING;
    SELECT * INTO STRICT cfg FROM walt_settings WHERE space_id=scope FOR UPDATE;
    IF op='signals_off' THEN
        UPDATE wallet_notifications SET enabled=false WHERE space_id=scope;
        UPDATE walt_previews SET state='declined' WHERE space_id=scope AND state='waiting_approval';
        UPDATE walt_settings SET control_revision=control_revision+1 WHERE space_id=scope;
        RETURN '{"text":"🔕 Фоновые сигналы выключены. Неподтверждённые заявки отменены. Открытые позиции остаются."}';
    END IF;
    SELECT e.* INTO engine FROM walt_executors e
      JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
      WHERE (e.bot_id,e.owner_id)=(src.bot_id,src.owner_id) AND e.ceiling='confirm'
        AND e.transport=CASE WHEN live THEN 'direct' ELSE 'fixture' END
        AND e.checked_at>clock_timestamp()-interval '10 seconds';
    IF NOT FOUND THEN
        IF NOT cfg.trading AND op IN ('signal','signals_on','account','positions','orders') THEN
            RETURN wallet_connect_hint(op);
        END IF;
        RETURN '{"text":"Нет связи с исполнителем Wallet MCP. Проверь состояние бота."}';
    END IF;

    p := jsonb_build_object('wallet',true,'space',scope,'generation',src.memory_generation);
    IF op='connect' THEN
        IF EXISTS (SELECT FROM walt_halts h WHERE (h.bot_id,h.owner_id)=(src.bot_id,src.owner_id)
            AND h.resumed_by IS NULL) THEN
            RETURN '{"text":"Действует запрет на торговлю. Проверь состояние бота."}';
        END IF;
        PERFORM walt_reset(scope);
        UPDATE walt_settings SET policy=COALESCE(wallet_limits,'{}'),version=version+1 WHERE space_id=scope;
        p := p||'{"op":"trade","policy":true}';
    ELSIF op='disconnect' THEN
        PERFORM walt_reset(scope);
        UPDATE wallet_notifications SET enabled=false WHERE space_id=scope;
        p := p||'{"op":"disconnect"}';
    ELSIF engine.connected_space IS DISTINCT FROM scope THEN
        RETURN wallet_connect_hint(op);
    ELSIF (NOT cfg.trading OR cfg.mode<>'confirm') AND op NOT IN ('positions','account','orders','reconcile') THEN
        IF EXISTS (SELECT FROM walt_halts h WHERE h.bot_id=src.bot_id AND h.owner_id=src.owner_id AND h.resumed_by IS NULL) THEN
            RETURN '{"text":"Действует запрет на торговлю. Открытые позиции можно проверить в Wallet."}';
        END IF;
        RETURN wallet_connect_hint(op);
    ELSIF op='signals_on' THEN
        INSERT INTO wallet_notifications(space_id,enabled) VALUES(scope,true)
            ON CONFLICT(space_id) DO UPDATE SET enabled=true,next_at=now();
        RETURN '{"text":"🔔 Буду проверять часовые свечи Wallet каждые 15 минут. Пришлю только сильный сигнал, максимум один за 4 часа. Для остановки напиши «Отключи сигналы». Сделки подтверждаешь ты."}';
    ELSIF op='orders' THEN
        p := p||jsonb_build_object('op','orders','symbol',symbol);
    ELSIF op IN ('positions','account','reconcile') THEN
        IF op='reconcile' THEN
            body := walt_submit(src,jid,attempt_no);
            IF body IS NOT NULL THEN
                RETURN jsonb_build_object('text',body);
            END IF;
            UPDATE walt_requests SET proposal=proposal||'{"wallet":true}' WHERE job_id=jid;
            RETURN queued;
        END IF;
        SELECT snapshot#>>'{instrument,contract}' INTO symbol FROM market_runs
          WHERE space_id=scope AND snapshot#>>'{instrument,venue}'='Wallet MCP · Walt' ORDER BY job_id DESC LIMIT 1;
        p := p||jsonb_build_object('op',op,'symbol',COALESCE(symbol,'BTC-USDC'));
    ELSIF op IN ('signal_rate','refresh','next','signal') THEN
        IF op<>'signal' THEN
            SELECT * INTO card FROM market_runs WHERE job_id=bt.job_id AND space_id=scope
              AND job_id=(bt.selection->>'id')::bigint AND mode='signal' AND shown
              AND snapshot#>>'{instrument,venue}'='Wallet MCP · Walt' AND snapshot#>>'{instrument,mode}'=engine.transport;
            IF NOT FOUND THEN
                RETURN stale;
            END IF;
            symbol := card.snapshot#>>'{instrument,contract}';
            IF op='next' THEN
                excluded := symbol;
                symbol := '';
            END IF;
        END IF;
        IF op='signal_rate' THEN
            IF card.valid_until<=clock_timestamp() OR card.decision->>'status'<>'candidate' OR
               EXISTS(SELECT FROM walt_intents i WHERE i.space_id=scope AND i.symbol=card.snapshot#>>'{instrument,contract}'
                         AND i.signal_close_ms=card.period_end_ms) THEN
                RETURN stale;
            END IF;
            p := p||jsonb_build_object('op','preview','version',cfg.version,'revision',cfg.control_revision,
                'symbol',symbol,'signal_job',card.job_id,'side',card.decision#>>'{levels,side}',
                'adjust',bt.selection->>'adjust','autonomous',false);
        ELSE
            UPDATE walt_previews SET state='declined' WHERE job_id=bt.job_id AND state='waiting_approval';
            p := p||jsonb_build_object('op','signal','symbol',symbol,'exclude',excluded,'interval','1h');
        END IF;
    ELSE
        RETURN invalid;
    END IF;

    INSERT INTO walt_requests VALUES(jid,attempt_no,scope,p,false);
    UPDATE jobs SET lease_until=now()+interval '30 seconds',reason='walt_pending' WHERE id=jid;
    RETURN queued;
END $$;

CREATE FUNCTION wallet_chart_reply(src updates,jid bigint,answer jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    card market_runs;
    title text;
    caption text;
    actions jsonb;
BEGIN
    SELECT * INTO card FROM market_runs WHERE job_id=jid AND space_id=src.memory_id
        AND NOT shown AND valid_until>clock_timestamp() FOR UPDATE;
    IF NOT FOUND THEN
        RETURN '{"text":"Сигнал устарел. Запроси свежую карточку."}';
    END IF;
    IF src.event->>'kind'='wallet_scan' THEN
        UPDATE wallet_notifications SET last_sent=now(),last_close_ms=card.period_end_ms
          WHERE space_id=src.memory_id AND pending=jid AND wallet_can_notify(src.memory_id)
            AND (last_close_ms IS NULL OR last_close_ms<card.period_end_ms);
        IF NOT FOUND THEN
            RETURN '{"silent":true}';
        END IF;
    END IF;

    title := CASE card.decision#>>'{levels,side}' WHEN 'long' THEN '↗️ Лонг ' ELSE '↘️ Шорт ' END||
        (card.snapshot#>>'{instrument,base}');
    caption := CASE WHEN answer ? 'material' THEN answer->>'text' ELSE
        title||E'\nWallet MCP · график недоступен. Нажми на направление для расчёта.' END;
    actions := jsonb_build_array(wallet_button(title,'signal_rate',jid,'open'),
        wallet_button('⚡ Следующий сигнал','next',jid),wallet_button('🔄 Обновить график','refresh',jid));
    UPDATE market_runs SET shown=true WHERE job_id=jid;
    RETURN jsonb_build_object('text',caption,'buttons',actions)||
        CASE WHEN answer ? 'material' THEN jsonb_build_object('material',answer->'material') ELSE '{}' END;
END $$;

CREATE FUNCTION wallet_open_orders(r jsonb,symbol text) RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    orders jsonb := r#>'{snapshot,orders}';
    item jsonb;
    body text := '📋 **Активные заявки Wallet**';
    n integer := 0;
BEGIN
    IF r->>'error'='symbol_required' THEN
        RETURN 'Wallet требует выбрать контракт. Напиши, например, «Покажи заявки AVAX».';
    END IF;
    IF jsonb_typeof(orders) IS DISTINCT FROM 'array' THEN
        RETURN 'Не удалось получить активные заявки Wallet. Проверь доступ к субсчёту.';
    END IF;
    IF jsonb_array_length(orders)=0 THEN
        RETURN 'Активных заявок'||CASE WHEN symbol<>'' THEN ' по '||symbol ELSE '' END||' в Wallet нет.';
    END IF;
    FOR item IN SELECT value FROM jsonb_array_elements(orders) LOOP
        IF COALESCE(item->>'contract_name','') !~ '^[A-Z0-9]{1,15}-USDC$' OR
           (symbol<>'' AND symbol<>item->>'contract_name') OR
           COALESCE(item->>'status','') NOT IN ('pending','processed','processing') THEN
            RETURN 'Wallet вернул неподтверждённые данные. Запроси заявки по конкретному контракту.';
        END IF;
        n := n+1;
        EXIT WHEN n>15;
        body := body||format(E'\n\n**%s** · %s · %s', item->>'contract_name',
            CASE item->>'category' WHEN 'open' THEN 'открытие' WHEN 'close' THEN 'закрытие' ELSE 'заявка' END,
            CASE item->>'status' WHEN 'pending' THEN 'ожидает' ELSE 'в обработке' END)||
            CASE item->>'side' WHEN 'long' THEN ' · лонг' WHEN 'short' THEN ' · шорт' ELSE '' END||
            COALESCE(E'\nОбъём '||walt_amount(item->>'base_amount')::text,'')||
            COALESCE(' · цена '||walt_amount(item->>'price')::text||' USDC','')||
            COALESCE(E'\nМаржа '||walt_amount(item->>'margin')::text||' USDT','')||
            COALESCE(' · плечо '||walt_amount(item->>'leverage')::text||'×','');
    END LOOP;
    IF n>15 THEN
        body := body||format(E'\n\nПоказаны 15 из %s. Можно уточнить контракт.',jsonb_array_length(orders));
    END IF;
    RETURN body;
END $$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_wallet;
CREATE FUNCTION finish_dialog(b bigint,o bigint,jid bigint,attempt_no integer,answer jsonb,ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    p jsonb;
    r jsonb := answer->'walt_response';
    reply jsonb;
    body text;
    fixture boolean;
    background boolean;
    chart jsonb;
BEGIN
    IF r IS NOT NULL THEN
        SELECT req.proposal,e.transport='fixture' INTO p,fixture FROM walt_requests req
          JOIN walt_executors e ON e.bot_id=b AND e.owner_id=o AND e.pid=pg_backend_pid()
          WHERE req.job_id=jid AND req.attempt=attempt_no AND req.started;
        IF NOT FOUND THEN
            RETURN false;
        END IF;
    END IF;
    IF NOT (answer ? 'wallet_ui' OR answer ? 'wallet_rendered' OR COALESCE(p ? 'wallet',false)) THEN
        RETURN finish_before_wallet(b,o,jid,attempt_no,answer,ttl);
    END IF;

    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles profile ON profile.bot_id=m.bot_id AND profile.owner_id=m.owner_id
        AND profile.profile->>'id'=m.provider_id::text
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.attempt=attempt_no
        AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j,t,m;
    IF NOT FOUND THEN
        UPDATE jobs SET state='cancelled',reason='walt_scope_changed',lease_until=NULL
          WHERE id=jid AND bot_id=b AND attempt=attempt_no AND state='running'
            AND lease_until>now() AND EXISTS(SELECT FROM updates u WHERE u.bot_id=b
              AND u.update_id=jobs.update_id AND u.owner_id=o);
        RETURN FOUND;
    END IF;

    IF r IS NOT NULL THEN
        IF (p->>'space')::bigint IS DISTINCT FROM src.memory_id OR
           (p->>'generation')::bigint IS DISTINCT FROM src.memory_generation THEN
            RETURN false;
        END IF;
        background := COALESCE((p->>'background')::boolean,false);
        IF p->>'op'='signal' THEN
            IF background AND (r->'strong' IS DISTINCT FROM 'true'::jsonb OR NOT wallet_can_notify(src.memory_id)) THEN
                reply := '{"silent":true}';
            ELSIF r ? 'error' THEN
                IF r->>'error' IN ('disconnected','pending','restricted','revoked') THEN
                    PERFORM walt_summary(src.memory_id,jid,p,r,fixture);
                    reply := wallet_connect_hint('signal');
                ELSE
                    body := 'Wallet MCP не вернул свежие свечи по контракту. Проверь доступ и название актива.';
                END IF;
            ELSIF r#>>'{decision,status}' IS DISTINCT FROM 'candidate' OR r#>>'{snapshot,reason}' IS DISTINCT FROM 'ready' THEN
                body := 'Подходящих условий нет. Данные из Wallet MCP.';
            ELSE
                INSERT INTO market_runs(job_id,space_id,mode,source_job,snapshot,decision,shown,valid_until)
                  VALUES(jid,src.memory_id,'signal',jid,r->'snapshot',r->'decision',false,now()+interval '15 minutes');
                -- A normal worker renders the verified series without receiving
                -- any grant or balance. No second AI or MCP request is needed.
                chart := jsonb_build_object('market',r->'snapshot','decision',r->'decision','op','signal');
                UPDATE updates SET memory_data=true,event=(event-'text')||jsonb_build_object('wallet_chart',chart)
                  WHERE bot_id=b AND update_id=src.update_id;
                UPDATE jobs SET state='queued',fast=false,lease_until=NULL,reason='wallet_chart',available_at=now()
                  WHERE id=jid;
                RETURN true;
            END IF;
        ELSIF p->>'op'='orders' AND (NOT r ? 'error' OR r->>'error'='symbol_required') THEN
            body := wallet_open_orders(r,p->>'symbol');
        ELSIF r ? 'report' THEN
            body := r->>'report';
        ELSIF p ? 'signal_job' AND r ? 'arguments' THEN
            reply := wallet_ticket(src.memory_id,jid,p,r,fixture);
        ELSIF r->>'error'='funds' THEN
            body := format('В Wallet доступно %s USDT. Для входа нужны минимум по контракту, комиссия и запас до стопа. Подходящего плеча нет.',
                           r->>'available');
        ELSIF r->>'error'='policy' THEN
            body := 'Условия входа не прошли проверку цены, лимитов или открытых позиций. Запроси свежий сигнал.';
        ELSIF r->>'error'='declined' THEN
            body := 'Wallet отклонил подтверждение. Заявка не отправлена.';
        ELSIF r->>'error'='unprotected' THEN
            body := 'Сначала проверь защиту открытых позиций в Wallet.';
        ELSE
            body := walt_summary(src.memory_id,jid,p,r,fixture);
            IF p->>'op'='trade' THEN
                body := replace(body,'Автоматические входы выключены.','Каждую заявку подтверждаешь в чате.');
            ELSIF p->>'op'='account' THEN
                body := replace(body,'Для уведомления — /walt watch.','Для уведомлений напиши «Присылай сильные сигналы».');
            END IF;
        END IF;
        IF p ? 'review' AND reply IS NULL THEN
            UPDATE walt_previews SET state=CASE WHEN r->>'error'='declined' THEN 'declined' ELSE 'expired' END
                WHERE job_id=(p->>'review')::bigint AND state='waiting_approval';
        END IF;
        reply := COALESCE(reply,jsonb_build_object('text',body,'buttons','[]'::jsonb));
        IF (p->>'op'='trade' AND r ? 'link') OR
           (p->>'op' IN ('orders','positions','account','disconnect','trade') AND src.event->>'kind'='callback') THEN
            reply := jsonb_set(reply,'{buttons}','[{"text":"⬅️ Назад","action":"mcp_home"}]');
        END IF;
    ELSIF answer ? 'wallet_rendered' THEN
        reply := wallet_chart_reply(src,jid,answer);
    ELSE
        reply := wallet_dispatch(src,jid,attempt_no,answer->'private_walt'='true'::jsonb);
    END IF;

    IF reply->'queued'='true'::jsonb THEN
        RETURN true;
    END IF;
    UPDATE updates SET memory_data=true,event=event-'text'-'wallet_chart' WHERE bot_id=b AND update_id=src.update_id;
    IF reply->'silent'='true'::jsonb THEN
        UPDATE jobs SET state='succeeded',reason='wallet_silent',lease_until=NULL WHERE id=jid;
        RETURN true;
    END IF;
    IF reply ? 'material' THEN
        IF NOT finish_before_wallet(b,o,jid,attempt_no,reply,ttl) THEN
            RAISE SQLSTATE 'A0160';
        END IF;
    ELSIF NOT finish_job(b,o,jid,attempt_no,reply,ttl) THEN
        RAISE SQLSTATE 'A0160';
    END IF;
    IF reply ? 'ticket' THEN
        UPDATE outbox SET payload=jsonb_set(payload,'{reply_markup,inline_keyboard}',
            wallet_rows(payload#>'{reply_markup,inline_keyboard}'))
          WHERE job_id=jid AND kind='local.sendMessage';
    END IF;
    RETURN true;
EXCEPTION WHEN SQLSTATE 'A0160' THEN
    RETURN false;
END $$;

ALTER FUNCTION walt_complete_login(bigint,bigint,jsonb) RENAME TO login_before_wallet;
CREATE FUNCTION walt_complete_login(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    result jsonb := login_before_wallet(b,o,input);
    notice bigint;
    topic bigint;
    valid_until timestamptz;
    back_token uuid;
BEGIN
    IF result->'valid'='true' AND input @> '{"success":true,"trade":true}' THEN
        UPDATE outbox x SET payload=jsonb_set(payload,'{text}',to_jsonb(
            CASE WHEN e.transport='fixture' THEN E'🧪 Эмулятор Wallet\n' ELSE '' END||
            E'✅ Wallet MCP успешно подключён для торговли.\nНапиши «Дай сигнал» или «Присылай сильные сигналы». Перед каждой заявкой ты увидишь сумму, плечо, цель и стоп.'))
          FROM jobs j JOIN updates u USING(bot_id,update_id) JOIN walt_executors e USING(bot_id,owner_id)
          WHERE x.job_id=j.id AND x.kind='local.sendMessage' AND j.bot_id=b AND u.owner_id=o
            AND u.event->>'kind'='walt_connected' AND u.event->'login_job'=input->'job'
          RETURNING x.job_id,u.topic_id INTO notice,topic;

        -- A newer conversation must keep its own keyboard. Reuse the
        -- original expiry, never the consent page's callback token.
        SELECT k.expires_at INTO valid_until FROM buttons k JOIN topics t ON k.job_id=t.current_menu
          WHERE k.job_id=(input->>'job')::bigint AND k.action='mcp_home'
            AND (t.bot_id,t.owner_id,t.topic_id)=(b,o,topic)
            AND k.used_at IS NULL AND k.reserved_by IS NULL AND k.expires_at>clock_timestamp();
        IF notice IS NOT NULL AND FOUND THEN
            INSERT INTO buttons(job_id,action,selection,expires_at) VALUES(notice,'mcp_home','{}',valid_until)
              RETURNING token INTO back_token;
            UPDATE topics SET current_menu=notice WHERE (bot_id,owner_id,topic_id)=(b,o,topic);
            UPDATE outbox SET payload=jsonb_set(payload,'{reply_markup}',jsonb_build_object(
                'inline_keyboard',jsonb_build_array(jsonb_build_array(
                    jsonb_build_object('text','⬅️ Назад','callback_data',back_token)))))
              WHERE job_id=notice AND kind='local.sendMessage';
        END IF;
    END IF;
    RETURN result;
END $$;

INSERT INTO atlas_migrations(version) VALUES(60);
\endif
COMMIT;
