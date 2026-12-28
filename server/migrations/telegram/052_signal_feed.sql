BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=52) AS installed \gset
\if :installed
\else

-- Signal preferences follow the project, topic, provider and memory generation.
-- Alerts for an explicit price threshold have their own schedule.
CREATE TABLE signal_preferences (
    space_id bigint PRIMARY KEY REFERENCES memory_spaces ON DELETE CASCADE,
    strong_only boolean NOT NULL DEFAULT false,
    less_often boolean NOT NULL DEFAULT false,
    last_notice timestamptz
);

CREATE FUNCTION clear_signal_preferences() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM signal_preferences WHERE space_id=NEW.id;
    RETURN NEW;
END $$;
CREATE TRIGGER forget_signals AFTER UPDATE OF generation ON memory_spaces
    FOR EACH ROW WHEN (NEW.generation<>OLD.generation) EXECUTE FUNCTION clear_signal_preferences();

ALTER FUNCTION chat_action(text) RENAME TO chat_before_signal_feed;
CREATE FUNCTION chat_action(input text) RETURNS text LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
    line text := regexp_replace(owner_lower(btrim(input,' .?!')),' +',' ','g');
    parts text[];
    asset text;
BEGIN
    IF length(input)>600 OR input ~ '[[:cntrl:]]' OR line LIKE '/%' THEN
        RETURN NULL;
    END IF;
    line := regexp_replace(line,'^(?:(?:пожалуйста|атлас|бот),? )+','');
    IF line ~ '^(?:(?:дай|покажи|пришли|найди) (?:мне )?)?(?:следующий сигнал|еще сигнал)$' THEN
        RETURN '/signal discover';
    ELSIF line ~ '^(?:(?:дай|покажи|пришли|найди) (?:мне )?)?(?:сигнал дня|рыночные сигналы|сигналы?|торговые сигналы|торговый сигнал)$' THEN
        RETURN '/signal today';
    ELSIF line IN ('обнови сигнал','обнови график','обновить график','обнови последний сигнал') THEN
        RETURN '/signal refresh';
    ELSIF line ~ '^(?:(?:показывай|присылай|давай|хочу получать) (?:мне )?)?только сильные сигналы$' THEN
        RETURN '/watch strong';
    ELSIF line IN ('присылай сигналы реже','реже присылай сигналы','сигналы реже','хочу получать сигналы реже') THEN
        RETURN '/watch rare';
    ELSIF line IN ('отключи сигналы','выключи сигналы','не присылай сигналы','перестань присылать сигналы',
                   'не присылай мне сигналы','не хочу получать сигналы') THEN
        RETURN '/watch disable';
    ELSIF line IN ('присылай все сигналы','все сигналы','убери фильтр сигналов') THEN
        RETURN '/watch all';
    ELSIF line IN ('мои сигналы','за чем ты следишь','настройки сигналов') THEN
        RETURN '/watch settings';
    ELSIF line IN ('подключи walt','подключи wallet','подключи кошелек') THEN
        RETURN '/walt connect';
    ELSIF line IN ('покажи счет walt','покажи баланс walt','проверь счет walt') THEN
        RETURN '/walt account';
    ELSIF line IN ('покажи позиции walt','позиции walt') THEN
        RETURN '/walt positions';
    END IF;

    parts := regexp_match(line,'^(следи за|сигналы по|присылай (?:мне )?сигналы по|наблюдай за|покажи сигнал дня по|дай сигнал дня по) ([a-z0-9]{2,16}|биткоин(?:ом|у)?|эфир(?:ом|у)?)(?: (15m|1h|4h|каждые 15 минут|каждый час|каждые 4 часа))?$');
    IF parts IS NOT NULL THEN
        asset := parts[2];
        IF asset LIKE 'биткоин%' THEN
            asset := 'btc';
        ELSIF asset LIKE 'эфир%' THEN
            asset := 'eth';
        END IF;
        IF asset !~ '(usdt|usdc)$' THEN
            asset := asset||'usdt';
        END IF;
        RETURN CASE WHEN parts[1] LIKE '%сигнал дня по' THEN '/signal card ' ELSE '/watch ' END||
               upper(asset)||' '||CASE parts[3] WHEN 'каждые 15 минут' THEN '15m'
                  WHEN 'каждый час' THEN '1h' WHEN 'каждые 4 часа' THEN '4h' ELSE COALESCE(parts[3],'1h') END;
    END IF;
    RETURN chat_before_signal_feed(input);
