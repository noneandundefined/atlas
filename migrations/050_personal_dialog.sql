BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=50) AS installed \gset
\if :installed
\else

-- Keep the original spelling of owner data. Translation is one-to-one
-- even on clusters initialized with LC_CTYPE=C.
CREATE FUNCTION owner_lower(input text) RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT translate(input,'АБВГДЕЁЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯёABCDEFGHIJKLMNOPQRSTUVWXYZ',
                           'абвгдеежзийклмнопрстуфхцчшщъыьэюяеabcdefghijklmnopqrstuvwxyz')
$$;

CREATE FUNCTION study_topic(input text) RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE WHEN owner_lower(input) ~ '^(?:о |про |по )?(?:брокерск(?:их|ие|им) )?комисси(?:и|ях|ям|ю)(?: для (?:новичков|начинающих))?$'
                THEN 'комиссии' ELSE input END
$$;

ALTER FUNCTION chat_action(text) RENAME TO chat_before_personal;
CREATE FUNCTION chat_action(input text) RETURNS text LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
    phrase text;
    line text;
    parts text[];
    moment text;
    task text;
BEGIN
    IF length(input)>600 OR input ~ '[[:cntrl:]]' OR btrim(input) LIKE '/%' THEN
        RETURN NULL;
    END IF;
    phrase := btrim(regexp_replace(input,' +',' ','g'));
    line := regexp_replace(owner_lower(phrase),'^(?:(?:пожалуйста|атлас|бот|привет|можешь),? )+','');
    phrase := right(phrase,length(line));
    line := regexp_replace(line,'(,? пожалуйста)?[.!?]*$','');
    phrase := left(phrase,length(line));

    IF line ~ '^(?:(?:дай|покажи|пришли|собери|подготовь|составь|сделай|хочу|можно) (?:мне )?)?(?:(?:дневной|ежедневный|недельный|еженедельный|краткий) )?отчет(?: по проекту)?(?: за (?:неделю|день|сегодня))?$' THEN
        RETURN CASE WHEN line LIKE '%недел%' THEN '/report week' ELSE '/report day' END;
    ELSIF line IN ('что ты умеешь','что ты можешь','помощь','помоги с ботом') THEN
        RETURN '/help';
    ELSIF line IN ('что ты помнишь','что ты обо мне помнишь','что ты знаешь обо мне','покажи память','мои настройки') THEN
        RETURN '/memory';
    ELSIF line IN ('забудь все','очисти память','очисти память проекта') THEN
        RETURN '/forget';
    ELSIF line IN ('как ты работаешь','покажи статус','проверь состояние бота') THEN
        RETURN '/status';
    ELSIF line IN ('мои подключения','настройки модели','покажи модели','поменяй модель') THEN
        RETURN '/providers';
    ELSIF line IN ('покажи интеграции','открой интеграции','подключи mcp') THEN
        RETURN '/mcp';
    ELSIF line IN ('как подключить канал','как подключить тг канал','как подключить телеграм канал',
                   'как подключить telegram канал','подключи канал','подключи тг канал') THEN
        RETURN '/channel help';
    ELSIF line IN ('что с каналом','покажи настройки канала','какие источники подключены',
                   'ты анализируешь новости рынка','ты предлагаешь посты сам') THEN
        RETURN '/channel';
    ELSIF line IN ('проверь новости рынка','проанализируй новости рынка','что нового на рынке',
                   'подготовь пост по новостям','собери новости рынка','предложи пост по новостям',
                   'придумай пост по новостям','сделай пост по новостям рынка') THEN
        RETURN '/post new';
    ELSIF line IN ('не предлагай посты','приостанови подбор постов','перестань предлагать посты') THEN
        RETURN '/channel pause';
    ELSIF line IN ('покажи мои источники','покажи источники') THEN
        RETURN '/editor list';
    ELSIF line IN ('сделай урок короче','сократи урок') THEN
        RETURN '/study revise short';
    ELSIF line IN ('возобнови подбор постов','продолжай предлагать посты') THEN
        RETURN '/channel resume';
    END IF;

    parts := regexp_match(line,'^(запомни|мое предпочтение|моя цель|мое правило|мой проект|переключись на проект|аудитория канала|стиль канала|добавь источник|мой часовой пояс)(?: [—-]|:|,)? (.+)$');
    IF parts IS NOT NULL THEN
        task := CASE parts[1] WHEN 'моя цель' THEN '/goal' WHEN 'мое правило' THEN '/policy'
            WHEN 'мой проект' THEN '/project' WHEN 'переключись на проект' THEN '/project'
            WHEN 'аудитория канала' THEN '/editor audience' WHEN 'стиль канала' THEN '/editor style'
            WHEN 'добавь источник' THEN '/editor source' WHEN 'мой часовой пояс' THEN '/timezone'
            ELSE '/prefer' END;
        IF task='/timezone' AND parts[2] IN ('москва','екатеринбург','utc') THEN
            RETURN chat_before_personal(line);
        END IF;
        RETURN task||' '||right(phrase,length(parts[2]));
    END IF;
    parts := regexp_match(line,'^источник #?([1-9][0-9]{0,17}) (rss|api|search) (.+)$');
    IF parts IS NOT NULL AND length(parts[3])<=300 THEN
        RETURN '/feed '||parts[1]||' '||parts[2]||' '||right(phrase,length(parts[3]));
    END IF;

    -- A bare request starts a scoped question. Do not silently substitute
    -- the worked example used by the legacy commands.
    parts := regexp_match(line,'^(?:сделай|создай|подготовь|разработай|составь|собери|придумай|хочу) (?:мне )?(?:короткий |учебный )?(курс|мини[- ]?курс|урок|тест)(?:[: ]+(?:(?:по теме|на тему|по|про|о|об) )?(.+))?$');
    IF parts IS NOT NULL THEN
        task := CASE parts[1] WHEN 'урок' THEN '/study' WHEN 'тест' THEN '/quiz' ELSE '/course' END;
        IF parts[2] IS NULL THEN
            RETURN task||' ?';
        END IF;
        IF parts[2] ~ '^(?:files|source|revise)( |$)' OR line ~ '(?:скриншот|карточ).*комисси' THEN
            RETURN NULL;
        END IF;
        RETURN task||' '||study_topic(right(phrase,length(parts[2])));
    END IF;

    parts := regexp_match(line,'^(?:напомни|напоминай) (?:мне )?(сегодня|завтра|каждый день|ежедневно) в ([01]?[0-9]|2[0-3])(?::([0-5][0-9]))? (.+)$');
    IF parts IS NOT NULL THEN
        moment := lpad(parts[2],2,'0')||':'||COALESCE(parts[3],'00');
        RETURN CASE parts[1] WHEN 'сегодня' THEN '/remind today ' WHEN 'завтра' THEN '/remind tomorrow '
            ELSE '/daily ' END||moment||' '||right(phrase,length(parts[4]));
    END IF;
    parts := regexp_match(line,'^(?:(?:каждое утро|каждый день|ежедневно) )?(?:предлагай|готовь|присылай) (?:мне )?(?:посты?|идеи для постов|черновики)(?: (?:для|в) (?:тг[- ]|телеграм[- ]|telegram[- ])?канал[а]?)?(?: каждый день| ежедневно)? в ([01]?[0-9]|2[0-3])(?::([0-5][0-9]))?(?: утра)?$');
    IF parts IS NOT NULL AND line ~ '(каждое утро|каждый день|ежедневно)' THEN
        RETURN '/channel drafts '||lpad(parts[1],2,'0')||':'||COALESCE(parts[2],'00');
    END IF;

    IF line ~ '^(?:придумай|предложи|набросай|напиши|подготовь|сделай|создай|сочини) (?:мне )?(?:идею для |тему для |короткий |новый )?пост(?:а)?( |$)' AND
       line NOT IN ('сделай пост короче','подготовь пост для канала') THEN
        RETURN '/compose';
    END IF;
    RETURN chat_before_personal(input);
