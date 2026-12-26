BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=69) AS installed \gset
\if :installed
\else

-- A conversation can be erased while an order is still in flight. Its
-- settlement and protection must outlive the generation of the original job.
CREATE FUNCTION walt_outstanding(scope bigint) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT FROM walt_intents i LEFT JOIN walt_protection g ON g.entry_id=i.job_id
      WHERE i.space_id=scope AND (i.state IN ('accepted','unknown') OR g.state<>'closed'))
$$;

CREATE TABLE walt_order_choices (
    review_id bigint NOT NULL REFERENCES jobs,
    choice integer NOT NULL CHECK (choice BETWEEN 1 AND 8),
    intent_id bigint NOT NULL REFERENCES walt_intents ON DELETE CASCADE,
    evidence jsonb NOT NULL,
    expires_at timestamptz NOT NULL DEFAULT clock_timestamp()+interval '3 minutes',
    PRIMARY KEY (review_id,choice)
);
ALTER TABLE walt_intents ADD COLUMN warned_unknown boolean NOT NULL DEFAULT false;

CREATE OR REPLACE FUNCTION walt_erase() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM walt_requests WHERE space_id=NEW.id;
    IF NOT walt_outstanding(NEW.id) THEN
        DELETE FROM walt_settings WHERE space_id=NEW.id;
        RETURN NEW;
    END IF;

    DELETE FROM walt_order_choices c USING walt_intents i
        WHERE i.space_id=NEW.id AND c.intent_id=i.job_id;
    -- A pending urgent alert is operational data, even when /forget races
    -- with the Telegram sender in the same project.
    UPDATE updates u SET memory_data=false FROM jobs j JOIN outbox x ON x.job_id=j.id
      WHERE (j.bot_id,j.update_id)=(u.bot_id,u.update_id) AND u.memory_id=NEW.id
        AND j.reason='walt_risk' AND x.kind='local.sendMessage' AND x.delivery_after IS NOT NULL;
    DELETE FROM walt_previews WHERE space_id=NEW.id;
    DELETE FROM walt_watches WHERE space_id=NEW.id;
    DELETE FROM walt_strategy WHERE space_id=NEW.id;
    DELETE FROM wallet_notifications WHERE space_id=NEW.id;
    UPDATE walt_settings SET trading=false,login_job=NULL,login_until=NULL,login_trade=false,
        mode=CASE WHEN mode IN ('confirm','auto') THEN 'readonly' ELSE mode END,
        version=version+1 WHERE space_id=NEW.id;
    RETURN NEW;
END $$;

-- Only an existing session for this exact owner, topic, project and profile
-- may follow a memory reset. Never carry a pending login or approval across.
CREATE FUNCTION walt_session_generation(b bigint,o bigint,scope bigint,gen bigint,connected boolean)
RETURNS bigint LANGUAGE sql STABLE AS $$
    SELECT COALESCE((SELECT m.generation FROM memory_spaces m
      JOIN walt_settings s ON s.space_id=m.id AND s.mode='readonly' AND NOT s.trading
      JOIN topics t USING(bot_id,owner_id,topic_id,project)
      JOIN chat_profiles p ON p.bot_id=b AND p.owner_id=o AND p.profile->>'id'=m.provider_id::text
      JOIN walt_executors e ON e.pid=pg_backend_pid() AND e.connected_space=m.id
        AND (e.bot_id,e.owner_id)=(b,o)
      WHERE connected AND m.id=scope AND (m.bot_id,m.owner_id)=(b,o)
        AND m.generation>gen AND walt_outstanding(scope)),gen)
$$;

