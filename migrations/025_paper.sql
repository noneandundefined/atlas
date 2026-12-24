BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=25) AS installed \gset
\if :installed
\else

-- This ledger owns no order transport. Its only inputs are observed public
-- quotes and the owner's explicit allocation of simulated USDT.
CREATE TABLE paper_wallets (
    space_id bigint PRIMARY KEY REFERENCES memory_spaces ON DELETE CASCADE,
    deposits numeric NOT NULL CHECK (deposits>0),
    available numeric NOT NULL,
    realized numeric NOT NULL DEFAULT 0
);
ALTER TABLE schedules DROP CONSTRAINT schedules_purpose_check,
    ADD CONSTRAINT schedules_purpose_check CHECK (purpose IN
        ('reminder','goal','digest','automation','report','edition','release','scan','paper'));
CREATE UNIQUE INDEX one_paper_stream ON schedules(space_id,scan_symbol,scan_frame)
    WHERE purpose='paper' AND (enabled OR owner_paused);

CREATE TABLE paper_streams (
    schedule_id bigint PRIMARY KEY REFERENCES schedules,
    space_id bigint NOT NULL REFERENCES paper_wallets ON DELETE CASCADE,
    budget numeric NOT NULL CHECK (budget>0),
    source jsonb NOT NULL,
    seq bigint NOT NULL DEFAULT 0,
    last_ms bigint,
    last_bar bigint,
    last_error text,
    close_requested boolean NOT NULL DEFAULT false,
    side smallint CHECK (side IN (1,-1)),
    opened_ms bigint,
    deadline_ms bigint,
    entry numeric,
    target numeric,
    stop numeric,
    quantity numeric NOT NULL DEFAULT 0 CHECK (quantity>=0),
    entry_cost numeric NOT NULL DEFAULT 0,
    exit_reason text,
    CHECK ((quantity>0)=(side IS NOT NULL))
);
CREATE TABLE paper_events (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    schedule_id bigint NOT NULL REFERENCES paper_streams ON DELETE CASCADE,
    at_time timestamptz NOT NULL DEFAULT now(),
    event text NOT NULL,
    reason text NOT NULL,
    quantity numeric NOT NULL,
    price numeric,
    fees numeric NOT NULL,
    net numeric,
    available numeric NOT NULL,
    snapshot jsonb,
    decision jsonb,
    policy text NOT NULL DEFAULT 'paper_book_v1'
);
CREATE INDEX recent_paper ON paper_events(schedule_id,job_id DESC);

CREATE FUNCTION wallet_view(scope bigint,show_events boolean) RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
    w paper_wallets;
    body text;
    locked numeric;
BEGIN
    SELECT * INTO w FROM paper_wallets WHERE space_id=scope;
    IF NOT FOUND THEN
        RETURN 'Виртуальный счёт не открыт. Добавить учебные средства — /paper fund 1000.';
    END IF;
    SELECT COALESCE(sum(entry*quantity),0) INTO locked FROM paper_streams WHERE space_id=scope;
    IF show_events THEN
        SELECT string_agg(format('#%s · %s · %s · %s %s по %s · сборы %s · итог %s',schedule_id,
          to_char(at_time AT TIME ZONE 'UTC','DD.MM HH24:MI'),symbol,event,trim_scale(quantity),
          COALESCE(trim_scale(price)::text,'—'),trim_scale(fees),COALESCE(trim_scale(net)::text,reason)),E'\n' ORDER BY job_id DESC)
          INTO body FROM (SELECT e.*,s.scan_symbol symbol FROM paper_events e JOIN schedules s ON s.id=e.schedule_id
            WHERE s.space_id=scope ORDER BY e.job_id DESC LIMIT 12) recent;
    ELSE
        SELECT string_agg(format('#%s · %s · %s · %s',s.id,s.message,
               CASE WHEN s.owner_paused THEN 'пауза' WHEN f.close_requested THEN 'выход запрошен'
                    WHEN f.last_error IS NOT NULL THEN f.last_error ELSE 'активно' END,
               CASE WHEN f.quantity=0 THEN 'нет позиции' ELSE format('%s %s по %s · стоп %s · цель %s',
                    CASE f.side WHEN 1 THEN 'лонг' ELSE 'шорт' END,trim_scale(f.quantity),
                    trim_scale(f.entry),trim_scale(f.stop),trim_scale(f.target)) END),E'\n' ORDER BY s.id)
          INTO body FROM paper_streams f JOIN schedules s ON s.id=f.schedule_id
          WHERE f.space_id=scope AND (s.enabled OR s.owner_paused OR f.quantity>0);
    END IF;
    RETURN format(E'Paper · только виртуальные USDT · UTC\nВнесено %s · доступно %s · резерв %s · итог закрытий %s\n%s\n/paper start ETHUSDT 1h 100 · /paper stop ID · /paper events',
        trim_scale(w.deposits),trim_scale(w.available),trim_scale(locked),trim_scale(w.realized),
        COALESCE(body,'Нет записей.'));
END $$;

CREATE FUNCTION wallet_command(src updates) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    words text[] := regexp_split_to_array(btrim(src.event->>'text'),' +');
    scope bigint := src.memory_id;
    amount numeric;
    stream paper_streams;
