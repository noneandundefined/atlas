BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=23) AS installed \gset
\if :installed
\else

CREATE TABLE market_runs (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    mode text NOT NULL CHECK (mode IN ('signal','paper','backtest')),
    source_job bigint NOT NULL REFERENCES jobs,
    snapshot jsonb NOT NULL,
    decision jsonb NOT NULL,
    execution jsonb,
    shown boolean NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    valid_until timestamptz NOT NULL,
    CHECK (mode<>'backtest' OR execution IS NOT NULL)
);
CREATE INDEX recent_decisions ON market_runs(space_id,job_id DESC);
CREATE INDEX market_retention ON market_runs(created_at);

-- A private, manually entered spot ledger. No connection to an executor.
CREATE TABLE spot_accounts (
    space_id bigint PRIMARY KEY REFERENCES memory_spaces ON DELETE CASCADE,
    currency text NOT NULL DEFAULT 'USDT' CHECK (currency='USDT'),
    cash numeric NOT NULL CHECK (cash>=0)
);
CREATE TABLE spot_positions (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    space_id bigint NOT NULL REFERENCES spot_accounts ON DELETE CASCADE,
    symbol text NOT NULL,
    quantity numeric NOT NULL CHECK (quantity>0),
    entry numeric NOT NULL CHECK (entry>0),
    entry_fee numeric NOT NULL CHECK (entry_fee>=0),
    exit numeric CHECK (exit>0),
    exit_fee numeric CHECK (exit_fee>=0),
    opened_at timestamptz NOT NULL DEFAULT now(),
    closed_at timestamptz,
    CHECK ((exit IS NULL)=(closed_at IS NULL) AND (exit_fee IS NULL)=(exit IS NULL))
);
CREATE INDEX open_spot ON spot_positions(space_id,job_id DESC) WHERE closed_at IS NULL;

