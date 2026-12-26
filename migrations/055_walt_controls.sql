BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=55) AS installed \gset
\if :installed
\else

-- The policy caps risk. A separate owner-selected size and protection plan
-- is required for a signal. Nothing here can provision a trading grant.
CREATE TABLE walt_strategy (
    space_id bigint PRIMARY KEY REFERENCES walt_settings ON DELETE CASCADE,
    version bigint NOT NULL,
    symbol text NOT NULL CHECK (symbol ~ '^[A-Z0-9]{1,15}-USDC$'),
    pair text NOT NULL CHECK (pair=split_part(symbol,'-',1)||'USDT'),
    margin numeric NOT NULL CHECK (margin>0),
    leverage integer NOT NULL CHECK (leverage BETWEEN 1 AND 999),
    tp_pct numeric NOT NULL CHECK (tp_pct>0 AND tp_pct<100),
    sl_pct numeric NOT NULL CHECK (sl_pct>0 AND sl_pct*leverage<100),
    frame text CHECK (frame IN ('15m','1h','4h')),
    schedule_id bigint REFERENCES schedules,
    schedule_version bigint,
    auto_job bigint REFERENCES jobs,
    allow_execution boolean NOT NULL DEFAULT false,
    approved_at timestamptz,
    auto_until timestamptz,
    CHECK (num_nonnulls(frame,schedule_id,schedule_version,auto_job,approved_at,auto_until) IN (0,6)),
    CHECK (auto_until>approved_at),
    CHECK (NOT allow_execution OR auto_job IS NOT NULL)
);

-- A button shown before a disconnect, policy change, halt or stop cannot
-- re-arm the same strategy even if a later session has identical parameters.
ALTER TABLE walt_settings ADD COLUMN control_revision bigint NOT NULL DEFAULT 0;
CREATE FUNCTION walt_control_revision() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.control_revision := OLD.control_revision+1;
    IF OLD.mode='auto' AND (NEW.mode<>'auto' OR NOT NEW.trading OR NEW.version<>OLD.version) THEN
        UPDATE walt_strategy SET frame=NULL,schedule_id=NULL,schedule_version=NULL,
            auto_job=NULL,approved_at=NULL,auto_until=NULL,allow_execution=false WHERE space_id=OLD.space_id;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER walt_control_revision BEFORE UPDATE ON walt_settings FOR EACH ROW
    WHEN ((OLD.mode,OLD.trading,OLD.version,OLD.login_job) IS DISTINCT FROM
          (NEW.mode,NEW.trading,NEW.version,NEW.login_job))
    EXECUTE FUNCTION walt_control_revision();

-- This is an upper bound on eligibility, not permission to execute a
-- particular order. Check the source job, live quote and risk again at use.
CREATE FUNCTION walt_auto_allowed(scope bigint,scan_id bigint) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (
        SELECT FROM walt_strategy r JOIN walt_settings s USING(space_id)
          JOIN memory_spaces m ON m.id=r.space_id
          JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
          JOIN chat_profiles p ON (p.bot_id,p.owner_id)=(m.bot_id,m.owner_id) AND p.profile->>'id'=m.provider_id::text
          JOIN schedules task ON task.id=r.schedule_id AND task.space_id=m.id
          JOIN walt_executors e ON (e.bot_id,e.owner_id,e.connected_space)=(m.bot_id,m.owner_id,m.id)
          JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
          JOIN jobs j ON j.id=r.auto_job AND j.bot_id=m.bot_id
          JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
        WHERE r.space_id=scope AND r.version=s.version AND s.policy->>'symbol'=r.symbol
          AND s.mode='auto' AND s.trading AND r.auto_until>clock_timestamp()
          AND e.ceiling='auto' AND e.checked_at>clock_timestamp()-interval '10 seconds'
          AND j.state='succeeded' AND u.event->>'kind'='callback'
          AND (u.owner_id,u.topic_id,u.memory_id,u.memory_generation)=(m.owner_id,m.topic_id,m.id,m.generation)
          AND (task.bot_id,task.owner_id,task.topic_id)=(m.bot_id,m.owner_id,m.topic_id)
          AND task.id=scan_id AND task.enabled AND task.purpose='scan' AND task.scan_side IS NULL
          AND task.scan_symbol=r.pair AND task.scan_frame=r.frame AND task.active_version=r.schedule_version
          AND task.scan_since<=r.approved_at AND NOT walt_blocked(m.bot_id,m.owner_id)
          AND NOT EXISTS (SELECT FROM walt_halts h WHERE (h.bot_id,h.owner_id)=(m.bot_id,m.owner_id)
                          AND (h.resumed_by IS NULL OR h.resumed_by>=r.auto_job))
          AND NOT EXISTS (SELECT FROM action_policies ap WHERE (ap.bot_id,ap.owner_id)=(m.bot_id,m.owner_id) AND ap.paused)
    )
