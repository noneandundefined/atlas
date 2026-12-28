BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=46) AS installed \gset
\if :installed
\else

ALTER FUNCTION chat_action(text) RENAME TO chat_before_revisions;
CREATE FUNCTION chat_action(input text) RETURNS text LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
    line text := lower(rtrim(btrim(input),'.!?'));
BEGIN
    IF line IN ('сократи пост','сделай пост короче','сократи черновик') THEN
        RETURN '/post shorten';
    ELSIF line IN ('короче','сделай урок короче','сократи урок') THEN
        RETURN '/study revise short';
    ELSIF line IN ('для новичка','объясни для новичка','объясни проще') THEN
        RETURN '/study revise simple';
    ELSIF line IN ('замени третий пример','замени пример в третьей карточке','измени пример в третьей карточке') THEN
        RETURN '/study revise example';
    END IF;
    RETURN chat_before_revisions(input);
END $$;

ALTER FUNCTION version_request(post_versions,channel_policies,text,timestamptz) RENAME TO version_before_revisions;
CREATE FUNCTION version_request(v post_versions,cfg channel_policies,args text,at_time timestamptz)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    n news_observations;
    excerpt text;
BEGIN
    IF args='shorten' THEN
        SELECT * INTO STRICT n FROM news_observations WHERE id=v.observation_id AND space_id=v.space_id;
        SELECT sentence INTO excerpt FROM regexp_split_to_table(n.fact,'(?<=[.!?]) +') sentence
          WHERE strpos(v.body,sentence)>0 AND length(sentence)<length(v.body) AND supported_text(sentence,n)
          LIMIT 1;
        IF excerpt IS NULL THEN
            RETURN '{"text":"Не могу сократить без потери факта. Сохранил версию. Можно задать текст через /post edit."}';
        END IF;
        args := 'edit '||excerpt;
    END IF;
    RETURN version_before_revisions(v,cfg,args,at_time);
END $$;

-- The optional closing line is explicitly an interpretation. A new claim in
-- either the lead or the closing line still sends the draft to manual review.
ALTER FUNCTION supported_text(text,news_observations) RENAME TO supported_before_revisions;
CREATE FUNCTION supported_text(article text,n news_observations) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT supported_before_revisions(article,n) OR
      (n.kind IN ('api','rss','search') AND split_part(article,E'\n',-1) IN (
        'Мой вывод — сначала сверить условия с первоисточником.',
        'Я бы отделил сам факт от ожиданий рынка.',
        'Мне интересно, что покажут следующие данные.') AND
       supported_before_revisions(left(article,length(article)-1-length(split_part(article,E'\n',-1))),n))
$$;

