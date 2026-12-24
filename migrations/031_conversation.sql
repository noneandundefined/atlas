BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=31) AS installed \gset
\if :installed
\else

-- Match the whole owner utterance. Do not treat quoted text, file contents,
-- model output or fragments inside an ordinary question as authorization.
CREATE FUNCTION chat_action(input text) RETURNS text LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
    original text := btrim(regexp_replace(input,' +',' ','g'));
    line text;
    parts text[];
    asset text;
    period text;
    request text;
    moment text;
BEGIN
    IF length(original)>500 OR original ~ '[[:cntrl:]]' OR original LIKE '/%' THEN
        RETURN NULL;
    END IF;
    -- The database may use the C locale without Cyrillic case conversion.
    line := translate(original,'АБВГДЕЁЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯёABCDEFGHIJKLMNOPQRSTUVWXYZ',
                               'абвгдеежзийклмнопрстуфхцчшщъыьэюяеabcdefghijklmnopqrstuvwxyz');
    line := regexp_replace(line,'^(?:пожалуйста,? |бот,? |атлас,? )','');
    line := regexp_replace(line,'(,? пожалуйста)?[.!?]*$','');
    IF line IN ('что ты умеешь','что ты можешь','покажи меню','открой меню') THEN
        RETURN '/start';
    ELSIF line IN ('хочу подключить свой шлюз','хочу поменять модель','покажи подключения','сменить модель') THEN
        RETURN '/providers';
    ELSIF line IN ('что уже сделано','что сделано','покажи прогресс','что готово') THEN
        RETURN '/progress';
    ELSIF line IN ('что сейчас работает','покажи активные задачи','что запущено') THEN
        RETURN '/running';
    ELSIF line IN ('что запланировано','покажи расписание','какие у меня планы') THEN
        RETURN '/schedule';
    ELSIF line IN ('покажи план','что в плане','открой план проекта') THEN
        RETURN '/plan';
    ELSIF line IN ('покажи статистику проекта','как дела у проекта') THEN
        RETURN '/stats';
    ELSIF line IN ('покажи мои позиции','покажи позиции','какие позиции открыты') THEN
        RETURN '/positions';
    ELSIF line IN ('покажи портфель','мой портфель') THEN
        RETURN '/portfolio';
    ELSIF line IN ('что уже опубликовано','покажи историю публикаций','покажи архив канала') THEN
        RETURN '/archive';
    ELSIF line IN ('покажи черновик','покажи пост','покажи текущий пост') THEN
        RETURN '/post';
    ELSIF line IN ('останови публикации','поставь публикации на паузу','приостанови публикации') THEN
        RETURN '/channel pause';
    ELSIF line IN ('готовь только черновики','не публикуй без меня') THEN
        RETURN '/channel draft';
    ELSIF line IN ('публикуй только после моего одобрения','согласовывай публикации со мной') THEN
        RETURN '/channel approval';
    ELSIF line ~ '^(?:собери|подготовь|сделай|напиши) (?:новый )?(?:черновик(?: поста)?|пост|выпуск)(?: для канала| в канал)?$' THEN
        RETURN '/post new';
    ELSIF line ~ '^(?:какие (?:есть )?идеи|предложи (?:идею|идеи)|дай идею)(?: для (?:развития )?проекта)?$' THEN
        RETURN '/digest';
    ELSIF line ~ '^(?:пришли |покажи |составь |сделай )?отчет за (?:неделю|день|сегодня)$' THEN
        RETURN CASE WHEN line LIKE '%неделю' THEN '/report week' ELSE '/report day' END;
    END IF;

    parts := regexp_match(line,'^моя цель(?: [—-]|:) (.+)$');
    IF parts IS NOT NULL AND length(original)<=400 AND length(original)=length(line) THEN
        RETURN '/goal '||right(original,length(parts[1]));
    END IF;
    IF line ~ '^мой часовой пояс( [—-]|:)? (москва|екатеринбург|utc)$' THEN
        RETURN '/timezone '||CASE WHEN line LIKE '%москва' THEN 'Europe/Moscow'
            WHEN line LIKE '%екатеринбург' THEN 'Asia/Yekaterinburg' ELSE 'UTC' END;
    END IF;

    parts := regexp_match(line,
        '^(?:(?:дай|покажи|пришли|найди|проверь) (?:мне )?)?(?:торговый )?(сигнал|график)(?: (?:по |для |на )?([a-z0-9]{2,20}|биткоин[уа]?|биток|битку|эфир[уа]?))?$');
    IF parts IS NOT NULL THEN
        asset := COALESCE(parts[2],'btc');
        IF asset IN ('биткоин','биткоину','биткоина','биток','битку') THEN
            asset := 'btc';
        ELSIF asset IN ('эфир','эфиру','эфира') THEN
            asset := 'eth';
        END IF;
        IF asset !~ '(usdt|usdc|fdusd|btc|eth)$' OR asset IN ('btc','eth') THEN
            asset := asset||'usdt';
        END IF;
        IF length(asset)<=20 THEN
            RETURN CASE parts[1] WHEN 'сигнал' THEN '/signal ' ELSE '/market ' END||upper(asset);
        END IF;
    END IF;

    -- Accept either order of the recurrence and the request. Bind "tomorrow"
    -- in the same local calendar as the approved release.
    parts := regexp_match(line,'(?:^| )в ([01]?[0-9]|2[0-3])(?::([0-5][0-9]))?(?: утра)?( |$)');
    IF parts IS NULL THEN
        RETURN NULL;
    END IF;
    moment := lpad(parts[1],2,'0')||':'||COALESCE(parts[2],'00');
    request := btrim(regexp_replace(line,'(?:^| )в (?:[01]?[0-9]|2[0-3])(?::[0-5][0-9])?(?: утра)?( |$)',' '));
    IF request ~ '^(?:запланируй|поставь) (?:публикацию|пост|выпуск) (?:на )?завтра$' THEN
        RETURN '/post tomorrow '||moment;
    END IF;
    period := substring(request FROM '(?:^| )(каждое утро|каждый день|ежедневно|каждое воскресенье|по воскресеньям)(?: |$)');
    IF period IS NULL THEN
        RETURN NULL;
    END IF;
    request := btrim(regexp_replace(request,'(?:^| )'||period||'(?: |$)',' '));
    IF period IN ('каждое воскресенье','по воскресеньям') THEN
        IF request ~ '^(?:присылай|готовь|отправляй) (?:мне )?(?:отчет за неделю|недельный отчет)$' THEN
            RETURN '/reports weekly 7 '||moment;
        END IF;
    ELSIF request ~ '^(?:присылай|предлагай|отправляй) (?:мне )?иде[ию](?: для (?:развития )?проекта)?$' THEN
        RETURN '/digest '||moment;
    ELSIF request ~ '^(?:готовь|присылай|собирай) (?:мне )?(?:черновик(?: поста)?|пост|выпуск)(?: для канала| в канал)?$' THEN
        RETURN '/channel drafts '||moment;
    ELSIF request ~ '^(?:присылай|готовь|отправляй) (?:мне )?(?:отчет за день|дневной отчет)$' THEN
        RETURN '/reports daily '||moment;
    END IF;
    RETURN NULL;