CREATE FUNCTION walt_monitor_notice(scope bigint,body text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    m memory_spaces;
    incoming bigint := -nextval('scheduled_update_ids');
    jid bigint;
BEGIN
    SELECT * INTO STRICT m FROM memory_spaces WHERE id=scope;
    INSERT INTO updates(bot_id,owner_id,topic_id,update_id,event)
      VALUES(m.bot_id,m.owner_id,m.topic_id,incoming,jsonb_build_object('kind','walt_risk',
          'topic_id',m.topic_id,'update_id',incoming));
    INSERT INTO jobs(bot_id,update_id,fast,state,reason)
      VALUES(m.bot_id,incoming,true,'succeeded','walt_risk') RETURNING id INTO jid;
    INSERT INTO outbox(job_id,kind,payload) VALUES(jid,'local.sendMessage',
        jsonb_strip_nulls(jsonb_build_object('chat_id',m.owner_id,'message_thread_id',NULLIF(m.topic_id,0),'text',body)));
    INSERT INTO external_operations VALUES(jid,'local.sendMessage',NULL,'pending');
END $$;

-- Secrets are process-local. Do not silently resume an OAuth grant on startup.
ALTER FUNCTION walt_start(bigint,bigint) RENAME TO walt_start_before_monitor;
CREATE FUNCTION walt_start(b bigint,o bigint) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    m memory_spaces;
    body text;
BEGIN
    IF NOT walt_start_before_monitor(b,o) THEN
        RETURN false;
    END IF;
    FOR m IN SELECT * FROM memory_spaces WHERE bot_id=b AND owner_id=o AND walt_outstanding(id) LOOP
        body := '⚠️ После перезапуска сверка приостановлена. Проверь заявки и защиту в Wallet. '||
                'Для продолжения подключи тот же субсчёт в исходном проекте через /walt readonly. Новые входы запрещены.';
        IF NOT EXISTS (SELECT FROM walt_intents WHERE space_id=m.id AND live) THEN
            body := 'ДЕМО · '||replace(body,'/walt readonly','/walt connect');
        END IF;
        PERFORM walt_monitor_notice(m.id,body);
    END LOOP;
    RETURN true;
END $$;

ALTER FUNCTION walt_blocked(bigint,bigint) RENAME TO walt_protection_blocked;
CREATE FUNCTION walt_blocked(b bigint,o bigint) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT walt_protection_blocked(b,o) OR EXISTS (
        SELECT FROM walt_intents i JOIN memory_spaces m ON m.id=i.space_id
        JOIN walt_settings s ON s.space_id=m.id
        WHERE (m.bot_id,m.owner_id)=(b,o) AND (i.state IN ('unknown','accepted')
          OR (s.mode IN ('off','paper') AND walt_outstanding(m.id))))
$$;

CREATE INDEX walt_settlement_due ON walt_intents(space_id,checked_at)
    WHERE state IN ('unknown','accepted','partially_filled');

CREATE OR REPLACE FUNCTION walt_due(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('symbol',i.symbol) FROM walt_intents i
      JOIN walt_settings s ON s.space_id=i.space_id
      JOIN walt_executors e ON e.bot_id=b AND e.owner_id=o AND e.pid=pg_backend_pid()
      LEFT JOIN walt_protection g ON g.entry_id=i.job_id
      WHERE i.space_id=walt_scope(b,o,input) AND s.mode IN ('readonly','confirm','auto')
        AND e.connected_space=i.space_id AND i.live=(e.transport='direct')
        AND ((i.state IN ('unknown','accepted') AND NOT i.arguments ? 'positionId'
              AND (i.checked_at IS NULL OR i.checked_at<=now()-interval '5 seconds'))
          OR (g.state<>'closed' AND (g.checked_at IS NULL OR g.checked_at<=now()-interval '5 seconds'
              OR (g.state='active' AND g.valid_until<=now()))))
      ORDER BY COALESCE(g.checked_at,i.checked_at) NULLS FIRST,i.job_id LIMIT 1
$$;

-- Every update, including delayed fills, uses the same exact receipt,
-- contract and position checks. Never replace a known fill by a missing row.
CREATE FUNCTION walt_settle(item walt_intents,snap jsonb) RETURNS walt_intents LANGUAGE plpgsql AS $$
DECLARE
    matched jsonb;
    pos jsonb;
    outcome text := 'unknown';
    qualified boolean := false;
BEGIN
    IF item.order_id IS NOT NULL AND walt_projection(snap,item.symbol) IS NOT NULL
       AND COALESCE(snap#>>'{contract,contract_id}',snap#>>'{contract,id}')=item.arguments->>'contractId'
       AND (SELECT count(*) FROM jsonb_array_elements(snap->'orders') x WHERE x->>'order_id'=item.order_id)=1 THEN
        SELECT x INTO matched FROM jsonb_array_elements(snap->'orders') x
          WHERE x->>'order_id'=item.order_id AND x->>'contract_id'=item.arguments->>'contractId'
            AND (NOT x ? 'side' OR x->>'side'=item.arguments->>'side')
            AND (NOT x ? 'category' OR x->>'category'='open');
        IF matched->>'status' IN ('pending','processing','processed') THEN
            outcome := 'accepted';
        ELSIF matched->>'status' IN ('failed','canceled') AND NOT matched ? 'position_id'
              AND (NOT matched ? 'filled_base_amount' OR walt_amount(matched->>'filled_base_amount')=0) THEN
            outcome := 'failed';
        ELSIF matched->>'status' IN ('filled','partially_filled') AND
              (SELECT count(*) FROM jsonb_array_elements(snap->'positions') x
                 WHERE x->>'id'=matched->>'position_id')=1 THEN
            SELECT x INTO pos FROM jsonb_array_elements(snap->'positions') x
              WHERE x->>'id'=matched->>'position_id' AND x->>'contract_name'=item.symbol
                AND x->>'side'=item.arguments->>'side' AND x->>'status'='open';
            IF walt_amount(matched->>'filled_price')>0 AND walt_amount(matched->>'filled_base_amount')>0
                AND walt_amount(pos->>'value_base')=walt_amount(matched->>'filled_base_amount')
                AND walt_amount(pos->>'avg_entry_price')=walt_amount(matched->>'filled_price')
                AND walt_amount(matched->>'total_fee_charged')>=0 AND NOT EXISTS (
                    SELECT FROM walt_protection WHERE entry_id=item.job_id AND position_id IS NOT NULL
                      AND position_id<>pos->>'id') THEN
                outcome := matched->>'status';
                qualified := true;
            END IF;
        END IF;
    END IF;
    IF item.state='partially_filled' AND NOT qualified THEN
        RETURN item;
    END IF;

    UPDATE walt_intents SET state=outcome,checked_at=clock_timestamp(),
        volume=CASE WHEN qualified THEN walt_amount(matched->>'filled_base_amount') END,
        price=CASE WHEN qualified THEN walt_amount(matched->>'filled_price') END,
        fee=CASE WHEN qualified THEN walt_amount(matched->>'total_fee_charged') END,
        funding=CASE WHEN qualified THEN walt_amount(pos->>'funding_paid_quote') END,
        pnl=CASE WHEN qualified THEN walt_amount(matched->>'pnl_quote') END
      WHERE job_id=item.job_id RETURNING * INTO item;
    UPDATE external_operations SET state=outcome,external_id=item.order_id
        WHERE job_id=item.job_id AND operation=CASE WHEN item.live THEN 'walt.execute' ELSE 'fixture.walt.execute' END;
    IF qualified THEN
        INSERT INTO walt_protection(entry_id,position_id,target,stop)
          VALUES(item.job_id,pos->>'id',walt_amount(item.arguments->>'takeProfit'),walt_amount(item.arguments->>'stopLoss'))
          ON CONFLICT DO NOTHING;
    END IF;
    RETURN item;
END $$;

CREATE FUNCTION walt_monitor(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    scope bigint := walt_scope(b,o,input);
    item walt_intents;
    direct boolean;
BEGIN
    SELECT e.transport='direct' INTO direct FROM walt_executors e
      JOIN walt_settings s ON s.space_id=e.connected_space AND s.mode IN ('readonly','confirm','auto')
      JOIN memory_spaces m ON m.id=s.space_id AND m.generation=(input->>'generation')::bigint
      WHERE s.space_id=scope AND e.bot_id=b AND e.owner_id=o AND e.pid=pg_backend_pid()
      FOR SHARE OF m,s;
    IF NOT FOUND THEN
        RETURN '{"ok":false}';
    END IF;
    FOR item IN SELECT i.* FROM walt_intents i WHERE i.space_id=scope AND i.symbol=input->>'symbol'
      AND i.live=direct AND NOT i.arguments ? 'positionId'
      AND (i.state IN ('unknown','accepted') OR (i.state='partially_filled' AND EXISTS (
          SELECT FROM walt_protection WHERE entry_id=i.job_id AND state<>'closed'))) FOR UPDATE LOOP
        item := walt_settle(item,input->'snapshot');
        IF item.state='unknown' AND NOT item.warned_unknown THEN
            PERFORM walt_monitor_notice(scope,CASE WHEN direct THEN '' ELSE 'ДЕМО · ' END||
                format('⚠️ Результат заявки #%s (%s) неизвестен. Проверь позицию и защиту в Wallet. '||
                       'Новые входы запрещены. Для сверки отправь /walt reconcile %s.',
                       item.preview_id,item.symbol,item.symbol));
            UPDATE walt_intents SET warned_unknown=true WHERE job_id=item.job_id;
        END IF;
    END LOOP;
    RETURN walt_observe(b,o,input);
END $$;

-- The venue may acknowledge a submission without returning its order id.
-- Even a single plausible fill needs an explicit owner decision. Only show
-- identifiable, previously unlinked orders with independently matched fills.
CREATE FUNCTION walt_candidates(item walt_intents,snap jsonb) RETURNS SETOF jsonb
LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('order_id',x->>'order_id','position_id',p->>'id','status',x->>'status',
        'volume',walt_amount(x->>'filled_base_amount'),'price',walt_amount(x->>'filled_price'))
      FROM jsonb_array_elements(snap->'orders') x JOIN jsonb_array_elements(snap->'positions') p
        ON p->>'id'=x->>'position_id'
      WHERE walt_projection(snap,item.symbol) IS NOT NULL AND item.order_id IS NULL
        AND x->>'order_id' ~ '^[A-Za-z0-9._:-]{1,128}$' AND p->>'id' ~ '^[A-Za-z0-9._:-]{1,128}$'
        AND x->>'contract_id'=item.arguments->>'contractId'
        AND COALESCE(snap#>>'{contract,contract_id}',snap#>>'{contract,id}')=x->>'contract_id'
        AND x->>'status' IN ('filled','partially_filled')
        AND (NOT x ? 'side' OR x->>'side'=item.arguments->>'side')
        AND (NOT x ? 'category' OR x->>'category'='open')
        AND p->>'contract_name'=item.symbol AND p->>'side'=item.arguments->>'side' AND p->>'status'='open'
        AND walt_amount(x->>'filled_price')>0 AND walt_amount(x->>'filled_base_amount')>0
        AND walt_amount(p->>'value_base')=walt_amount(x->>'filled_base_amount')
        AND walt_amount(p->>'avg_entry_price')=walt_amount(x->>'filled_price')
        AND walt_amount(x->>'total_fee_charged')>=0
        AND (SELECT count(*) FROM jsonb_array_elements(snap->'orders') y WHERE y->>'order_id'=x->>'order_id')=1
        AND (SELECT count(*) FROM jsonb_array_elements(snap->'positions') y WHERE y->>'id'=p->>'id')=1
        AND NOT EXISTS (SELECT FROM walt_intents i WHERE i.order_id=x->>'order_id')
        AND NOT EXISTS (SELECT FROM walt_protection g WHERE g.position_id=p->>'id')
      ORDER BY x->>'order_id' LIMIT 8
$$;

CREATE OR REPLACE FUNCTION walt_reconcile_entry(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    jid bigint := (input->>'job')::bigint;
    snap jsonb := input->'snapshot';
    item walt_intents;
    plan jsonb;
    picked jsonb;
    listing text;
    prefix text := E'ДЕМО · сверка Walt\n';
BEGIN
    SELECT i.* INTO item FROM walt_requests r JOIN jobs j ON j.id=r.job_id
      JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation AND m.id=r.space_id
      JOIN walt_intents i ON i.space_id=m.id
      JOIN walt_executors e ON e.bot_id=b AND e.owner_id=o AND e.pid=pg_backend_pid()
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.state='running' AND r.attempt=j.attempt
        AND r.started AND i.live=(e.transport='direct') AND i.state IN ('unknown','accepted')
        AND (i.job_id=jid OR (r.proposal->>'op'='reconcile' AND r.proposal->>'symbol'=i.symbol))
        AND NOT i.arguments ? 'positionId' FOR UPDATE OF i;
    IF NOT FOUND THEN
        RETURN '{"error":"unavailable"}';
    END IF;
    SELECT proposal INTO STRICT plan FROM walt_requests WHERE job_id=jid;
    IF plan ? 'binding' THEN
        SELECT c.evidence INTO picked FROM walt_order_choices c
          JOIN walt_candidates(item,snap) candidate ON c.evidence=candidate
          WHERE c.intent_id=item.job_id AND c.expires_at>clock_timestamp()
            AND c.review_id=(plan#>>'{binding,0}')::bigint AND c.choice=(plan#>>'{binding,1}')::int
          FOR UPDATE OF c;
        DELETE FROM walt_order_choices WHERE intent_id=item.job_id;
        IF picked IS NULL THEN
            RETURN '{"report":"Сверка устарела или данные изменились. Привязка отменена. Повтори /walt reconcile."}';
        END IF;
        UPDATE walt_intents SET order_id=picked->>'order_id' WHERE job_id=item.job_id AND order_id IS NULL
          RETURNING * INTO STRICT item;
    END IF;

    item := walt_settle(item,snap);
    IF item.order_id IS NULL AND plan->>'op'='reconcile' THEN
        DELETE FROM walt_order_choices WHERE intent_id=item.job_id OR expires_at<=clock_timestamp();
        INSERT INTO walt_order_choices(review_id,choice,intent_id,evidence)
          SELECT jid,n,item.job_id,candidate FROM walt_candidates(item,snap) WITH ORDINALITY AS options(candidate,n);
        SELECT string_agg(format(E'Заявка %s · позиция %s · %s по %s\n/walt bind %s %s',
               evidence->>'order_id',evidence->>'position_id',evidence->>'volume',evidence->>'price',jid,choice),
               E'\n' ORDER BY choice) INTO listing FROM walt_order_choices WHERE review_id=jid;
        listing := COALESCE(E'\nСверь ID в Wallet. Подтверди только свою заявку в течение 3 минут. Команда привяжет её без повторной отправки.\n'||listing,
                            E'\nНет подтверждённых совпадений. Проверь историю и защиту в Wallet. Повтори /walt reconcile позже.');
    ELSIF item.order_id IS NULL THEN
        listing := E'\nПроверь защиту в Wallet. Для выбора заявки выполни /walt reconcile.';
    END IF;
    RETURN jsonb_build_object('report',prefix||walt_result(item)||COALESCE(listing,''));
END $$;

-- Starting OAuth revokes the existing grant before a replacement is ready.
-- A stale heartbeat from a stopped executor must not prevent recovery.
CREATE FUNCTION walt_reconnect_warning(scope bigint) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT 'Повторный вход остановит контроль заявок и защиты до завершения авторизации. '||
           'Текущее подключение сохранено. Для смены доступа сначала отправь /walt disconnect confirm.'
      FROM walt_executors e JOIN memory_spaces m ON (m.bot_id,m.owner_id,m.id)=
          (e.bot_id,e.owner_id,e.connected_space)
      JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
      WHERE m.id=scope AND walt_outstanding(scope)
$$;

ALTER FUNCTION walt_submit(updates,bigint,integer) RENAME TO walt_submit_before_monitor;
CREATE FUNCTION walt_submit(src updates,jid bigint,attempt_no integer) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    words text[] := regexp_split_to_array(btrim(src.event->>'text'),' +');
    pair text;
    reply text;
BEGIN
    IF src.event->>'kind'='text' AND (words[2]='connect' OR (words[2]='mode' AND words[3]='readonly')) THEN
        reply := walt_reconnect_warning(src.memory_id);
        IF reply IS NOT NULL THEN
            RETURN reply;
        END IF;
    END IF;
    IF src.event->>'kind'='text' AND words[2]='bind' THEN
        SELECT i.symbol INTO pair FROM walt_order_choices c JOIN walt_intents i ON i.job_id=c.intent_id
          JOIN walt_executors e ON (e.bot_id,e.owner_id,e.connected_space)=(src.bot_id,src.owner_id,i.space_id)
          WHERE i.space_id=src.memory_id AND i.live=(e.transport='direct') AND i.state='unknown'
            AND i.order_id IS NULL AND c.expires_at>clock_timestamp() AND c.review_id::text=words[3]
            AND c.choice::text=words[4] AND cardinality(words)=4 AND words[1]='/walt'
            AND NOT src.event ? 'assistant_action';
        IF NOT FOUND THEN
            RETURN 'Нет действующего выбора. Для сверки выполни /walt reconcile.';
        END IF;
        src.event := jsonb_set(src.event,'{text}',to_jsonb('/walt reconcile '||pair));
        reply := walt_submit_before_monitor(src,jid,attempt_no);
        IF reply IS NULL THEN
            UPDATE walt_requests SET proposal=proposal||jsonb_build_object('binding',words[3:4]) WHERE job_id=jid;
        END IF;
        RETURN reply;
    END IF;
    IF src.event->>'kind'='text' AND walt_outstanding(src.memory_id)
       AND (words[2]='disconnect' OR (words[2]='mode' AND words[3] IN ('off','paper'))) THEN
        IF words[cardinality(words)] IS DISTINCT FROM 'confirm' THEN
            RETURN 'Отключение остановит контроль заявок и защиты. Позиции не закроются. Чтобы подтвердить, отправь /walt disconnect confirm.';
        END IF;
        src.event := jsonb_set(src.event,'{text}','"/walt disconnect"');
    END IF;
    RETURN walt_submit_before_monitor(src,jid,attempt_no);
END $$;

ALTER FUNCTION wallet_dispatch(updates,bigint,integer,boolean) RENAME TO wallet_dispatch_before_monitor;
CREATE FUNCTION wallet_dispatch(src updates,jid bigint,attempt_no integer,live boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    line text := src.event->>'text';
    body text;
BEGIN
    IF src.event->>'kind'='text' AND (line ~ '^/walt bind( |$)' OR line IN
         ('/walt readonly','/walt disconnect confirm') OR line ~ '^/walt reconcile( [A-Z0-9]{1,15}-USDC)?$') THEN
        IF line='/walt readonly' THEN
            src.event := jsonb_set(src.event,'{text}','"/walt connect"');
        ELSIF line='/walt disconnect confirm' AND NOT walt_outstanding(src.memory_id) THEN
            src.event := jsonb_set(src.event,'{text}','"/walt disconnect"');
        END IF;
        IF NOT EXISTS (SELECT FROM walt_executors e WHERE e.bot_id=src.bot_id AND e.owner_id=src.owner_id
                       AND e.transport=CASE WHEN live THEN 'direct' ELSE 'fixture' END) THEN
            RETURN '{"text":"Проверь подключение Wallet MCP."}';
        END IF;
        body := walt_submit(src,jid,attempt_no);
        IF body IS NOT NULL THEN
            RETURN jsonb_build_object('text',body);
        END IF;
        UPDATE walt_requests SET proposal=proposal||'{"wallet":true}' WHERE job_id=jid;
        RETURN '{"queued":true}';
    END IF;
    IF (line='/walt disconnect' OR EXISTS (SELECT FROM buttons WHERE reserved_by=jid AND action='mcp_walt'
           AND selection->>'op'='disconnect')) AND walt_outstanding(src.memory_id) THEN
        RETURN '{"text":"Отключение остановит контроль заявок и защиты. Позиции не закроются. Подтверди командой /walt disconnect confirm."}';
    END IF;
    RETURN wallet_dispatch_before_monitor(src,jid,attempt_no,live);
END $$;

INSERT INTO atlas_migrations(version) VALUES(69);
\endif
COMMIT;
