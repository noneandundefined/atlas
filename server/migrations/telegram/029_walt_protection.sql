BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=29) AS installed \gset
\if :installed
\else

-- An opening fill and an amendment share the one-use approval and durable
-- intent machinery. An amendment is never counted as another fill.
ALTER TABLE walt_intents DROP CONSTRAINT walt_intents_state_check;
ALTER TABLE walt_intents ADD CHECK (state IN
    ('unknown','accepted','filled','partially_filled','failed','protected'));

CREATE TABLE walt_protection (
    entry_id bigint PRIMARY KEY REFERENCES walt_intents ON DELETE CASCADE,
    position_id text,
    target numeric NOT NULL CHECK (target>0),
    stop numeric NOT NULL CHECK (stop>0),
    state text NOT NULL DEFAULT 'pending' CHECK (state IN ('pending','active','unsafe','closed')),
    checked_at timestamptz,
    valid_until timestamptz,
    problem text
);
CREATE INDEX walt_protection_due ON walt_protection(checked_at) WHERE state<>'closed';

INSERT INTO walt_protection(entry_id,target,stop)
    SELECT job_id,walt_amount(arguments->>'takeProfit'),walt_amount(arguments->>'stopLoss')
      FROM walt_intents WHERE state IN ('filled','partially_filled');

CREATE FUNCTION walt_leg_expiry(leg jsonb) RETURNS timestamptz LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN leg->>'expires_at_ms' ~ '^[0-9]{13}$'
        THEN 'epoch'::timestamptz+(leg->>'expires_at_ms')::bigint*interval '1 millisecond' END
$$;

CREATE FUNCTION walt_leg_issue(leg jsonb,expected numeric,volume numeric,stamp timestamptz)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE
        WHEN leg IS NULL THEN 'отсутствует'
        WHEN leg->>'status' IN ('canceled','cancelled') THEN 'отменён'
        WHEN leg->>'status' IS DISTINCT FROM 'active' THEN 'неактивен'
        WHEN walt_leg_expiry(leg) IS NULL THEN 'срок неизвестен'
        WHEN walt_leg_expiry(leg)<=stamp THEN 'срок истёк'
        WHEN COALESCE(walt_amount(leg->>'trigger_price'),0)<=0 THEN 'цена неизвестна'
        WHEN expected IS NOT NULL AND walt_amount(leg->>'trigger_price')<>expected THEN 'уровень изменён'
        WHEN COALESCE(volume,0)<=0 OR walt_amount(leg->>'base_amount') IS DISTINCT FROM volume THEN 'объём не совпадает'
    END
$$;

CREATE FUNCTION walt_leg_text(leg jsonb,volume numeric) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT concat_ws(' · ',walt_amount(leg->>'trigger_price')::text,
        walt_leg_issue(leg,NULL,volume,statement_timestamp()),
        'до '||to_char(walt_leg_expiry(leg) AT TIME ZONE 'UTC','DD.MM.YYYY HH24:MI:SS')||' UTC')
$$;

-- Check the active grant's original data scope before polling and again at
-- commit. A scheduled read may never switch to a different project.
CREATE FUNCTION walt_scope(b bigint,o bigint,input jsonb) RETURNS bigint LANGUAGE sql STABLE AS $$
    SELECT m.id FROM memory_spaces m
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON p.bot_id=b AND p.owner_id=o AND p.profile->>'id'=m.provider_id::text
      JOIN walt_executors e ON e.bot_id=b AND e.owner_id=o AND e.pid=pg_backend_pid()
      WHERE m.id=(input->>'space')::bigint AND m.generation=(input->>'generation')::bigint
        AND m.bot_id=b AND m.owner_id=o AND e.ceiling IN ('readonly','confirm','auto')
$$;