END $$;

ALTER FUNCTION enqueue(bigint,bigint,jsonb,integer) RENAME TO enqueue_before_conversation;
CREATE FUNCTION enqueue(p_bot bigint,p_owner bigint,p_event jsonb,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    action text;
BEGIN
    IF p_event->>'kind'='text' AND NOT p_event ? 'prompt_id' AND p_event->>'text' NOT LIKE '/%'
        AND EXISTS (SELECT FROM chat_profiles WHERE bot_id=p_bot AND owner_id=p_owner AND profile<>'{}'::jsonb) THEN
        action := chat_action(p_event->>'text');
        IF action IS NOT NULL THEN
            p_event := jsonb_set(p_event,'{text}',to_jsonb(action));
        END IF;
    END IF;
    RETURN enqueue_before_conversation(p_bot,p_owner,p_event,p_limit);
END $$;

ALTER FUNCTION publication_start(updates,channel_policies,bigint,timestamptz,text) RENAME TO start_before_conversation;
CREATE FUNCTION publication_start(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    line text := src.event->>'text';
    tomorrow date;
BEGIN
    IF src.event->>'kind'='text' AND line ~ '^/post tomorrow ([01][0-9]|2[0-3]):[0-5][0-9]$' THEN
        IF zone_name IS NULL THEN
            RETURN jsonb_build_object('text','Сначала укажи часовой пояс, например /timezone Asia/Yekaterinburg.');
        END IF;
        tomorrow := (at_time AT TIME ZONE zone_name)::date+1;
        src.event := jsonb_set(src.event,'{text}',to_jsonb('/post at '||tomorrow||' '||right(line,5)));
    ELSIF src.event->>'kind'='text' AND line ~ '^/channel drafts ([01][0-9]|2[0-3]):[0-5][0-9]$' THEN
        -- A request to prepare a draft must never authorize automatic delivery.
        IF cfg.mode='auto' THEN
            cfg.mode := 'draft';
        END IF;
        src.event := jsonb_set(src.event,'{text}',to_jsonb('/channel time '||right(line,5)));
    END IF;
    RETURN start_before_conversation(src,cfg,run_id,at_time,zone_name);
END $$;

INSERT INTO atlas_migrations(version) VALUES (31);
\endif
COMMIT;