BEGIN
    IF words[2]='fund' AND cardinality(words)=3 AND words[3] ~ '^[0-9]{1,9}(\.[0-9]{1,8})?$' THEN
        amount := words[3]::numeric;
        IF amount<=0 THEN
            RETURN 'Укажи положительную сумму виртуальных USDT.';
        END IF;
        INSERT INTO paper_wallets(space_id,deposits,available) VALUES(scope,amount,amount)
          ON CONFLICT(space_id) DO UPDATE SET deposits=paper_wallets.deposits+amount,available=paper_wallets.available+amount;
    ELSIF words[2]='stop' AND cardinality(words)=3 THEN
        SELECT f.* INTO stream FROM paper_streams f JOIN schedules s ON s.id=f.schedule_id
          WHERE f.space_id=scope AND s.id::text=words[3] AND (s.enabled OR s.owner_paused) FOR UPDATE OF f,s;
        IF NOT FOUND THEN
            RETURN 'Проверь номер потока через /paper account.';
        END IF;
        IF stream.quantity>0 THEN
            UPDATE paper_streams SET close_requested=true WHERE schedule_id=stream.schedule_id;
            UPDATE schedules SET enabled=true,owner_paused=false,next_at=now() WHERE id=stream.schedule_id;
            RETURN 'Новые входы отключены. Остаток виртуальной позиции закроется при доступной котировке.';
        END IF;
        UPDATE schedules SET enabled=false,owner_paused=false WHERE id=stream.schedule_id;
        RETURN 'Виртуальное наблюдение остановлено.';
    ELSIF cardinality(words)<>2 OR words[2] NOT IN ('account','events') THEN
        RETURN 'Команды — /paper fund 1000 · /paper account · /paper start ETHUSDT 1h 100 · /paper events · /paper stop ID.';
    END IF;
    RETURN wallet_view(scope,words[2]='events');
END $$;

CREATE FUNCTION start_stream(src updates,jid bigint,plan jsonb,snap jsonb) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    cash numeric;
    zone_name text;
    symbol text := plan->>'symbol';
    frame text := plan->>'interval';
    budget numeric := (plan->>'budget')::numeric;
    sid bigint;
