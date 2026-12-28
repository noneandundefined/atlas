-- The model sees only action names, supported inputs and purpose. Internal
-- command strings never come from the provider. No publication or grant here.
CREATE FUNCTION editorial_tools()
RETURNS TABLE(action text,route text,accepts_topic boolean,purpose text) LANGUAGE sql IMMUTABLE AS $$
    VALUES
      ('editorial_desk','/channel desk',false,'Состояние редакции, расписание, источники и форматы.'),
      ('reader_feedback','/channel audience',false,'Какие темы просят читатели, обобщённые замечания и реакции. Сбор не включается.'),
      ('poll_results','/post results',false,'Итоги уже проведённых опросов и викторин за месяц.'),
      ('editorial_pick','/post radar',false,'Сам выбери, чем наполнить канал сегодня. Проверь ленты, при нехватке событий подбери другую идею.'),
      ('author_column','/post author',false,'Разовая авторская колонка на самостоятельно выбранную тему. При заданной теме пиши draft или исследуй её.'),
      ('channel_poll','/post poll',true,'Черновик голосования о мнениях подписчиков. Нет правильного ответа.'),
      ('channel_quiz','/post quiz',true,'Черновик викторины для подписчиков с верным ответом и пояснением.'),
      ('channel_activity','/post activity',true,'Сам выбери опрос или викторину с учётом прошлых голосований.')
$$;

-- An administrative question or poll must not load examples of published
-- posts. Examples may influence wording, never the selection of a tool.
ALTER FUNCTION channel_question(text) RENAME TO question_before_editorial_tools;
CREATE FUNCTION channel_question(line text) RETURNS boolean LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT question_before_editorial_tools(line)
        AND owner_lower(line) !~ '(^|[^а-я])(опрос|голосован|голосовал|викторин|квиз|интерактив|активност|редакци|комментари|замечани[яй] читател|отклик|реакци[яиюй]|авторск.{0,4} колонк|спрос[иу]|подписчик.{0,4} выбрал)'
        AND owner_lower(line) !~ '(чем (сегодня )?(оживить|наполнить)|что (сегодня )?(вылож|опубликов|предложить)|подбер[иу]|выбе(ри|решь).{0,14}тем|тему (выбери|придумай))'
$$;

ALTER FUNCTION assistant_command(jsonb) RENAME TO command_before_editorial_tools;
CREATE FUNCTION assistant_command(d jsonb) RETURNS text LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
    spec record;
    topic text;
BEGIN
    SELECT * INTO spec FROM editorial_tools() WHERE action=d->>'action';
    IF FOUND THEN
        IF d-'action'='{}' THEN
            RETURN spec.route;
        END IF;
        IF spec.accepts_topic AND d-'action'-'topic'='{}' AND jsonb_typeof(d->'topic')='string' THEN
            topic := btrim(d->>'topic');
            IF length(topic) BETWEEN 1 AND 80 AND topic ~ '^[а-яА-ЯёЁa-zA-Z0-9 -]+$' THEN
                RETURN spec.route||' '||topic;
            END IF;
        END IF;
        RETURN NULL;
    END IF;
    IF d->>'action' IN ('course','lesson') AND d->>'format'='pdf' AND jsonb_typeof(d->'topic')='string'
       AND command_before_editorial_tools(d-'format') IS NOT NULL THEN
        topic := btrim(d->>'topic');
        IF owner_lower(topic) ~ '^(pdf|files|source|revise)( |$)| в pdf$' THEN
            RETURN NULL;
        END IF;
        RETURN command_before_editorial_tools(jsonb_set(d-'format','{topic}',to_jsonb('pdf '||topic)));
    END IF;
    RETURN command_before_editorial_tools(d);
END $$;

ALTER FUNCTION post_preview(post_versions,boolean) RENAME TO preview_before_editorial_tools;
CREATE FUNCTION post_preview(v post_versions,can_approve boolean) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    page jsonb := preview_before_editorial_tools(v,can_approve);
    note text;
BEGIN
    IF v.send_format='poll' AND v.note IS NULL THEN
        note := replace(page->>'text','Другая идея — /post activity. Результаты — /post results.',
            'Для другой идеи напиши «Предложи активность». Для итогов — «Как проголосовали читатели?»');
        note := replace(note,'Черновик. Для согласования — /channel approval и /post.',
            'Личный черновик. В канал ничего не отправлено. Можно попросить другой вопрос.');
        RETURN jsonb_set(page,'{text}',to_jsonb(note));
    END IF;
    RETURN page;