$$;

-- Match the whole message. The owner's numbers are never inferred from a
-- quote, a model reply, an example or a previous position.
CREATE FUNCTION walt_chat_action(input text) RETURNS text LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
    line text := regexp_replace(owner_lower(btrim(input,' .!')),' +',' ','g');
    args text[];
BEGIN
    IF length(input)>600 OR input ~ '[[:cntrl:]]' OR line LIKE '/%' THEN
        RETURN NULL;
    END IF;
    IF line IN ('стоп торговля','останови торговлю','запрети торговлю','отключи торговлю','останови все сделки') THEN
        RETURN '/walt halt';
    ELSIF line IN ('отключи автоторговлю','останови автоторговлю','выключи автоторговлю','не торгуй сам') THEN
        RETURN '/walt stop';
    ELSIF line ~ '^(сними|снять) запрет (на торговлю )?[1-9][0-9]{0,18}$' THEN
        RETURN '/walt resume '||substring(line FROM '[0-9]+$');
    ELSIF line IN ('покажи журнал сделок','журнал сделок','покажи журнал сделок walt') THEN
        RETURN '/walt journal';
    ELSIF line IN ('сверь заявки','сверь заявки walt','сверить заявки') THEN
        RETURN '/walt reconcile';
    ELSIF line IN ('настрой торговлю','настроить торговлю','настройки торговли','настройки торговли walt',
                   'настрой торговлю в walt','торговля walt','покажи лимиты торговли','включи торговлю',
                   'подключи торговлю','торгуй сам','включи автоторговлю','настрой автоторговлю') THEN
        RETURN '/walt settings';
    END IF;

    line := regexp_replace(replace(line,',','.'),' +',' ','g');
    args := regexp_match(line,'^лимиты (?:walt )?([a-z0-9]{1,15})(?:-usdc)? плечо ([0-9]+) риск ([0-9.]+) в день ([0-9.]+) экспозиция ([0-9.]+) позиций ([0-9]+) остаток ([0-9.]+) данные ([0-9]+) отклонение ([0-9]+)$');
    IF args IS NOT NULL THEN
        RETURN '/walt limits '||upper(args[1])||'-USDC '||array_to_string(args[2:9],' ');
    END IF;
    args := regexp_match(line,'^вход (?:walt )?([a-z0-9]{1,15})(?:-usdc)? маржа ([0-9.]+)(?: usdt)? плечо ([0-9]+) (?:тейк|цель|tp) ([0-9.]+) ?% (?:стоп|sl) ([0-9.]+) ?%$');
    IF args IS NOT NULL THEN
        RETURN '/walt setup '||upper(args[1])||'-USDC '||array_to_string(args[2:5],' ');
    END IF;
    args := regexp_match(line,'^(?:включи )?автоторговл[яю] ([a-z0-9]{1,15})(?:-usdc)? (15m|1h|4h|каждые 15 минут|каждый час|каждые 4 часа) на ([0-9]+) (?:ч|час|часа|часов)$');
    IF args IS NOT NULL THEN
        RETURN '/walt automatic '||upper(args[1])||'-USDC '||CASE args[2]
            WHEN 'каждые 15 минут' THEN '15m' WHEN 'каждый час' THEN '1h'
            WHEN 'каждые 4 часа' THEN '4h' ELSE args[2] END||' '||args[3];
    END IF;
    IF line ~ '^лимиты (?:walt|[a-z0-9]+(?:-usdc)? плечо)( |$)' OR line ~ '^вход [a-z0-9]+(?:-usdc)? маржа( |$)'
       OR line ~ '^(?:включи )?автоторговл[яю]( |$)' THEN
        RETURN '/walt settings';
    END IF;
    RETURN NULL;