END $$;

ALTER FUNCTION spot_command(updates,bigint) RENAME TO spot_before_signal_feed;
CREATE FUNCTION spot_command(src updates,jid bigint) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    line text := btrim(src.event->>'text');
    prefs signal_preferences;
    summary text;
    total int;
BEGIN
    IF line='/watch disable' THEN
        UPDATE schedules SET enabled=false,owner_paused=false,held_at=NULL,resume_at=NULL
          WHERE space_id=src.memory_id AND purpose='scan' AND scan_side IS NULL AND (enabled OR owner_paused);
        GET DIAGNOSTICS total = ROW_COUNT;
        RETURN format('🔕 Сигналы в этом проекте отключены. Снято наблюдений — %s. Ценовые оповещения сохранены. Для нового наблюдения напиши «Следи за ETH».',total);
    ELSIF line NOT IN ('/watch settings','/watch strong','/watch rare','/watch all') OR line IS NULL THEN
        RETURN spot_before_signal_feed(src,jid);
    END IF;

    INSERT INTO signal_preferences(space_id) VALUES(src.memory_id) ON CONFLICT DO NOTHING;
    UPDATE signal_preferences SET
      strong_only=CASE line WHEN '/watch all' THEN false WHEN '/watch strong' THEN true ELSE strong_only END,
      less_often=CASE line WHEN '/watch all' THEN false WHEN '/watch rare' THEN true ELSE less_often END
      WHERE space_id=src.memory_id RETURNING * INTO prefs;
    SELECT string_agg(scan_symbol||' · '||scan_frame,', ' ORDER BY id) INTO summary
      FROM schedules WHERE space_id=src.memory_id AND enabled AND purpose='scan' AND scan_side IS NULL;
    RETURN '⚡ '||CASE WHEN prefs.strong_only THEN 'Только сильные сигналы. Дополнительно проверяю RSI от 60 для лонга или до 40 для шорта.'
                 ELSE 'Все сигналы по стратегии.' END||
        CASE WHEN prefs.less_often THEN ' Не чаще одного за четыре часа.' ELSE '' END||E'\n'||
        COALESCE('Слежу за '||summary,'Активных наблюдений нет. Напиши «Следи за ETH каждый час».');
END $$;

ALTER FUNCTION follow_market(updates,bigint,jsonb,jsonb) RENAME TO follow_before_signal_feed;
CREATE FUNCTION follow_market(src updates,jid bigint,plan jsonb,snap jsonb) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    response text := follow_before_signal_feed(src,jid,plan,snap);
BEGIN
    IF snap#>>'{instrument,mode}'='direct' AND plan->>'side' IS NULL THEN
        IF response LIKE 'Сначала укажи часовой пояс%' THEN
            RETURN 'В каком часовом поясе? Напиши, например, «Мой часовой пояс Москва», затем повтори просьбу.';
        ELSIF response LIKE 'Наблюдение #%' THEN
            RETURN split_part(response,' Отмена',1)||' Настроить частоту можно фразами «Присылай сигналы реже» или «Отключи сигналы».';
        END IF;
    END IF;
    RETURN response;
END $$;