ALTER FUNCTION learning_request(bigint,bigint,bigint,integer,jsonb) RENAME TO learning_before_revisions;
CREATE FUNCTION learning_request(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,selection jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    v jsonb;
    operation text;
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now();
    IF src.event->>'kind' IS DISTINCT FROM 'text' OR COALESCE(src.event->>'text','') !~ '^/study revise (short|simple|example)$' THEN
        RETURN learning_before_revisions(p_bot,p_owner,p_job,p_attempt,selection);
    END IF;
    operation := split_part(src.event->>'text',' ',3);
    SELECT l.content INTO v FROM lesson_views l JOIN memory_spaces m ON m.id=l.space_id
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      WHERE l.space_id=src.memory_id AND l.expires_at>now() AND m.generation=src.memory_generation
        AND (m.bot_id,m.owner_id,m.topic_id)=(p_bot,p_owner,src.topic_id)
        AND NOT EXISTS (SELECT FROM module_decisions WHERE bot_id=p_bot AND owner_id=p_owner
                          AND module='education' AND NOT enabled);
    IF NOT FOUND OR v ?| ARRAY['reading','excerpt'] THEN
        RETURN '{"text":"Открой урок через /study. Для урока по файлу используй кнопки под материалом."}';
    END IF;
    v := (v-'answer')||'{"page":0,"format":"cards"}'::jsonb;
    IF operation='short' THEN
        v := v||'{"brief":true}'::jsonb;
    ELSIF operation='simple' THEN
        v := v||'{"level":"beginner","simple":true}'::jsonb;
    END IF;
    IF v ? 'generated_topic' THEN
        IF v->'model_id' IS DISTINCT FROM active_task_profiles(src)#>'{lessons,id}' THEN
            RETURN '{"text":"Профиль уроков изменился. Для новой модели задай тему заново."}';
        END IF;
        v := (v-'data')||jsonb_build_object('revision_request',operation,'previous_sections',v#>'{data,sections}');
    ELSIF operation='example' THEN
        IF v ? 'sources' THEN
            RETURN '{"text":"Пример связан с исходными файлами. Пришли обновлённые данные для пересчёта."}';
        END IF;
        v := (v-'data')||jsonb_build_object('command',CASE WHEN v->>'command' LIKE '%2500 | 2670%'
            THEN '/study комиссии | 10000 | 10200 | 0,1' ELSE '/study комиссии | 2500 | 2670 | 0,2' END);
    END IF;
    RETURN jsonb_build_object('lesson',v);
END $$;

ALTER FUNCTION lesson_menu(jsonb) RENAME TO menu_before_revisions;
CREATE FUNCTION lesson_menu(v jsonb) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT menu_before_content(CASE WHEN v ? 'generated_topic' THEN v-'goal' ELSE v END)
$$;

-- A conceptual lesson is private until its owner selects the exact lesson.
-- Its channel draft always requires manual review, even in auto mode.
ALTER FUNCTION publication_start(updates,channel_policies,bigint,timestamptz,text) RENAME TO start_before_revisions;
CREATE FUNCTION publication_start(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    lesson lesson_views;
    article text;
    source bigint;
    heading text := 'Учебный пример';
BEGIN
    SELECT l.* INTO lesson FROM lesson_views l JOIN buttons b USING(job_id)
      JOIN topics t ON t.current_menu=b.job_id AND (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
      WHERE l.space_id=src.memory_id AND l.expires_at>now() AND b.token::text=src.event->>'button'
        AND b.reserved_by=run_id AND b.action='post_lesson' AND b.used_at IS NULL AND b.expires_at>now()
        AND l.content ? 'generated_topic' AND NOT l.content ?| ARRAY['excerpt','link','reading','sources']
        AND l.content->>'language'='ru';
    IF NOT FOUND THEN
        RETURN start_before_revisions(src,cfg,run_id,at_time,zone_name);
    END IF;
    IF EXISTS (SELECT FROM module_decisions WHERE bot_id=src.bot_id AND owner_id=src.owner_id
                  AND module='education' AND NOT enabled) THEN
        RETURN '{"text":"Уроки отключены. Проверь /modules."}';
    END IF;
    article := (lesson.content#>>'{data,sections,1,body}')||' '||(lesson.content#>>'{data,sections,2,body}');
    IF article IS NULL OR length(article)>510 THEN
        RETURN '{"text":"Сначала сократи урок. Два раздела для черновика должны занимать до 510 знаков."}';
    END IF;
    INSERT INTO editorial_profiles(space_id) VALUES(src.memory_id) ON CONFLICT DO NOTHING;
    INSERT INTO news_observations(job_id,space_id,recheck,source_id,address,kind,terms,event_key,primary_url,
                                  title,fact,lexemes,published_at,checked_at)
      VALUES(run_id,src.memory_id,false,-run_id,'local','education','theory','lesson-'||lesson.job_id,
             'учебный черновик Atlas #'||lesson.job_id,heading,article,'{}',at_time,at_time)
      ON CONFLICT (job_id,recheck,source_id,primary_url,fact) DO UPDATE SET fact=excluded.fact RETURNING id INTO source;
    RETURN jsonb_build_object('op','render','observation',source,'title',heading,'topic',heading,'theme','cover',
          'body',article,'revision',cfg.revision,'note','Источники не проверены. Учебный черновик без отправки.');
END $$;

INSERT INTO atlas_migrations(version) VALUES (46);
\endif
COMMIT;