END $$;

-- A conversation about a subject uses the chat model when no specialised
-- route was assigned. Never retry a failed or revoked lesson on another model.
CREATE FUNCTION pin_conversation_lesson() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    chat jsonb;
BEGIN
    IF NOT NEW.task_profiles ? 'lessons' AND
       (NEW.event ? 'study_request' OR NEW.event->>'text' LIKE '/study revise %'
        OR (NEW.event->>'kind'='callback' AND EXISTS (
            SELECT FROM buttons WHERE token::text=NEW.event->>'button' AND action='learn_view'))) THEN
        SELECT v.profile INTO chat FROM profile_versions v
          WHERE (v.bot_id,v.owner_id,v.revision)=(NEW.bot_id,NEW.owner_id,NEW.profile_revision);
        IF chat ? 'id' THEN
            NEW.task_profiles := jsonb_set(NEW.task_profiles,'{lessons}',chat);
            NEW.event := NEW.event||'{"chat_lesson":true}'::jsonb;
        END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER z_conversation_lesson BEFORE INSERT ON updates
    FOR EACH ROW EXECUTE FUNCTION pin_conversation_lesson();

-- A follow-up about a period applies only to the immediately preceding
-- report in the active conversation. Do not recover context after erasure.
CREATE INDEX conversation_recent ON updates(memory_id, received_at DESC, update_id DESC)
    WHERE memory_id IS NOT NULL;