END $$;

ALTER FUNCTION chat_action(text) RENAME TO chat_before_walt_controls;
CREATE FUNCTION chat_action(input text) RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT COALESCE(walt_chat_action(input),chat_before_walt_controls(input))
$$;

-- Route an emergency stop ahead of prompts and reply-to interpretation.
-- Keep the existing owner-wide interlock, deduplication and receipt.
ALTER FUNCTION enqueue(bigint,bigint,jsonb,integer) RENAME TO enqueue_before_walt_controls;
CREATE FUNCTION enqueue(p_bot bigint,p_owner bigint,p_event jsonb,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    requested text;
BEGIN
    IF p_event->>'kind'='text' AND length(p_event->>'text')<=64 THEN
        requested := walt_chat_action(p_event->>'text');
        IF requested IN ('/walt halt','/walt stop') THEN
            p_event := (p_event-'prompt_id'-'reply_to')||jsonb_build_object('text',requested);
        END IF;
    END IF;
    IF NOT enqueue_before_walt_controls(p_bot,p_owner,p_event,p_limit) THEN
        RETURN false;
    END IF;
    IF requested='/walt halt' THEN
        UPDATE outbox x SET payload=jsonb_set(x.payload,'{text}',to_jsonb(format(
            E'⛔ Walt · новые входы запрещены во всех темах. Открытые позиции и отправленные заявки остаются.\nЧтобы снять запрет, напиши «Снять запрет %s». Торговлю нужно будет настроить отдельно.',j.id)))
          FROM jobs j WHERE j.bot_id=p_bot AND j.update_id=(p_event->>'update_id')::bigint
            AND j.reason='walt_halt' AND x.job_id=j.id AND x.kind='local.sendMessage';
    END IF;
    RETURN true;
END $$;

CREATE FUNCTION stop_walt_auto() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE walt_settings SET mode=CASE WHEN mode='auto' THEN 'confirm' ELSE mode END,
        control_revision=control_revision+1 WHERE space_id=NEW.memory_id;
    RETURN NEW;
END $$;
CREATE TRIGGER stop_walt_auto AFTER INSERT ON updates FOR EACH ROW
    WHEN (NEW.event->>'kind'='text' AND NEW.event->>'text'='/walt stop' AND NEW.memory_id IS NOT NULL)
    EXECUTE FUNCTION stop_walt_auto();

CREATE FUNCTION walt_control_key(label text,op text,cfg walt_settings,extra jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_array(jsonb_build_object('text',label,'action','mcp_walt',
        'selection',extra||jsonb_build_object('op',op,'space',cfg.space_id,'revision',cfg.control_revision)))
$$;

CREATE FUNCTION walt_control_terms(cfg walt_settings,plan walt_strategy) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT format(E'Контракт %s · лимиты v%s\nПлечо до ×%s · позиций до %s · резерв %s USDT\nРиск до %s USDC за вход · убыток до %s USDC в день\nОбщая экспозиция до %s USDC\nДанные не старше %s с · отклонение до %s б.п.',
        cfg.policy->>'symbol',cfg.version,cfg.policy->>'leverage',cfg.policy->>'positions',cfg.policy->>'reserve',
        cfg.policy->>'risk',cfg.policy->>'daily_loss',cfg.policy->>'exposure',cfg.policy->>'age',cfg.policy->>'deviation')||
        CASE WHEN plan.version=cfg.version THEN format(
            E'\n\nМаржа %s USDT · плечо ×%s · объём %s USDC\nЦель %s%% и стоп %s%% от свежей цены Walt.',
            plan.margin,plan.leverage,trim_scale(plan.margin*plan.leverage),plan.tp_pct,plan.sl_pct)
            ELSE '' END
$$;

CREATE FUNCTION walt_configure_entry(cfg walt_settings,words text[]) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    amount numeric := walt_amount(words[4]);
    mult numeric := walt_amount(words[5]);
    tp numeric := walt_amount(words[6]);
    sl numeric := walt_amount(words[7]);
BEGIN
    IF cardinality(words)<>7 OR cfg.policy->>'symbol' IS DISTINCT FROM words[3] OR
       words[5] !~ '^[1-9][0-9]{0,2}$' OR mult>(cfg.policy->>'leverage')::int OR
       COALESCE(amount,0)<=0 OR COALESCE(tp,0)<=0 OR tp>=100 OR COALESCE(sl,0)<=0 OR sl*mult>=100 OR
       amount*mult>(cfg.policy->>'exposure')::numeric OR
       amount*mult*sl/100>least((cfg.policy->>'risk')::numeric,(cfg.policy->>'daily_loss')::numeric) THEN
        RETURN false;
    END IF;

    UPDATE walt_settings SET version=version+1,mode=CASE WHEN mode IN ('confirm','auto') THEN 'readonly' ELSE mode END
      WHERE space_id=cfg.space_id RETURNING * INTO STRICT cfg;
    UPDATE walt_previews SET state='expired' WHERE space_id=cfg.space_id AND state='waiting_approval';
    INSERT INTO walt_strategy(space_id,version,symbol,pair,margin,leverage,tp_pct,sl_pct)
        VALUES(cfg.space_id,cfg.version,words[3],split_part(words[3],'-',1)||'USDT',amount,mult::int,tp,sl)
      ON CONFLICT(space_id) DO UPDATE SET version=excluded.version,symbol=excluded.symbol,pair=excluded.pair,
        margin=excluded.margin,leverage=excluded.leverage,tp_pct=excluded.tp_pct,sl_pct=excluded.sl_pct,
        auto_job=NULL,schedule_id=NULL,schedule_version=NULL,frame=NULL,approved_at=NULL,auto_until=NULL,allow_execution=false;
    RETURN true;
END $$;

CREATE FUNCTION walt_control_menu(cfg walt_settings,plan walt_strategy,engine walt_executors)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    body text := '⚙️ Торговля через Walt';
    keys jsonb := '[]';
    asset text := COALESCE(split_part(cfg.policy->>'symbol','-',1),'BTC');
    zone_name text;
BEGIN
    IF cfg.policy IS NULL THEN
        body := body||E'\n\nВыбери контракт и укажи свои пределы. Замени BTC на тикер, а многоточия на числа.\n\n'
            'Лимиты BTC плечо … риск … в день … экспозиция … позиций … остаток … данные … отклонение …'||
            E'\n\nРиск за сделку, убыток за день и экспозиция в USDC. Остаток в USDT, возраст данных в секундах, отклонение в базисных пунктах.';
    ELSE
        body := body||E'\n\n'||walt_control_terms(cfg,plan);
    END IF;
    IF cfg.policy IS NOT NULL AND plan.version IS DISTINCT FROM cfg.version THEN
        body := body||format(E'\n\nУкажи параметры входа своими числами.\nВход %s маржа … USDT плечо … тейк …%% стоп …%%',asset);
    END IF;

    IF engine.connected_space IS DISTINCT FROM cfg.space_id OR cfg.mode='off' THEN
        body := body||E'\n\nСначала подключи агентский субсчёт для чтения.';
        keys := walt_control_key('🔌 Подключить Walt','connect',cfg);
    ELSIF engine.ceiling NOT IN ('confirm','auto') THEN
        body := body||E'\n\nСервер не разрешает открывать сделки. Доступно только чтение.';
    ELSIF plan.version=cfg.version THEN
        IF NOT cfg.trading THEN
            body := body||E'\n\nНужен отдельный вход с правом perps.trade. Каждую сделку сначала покажу на подтверждение.';
            keys := walt_control_key('🔐 Разрешить торговлю в Walt','trade_connect',cfg);
        ELSIF cfg.mode='readonly' THEN
            body := body||E'\n\nНовые входы выключены. При включении каждую сделку нужно будет подтвердить.';
            keys := walt_control_key('✅ Включить с подтверждением','trade_confirm',cfg);
        ELSIF cfg.mode='auto' THEN
            SELECT zone INTO STRICT zone_name FROM schedules WHERE id=plan.schedule_id;
            body := body||format(E'\n\n%s по %s · %s до %s (%s).',
                CASE WHEN plan.allow_execution AND engine.unattended THEN 'Автовходы'
                     ELSE 'Подготовка заявок с подтверждением' END,plan.pair,plan.frame,
                to_char(plan.auto_until AT TIME ZONE zone_name,'DD.MM.YYYY HH24:MI:SS'),zone_name);
            keys := walt_control_key('⏸ Отключить автоторговлю','trade_stop',cfg);
        ELSIF cfg.mode='confirm' THEN
            body := body||E'\n\nКаждую заявку нужно подтвердить отдельно.';
            IF engine.ceiling='auto' THEN
                body := body||format(E'\n\nДля автовходов выбери действующее наблюдение и срок. Напиши «Автоторговля %s ИНТЕРВАЛ на N часов». Интервалы — 15m, 1h, 4h.',asset);
            END IF;
        END IF;
        IF engine.ceiling='auto' AND cfg.mode IN ('confirm','auto') AND NOT engine.unattended THEN
            body := body||E'\n\nСейчас Walt требует подтверждения каждой заявки. По расписанию я смогу подготовить вход и прислать его на проверку.';
        END IF;
    END IF;
    RETURN jsonb_build_object('text',body||E'\n\n«Стоп торговля» запретит новые входы во всех проектах.','buttons',keys);
END $$;

CREATE FUNCTION walt_auto_control(src updates,jid bigint,cfg walt_settings,plan walt_strategy,engine walt_executors,
                                   words text[],choice jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    duration text := COALESCE(choice->>'hours',words[5]);
    requested text := COALESCE(choice->>'frame',words[4]);
    task schedules;
    stamp timestamptz;
    extra jsonb;
    notice text;
BEGIN
    IF engine.ceiling IS DISTINCT FROM 'auto' OR cfg.mode<>'confirm' OR NOT cfg.trading THEN
        RETURN '{"text":"Для автовходов нужны торговый доступ Walt, режим с подтверждением и разрешение сервера. Напиши «Настрой торговлю»."}';
    END IF;
    IF choice IS NULL AND (cardinality(words)<>5 OR words[3] IS DISTINCT FROM plan.symbol)
        OR COALESCE(requested,'') NOT IN ('15m','1h','4h') OR COALESCE(duration,'') !~ '^[1-9][0-9]{0,3}$' THEN
        RETURN jsonb_build_object('text',format('Укажи актив %s, интервал наблюдения и срок целым числом часов. Напиши «Автоторговля %s ИНТЕРВАЛ на N часов».',
                                                 plan.symbol,split_part(plan.symbol,'-',1)));
    END IF;

    SELECT * INTO task FROM schedules s WHERE s.space_id=cfg.space_id AND s.purpose='scan' AND s.enabled
        AND (s.bot_id,s.owner_id,s.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
        AND s.scan_symbol=plan.pair AND s.scan_frame=requested AND s.scan_side IS NULL
        AND s.scan_since IS NOT NULL AND s.active_version IS NOT NULL FOR SHARE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('text',format('Сначала напиши «Следи за %s %s». После создания наблюдения повтори запрос на автоторговлю.',
                                                 split_part(plan.symbol,'-',1),requested));
    END IF;
    extra := jsonb_build_object('hours',duration,'frame',requested,'schedule',task.id,
                                'schedule_version',task.active_version,'since',extract(epoch FROM task.scan_since),
                                'allow_execution',engine.unattended);
    IF choice IS NULL THEN
        IF NOT engine.unattended THEN
            notice := format(E'📊 Включить анализ %s · %s на %s ч?\n\nWalt требует подтверждения каждой заявки. По новым сигналам Trend v1 я пришлю расчёт на проверку. Без твоего подтверждения сделка не откроется.\n\n%s\n\nОстановить можно фразой «Отключи автоторговлю».',
                plan.pair,requested,duration,walt_control_terms(cfg,plan));
            RETURN jsonb_build_object('text',notice,'buttons',
                walt_control_key('✅ Включить анализ и подготовку','trade_auto',cfg,extra)||
                walt_control_key('✖️ Отмена','trade_cancel',cfg));
        END IF;
        notice := format(E'⚠️ Разрешить автоматические входы на %s ч с момента подтверждения?\n\n'
                         'По новым сигналам Trend v1 для %s · %s возможны повторные входы в лонг и шорт без отдельного подтверждения в чате для каждой сделки. '||
                         E'Обязательные подтверждения Walt сохраняются. Можно потерять всю маржу.\n\n%s\n\n'
                         'Отозвать разрешение можно фразой «Отключи автоторговлю».',duration,plan.pair,requested,walt_control_terms(cfg,plan));
        RETURN jsonb_build_object('text',notice,'buttons',
            walt_control_key('✅ Разрешить автоматические входы','trade_auto',cfg,extra)||
            walt_control_key('✖️ Отмена','trade_cancel',cfg));
    END IF;
    IF NOT choice @> extra THEN
        RETURN '{"text":"Наблюдение изменилось или обновились права Walt. Запроси автоматические входы заново.","buttons":[]}';
    END IF;

    stamp := clock_timestamp();
    UPDATE walt_strategy SET frame=requested,schedule_id=task.id,schedule_version=task.active_version,
        approved_at=stamp,auto_until=stamp+make_interval(hours=>duration::int),auto_job=jid,allow_execution=engine.unattended
      WHERE space_id=cfg.space_id AND version=cfg.version RETURNING * INTO STRICT plan;
    UPDATE walt_settings SET mode='auto' WHERE space_id=cfg.space_id RETURNING * INTO STRICT cfg;
    RETURN walt_control_menu(cfg,plan,engine);
END $$;

CREATE FUNCTION walt_controls(src updates,jid bigint,attempt_no integer) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    words text[];
    operation text;
    choice jsonb;
    cfg walt_settings;
    plan walt_strategy;
    engine walt_executors;
    response text;
    answer jsonb;
    message text := '';
    previous bigint;
    stale jsonb := '{"text":"Настройки изменились. Напиши «Настрой торговлю».","buttons":[]}';
BEGIN
    IF src.event->>'kind'='callback' THEN
        SELECT b.selection INTO choice FROM buttons b JOIN topics t ON b.job_id=t.current_menu
          JOIN jobs j ON j.id=b.job_id JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
          WHERE b.action='mcp_walt' AND b.reserved_by=jid AND b.token::text=src.event->>'button'
            AND (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
            AND (u.memory_id,u.memory_generation)=(src.memory_id,src.memory_generation)
            AND b.job_id=(src.event->>'message_id')::bigint AND b.used_at IS NULL AND b.expires_at>clock_timestamp()
            AND b.selection->>'op' IN ('trade_settings','trade_confirm','trade_auto','trade_cancel','trade_connect','trade_stop')
          FOR UPDATE OF b,t;
        IF NOT FOUND THEN
            RETURN NULL;
        END IF;
        operation := choice->>'op';
    ELSIF src.event->>'kind'='text' AND src.event->>'text' ~ '^/walt (settings|limits|setup|automatic|stop)( |$)' THEN
        words := regexp_split_to_array(btrim(src.event->>'text'),' +');
        operation := words[2];
    ELSE
        RETURN NULL;
    END IF;

    INSERT INTO walt_settings(space_id) VALUES(src.memory_id) ON CONFLICT DO NOTHING;
    SELECT * INTO STRICT cfg FROM walt_settings WHERE space_id=src.memory_id FOR UPDATE;
    IF operation<>'trade_settings' AND choice IS NOT NULL AND
       (choice->>'space',choice->>'revision') IS DISTINCT FROM (cfg.space_id::text,cfg.control_revision::text) THEN
        RETURN stale;
    END IF;
    SELECT e.* INTO engine FROM walt_executors e JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
      WHERE (e.bot_id,e.owner_id)=(src.bot_id,src.owner_id) AND e.checked_at>clock_timestamp()-interval '10 seconds';

    IF operation='limits' THEN
        previous := cfg.version;
        PERFORM walt_policy(cfg.space_id,words);
        SELECT * INTO STRICT cfg FROM walt_settings WHERE space_id=cfg.space_id;
        IF cfg.version=previous THEN
            RETURN '{"text":"Лимиты не изменены. Проверь положительные суммы, целое плечо, количество позиций, секунды и отклонение в базисных пунктах."}';
        END IF;
        DELETE FROM walt_strategy WHERE space_id=cfg.space_id;
        message := E'Лимиты сохранены. Предыдущие решения отменены.\n\n';
    ELSIF operation='setup' THEN
        IF NOT walt_configure_entry(cfg,words) THEN
            RETURN '{"text":"Параметры не сохранены. Проверь контракт, маржу, плечо, проценты цели и стопа, риск и лимиты. Напиши «Настрой торговлю»."}';
        END IF;
        SELECT * INTO STRICT cfg FROM walt_settings WHERE space_id=cfg.space_id;
        message := E'Параметры входа сохранены. Сделка не открыта.\n\n';
    ELSIF operation IN ('stop','trade_stop') THEN
        UPDATE walt_settings SET mode='confirm' WHERE space_id=cfg.space_id AND mode='auto';
        RETURN '{"text":"Автоторговля в этом проекте отключена. Открытые позиции и отправленные заявки остаются.","buttons":[]}';
    ELSIF operation='trade_cancel' THEN
        RETURN '{"text":"Автоматические входы не разрешены.","buttons":[]}';
    END IF;

    SELECT * INTO plan FROM walt_strategy WHERE space_id=cfg.space_id AND version=cfg.version;
    IF cfg.mode='auto' AND plan.version IS NOT NULL AND (plan.auto_until IS NULL OR plan.auto_until<=clock_timestamp()
        OR NOT EXISTS (SELECT FROM schedules WHERE id=plan.schedule_id AND enabled AND scan_since<=plan.approved_at
                      AND active_version=plan.schedule_version)) THEN
        UPDATE walt_settings SET mode='confirm' WHERE space_id=cfg.space_id RETURNING * INTO STRICT cfg;
    END IF;
    IF operation IN ('trade_connect','trade_confirm','automatic','trade_auto') THEN
        IF plan.symbol IS NULL OR plan.symbol IS DISTINCT FROM cfg.policy->>'symbol' OR
           engine.connected_space IS DISTINCT FROM cfg.space_id OR engine.ceiling NOT IN ('confirm','auto') THEN
            RETURN '{"text":"Нужны лимиты, параметры входа, подключение Walt и разрешение сервера. Напиши «Настрой торговлю»."}';
        END IF;
        IF EXISTS (SELECT FROM walt_halts h WHERE (h.bot_id,h.owner_id)=(src.bot_id,src.owner_id)
                   AND (h.resumed_by IS NULL OR h.resumed_by>=CASE WHEN choice IS NULL THEN jid
                       ELSE (src.event->>'message_id')::bigint END))
           OR EXISTS (SELECT FROM action_policies a WHERE (a.bot_id,a.owner_id)=(src.bot_id,src.owner_id) AND a.paused)
           OR walt_blocked(src.bot_id,src.owner_id) THEN
            RETURN '{"text":"Новые входы остановлены. Проверь состояние бота и защиту позиций."}';
        END IF;
    END IF;

    IF operation='trade_connect' THEN
        IF cfg.mode<>'readonly' OR cfg.trading THEN
            RETURN stale;
        END IF;
        src.event := '{"kind":"text","text":"/walt connect trade"}';
        response := walt_submit(src,jid,attempt_no);
        IF response IS NULL THEN
            RETURN '{"queued":true}';
        END IF;
        RETURN jsonb_build_object('text',response);
    ELSIF operation='trade_confirm' THEN
        IF cfg.mode<>'readonly' OR NOT cfg.trading THEN
            RETURN stale;
        END IF;
        UPDATE walt_settings SET mode='confirm' WHERE space_id=cfg.space_id RETURNING * INTO STRICT cfg;
        message := E'Подтверждение каждой сделки включено.\n\n';
    END IF;

    IF operation IN ('automatic','trade_auto') THEN
        answer := walt_auto_control(src,jid,cfg,plan,engine,words,choice);
    ELSE
        answer := walt_control_menu(cfg,plan,engine);
    END IF;
    IF engine.transport='fixture' THEN
        message := E'🧪 Эмулятор Walt\n'||message;
    END IF;
    RETURN jsonb_set(answer,'{text}',to_jsonb(message||(answer->>'text')));
END $$;

INSERT INTO atlas_migrations(version) VALUES(55);
\endif
COMMIT;