CREATE FUNCTION walt_due(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('symbol',i.symbol) FROM walt_protection g
      JOIN walt_intents i ON i.job_id=g.entry_id JOIN walt_settings s ON s.space_id=i.space_id
      WHERE i.space_id=walt_scope(b,o,input) AND s.mode IN ('readonly','confirm','auto')
        AND g.state<>'closed' AND (g.checked_at IS NULL OR g.checked_at<=now()-interval '5 seconds'
            OR (g.state='active' AND g.valid_until<=now()))
      ORDER BY g.checked_at NULLS FIRST,g.entry_id LIMIT 1
$$;

CREATE FUNCTION walt_blocked(b bigint,o bigint) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT FROM walt_protection g JOIN walt_intents i ON i.job_id=g.entry_id
      JOIN memory_spaces m ON m.id=i.space_id AND m.bot_id=b AND m.owner_id=o
      WHERE g.state<>'closed' AND (g.state<>'active' OR g.valid_until IS NULL OR g.valid_until<=clock_timestamp()
          OR g.checked_at IS NULL OR g.checked_at<clock_timestamp()-interval '15 seconds'))
$$;

-- One urgent outbox event per incident, independent of the model, ordinary
-- queue and quiet hours. No network call takes place in this transaction.
CREATE FUNCTION walt_risk(scope bigint,pair text,problem text,tp numeric,sl numeric)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    m memory_spaces;
    incoming bigint := -nextval('scheduled_update_ids');
    jid bigint;
    body text;
BEGIN
    SELECT * INTO STRICT m FROM memory_spaces WHERE id=scope;
    INSERT INTO updates(bot_id,owner_id,topic_id,update_id,event,memory_data)
      VALUES(m.bot_id,m.owner_id,m.topic_id,incoming,jsonb_build_object('kind','walt_risk',
             'topic_id',m.topic_id,'update_id',incoming),true);
    INSERT INTO jobs(bot_id,update_id,fast,state,reason)
      VALUES(m.bot_id,incoming,true,'succeeded','walt_risk') RETURNING id INTO jid;
    body := format(E'🚨 ДЕМО · защита %s не подтверждена\n%s\nНовые входы запрещены. Позиция автоматически не закрывается.\nПроверь /walt positions и доступ. Для предпросмотра с правами perps.trade — /walt protect %s %s %s',
        pair,problem,pair,tp,sl);
    INSERT INTO outbox(job_id,kind,payload) VALUES(jid,'local.sendMessage',
        jsonb_strip_nulls(jsonb_build_object('chat_id',m.owner_id,'message_thread_id',NULLIF(m.topic_id,0),'text',body)));
    INSERT INTO external_operations VALUES(jid,'local.sendMessage',NULL,'pending');
END $$;