CREATE FUNCTION follows_report(p_bot bigint,p_owner bigint,p_topic bigint) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT EXISTS (
        SELECT FROM topics t JOIN chat_profiles c USING(bot_id,owner_id)
        JOIN memory_spaces m ON (m.bot_id,m.owner_id,m.topic_id,m.project,m.provider_id)=
            (t.bot_id,t.owner_id,t.topic_id,t.project,(c.profile->>'id')::uuid)
        CROSS JOIN LATERAL (
            SELECT bot_id,update_id FROM updates
            WHERE memory_id=m.id AND memory_generation=m.generation
            ORDER BY received_at DESC,update_id DESC LIMIT 1
        ) u
        JOIN jobs j ON (j.bot_id,j.update_id)=(u.bot_id,u.update_id)
        JOIN report_snapshots r ON r.job_id=j.id AND r.space_id=m.id
        WHERE (t.bot_id,t.owner_id,t.topic_id)=(p_bot,p_owner,p_topic)
          AND j.state='succeeded' AND r.expires_at>now()
    )
$$;

-- This is the existing conversation step, after reply-to routing and before
-- inbox deduplication. No attachment, model output or timer enters it.
CREATE OR REPLACE FUNCTION enqueue_before_initiative(p_bot bigint,p_owner bigint,p_event jsonb,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    original text := p_event->>'text';
    action text;
    pending text;
    draft bigint;
BEGIN
    IF p_event->>'kind'='text' AND original IS NOT NULL AND original NOT LIKE '/%'
       AND EXISTS (SELECT FROM chat_profiles WHERE bot_id=p_bot AND owner_id=p_owner AND profile<>'{}'::jsonb) THEN
        IF p_event ? 'prompt_id' THEN
            SELECT p.selection->>'command' INTO pending FROM prompts p JOIN topics t ON t.current_menu=p.job_id
              WHERE (t.bot_id,t.owner_id,t.topic_id)=(p_bot,p_owner,(p_event->>'topic_id')::bigint)
                AND p.job_id=(p_event->>'prompt_id')::bigint AND p.action='learn_topic' AND p.expires_at>now();
            IF pending IN ('/course','/study','/quiz') THEN
                p_event := p_event||jsonb_build_object('text',pending||' '||study_topic(btrim(original)),
                                                       'study_request',true);
            END IF;
        ELSE
            action := chat_action(original);
            IF owner_lower(btrim(original,' .!?')) ~ '^(а )?за (неделю|день|сегодня)$' THEN
                IF follows_report(p_bot,p_owner,(p_event->>'topic_id')::bigint) THEN
                    action := CASE WHEN owner_lower(original) LIKE '%неделю%' THEN '/report week' ELSE '/report day' END;
                END IF;
            END IF;
            IF action IN ('/post shorten','/study revise short','/study revise simple','/post') OR
               owner_lower(btrim(original,' .!?')) IN ('сократи','еще короче','перепиши','другой вариант') THEN
                SELECT CASE WHEN u.event ? 'compose' THEN mt.job_id END INTO draft
                  FROM topics t JOIN chat_profiles c USING(bot_id,owner_id)
                  JOIN memory_spaces m ON (m.bot_id,m.owner_id,m.topic_id,m.project,m.provider_id)=
                    (t.bot_id,t.owner_id,t.topic_id,t.project,(c.profile->>'id')::uuid)
                  JOIN memory_turns mt ON mt.space_id=m.id AND mt.expires_at>now()
                  JOIN jobs j ON j.id=mt.job_id JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
                  WHERE (t.bot_id,t.owner_id,t.topic_id)=(p_bot,p_owner,(p_event->>'topic_id')::bigint)
                    AND NOT EXISTS (SELECT FROM lesson_views l WHERE l.space_id=m.id AND l.job_id>mt.job_id)
                    AND NOT EXISTS (SELECT FROM post_versions v WHERE v.space_id=m.id AND v.id>mt.job_id)
                  ORDER BY mt.job_id DESC LIMIT 1;
            END IF;
            IF action='/post' AND draft IS NOT NULL THEN
                p_event := p_event||jsonb_build_object('text','/recall_post','draft_job',draft);
            ELSIF action='/compose' OR draft IS NOT NULL THEN
                p_event := p_event||jsonb_build_object('compose',true);
            ELSIF action IS NOT NULL THEN
                p_event := jsonb_set(p_event,'{text}',to_jsonb(action));
                IF action ~ '^/(course|study|quiz) ' AND action NOT LIKE '/study revise %' THEN
                    p_event := p_event||jsonb_build_object('study_request',true);
                END IF;
            END IF;
        END IF;
    END IF;
    RETURN enqueue_before_conversation(p_bot,p_owner,p_event,p_limit);
END $$;

-- A request to see the last conversational draft must not regenerate it.
-- Recheck the memory generation at read time. Never copy text into the inbox.
ALTER FUNCTION read_memory(bigint,bigint,bigint,integer) RENAME TO read_before_personal;
CREATE FUNCTION read_memory(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    result jsonb := read_before_personal(p_bot,p_owner,p_job,p_attempt);
    original text;
BEGIN
    IF result IS NOT NULL THEN
        SELECT mt.answer INTO original FROM jobs j JOIN updates u USING(bot_id,update_id)
          JOIN memory_turns mt ON mt.job_id=(u.event->>'draft_job')::bigint
          WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner
            AND mt.space_id=(result->>'id')::bigint AND mt.expires_at>now() AND mt.job_id<p_job;
        IF FOUND THEN
            result := result||jsonb_build_object('last_post',original);
        END IF;
    END IF;
    RETURN result;
END $$;

-- Relative reminders use the original receipt time and the owner's zone.
ALTER FUNCTION schedule_command(updates,timestamptz,integer) RENAME TO schedule_before_personal;
CREATE FUNCTION schedule_command(src updates,at_time timestamptz,p_limit integer) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    line text := src.event->>'text';
    zone_name text;
    local_day date;
BEGIN
    IF line ~ '^/remind (today|tomorrow) ' THEN
        SELECT zone INTO zone_name FROM schedule_settings WHERE bot_id=src.bot_id AND owner_id=src.owner_id;
        IF zone_name IS NULL THEN
            RETURN 'В каком часовом поясе? Напиши «Мой часовой пояс Москва» или свой город в формате Asia/Yekaterinburg и повтори просьбу.';
        END IF;
        local_day := (src.received_at AT TIME ZONE zone_name)::date + CASE WHEN line LIKE '/remind tomorrow %' THEN 1 ELSE 0 END;
        src.event := jsonb_set(src.event,'{text}',to_jsonb(regexp_replace(line,'^/remind (today|tomorrow) ','/remind '||local_day||' ')));
    END IF;
    RETURN schedule_before_personal(src,at_time,p_limit);
END $$;

ALTER FUNCTION learning_request(bigint,bigint,bigint,integer,jsonb) RENAME TO learning_before_personal;
CREATE FUNCTION learning_request(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,selection jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    line text;
    subject text;
    task text;
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now();
    IF src.event ? 'study_request' THEN
        line := src.event->>'text';
        task := split_part(line,' ',1);
        subject := btrim(substr(line,length(task)+1));
        IF EXISTS (SELECT FROM module_decisions WHERE bot_id=p_bot AND owner_id=p_owner
                   AND module='education' AND NOT enabled) THEN
            RETURN '{"text":"Обучение отключено. Сначала включи модуль Education.","buttons":[]}';
        END IF;
        IF src.event ? 'prompt_id' THEN
            UPDATE prompts p SET resumed_by=p_job FROM jobs j JOIN updates u USING(bot_id,update_id)
              JOIN topics t ON t.current_menu=j.id
              WHERE p.job_id=j.id AND p.job_id=(src.event->>'prompt_id')::bigint AND p.action='learn_topic'
                AND p.selection->>'command'=task AND p.expires_at>now() AND j.state='succeeded'
                AND (t.bot_id,t.owner_id,t.topic_id)=(p_bot,p_owner,src.topic_id)
                AND u.memory_id=src.memory_id AND u.memory_generation=src.memory_generation
                AND u.profile_revision=src.profile_revision AND u.task_profiles=src.task_profiles
                AND (p.resumed_by IS NULL OR p.resumed_by=p_job);
            IF NOT FOUND THEN
                RETURN '{"text":"Вопрос устарел или ответ уже принят. Укажи тему заново.","buttons":[]}';
            END IF;
            IF owner_lower(subject) IN ('отмена','передумал','не надо','отмени') THEN
                RETURN '{"text":"Хорошо, отменил.","buttons":[]}';
            END IF;
        END IF;
        IF subject IN ('?','') OR length(subject)>240 OR subject ~ '[[:cntrl:]]|^(files|source|revise)( |$)' THEN
            RETURN jsonb_build_object('text',CASE task WHEN '/course' THEN 'На какую тему сделать курс?'
                WHEN '/quiz' THEN 'На какую тему сделать тест?' ELSE 'О чём подготовить урок?' END||
                ' Напиши тему и для кого материал. Например, «Облигации для начинающих» или «Комиссии».',
                'prompt','learn_topic','selection',jsonb_build_object('command',task),
                'buttons','[{"text":"Отмена","action":"tool_decline"}]'::jsonb);
        END IF;
    END IF;
    RETURN learning_before_personal(p_bot,p_owner,p_job,p_attempt,selection);
END $$;

-- Keep the publication checks and approval binding in the existing pipeline.
-- Only replace the setup hints shown in the owner chat.
ALTER FUNCTION publication_start(updates,channel_policies,bigint,timestamptz,text) RENAME TO start_before_personal;
CREATE FUNCTION publication_start(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    result jsonb := start_before_personal(src,cfg,run_id,at_time,zone_name);
    answer text := result->>'text';
    line text := src.event->>'text';
    guide text := 'Добавь разрешённую ленту фразой «Добавь источник https://example.org/rss», подставив её адрес. '
                  'Затем укажи номер, формат и реальные условия использования. Например, «Источник 1 RSS С указанием источника».';
BEGIN
    IF answer LIKE 'Демо · канал %' THEN
        answer := split_part(answer,E'\n/',1);
        IF answer LIKE '% · пауза%' THEN
            answer := answer||E'\nПодбор приостановлен. Для запуска напиши «Возобнови подбор постов».';
        ELSIF jsonb_array_length(news_feeds(cfg.space_id,cfg))=0 THEN
            answer := answer||E'\nНовости пока не проверяю. '||guide;
        ELSIF answer LIKE '%Расписание выкл%' THEN
            answer := answer||E'\nДля разового подбора напиши «Проверь новости рынка». Для ежедневного — «Предлагай посты каждый день в 09:00».';
        ELSE
            answer := answer||E'\nБуду проверять разрешённые ленты по расписанию. Чтобы остановить подбор, напиши «Не предлагай посты».';
        END IF;
    ELSIF answer LIKE 'Выпуск пропущен. Разреши источник%' THEN
        answer := 'Выпуск пропущен. '||guide;
    ELSIF line LIKE '/feed %' AND answer LIKE 'Источник разрешён%' AND split_part(line,' ',3)<>'search' THEN
        answer := 'Источник разрешён для сбора. Теперь напиши «Проверь новости рынка».';
    ELSIF answer LIKE 'Сначала выбери /timezone%' THEN
        answer := 'Сначала укажи часовой пояс. Например, «Мой часовой пояс Москва» или «Мой часовой пояс Asia/Yekaterinburg». Затем повтори просьбу.';
    ELSIF answer LIKE 'Нет актуальной версии.%' THEN
        answer := 'Нет актуальной версии. Напиши «Придумай пост» для идеи или «Проверь новости рынка» для выпуска по лентам.';
    ELSE
        RETURN result;
    END IF;
    RETURN jsonb_set(result,'{text}',to_jsonb(answer));
END $$;

INSERT INTO atlas_migrations(version) VALUES (50);
\endif
COMMIT;
