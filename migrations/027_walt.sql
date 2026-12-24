BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=27) AS installed \gset
\if :installed
\else

-- This queue contains typed references and decimal strings, never an OAuth
-- grant, an MCP session, a tool name supplied by the user or a capability.
CREATE TABLE walt_requests (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    attempt int NOT NULL,
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    proposal jsonb NOT NULL,
    started boolean NOT NULL DEFAULT false
);

CREATE TABLE walt_executors (
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    pid int NOT NULL,
    started_at timestamptz NOT NULL,
    checked_at timestamptz NOT NULL,
    ceiling text NOT NULL CHECK (ceiling IN ('off','readonly','paper','confirm','auto')),
    PRIMARY KEY (bot_id,owner_id)
);

CREATE TABLE walt_settings (
    space_id bigint PRIMARY KEY REFERENCES memory_spaces ON DELETE CASCADE,
    mode text NOT NULL DEFAULT 'off' CHECK (mode IN ('off','readonly','paper','confirm','auto')),
    trading boolean NOT NULL DEFAULT false,
    version bigint NOT NULL DEFAULT 0,
    policy jsonb
);

CREATE TABLE walt_watches (
    id bigint PRIMARY KEY REFERENCES jobs,
    space_id bigint NOT NULL REFERENCES walt_settings ON DELETE CASCADE,
    symbol text NOT NULL,
    direction text NOT NULL CHECK (direction IN ('above','below')),
    level numeric NOT NULL CHECK (level>0),
    observed numeric NOT NULL,
    expires_at timestamptz NOT NULL,
    next_at timestamptz NOT NULL DEFAULT now()+interval '15 seconds',
    pending bigint REFERENCES jobs,
    state text NOT NULL DEFAULT 'watching' CHECK (state IN ('watching','triggered','expired','cancelled'))
);
CREATE INDEX walt_watch_due ON walt_watches(next_at) WHERE state='watching';

CREATE TABLE walt_previews (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    space_id bigint NOT NULL REFERENCES walt_settings ON DELETE CASCADE,
    version bigint NOT NULL,
    projection jsonb NOT NULL,
    expires_at timestamptz NOT NULL,
    state text NOT NULL DEFAULT 'waiting_approval'
      CHECK (state IN ('waiting_approval','expired','declined','approved_demo'))
);

CREATE FUNCTION walt_erase() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM walt_requests WHERE space_id=NEW.id;
    DELETE FROM walt_settings WHERE space_id=NEW.id;
    RETURN NEW;
END $$;
CREATE TRIGGER walt_forget AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION walt_erase();

CREATE FUNCTION walt_drop_request() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM walt_requests WHERE job_id=NEW.id;
    RETURN NEW;
END $$;
CREATE TRIGGER walt_job_finished AFTER UPDATE OF state ON jobs FOR EACH ROW
    WHEN (OLD.state='running' AND NEW.state<>'running') EXECUTE FUNCTION walt_drop_request();

CREATE FUNCTION walt_reset(scope bigint) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    UPDATE walt_settings SET mode='off',trading=false WHERE space_id=scope;
    UPDATE walt_watches SET state='cancelled' WHERE space_id=scope AND state='watching';
    UPDATE walt_previews SET state='expired' WHERE space_id=scope AND state='waiting_approval';
END $$;

-- Only one process may hold a grant for this bot. Losing the database
-- session also invalidates pending previews before the next executor starts.
CREATE FUNCTION walt_start(b bigint,o bigint) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    IF NOT pg_try_advisory_lock(hashtextextended('walt:'||b::text,0)) THEN
        RETURN false;
    END IF;
    PERFORM walt_reset(m.id) FROM memory_spaces m JOIN walt_settings s ON s.space_id=m.id
        WHERE m.bot_id=b AND m.owner_id=o;
    RETURN true;
END $$;

CREATE FUNCTION walt_pulse(b bigint,o bigint,capacity int,ceiling_mode text,scope bigint,gen bigint)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    started timestamptz;
    task record;
    incoming bigint;
BEGIN
    SELECT backend_start INTO STRICT started FROM pg_stat_activity WHERE pid=pg_backend_pid();
    INSERT INTO walt_executors VALUES(b,o,pg_backend_pid(),started,clock_timestamp(),ceiling_mode)
      ON CONFLICT(bot_id,owner_id) DO UPDATE SET pid=excluded.pid,started_at=excluded.started_at,
        checked_at=excluded.checked_at,ceiling=excluded.ceiling;

    UPDATE walt_previews p SET state='expired' FROM memory_spaces m WHERE p.space_id=m.id
      AND m.bot_id=b AND m.owner_id=o AND state='waiting_approval' AND expires_at<=now();
    UPDATE walt_watches w SET state='expired' FROM memory_spaces m WHERE w.space_id=m.id
      AND m.bot_id=b AND m.owner_id=o AND state='watching' AND expires_at<=now();
    IF ceiling_mode IN ('paper','off') THEN
        RETURN true;
    END IF;
    FOR task IN SELECT w.id,m.topic_id FROM walt_watches w JOIN memory_spaces m ON m.id=w.space_id
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON p.bot_id=b AND p.owner_id=o AND p.profile->>'id'=m.provider_id::text
      WHERE m.bot_id=b AND m.owner_id=o AND w.state='watching' AND w.next_at<=now() AND w.expires_at>now()
        AND NOT EXISTS (SELECT FROM jobs WHERE id=w.pending AND state IN ('queued','retry_wait','running'))
      ORDER BY w.next_at LIMIT 4 FOR UPDATE OF w SKIP LOCKED LOOP
        BEGIN
            incoming := -nextval('scheduled_update_ids');
            IF enqueue(b,o,jsonb_build_object('kind','walt_tick','topic_id',task.topic_id,
                'update_id',incoming,'watch',task.id),capacity) THEN
                UPDATE walt_watches SET pending=(SELECT id FROM jobs WHERE bot_id=b AND update_id=incoming),
                    next_at=now()+interval '15 seconds' WHERE id=task.id;
            END IF;
        EXCEPTION WHEN raise_exception THEN
            IF SQLERRM='queue_full' THEN
                EXIT;
            END IF;
            RAISE;
        END;
    END LOOP;
    RETURN scope=0 OR EXISTS (SELECT FROM memory_spaces WHERE bot_id=b AND owner_id=o AND id=scope AND generation=gen);