CREATE FUNCTION walt_observe(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    scope bigint := walt_scope(b,o,input);
    pair text := input->>'symbol';
    snap jsonb := input->'snapshot';
    g walt_protection;
    entry walt_intents;
    pos jsonb;
    tp jsonb;
    sl jsonb;
    size numeric;
    stamp timestamptz := clock_timestamp();
    valid boolean := walt_projection(snap,pair) IS NOT NULL;
    issue text;
    expiry timestamptz;
BEGIN
    IF scope IS NULL THEN
        RETURN '{"ok":false}';
    END IF;
    FOR g IN SELECT guard.* FROM walt_protection guard JOIN walt_intents i ON i.job_id=guard.entry_id
        WHERE i.space_id=scope AND i.symbol=pair AND guard.state<>'closed' FOR UPDATE OF guard LOOP
        SELECT * INTO STRICT entry FROM walt_intents WHERE job_id=g.entry_id;
        IF valid AND g.position_id IS NULL THEN
            SELECT x->>'position_id' INTO g.position_id FROM jsonb_array_elements(snap->'orders') x
              WHERE x->>'order_id'=entry.order_id::text AND x->>'contract_id'=entry.arguments->>'contractId';
        END IF;
        pos := NULL;
        expiry := NULL;
        IF valid AND (SELECT count(*) FROM jsonb_array_elements(snap->'positions') x
            WHERE x->>'id'=g.position_id AND x->>'contract_name'=pair)=1 THEN
            SELECT x INTO pos FROM jsonb_array_elements(snap->'positions') x
              WHERE x->>'id'=g.position_id AND x->>'contract_name'=pair;
        END IF;
        IF pos->>'status'='closed' THEN
            UPDATE walt_protection SET state='closed',checked_at=stamp,problem=NULL,valid_until=NULL
              WHERE entry_id=g.entry_id;
            CONTINUE;
        END IF;
        IF pos->>'status' IS DISTINCT FROM 'open' OR pos->>'side' IS DISTINCT FROM entry.arguments->>'side' THEN
            issue := 'Нет свежих подтверждённых данных позиции.';
        ELSE
            tp := pos#>'{auto_close,take_profit}';
            sl := pos#>'{auto_close,stop_loss}';
            size := walt_amount(pos->>'value_base');
            issue := NULLIF(concat_ws(' · ','SL — '||walt_leg_issue(sl,g.stop,size,stamp),
                                             'TP — '||walt_leg_issue(tp,g.target,size,stamp)),'');
            expiry := least(walt_leg_expiry(tp),walt_leg_expiry(sl));
        END IF;
        UPDATE walt_protection SET position_id=g.position_id,checked_at=stamp,valid_until=expiry,
            state=CASE WHEN issue IS NULL THEN 'active' ELSE 'unsafe' END,problem=issue
            WHERE entry_id=g.entry_id;
        IF issue IS NOT NULL AND g.state<>'unsafe' THEN
            UPDATE walt_previews SET state='expired' WHERE space_id=scope AND state='waiting_approval'
                AND NOT proposal ? 'protect';
            PERFORM walt_risk(scope,pair,issue,g.target,g.stop);
        END IF;
    END LOOP;
    RETURN '{"ok":true}';
END $$;

ALTER FUNCTION walt_submit(updates,bigint,int) RENAME TO walt_submit_v28;
CREATE FUNCTION walt_submit(src updates,jid bigint,attempt_no int) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    words text[] := regexp_split_to_array(btrim(src.event->>'text'),' +');
    cfg walt_settings;
    listing text;
BEGIN
    IF src.event->>'kind'='text' AND words[2]='protect' THEN
        IF cardinality(words)<>5 OR words[3] !~ '^[A-Z0-9]{1,15}-USDC$'
            OR COALESCE(walt_amount(words[4]),0)<=0 OR COALESCE(walt_amount(words[5]),0)<=0 THEN
            RETURN 'Укажи цель и стоп. Пример — /walt protect BTC-USDC 105000 98000.';
        END IF;
        SELECT * INTO cfg FROM walt_settings WHERE space_id=src.memory_id FOR UPDATE;
        IF NOT FOUND OR NOT cfg.trading OR cfg.mode NOT IN ('confirm','auto') OR NOT EXISTS (
            SELECT FROM walt_executors e JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
              WHERE e.bot_id=src.bot_id AND e.owner_id=src.owner_id AND e.ceiling IN ('confirm','auto')
                AND e.checked_at>now()-interval '45 seconds') THEN
            RETURN 'Для изменения защиты нужны отдельный доступ perps.trade и режим confirm.';
        END IF;
        INSERT INTO walt_requests VALUES(jid,attempt_no,cfg.space_id,jsonb_build_object(
            'space',cfg.space_id,'op','preview','protect',true,'symbol',words[3],
            'target',words[4],'stop',words[5],'version',cfg.version,'generation',src.memory_generation),false);
        UPDATE jobs SET lease_until=now()+interval '12 seconds',reason='walt_pending' WHERE id=jid;
        RETURN NULL;
    END IF;
    listing := walt_submit_v28(src,jid,attempt_no);
    IF src.event->>'kind'='text' AND (words[2] IS NULL OR words[2]='help') THEN
        RETURN listing||E'\n/walt protect BTC-USDC 105000 98000 · предпросмотр защиты';
    END IF;
    RETURN listing;
END $$;

ALTER FUNCTION walt_check(bigint,bigint,jsonb) RENAME TO walt_entry_check;
CREATE FUNCTION walt_check(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    p jsonb;
    snap jsonb := input->'snapshot';
    quote jsonb;
    cfg walt_settings;
    pos jsonb;
    origin walt_intents;
    tp numeric;
    sl numeric;
    mark numeric;
    direction int;
    size numeric;
    fee numeric;
    risk numeric;
    tick numeric := walt_amount(snap#>>'{contract,tick_size}');
    rate numeric := walt_amount(snap#>>'{contract,taker_fee_rate}');
    deny jsonb := '{"error":"invalid_protection"}';
BEGIN
    SELECT proposal INTO p FROM walt_requests WHERE job_id=(input->>'job')::bigint AND started;
    IF NOT p ? 'protect' THEN
        IF walt_blocked(b,o) THEN
            RETURN '{"error":"unprotected"}';
        END IF;
        RETURN walt_entry_check(b,o,input);
    END IF;

    -- walt_gate has already locked this grant, job, topic and policy. A
    -- repair cannot increase exposure and must refer to one exact pos.
    SELECT * INTO cfg FROM walt_settings WHERE space_id=(p->>'space')::bigint;
    quote := walt_projection(snap,p->>'symbol');
    IF NOT FOUND OR cfg.policy->>'symbol' IS DISTINCT FROM p->>'symbol'
       OR quote IS NULL OR (quote->>'issues')::int<>0 OR snap#>>'{readiness,ready}' IS DISTINCT FROM 'true'
       OR (quote->>'age')::numeric>COALESCE(walt_amount(cfg.policy->>'age'),0)
       OR COALESCE(tick,0)<=0 OR COALESCE(rate,-1)<0 OR (quote->>'active')::int<>0
       OR (SELECT count(*) FROM jsonb_array_elements(snap->'positions') x
            WHERE x->>'contract_name'=p->>'symbol' AND x->>'status'='open')<>1 THEN
        RETURN deny;
    END IF;
    SELECT x INTO pos FROM jsonb_array_elements(snap->'positions') x
      WHERE x->>'contract_name'=p->>'symbol' AND x->>'status'='open';
    SELECT i.* INTO origin FROM walt_intents i JOIN walt_protection g ON g.entry_id=i.job_id
      WHERE i.space_id=cfg.space_id AND i.symbol=p->>'symbol' AND g.position_id=pos->>'id'
        AND g.state<>'closed' AND i.arguments->>'side'=pos->>'side'
        AND i.arguments->>'contractId'=snap#>>'{contract,contract_id}';
    IF NOT FOUND THEN
        RETURN deny;
    END IF;

    mark := (quote->>'mark')::numeric;
    tp := walt_amount(p->>'target');
    sl := walt_amount(p->>'stop');
    size := walt_amount(pos->>'value_base');
    direction := CASE pos->>'side' WHEN 'long' THEN 1 WHEN 'short' THEN -1 END;
    IF COALESCE(mark,0)<=0 OR COALESCE(size,0)<=0 OR COALESCE(tp,0)<=0 OR COALESCE(sl,0)<=0
        OR direction IS NULL OR (tp-mark)*direction<=0 OR (mark-sl)*direction<=0
        OR mod(tp,tick)<>0 OR mod(sl,tick)<>0 THEN
        RETURN deny;
    END IF;
    fee := ceil(sl*size*rate*100000000)/100000000;
    risk := ceil(abs(mark-sl)*size*100000000)/100000000+fee;
    IF risk>COALESCE(walt_amount(cfg.policy->>'risk'),0) OR risk>=walt_amount(origin.arguments->>'margin') THEN
        RETURN deny;
    END IF;
    RETURN jsonb_build_object('version',cfg.version,'fee',trim_scale(fee),'risk',trim_scale(risk),
        'mark',mark::text,'side',pos->>'side','previous',pos->'auto_close',
        'arguments',jsonb_build_object('contractId',snap#>'{contract,contract_id}',
           'positionId',pos->>'id','volume',size::text,'takeProfit',tp::text,'stopLoss',sl::text));
END $$;

ALTER FUNCTION walt_preview(bigint,bigint,jsonb,jsonb) RENAME TO walt_preview_v28;
CREATE FUNCTION walt_preview(scope bigint,jid bigint,p jsonb,r jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    reply jsonb := walt_preview_v28(scope,jid,p,r);
    args jsonb := r->'arguments';
    body text;
    deadline timestamptz;
BEGIN
    IF NOT p ? 'protect' OR NOT reply ? 'buttons' THEN
        RETURN reply;
    END IF;
    SELECT expires_at INTO STRICT deadline FROM walt_previews WHERE job_id=jid;
    body := format(E'ДЕМО · изменение защиты #%s · политика v%s\n%s %s · объём %s · mark %s USDC\nЦель %s · стоп %s\nРасчёт комиссии на стопе %s · риск от mark %s USDC\nМеняются оба уровня для всей позиции. До %s UTC.',
        jid,r->>'version',p->>'symbol',r->>'side',args->>'volume',r->>'mark',
        args->>'takeProfit',args->>'stopLoss',r->>'fee',r->>'risk',
        to_char(deadline AT TIME ZONE 'UTC','DD.MM HH24:MI:SS'));
    IF r ? 'renewed' THEN
        body := E'Предпросмотр устарел или изменились условия.\n'||body;
    END IF;
    body := body||CASE WHEN r ? 'app_required' THEN E'\nТребуется подтверждение в Walt · waiting_approval.'
                       ELSE E'\nПодтверди изменение на эмуляторе.' END;
    RETURN reply||jsonb_build_object('text',body);
END $$;

ALTER FUNCTION walt_summary(bigint,bigint,jsonb,jsonb,boolean) RENAME TO walt_summary_v28;
CREATE FUNCTION walt_summary(scope bigint,jid bigint,p jsonb,r jsonb,fixture boolean)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    body text;
    details text;
BEGIN
    IF r->>'error'='unprotected' THEN
        RETURN 'ДЕМО · вход запрещён. Проверь защиту открытых позиций через /walt positions.';
    ELSIF r->>'error'='invalid_protection' THEN
        RETURN 'ДЕМО · изменение защиты запрещено. Проверь позицию, уровни, срок цены и лимит риска.';
    END IF;
    body := walt_summary_v28(scope,jid,p,r,fixture);
    IF p->>'op'='positions' AND NOT r ? 'error' AND walt_projection(r->'snapshot',p->>'symbol') IS NOT NULL THEN
        SELECT string_agg(format(E'%s\nTP %s\nSL %s',x->>'contract_name',
            walt_leg_text(x#>'{auto_close,take_profit}',walt_amount(x->>'value_base')),
            walt_leg_text(x#>'{auto_close,stop_loss}',walt_amount(x->>'value_base'))),E'\n')
        INTO details FROM jsonb_array_elements(r#>'{snapshot,positions}') x
          WHERE x->>'status'='open' AND x->>'contract_name' ~ '^[A-Z0-9]{1,15}-USDC$';
        IF details IS NOT NULL THEN
            body := left(body,2450)||E'\n\nЗащита по данным Walt\n'||left(details,1400);
        END IF;
    END IF;
    RETURN body;
END $$;

ALTER FUNCTION walt_result(walt_intents) RENAME TO walt_result_v28;
CREATE FUNCTION walt_result(item walt_intents) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN item.arguments ? 'positionId' THEN
        format(E'#%s · %s · защита %s\nTP %s · SL %s · объём %s\n%s UTC · операция %s',
            item.preview_id,item.symbol,CASE WHEN item.state='protected' THEN 'подтверждена'
                ELSE 'не подтверждена. Проверь /walt reconcile' END,
            item.arguments->>'takeProfit',item.arguments->>'stopLoss',item.arguments->>'volume',
            to_char(item.submitted_at AT TIME ZONE 'UTC','DD.MM.YYYY HH24:MI:SS'),item.order_id)
        ELSE walt_result_v28(item) END
$$;

ALTER FUNCTION walt_reconcile(bigint,bigint,jsonb) RENAME TO walt_reconcile_entry;
CREATE FUNCTION walt_reconcile(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    jid bigint := (input->>'job')::bigint;
    item walt_intents;
    snap jsonb := input->'snapshot';
    pos jsonb;
    args jsonb;
    size numeric;
    report jsonb;
    evidence jsonb;
BEGIN
    SELECT i.* INTO item FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN walt_intents i ON i.space_id=m.id
      JOIN walt_executors e ON e.bot_id=b AND e.owner_id=o AND e.pid=pg_backend_pid()
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND i.state IN ('unknown','accepted')
        AND (i.job_id=j.id OR EXISTS (SELECT FROM walt_requests r WHERE r.job_id=j.id AND r.started
            AND r.space_id=i.space_id AND r.proposal->>'op'='reconcile' AND r.proposal->>'symbol'=i.symbol))
      FOR UPDATE OF i;
    IF NOT FOUND THEN
        RETURN '{"error":"unavailable"}';
    END IF;
    args := item.arguments;
    IF args ? 'positionId' THEN
        SELECT x INTO pos FROM jsonb_array_elements(snap->'positions') x
            WHERE x->>'id'=args->>'positionId' AND x->>'contract_name'=item.symbol AND x->>'status'='open';
        size := walt_amount(pos->>'value_base');
        IF walt_projection(snap,item.symbol) IS NOT NULL AND size=walt_amount(args->>'volume')
           AND pos#>>'{auto_close,revision}'=item.order_id::text
           AND walt_leg_issue(pos#>'{auto_close,take_profit}',walt_amount(args->>'takeProfit'),size,clock_timestamp()) IS NULL
           AND walt_leg_issue(pos#>'{auto_close,stop_loss}',walt_amount(args->>'stopLoss'),size,clock_timestamp()) IS NULL THEN
            UPDATE walt_protection g SET target=walt_amount(args->>'takeProfit'),stop=walt_amount(args->>'stopLoss')
              FROM walt_intents i WHERE i.job_id=g.entry_id AND i.space_id=item.space_id AND i.symbol=item.symbol
                AND g.position_id=pos->>'id' AND g.state<>'closed' AND i.arguments->>'side'=pos->>'side';
            IF FOUND THEN
                UPDATE walt_intents SET state='protected',checked_at=clock_timestamp()
                  WHERE job_id=item.job_id RETURNING * INTO item;
                UPDATE external_operations SET state='protected' WHERE job_id=item.job_id AND operation='fixture.walt.execute';
            END IF;
        END IF;
        report := jsonb_build_object('report',E'ДЕМО · сверка Walt\n'||walt_result(item));
    ELSE
        report := walt_reconcile_entry(b,o,input);
        INSERT INTO walt_protection(entry_id,target,stop)
          SELECT job_id,walt_amount(args->>'takeProfit'),walt_amount(args->>'stopLoss')
            FROM walt_intents WHERE job_id=item.job_id AND state IN ('filled','partially_filled')
          ON CONFLICT DO NOTHING;
    END IF;

    SELECT jsonb_build_object('space',m.id,'generation',m.generation,'symbol',item.symbol,'snapshot',snap)
      INTO evidence FROM memory_spaces m WHERE m.id=item.space_id;
    PERFORM walt_observe(b,o,evidence);
    RETURN report;
END $$;

INSERT INTO atlas_migrations(version) VALUES(29);
\endif
COMMIT;