CREATE TABLE spot_journal (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    kind text NOT NULL CHECK (kind IN ('cash','open','close','note')),
    line text NOT NULL,
    recorded_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX recent_spot ON spot_journal(space_id,job_id DESC);

ALTER TABLE schedules DROP CONSTRAINT schedules_purpose_check,
    ADD CONSTRAINT schedules_purpose_check CHECK (purpose IN
        ('reminder','goal','digest','automation','report','edition','release','scan')),
    ADD COLUMN scan_frame text CHECK (scan_frame IN ('15m','1h','4h')),
    ADD COLUMN scan_symbol text,
    ADD COLUMN scan_side text CHECK (scan_side IN ('above','below')),
    ADD COLUMN scan_level numeric CHECK (scan_level>0),
    ADD COLUMN scan_last bigint,
    ADD COLUMN scan_hit boolean NOT NULL DEFAULT false,
    ADD COLUMN scan_since timestamptz,
    ADD CHECK (purpose<>'scan' OR (scan_frame IS NOT NULL AND scan_symbol IS NOT NULL
        AND (scan_side IS NULL)=(scan_level IS NULL) AND kind='daily'));

CREATE UNIQUE INDEX one_watch ON schedules(space_id,scan_symbol,scan_frame)
  WHERE purpose='scan' AND (enabled OR owner_paused);

CREATE FUNCTION next_scan(frame text,at_time timestamptz) RETURNS timestamptz
LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT date_bin(step,at_time,'2000-01-01 00:00+00'::timestamptz)+step+interval '5 seconds'
      FROM (SELECT CASE frame WHEN '15m' THEN interval '15 minutes'
         WHEN '1h' THEN interval '1 hour' ELSE interval '4 hours' END step) widths
$$;

-- Reuse the scheduler's queue, topic isolation, clock, pause and history.
CREATE FUNCTION scan_resume() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.enabled AND NOT OLD.enabled THEN
        NEW.scan_since := clock_timestamp();
        NEW.next_at := next_scan(NEW.scan_frame,now());
    ELSIF NEW.zone<>OLD.zone THEN
        NEW.next_at := OLD.next_at;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER scan_clock BEFORE UPDATE OF enabled,zone ON schedules
    FOR EACH ROW WHEN (NEW.purpose='scan') EXECUTE FUNCTION scan_resume();

ALTER FUNCTION running_card(schedules,text) RENAME TO running_before_scan;
CREATE FUNCTION running_card(task schedules,model_name text) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN task.purpose='scan'
      THEN replace(running_before_scan(task,model_name),'Источник — личное напоминание','Источник — Binance Spot · закрытые свечи')
      ELSE running_before_scan(task,model_name) END
$$;

ALTER FUNCTION running_command(updates,bigint,integer,timestamptz) RENAME TO menu_before_scan;
CREATE FUNCTION running_command(src updates,run_id bigint,capacity integer,at_time timestamptz)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    selected text;
BEGIN
    IF src.event->>'kind'='callback' THEN
        SELECT selection->>'number' INTO selected FROM buttons WHERE reserved_by=run_id
          AND action='running_menu' AND selection->>'op'='edit' AND used_at IS NULL AND expires_at>now();
    ELSIF src.event->>'text' LIKE '/retime %' THEN
        selected := (regexp_split_to_array(src.event->>'text',' +'))[2];
    END IF;
    IF EXISTS (SELECT FROM schedules WHERE space_id=src.memory_id AND id::text=selected AND purpose='scan') THEN
        RETURN jsonb_build_object('text','Интервал задаёт свеча. Сними /unwatch '||selected||
            ' и выбери новый интервал через /watch BTCUSDT 15m.');
    END IF;
    RETURN menu_before_scan(src,run_id,capacity,at_time);
END $$;

ALTER FUNCTION due_notice(schedules,schedule_settings,timestamptz,timestamptz,integer) RENAME TO due_before_scan;
CREATE FUNCTION due_notice(p_task schedules,p_settings schedule_settings,p_at timestamptz,
                           p_clock timestamptz,p_limit integer) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    sent boolean;
    wake timestamptz;
BEGIN
    IF p_task.purpose<>'scan' THEN
        RETURN due_before_scan(p_task,p_settings,p_at,p_clock,p_limit);
    END IF;
    wake := quiet_end(p_settings,p_clock);
    IF wake>p_clock THEN
        UPDATE schedules SET held_at=p_at,resume_at=wake WHERE id=p_task.id;
        RETURN false;
    END IF;

    sent := dispatch_reminder(p_task,p_at,'clock',false,p_limit);
    UPDATE schedules SET next_at=next_scan(p_task.scan_frame,p_clock),held_at=NULL,resume_at=NULL WHERE id=p_task.id;
    UPDATE schedule_runs SET dispatched_at=p_clock WHERE schedule_id=p_task.id AND planned_at=p_at;
    RETURN sent;
END $$;

CREATE FUNCTION signal_input(b bigint,o bigint,jid bigint,attempt_no integer,choice jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    src updates;
    line text;
    parts text[];
    card market_runs;
    task schedules;
    op text;
    guide text := 'Примеры — /signal BTCUSDT 1h · /watch ETHUSDT 15m выше 3000 · /backtest BTCUSDT 4h · /size BTCUSDT 95000 94000 1';
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON p.bot_id=m.bot_id AND p.owner_id=m.owner_id AND p.profile->>'id'=m.provider_id::text
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.attempt=attempt_no
        AND j.state='running' AND j.lease_until>now();
    IF NOT FOUND THEN
        RETURN jsonb_build_object('text','Контекст изменился. Открой проект заново.');
    END IF;
    line := btrim(src.event->>'text');
    IF src.event->>'kind'='scan' THEN
        SELECT s.* INTO task FROM schedules s JOIN schedule_runs r ON r.schedule_id=s.id
          WHERE r.job_id=jid AND s.space_id=src.memory_id AND s.purpose='scan' AND s.enabled
            AND s.active_version=(src.event->>'version')::bigint AND s.scan_since<=src.received_at;
        IF NOT FOUND THEN
            RETURN '{"op":"local"}'::jsonb;
        END IF;
        RETURN jsonb_build_object('op','scan','symbol',task.scan_symbol,'interval',task.scan_frame,
                                 'side',task.scan_side,'level',task.scan_level::text);
    END IF;
    IF src.event->>'kind'='callback' THEN
        SELECT action INTO op FROM buttons btn JOIN topics t ON t.current_menu=btn.job_id
            WHERE (t.bot_id,t.owner_id,t.topic_id)=(b,o,src.topic_id)
              AND btn.token::text=src.event->>'button' AND btn.reserved_by=jid AND btn.selection=choice
              AND btn.expires_at>now() AND btn.used_at IS NULL;
        IF op='market' THEN
            line := '/signal';
        ELSIF op='signal_card' THEN
            SELECT * INTO card FROM market_runs WHERE space_id=src.memory_id AND job_id=(choice->>'id')::bigint
              AND valid_until>now() AND shown AND mode='signal';
            IF NOT FOUND OR choice->>'op' NOT IN ('explain','follow','backtest','size') THEN
                RETURN jsonb_build_object('text','Карточка устарела. Запроси /signal заново.');
            END IF;
            RETURN jsonb_build_object('op',choice->>'op','id',card.job_id,'snapshot',card.snapshot,'decision',card.decision);
        ELSE
            RETURN jsonb_build_object('text','Кнопка устарела.');
        END IF;
    END IF;
    IF line IN ('Дай сигнал','Проверить рынок','/signal','/backtest','/paper') THEN
        line := CASE WHEN line LIKE '/%' THEN line ELSE '/signal' END||' BTCUSDT 1h';
    END IF;

    parts := regexp_split_to_array(line,' +');
    op := substr(parts[1],2);
    IF op NOT IN ('signal','watch','size','backtest','paper') OR line='/watch' THEN
        RETURN '{"op":"local"}'::jsonb;
    END IF;
    IF parts[2] IS NULL OR parts[2] !~ '^[A-Z0-9]{5,20}$' THEN
        RETURN jsonb_build_object('text',guide);
    END IF;
    IF op='size' THEN
        IF cardinality(parts)<>5 OR array_to_string(parts[3:5],' ') !~ '^[0-9]{1,10}(\.[0-9]{1,8})?( [0-9]{1,10}(\.[0-9]{1,8})?){2}$' THEN
            RETURN jsonb_build_object('text','Формат — /size BTCUSDT цена_входа стоп риск_в_процентах. Десятичный разделитель — точка.');
        END IF;
        RETURN jsonb_build_object('op',op,'symbol',parts[2],'interval','1h','entry',parts[3],'stop',parts[4],'risk',parts[5]);
    END IF;
    IF COALESCE(parts[3],'1h') NOT IN ('15m','1h','4h') OR (cardinality(parts)>3 AND
        (op<>'watch' OR cardinality(parts)<>5 OR parts[4] NOT IN ('above','below','выше','ниже')
         OR parts[5] !~ '^[0-9]{1,10}(\.[0-9]{1,8})?$')) THEN
        RETURN jsonb_build_object('text',guide);
    END IF;
    RETURN jsonb_build_object('op',op,'symbol',parts[2],'interval',COALESCE(parts[3],'1h'),
        'side',CASE WHEN parts[4] IN ('выше','above') THEN 'above' WHEN parts[4] IN ('ниже','below') THEN 'below' END,
        'level',parts[5]);
END $$;

CREATE FUNCTION spot_command(src updates,jid bigint) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    scope bigint := src.memory_id;
    line text := btrim(src.event->>'text');
    cmd text := split_part(line,' ',1);
    args text := btrim(substr(line,length(cmd)+1));
    args_list text[] := regexp_split_to_array(args,' +');
    number_pattern text := '^[0-9]{1,10}(\.[0-9]{1,8})?$';
    balance numeric;
    position_row spot_positions;
    message text;
    value numeric;
    fee numeric;
    amount numeric;
    change numeric;
    guide text := E'Личный журнал спота · USDT. Записи вручную, без отправки заявок.\n/capital 1000 — задать свободные средства\n/position BTCUSDT 0.001 90000 0.1 — пара, количество, цена и комиссия в USDT\n/close ID цена комиссия · /history · /journal решение\n/size BTCUSDT 95000 94000 1 — вход, стоп, риск в %';
BEGIN
    IF cmd='/watch' THEN
        SELECT string_agg(format('#%s · %s · %s',s.id,s.message,CASE WHEN s.enabled THEN 'активно' ELSE 'пауза' END),E'\n' ORDER BY s.id)
          INTO message FROM schedules s WHERE s.space_id=scope AND s.purpose='scan' AND (s.enabled OR s.owner_paused);
        RETURN COALESCE(message,'Список наблюдения пуст.')||
          E'\n/watch BTCUSDT 1h · /watch ETHUSDT 15m выше 3000\nПроверка по закрытию. /unwatch ID · /running · /quiet';
    ELSIF cmd='/unwatch' THEN
        UPDATE schedules SET enabled=false,owner_paused=false,held_at=NULL,resume_at=NULL
          WHERE id::text=args AND space_id=scope AND purpose='scan' AND (enabled OR owner_paused);
        RETURN CASE WHEN FOUND THEN 'Наблюдение отключено.' ELSE 'Проверь номер в /watch.' END;
    END IF;

    SELECT cash INTO balance FROM spot_accounts WHERE space_id=scope FOR UPDATE;
    IF cmd='/capital' AND args ~ number_pattern THEN
        INSERT INTO spot_accounts(space_id,cash) VALUES(scope,args::numeric)
          ON CONFLICT(space_id) DO UPDATE SET cash=excluded.cash;
        message := format('Вручную заданы свободные средства — %s USDT.',args);
        INSERT INTO spot_journal VALUES(jid,scope,'cash',message,now());
        RETURN message;
    ELSIF cmd='/journal' AND args<>'' THEN
        IF length(args)>240 THEN
            RETURN 'Сократи запись до 240 знаков.';
        END IF;
        INSERT INTO spot_journal VALUES(jid,scope,'note',args,now());
        RETURN 'Решение записано в /history.';
    ELSIF cmd IN ('/history','/journal') THEN
        SELECT string_agg(to_char(stamp AT TIME ZONE 'UTC','DD.MM HH24:MI')||' · '||detail,E'\n' ORDER BY stamp DESC)
          INTO message FROM (
            SELECT * FROM (SELECT recorded_at stamp,line_item.line detail FROM spot_journal line_item WHERE space_id=scope
              UNION ALL SELECT created_at,format('%s · %s %s · %s',mode,snapshot#>>'{instrument,contract}',
                  snapshot#>>'{parameters,interval}',decision->>'reason')
                FROM market_runs WHERE space_id=scope AND shown) entries ORDER BY stamp DESC LIMIT 12) recent;
        RETURN E'История · UTC\n'||COALESCE(message,'Записей пока нет.')||E'\n/journal решение';
    END IF;
    IF balance IS NULL THEN
        RETURN guide;
    END IF;

    IF cmd='/position' AND cardinality(args_list)=4 AND args_list[1] ~ '^[A-Z0-9]{1,16}USDT$'
       AND args_list[2] ~ number_pattern AND args_list[3] ~ number_pattern AND args_list[4] ~ number_pattern THEN
        amount := args_list[2]::numeric;
        value := args_list[3]::numeric;
        fee := args_list[4]::numeric;
        change := value*amount+fee;
        IF amount<=0 OR value<=0 OR change>balance THEN
            RETURN 'Проверь положительные цену, количество и свободные средства в /portfolio.';
        END IF;
        INSERT INTO spot_positions(job_id,space_id,symbol,quantity,entry,entry_fee)
            VALUES(jid,scope,args_list[1],amount,value,fee);
        UPDATE spot_accounts SET cash=balance-change WHERE space_id=scope;
        message := format('Запись #%s · %s · %s по %s · комиссия %s USDT. Остаток %s USDT.',
                          jid,args_list[1],amount,value,fee,trim_scale(balance-change));
        INSERT INTO spot_journal VALUES(jid,scope,'open',message,now());
        RETURN message||' Заявка не отправлялась.';
    ELSIF cmd='/close' AND cardinality(args_list)=3 AND args_list[2] ~ number_pattern AND args_list[3] ~ number_pattern THEN
        SELECT * INTO position_row FROM spot_positions WHERE space_id=scope AND job_id::text=args_list[1] AND closed_at IS NULL FOR UPDATE;
        value := args_list[2]::numeric;
        fee := args_list[3]::numeric;
        IF position_row.job_id IS NULL OR value<=0 OR fee>value*position_row.quantity THEN
            RETURN 'Проверь номер открытой записи, цену и комиссию.';
        END IF;
        change := value*position_row.quantity-fee;
        UPDATE spot_positions SET exit=value,exit_fee=fee,closed_at=now() WHERE job_id=position_row.job_id;
        UPDATE spot_accounts SET cash=balance+change WHERE space_id=scope;
        message := format('Закрыта запись #%s по %s · комиссия %s · итог %s USDT. Остаток %s USDT.',
            position_row.job_id,value,fee,trim_scale(change-position_row.entry*position_row.quantity-position_row.entry_fee),
            trim_scale(balance+change));
        INSERT INTO spot_journal VALUES(jid,scope,'close',message,now());
        RETURN message;
    ELSIF cmd IN ('/portfolio','/positions') THEN
        SELECT string_agg(format('#%s · %s · %s по %s USDT',job_id,symbol,quantity,entry),E'\n' ORDER BY job_id DESC)
          INTO message FROM (SELECT * FROM spot_positions WHERE space_id=scope AND closed_at IS NULL
                             ORDER BY job_id DESC LIMIT 20) positions;
        RETURN format(E'Свободно %s USDT · открытые записи (последние 20)\n%s\n\n%s',
                      trim_scale(balance),COALESCE(message,'Открытых позиций нет.'),guide);
    END IF;
    RETURN guide;
END $$;

CREATE FUNCTION spot_size(scope bigint,plan jsonb,snap jsonb,decision jsonb) RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
    meta jsonb := snap->'instrument';
    limits jsonb := meta->'limits';
    tick numeric := (meta->>'step_units')::numeric/100000000;
    step_qty numeric := (limits->>'lot')::numeric/100000000;
    min_qty numeric := (limits->>'minimum')::numeric/100000000;
    max_qty numeric := (limits->>'maximum')::numeric/100000000;
    cap numeric := (limits->>'cap')::numeric/100000000;
    min_value numeric := (limits->>'notional')::numeric/100000000;
    cash_available numeric;
    entry_price numeric := COALESCE((plan->>'entry')::numeric,(decision#>>'{levels,entry}')::numeric*tick);
    stop_price numeric := COALESCE((plan->>'stop')::numeric,(decision#>>'{levels,stop}')::numeric*tick);
    risk numeric := COALESCE((plan->>'risk')::numeric,1);
    cost_rate numeric := ((decision#>>'{rules,fee_bps}')::numeric+(decision#>>'{rules,slippage_bps}')::numeric)/10000;
    loss numeric;
    qty numeric;
BEGIN
    SELECT cash INTO cash_available FROM spot_accounts WHERE space_id=scope;
    IF cash_available IS NULL OR cash_available<=0 THEN
        RETURN 'Укажи свободный капитал в USDT через /capital. Расчёт недоступен.';
    END IF;
    IF snap->>'reason'<>'ready' OR meta->>'currency'<>'USDT' OR step_qty IS NULL OR
       entry_price IS NULL OR stop_price IS NULL OR NOT (snap#>'{metrics,liquidity}' <> 'null'::jsonb) THEN
        RETURN 'Нет актуальных данных, ликвидности или ограничений пары с USDT. Размер не рассчитан.';
    END IF;
    IF risk<=0 OR risk>100 OR entry_price<=stop_price OR stop_price<=0 OR
       mod(entry_price,tick)<>0 OR mod(stop_price,tick)<>0 THEN
        RETURN format('Только покупка на споте. Стоп ниже входа, шаг %s USDT, риск больше 0 и до 100%%.',trim_scale(tick));
    END IF;
    -- Both sides pay costs. div() truncates the number of lots without rounding up.
    loss := entry_price-stop_price+(ceil(entry_price*cost_rate/tick)+ceil(stop_price*cost_rate/tick))*tick;
    qty := step_qty*least(div(cash_available*risk,100*loss*step_qty),
        div(cash_available,(entry_price+ceil(entry_price*cost_rate/tick)*tick)*step_qty),
        div(max_qty,step_qty),div(NULLIF(cap,0),entry_price*step_qty));
    IF qty<min_qty OR qty*stop_price<min_value THEN
        RETURN 'Размер ниже минимума количества или суммы для входа и выхода. Округление вверх отключено.';
    END IF;
    RETURN format(E'%s · расчёт спот · %s\nКоличество %s %s · шаг %s\nВход %s · стоп %s · сумма %s USDT\nРиск %s%% капитала · оценка потери со сборами %s USDT\nДопущения на сторону — комиссия %s б.п. и проскальзывание %s б.п. Фактический выход может быть хуже. Заявка не создавалась.',
        meta->>'contract',CASE meta->>'mode' WHEN 'fixture' THEN 'ДЕМО' ELSE 'публичные данные' END,
        trim_scale(qty),meta->>'base',trim_scale(step_qty),trim_scale(entry_price),trim_scale(stop_price),
        trim_scale(qty*entry_price),risk,trim_scale(qty*loss),decision#>>'{rules,fee_bps}',decision#>>'{rules,slippage_bps}');
END $$;

CREATE FUNCTION follow_market(src updates,jid bigint,plan jsonb,snap jsonb) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    cfg schedule_settings;
    symbol text := snap#>>'{instrument,contract}';
    frame text := snap#>>'{parameters,interval}';
    side text := plan->>'side';
    level numeric := (plan->>'level')::numeric;
    label text := symbol||' · '||frame;
    created bigint;
BEGIN
    SELECT * INTO cfg FROM schedule_settings WHERE bot_id=src.bot_id AND owner_id=src.owner_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'Сначала укажи часовой пояс через /timezone UTC.';
    END IF;
    IF snap->>'reason'<>'ready' THEN
        RETURN 'Нет актуального ряда. Наблюдение не создано.';
    END IF;
    IF side IS NOT NULL THEN
        IF level<=0 OR mod(level*100000000,(snap#>>'{instrument,step_units}')::numeric)<>0 THEN
            RETURN 'Уровень должен быть положительным и соответствовать шагу цены.';
        END IF;
        label := label||CASE WHEN side='above' THEN ' выше ' ELSE ' ниже ' END||level;
    END IF;
    SELECT id INTO created FROM schedules WHERE space_id=src.memory_id AND purpose='scan'
      AND scan_symbol=symbol AND scan_frame=frame AND (enabled OR owner_paused);
    IF FOUND THEN
        RETURN format('Уже есть наблюдение #%s. Для смены условия отправь /unwatch %s.',created,created);
    END IF;
    IF (SELECT count(*) FROM schedules WHERE bot_id=src.bot_id AND owner_id=src.owner_id AND enabled)>=24 THEN
        RETURN 'Нет места для расписания. Проверь /running.';
    END IF;
    INSERT INTO schedules(bot_id,owner_id,topic_id,kind,zone,local_time,message,next_at,purpose,space_id,
                          active_version,scan_symbol,scan_frame,scan_side,scan_level,scan_since)
      VALUES(src.bot_id,src.owner_id,src.topic_id,'daily',cfg.zone,'00:00',label,next_scan(frame,now()),'scan',src.memory_id,
             jid,symbol,frame,side,level,clock_timestamp()) RETURNING id INTO created;
    RETURN format('Наблюдение #%s · %s · %s. Проверка после закрытия свечи. Отмена — /unwatch %s.',
        created,label,CASE snap#>>'{instrument,mode}' WHEN 'fixture' THEN 'ДЕМО' ELSE 'Binance Spot' END,created);
END $$;

CREATE FUNCTION signal_key(title text,operation text,jid bigint) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_array(jsonb_build_object('text',title,'action','signal_card',
        'selection',jsonb_build_object('op',operation,'id',jid)))
$$;

CREATE FUNCTION market_keys(jid bigint,d jsonb) RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    result jsonb := '[]';
BEGIN
    IF d->>'status'='candidate' THEN
        result := signal_key('💡 Объяснить','explain',jid);
    END IF;
    result := result||signal_key('🔔 Следить','follow',jid)||signal_key('📊 Проверить на истории','backtest',jid);
    IF d#>>'{levels,side}'='long' THEN
        result := result||signal_key('Рассчитать размер · 1%','size',jid);
    END IF;
    RETURN result;
END $$;

-- Only the first new close past the threshold notifies. A close on the
-- other side rearms the alert. Manual runs do not consume a scheduled event.
CREATE FUNCTION scan_notify(src updates,jid bigint,snap jsonb,d jsonb) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    task schedules;
    cfg schedule_settings;
    last_ms bigint := (snap->>'closed_ms')::bigint;
    price numeric;
    hit boolean;
BEGIN
    SELECT s.* INTO task FROM schedules s JOIN schedule_runs r ON r.schedule_id=s.id
      WHERE r.job_id=jid AND s.space_id=src.memory_id AND s.purpose='scan' AND s.enabled
        AND s.active_version=(src.event->>'version')::bigint AND s.scan_since<=src.received_at FOR UPDATE OF s;
    IF NOT FOUND OR snap IS NULL OR task.scan_symbol<>snap#>>'{instrument,contract}'
       OR task.scan_frame<>snap#>>'{parameters,interval}' THEN
        RETURN false;
    END IF;
    IF EXISTS (SELECT FROM schedule_runs WHERE job_id=jid AND origin='manual') THEN
        RETURN true;
    END IF;
    SELECT * INTO cfg FROM schedule_settings WHERE bot_id=src.bot_id AND owner_id=src.owner_id;
    IF NOT FOUND OR quiet_end(cfg,now())>now() OR snap->>'reason'<>'ready'
       OR last_ms IS NULL OR last_ms<=task.scan_last THEN
        RETURN false;
    END IF;
    price := (snap#>>'{candles,-1,4}')::numeric*(snap#>>'{instrument,step_units}')::numeric/100000000;
    hit := CASE task.scan_side WHEN 'above' THEN price>task.scan_level WHEN 'below' THEN price<task.scan_level
               ELSE d->>'status'='candidate' END;
    UPDATE schedules SET scan_last=last_ms,scan_hit=hit WHERE id=task.id;
    RETURN hit AND (task.scan_side IS NULL OR NOT task.scan_hit);
END $$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_signals;
CREATE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,
                              p_reply jsonb,p_ttl integer) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    plan jsonb := p_reply->'signal_request';
    op text := plan->>'op';
    d jsonb := p_reply->'decision';
    snap jsonb := COALESCE(plan->'snapshot',p_reply->'market_snapshot');
    result jsonb := p_reply-'decision'-'signal_request'-'replay';
    visible boolean := true;
    expires timestamptz;
    mode_name text;
    execution_record jsonb;
    notice text;
BEGIN
    IF plan IS NULL THEN
        RETURN finish_before_signals(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
    END IF;
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON p.bot_id=m.bot_id AND p.owner_id=m.owner_id AND p.profile->>'id'=m.provider_id::text
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j,t,m;
    IF NOT FOUND THEN
        UPDATE jobs SET state='cancelled',reason='market_context_changed',lease_until=NULL
          WHERE id=p_job AND bot_id=p_bot AND attempt=p_attempt AND state='running' AND lease_until>now();
        RETURN FOUND;
    END IF;

    expires := src.received_at + interval '15 minutes';
    IF snap#>>'{instrument,mode}'='direct' AND snap->>'reason'='ready' THEN
        expires := least(expires,'epoch'::timestamptz+(((snap->>'closed_ms')::bigint+1+
                          (snap#>>'{parameters,width_ms}')::bigint)/1000)*interval '1 second');
    END IF;
    IF plan ? 'id' THEN
        SELECT valid_until INTO expires FROM market_runs WHERE job_id=(plan->>'id')::bigint AND space_id=src.memory_id
         AND snapshot=snap AND decision=d AND mode='signal' AND shown FOR UPDATE;
        IF NOT FOUND OR expires<=clock_timestamp() THEN
            RETURN finish_before_signals(p_bot,p_owner,p_job,p_attempt,
                jsonb_build_object('text','Карточка устарела. Запроси /signal заново.')||
                (p_reply-'text'-'signal_request'-'decision'-'replay'-'material'-'market_snapshot'),p_ttl);
        END IF;
    END IF;

    IF src.event->>'kind'='scan' THEN
        visible := false;
        IF expires>clock_timestamp() THEN
            visible := scan_notify(src,p_job,snap,d);
        END IF;
        IF visible AND plan->>'side' IS NOT NULL THEN
            result := jsonb_set(result,'{text}',to_jsonb(format(E'🔔 Порог %s %s · закрытие %s %s\n%s',
              CASE plan->>'side' WHEN 'above' THEN 'выше' ELSE 'ниже' END,plan->>'level',
              trim_scale((snap#>>'{candles,-1,4}')::numeric*(snap#>>'{instrument,step_units}')::numeric/100000000),
              snap#>>'{instrument,currency}',result->>'text')));
            IF result ? 'material' THEN
                result := jsonb_set(result,'{material,caption}',result->'text');
            END IF;
        END IF;
    ELSIF op='local' THEN
        notice := spot_command(src,p_job);
    ELSIF snap IS NOT NULL AND expires<=clock_timestamp() THEN
        notice := 'Срок снимка истёк. Обнови данные.';
        result := '{}'::jsonb;
    ELSIF snap IS NOT NULL AND op IN ('watch','follow') THEN
        notice := follow_market(src,p_job,plan,snap);
    ELSIF snap IS NOT NULL AND op='size' THEN
        notice := spot_size(src.memory_id,plan,snap,d);
    END IF;

    IF notice IS NOT NULL THEN
        result := result||jsonb_build_object('text',notice);
    ELSIF snap IS NOT NULL AND op IN ('signal','scan','paper','backtest') THEN
        mode_name := CASE WHEN op='scan' THEN 'signal' ELSE op END;
        execution_record := p_reply->'replay';
        IF mode_name<>'backtest' OR execution_record IS NOT NULL THEN
            INSERT INTO market_runs(job_id,space_id,mode,source_job,snapshot,decision,execution,shown,valid_until)
              VALUES(p_job,src.memory_id,mode_name,COALESCE((plan->>'id')::bigint,p_job),snap,
                     CASE WHEN mode_name='backtest' THEN execution_record#>'{log,0,decision}' ELSE d END,
                     execution_record,visible,expires) RETURNING execution INTO execution_record;
            IF mode_name='paper' AND execution_record IS NOT NULL THEN
                result := jsonb_set(result,'{text}',to_jsonb((result->>'text')||E'\n'||
                  CASE WHEN execution_record->>'state'='virtual_entry' THEN
                    format('Виртуальный вход %s %s по %s · затраты входа %s %s. Отдельная проба без изменения счёта.',
                      execution_record->>'quantity',snap#>>'{instrument,base}',execution_record->>'price',
                      execution_record->>'entry_cost',snap#>>'{instrument,currency}')
                  ELSE 'Виртуальный вход пропущен. Условия или ограничения не выполнены.' END));
            END IF;
        END IF;
        IF mode_name='signal' AND snap->>'reason'='ready' THEN
            result := result||jsonb_build_object('buttons',market_keys(p_job,d));
        END IF;
    ELSIF op='explain' THEN
        result := result||jsonb_build_object('buttons',market_keys((plan->>'id')::bigint,d));
    END IF;

    UPDATE updates SET memory_data=true,event=event-'text'
      WHERE bot_id=p_bot AND update_id=src.update_id;
    IF NOT visible THEN
        UPDATE jobs SET state='succeeded',reason='scan_silent',lease_until=NULL WHERE id=p_job;
        RETURN true;
    END IF;
    IF NOT finish_before_signals(p_bot,p_owner,p_job,p_attempt,result,p_ttl) THEN
        RAISE SQLSTATE 'A0123';
    END IF;
    RETURN true;
EXCEPTION WHEN SQLSTATE 'A0123' THEN
    RETURN finish_before_signals(p_bot,p_owner,p_job,p_attempt,jsonb_build_object('text','Кнопка устарела.'),p_ttl);
END $$;

CREATE FUNCTION clear_trading_notes() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM market_runs WHERE space_id=NEW.id;
    DELETE FROM spot_journal WHERE space_id=NEW.id;
    DELETE FROM spot_accounts WHERE space_id=NEW.id;
    UPDATE schedules SET enabled=false,owner_paused=false,scan_level=NULL,scan_side=NULL,
        scan_symbol='REMOVED',message='Наблюдение удалено',scan_last=NULL
      WHERE space_id=NEW.id AND purpose='scan';
    RETURN NEW;
END $$;
CREATE TRIGGER forget_trading_notes AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION clear_trading_notes();

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_runs;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_runs();
    DELETE FROM market_runs WHERE created_at<now()-interval '90 days';
END $$;

INSERT INTO atlas_migrations(version) VALUES (23);
\endif
COMMIT;