END $$;

-- Reconnecting and changing permissions are not status checks.
CREATE FUNCTION wallet_session_mode(scope bigint) RETURNS text LANGUAGE sql STABLE STRICT AS $$
    SELECT CASE WHEN wallet_context(scope)->'connected' IS DISTINCT FROM 'true'::jsonb THEN 'disconnected'
        WHEN EXISTS (SELECT FROM walt_settings s JOIN memory_spaces m ON m.id=s.space_id
                 JOIN walt_executors e ON (e.bot_id,e.owner_id,e.connected_space)=(m.bot_id,m.owner_id,m.id)
                 WHERE s.space_id=scope AND s.mode='confirm' AND s.trading AND e.ceiling='confirm'
                   AND NOT EXISTS (SELECT FROM walt_halts h WHERE h.bot_id=m.bot_id AND h.owner_id=m.owner_id AND h.resumed_by IS NULL))
            THEN 'confirm' ELSE 'readonly' END
$$;

CREATE FUNCTION wallet_session_summary(scope bigint) RETURNS text LANGUAGE plpgsql STABLE STRICT AS $$
DECLARE
    mode text := wallet_session_mode(scope);
    notifications wallet_notifications;
    info text;
BEGIN
    IF mode='disconnected' THEN
        RETURN 'Wallet в этом проекте сейчас недоступен. Проверь «Интеграции». Если хочешь начать вход, напиши «Подключи Wallet».';
    END IF;
    info := CASE WHEN mode='confirm' THEN 'Wallet подключён. Каждую заявку нужно подтвердить отдельно.'
        ELSE 'Wallet подключён для чтения. Доступны данные и сигналы. Отправка заявок закрыта.' END;
    SELECT * INTO notifications FROM wallet_notifications WHERE space_id=scope;
    IF NOT FOUND OR NOT notifications.enabled OR notifications.muted_by_owner THEN
        RETURN info||E'\nФоновые уведомления выключены. Напиши «Присылай сильные сигналы», чтобы включить их.';
    END IF;
    info := info||E'\nПроверка сигналов включена. Уведомления приходят только при подходящих условиях, не чаще одного раза за четыре часа.';
    IF notifications.last_sent>now()-interval '4 hours' THEN
        info := info||' Сейчас действует интервал между уведомлениями.';
    END IF;
    RETURN info||E'\nДля разовой проверки можно написать «Дай сигнал».';
END $$;

ALTER FUNCTION assistant_context(bigint,bigint,bigint,integer) RENAME TO context_before_editorial_tools;
CREATE FUNCTION assistant_context(b bigint,o bigint,jid bigint,attempt_no integer)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    ctx jsonb := context_before_editorial_tools(b,o,jid,attempt_no);
    src updates;
    catalog jsonb;
    scope bigint;
