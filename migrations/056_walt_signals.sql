BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=56) AS installed \gset
\if :installed
\else

-- The signal supplies only the instrument and direction. Position size and
-- bounds come from the owner. Prices always come from the contract snapshot.
ALTER TABLE walt_intents ADD COLUMN signal_close_ms bigint;
CREATE UNIQUE INDEX walt_one_entry_per_close ON walt_intents(space_id,symbol,signal_close_ms)
    WHERE signal_close_ms IS NOT NULL;

CREATE FUNCTION walt_signal_plan(card market_runs,automatic boolean) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('space',m.id,'generation',m.generation,'version',s.version,
        'revision',s.control_revision,'op','preview','symbol',r.symbol,'signal_job',card.job_id,
        'close_ms',card.period_end_ms,'side',card.decision#>>'{levels,side}',
        'margin',r.margin::text,'leverage',r.leverage::text,
        'tp_pct',r.tp_pct::text,'sl_pct',r.sl_pct::text,'autonomous',automatic)
      ||CASE WHEN automatic THEN jsonb_build_object('auto_job',r.auto_job,'schedule',r.schedule_id,
          'allow_execution',r.allow_execution) ELSE '{}'::jsonb END
      FROM walt_strategy r JOIN walt_settings s USING(space_id)
      JOIN memory_spaces m ON m.id=s.space_id
      JOIN walt_executors e ON (e.bot_id,e.owner_id,e.connected_space)=(m.bot_id,m.owner_id,m.id)
      JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
      JOIN jobs j ON j.id=card.job_id AND j.bot_id=m.bot_id
      JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
      WHERE m.id=card.space_id AND (u.owner_id,u.topic_id,u.memory_id,u.memory_generation)=
          (m.owner_id,m.topic_id,m.id,m.generation)
        AND s.mode IN ('confirm','auto') AND s.trading AND s.version=r.version AND s.policy->>'symbol'=r.symbol
        AND e.ceiling IN ('confirm','auto') AND e.checked_at>clock_timestamp()-interval '10 seconds'
        AND e.transport=card.snapshot#>>'{instrument,mode}' AND card.snapshot->>'reason'='ready'
        AND card.snapshot#>>'{instrument,contract}'=r.pair AND card.snapshot#>>'{instrument,base}'||'-USDC'=r.symbol
        AND card.mode='signal' AND card.shown AND card.decision->>'status'='candidate'
        AND card.decision#>>'{levels,side}' IN ('long','short') AND card.valid_until>clock_timestamp()
        AND card.period_end_ms IS NOT NULL AND card.period_end_ms=(card.snapshot->>'closed_ms')::bigint
        AND NOT EXISTS (SELECT FROM walt_intents i WHERE i.space_id=m.id AND i.symbol=r.symbol
                        AND i.signal_close_ms=card.period_end_ms)
        AND NOT EXISTS (SELECT FROM walt_halts h WHERE (h.bot_id,h.owner_id)=(m.bot_id,m.owner_id)
                        AND (h.resumed_by IS NULL OR h.resumed_by>=j.id))
        AND NOT EXISTS (SELECT FROM action_policies ap WHERE (ap.bot_id,ap.owner_id)=(m.bot_id,m.owner_id) AND ap.paused)
        AND (NOT automatic OR (u.event->>'kind'='scan' AND j.update_id<0 AND u.received_at>=r.approved_at
          AND card.source_job=card.job_id AND card.snapshot#>>'{parameters,interval}'=r.frame
          AND walt_auto_allowed(m.id,r.schedule_id) AND EXISTS (
            SELECT FROM schedule_runs run WHERE run.job_id=j.id AND run.schedule_id=r.schedule_id
              AND run.origin='clock' AND NOT run.skipped AND run.planned_at>=r.approved_at)))
$$;