END $$;

CREATE FUNCTION walt_claim(b bigint,o bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    payload jsonb;
BEGIN
    WITH candidate AS (
        SELECT r.job_id FROM walt_requests r JOIN jobs j ON j.id=r.job_id JOIN updates u USING(bot_id,update_id)
          JOIN memory_spaces m ON m.id=r.space_id AND m.id=u.memory_id AND m.generation=u.memory_generation
          JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
          JOIN chat_profiles p ON p.bot_id=b AND p.owner_id=o AND p.profile->>'id'=m.provider_id::text
          WHERE j.bot_id=b AND u.owner_id=o AND j.state='running' AND j.attempt=r.attempt
            AND j.lease_until>now() AND NOT r.started
          ORDER BY j.id LIMIT 1 FOR UPDATE OF r SKIP LOCKED
    )
    UPDATE walt_requests r SET started=true FROM candidate c WHERE r.job_id=c.job_id
      RETURNING r.proposal||jsonb_build_object('space',r.space_id,'job',r.job_id,'attempt',r.attempt) INTO payload;
    RETURN payload;
END $$;

-- Only ordinary, bounded decimal literals may enter arithmetic or messages.
CREATE FUNCTION walt_amount(value text) RETURNS numeric LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE WHEN value ~ '^-?[0-9]{1,14}(\.[0-9]{1,12})?$' THEN trim_scale(value::numeric) END
$$;

CREATE FUNCTION walt_policy(scope bigint,parts text[]) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    v bigint;
BEGIN
    IF cardinality(parts)<>11 OR parts[3] !~ '^[A-Z0-9]{1,15}-USDC$' OR
       EXISTS (SELECT FROM unnest(parts[4:11]) n WHERE COALESCE(walt_amount(n),0)<=0) OR
       parts[4] !~ '^[1-9][0-9]{0,2}$' OR parts[8] !~ '^[1-9][0-9]?$' OR
       parts[10] !~ '^[1-9][0-9]?$' OR parts[11] !~ '^[1-9][0-9]{0,3}$' THEN
        RETURN E'Нужны контракт, плечо, риск на сделку, дневной предел потерь, экспозиция, число позиций, минимальный остаток, срок данных в секундах и отклонение в б.п.\nПример для эмулятора — /walt policy BTC-USDC 3 10 40 200 2 20 30 50';
    END IF;
    UPDATE walt_settings SET policy=jsonb_build_object('symbol',parts[3],'leverage',parts[4]::int,
        'risk',parts[5],'daily_loss',parts[6],'exposure',parts[7],'positions',parts[8]::int,
        'reserve',parts[9],'age',parts[10]::int,'deviation',parts[11]::int),
        version=version+1,mode=CASE WHEN mode IN ('confirm','auto') THEN 'readonly' ELSE mode END
      WHERE space_id=scope RETURNING version INTO v;
    UPDATE walt_previews SET state='expired' WHERE space_id=scope AND state='waiting_approval';
    RETURN format('Политика v%s · %s. Предыдущие решения отменены. Для демо открой отдельное подключение /walt connect trade, затем /walt mode confirm.',v,parts[3]);
END $$;

CREATE FUNCTION walt_projection(snapshot jsonb,symbol text) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    contract jsonb := snapshot->'contract';
    rate jsonb := snapshot->'rate';
    balance jsonb;
    stamp numeric := walt_amount(COALESCE(rate->>'timestamp_ms',rate->>'timestamp'));
    current_price numeric := walt_amount(COALESCE(rate->>'price',rate->>'rate'));
    mark numeric := walt_amount(rate->>'mark_price');
    available numeric;
    max_leverage numeric := walt_amount(contract->>'max_leverage');
    floor_amount numeric := walt_amount(COALESCE(contract->>'min_margin_quote',contract->>'min_margin'));
    positions jsonb := snapshot->'positions';
    orders jsonb := snapshot->'orders';
    results jsonb := snapshot->'results';
    active_orders int;
    opened int;
    filled numeric;
    age numeric;
BEGIN
    IF jsonb_typeof(snapshot->'accounts') IS DISTINCT FROM 'array' OR
       jsonb_typeof(positions) IS DISTINCT FROM 'array' OR jsonb_typeof(orders) IS DISTINCT FROM 'array' OR
       jsonb_typeof(results) IS DISTINCT FROM 'object' OR
       COALESCE(contract->>'contract_name',contract->>'name') IS DISTINCT FROM symbol OR
       COALESCE(contract->>'contract_id',contract->>'id') IS NULL OR
       COALESCE(rate->>'contract_id',rate->>'contractId',contract->>'contract_id',contract->>'id')
            IS DISTINCT FROM COALESCE(contract->>'contract_id',contract->>'id') THEN
        RETURN NULL;
    END IF;
    IF jsonb_array_length(snapshot->'accounts')=0 THEN
        available := 0;
    ELSE
        SELECT a INTO balance FROM jsonb_array_elements(snapshot->'accounts') a
          WHERE COALESCE(a->>'type','agent') IN ('agent','perps','agentic') AND
                COALESCE(a->>'currency',a->>'asset')='USDT';
        IF balance IS NULL OR (SELECT count(*) FROM jsonb_array_elements(snapshot->'accounts') a
           WHERE COALESCE(a->>'type','agent') IN ('agent','perps','agentic') AND
                 COALESCE(a->>'currency',a->>'asset')='USDT')<>1 THEN
            RETURN NULL;
        END IF;
        available := walt_amount(COALESCE(balance->>'available',balance->>'available_balance',balance->>'balance'));
    END IF;
    IF available IS NULL OR available<0 OR COALESCE(current_price,0)<=0 OR
       COALESCE(max_leverage,0)<=0 OR stamp IS NULL THEN
        RETURN NULL;
    END IF;
    IF stamp<100000000000 THEN
        stamp := stamp*1000;
    END IF;
    age := extract(epoch FROM clock_timestamp())-stamp/1000;
    IF age < -2 OR age>60 THEN
        RETURN NULL;
    END IF;

    SELECT count(*) INTO active_orders FROM jsonb_array_elements(orders) a
      WHERE a->>'status' IN ('pending','processing','processed');
    SELECT count(*) INTO opened FROM jsonb_array_elements(positions) a WHERE a->>'status'<>'closed';
    SELECT walt_amount(a->>'filled_price') INTO filled FROM jsonb_array_elements(orders) a
      WHERE a->>'status' IN ('filled','partially_filled') AND walt_amount(a->>'filled_price')>0 LIMIT 1;
    RETURN jsonb_build_object('price',current_price,'mark',mark,'filled',filled,'available',available,
        'leverage',max_leverage,'minimum',floor_amount,'active',active_orders,'opened',opened,'age',age,
        'stamp',stamp,'result',walt_amount(COALESCE(results->>'net_pnl_quote',results->>'net_result_quote')),
        'issues',(snapshot#>>'{readiness,issues}')::int);
END $$;


-- The preparation path is enabled only on the emulator. Prices, notional
-- exposure and the worst case at the stop are recomputed from fresh evidence.
CREATE FUNCTION walt_check(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    cfg walt_settings;
    p jsonb;
    policy jsonb;
    snap jsonb := input->'snapshot';
    quote jsonb;
    price numeric;
    margin numeric;
    leverage numeric;
    observation numeric;
    tp numeric;
    sl numeric;
    direction int;
    fee_rate numeric := walt_amount(snap#>>'{contract,taker_fee_rate}');
    step numeric := walt_amount(snap#>>'{contract,tick_size}');
    losses numeric := walt_amount(snap#>>'{results,daily_loss_quote}');
    exposure numeric;
    fee numeric;
    risk numeric;
    deny jsonb := '{"error":"policy"}'::jsonb;
BEGIN
    SELECT r.proposal INTO p FROM walt_requests r JOIN jobs j ON j.id=r.job_id
      JOIN updates u USING(bot_id,update_id)
      WHERE j.id=(input->>'job')::bigint AND j.bot_id=b AND u.owner_id=o AND r.started AND
        j.state='running' AND j.attempt=(input->>'attempt')::int AND j.lease_until>now()
        AND r.proposal->>'op'='preview';
    SELECT * INTO cfg FROM walt_settings WHERE space_id=(p->>'space')::bigint;
    policy := cfg.policy;
    IF NOT FOUND OR cfg.mode NOT IN ('confirm','auto') OR NOT cfg.trading OR cfg.version<>(p->>'version')::bigint
       OR policy->>'symbol' IS DISTINCT FROM p->>'symbol'
       OR NOT (policy ?& ARRAY['symbol','leverage','risk','daily_loss','exposure','positions','reserve','age','deviation'])
       OR EXISTS (SELECT FROM jsonb_each_text(policy) WHERE key<>'symbol' AND COALESCE(walt_amount(value),0)<=0) THEN
        RETURN deny;
    END IF;
    quote := walt_projection(snap,p->>'symbol');
    IF quote IS NULL OR (quote->>'issues')::int<>0 OR snap#>>'{readiness,ready}' IS DISTINCT FROM 'true'
       OR (quote->>'age')::numeric>(policy->>'age')::int OR (quote->>'active')::int<>0
       OR (quote->>'opened')::int>=(policy->>'positions')::int OR
       fee_rate IS NULL OR fee_rate<0 OR losses IS NULL OR losses<0 OR COALESCE(step,0)<=0
       OR COALESCE((quote->>'minimum')::numeric,0)<=0 OR
       EXISTS (SELECT FROM jsonb_array_elements(snap->'positions') a WHERE a->>'status' IS DISTINCT FROM 'closed'
               AND (a->>'contract_name' IS NULL OR a->>'contract_name'=p->>'symbol'
                    OR COALESCE(walt_amount(a->>'notional_quote'),0)<=0)) THEN
        RETURN deny;
    END IF;

    price := (quote->>'price')::numeric;
    observation := walt_amount(p->>'observed');
    margin := walt_amount(p->>'margin');
    leverage := walt_amount(p->>'leverage');
    tp := walt_amount(p->>'target');
    sl := walt_amount(p->>'stop');
    direction := CASE p->>'side' WHEN 'long' THEN 1 WHEN 'short' THEN -1 END;
    IF direction IS NULL OR COALESCE(observation,0)<=0 OR COALESCE(margin,0)<=0 OR
       COALESCE(leverage,0)<1 OR leverage<>trunc(leverage) OR COALESCE(tp,0)<=0 OR COALESCE(sl,0)<=0
       OR mod(tp,step)<>0 OR mod(sl,step)<>0 OR (tp-price)*direction<=0 OR (price-sl)*direction<=0
       OR leverage>least((policy->>'leverage')::numeric,(quote->>'leverage')::numeric)
       OR margin<(quote->>'minimum')::numeric
       OR abs(observation-price)*10000>observation*(policy->>'deviation')::int THEN
        RETURN deny;
    END IF;

    SELECT COALESCE(sum(walt_amount(a->>'notional_quote')),0) INTO exposure
        FROM jsonb_array_elements(snap->'positions') a WHERE a->>'status'<>'closed';
    fee := ceil(margin*leverage*fee_rate*(price+sl)/price*100000000)/100000000;
    risk := ceil(margin*leverage*abs(price-sl)/price*100000000)/100000000+fee;
    IF risk>(policy->>'risk')::numeric OR risk>=margin OR losses+risk>(policy->>'daily_loss')::numeric
       OR margin*leverage+exposure>(policy->>'exposure')::numeric
       OR (quote->>'available')::numeric-margin-fee<(policy->>'reserve')::numeric THEN
        RETURN deny;
    END IF;

    RETURN jsonb_build_object('fee',trim_scale(fee),'risk',trim_scale(risk),'version',cfg.version,
      'arguments',jsonb_build_object('contractId',COALESCE(snap#>'{contract,contract_id}',snap#>'{contract,id}'),
            'side',p->>'side','margin',margin::text,'leverage',leverage::int,'price',price::text,
            'takeProfit',tp::text,'stopLoss',sl::text));
END $$;

CREATE FUNCTION walt_submit(src updates,jid bigint,attempt_no int) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    words text[] := regexp_split_to_array(btrim(src.event->>'text'),' +');
    scope bigint := src.memory_id;
    op text := COALESCE(words[2],'help');
    pair text := COALESCE(words[3],'BTC-USDC');
    p jsonb := '{}';
    cfg walt_settings;
    engine walt_executors;
    observe walt_watches;
    listing text;
    help text := E'Walt · отдельный агентский субсчёт\n/walt connect · /walt account · /walt contracts\n/walt price BTC-USDC · /walt positions · /walt orders BTC-USDC · /walt results\n/walt watch BTC-USDC above 102000 60 · /walt watches · /walt unwatch ID\n/walt policy · /walt mode · /walt disconnect';
BEGIN
    INSERT INTO walt_settings(space_id) VALUES(scope) ON CONFLICT DO NOTHING;
    SELECT * INTO STRICT cfg FROM walt_settings WHERE space_id=scope FOR UPDATE;
    SELECT e.* INTO engine FROM walt_executors e JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
        WHERE bot_id=src.bot_id AND owner_id=src.owner_id AND e.checked_at>now()-interval '45 seconds';
    IF src.event->>'kind'='walt_tick' THEN
        SELECT * INTO observe FROM walt_watches WHERE id=(src.event->>'watch')::bigint AND pending=jid
          AND space_id=scope AND state='watching' AND expires_at>now();
        IF NOT FOUND OR engine.pid IS NULL OR cfg.mode='off' THEN
            RETURN '';
        END IF;
        op := 'tick';
        pair := observe.symbol;
        p := jsonb_build_object('watch',observe.id);
    ELSIF op='help' THEN
        RETURN help||E'\nРежим — '||cfg.mode||' · исполнитель — '||COALESCE(engine.ceiling,'нет связи');
    ELSIF op='watches' THEN
        SELECT string_agg(format('#%s · %s %s %s · до %s UTC · %s',id,symbol,direction,level,
          to_char(expires_at AT TIME ZONE 'UTC','DD.MM HH24:MI'),CASE state WHEN 'watching' THEN 'наблюдаю'
          WHEN 'triggered' THEN 'уровень достигнут' WHEN 'expired' THEN 'срок истёк' ELSE 'отменено' END),E'\n')
        INTO listing FROM (SELECT * FROM walt_watches WHERE space_id=scope ORDER BY id DESC LIMIT 12) w;
        RETURN COALESCE(listing,'Наблюдений нет.');
    ELSIF op='unwatch' THEN
        UPDATE walt_watches SET state='cancelled' WHERE space_id=scope AND id::text=words[3] AND state='watching';
        RETURN CASE WHEN FOUND THEN 'Наблюдение отменено.' ELSE 'Активное наблюдение не найдено.' END;
    ELSIF op='policy' THEN
        RETURN walt_policy(scope,words);
    ELSIF op='mode' THEN
        IF cardinality(words)<>3 OR words[3] NOT IN ('off','readonly','paper','confirm','auto') THEN
            RETURN format('Режим %s · политика v%s. Варианты — off, readonly, paper, confirm, auto. Для торговли начни с confirm.',cfg.mode,cfg.version);
        END IF;
        IF words[3] IN ('confirm','auto') THEN
            IF NOT cfg.trading OR cfg.policy IS NULL OR engine.ceiling IS NULL OR engine.ceiling NOT IN ('confirm','auto') OR
               (words[3]='auto' AND (engine.ceiling<>'auto' OR cfg.mode<>'confirm')) THEN
                RETURN 'Нужны лимиты и отдельный доступ perps.trade на эмуляторе. Сначала включи confirm.';
            END IF;
            UPDATE walt_settings SET mode=words[3] WHERE space_id=scope;
            RETURN 'ДЕМО · режим '||words[3]||'. Требуется подтверждение каждого предпросмотра. Автономное исполнение недоступно.';
        END IF;
        op := words[3];
        pair := 'BTC-USDC';
    ELSIF op='connect' AND cardinality(words)=3 AND words[3]='trade' THEN
        op := 'trade';
        pair := 'BTC-USDC';
    ELSIF op='watch' THEN
        IF cardinality(words)<>6 OR words[4] NOT IN ('above','below') OR COALESCE(walt_amount(words[5]),0)<=0
           OR words[6] !~ '^[1-9][0-9]{0,3}$' OR (SELECT count(*) FROM walt_watches WHERE space_id=scope AND state='watching')>=12 THEN
            RETURN 'Пример — /walt watch BTC-USDC above 102000 60. Направление above или below, срок в минутах. Проверь /walt watches.';
        END IF;
        p := jsonb_build_object('direction',words[4],'level',words[5],'minutes',words[6]::int);
    ELSIF op='preview' THEN
        IF cardinality(words)<>9 OR words[4] NOT IN ('long','short') OR
            EXISTS (SELECT FROM unnest(words[5:9]) n WHERE COALESCE(walt_amount(n),0)<=0) THEN
            RETURN 'Формат — /walt preview BTC-USDC long 10 2 100000 105000 98000. Маржа, плечо, наблюдение, цель, стоп.';
        END IF;
        IF cfg.mode NOT IN ('confirm','auto') OR NOT cfg.trading THEN
            RETURN 'Для предпросмотра нужен отдельный доступ perps.trade и режим confirm.';
        END IF;
        p := jsonb_build_object('side',words[4],'margin',words[5],'leverage',words[6],
             'observed',words[7],'target',words[8],'stop',words[9]);
    ELSIF NOT ((op IN ('connect','disconnect','contracts') AND cardinality(words)=2)
       OR (op IN ('account','price','positions','orders','results') AND cardinality(words) BETWEEN 2 AND 3)) THEN
        RETURN help;
    END IF;

    IF pair !~ '^[A-Z0-9]{1,15}-USDC$' THEN
        RETURN 'Укажи название из /walt contracts, например BTC-USDC.';
    END IF;
    IF op IN ('off','disconnect','paper','readonly','connect','trade') THEN
        IF op='trade' AND (engine.ceiling IS NULL OR engine.ceiling NOT IN ('confirm','auto')
            OR cfg.policy IS NULL OR cfg.mode<>'readonly' OR cfg.trading) THEN
            RETURN 'Для отдельного perps.trade нужны чтение, лимиты и разрешение демо-исполнителя.';
        END IF;
        PERFORM walt_reset(scope);
        IF op='readonly' THEN
            op := 'connect';
        END IF;
    END IF;
    IF engine.pid IS NULL THEN
        RETURN 'Исполнитель Walt недоступен. Проверь /status.';
    END IF;
    IF engine.ceiling='off' THEN
        RETURN 'Walt выключен · TRADING_MODE=off. Клиент не запущен.';
    END IF;
    IF engine.ceiling='paper' THEN
        RETURN 'Выбран виртуальный режим. Открой /paper account. Подключения к Walt нет.';
    END IF;
    IF cfg.mode IN ('off','paper') AND op NOT IN ('connect','disconnect','off','trade','paper','account') THEN
        RETURN 'Сначала подключи чтение через /walt connect.';
    END IF;
    INSERT INTO walt_requests VALUES(jid,attempt_no,scope,p||jsonb_build_object('space',scope,'op',op,
        'generation',src.memory_generation,'symbol',pair,'policy',cfg.policy IS NOT NULL,'version',cfg.version),false);
    UPDATE jobs SET lease_until=now()+interval '12 seconds',reason='walt_pending' WHERE id=jid;
    RETURN NULL;
END $$;


CREATE FUNCTION walt_decide(src updates,jid bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    choice jsonb;
    item walt_previews;
    cfg walt_settings;
    accepted boolean;
BEGIN
    SELECT selection INTO choice FROM buttons b JOIN topics t ON b.job_id=t.current_menu
      WHERE b.reserved_by=jid AND b.action='walt_decide' AND b.token::text=src.event->>'button'
        AND b.expires_at>clock_timestamp() AND b.used_at IS NULL AND t.bot_id=src.bot_id
        AND t.owner_id=src.owner_id AND t.topic_id=src.topic_id FOR UPDATE OF b,t;
    SELECT * INTO cfg FROM walt_settings WHERE space_id=src.memory_id FOR UPDATE;
    SELECT * INTO item FROM walt_previews WHERE job_id=(choice->>'id')::bigint AND space_id=src.memory_id FOR UPDATE;
    IF NOT FOUND OR item.version<>cfg.version OR cfg.mode NOT IN ('confirm','auto') OR NOT cfg.trading
       OR item.expires_at<=clock_timestamp() OR item.state<>'waiting_approval' OR NOT EXISTS (
            SELECT FROM walt_executors e JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
            WHERE e.bot_id=src.bot_id AND e.owner_id=src.owner_id AND e.ceiling IN ('confirm','auto')) THEN
        RETURN jsonb_build_object('text','Предпросмотр устарел. Запроси /walt preview заново.','buttons','[]'::jsonb);
    END IF;
    accepted := choice->>'decision'='approve';
    UPDATE walt_previews SET state=CASE WHEN accepted THEN 'approved_demo' ELSE 'declined' END WHERE job_id=item.job_id;
    RETURN jsonb_build_object('text',CASE WHEN accepted THEN 'ДЕМО · решение по этой версии принято. Исполнение отключено.'
         ELSE 'Предпросмотр отклонён. Заявка не отправлена.' END,'buttons','[]'::jsonb);
END $$;

CREATE FUNCTION walt_preview(scope bigint,jid bigint,p jsonb,r jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    deadline timestamptz;
    a jsonb := r->'arguments';
    body text;
    cfg walt_settings;
BEGIN
    SELECT * INTO STRICT cfg FROM walt_settings WHERE space_id=scope FOR UPDATE;
    IF r->'app_required'='true'::jsonb THEN
        INSERT INTO walt_previews(job_id,space_id,version,projection,expires_at)
          VALUES(jid,scope,cfg.version,r,clock_timestamp()+interval '90 seconds');
        RETURN jsonb_build_object('text','ДЕМО · требуется подтверждение в Walt. Автономное исполнение недоступно. Статус — waiting_approval.');
    END IF;
    IF cfg.version IS DISTINCT FROM (r->>'version')::bigint OR NOT cfg.trading OR cfg.mode NOT IN ('confirm','auto')
        OR r->>'expiresAt' !~ '^[0-9]{13}$' OR jsonb_typeof(r->'warnings') IS DISTINCT FROM 'array' THEN
        RETURN jsonb_build_object('text','Условия изменились. Запроси новый предпросмотр.');
    END IF;
    deadline := 'epoch'::timestamptz+((r->>'expiresAt')::bigint/1000)*interval '1 second';
    IF deadline<=clock_timestamp() OR deadline>now()+interval '3 minutes' THEN
        RETURN jsonb_build_object('text','Срок предпросмотра истёк. Запроси новый.');
    END IF;

    UPDATE walt_previews SET state='expired' WHERE space_id=scope AND state='waiting_approval';
    INSERT INTO walt_previews(job_id,space_id,version,projection,expires_at) VALUES(jid,scope,cfg.version,r,deadline);
    body := format(E'ДЕМО · предпросмотр #%s · политика v%s\n%s %s · маржа %s USDT · %sx\nНаблюдение %s · ориентир входа %s USDC\nЦель %s · стоп %s\nРасчёт комиссий %s · риск до стопа %s USDT\nПредупреждения · %s\nДо %s UTC. Требуется отдельное решение. Исполнение отключено.',
        jid,cfg.version,p->>'symbol',a->>'side',a->>'margin',a->>'leverage',p->>'observed',a->>'price',
        a->>'takeProfit',a->>'stopLoss',r->>'fee',r->>'risk',left(r->>'warnings',300),
        to_char(deadline AT TIME ZONE 'UTC','DD.MM HH24:MI:SS'));
    RETURN jsonb_build_object('text',body,'buttons',jsonb_build_array(
        jsonb_build_object('text','Подтвердить демо','action','walt_decide','selection',jsonb_build_object('id',jid,'decision','approve')),
        jsonb_build_object('text','Отклонить','action','walt_decide','selection',jsonb_build_object('id',jid,'decision','reject'))));
END $$;

CREATE FUNCTION walt_summary(scope bigint,jid bigint,p jsonb,r jsonb,fixture boolean) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    op text := p->>'op';
    symbol_name text := p->>'symbol';
    snap jsonb := r->'snapshot';
    quote jsonb;
    item walt_watches;
    error_code text := r->>'error';
    body text;
    details text;
    current_price numeric;
    prefix text := CASE WHEN fixture THEN E'ДЕМО · синтетические данные\n' ELSE '' END;
BEGIN
    IF r ? 'link' THEN
        RETURN E'Walt · только чтение perps.readonly. Открой ссылку на устройстве с перенаправлением порта исполнения, выбери субсчёт и подтверди доступ в Walt. В течение трёх минут отправь /walt account.\n'||(r->>'link');
    ELSIF r ? 'disconnected' THEN
        PERFORM walt_reset(scope);
        IF op='paper' THEN
            UPDATE walt_settings SET mode='paper' WHERE space_id=scope;
            RETURN 'Виртуальный режим · /paper account. Подключение к Walt отключено.';
        END IF;
        RETURN 'Подключение отключено локально. Для отзыва на стороне Walt отключи агента в приложении. Позиции не закрывались.';
    ELSIF error_code IS NOT NULL THEN
        IF error_code IN ('restricted','revoked','disconnected','off','scope') THEN
            PERFORM walt_reset(scope);
        END IF;
        IF op='tick' AND error_code NOT IN ('restricted','revoked','disconnected') THEN
            RETURN '';
        END IF;
        RETURN prefix||CASE error_code
          WHEN 'restricted' THEN 'Walt отказал в доступе. Проверь доступность сервиса в регионе и разрешения.'
          WHEN 'revoked' THEN 'Доступ отозван или выданные права не совпадают. Подключись заново через /walt connect.'
          WHEN 'scope' THEN 'Walt привязан к другой области. Отключи его в исходной теме.'
          WHEN 'pending' THEN 'Заверши авторизацию в Walt и повтори /walt account.'
          WHEN 'schema' THEN 'Контракт, инструмент или схема Walt недоступны. Расчёт остановлен.'
          WHEN 'disconnected' THEN 'Нет активного доступа. Используй /walt connect.'
          WHEN 'policy' THEN 'Предпросмотр запрещён. Проверь лимиты, цену, позиции и свежесть данных.'
          WHEN 'trade_denied' THEN 'Торговый доступ недоступен. Проверь отдельное подключение и лимиты.'
          WHEN 'preview' THEN 'Walt не подтвердил параметры. Предпросмотр недоступен.'
          ELSE 'Walt недоступен. Данные не подтверждены.' END;
    END IF;

    quote := walt_projection(snap,symbol_name);
    IF quote IS NULL THEN
        RETURN CASE WHEN op='tick' THEN '' ELSE 'Нет свежих проверенных данных субсчёта Walt.' END;
    END IF;
    current_price := (quote->>'price')::numeric;
    IF op IN ('connect','trade','account') THEN
        UPDATE walt_settings SET trading=(r->>'trade')::boolean,
          mode=CASE WHEN op='account' AND mode IN ('confirm','auto') AND (r->>'trade')::boolean
                    THEN mode ELSE 'readonly' END WHERE space_id=scope;
    END IF;
    IF op='tick' THEN
        SELECT * INTO item FROM walt_watches WHERE id=(p->>'watch')::bigint AND pending=jid
          AND space_id=scope AND state='watching' AND expires_at>clock_timestamp() FOR UPDATE;
        IF NOT FOUND OR (item.direction='above' AND current_price<item.level)
          OR (item.direction='below' AND current_price>item.level) THEN
            RETURN '';
        END IF;
        UPDATE walt_watches SET state='triggered' WHERE id=item.id;
        RETURN prefix||format('Walt · %s достиг уровня %s. Наблюдение %s, сейчас %s USDC. Заявка не создавалась.',
            symbol_name,item.level,item.observed,current_price);
    ELSIF op='watch' THEN
        INSERT INTO walt_watches(id,space_id,symbol,direction,level,observed,expires_at)
          VALUES(jid,scope,symbol_name,p->>'direction',(p->>'level')::numeric,current_price,
                 now()+make_interval(mins=>(p->>'minutes')::int)) RETURNING * INTO item;
        RETURN prefix||format('Наблюдение #%s · %s · %s %s. Сейчас %s USDC. До %s UTC. Это оповещение, заявки на площадке нет.',
            jid,symbol_name,item.direction,item.level,current_price,to_char(item.expires_at AT TIME ZONE 'UTC','DD.MM HH24:MI'));
    END IF;

    body := prefix||format(E'Walt · агентский субсчёт · %s\nДоступно %s USDT · замечаний готовности %s\n%s · плечо до %sx · минимум %s USDC\nРасчётная цена %s · mark price %s USDC\nЦена последнего исполнения %s USDC\nПозиции %s · активные заявки по контракту %s\nРезультат после расходов %s USDC · %s UTC',
        CASE WHEN (r->>'trade')::boolean THEN 'perps.trade · демо' ELSE 'perps.readonly' END,
        quote->>'available',quote->>'issues',symbol_name,quote->>'leverage',COALESCE(quote->>'minimum','—'),
        current_price,COALESCE(quote->>'mark','—'),COALESCE(quote->>'filled','—'),quote->>'opened',
        quote->>'active',COALESCE(quote->>'result','—'),
        to_char(('epoch'::timestamptz+((quote->>'stamp')::bigint/1000)*interval '1 second') AT TIME ZONE 'UTC','DD.MM.YYYY HH24:MI:SS'));
    IF op='contracts' THEN
        SELECT string_agg(format('%s · до %sx · мин. %s',COALESCE(a->>'contract_name',a->>'name'),
            walt_amount(a->>'max_leverage'),walt_amount(a->>'min_margin_quote')),E'\n') INTO details
          FROM jsonb_array_elements(snap->'contracts') a WHERE COALESCE(a->>'contract_name',a->>'name') ~ '^[A-Z0-9]{1,15}-USDC$';
    ELSIF op='positions' THEN
        SELECT string_agg(format('%s · %s · объём %s · вход %s · фандинг %s',a->>'contract_name',a->>'side',
            walt_amount(a->>'value_base'),walt_amount(a->>'avg_entry_price'),walt_amount(a->>'funding_paid_quote')),E'\n')
          INTO details FROM jsonb_array_elements(snap->'positions') a WHERE a->>'contract_name' ~ '^[A-Z0-9]{1,15}-USDC$'
            AND a->>'side' IN ('long','short') AND a->>'status'<>'closed';
    ELSIF op='orders' THEN
        SELECT string_agg(format('%s · исполнено %s по %s · комиссия %s',a->>'status',
            walt_amount(a->>'filled_base_amount'),walt_amount(a->>'filled_price'),walt_amount(a->>'total_fee_charged')),E'\n')
          INTO details FROM jsonb_array_elements(snap->'orders') a WHERE a->>'status' IN
            ('filled','partially_filled','pending','processed','processing','failed','canceled');
    ELSIF op='results' THEN
        details := format('Комиссии %s · фандинг %s USDC',walt_amount(snap#>>'{results,total_fee_quote}'),
                          walt_amount(snap#>>'{results,funding_paid_quote}'));
    ELSIF op='trade' THEN
        details := 'Права подключены отдельно. Для включения предпросмотра выбери /walt mode confirm.';
    ELSE
        details := 'Цена при рыночном входе служит ориентиром проскальзывания. Для уведомления — /walt watch.';
    END IF;
    RETURN body||E'\n'||COALESCE(left(details,2600),'Записей нет.');
END $$;


ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_walt;
CREATE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt int,p_reply jsonb,p_ttl int)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    p jsonb;
    r jsonb := p_reply->'walt_response';
    answer jsonb;
    body text;
    fixture boolean := p_reply->'fixture'='true'::jsonb;
BEGIN
    IF NOT (p_reply ? 'walt_request' OR p_reply ? 'walt_response') THEN
        RETURN finish_before_walt(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
    END IF;
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles profile ON profile.bot_id=m.bot_id AND profile.owner_id=m.owner_id
        AND profile.profile->>'id'=m.provider_id::text
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j,t,m;
    IF NOT FOUND THEN
        UPDATE jobs SET state='cancelled',reason='walt_scope_changed',lease_until=NULL
          WHERE id=p_job AND bot_id=p_bot AND attempt=p_attempt AND state='running'
            AND lease_until>now() AND EXISTS(SELECT FROM updates u WHERE u.bot_id=p_bot
              AND u.update_id=jobs.update_id AND u.owner_id=p_owner);
        RETURN FOUND;
    END IF;
    IF src.event->>'kind'='callback' THEN
        answer := walt_decide(src,p_job);
    ELSIF src.event->>'kind'='walt_tick' OR (src.event->>'kind'='text' AND src.event->>'text' ~ '^/walt( |$)') THEN
        IF r IS NULL THEN
            body := walt_submit(src,p_job,p_attempt);
            IF body IS NULL THEN
                RETURN true;
            END IF;
        ELSE
            SELECT proposal INTO p FROM walt_requests WHERE job_id=p_job AND attempt=p_attempt AND started
              AND space_id=src.memory_id AND (proposal->>'generation')::bigint=src.memory_generation;
            IF NOT FOUND THEN
                RETURN false;
            END IF;
            IF fixture AND p->>'op'='preview' AND (r ? 'arguments' OR r ? 'app_required') THEN
                answer := walt_preview(src.memory_id,p_job,p,r);
            ELSE
                body := walt_summary(src.memory_id,p_job,p,r,fixture);
            END IF;
        END IF;
    ELSE
        RETURN false;
    END IF;

    UPDATE updates SET memory_data=true,event=event-'text' WHERE bot_id=p_bot AND update_id=src.update_id;
    IF body='' THEN
        UPDATE jobs SET state='succeeded',reason='walt_silent',lease_until=NULL WHERE id=p_job;
        RETURN true;
    END IF;
    IF NOT finish_job(p_bot,p_owner,p_job,p_attempt,COALESCE(answer,jsonb_build_object('text',body)),p_ttl) THEN
        RAISE SQLSTATE 'A0127';
    END IF;
    RETURN true;
EXCEPTION WHEN SQLSTATE 'A0127' THEN
    RETURN false;
END $$;

ALTER FUNCTION status_report(bigint,bigint,bigint,timestamptz) RENAME TO status_before_walt;
CREATE FUNCTION status_report(p_bot bigint,p_owner bigint,p_job bigint,stamp timestamptz)
RETURNS text LANGUAGE sql STABLE AS $$
    SELECT status_before_walt(p_bot,p_owner,p_job,stamp)||E'\nWalt — '||COALESCE((
        SELECT CASE WHEN a.pid IS NULL THEN 'остановлен'
                    WHEN e.checked_at<stamp-interval '10 seconds' THEN 'нет свежих данных'
                    ELSE 'исполнитель работает · '||e.ceiling END||' · '||
                    to_char(e.checked_at AT TIME ZONE 'UTC','DD.MM HH24:MI:SS')
        FROM walt_executors e LEFT JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
        WHERE e.bot_id=p_bot AND e.owner_id=p_owner),'нет данных')
$$;

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_walt;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_walt();
    DELETE FROM walt_previews WHERE expires_at<now()-interval '7 days';
    DELETE FROM walt_watches WHERE expires_at<now()-interval '7 days';
END $$;

INSERT INTO atlas_migrations(version) VALUES(27);
\endif
COMMIT;
