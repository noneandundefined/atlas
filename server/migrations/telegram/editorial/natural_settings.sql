-- Recognise whole owner utterances, never a command embedded in another request.
-- A question can open a summary but cannot grant either permission.
CREATE FUNCTION editorial_setting_intent(input text) RETURNS text LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
    line text;
    audience constant text := '(?:анализ|аналитику|учет) (?:аудитории|комментариев(?: и реакций)?|реакций и комментариев|отклика (?:подписчиков|читателей))';
    columns constant text := '(?:фоновые )?авторские колонки(?: по расписанию| в фоне| в фоновом режиме| в дни без новостей)?';
    intent text;
BEGIN
    IF length(input) NOT BETWEEN 4 AND 180 THEN
        RETURN NULL;
    END IF;
    line := regexp_replace(owner_lower(btrim(input)),' +',' ','g');
    line := regexp_replace(line,'[.!?]$','');
    line := regexp_replace(regexp_replace(line,'^пожалуйста,? ',''),',? пожалуйста$','');
    line := regexp_replace(line,'^(включи|активируй|подключи), пожалуйста, ','\1 ');
    line := regexp_replace(line,' (?:для (?:моего )?канала|в (?:моем )?канале)$','');

    IF line ~ '^(?:покажи|открой|проверь) (?:аудиторию|анализ аудитории|аналитику аудитории|статистику аудитории|отклик читателей|сводку по комментариям)$'
       OR line ~ '^что с (?:аудиторией|комментариями|реакциями|анализом аудитории|аналитикой аудитории)$'
       OR line ~ '^(?:(?:как реагируют|чем интересуются) (?:читатели|подписчики)|что (?:хотят|спрашивают) подписчики)$'
       OR line ~ '^(?:что интересует|какие темы интересуют) (?:читателей|подписчиков)$'
       OR line ~ '^(?:(?:включен|работает)(?: ли)?|как включить) анализ (?:аудитории|комментариев)$'
       OR line ~ '^включена(?: ли)? аналитика аудитории$'
       OR line ~ ('^(?:не включай|выключи|отключи) '||audience||'(?: и удали комментарии)?$') THEN
        RETURN 'audience';
    ELSIF line ~ '^(?:(?:покажи|открой) редакцию(?: канала)?|(?:покажи )?(?:статус|состояние) редакции|что с (?:редакцией|авторскими колонками)|как там редакция|как работает редакция канала)$'
       OR line ~ ('^(?:включены(?: ли)?|как включить|не включай|выключи|отключи) '||columns||'$') THEN
        RETURN 'desk';
    END IF;

    IF line ~ '^(?:включи|активируй|подключи) ' THEN
        line := regexp_replace(line,'^[^ ]+ ','');
        IF line ~ ('^'||audience||' и (?:включи )?'||columns||'$')
           OR line ~ ('^'||columns||' и (?:включи )?'||audience||'$') THEN
            intent := 'both';
        ELSIF line ~ ('^'||audience||'$') THEN
            intent := 'audience_on';
        ELSIF line ~ ('^'||columns||'$') THEN
            intent := 'author_on';
        END IF;
    ELSIF line ~ '^(?:учитывай|начни учитывать|начни анализировать|разрешаю учитывать) (?:комментарии(?: и реакции)?|реакции и комментарии|отклик читателей)(?: под постами| в канале)?$' THEN
        intent := 'audience_on';
    ELSIF line ~ ('^(?:разрешаю|начни готовить) '||columns||'$') THEN
        intent := 'author_on';
    END IF;
    IF intent IS NOT NULL AND strpos(input,'?')>0 THEN
        RETURN CASE WHEN intent='audience_on' THEN 'audience' ELSE 'desk' END;
    END IF;
    RETURN intent;
END $$;

-- Only a newly admitted plain private message can supply consent. The
-- allowlist excludes prompts, replies, quoted entities, callbacks, files,
-- model follow-ups and any future envelope with an unknown source.
CREATE FUNCTION route_editorial_setting() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    intent text := editorial_setting_intent(NEW.event->>'text');
    binding bigint;
    command text;
BEGIN
    IF intent IS NULL THEN
        RETURN NEW;
    END IF;
    SELECT bound_by INTO binding FROM channel_bindings WHERE space_id=NEW.memory_id;
    command := CASE intent WHEN 'audience' THEN '/channel audience'
                           WHEN 'desk' THEN '/channel desk'
                           WHEN 'audience_on' THEN '/channel audience on'
                           ELSE '/channel author on' END;
    NEW.event := NEW.event||jsonb_build_object('kind','text','text',command,
        'natural_setting',intent,'setting_binding',binding);
    RETURN NEW;
END $$;

CREATE FUNCTION plain_editorial_input(ev jsonb,incoming bigint,topic bigint) RETURNS boolean
LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT incoming>0 AND ev->>'kind'='assistant' AND ev->>'message_id' ~ '^[1-9][0-9]{0,17}$'
       AND ev->>'update_id'=incoming::text AND ev->>'topic_id'=topic::text
       AND ev-ARRAY['update_id','topic_id','message_id','kind','text','notion_source']='{}'::jsonb
