BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=71) AS installed \gset
\if :installed
\else

-- The model can describe a workflow. Only the owner's current request can
-- authorize its board, and no plan carries permission to publish.
CREATE FUNCTION assignment_plan(line text,d jsonb) RETURNS jsonb LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
    phrase text := owner_lower(line);
    board text := d->>'board';
    subject text := btrim(d->>'topic');
    weekday text := d->>'report';
    days text[] := ARRAY['понедельник','вторник','сред','четверг','пятниц','суббот','воскресен'];
    steps jsonb := '["lesson"]';
BEGIN
    IF d-ARRAY['action','topic','files','board','day','time','report']<>'{}' OR
       jsonb_typeof(d->'files') IS DISTINCT FROM 'boolean' OR jsonb_typeof(d->'topic') IS DISTINCT FROM 'string' OR
       length(subject)>120 OR subject ~ '[[:cntrl:]|]|^(files|source|revise)( |$)|^[/?) ]' OR
       phrase !~ '(урок|заняти|обучени)' OR
       phrase !~ '(^|[^а-я])(заведи|добавь|занеси|поставь|создай|оформи|запиши|запланируй) (по нему |по уроку |мне |новую |на доске |в (notion|github|trello) )?(задачу|карточку)($|[^а-я])' OR
       phrase ~ '(^|[^а-яa-z])(не|нет|без|если|отмени|нельзя|запрети|вместо)([^а-яa-z]|$)' OR
       board IS NULL OR board NOT IN ('notion','github','trello','default') OR
       (board='default' AND (phrase !~ 'доск' OR phrase ~ '(notion|github|trello)')) OR
       (board<>'default' AND (NOT board=ANY(regexp_split_to_array(phrase,'[^a-z]+')) OR
          replace(phrase,board,'') ~ '(notion|github|trello)')) OR
       (d->'files'='true' AND (phrase !~ '(файл|материал|вложени|документ|pdf|скриншот)' OR subject<>'комиссии')) THEN
        RETURN NULL;
    END IF;
    IF d ?| ARRAY['time','day'] THEN
        IF (d->>'day') IS NULL OR d->>'day' NOT IN ('today','tomorrow','day_after') OR
           d->>'time' IS NULL OR d->>'time' !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' OR
           strpos(phrase,d->>'time')=0 OR phrase !~ '(пост|публикац|опублику|выпуск|черновик)' OR
           phrase !~ (CASE d->>'day' WHEN 'today' THEN 'сегодня' WHEN 'tomorrow' THEN '(^|[^а-я])завтра'
                         ELSE 'послезавтра' END) THEN
            RETURN NULL;
        END IF;
        steps := steps||'["draft"]'::jsonb;
    END IF;
    steps := steps||'["board"]'::jsonb;
    IF d ? 'report' THEN
        IF jsonb_typeof(d->'report')<>'number' OR weekday !~ '^[1-7]$' OR phrase !~ 'отчет' OR
           strpos(phrase,days[weekday::int])=0 OR NOT d ? 'time' THEN
            RETURN NULL;
        END IF;
        steps := steps||'["report"]'::jsonb;
    END IF;
    RETURN (d-'action'-'topic')||jsonb_build_object('steps',steps,'version',1,
        'style',phrase ~ 'в моем стиле',
        'draw',phrase ~ '(нарисуй|сгенерируй|создай) (для (него|поста) )?обложку');
END $$;

ALTER FUNCTION assistant_command(jsonb) RENAME TO command_before_workflows;
CREATE FUNCTION assistant_command(d jsonb) RETURNS text LANGUAGE plpgsql IMMUTABLE STRICT AS $$
BEGIN
    -- Allow acronyms such as TP/SL without accepting paths or commands.
    IF d->>'action' IN ('lesson','quiz','course') AND d-'action'-'topic'='{}' AND
       jsonb_typeof(d->'topic')='string' AND length(d->>'topic') BETWEEN 3 AND 240 AND
       d->>'topic' ~ '^[A-Za-zА-Яа-яЁё0-9 -]*[A-Za-z]+/[A-Za-z]+[A-Za-zА-Яа-яЁё0-9 -]*$' AND
       btrim(d->>'topic') !~ '^(files|source|revise) ' THEN
        RETURN CASE d->>'action' WHEN 'lesson' THEN '/study ' WHEN 'quiz' THEN '/quiz ' ELSE '/course ' END||btrim(d->>'topic');
    END IF;
    RETURN command_before_workflows(d);
END $$;