-- An automatic review is a distinct executor job, never a forged callback.
-- Claim and lease recovery use the same persistent queue as manual reviews.
CREATE FUNCTION walt_schedule_order(scope bigint,plan jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    incoming bigint := -nextval('scheduled_update_ids');
    m memory_spaces;
    jid bigint;
BEGIN
    SELECT * INTO STRICT m FROM memory_spaces WHERE id=scope;
    INSERT INTO updates(bot_id,owner_id,topic_id,update_id,event,memory_data)
      VALUES(m.bot_id,m.owner_id,m.topic_id,incoming,jsonb_build_object('kind','walt_auto',
        'topic_id',m.topic_id,'update_id',incoming,'signal_job',plan->'signal_job','auto_job',plan->'auto_job'),true);
    INSERT INTO jobs(bot_id,update_id,fast,state,reason,attempt,lease_until)
      VALUES(m.bot_id,incoming,false,'running',CASE WHEN plan ? 'review' THEN 'walt_review' ELSE 'walt_pending' END,
         1,clock_timestamp()+interval '30 seconds') RETURNING id INTO jid;
    INSERT INTO walt_requests VALUES(jid,1,scope,plan,false);
END $$;

CREATE FUNCTION walt_scan_ready() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    plan jsonb;
BEGIN
    plan := walt_signal_plan(NEW,true);
    IF plan IS NOT NULL AND NOT EXISTS (
        SELECT FROM walt_requests WHERE space_id=NEW.space_id AND proposal->>'op'='preview') THEN
        PERFORM walt_schedule_order(NEW.space_id,plan);
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER walt_scan_ready AFTER INSERT ON market_runs FOR EACH ROW
    WHEN (NEW.shown AND NEW.mode='signal' AND NEW.decision->>'status'='candidate')
    EXECUTE FUNCTION walt_scan_ready();

CREATE FUNCTION walt_expire_auto() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT FROM updates WHERE bot_id=OLD.bot_id AND update_id=OLD.update_id AND event->>'kind'='walt_auto')
       AND NOT EXISTS (SELECT FROM walt_intents WHERE job_id=OLD.id) THEN
        NEW.state := 'cancelled';
        NEW.reason := 'walt_auto_expired';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER walt_expire_auto BEFORE UPDATE OF state ON jobs FOR EACH ROW
    WHEN (OLD.state='running' AND OLD.update_id<0 AND OLD.reason IN ('walt_review','walt_pending')
        AND NEW.reason='lease_expired') EXECUTE FUNCTION walt_expire_auto();

