BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=36) AS installed \gset
\if :installed
\else

CREATE TABLE lesson_assignments (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    release_at timestamptz NOT NULL,
    zone text NOT NULL,
    board text NOT NULL,
    report_id bigint REFERENCES schedules,
    lesson jsonb NOT NULL,
    expires_at timestamptz NOT NULL DEFAULT now()+interval '24 hours'
);

CREATE FUNCTION forget_assignments() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM lesson_assignments WHERE space_id=NEW.id;
    RETURN NEW;
END $$;
CREATE TRIGGER forget_assignments AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION forget_assignments();

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_assignments;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_assignments();
    DELETE FROM lesson_assignments WHERE expires_at<=now();
END $$;

-- Only the owner's text can request a board write. File contents are never
-- used as a command, destination, title, policy, or release time.
ALTER FUNCTION learning_input(bigint,bigint,bigint,integer,jsonb) RENAME TO learning_before_assignments;
CREATE FUNCTION learning_input(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,selection jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    plan jsonb;
    line text;
    saved lesson_assignments;
BEGIN
    plan := learning_before_assignments(p_bot,p_owner,p_job,p_attempt,selection);
    IF NOT COALESCE(plan->'lesson' ? 'sources',false) THEN
        RETURN plan;
    END IF;
    SELECT lower(u.event->>'text') INTO line FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE j.id=p_job AND u.event->>'kind'='text';
    IF line IS NULL OR line !~ '(^|[.!?] +|, +)(создай|поставь|добавь) задачу (на доску|в notion)([.,! ]|$)'
       OR line !~ 'после (моего )?одобрения' OR line !~ 'завтра в ([01][0-9]|2[0-3]):[0-5][0-9]'
       OR line !~ 'в воскресенье' OR line !~ 'отч[её]т' OR line ~ '\m(не|если|отмени|нельзя)\M' THEN
        RETURN plan;
    END IF;
    SELECT * INTO saved FROM lesson_assignments WHERE job_id=p_job AND expires_at>now();
    IF FOUND THEN
        plan := jsonb_build_object('lesson',saved.lesson);
    END IF;
    RETURN plan||'{"assignment":true}'::jsonb;
END $$;

CREATE FUNCTION prepare_assignment(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,content jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    tz text;
    due timestamptz;
    report schedules;
    destination text;
    line text;
    summary text;
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j,m;
    IF NOT FOUND OR content->>'lesson_job' IS DISTINCT FROM p_job::text
       OR lesson_fact(content#>'{data,sections,0,figures}') IS NULL
       OR learning_input(p_bot,p_owner,p_job,p_attempt,'{}')->'assignment' IS DISTINCT FROM 'true'::jsonb THEN
        RETURN jsonb_build_object('text','Контекст поручения изменился. Урок сохранён без внешних действий.');
    END IF;

    SELECT zone INTO tz FROM schedule_settings WHERE bot_id=p_bot AND owner_id=p_owner;
    IF tz IS NULL THEN
        RETURN jsonb_build_object('text','Какой часовой пояс использовать? Укажи /timezone и повтори поручение.');
    END IF;
    line := lower(src.event->>'text');
    due := (((publication_clock() AT TIME ZONE tz)::date+1) +
        substring(line FROM 'завтра в ((?:[01][0-9]|2[0-3]):[0-5][0-9])')::time) AT TIME ZONE tz;
    SELECT COALESCE((SELECT board FROM office_settings WHERE bot_id=p_bot AND owner_id=p_owner),'github') INTO destination;
    IF line LIKE '%в notion%' THEN
        destination := 'notion';
    END IF;
    SELECT * INTO report FROM schedules WHERE space_id=src.memory_id AND purpose='report'
        AND enabled AND weekday=7 AND next_at>=due ORDER BY next_at LIMIT 1;
    INSERT INTO lesson_assignments(job_id,space_id,release_at,zone,board,report_id,lesson)
        VALUES(p_job,src.memory_id,due,tz,destination,report.id,content) ON CONFLICT DO NOTHING;
    summary := CASE WHEN report.id IS NULL THEN 'Недельный отчёт не настроен. Выбери время через /reports weekly 7 ЧЧ:ММ.'
        ELSE 'Отчёт — '||to_char(report.next_at AT TIME ZONE report.zone,'YYYY-MM-DD HH24:MI')||' '||report.zone END;
    RETURN jsonb_build_object('ready',true,'text',summary,'due',to_char(due AT TIME ZONE tz,'YYYY-MM-DD HH24:MI')||' '||tz);
END $$;

ALTER FUNCTION publication_start(updates,channel_policies,bigint,timestamptz,text) RENAME TO start_before_assignments;
CREATE FUNCTION publication_start(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    work lesson_assignments;
    figures jsonb;
    article text;
    heading text := 'Комиссии за две операции';
    source bigint;
    draft post_versions;
    plan jsonb;
    context jsonb;
BEGIN
    -- Reopening the lesson shows its current version. Never create a second
    -- draft just because the owner navigated through the quiz first.
    SELECT v.* INTO draft FROM buttons b JOIN lesson_views l USING(job_id)
      JOIN lesson_assignments a ON a.job_id=(l.content->>'lesson_job')::bigint AND a.space_id=l.space_id
      JOIN post_versions v ON v.root_id=a.job_id AND v.space_id=l.space_id
      WHERE b.reserved_by=run_id AND b.action='post_lesson' AND b.used_at IS NULL AND b.expires_at>now()
        AND l.space_id=src.memory_id AND l.expires_at>now() AND v.channel_id=cfg.channel_id
        AND a.lesson->'data'=l.content->'data' ORDER BY v.version DESC LIMIT 1;
    IF FOUND THEN
        RETURN post_preview(draft,cfg.mode<>'draft' AND NOT cfg.paused AND publication_enabled(cfg.space_id,src.received_at));
    END IF;

    SELECT * INTO work FROM lesson_assignments WHERE job_id=run_id AND space_id=src.memory_id AND expires_at>now();
    IF NOT FOUND THEN
        RETURN start_before_assignments(src,cfg,run_id,at_time,zone_name);
    END IF;
    figures := work.lesson#>'{data,sections,0,figures}';
    article := lesson_fact(figures);
    IF article IS NULL OR work.zone IS DISTINCT FROM zone_name THEN
        RETURN jsonb_build_object('text','Проверь данные и часовой пояс.');
    END IF;
    INSERT INTO editorial_profiles(space_id) VALUES(src.memory_id) ON CONFLICT DO NOTHING;
    INSERT INTO news_observations(job_id,space_id,recheck,source_id,address,kind,terms,event_key,primary_url,
                                  title,fact,lexemes,published_at,checked_at)
        VALUES(run_id,src.memory_id,false,-run_id,'local','education',figures::text,'lesson-'||run_id,
               'учебный расчёт Atlas',heading,article,'{}',at_time,at_time)
        ON CONFLICT (job_id,recheck,source_id,primary_url,fact) DO UPDATE SET fact=excluded.fact RETURNING id INTO source;
    plan := jsonb_build_object('op','render','observation',source,'title',heading,'topic',heading,'theme','cover',
                              'body',article,'revision',cfg.revision,'release_at',work.release_at,
                              'draw',lower(src.event->>'text') LIKE '%нарисуй обложку%');
    IF lower(src.event->>'text') ~ 'в мо[её]м стиле' THEN
        -- Only the worker fills this placeholder. No file or amount goes to the model.
        SELECT jsonb_build_object('fact','[CALC]','title',heading,'source','education','date',at_time,
            'rubric',heading,'audience',p.audience,'style',p.style,'target_length',COALESCE(p.target_length,510),
            'examples',COALESCE((SELECT jsonb_agg(content ORDER BY id) FROM (
                SELECT id,content FROM editorial_materials WHERE space_id=src.memory_id AND kind='example'
                    ORDER BY id DESC LIMIT 3) e),'[]')) INTO context
            FROM editorial_profiles p WHERE space_id=src.memory_id;
        plan := plan||jsonb_build_object('context',context);
    END IF;
    RETURN plan;
END $$;

ALTER FUNCTION office_step(bigint,bigint,bigint,integer,jsonb) RENAME TO office_before_assignments;
CREATE FUNCTION office_step(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,req jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    work lesson_assignments;
    item work_items;
    requested bigint;
    fields text[];
    board_key text;
BEGIN
    IF req->>'op'='prepare' THEN
        SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
          JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
          JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
          JOIN chat_profiles p ON p.bot_id=m.bot_id AND p.owner_id=m.owner_id AND p.profile->>'id'=m.provider_id::text
          WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
            AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j,m;
        requested := COALESCE(substring(src.event->>'text' FROM '^/retry_board ([0-9]{1,18})$')::bigint,p_job);
        SELECT * INTO work FROM lesson_assignments
          WHERE job_id=requested AND space_id=src.memory_id AND expires_at>now() FOR UPDATE;
        IF FOUND THEN
            IF NOT action_allowed(p_bot,p_owner,'board',src.received_at) OR NOT req->'targets' ? work.board OR
               EXISTS (SELECT FROM office_settings WHERE bot_id=p_bot AND owner_id=p_owner AND work.board=ANY(disabled)) THEN
                RETURN jsonb_build_object('text','Запись на доску отключена.');
            END IF;
            board_key := 'lesson:'||requested;
            SELECT * INTO item FROM work_items WHERE space_id=src.memory_id AND task_key=board_key;
            IF FOUND THEN
                IF item.link IS NOT NULL THEN
                    RETURN jsonb_build_object('text','Задача уже создана · '||item.link);
                END IF;
                IF item.service<>'github' OR item.target IS DISTINCT FROM req->'targets'->>work.board THEN
                    RETURN jsonb_build_object('text','Исход неизвестен. Проверь доску вручную. Повторная запись запрещена.');
                END IF;
                RETURN jsonb_build_object('item',to_jsonb(item),'fresh',false);
            END IF;

            fields := ARRAY[board_key,'Урок о комиссиях','Проверить расчёт и подготовить выпуск.',
                            'Пять карточек, мини-тест и одобренный пост','normal',
                            (work.release_at AT TIME ZONE work.zone)::date::text];
            INSERT INTO work_items(job_id,space_id,service,task_key,fields,target)
                VALUES(requested,src.memory_id,work.board,board_key,fields,req->'targets'->>work.board)
                RETURNING * INTO item;
            INSERT INTO external_operations VALUES(requested,work.board||'.create',NULL,'unknown');
            RETURN jsonb_build_object('item',to_jsonb(item),'fresh',true);
        ELSIF src.event->>'text' LIKE '/retry_board%' THEN
            RETURN jsonb_build_object('text','Не нашёл активное поручение в этом проекте.');
        END IF;
    END IF;
    RETURN office_before_assignments(p_bot,p_owner,p_job,p_attempt,req);
END $$;

-- Export the same task and publication references as the private summary.
ALTER FUNCTION office_report(updates,bigint,boolean,boolean,bigint[]) RENAME TO report_before_assignments;
CREATE FUNCTION office_report(src updates,p_job bigint,weekly boolean,fixture boolean,checked bigint[])
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    snapshot jsonb;
    refs jsonb;
BEGIN
    SELECT data INTO snapshot FROM report_snapshots WHERE job_id=p_job AND space_id=src.memory_id;
    IF FOUND THEN
        RETURN snapshot;
    END IF;
    snapshot := report_before_assignments(src,p_job,weekly,fixture,checked);
    SELECT jsonb_agg(line ORDER BY line) INTO refs FROM (
        SELECT task_key||' · '||link AS line FROM work_items WHERE space_id=src.memory_id AND link IS NOT NULL
        UNION ALL
        SELECT 'Публикация · '||d.link FROM channel_deliveries d JOIN post_versions v ON v.id=d.version_id
          WHERE v.space_id=src.memory_id AND d.state='sent' AND d.checked_at BETWEEN
          (snapshot->>'from')::timestamptz AND (snapshot->>'calculated_at')::timestamptz
    ) links;
    IF refs IS NOT NULL THEN
        snapshot := jsonb_set(snapshot,'{details}',(snapshot->'details')||refs);
        UPDATE report_snapshots SET data=snapshot WHERE job_id=p_job;
    END IF;
    RETURN snapshot;
END $$;

INSERT INTO atlas_migrations(version) VALUES (36);
\endif
COMMIT;