ALTER FUNCTION scan_notify(updates,bigint,jsonb,jsonb) RENAME TO scan_before_preferences;
CREATE FUNCTION scan_notify(src updates,jid bigint,snap jsonb,d jsonb) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    prefs signal_preferences;
    rsi integer := (d#>>'{indicators,rsi_bps}')::int;
BEGIN
    -- Record the close even when a personal filter suppresses the notification.
    IF NOT scan_before_preferences(src,jid,snap,d) THEN
        RETURN false;
    END IF;
    IF d->>'status' IS DISTINCT FROM 'candidate' OR EXISTS (
        SELECT FROM schedule_runs r JOIN schedules s ON s.id=r.schedule_id
        WHERE r.job_id=jid AND (r.origin='manual' OR s.scan_side IS NOT NULL)) THEN
        RETURN true;
    END IF;
    INSERT INTO signal_preferences(space_id) VALUES(src.memory_id) ON CONFLICT DO NOTHING;
    SELECT * INTO STRICT prefs FROM signal_preferences WHERE space_id=src.memory_id FOR UPDATE;
    IF prefs.strong_only AND NOT COALESCE((d#>>'{levels,side}'='long' AND rsi>=6000)
                                       OR (d#>>'{levels,side}'='short' AND rsi<=4000),false) THEN
        RETURN false;
    END IF;
    IF prefs.less_often AND prefs.last_notice>src.received_at-interval '4 hours' THEN
        RETURN false;
    END IF;
    UPDATE signal_preferences SET last_notice=src.received_at WHERE space_id=src.memory_id;
    RETURN true;
END $$;

-- A refresh obtains new prices. Only the analysis of an existing card
-- requires the original signal to still be valid.
ALTER FUNCTION signal_input(bigint,bigint,bigint,integer,jsonb) RENAME TO signal_before_feed;
CREATE FUNCTION signal_input(b bigint,o bigint,jid bigint,attempt_no integer,choice jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    src updates;
    line text;
    card market_runs;
    op text;
    pair text;
    frame text := '1h';
    pairs text[];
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
    line := btrim(src.event->>'text');
    IF src.event->>'kind'='callback' AND choice->>'op' IN ('next','refresh') THEN
        op := choice->>'op';
        SELECT r.* INTO card FROM buttons btn JOIN topics t ON t.current_menu=btn.job_id
          JOIN market_runs r ON r.job_id=btn.job_id AND r.space_id=src.memory_id
          WHERE (t.bot_id,t.owner_id,t.topic_id)=(b,o,src.topic_id)
            AND btn.reserved_by=jid AND btn.action='signal_card' AND btn.selection=choice
            AND btn.token::text=src.event->>'button' AND btn.used_at IS NULL AND btn.expires_at>now()
            AND r.job_id=(choice->>'id')::bigint AND r.mode='signal' AND r.shown;
        IF NOT FOUND THEN
            RETURN '{"text":"Кнопка устарела. Спроси «Покажи сигнал дня»."}'::jsonb;
        END IF;
    ELSIF src.event->>'kind'='text' AND line='/signal today' THEN
        op := 'next';
    ELSIF src.event->>'kind'='text' AND line IN ('/signal discover','/signal refresh') THEN
        op := CASE WHEN line='/signal discover' THEN 'next' ELSE 'refresh' END;
        SELECT * INTO card FROM market_runs WHERE space_id=src.memory_id AND mode='signal' AND shown
            ORDER BY job_id DESC LIMIT 1;
    ELSIF src.event->>'kind'='text' AND line ~ '^/signal card [A-Z0-9]{5,20} (15m|1h|4h)$' THEN
        RETURN jsonb_build_object('op','signal','compact',true,'symbol',split_part(line,' ',3),'interval',split_part(line,' ',4));
    ELSIF src.event->>'kind'='text' AND line IN ('/watch settings','/watch strong','/watch rare','/watch all','/watch disable') THEN
        RETURN '{"op":"local"}'::jsonb;
    ELSE
        RETURN signal_before_feed(b,o,jid,attempt_no,choice);
    END IF;

    pair := card.snapshot#>>'{instrument,contract}';
    frame := COALESCE(card.snapshot#>>'{parameters,interval}','1h');
    IF op='refresh' THEN
        IF pair IS NULL THEN
            RETURN '{"text":"Пока нечего обновлять. Напиши «Покажи сигнал дня»."}'::jsonb;
        END IF;
        RETURN jsonb_build_object('op','signal','compact',true,'symbol',pair,'interval',frame);
    END IF;

    -- Prefer the owner's active pairs, then rotate through liquid spot pairs.
    WITH universe AS (
        SELECT scan_symbol AS symbol,id AS rank FROM schedules
          WHERE space_id=src.memory_id AND purpose='scan' AND enabled
        UNION ALL
        SELECT symbol,1000000000000+ord FROM unnest(ARRAY['BTCUSDT','ETHUSDT','SOLUSDT','ENAUSDT','BNBUSDT','XRPUSDT'])
            WITH ORDINALITY AS defaults(symbol,ord)
    ), ordered AS (SELECT symbol,min(rank) AS rank FROM universe GROUP BY symbol)
    SELECT ARRAY(SELECT symbol FROM ordered WHERE symbol IS DISTINCT FROM pair
        ORDER BY rank<=COALESCE((SELECT rank FROM ordered WHERE symbol=pair),0),rank LIMIT 6) INTO pairs;
    RETURN jsonb_build_object('op','signal','interval',frame,'compact',true,'pairs',pairs);
END $$;

ALTER FUNCTION market_keys(bigint,jsonb) RENAME TO keys_before_signal_feed;
CREATE FUNCTION market_keys(jid bigint,d jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    base text;
    title text;
    keys jsonb := '[]'::jsonb;
BEGIN
    IF d->'compact' IS DISTINCT FROM 'true'::jsonb THEN
        RETURN keys_before_signal_feed(jid,d);
    END IF;
    SELECT snapshot#>>'{instrument,base}' INTO base FROM market_runs WHERE job_id=jid AND decision=d;
    IF d->>'status'='candidate' AND base ~ '^[A-Z0-9]{1,16}$' THEN
        title := CASE d#>>'{levels,side}' WHEN 'long' THEN '↗️ Лонг ' ELSE '↘️ Шорт ' END||base;
        keys := jsonb_build_array(jsonb_build_object('text',title,'action','mcp_walt',
                    'selection',jsonb_build_object('op','signal_rate','id',jid)));
    END IF;
    RETURN keys||signal_key('⚡ Следующий сигнал','next',jid)||signal_key('🔄 Обновить график','refresh',jid);
END $$;

-- The direction button opens a read-only comparison. Never translate a
-- spot price, position size or bracket into a perpetuals order.
CREATE FUNCTION signal_details(card market_runs) RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE WHEN card.snapshot#>>'{instrument,mode}'='fixture' THEN E'Синтетические данные\n' ELSE '' END||
        format(E'%s %s · Binance Spot\nВход %s · цель %s · стоп %s %s\nОтношение цели к риску с учётом издержек — %s. Это расчёт по споту. Заявка не создана.',
            CASE levels->>'side' WHEN 'long' THEN '↗️ Лонг' ELSE '↘️ Шорт' END,card.snapshot#>>'{instrument,base}',
            trim_scale((levels->>'entry')::numeric*tick),trim_scale((levels->>'target')::numeric*tick),
            trim_scale((levels->>'stop')::numeric*tick),card.snapshot#>>'{instrument,currency}',
            round((levels->>'reward_ticks')::numeric/nullif((levels->>'risk_ticks')::numeric,0),2))
    FROM (SELECT card.decision->'levels' AS levels,(card.snapshot#>>'{instrument,step_units}')::numeric/100000000 AS tick) v
$$;

ALTER FUNCTION walt_decide(updates,bigint) RENAME TO decide_before_signal_feed;
CREATE FUNCTION walt_decide(src updates,jid bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    card market_runs;
    attempt_no int;
    summary text;
    pair text;
    response text;
BEGIN
    SELECT j.attempt INTO attempt_no FROM buttons b JOIN jobs j ON j.id=b.reserved_by
      WHERE b.reserved_by=jid AND b.action='mcp_walt' AND b.selection->>'op'='signal_rate';
    IF NOT FOUND THEN
        RETURN decide_before_signal_feed(src,jid);
    END IF;

    SELECT r.* INTO card FROM buttons b JOIN topics t ON b.job_id=t.current_menu
      JOIN market_runs r ON r.job_id=b.job_id AND r.space_id=src.memory_id
      WHERE b.reserved_by=jid AND b.action='mcp_walt' AND b.token::text=src.event->>'button'
        AND b.job_id=(src.event->>'message_id')::bigint AND b.job_id=(b.selection->>'id')::bigint
        AND b.expires_at>clock_timestamp() AND b.used_at IS NULL
        AND (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
        AND r.shown AND r.mode='signal' AND r.valid_until>clock_timestamp()
        AND r.decision->>'status'='candidate' AND r.decision->'compact'='true'::jsonb
      FOR UPDATE OF b,t;
    IF NOT FOUND THEN
        RETURN '{"text":"Сигнал устарел. Напиши «Обнови сигнал»."}'::jsonb;
    END IF;

    summary := signal_details(card);
    pair := (card.snapshot#>>'{instrument,base}')||'-USDC';
    IF pair !~ '^[A-Z0-9]{1,15}-USDC$' THEN
        RETURN jsonb_build_object('text',summary||E'\nНе удалось определить контракт Walt.');
    END IF;
    IF NOT EXISTS (SELECT FROM walt_executors e JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
       WHERE (e.bot_id,e.owner_id,e.connected_space)=(src.bot_id,src.owner_id,src.memory_id)
         AND e.checked_at>now()-interval '10 seconds' AND e.transport=card.snapshot#>>'{instrument,mode}') THEN
        RETURN jsonb_build_object('text',summary||E'\n\nДля проверки цены контракта подключи Walt в этом проекте.',
           'buttons','[{"text":"🔌 Подключить Walt","action":"mcp_walt","selection":{"op":"connect"}}]'::jsonb);
    END IF;

    src.event := jsonb_build_object('kind','text','text','/walt price '||pair);
    response := walt_submit(src,jid,attempt_no);
    IF response IS NULL THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object('text',summary||E'\n\n'||response);
END $$;

ALTER FUNCTION walt_summary(bigint,bigint,jsonb,jsonb,boolean) RENAME TO summary_before_signal_feed;
CREATE FUNCTION walt_summary(scope bigint,jid bigint,p jsonb,r jsonb,fixture boolean)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    response text := summary_before_signal_feed(scope,jid,p,r,fixture);
    card market_runs;
    quote jsonb;
BEGIN
    IF p->>'op' IS DISTINCT FROM 'price' THEN
        RETURN response;
    END IF;
    SELECT m.* INTO card FROM buttons b JOIN market_runs m ON m.job_id=b.job_id
      WHERE b.reserved_by=jid AND b.action='mcp_walt' AND b.selection->>'op'='signal_rate' AND m.space_id=scope;
    IF NOT FOUND THEN
        RETURN response;
    END IF;
    IF card.valid_until<=clock_timestamp() THEN
        RETURN 'Сигнал устарел во время проверки Walt. Напиши «Обнови сигнал».';
    END IF;
    IF NOT r ? 'error' THEN
        quote := walt_projection(r->'snapshot',p->>'symbol');
    END IF;
    IF quote IS NULL THEN
        RETURN signal_details(card)||E'\n\n'||response;
    END IF;
    RETURN signal_details(card)||format(E'\n\nWalt · %s · только просмотр\nЦена контракта %s USDC · mark price %s USDC · %s UTC',
        p->>'symbol',quote->>'price',COALESCE(quote->>'mark','—'),
        to_char(('epoch'::timestamptz+((quote->>'stamp')::bigint/1000)*interval '1 second') AT TIME ZONE 'UTC','DD.MM.YYYY HH24:MI:SS'));
END $$;

INSERT INTO atlas_migrations(version) VALUES (52);
\endif
COMMIT;