CREATE FUNCTION walt_signal_prices(plan jsonb,snap jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    price numeric := (walt_projection(snap,plan->>'symbol')->>'price')::numeric;
    tick numeric := walt_amount(snap#>>'{contract,tick_size}');
    direction int := CASE plan->>'side' WHEN 'long' THEN 1 ELSE -1 END;
    tp numeric;
    sl numeric;
BEGIN
    IF COALESCE(price,0)<=0 OR COALESCE(tick,0)<=0 THEN
        RETURN NULL;
    END IF;
    tp := price*(1+direction*(plan->>'tp_pct')::numeric/100)/tick;
    sl := price*(1-direction*(plan->>'sl_pct')::numeric/100)/tick;
    -- Round the stop towards the entry. Reject instead of widening it if
    -- the tick would put it on the wrong side of the current price.
    RETURN jsonb_build_object('observed',price::text,'target',trim_scale(round(tp)*tick)::text,
        'stop',trim_scale(CASE WHEN direction=1 THEN ceil(sl) ELSE floor(sl) END*tick)::text);
END $$;

ALTER FUNCTION walt_gate(bigint,bigint,jsonb) RENAME TO walt_fixture_gate;
CREATE FUNCTION walt_gate(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    jid bigint := (input->>'job')::bigint;
    p jsonb;
    scope bigint;
    item walt_previews;
    checked jsonb;
    plan jsonb;
    live boolean;
    automatic boolean;
    receipt text;
    deny jsonb := '{"error":"policy"}';
BEGIN
    SELECT transport='direct' INTO live FROM walt_executors
      WHERE bot_id=b AND owner_id=o AND pid=pg_backend_pid() AND transport IS NOT NULL;
    IF NOT FOUND THEN
        RETURN deny;
    END IF;
    IF NOT live AND EXISTS (SELECT FROM walt_requests WHERE job_id=jid AND NOT proposal ? 'signal_job') THEN
        RETURN walt_fixture_gate(b,o,input);
    END IF;

    SELECT r.proposal,r.space_id INTO p,scope FROM walt_requests r
      JOIN jobs j ON j.id=r.job_id JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=r.space_id AND m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles profile ON profile.bot_id=b AND profile.owner_id=o AND profile.profile->>'id'=m.provider_id::text
      JOIN walt_settings s ON s.space_id=m.id
      JOIN walt_executors e ON e.bot_id=b AND e.owner_id=o AND e.pid=pg_backend_pid()
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND r.started AND j.state='running'
        AND r.attempt=j.attempt AND j.attempt=(input->>'attempt')::int AND j.lease_until>clock_timestamp()
        AND r.proposal->>'op'='preview' AND m.bot_id=b AND m.owner_id=o
        AND s.mode IN ('confirm','auto') AND (e.ceiling=s.mode OR e.ceiling='auto')
        AND s.trading AND s.version=(r.proposal->>'version')::bigint
        AND (r.proposal->>'generation')::bigint=m.generation AND (r.proposal->>'space')::bigint=m.id
        AND r.proposal ? 'signal_job' AND e.connected_space=m.id
        AND ((u.event->>'kind'='walt_auto' AND u.update_id<0 AND r.proposal->'autonomous'='true'::jsonb
                AND u.event->'signal_job'=r.proposal->'signal_job' AND u.event->'auto_job'=r.proposal->'auto_job'
                AND (NOT r.proposal ? 'review' OR r.proposal->>'decision'='automatic'))
          OR (u.event->>'kind'='callback' AND EXISTS (
              SELECT FROM buttons bt WHERE bt.reserved_by=j.id AND bt.job_id=t.current_menu
                AND bt.job_id=(u.event->>'message_id')::bigint AND bt.token::text=u.event->>'button'
                AND bt.used_at IS NULL AND bt.expires_at>clock_timestamp()
                AND ((bt.action='mcp_walt' AND bt.selection->>'op'='signal_rate'
                    AND bt.job_id=(r.proposal->>'signal_job')::bigint AND NOT r.proposal ? 'review'
                    AND r.proposal->'autonomous'='false'::jsonb)
                  OR (bt.action='walt_decide' AND bt.job_id=(r.proposal->>'review')::bigint
                    AND bt.selection->>'decision'=r.proposal->>'decision'
                    AND r.proposal->>'decision' IN ('approve','inspect'))))))
      FOR UPDATE OF j,t,m,s;
    IF NOT FOUND OR EXISTS (SELECT FROM walt_intents i JOIN jobs j ON j.id=i.job_id
        WHERE j.bot_id=b AND i.state IN ('unknown','accepted')) THEN
        RETURN deny;
    END IF;

    SELECT walt_signal_plan(card,(p->>'autonomous')::boolean) INTO plan FROM market_runs card
      JOIN jobs j ON j.id=card.job_id AND j.state='succeeded'
      WHERE card.job_id=(p->>'signal_job')::bigint AND card.space_id=scope;
    IF plan IS NULL OR NOT p @> plan THEN
        RETURN deny;
    END IF;
    IF NOT p ? 'review' THEN
        p := plan||walt_signal_prices(plan,input->'snapshot');
        IF p IS NULL THEN
            RETURN deny;
        END IF;
        UPDATE walt_requests SET proposal=p WHERE job_id=jid;
    END IF;
    IF EXISTS (SELECT FROM jsonb_array_elements(input#>'{snapshot,orders}') x
        WHERE COALESCE(x->>'status','') NOT IN ('filled','partially_filled','failed','canceled')) THEN
        RETURN deny;
    END IF;
    checked := walt_check(b,o,input);
    -- Transport decimal totals without a binary floating-point round trip.
    IF checked ? 'arguments' THEN
        checked := checked||jsonb_build_object('risk',checked->>'risk','fee',checked->>'fee');
    END IF;
    IF NOT p ? 'review' OR NOT checked ? 'arguments' THEN
        RETURN checked;
    END IF;

    SELECT * INTO item FROM walt_previews WHERE job_id=(p->>'review')::bigint AND space_id=scope
      AND job_id=(input->>'preview')::bigint AND proposal=p-'review'-'decision' FOR UPDATE;
    IF NOT FOUND OR item.state NOT IN ('waiting_approval','expired')
       OR item.version IS DISTINCT FROM (checked->>'version')::bigint THEN
        RETURN deny;
    END IF;
    IF item.expires_at<=clock_timestamp() OR item.projection->'arguments' IS DISTINCT FROM checked->'arguments'
       OR NOT item.projection @> checked THEN
        UPDATE walt_previews SET state='expired' WHERE job_id=item.job_id;
        RETURN checked||'{"renewed":true}'::jsonb;
    END IF;
    IF item.state<>'waiting_approval' THEN
        RETURN deny;
    END IF;
    IF item.projection ? 'app_required' AND p->>'decision'='inspect' THEN
        RETURN checked||'{"inspect":true}'::jsonb;
    END IF;
    automatic := p->>'decision'='automatic';
    IF automatic AND input->'autonomous' IS DISTINCT FROM 'true'::jsonb THEN
        -- Permission can change between the two independent reads. A new
        -- preview must go to the owner, even if permission returns later.
        UPDATE walt_previews SET state='expired' WHERE job_id=item.job_id;
        RETURN checked||'{"renewed":true}'::jsonb;
    END IF;
    IF item.projection ? 'app_required' OR input->'executable' IS DISTINCT FROM 'true'::jsonb THEN
        RETURN deny;
    END IF;
    IF automatic THEN
        IF plan->'allow_execution' IS DISTINCT FROM 'true'::jsonb
           OR item.projection->'autonomous' IS DISTINCT FROM 'true'::jsonb
           OR item.projection ? 'renewed' OR COALESCE(item.projection->'warnings','[]')<>'[]'::jsonb THEN
            RETURN deny;
        END IF;
    ELSIF p->>'decision' IS DISTINCT FROM 'approve' THEN
        RETURN deny;
    END IF;

    -- The local fixture reserves an actual order id during preparation.
    -- The direct adapter does not assume that operationId is an order id.
    IF NOT live THEN
        receipt := NULLIF(input->>'order','');
    END IF;
    INSERT INTO walt_intents(job_id,preview_id,space_id,symbol,order_id,arguments,version,live,signal_close_ms)
        VALUES(jid,item.job_id,scope,p->>'symbol',receipt,checked->'arguments',item.version,live,(p->>'close_ms')::bigint)
        ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN
        RETURN deny;
    END IF;
    INSERT INTO external_operations(job_id,operation,external_id,state)
      VALUES(jid,CASE WHEN live THEN 'walt.execute' ELSE 'fixture.walt.execute' END,receipt,'unknown');
    UPDATE walt_previews SET state='submitted' WHERE job_id=item.job_id;
    RETURN '{"execute":true}';
END $$;

CREATE FUNCTION walt_signal_preview(scope bigint,jid bigint,p jsonb,r jsonb,fixture boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    reply jsonb;
    a jsonb := r->'arguments';
    body text;
    item walt_previews;
    warnings text;
BEGIN
    reply := walt_preview(scope,jid,p,r);
    SELECT * INTO item FROM walt_previews WHERE job_id=jid AND space_id=scope;
    IF NOT FOUND THEN
        RETURN reply;
    END IF;
    IF p->'autonomous'='true'::jsonb AND p->'allow_execution'='true'::jsonb
       AND NOT p ? 'review' AND r->'autonomous'='true'::jsonb
       AND NOT r ? 'app_required' AND NOT r ? 'renewed' AND r->'warnings'='[]'::jsonb
       AND walt_auto_allowed(scope,(p->>'schedule')::bigint) THEN
        PERFORM walt_schedule_order(scope,p||jsonb_build_object('review',jid,'decision','automatic'));
        RETURN '{"silent":true}';
    END IF;

    body := CASE WHEN fixture THEN E'🧪 Эмулятор Walt\n' ELSE E'Walt · реальная заявка\n' END ||
        format(E'%s %s · рыночный вход\nМаржа %s USDT · плечо %s×\nЦена %s USDC · цель %s · стоп %s\nРасчёт комиссий %s USDC · риск до стопа %s USDC\nФактические цена и убыток могут отличаться. До %s UTC.',
            CASE a->>'side' WHEN 'long' THEN '↗️ Лонг' ELSE '↘️ Шорт' END,p->>'symbol',
            a->>'margin',a->>'leverage',a->>'price',a->>'takeProfit',a->>'stopLoss',r->>'fee',r->>'risk',
            to_char(item.expires_at AT TIME ZONE 'UTC','DD.MM HH24:MI:SS'));
    SELECT string_agg(value,E'\n⚠️ ') INTO warnings FROM jsonb_array_elements_text(r->'warnings');
    IF warnings IS NOT NULL THEN
        body := body||E'\n⚠️ '||warnings;
    END IF;
    IF r ? 'renewed' THEN
        body := body||E'\nУсловия изменились. Проверь новый расчёт.';
    ELSIF p->'autonomous'='true'::jsonb THEN
        body := body||E'\nСигнал по расписанию. Нужна твоя проверка.';
    END IF;
    IF r ? 'app_required' THEN
        body := body||E'\nПодтверди в Walt, затем проверь статус здесь.';
    ELSE
        body := body||E'\nПроверки риска Walt пройдены.';
        reply := jsonb_set(reply,'{buttons,0,text}','"✅ Отправить заявку"');
    END IF;
    RETURN jsonb_set(reply,'{text}',to_jsonb(body));
END $$;

CREATE FUNCTION walt_card_request(src updates,jid bigint,attempt_no integer,adapter text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    card market_runs;
    plan jsonb;
BEGIN
    SELECT r.* INTO card FROM buttons bt JOIN market_runs r ON r.job_id=bt.job_id
      JOIN topics t ON bt.job_id=t.current_menu
      WHERE bt.action='mcp_walt' AND bt.reserved_by=jid AND bt.token::text=src.event->>'button'
        AND bt.job_id=(src.event->>'message_id')::bigint AND bt.job_id=(bt.selection->>'id')::bigint
        AND bt.used_at IS NULL AND bt.expires_at>clock_timestamp() AND bt.selection->>'op'='signal_rate'
        AND (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
        AND r.space_id=src.memory_id AND r.snapshot#>>'{instrument,mode}'=adapter
        AND r.shown AND r.mode='signal' AND r.valid_until>clock_timestamp()
        AND r.decision->>'status'='candidate' AND r.decision->'compact'='true'::jsonb
      FOR UPDATE OF bt,t;
    IF NOT FOUND THEN
        RETURN '{"text":"Сигнал устарел. Напиши «Обнови сигнал»."}';
    END IF;
    IF NOT EXISTS (SELECT FROM walt_settings WHERE space_id=src.memory_id AND trading AND mode IN ('confirm','auto')) THEN
        RETURN NULL;
    END IF;
    plan := walt_signal_plan(card,false);
    IF plan IS NULL THEN
        RETURN '{"text":"Вход недоступен. Проверь инструмент, настройки, паузу и журнал сделок по этой свече.","buttons":[{"text":"⚙️ Настроить торговлю","action":"mcp_walt","selection":{"op":"trade_settings"}}]}';
    END IF;
    INSERT INTO walt_requests VALUES(jid,attempt_no,src.memory_id,plan,false);
    UPDATE jobs SET lease_until=now()+interval '30 seconds',reason='walt_pending' WHERE id=jid;
    RETURN '{"queued":true}';
END $$;

-- Existing read-only and local regression routes are unchanged. Only the
-- explicitly opted-in private worker may initiate a direct trading request.
ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_trading;
CREATE FUNCTION finish_dialog(b bigint,o bigint,jid bigint,attempt_no integer,answer jsonb,ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    p jsonb;
    r jsonb := answer->'walt_response';
    reply jsonb;
    body text;
    line text;
    engine walt_executors;
    op text;
    fixture boolean;
    permitted boolean;
BEGIN
    IF r IS NOT NULL THEN
        SELECT req.proposal,e.transport='fixture' INTO p,fixture FROM walt_requests req
          JOIN walt_executors e ON e.bot_id=b AND e.owner_id=o AND e.pid=pg_backend_pid()
          WHERE req.job_id=jid AND req.attempt=attempt_no AND req.started;
        IF NOT FOUND THEN
            RETURN false;
        END IF;
        IF NOT (p ? 'signal_job' OR (p->>'op'='reconcile' AND NOT fixture)) THEN
            RETURN finish_before_trading(b,o,jid,attempt_no,answer,ttl);
        END IF;
    ELSIF answer ? 'walt_request' AND answer->>'walt_ceiling'='readonly'
      AND answer->'private_walt'='true'::jsonb AND EXISTS (
        SELECT FROM jobs j JOIN updates u USING(bot_id,update_id)
          WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND u.event->>'kind'='text'
            AND u.event->>'text'='/walt settings') THEN
        RETURN finish_before_trading(b,o,jid,attempt_no,jsonb_build_object('text',
            'Сейчас Walt доступен только для чтения. Для заявок с подтверждением задай ATLAS_WALT_MODE=confirm в .env и перезапусти личный профиль через make telegram-up. Затем подключи Walt и напиши «Настрой торговлю».'),ttl);
    ELSIF NOT answer ? 'walt_request' OR COALESCE(answer->>'walt_ceiling','') NOT IN ('confirm','auto') THEN
        RETURN finish_before_trading(b,o,jid,attempt_no,answer,ttl);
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
        IF r ? 'report' THEN
            body := r->>'report';
        ELSIF p ? 'signal_job' AND r ? 'arguments' THEN
            reply := walt_signal_preview(src.memory_id,jid,p,r,fixture);
        ELSIF r->>'error'='declined' THEN
            body := 'Подтверждение в Walt отклонено. Заявка не отправлена.';
        ELSIF r->>'error'='unprotected' THEN
            body := 'Вход запрещён. Проверь защиту открытых позиций в Walt.';
        ELSE
            body := walt_summary(src.memory_id,jid,p,r,fixture);
        END IF;
        IF p ? 'review' AND reply IS NULL THEN
            UPDATE walt_previews SET state=CASE WHEN r->>'error'='declined' THEN 'declined' ELSE 'expired' END
                WHERE job_id=(p->>'review')::bigint AND state='waiting_approval';
        END IF;
        reply := COALESCE(reply,jsonb_build_object('text',body,'buttons','[]'::jsonb));
    ELSE
        SELECT e.* INTO engine FROM walt_executors e
          JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
          WHERE (e.bot_id,e.owner_id)=(b,o) AND e.ceiling=answer->>'walt_ceiling'
            AND e.transport=CASE WHEN answer->'private_walt'='true'::jsonb THEN 'direct' ELSE 'fixture' END
            AND e.checked_at>clock_timestamp()-interval '10 seconds' FOR SHARE OF e;
        IF NOT FOUND THEN
            reply := '{"text":"Нет связи с торговым исполнителем Walt. Проверь состояние бота."}';
        ELSE
            reply := walt_controls(src,jid,attempt_no);
        END IF;
        IF reply IS NULL AND src.event->>'kind'='callback' THEN
            SELECT CASE WHEN bt.action='walt_decide' AND EXISTS (
                      SELECT FROM walt_previews v WHERE v.job_id=bt.job_id AND v.space_id=src.memory_id
                        AND v.proposal ? 'signal_job') THEN 'review'
                     WHEN bt.action='mcp_walt' THEN bt.selection->>'op' END INTO op
              FROM buttons bt WHERE bt.reserved_by=jid AND bt.token::text=src.event->>'button';
            IF op='signal_rate' THEN
                reply := walt_card_request(src,jid,attempt_no,engine.transport);
            END IF;
            permitted := op IN ('signal_rate','connect','disconnect','account','positions','review');
        ELSIF reply IS NULL AND src.event->>'kind'='text' THEN
            line := btrim(regexp_replace(src.event->>'text',' +',' ','g'));
            permitted := line ~ '^/walt (connect|disconnect|mode (readonly|off)|contracts|watches|unwatch [0-9]+|watch .+|journal|resume [0-9]+|(account|price|positions|orders|results|reconcile)( [A-Z0-9]{1,15}-USDC)?)$';
            IF line='/walt journal' AND engine.transport='direct' THEN
                reply := jsonb_build_object('text',replace(walt_submit(src,jid,attempt_no),'ДЕМО · журнал Walt','Журнал Walt'));
            END IF;
        ELSE
            permitted := src.event->>'kind'='walt_tick';
        END IF;
        IF reply IS NULL AND COALESCE(permitted,false) THEN
            RETURN finish_before_private(b,o,jid,attempt_no,answer,ttl);
        END IF;
        reply := COALESCE(reply,'{"text":"Для входа открой свежий сигнал. Чтобы задать лимиты, напиши «Настрой торговлю»."}');
    END IF;
    IF reply->'queued'='true'::jsonb THEN
        RETURN true;
    END IF;
    UPDATE updates SET memory_data=true,event=event-'text' WHERE bot_id=b AND update_id=src.update_id;
    IF reply->'silent'='true'::jsonb THEN
        UPDATE jobs SET state='succeeded',reason='walt_auto_review',lease_until=NULL WHERE id=jid;
        RETURN true;
    END IF;
    IF NOT finish_job(b,o,jid,attempt_no,reply,ttl) THEN
        RAISE SQLSTATE 'A0156';
    END IF;
    RETURN true;
EXCEPTION WHEN SQLSTATE 'A0156' THEN
    RETURN false;
END $$;

INSERT INTO atlas_migrations(version) VALUES(56);
\endif
COMMIT;