ALTER FUNCTION assistant_decide(bigint,bigint,bigint,integer,jsonb) RENAME TO decide_before_workflows;
CREATE FUNCTION assistant_decide(b bigint,o bigint,jid bigint,attempt_no integer,request jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    d jsonb := request->'intent';
    src updates;
    plan jsonb;
    result jsonb;
    ev jsonb;
    topic text := btrim(d->>'topic');
BEGIN
    IF d->>'action' IS DISTINCT FROM 'assignment' THEN
        RETURN decide_before_workflows(b,o,jid,attempt_no,request);
    END IF;
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.attempt=attempt_no
        AND j.state='running' AND j.lease_until>now() AND u.event->>'kind'='assistant' FOR UPDATE OF j,u;
    plan := assignment_plan(src.event->>'text',d);
    IF plan IS NULL THEN
        RETURN '{"invalid":true}';
    END IF;
    IF plan->>'board'='default' THEN
        plan := jsonb_set(plan,'{board}',to_jsonb(COALESCE((SELECT board FROM office_settings
            WHERE (bot_id,owner_id)=(b,o)),'github')));
    END IF;
    IF plan->>'board'='notion' AND src.event ? 'notion_source' THEN
        plan := plan||jsonb_build_object('notion_source',src.event->'notion_source');
    END IF;
    -- The existing lesson action accounts for the routing call and pins
    -- the specialist. An empty topic opens a scoped follow-up below.
    result := decide_before_workflows(b,o,jid,attempt_no,jsonb_set(request,'{intent}',
        jsonb_build_object('action','lesson','topic',COALESCE(NULLIF(topic,''),'уточнение'))));
    IF NOT result ? 'event' THEN
        RETURN result;
    END IF;
    ev := ((result->'event')-'notion_source')||jsonb_build_object('assignment_plan',plan);
    IF plan->'files'='true' THEN
        ev := jsonb_set(ev,'{text}','"/study files"');
    ELSIF topic='' THEN
        ev := jsonb_set(ev,'{text}','"/study ?"');
    END IF;
    UPDATE updates SET event=ev WHERE (bot_id,update_id)=(b,src.update_id);
    RETURN jsonb_set(result,'{event}',ev);
END $$;

ALTER FUNCTION enqueue(bigint,bigint,jsonb,integer) RENAME TO enqueue_before_workflows;
CREATE FUNCTION enqueue(p_bot bigint,p_owner bigint,p_event jsonb,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    previous updates;
BEGIN
    -- Only a reply to an actual question in this topic goes through the
    -- existing question handler. Ordinary replies still use the assistant.
    IF p_event->>'kind'='assistant' AND p_event ? 'reply_to' AND EXISTS (
        SELECT FROM jobs j JOIN updates u USING(bot_id,update_id)
          JOIN external_operations e ON e.job_id=j.id
          WHERE j.bot_id=p_bot AND u.owner_id=p_owner AND u.topic_id=(p_event->>'topic_id')::bigint
            AND u.event ? 'review_question' AND e.operation='local.sendMessage'
            AND e.state IN ('sent','simulated') AND e.external_id=p_event->>'reply_to') THEN
        p_event := jsonb_set(p_event,'{kind}','"text"');
    END IF;
    IF p_event->>'kind'='text' AND p_event ? 'prompt_id' AND p_event ? 'text' THEN
        SELECT u.* INTO previous FROM prompts p JOIN jobs j ON j.id=p.job_id
          JOIN updates u USING(bot_id,update_id) JOIN topics t ON t.current_menu=j.id
          WHERE p.job_id=(p_event->>'prompt_id')::bigint AND p.action IN ('learn_zone','learn_topic')
            AND (t.bot_id,t.owner_id,t.topic_id)=(p_bot,p_owner,(p_event->>'topic_id')::bigint)
            AND p.expires_at>now() AND j.state='succeeded' AND u.event ? 'assignment_plan';
        IF FOUND THEN
            p_event := p_event||jsonb_build_object('assignment_plan',previous.event->'assignment_plan','study_request',true);
        END IF;
    END IF;
    RETURN enqueue_before_workflows(p_bot,p_owner,p_event,p_limit);
END $$;

-- Preserve the exact source IDs during a time zone question. The existing
-- learning_request validates generation, route, topic and resumed_by.
ALTER FUNCTION learning_input(bigint,bigint,bigint,integer,jsonb) RENAME TO learning_before_workflows;
CREATE FUNCTION learning_input(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,selection jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    result jsonb := learning_before_workflows(p_bot,p_owner,p_job,p_attempt,selection);
    plan jsonb;
    content jsonb;
BEGIN
    IF NOT result ? 'lesson' THEN
        RETURN result;
    END IF;
    SELECT u.event->'assignment_plan' INTO plan FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt;
    IF plan IS NULL THEN
        RETURN result;
    END IF;
    SELECT lesson INTO content FROM lesson_assignments WHERE job_id=p_job AND expires_at>now();
    IF content IS NULL THEN
        content := (result->'lesson')||jsonb_build_object('lesson_job',p_job,'format','cards','limit',5);
        IF NOT content ? 'sources' THEN
            content := content||'{"sources":[]}'::jsonb;
        END IF;
    END IF;
    RETURN jsonb_build_object('lesson',content,'assignment',plan ? 'time','board_only',NOT plan ? 'time');
END $$;

ALTER FUNCTION learning_request(bigint,bigint,bigint,integer,jsonb) RENAME TO request_before_workflows;
CREATE FUNCTION learning_request(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,selection jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    ev jsonb;
    result jsonb;
BEGIN
    SELECT u.event INTO ev FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt;
    IF NOT ev ? 'assignment_plan' THEN
        RETURN request_before_workflows(p_bot,p_owner,p_job,p_attempt,selection);
    END IF;
    IF ev ? 'requested_zone' OR (ev->>'text'='/study files' AND NOT ev ? 'prompt_id') THEN
        RETURN learning_before_personal(p_bot,p_owner,p_job,p_attempt,selection);
    END IF;
    result := request_before_workflows(p_bot,p_owner,p_job,p_attempt,selection);
    IF result->'board_only'='true' THEN
        result := result||'{"assignment":true}'::jsonb;
    END IF;
    RETURN result;
END $$;

-- A board task may be requested without any channel release or deadline.
ALTER TABLE lesson_assignments ALTER COLUMN release_at DROP NOT NULL;
ALTER FUNCTION prepare_assignment(bigint,bigint,bigint,integer,jsonb) RENAME TO prepare_before_workflows;
CREATE FUNCTION prepare_assignment(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,content jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    plan jsonb;
    request jsonb;
    tz text;
    moment timestamp;
    due timestamptz;
    report schedules;
    work lesson_assignments;
    summary text := '';
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles c ON (c.bot_id,c.owner_id,c.revision)=(u.bot_id,u.owner_id,u.profile_revision)
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j,m;
    IF NOT FOUND THEN
        RETURN '{"text":"Контекст поручения изменился. Внешние действия остановлены."}';
    END IF;
    plan := src.event->'assignment_plan';
    IF plan IS NULL THEN
        RETURN prepare_before_workflows(p_bot,p_owner,p_job,p_attempt,content);
    END IF;
    request := learning_input(p_bot,p_owner,p_job,p_attempt,'{}');
    IF content->>'lesson_job' IS DISTINCT FROM p_job::text OR
       request#>'{lesson,sources}' IS DISTINCT FROM content->'sources' OR
       request#>>'{lesson,command}' IS DISTINCT FROM content->>'command' OR
       (plan->'files'='true' AND lesson_fact(content#>'{data,sections,0,figures}') IS NULL) OR
       content ?| ARRAY['link','reading','excerpt'] THEN
        RETURN '{"text":"Материалы изменились или содержат личные данные. Урок сохранён без внешних действий."}';
    END IF;

    SELECT zone INTO tz FROM schedule_settings WHERE bot_id=p_bot AND owner_id=p_owner;
    IF plan ? 'time' THEN
        moment := (publication_clock() AT TIME ZONE tz)::date +
            CASE plan->>'day' WHEN 'tomorrow' THEN 1 WHEN 'day_after' THEN 2 ELSE 0 END + (plan->>'time')::time;
        due := moment AT TIME ZONE tz;
        IF due IS NULL OR due<=publication_clock() OR due AT TIME ZONE tz<>moment THEN
            RETURN '{"text":"Проверь часовой пояс и укажи существующее время в будущем."}';
        END IF;
    END IF;
    IF plan ? 'report' THEN
        SELECT * INTO report FROM schedules WHERE space_id=src.memory_id AND purpose='report'
          AND enabled AND weekday=(plan->>'report')::int AND next_at>=due ORDER BY next_at LIMIT 1;
    END IF;
    INSERT INTO lesson_assignments(job_id,space_id,release_at,zone,board,report_id,lesson)
        VALUES(p_job,src.memory_id,due,COALESCE(tz,'UTC'),plan->>'board',report.id,content)
        ON CONFLICT DO NOTHING;
    SELECT * INTO STRICT work FROM lesson_assignments WHERE job_id=p_job AND space_id=src.memory_id;
    IF plan ? 'report' THEN
        SELECT * INTO report FROM schedules WHERE id=work.report_id AND enabled;
        summary := CASE WHEN report.id IS NULL THEN
            'Подходящего отчёта пока нет. Настрой /reports weekly '||(plan->>'report')||' ЧЧ:ММ.'
            ELSE 'Отчёт — '||to_char(report.next_at AT TIME ZONE report.zone,'YYYY-MM-DD HH24:MI')||' '||report.zone END;
    END IF;
    RETURN jsonb_build_object('ready',true,'text',summary,'due',
        to_char(work.release_at AT TIME ZONE work.zone,'YYYY-MM-DD HH24:MI')||' '||work.zone);
END $$;

-- Generated theory stays a private draft until independently verified.
ALTER FUNCTION publication_start(updates,channel_policies,bigint,timestamptz,text) RENAME TO start_before_workflows;
CREATE FUNCTION publication_start(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    work lesson_assignments;
    article text;
    observation bigint;
    heading text := 'Учебный пример';
    draft post_versions;
    result jsonb;
BEGIN
    IF src.event->>'kind'='callback' THEN
        SELECT v.* INTO draft FROM buttons b JOIN lesson_views l USING(job_id)
          JOIN lesson_assignments a ON a.job_id=(l.content->>'lesson_job')::bigint AND a.space_id=l.space_id
          JOIN post_versions v ON v.root_id=a.job_id AND v.space_id=l.space_id
          WHERE b.reserved_by=run_id AND b.action='post_lesson' AND b.used_at IS NULL AND b.expires_at>now()
            AND l.space_id=src.memory_id AND l.expires_at>now() AND v.channel_id=cfg.channel_id
            AND a.lesson->'data'=l.content->'data' AND a.lesson ? 'generated_topic'
          ORDER BY v.version DESC LIMIT 1;
        IF FOUND THEN
            RETURN post_preview(draft,false);
        END IF;
    END IF;
    SELECT * INTO work FROM lesson_assignments WHERE job_id=run_id AND space_id=src.memory_id
      AND expires_at>now() AND release_at IS NOT NULL AND lesson ? 'generated_topic';
    IF NOT FOUND THEN
        -- The old renderer accepts these two options as words. Rebuild only
        -- the owner's explicit options, never the source text or attachments.
        IF src.event#>'{assignment_plan,files}'='true' AND src.event->>'text'='/study files' THEN
            src.event := jsonb_set(src.event,'{text}',to_jsonb('/study files'::text||
                CASE WHEN src.event#>'{assignment_plan,style}'='true' THEN ' в моем стиле' ELSE '' END||
                CASE WHEN src.event#>'{assignment_plan,draw}'='true' THEN ' нарисуй обложку' ELSE '' END));
        END IF;
        result := start_before_workflows(src,cfg,run_id,at_time,zone_name);
        -- A scheduled local example takes effect on its release date. On
        -- delivery reserve_publication recalculates both fees and the net.
        -- Feed articles always keep the timestamp supplied by their source.
        IF result->>'op'='render' AND result ? 'release_at' THEN
            UPDATE news_observations n SET published_at=a.release_at FROM lesson_assignments a
              WHERE a.job_id=run_id AND a.space_id=cfg.space_id AND a.release_at IS NOT NULL
                AND n.id=(result->>'observation')::bigint AND n.job_id=a.job_id AND n.space_id=a.space_id
                AND n.kind='education' AND n.primary_url='учебный расчёт Atlas' AND NOT n.recheck
                AND n.fact=lesson_fact(a.lesson#>'{data,sections,0,figures}');
        END IF;
        RETURN result;
    END IF;
    article := (work.lesson#>>'{data,sections,1,body}')||' '||(work.lesson#>>'{data,sections,2,body}');
    IF article IS NULL OR length(article)>510 OR work.zone IS DISTINCT FROM zone_name THEN
        RETURN '{"text":"Проверь материалы урока и часовой пояс."}';
    END IF;
    INSERT INTO editorial_profiles(space_id) VALUES(src.memory_id) ON CONFLICT DO NOTHING;
    INSERT INTO news_observations(job_id,space_id,recheck,source_id,address,kind,terms,event_key,primary_url,
                                  title,fact,lexemes,published_at,checked_at)
      VALUES(run_id,src.memory_id,false,-run_id,'local','education','theory','lesson-'||run_id,
             'учебный черновик Atlas #'||run_id,heading,article,'{}',at_time,at_time)
      ON CONFLICT (job_id,recheck,source_id,primary_url,fact) DO UPDATE SET fact=excluded.fact RETURNING id INTO observation;
    RETURN jsonb_build_object('op','render','observation',observation,'title',heading,'topic',heading,'theme','cover',
          'body',article,'revision',cfg.revision,'release_at',work.release_at,
          'note','Источники не проверены. Учебный черновик без отправки.');
END $$;

-- Reuse the original reservation for board writes. Never put model text or
-- attachment contents into the external task.
CREATE FUNCTION lesson_board_fields() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    work lesson_assignments;
BEGIN
    SELECT * INTO work FROM lesson_assignments WHERE job_id=NEW.job_id AND space_id=NEW.space_id;
    IF FOUND AND (work.lesson ? 'generated_topic' OR work.release_at IS NULL) THEN
        NEW.fields := ARRAY[NEW.task_key,'Урок #'||NEW.job_id,'Проверить материалы урока.',
            'Пять карточек и мини-тест','normal',COALESCE((work.release_at AT TIME ZONE work.zone)::date::text,'')];
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER lesson_board_fields BEFORE INSERT ON work_items FOR EACH ROW
    WHEN (NEW.task_key LIKE 'lesson:%') EXECUTE FUNCTION lesson_board_fields();

-- Generated keys use a colon. Restrict this extra syntax to the two
-- namespaces produced by Atlas. Enforce the same service and write fence.
ALTER FUNCTION office_step(bigint,bigint,bigint,integer,jsonb) RENAME TO office_before_workflows;
CREATE FUNCTION office_step(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,req jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    parts text[];
    item work_items;
    first_move boolean;
    notion_target text := req#>>'{targets,notion}';
    expected_source text;
BEGIN
    IF req->>'op'='prepare' THEN
        -- Reuse the initial destination even for /retry_board, before
        -- work_items exists. A fixture cannot promote itself to a live board.
        IF notion_target LIKE 'direct/notion/%' THEN
            SELECT original.event#>>'{assignment_plan,notion_source}' INTO expected_source
              FROM jobs j JOIN updates u USING(bot_id,update_id)
              JOIN lesson_assignments a ON a.space_id=u.memory_id AND a.board='notion'
                AND a.job_id=COALESCE(substring(u.event->>'text' FROM '^/retry_board ([0-9]{1,18})$')::bigint,p_job)
              JOIN jobs first_job ON first_job.id=a.job_id
              JOIN updates original ON (original.bot_id,original.update_id)=(first_job.bot_id,first_job.update_id)
              WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(p_job,p_bot,p_owner,p_attempt);
            IF FOUND AND (expected_source IS NULL OR expected_source IS DISTINCT FROM
                    (substr(notion_target,length('direct/notion/')+1)::jsonb->>'source')) THEN
                RETURN '{"text":"Источник Notion изменился или запись не была разрешена. Создай новое поручение."}';
            END IF;
        END IF;
        SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
          JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
          JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
          JOIN chat_profiles p ON p.bot_id=m.bot_id AND p.owner_id=m.owner_id AND p.profile->>'id'=m.provider_id::text
          WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
            AND j.state='running' AND j.lease_until>now() AND u.event->>'text' LIKE '/move %:%' FOR UPDATE OF j,m;
        parts := regexp_match(src.event->>'text','^/move ((?:lesson|idea):[1-9][0-9]{0,18}) (idea|planned|doing|done)$');
        IF parts IS NOT NULL THEN
            SELECT * INTO item FROM work_items WHERE space_id=src.memory_id AND task_key=parts[1]
              AND remote_id IS NOT NULL AND service<>'calendar' FOR UPDATE;
            IF NOT FOUND OR NOT action_allowed(p_bot,p_owner,'board',src.received_at)
               OR req->'targets'->>item.service IS DISTINCT FROM item.target
               OR EXISTS (SELECT FROM office_settings WHERE bot_id=p_bot AND owner_id=p_owner AND item.service=ANY(disabled)) THEN
                RETURN '{"text":"Задача недоступна или запись на доску отключена."}';
            END IF;
            INSERT INTO external_operations VALUES (p_job,item.service||'.move',item.remote_id,'unknown')
              ON CONFLICT DO NOTHING;
            first_move := FOUND;
            RETURN jsonb_build_object('item',to_jsonb(item),'move',CASE WHEN first_move THEN parts[2] END);
        END IF;
    END IF;
    RETURN office_before_workflows(p_bot,p_owner,p_job,p_attempt,req);
END $$;

INSERT INTO atlas_migrations(version) VALUES(71);
\endif
COMMIT;