BEGIN
    SELECT available INTO cash FROM paper_wallets WHERE space_id=src.memory_id FOR UPDATE;
    IF NOT FOUND OR budget<=0 OR cash<budget THEN
        RETURN 'Проверь доступные виртуальные средства через /paper account и сумму потока.';
    END IF;
    IF snap IS NULL OR snap->>'reason'<>'ready' OR snap#>>'{instrument,currency}'<>'USDT'
       OR jsonb_typeof(snap#>'{instrument,limits}') IS DISTINCT FROM 'object'
       OR jsonb_typeof(snap#>'{metrics,liquidity}') IS DISTINCT FROM 'object' THEN
        RETURN 'Поток не запущен. Нужны актуальная пара USDT, ограничения и лучшие цены.';
    END IF;
    SELECT zone INTO zone_name FROM schedule_settings WHERE bot_id=src.bot_id AND owner_id=src.owner_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'Сначала укажи /timezone UTC.';
    END IF;
    IF EXISTS (SELECT FROM schedules WHERE space_id=src.memory_id AND purpose='paper' AND scan_symbol=symbol
           AND scan_frame=frame AND (enabled OR owner_paused)) OR
       (SELECT count(*) FROM schedules WHERE bot_id=src.bot_id AND owner_id=src.owner_id AND enabled)>=24 THEN
        RETURN 'Проверь дубликаты и свободные места через /running.';
    END IF;
    INSERT INTO schedules(bot_id,owner_id,topic_id,kind,zone,local_time,message,next_at,purpose,space_id,
                          active_version,scan_symbol,scan_frame,scan_since)
      VALUES(src.bot_id,src.owner_id,src.topic_id,'daily',zone_name,'00:00','Paper · '||symbol||' · '||frame,
        clock_timestamp(),'paper',src.memory_id,jid,symbol,frame,clock_timestamp()) RETURNING id INTO sid;
    INSERT INTO paper_streams(schedule_id,space_id,budget,source) VALUES(sid,src.memory_id,budget,snap->'instrument');
    RETURN format('Виртуальный поток #%s · %s · %s · до %s USDT · %s. Опрос каждые 15 с. Остановить — /paper stop %s.',
        sid,symbol,frame,budget,CASE snap#>>'{instrument,mode}' WHEN 'fixture' THEN 'ДЕМО' ELSE 'публичные данные' END,sid);
END $$;

-- Poll independently of the notification window. During quiet hours the
-- account must still process stops. Never queue two polls for one stream.
ALTER FUNCTION due_notice(schedules,schedule_settings,timestamptz,timestamptz,integer) RENAME TO due_before_paper;
CREATE FUNCTION due_notice(p_task schedules,p_settings schedule_settings,p_at timestamptz,
                           p_clock timestamptz,p_limit integer) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    sent boolean := false;
BEGIN
    IF p_task.purpose<>'paper' THEN
        RETURN due_before_paper(p_task,p_settings,p_at,p_clock,p_limit);
    END IF;
    IF NOT EXISTS (SELECT FROM schedule_runs r JOIN jobs j ON j.id=r.job_id
          WHERE r.schedule_id=p_task.id AND j.state IN ('queued','running','retry_wait')) THEN
        sent := dispatch_reminder(p_task,p_at,'clock',false,p_limit);
        UPDATE schedule_runs SET dispatched_at=p_clock WHERE schedule_id=p_task.id AND planned_at=p_at;
    END IF;
    UPDATE schedules SET next_at=p_clock+interval '15 seconds',held_at=NULL,resume_at=NULL WHERE id=p_task.id;
    RETURN sent;
END $$;

CREATE FUNCTION paper_resume() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.enabled AND NOT OLD.enabled THEN
        NEW.scan_since := clock_timestamp();
        NEW.next_at := clock_timestamp();
    ELSIF NEW.zone<>OLD.zone THEN
        NEW.next_at := OLD.next_at;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER paper_resume BEFORE UPDATE OF enabled,zone ON schedules
    FOR EACH ROW WHEN (NEW.purpose='paper') EXECUTE FUNCTION paper_resume();

ALTER FUNCTION running_card(schedules,text) RENAME TO running_before_paper;
CREATE FUNCTION running_card(task schedules,model_name text) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN task.purpose='paper'
      THEN replace(running_before_paper(task,model_name),'Источник — личное напоминание','Источник — Binance Spot · Paper каждые 15 с')
      ELSE running_before_paper(task,model_name) END
$$;

ALTER FUNCTION schedule_command(updates,timestamptz,integer) RENAME TO command_before_paper;
CREATE FUNCTION schedule_command(src updates,at_time timestamptz,p_limit integer) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    IF split_part(src.event->>'text',' ',1) IN ('/unschedule','/snooze') AND EXISTS (
        SELECT FROM schedules s WHERE s.id::text=(regexp_split_to_array(btrim(src.event->>'text'),' +'))[2] AND s.purpose='paper'
          AND s.bot_id=src.bot_id AND s.owner_id=src.owner_id AND s.topic_id=src.topic_id) THEN
        RETURN 'Для остановки виртуального потока и выхода используй /paper stop ID.';
    END IF;
    RETURN command_before_paper(src,at_time,p_limit);
END $$;

ALTER FUNCTION running_command(updates,bigint,integer,timestamptz) RENAME TO before_paper_controls;
CREATE FUNCTION running_command(src updates,run_id bigint,capacity integer,at_time timestamptz)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    selected_id text;
    operation text;
BEGIN
    IF src.event->>'kind'='callback' THEN
        SELECT selection->>'number',selection->>'op' INTO selected_id,operation FROM buttons WHERE reserved_by=run_id AND action='running_menu'
          AND selection->>'op' IN ('edit','pause') AND used_at IS NULL AND expires_at>now();
    ELSIF src.event->>'text' LIKE '/retime %' THEN
        selected_id := (regexp_split_to_array(src.event->>'text',' +'))[2];
    END IF;
    IF selected_id IS NOT NULL THEN
        -- Lock in scheduler order. A fill cannot slip in between checking
        -- the position and applying an owner's pause.
        PERFORM 1 FROM schedule_settings WHERE bot_id=src.bot_id AND owner_id=src.owner_id FOR UPDATE;
        PERFORM 1 FROM schedules WHERE space_id=src.memory_id AND id::text=selected_id AND purpose='paper' FOR UPDATE;
        IF FOUND AND (operation IS DISTINCT FROM 'pause' OR EXISTS (
              SELECT FROM paper_streams WHERE space_id=src.memory_id AND schedule_id::text=selected_id AND quantity>0)) THEN
            RETURN jsonb_build_object('text','Поток проверяет стоп каждые 15 с. Для остановки и выхода — /paper stop '||selected_id);
        END IF;
    END IF;
    RETURN before_paper_controls(src,run_id,capacity,at_time);
END $$;

CREATE FUNCTION paper_tick(src updates,jid bigint,plan jsonb,snap jsonb,d jsonb) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    f paper_streams;
    s schedules;
    w paper_wallets;
    cfg schedule_settings;
    book jsonb := snap#>'{metrics,liquidity}';
    lim jsonb := snap#>'{instrument,limits}';
    levels jsonb := d->'levels';
    stamp bigint := (snap->>'observed_ms')::bigint;
    bar bigint := (snap->>'closed_ms')::bigint;
    tick numeric := (snap#>>'{instrument,step_units}')::numeric/100000000;
    step_qty numeric := (lim->>'lot')::numeric/100000000;
    min_qty numeric := (lim->>'minimum')::numeric/100000000;
    max_qty numeric := (lim->>'maximum')::numeric/100000000;
    min_value numeric := (lim->>'notional')::numeric/100000000;
    cap numeric := (lim->>'cap')::numeric/100000000;
    rate numeric := ((d#>>'{rules,fee_bps}')::numeric+(d#>>'{rules,slippage_bps}')::numeric)/10000;
    error_code text;
    quote_side text;
    available_qty numeric;
    amount numeric := 0;
    requested numeric;
    price numeric;
    fee numeric := 0;
    side_value integer;
    movement numeric;
    net numeric;
    reason text;
    action text;
    notify boolean := true;
    message text;
BEGIN
    SELECT t.* INTO s FROM schedules t JOIN schedule_runs r ON r.schedule_id=t.id
      WHERE r.job_id=jid AND t.space_id=src.memory_id AND t.purpose='paper' AND t.enabled
        AND t.active_version=(src.event->>'version')::bigint AND t.scan_since<=src.received_at FOR UPDATE OF t;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    SELECT * INTO f FROM paper_streams WHERE schedule_id=s.id AND space_id=src.memory_id FOR UPDATE;
    IF NOT FOUND OR (plan->>'frame')::bigint IS DISTINCT FROM f.seq+1 THEN
        RETURN NULL;
    END IF;
    SELECT * INTO STRICT w FROM paper_wallets WHERE space_id=f.space_id FOR UPDATE;

    IF snap IS NULL OR src.received_at<clock_timestamp()-interval '30 seconds' THEN
        error_code := 'нет свежих данных';
    ELSIF (snap->'instrument')-'open' IS DISTINCT FROM (f.source-'open') OR snap#>>'{parameters,interval}'<>s.scan_frame THEN
        error_code := 'сменился источник или условия пары';
    ELSIF snap->>'reason'<>'ready' OR jsonb_typeof(book) IS DISTINCT FROM 'object' THEN
        error_code := 'сессия или ликвидность недоступна';
    ELSIF stamp<=f.last_ms THEN
        RETURN NULL;
    END IF;

    UPDATE paper_streams SET seq=seq+1,last_error=error_code WHERE schedule_id=s.id;
    IF error_code IS NOT NULL THEN
        IF error_code=f.last_error THEN
            RETURN NULL;
        END IF;
        reason := error_code;
        action := 'пауза котировок';
    ELSE
        UPDATE paper_streams SET last_ms=stamp WHERE schedule_id=s.id;
        IF f.quantity=0 AND (bar<=f.last_bar OR f.close_requested) THEN
            RETURN NULL;
        END IF;
        IF f.quantity=0 THEN
            UPDATE paper_streams SET last_bar=bar WHERE schedule_id=s.id;
            IF d->>'status'<>'candidate' THEN
                reason := d->>'reason';
                action := 'пропуск';
                notify := false;
            ELSE
                side_value := CASE levels->>'side' WHEN 'long' THEN 1 ELSE -1 END;
                quote_side := CASE side_value WHEN 1 THEN 'ask' ELSE 'bid' END;
            END IF;
        ELSE
            quote_side := CASE f.side WHEN 1 THEN 'bid' ELSE 'ask' END;
        END IF;
        IF quote_side IS NOT NULL THEN
            price := (book->>quote_side)::numeric*tick;
            available_qty := (book->>(quote_side||'_units'))::numeric/100000000;
            fee := ceil(price*rate/tick)*tick;
            IF f.quantity=0 THEN
                requested := div(least(f.budget,w.available),(price+fee)*step_qty)*step_qty;
                amount := step_qty*least(div(requested,step_qty),div(available_qty,step_qty),div(max_qty,step_qty),
                                        div(NULLIF(cap,0),price*step_qty));
                IF (price-(levels->>'stop')::numeric*tick)*side_value<=0 OR
                   (price-(levels->>'target')::numeric*tick)*side_value>=0 OR
                   amount<min_qty OR amount*price<min_value THEN
                    action := 'пропуск';
                    reason := 'лимиты, баланс или выход цены за диапазон';
                    amount := 0;
                    fee := 0;
                ELSE
                    fee := fee*amount;
                    action := CASE side_value WHEN 1 THEN 'виртуальный лонг' ELSE 'виртуальный шорт' END;
                    reason := CASE WHEN amount<requested THEN 'частичный вход' ELSE 'вход' END;
                    w.available := w.available-amount*price-fee;
                    UPDATE paper_streams SET side=side_value,opened_ms=stamp,entry=price,quantity=amount,entry_cost=fee,
                      stop=(levels->>'stop')::numeric*tick,target=(levels->>'target')::numeric*tick,
                      deadline_ms=stamp+(snap#>>'{parameters,width_ms}')::bigint*(d#>>'{rules,horizon}')::int
                      WHERE schedule_id=s.id;
                END IF;
            ELSE
                reason := COALESCE(f.exit_reason,CASE WHEN f.close_requested THEN 'остановка владельцем'
                            WHEN (price-f.stop)*f.side<=0 THEN 'стоп'
                            WHEN (price-f.target)*f.side>=0 THEN 'цель'
                            WHEN stamp>=f.deadline_ms THEN 'горизонт' END);
                IF reason IS NULL THEN
                    RETURN NULL;
                END IF;
                amount := step_qty*least(div(f.quantity,step_qty),div(available_qty,step_qty),div(max_qty,step_qty),
                                          div(NULLIF(cap,0),price*step_qty));
                IF amount<=0 THEN
                    UPDATE paper_streams SET exit_reason=reason WHERE schedule_id=s.id;
                    RETURN NULL;
                END IF;
                -- Residual virtual positions can be reduced below the entry minimum.
                -- Per-unit entry expenses were rounded to a tick at entry.
                fee := fee*amount;
                movement := (price-f.entry)*amount*f.side;
                net := movement-fee-(f.entry_cost/f.quantity)*amount;
                w.available := w.available+f.entry*amount+movement-fee;
                w.realized := w.realized+net;
                action := CASE WHEN amount=f.quantity THEN 'закрытие' ELSE 'частичный выход' END;
                UPDATE paper_streams SET quantity=f.quantity-amount,
                    entry_cost=CASE WHEN amount=f.quantity THEN 0 ELSE f.entry_cost-(f.entry_cost/f.quantity)*amount END,
                    side=CASE WHEN amount<f.quantity THEN f.side END,
                    exit_reason=CASE WHEN amount<f.quantity THEN reason END,last_bar=bar
                  WHERE schedule_id=s.id;
                IF f.close_requested AND amount=f.quantity THEN
                    UPDATE schedules SET enabled=false WHERE id=s.id;
                END IF;
            END IF;
        END IF;
    END IF;

    UPDATE paper_wallets SET available=w.available,realized=w.realized WHERE space_id=f.space_id;
    INSERT INTO paper_events(job_id,schedule_id,event,reason,quantity,price,fees,net,available,snapshot,decision)
        VALUES(jid,s.id,action,reason,amount,price,fee,net,w.available,snap,d);
    SELECT * INTO cfg FROM schedule_settings WHERE bot_id=src.bot_id AND owner_id=src.owner_id;
    IF NOT notify OR quiet_end(cfg,now())>now() THEN
        RETURN NULL;
    END IF;
    message := format(E'Paper #%s · %s · %s\n%s · %s\n%s по %s · сборы %s USDT\nДоступно %s USDT',
        s.id,s.scan_symbol,CASE f.source->>'mode' WHEN 'fixture' THEN 'ДЕМО' ELSE 'виртуально' END,
        action,reason,trim_scale(amount),COALESCE(trim_scale(price)::text,'—'),trim_scale(fee),trim_scale(w.available));
    IF net IS NOT NULL THEN
        message := message||format(E'\nИтог выхода %s USDT.',trim_scale(net));
        IF net<0 THEN
            message := message||format(E'\nУбыток. Перепроверь стратегию — /backtest %s %s',s.scan_symbol,s.scan_frame);
        END IF;
    END IF;
    RETURN message;
END $$;

CREATE TABLE strategy_reports (
    job_id bigint PRIMARY KEY REFERENCES market_runs ON DELETE CASCADE,
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    symbol text NOT NULL,
    frame text NOT NULL,
    revision int NOT NULL,
    digest text NOT NULL,
    previous text,
    net_ticks bigint NOT NULL,
    sample int NOT NULL,
    UNIQUE (space_id,symbol,frame,revision)
);

CREATE FUNCTION replay_digest(r market_runs) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT encode(sha256(convert_to(jsonb_build_array(r.snapshot->'instrument',r.snapshot->'parameters',
        r.snapshot->'candles',r.snapshot->'execution_events',r.period_start_ms,r.period_end_ms,
        r.decision,r.execution_policy,r.execution)::text,'UTF8')),'hex')
$$;

-- Runs are serialized by the memory space lock. Replaying identical evidence
-- is idempotent for the revision chain. An actual change always creates a row.
CREATE FUNCTION snapshot_report() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    pair text := NEW.snapshot#>>'{instrument,contract}';
    timeframe text := NEW.snapshot#>>'{parameters,interval}';
    proof text := replay_digest(NEW);
    prior strategy_reports;
BEGIN
    SELECT * INTO prior FROM strategy_reports WHERE space_id=NEW.space_id AND symbol=pair AND frame=timeframe
      ORDER BY revision DESC LIMIT 1;
    IF prior.digest IS DISTINCT FROM proof THEN
        INSERT INTO strategy_reports VALUES(NEW.job_id,NEW.space_id,pair,timeframe,COALESCE(prior.revision,0)+1,
            proof,prior.digest,(NEW.execution->>'net_ticks')::bigint,(NEW.execution->>'closed')::int);
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER snapshot_report AFTER INSERT ON market_runs FOR EACH ROW WHEN (NEW.mode='backtest')
    EXECUTE FUNCTION snapshot_report();

CREATE FUNCTION report_fact(report_id bigint) RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
    r market_runs;
    h strategy_reports;
    e jsonb;
    m jsonb;
    tick numeric;
    win text;
    average text;
    reference text;
    previous_result text;
BEGIN
    SELECT * INTO h FROM strategy_reports WHERE job_id=report_id;
    SELECT * INTO r FROM market_runs WHERE job_id=report_id AND mode='backtest';
    IF h.digest IS NULL OR h.digest IS DISTINCT FROM replay_digest(r) THEN
        RETURN NULL;
    END IF;
    e := r.execution;
    m := e->'metrics';
    IF jsonb_array_length(e->'log')<>(m->>'observations')::int OR
       h.sample<>(SELECT count(*) FROM jsonb_array_elements(e->'log') a WHERE a#>>'{execution,net_ticks}' IS NOT NULL)
       OR h.net_ticks<>(SELECT COALESCE(sum((a#>>'{execution,net_ticks}')::bigint),0) FROM jsonb_array_elements(e->'log') a) THEN
        RETURN NULL;
    END IF;
    tick := (r.snapshot#>>'{instrument,step_units}')::numeric/100000000;
    win := COALESCE(round((e->>'wins')::numeric*100/NULLIF(h.sample,0),2)||'%','—');
    average := COALESCE(trim_scale(round(h.net_ticks*tick/NULLIF(h.sample,0),8))::text,'—');
    reference := CASE m->>'benchmark' WHEN 'cash' THEN 'без позиции' ELSE 'удержание' END;
    SELECT format(' · ранее %s тиков',net_ticks) INTO previous_result FROM strategy_reports
       WHERE space_id=h.space_id AND symbol=h.symbol AND frame=h.frame AND revision=h.revision-1;
    RETURN format(E'Исторический тест Trend v1 · %s %s · %s\n%s — %s UTC · %s свечей\nЗакрыто %s · прибыльных %s · убыточных %s · открыто %s\nИтог после затрат %s %s · среднее %s · просадка %s · серия убытков %s\nОриентир %s — %s · задержка %s · комиссия %s и проскальзывание %s б.п. на сторону\nМодель объёма · до 5%% предыдущей свечи. Сначала стоп. Версия %s%s · %s',
        h.symbol,h.frame,CASE r.snapshot#>>'{instrument,mode}' WHEN 'fixture' THEN 'синтетические данные' ELSE 'Binance Spot' END,
        to_char('epoch'::timestamptz+(r.period_start_ms/1000)*interval '1 second','YYYY-MM-DD HH24:MI'),
        to_char('epoch'::timestamptz+(r.period_end_ms/1000)*interval '1 second','YYYY-MM-DD HH24:MI'),
        m->>'observations',h.sample,win,m->>'losses',e->>'open',trim_scale(h.net_ticks*tick),r.snapshot#>>'{instrument,currency}',
        average,trim_scale((m->>'drawdown')::numeric*tick),m->>'loss_streak',reference,
        COALESCE(trim_scale((m->>'benchmark_ticks')::numeric*tick)::text,'—'),m->>'delay',
        r.decision#>>'{rules,fee_bps}',r.decision#>>'{rules,slippage_bps}',h.revision,COALESCE(previous_result,''),left(h.digest,16));
END $$;

CREATE FUNCTION replay_label(code text) RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE code
      WHEN 'trend_confirmed' THEN 'тренд подтверждён' WHEN 'weak_trend' THEN 'слабый тренд'
      WHEN 'costs' THEN 'высокие расходы' WHEN 'precision' THEN 'недостаточная точность'
      WHEN 'volume' THEN 'нет объёма' WHEN 'unavailable' THEN 'нет данных'
      WHEN 'pending' THEN 'вне периода' WHEN 'busy' THEN 'занято' WHEN 'missed_open' THEN 'пропуск на открытии'
      WHEN 'no_liquidity' THEN 'нет ликвидности' WHEN 'session_closed' THEN 'сессия закрыта'
      WHEN 'horizon' THEN 'по времени' WHEN 'open' THEN 'открыто'
      WHEN 'stop' THEN 'стоп' WHEN 'target' THEN 'цель' ELSE code END
$$;

CREATE FUNCTION simulation_history(scope bigint,line text) RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
    parts text[] := regexp_split_to_array(line,' +');
    result text;
    h strategy_reports;
    page int := 1;
    items int;
BEGIN
    IF parts[1]='/trades' THEN
        IF cardinality(parts)>3 OR COALESCE(parts[3],'1') !~ '^[1-9][0-9]?$' THEN
            RETURN 'Формат — /trades ID страница.';
        END IF;
        page := COALESCE(parts[3]::int,1);
        SELECT * INTO h FROM strategy_reports WHERE job_id::text=parts[2] AND space_id=scope;
        IF NOT FOUND OR report_fact(h.job_id) IS NULL THEN
            RETURN 'Проверенная версия недоступна. Выбери номер в /results.';
        END IF;
        SELECT string_agg(format('%s · %s · %s · объём %s · итог %s',a->>'index',replay_label(a#>>'{decision,reason}'),
                COALESCE(replay_label(a#>>'{execution,outcome}'),'—'),COALESCE(trim_scale((a#>>'{execution,parts}')::numeric/10000)::text,'—'),
                COALESCE(a#>>'{execution,net_ticks}','—')),E'\n' ORDER BY ord),
                max(jsonb_array_length(r.execution->'log'))
          INTO result,items FROM market_runs r CROSS JOIN LATERAL
          jsonb_array_elements(r.execution->'log') WITH ORDINALITY AS rows(a,ord)
          WHERE r.job_id=h.job_id AND ord BETWEEN 1+15*(page-1) AND 15*page;
        IF result IS NULL THEN
            RETURN 'Нет строк на этой странице.';
        END IF;
        RETURN format(E'Свеча · решение · исполнение · количество · итог в тиках\n%s\n%s',result,
            CASE WHEN items>15*page THEN '/trades '||h.job_id||' '||(page+1) ELSE 'Конец журнала.' END);
    END IF;

    IF cardinality(parts)>3 THEN
        RETURN 'Формат — /results ETHUSDT 1h.';
    END IF;
    SELECT * INTO h FROM strategy_reports WHERE space_id=scope AND (parts[2] IS NULL OR symbol=parts[2])
      AND (parts[3] IS NULL OR frame=parts[3])
      ORDER BY CASE WHEN cardinality(parts)=3 THEN revision ELSE job_id END DESC LIMIT 1;
    IF NOT FOUND OR report_fact(h.job_id) IS NULL THEN
        RETURN 'Нет проверенной статистики. Запусти /backtest ETHUSDT 1h.';
    END IF;
    SELECT string_agg(format('v%s · #%s · %s тиков · %s закрытий · %s',revision,job_id,net_ticks,sample,left(digest,16)),
             E'\n' ORDER BY revision DESC) INTO result FROM (SELECT * FROM strategy_reports WHERE space_id=scope
             AND symbol=h.symbol AND frame=h.frame ORDER BY revision DESC LIMIT 10) versions;
    RETURN format(E'%s\n\nИстория изменений\n%s\nЖурнал — /trades %s\nВ редакцию — /post stats %s %s',
            report_fact(h.job_id),result,h.job_id,h.symbol,h.frame);
END $$;

ALTER FUNCTION signal_input(bigint,bigint,bigint,integer,jsonb) RENAME TO before_simulation_input;
CREATE FUNCTION signal_input(b bigint,o bigint,jid bigint,attempt_no integer,choice jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    src updates;
    line text;
    fields text[];
    task jsonb;
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON p.bot_id=m.bot_id AND p.owner_id=m.owner_id AND p.profile->>'id'=m.provider_id::text
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.attempt=attempt_no
        AND j.state='running' AND j.lease_until>now();
    IF NOT FOUND THEN
        RETURN '{"op":"inactive"}'::jsonb;
    END IF;
    IF src.event->>'kind'='paper' THEN
        SELECT jsonb_build_object('op','stream','symbol',s.scan_symbol,'interval',s.scan_frame,'frame',f.seq+1)
          INTO task FROM schedules s JOIN schedule_runs r ON r.schedule_id=s.id JOIN paper_streams f USING(schedule_id)
          WHERE r.job_id=jid AND s.space_id=src.memory_id AND s.purpose='paper' AND s.enabled
            AND s.active_version=(src.event->>'version')::bigint AND s.scan_since<=src.received_at;
        RETURN COALESCE(task,'{"op":"inactive"}'::jsonb);
    END IF;
    line := btrim(src.event->>'text');
    fields := regexp_split_to_array(line,' +');
    IF fields[1]='/paper' AND fields[2]='start' THEN
        IF cardinality(fields)<>5 OR fields[3] !~ '^[A-Z0-9]{1,16}USDT$' OR fields[4] NOT IN ('15m','1h','4h')
           OR fields[5] !~ '^[0-9]{1,9}(\.[0-9]{1,8})?$' THEN
            RETURN jsonb_build_object('text','Формат — /paper start ETHUSDT 1h 100. Укажи пару, интервал и сумму в виртуальных USDT.');
        END IF;
        RETURN jsonb_build_object('op','stream_start','symbol',fields[3],'interval',fields[4],'budget',fields[5]);
    ELSIF fields[1]='/paper' AND fields[2] IN ('account','fund','events','stop') THEN
        RETURN '{"op":"wallet"}'::jsonb;
    ELSIF fields[1]='/backtest' AND cardinality(fields)>3 THEN
        IF cardinality(fields) BETWEEN 4 AND 5 AND fields[2] ~ '^[A-Z0-9]{5,20}$'
           AND fields[3] IN ('15m','1h','4h') AND fields[4] ~ '^[0-5]$' AND COALESCE(fields[5],'hold') IN ('hold','cash') THEN
            RETURN jsonb_build_object('op','backtest','symbol',fields[2],'interval',fields[3],
                'delay',fields[4]::int,'benchmark',COALESCE(fields[5],'hold'));
        END IF;
        RETURN jsonb_build_object('text','Пример — /backtest ETHUSDT 1h 1 hold. Задержка 0–5 свечей, ориентир hold или cash.');
    ELSIF fields[1] IN ('/results','/trades') THEN
        RETURN '{"op":"results"}'::jsonb;
    END IF;
    RETURN before_simulation_input(b,o,jid,attempt_no,choice);
END $$;

CREATE FUNCTION quality_note(scope bigint,snap jsonb,replay jsonb) RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
    prior market_runs;
    pair text := snap#>>'{instrument,contract}';
    timeframe text := snap#>>'{parameters,interval}';
    hint text := format(E'\nИстория — /results %s %s',pair,timeframe);
BEGIN
    SELECT r.* INTO prior FROM market_runs r JOIN strategy_reports h USING(job_id)
      WHERE h.space_id=scope AND h.symbol=pair AND h.frame=timeframe
        AND r.snapshot#>>'{instrument,mode}'=snap#>>'{instrument,mode}'
        AND r.execution#>'{metrics,delay}'=replay#>'{metrics,delay}'
        AND r.execution#>'{metrics,benchmark}'=replay#>'{metrics,benchmark}'
      ORDER BY h.revision DESC LIMIT 1;
    IF ((replay->>'closed')::int>0 AND (replay->>'net_ticks')::bigint<(prior.execution->>'net_ticks')::bigint)
        OR (replay#>>'{metrics,loss_streak}')::int>=3 THEN
        hint := hint||format(E'\n⚠️ Результат снизился или есть серия убытков. Повтори проверку на новых данных — /backtest %s %s %s %s',
            pair,timeframe,replay#>>'{metrics,delay}',replay#>>'{metrics,benchmark}');
    END IF;
    RETURN hint;
END $$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_simulation;
CREATE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,
                              p_reply jsonb,p_ttl integer) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    plan jsonb := p_reply->'signal_request';
    op text := plan->>'op';
    src updates;
    body text;
    result boolean;
BEGIN
    IF plan IS NULL OR op NOT IN ('stream','wallet','stream_start','results','inactive','backtest','local') THEN
        RETURN finish_before_simulation(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
    END IF;
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON p.bot_id=m.bot_id AND p.owner_id=m.owner_id AND p.profile->>'id'=m.provider_id::text
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j,t,m;
    IF NOT FOUND OR op='inactive' THEN
        UPDATE jobs SET state='cancelled',reason='simulation_inactive',lease_until=NULL
          WHERE id=p_job AND bot_id=p_bot AND attempt=p_attempt AND state='running' AND lease_until>now();
        RETURN FOUND;
    END IF;
    IF op='backtest' THEN
        IF p_reply ? 'replay' THEN
            p_reply := jsonb_set(p_reply,'{text}',to_jsonb((p_reply->>'text')||
                quality_note(src.memory_id,COALESCE(plan->'snapshot',p_reply->'market_snapshot'),p_reply->'replay')));
        END IF;
        RETURN finish_before_simulation(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
    ELSIF src.event->>'kind'='paper' THEN
        body := paper_tick(src,p_job,plan,p_reply->'market_snapshot',p_reply->'decision');
        IF body IS NULL THEN
            UPDATE jobs SET state='succeeded',reason='paper_silent',lease_until=NULL WHERE id=p_job;
            RETURN true;
        END IF;
    ELSIF op='wallet' THEN
        body := wallet_command(src);
    ELSIF op='stream_start' THEN
        body := start_stream(src,p_job,plan,p_reply->'market_snapshot');
    ELSIF op='results' THEN
        body := simulation_history(src.memory_id,btrim(src.event->>'text'));
    ELSE
        RETURN finish_before_simulation(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
    END IF;

    UPDATE updates SET memory_data=true,event=event-'text' WHERE bot_id=p_bot AND update_id=src.update_id;
    result := finish_before_simulation(p_bot,p_owner,p_job,p_attempt,jsonb_build_object('text',body),p_ttl);
    IF NOT result THEN
        RAISE SQLSTATE 'A0125';
    END IF;
    RETURN true;
EXCEPTION WHEN SQLSTATE 'A0125' THEN
    RETURN false;
END $$;

CREATE FUNCTION clear_paper() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM paper_wallets WHERE space_id=NEW.id;
    UPDATE schedules SET enabled=false,owner_paused=false,scan_symbol=NULL,message='Поток удалён'
      WHERE space_id=NEW.id AND purpose='paper';
    RETURN NEW;
END $$;
CREATE TRIGGER forget_paper AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION clear_paper();

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_paper;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_paper();
    DELETE FROM paper_events WHERE at_time<now()-interval '90 days';
END $$;

-- Only the newest complete version can be exported. A newer result,
-- even a loss, invalidates the previous preview before approval and delivery.
CREATE FUNCTION current_report(n news_observations) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT FROM strategy_reports h WHERE h.job_id=-n.source_id AND h.space_id=n.space_id
       AND n.kind='statistics' AND n.terms=h.digest AND n.title='Проверка стратегии'
       AND n.primary_url='журнал симуляций Atlas' AND n.fact=report_fact(h.job_id)
       AND NOT EXISTS (SELECT FROM strategy_reports newer WHERE newer.space_id=h.space_id AND newer.symbol=h.symbol
            AND newer.frame=h.frame AND newer.revision>h.revision))
$$;

ALTER FUNCTION supported_text(text,news_observations) RENAME TO supported_before_statistics;
CREATE FUNCTION supported_text(article text,n news_observations) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN n.kind='statistics' THEN article=n.fact ELSE supported_before_statistics(article,n) END
$$;

ALTER FUNCTION publication_start(updates,channel_policies,bigint,timestamptz,text) RENAME TO start_before_statistics;
CREATE FUNCTION publication_start(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    parts text[] := regexp_split_to_array(btrim(src.event->>'text'),' +');
    h strategy_reports;
    fact_text text;
    source bigint;
BEGIN
    IF src.event->>'kind'<>'text' OR parts[1] IS DISTINCT FROM '/post' OR parts[2] IS DISTINCT FROM 'stats' THEN
        RETURN start_before_statistics(src,cfg,run_id,at_time,zone_name);
    END IF;
    SELECT * INTO h FROM strategy_reports WHERE space_id=src.memory_id AND symbol=parts[3] AND frame=parts[4]
      ORDER BY revision DESC LIMIT 1;
    fact_text := report_fact(h.job_id);
    IF cardinality(parts)<>4 OR fact_text IS NULL THEN
        RETURN jsonb_build_object('text','Нужен проверенный расчёт. Пример — /backtest ETHUSDT 1h и /post stats ETHUSDT 1h.');
    END IF;

    INSERT INTO editorial_profiles(space_id) VALUES(src.memory_id) ON CONFLICT DO NOTHING;
    INSERT INTO news_observations(job_id,space_id,recheck,source_id,address,kind,terms,event_key,primary_url,
                                  title,fact,lexemes,published_at,checked_at)
      VALUES(run_id,src.memory_id,false,-h.job_id,'local','statistics',h.digest,'report-'||h.job_id,
            'журнал симуляций Atlas','Проверка стратегии',fact_text,'{}',at_time,at_time)
      ON CONFLICT (job_id,recheck,source_id,primary_url,fact) DO UPDATE SET fact=excluded.fact RETURNING id INTO source;
    RETURN jsonb_build_object('op','render','observation',source,'title','Проверка стратегии','topic','Проверка стратегии',
                              'theme','cover','body',fact_text,'revision',cfg.revision);
END $$;

ALTER FUNCTION project_post(post_versions) RENAME TO project_before_statistics;
CREATE FUNCTION project_post(v post_versions) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    n news_observations;
BEGIN
    SELECT * INTO n FROM news_observations WHERE id=v.observation_id AND space_id=v.space_id AND kind='statistics';
    IF NOT FOUND THEN
        RETURN project_before_statistics(v);
    END IF;
    IF v.note IS NOT NULL OR v.public_function IS NOT NULL OR v.body IS DISTINCT FROM n.fact
       OR NOT current_report(n) OR substring(v.image FROM 1 FOR 8)<>decode('89504e470d0a1a0a','hex') THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object('text','Демо · '||v.body||E'\n\nИсточник — '||n.primary_url,'links','[]'::jsonb,
        'attachments',jsonb_build_array(jsonb_build_object('type','image/png','sha256',encode(sha256(v.image),'hex'))));
END $$;

ALTER FUNCTION news_request(channel_policies,timestamptz,text,text,bigint) RENAME TO request_before_statistics;
CREATE FUNCTION news_request(cfg channel_policies,at_time timestamptz,zone_name text,operation text,
                             version_id bigint DEFAULT NULL) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT request_before_statistics(cfg,at_time,zone_name,operation,version_id)||
        jsonb_build_object('statistics',EXISTS (SELECT FROM post_versions v JOIN news_observations n ON n.id=v.observation_id
            WHERE v.id=version_id AND v.space_id=cfg.space_id AND n.kind='statistics'))
$$;

ALTER FUNCTION reserve_publication(channel_policies,bigint,jsonb,timestamptz,text) RENAME TO reserve_before_statistics;
CREATE FUNCTION reserve_publication(cfg channel_policies,run_id bigint,req jsonb,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    IF req->'statistics'='true'::jsonb THEN
        INSERT INTO news_observations(job_id,space_id,recheck,source_id,address,kind,terms,event_key,primary_url,
                                      title,fact,lexemes,published_at,checked_at)
        SELECT run_id,n.space_id,true,n.source_id,n.address,n.kind,n.terms,n.event_key,n.primary_url,
               n.title,n.fact,n.lexemes,n.published_at,at_time
          FROM post_versions v JOIN news_observations n ON n.id=v.observation_id
          WHERE v.id=(req->>'id')::bigint AND n.space_id=cfg.space_id AND current_report(n)
        ON CONFLICT DO NOTHING;
    END IF;
    RETURN reserve_before_statistics(cfg,run_id,req,at_time,zone_name);
END $$;

INSERT INTO atlas_migrations(version) VALUES (25);
\endif
COMMIT;