BEGIN
    IF ctx IS NULL OR ctx='{}' THEN
        RETURN ctx;
    END IF;
    SELECT u.* INTO STRICT src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no);
    IF src.event ? 'quoted' THEN
        RETURN (ctx-'investment_brief'-'index_closes'-'web_post_plan')||'{"quoted_input":true}';
    END IF;
    -- For a topical post give the researcher formatting statistics only.
    -- Never derive a public search query from previous channel posts.
    IF ctx ? 'web_post_plan' AND ctx#>'{editorial_profile,channel_archive}' ? 'examples'
        AND owner_lower(src.event->>'text') ~ '(ожидани|прогноз|среднесро|свежи|патт?ерн|что (будет|ждать)|динамик|куда пойдет|фактчек|сверь|найди|источни)' THEN
        ctx := jsonb_set(ctx,'{editorial_profile,channel_archive}',
            ((ctx#>'{editorial_profile,channel_archive}')-'examples')
              ||jsonb_build_object('layout',channel_layout(src.memory_id)));
    END IF;
    IF src.event ?| ARRAY['reply_to','forward_origin','file_id','example_binding','prompt_id'] THEN
        RETURN ctx;
    END IF;
    scope := src.memory_id;
    SELECT jsonb_object_agg(t.action,t.purpose||CASE WHEN t.accepts_topic THEN ' Допустимо поле topic.' ELSE '' END)
      INTO catalog FROM editorial_tools() t;
    RETURN ctx||jsonb_build_object('editorial_tools',catalog,
        'author_columns',EXISTS (SELECT FROM channel_bindings c WHERE c.space_id=scope AND c.author_since IS NOT NULL),
        'audience_enabled',EXISTS (SELECT FROM channel_audience a WHERE a.space_id=scope),
        'discussion_seen',EXISTS (SELECT FROM channel_audience a WHERE a.space_id=scope AND a.discussion_id IS NOT NULL),
        'wallet_session',wallet_session_mode(scope));
END $$;

-- Recheck the same boundaries at dispatch even if a model guesses an action
-- it was not offered. Explicit Telegram replies keep the older quote policy.
ALTER FUNCTION assistant_decide(bigint,bigint,bigint,integer,jsonb) RENAME TO decide_before_editorial_tools;
CREATE FUNCTION assistant_decide(b bigint,o bigint,jid bigint,attempt_no integer,request jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    op text := request#>>'{intent,action}';
    line text;
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no)
        AND j.state='running' AND j.lease_until>now() AND u.event->>'kind'='assistant';
    IF NOT FOUND THEN
        RETURN '{"blocked":true}';
    END IF;
    IF src.event ? 'quoted' AND op NOT IN ('answer','draft') THEN
        RETURN '{"invalid":true}';
    END IF;
    IF op='wallet_status' OR EXISTS (SELECT FROM editorial_tools() WHERE action=op) THEN
        line := owner_lower(src.event->>'text');
        IF src.event ?| ARRAY['reply_to','quoted','file_id','forward_origin','example_binding','prompt_id']
           OR (op IN ('channel_poll','channel_quiz','channel_activity','editorial_pick','author_column')
               AND line ~ '(^|[^а-я])(отмени|отмена|не (надо|нужно|хочу|создавай|делай|готовь|пиши|подбирай|предлагай))([^а-я]|$)') THEN
            RETURN '{"invalid":true}';
        END IF;
    END IF;
    IF op='wallet_status' THEN
        IF request->'intent'<>'{"action":"wallet_status"}'::jsonb THEN
            RETURN '{"invalid":true}';
        END IF;
        request := jsonb_set(request,'{intent}',jsonb_build_object('action','answer','text',wallet_session_summary(src.memory_id)));
    END IF;
    RETURN decide_before_editorial_tools(b,o,jid,attempt_no,request);
END $$;

-- Reading the summary never grants permission to start collection or erase it.
ALTER FUNCTION channel_target(updates,bigint,boolean,boolean) RENAME TO target_before_editorial_tools;
CREATE FUNCTION channel_target(src updates,jid bigint,live boolean,can_publish boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    IF src.event @> '{"kind":"text","assistant_action":"reader_feedback","text":"/channel audience"}' THEN
        src.event := src.event-'assistant_action';
    END IF;
    RETURN target_before_editorial_tools(src,jid,live,can_publish);
END $$;

-- Keep the editorial statistics and the existing buttons, but show examples
-- that can be copied into an ordinary conversation.
ALTER FUNCTION desk_overview(channel_policies) RENAME TO overview_before_editorial_tools;
CREATE FUNCTION desk_overview(cfg channel_policies) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    page jsonb := overview_before_editorial_tools(cfg);
    heading text := split_part(page->>'text',E'\n\nЕжедневный подбор — ',1);
    columns boolean := EXISTS (SELECT FROM channel_bindings c WHERE c.space_id=cfg.space_id AND c.author_since IS NOT NULL);
BEGIN
    RETURN jsonb_set(page,'{text}',to_jsonb(heading||E'\n\nАвторские колонки в дни без новостей '
        ||CASE WHEN columns THEN 'разрешены.' ELSE 'выключены.' END
        ||E'\n\nМожно написать своими словами\n«Что выложить сегодня?»\n«Как проголосовали читатели?»'
        ||E'\n«Что интересует подписчиков?»\n«Предлагай посты каждый день в 09:00»'
        ||E'\n«Присылай важные новости рынка» — проверка каждые полчаса с расходом модели.'));
END $$;

ALTER FUNCTION activity_results(channel_policies) RENAME TO results_before_editorial_tools;
CREATE FUNCTION activity_results(cfg channel_policies) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    page jsonb := results_before_editorial_tools(cfg);
BEGIN
    IF page->>'text' LIKE 'Сбор голосов выключен.%' THEN
        RETURN '{"text":"Сбор голосов выключен. Напиши «Включи анализ комментариев». Смогу учитывать голоса за темы новых опросов без имён подписчиков."}';
    END IF;
    RETURN jsonb_set(page,'{text}',to_jsonb(replace(page->>'text','Создай первый через /post poll.',
        'Можешь написать «Сделай опрос для канала».')));
END $$;
