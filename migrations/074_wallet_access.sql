BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=74) AS installed \gset
\if :installed
\else

-- Keep each explicitly configured contract separate. The legacy policy
-- column may contain terms derived from an old ticket, never import those.
ALTER TABLE walt_settings ADD COLUMN wallet_policies jsonb NOT NULL DEFAULT '{}';
UPDATE walt_settings SET wallet_policies=jsonb_build_object(wallet_limits->>'symbol',wallet_limits)
    WHERE wallet_limits->>'symbol' ~ '^[A-Z0-9]{1,15}-USDC$';
UPDATE walt_previews SET state='expired' WHERE state='waiting_approval' AND proposal ? 'wallet';

-- A background scan never produces a chat draft. The executor supplies
-- only a phase, not a Telegram destination or text from a remote service.
CREATE FUNCTION walt_signal_stage(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    jid bigint := (input->>'job')::bigint;
    topic bigint;
    label text := CASE WHEN input->'checking'='true'::jsonb THEN 'Проверяю условия сигнала…'
                       ELSE 'Получаю свечи из Wallet…' END;
BEGIN
    UPDATE jobs j SET draft_id=jid FROM updates u,walt_requests r,walt_executors e
      WHERE j.id=jid AND j.bot_id=b AND (u.bot_id,u.update_id)=(b,j.update_id) AND u.owner_id=o
        AND u.event->>'kind' IN ('text','callback') AND j.state='running' AND j.lease_until>clock_timestamp()
        AND j.attempt=(input->>'attempt')::int AND r.job_id=jid AND r.attempt=j.attempt AND r.started
        AND r.space_id=u.memory_id AND r.proposal->>'op'='signal' AND NOT r.proposal ? 'background'
        AND (e.bot_id,e.owner_id,e.connected_space,e.pid)=(b,o,r.space_id,pg_backend_pid())
        AND NOT EXISTS (SELECT FROM outbox WHERE job_id=jid AND kind='local.sendMessageDraft'
                        AND payload->>'text'=label)
      RETURNING u.topic_id INTO topic;
    IF FOUND THEN
        UPDATE outbox SET delivery_after=NULL WHERE job_id=jid AND kind='local.sendMessageDraft'
            AND delivery_after IS NOT NULL;
        INSERT INTO outbox(job_id,kind,payload) VALUES(jid,'local.sendMessageDraft',
            jsonb_strip_nulls(jsonb_build_object('chat_id',o,'message_thread_id',NULLIF(topic,0),
                'draft_id',jid,'can_stop',true,'text',label)));
    END IF;
    RETURN '{}'::jsonb;
END $$;

CREATE FUNCTION walt_expire_drafts() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE outbox SET delivery_after=NULL WHERE job_id=OLD.job_id AND kind='local.sendMessageDraft'
        AND delivery_after IS NOT NULL;
    RETURN OLD;
END $$;
CREATE TRIGGER walt_expire_drafts AFTER DELETE ON walt_requests
    FOR EACH ROW WHEN (OLD.proposal->>'op'='signal') EXECUTE FUNCTION walt_expire_drafts();

ALTER FUNCTION walt_policy(bigint,text[]) RENAME TO walt_policy_before_wallet;
CREATE FUNCTION walt_policy(scope bigint,parts text[]) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    previous bigint;
    reply text;
BEGIN
    SELECT version INTO previous FROM walt_settings WHERE space_id=scope FOR UPDATE;
    reply := walt_policy_before_wallet(scope,parts);
    UPDATE walt_settings SET wallet_limits=policy,
        wallet_policies=wallet_policies||jsonb_build_object(policy->>'symbol',policy)
      WHERE space_id=scope AND version>previous;
    RETURN reply;
END $$;

CREATE FUNCTION wallet_save_limits(src updates,words text[]) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    cfg walt_settings;
    v bigint;
    help text := 'Укажи /walt limits, контракт Wallet (например BTC-USDC), плечо, риск на сделку, '||
        'дневной предел потерь, суммарную экспозицию, число позиций, минимальный остаток, '||
        'срок данных в секундах и отклонение в базисных пунктах. Денежные лимиты укажи в USDT.';
BEGIN
    IF src.event ? 'assistant_action' OR cardinality(words)<>11 THEN
        RETURN jsonb_build_object('text',help);
    END IF;
    INSERT INTO walt_settings(space_id) VALUES(src.memory_id) ON CONFLICT DO NOTHING;
    SELECT * INTO STRICT cfg FROM walt_settings WHERE space_id=src.memory_id FOR UPDATE;
    PERFORM walt_policy(src.memory_id,words);
    SELECT version INTO v FROM walt_settings WHERE space_id=src.memory_id;
    IF v=cfg.version THEN
        RETURN jsonb_build_object('text','Лимиты не изменены. '||help);
    END IF;
    -- Editing limits invalidates outstanding previews. It cannot grant access,
    -- release a halt or promote a read-only session.
    IF cfg.trading AND cfg.mode='confirm' AND NOT EXISTS (
        SELECT FROM walt_halts WHERE (bot_id,owner_id)=(src.bot_id,src.owner_id) AND resumed_by IS NULL) THEN
        UPDATE walt_settings SET mode='confirm' WHERE space_id=src.memory_id;
    END IF;
    RETURN jsonb_build_object('text',format('Лимиты %s сохранены (v%s). Риск %s USDT, дневной предел %s USDT, плечо до %s×. Старые подтверждения отменены.',
        words[3],v,words[5],words[6],words[4]));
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
        IF cfg.wallet_limits IS NULL OR cfg.wallet_limits IS DISTINCT FROM cfg.wallet_policies->(p->>'symbol')
           OR cfg.policy IS DISTINCT FROM cfg.wallet_limits OR size IS NULL OR size ? 'error' OR size->>'margin' IS DISTINCT FROM p->>'margin' OR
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
    cfg.wallet_limits := cfg.wallet_policies->(p->>'symbol');
    IF cfg.wallet_limits IS NULL THEN
        RETURN deny;
    END IF;
    size := wallet_size(card,p->>'adjust',input->'snapshot',cfg);
    IF size IS NULL OR size ? 'error' THEN
        RETURN COALESCE(size,deny);
    END IF;

    p := (p-'adjust')||size;
    input := jsonb_set(input,'{snapshot,contract,min_margin_quote}',size->'minimum');
    UPDATE walt_settings SET wallet_limits=cfg.wallet_limits,policy=cfg.wallet_limits WHERE space_id=cfg.space_id;
    UPDATE market_runs SET wallet_order=p WHERE job_id=card.job_id;
    UPDATE walt_requests SET proposal=p WHERE job_id=jid;
    RETURN gate_before_wallet(b,o,input);
END $$;

CREATE OR REPLACE FUNCTION wallet_context(scope bigint) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('connected',EXISTS (
        SELECT FROM walt_settings s JOIN memory_spaces m ON m.id=s.space_id
          JOIN walt_executors e ON (e.bot_id,e.owner_id,e.connected_space)=(m.bot_id,m.owner_id,m.id)
          JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
          WHERE m.id=scope AND s.mode IN ('readonly','confirm') AND e.ceiling IN ('readonly','confirm')
            AND e.checked_at>now()-interval '10 seconds'),
        'strong_signals_enabled',EXISTS (SELECT FROM wallet_notifications WHERE space_id=scope AND enabled))
$$;

CREATE OR REPLACE FUNCTION wallet_can_notify(scope bigint) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (
        SELECT FROM wallet_notifications n JOIN memory_spaces m ON m.id=n.space_id
          JOIN topics t USING(bot_id,owner_id,topic_id,project)
          JOIN chat_profiles p ON p.bot_id=m.bot_id AND p.owner_id=m.owner_id AND p.profile->>'id'=m.provider_id::text
          JOIN walt_settings s ON s.space_id=m.id AND s.mode IN ('readonly','confirm')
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
    IF NOT valid OR NOT connected OR ceiling_mode NOT IN ('readonly','confirm') OR scope=0 THEN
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

CREATE OR REPLACE FUNCTION wallet_connect_hint(op text) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_object('text',
        'Для аналитики нужно подключить Wallet MCP. Только чтение — /walt readonly (perps.readonly). '||
        'Кнопка «Подключить Wallet» запрашивает perps.trade, если разрешён торговый режим. '||
        'Для заявок отдельно задай /walt limits. Перед отправкой потребуется подтверждение.',
        'buttons','[{"text":"📊 Только чтение","action":"mcp_walt","selection":{"op":"readonly"}},
                    {"text":"🔌 Подключить Wallet","action":"mcp_walt","selection":{"op":"connect"}}]'::jsonb)
$$;

-- This is the command handler under the outlook and receipt adapters.
CREATE OR REPLACE FUNCTION dispatch_before_outlook(src updates,jid bigint,attempt_no integer,live boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    scope bigint := src.memory_id;
    words text[] := string_to_array(src.event->>'text',' ');
    op text;
    symbol text := '';
    seen jsonb := '{}';
    ticker text[];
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
        IF op='limits' THEN
            RETURN wallet_save_limits(src,words);
        END IF;
        IF op IN ('signal','orders') AND words[3] IS NOT NULL AND cardinality(words)=3 THEN
            symbol := words[3];
            ticker := regexp_match(symbol,'^([A-Z0-9]{1,15})-?(USDT|USDC)(-USDC)?$');
            IF ticker IS NOT NULL AND symbol<>(ticker[1]||'-USDC') THEN
                IF ticker[2]='USDT' THEN
                    RETURN jsonb_build_object('text',format(
                        'В Wallet MCP расчётная валюта USDC. Для выбора %s-USDC вместо %sUSDT отправь /walt %s %s-USDC.',
                        ticker[1],ticker[1],op,ticker[1]));
                END IF;
                symbol := ticker[1]||'-USDC';
            END IF;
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
      WHERE (e.bot_id,e.owner_id)=(src.bot_id,src.owner_id) AND e.ceiling IN ('readonly','confirm')
        AND e.transport=CASE WHEN live THEN 'direct' ELSE 'fixture' END
        AND e.checked_at>clock_timestamp()-interval '10 seconds';
    IF NOT FOUND THEN
        IF NOT cfg.trading AND op IN ('signal','signals_on','account','positions','orders') THEN
            RETURN wallet_connect_hint(op);
        END IF;
        RETURN '{"text":"Нет связи с исполнителем Wallet MCP. Проверь состояние бота."}';
    END IF;

    IF op IN ('connect','readonly') THEN
        body := walt_reconnect_warning(scope);
        IF body IS NOT NULL THEN
            RETURN jsonb_build_object('text',body);
        END IF;
    END IF;
    p := jsonb_build_object('wallet',true,'space',scope,'generation',src.memory_generation);
    IF op='readonly' OR (op='connect' AND engine.ceiling='readonly') THEN
        PERFORM walt_reset(scope);
        p := p||'{"op":"connect","symbol":"BTC-USDC"}';
    ELSIF op='connect' THEN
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
    ELSIF (NOT cfg.trading OR cfg.mode<>'confirm') AND NOT (
          cfg.mode='readonly' AND (op IN ('positions','account','orders','reconcile') OR
            (NOT cfg.trading AND op IN ('signal','refresh','next','signals_on')))) THEN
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
                SELECT COALESCE(jsonb_object_agg(snapshot#>>'{instrument,contract}',true),'{}') INTO seen
                  FROM market_runs WHERE space_id=scope AND mode='signal' AND shown
                    AND snapshot#>>'{instrument,venue}'='Wallet MCP · Walt'
                    AND snapshot#>>'{instrument,mode}'=engine.transport AND period_end_ms=card.period_end_ms
                    AND period_end_ms=floor(extract(epoch FROM clock_timestamp())/3600)*3600000-1;
                symbol := '';
            END IF;
        END IF;
        IF op='signal_rate' THEN
            IF NOT cfg.wallet_policies ? symbol THEN
                RETURN '{"text":"Задай постоянные лимиты для этого контракта через /walt limits. Заявка не подготовлена."}';
            END IF;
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
            p := p||jsonb_build_object('op','signal','symbol',symbol,'seen',seen,'interval','1h');
        END IF;
    ELSE
        RETURN invalid;
    END IF;

    INSERT INTO walt_requests VALUES(jid,attempt_no,scope,p,false);
    UPDATE jobs SET lease_until=now()+interval '30 seconds',reason='walt_pending' WHERE id=jid;
    RETURN queued;
END $$;

CREATE OR REPLACE FUNCTION wallet_chart_reply(src updates,jid bigint,answer jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    card market_runs;
    title text;
    caption text;
    actions jsonb;
    rsi numeric;
    age int;
    cfg walt_settings;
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
        title||E'\nWallet MCP · график недоступен.' END;
    actions := jsonb_build_array(wallet_button(title,'signal_rate',jid,'open'),
        wallet_button('⚡ Следующий сигнал','next',jid),wallet_button('🔄 Обновить график','refresh',jid));
    SELECT * INTO cfg FROM walt_settings WHERE space_id=src.memory_id;
    rsi := walt_amount(card.decision#>>'{indicators,rsi_bps}')/100;
    age := greatest(0,floor((extract(epoch FROM clock_timestamp())*1000-card.period_end_ms)/60000));
    caption := caption||format(E'\nWallet MCP · %s · свеча закрыта %s мин назад.',
                             card.snapshot#>>'{instrument,contract}',age);
    IF rsi IS NOT NULL THEN
        caption := caption||CASE card.decision#>>'{levels,side}'
            WHEN 'long' THEN E'\nЦена закрытия и EMA12 выше EMA26.'
            ELSE E'\nЦена закрытия и EMA12 ниже EMA26.' END||format(' RSI %s.',trim_scale(rsi));
        IF (rsi>=60 AND card.decision#>>'{levels,side}'='long') OR
           (rsi<=40 AND card.decision#>>'{levels,side}'='short') THEN
            caption := caption||' Сильный по фильтру RSI (лонг ≥60, шорт ≤40).';
        END IF;
    END IF;
    IF cfg.mode IS DISTINCT FROM 'confirm' OR NOT cfg.trading THEN
        actions := actions-0;
        caption := caption||E'\nТолько чтение. Подготовка и отправка заявок отключены.';
    ELSIF NOT cfg.wallet_policies ? (card.snapshot#>>'{instrument,contract}') THEN
        actions := actions-0;
        caption := caption||E'\nДля предпросмотра задай лимиты через /walt limits и запроси новый сигнал.';
    END IF;
    UPDATE market_runs SET shown=true WHERE job_id=jid;
    RETURN jsonb_build_object('text',caption,'buttons',actions)||
        CASE WHEN answer ? 'material' THEN jsonb_build_object('material',answer->'material') ELSE '{}' END;
END $$;

CREATE OR REPLACE FUNCTION summary_before_clarification(scope bigint,jid bigint,p jsonb,r jsonb,fixture boolean)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    analysis jsonb;
    limits jsonb;
    personal text;
BEGIN
    IF p->'outlook' IS DISTINCT FROM 'true'::jsonb OR p->>'op' IS DISTINCT FROM 'positions' THEN
        RETURN summary_before_outlook(scope,jid,p,r,fixture);
    END IF;
    SELECT u.event->'market_outlook',s.wallet_policies->(p->>'symbol') INTO STRICT analysis,limits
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

INSERT INTO atlas_migrations(version) VALUES(74);
\endif
COMMIT;