$$;
DROP TRIGGER zz_desk_shortcut ON updates;
CREATE TRIGGER zz_desk_shortcut BEFORE INSERT ON updates FOR EACH ROW
    WHEN (NEW.memory_id IS NOT NULL AND plain_editorial_input(NEW.event,NEW.update_id,NEW.topic_id))
    EXECUTE FUNCTION desk_shortcut();
CREATE TRIGGER zz_natural_setting BEFORE INSERT ON updates FOR EACH ROW
    WHEN (NEW.memory_id IS NOT NULL AND plain_editorial_input(NEW.event,NEW.update_id,NEW.topic_id))
    EXECUTE FUNCTION route_editorial_setting();

ALTER FUNCTION channel_target(updates,bigint,boolean,boolean) RENAME TO target_before_natural_settings;
CREATE FUNCTION channel_target(src updates,jid bigint,live boolean,can_publish boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    IF src.event ? 'natural_setting' THEN
        IF src.event->>'setting_binding' IS NULL THEN
            RETURN '{"text":"Сначала подключи канал в этой теме. Напиши «Подключи канал» и перешли пост после приглашения."}';
        END IF;
        IF src.event->>'kind' IS DISTINCT FROM 'text' OR src.event ?| ARRAY['assistant_action','quoted','reply_to']
           OR NOT EXISTS (
            SELECT FROM channel_bindings c JOIN chat_profiles p
              ON (p.bot_id,p.owner_id,p.revision)=(src.bot_id,src.owner_id,src.profile_revision)
              WHERE c.space_id=src.memory_id AND c.direct=live AND c.bound_by<jid
                AND c.bound_by::text=src.event->>'setting_binding' AND c.changed_by<=jid
              FOR UPDATE OF c) THEN
            RETURN '{"text":"Канал или профиль изменился. Настройки не менял. Повтори просьбу в нужной теме."}';
        END IF;
    END IF;
    RETURN target_before_natural_settings(src,jid,live,can_publish);
END $$;

-- Both settings use their original permission checks in one transaction.
-- If the posts model is missing the audience setting remains untouched.
ALTER FUNCTION column_setting(channel_policies,updates,bigint,boolean) RENAME TO column_before_natural_settings;
CREATE FUNCTION column_setting(cfg channel_policies,src updates,run_id bigint,enabled boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    answer jsonb;
    c channel_bindings;
    note text := '';
BEGIN
    IF NOT src.event ? 'natural_setting' THEN
        RETURN column_before_natural_settings(cfg,src,run_id,enabled);
    END IF;
    SELECT b.* INTO c FROM channel_bindings b JOIN chat_profiles p
      ON (p.bot_id,p.owner_id,p.revision)=(src.bot_id,src.owner_id,src.profile_revision)
      WHERE b.space_id=cfg.space_id AND b.channel_id=cfg.channel_id AND b.bound_by::text=src.event->>'setting_binding'
        AND b.bound_by<run_id AND b.changed_by<=run_id FOR UPDATE OF b;
    IF NOT FOUND OR NOT enabled OR src.event->>'natural_setting' NOT IN ('author_on','both')
       OR src.event ?| ARRAY['assistant_action','quoted','reply_to'] THEN
        RETURN '{"text":"Канал или профиль изменился. Настройки не менял."}';
    END IF;
    answer := column_before_natural_settings(cfg,src,run_id,true);
    IF NOT EXISTS (SELECT FROM channel_bindings WHERE space_id=c.space_id AND author_since=run_id) THEN
        IF NOT active_task_profiles(src) ? 'posts' THEN
            RETURN '{"text":"Сначала назначь модель «Посты» в настройках провайдеров. Настройки канала не менял."}';
        ELSIF cfg.mode='auto' THEN
            RETURN '{"text":"Колонки требуют проверки. Сначала напиши «Только черновики» или «Согласовывай публикации со мной». Настройки не менял."}';
        END IF;
        RETURN answer;
    END IF;
    IF src.event->>'natural_setting'='both' THEN
        src.event := jsonb_set(src.event,'{text}','"/channel audience on"');
        PERFORM target_before_natural_settings(src,run_id,c.direct,false);
        IF NOT EXISTS (SELECT FROM channel_audience WHERE space_id=c.space_id) THEN
            RAISE EXCEPTION 'Could not apply both editorial settings';
        END IF;
        note := 'Включил анализ аудитории. Храню сводку по новым комментариям, реакциям и голосам 30 дней без имён и текстов комментариев.';
        IF NOT EXISTS (SELECT FROM channel_audience WHERE space_id=c.space_id AND discussion_id IS NOT NULL) THEN
            note := note||' Для комментариев нужен доступ к группе обсуждений канала.';
        END IF;
        note := note||E'\n\n';
    END IF;
    RETURN jsonb_build_object('text',note||'Авторские колонки разрешены. В дни без новостей буду чередовать вопросы и колонки. '
        'На каждую нужен один запрос к модели «Посты» по её тарифу. Черновики пришлю в личный чат. '||
        CASE WHEN cfg.paused THEN 'Подбор сейчас на паузе.'
             WHEN cfg.schedule_id IS NULL THEN 'Время подбора пока не задано.'
             ELSE 'Расписание не менял.' END);
END $$;
