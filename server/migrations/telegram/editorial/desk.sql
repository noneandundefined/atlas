-- These shortcuts are private requests for a draft. They never change the
-- schedule, perform a write, or interpret a forwarded message as a command.
CREATE FUNCTION desk_shortcut() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    line text := owner_lower(rtrim(btrim(NEW.event->>'text'),'.!?'));
    parts text[];
    command text;
BEGIN
    IF line IN ('что выложить сегодня','что сегодня выложить в канал','подбери пост для канала',
                'подбери пост на сегодня','выбери тему и напиши пост','что опубликовать сегодня') THEN
        command := '/post radar';
    ELSIF line IN ('редакция канала','открой редакцию','как работает редакция') THEN
        command := '/channel desk';
    ELSIF line IN ('напиши авторский пост','напиши авторскую колонку','придумай авторский пост для канала') THEN
        command := '/post author';
    ELSIF line IN ('покажи результаты опросов','как проголосовали читатели') THEN
        command := '/post results';
    ELSIF line IN ('что хотят читатели','что интересует читателей','что спрашивают читатели') THEN
        command := '/channel audience';
    ELSE
        parts := regexp_match(line,'^(?:создай|сделай|составь|подготовь|предложи) (опрос|викторину|активность)(?: (?:для |в )?(?:тг |телеграм )?канал[а]?)?(?: (?:про|о|об|по|на тему) (.{1,80}))?$');
        IF parts IS NOT NULL THEN
            command := '/post '||CASE parts[1] WHEN 'викторину' THEN 'quiz' WHEN 'опрос' THEN 'poll' ELSE 'activity' END
                ||COALESCE(' '||parts[2],'');
        END IF;
    END IF;
    IF command IS NOT NULL THEN
        NEW.event := NEW.event||jsonb_build_object('kind','text','text',command);
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER zz_desk_shortcut BEFORE INSERT ON updates FOR EACH ROW
    WHEN (NEW.update_id>0 AND NEW.event->>'kind'='assistant' AND NEW.memory_id IS NOT NULL
          AND NOT NEW.event ?| ARRAY['file_id','reply_to','prompt_id','forward_origin'])
    EXECUTE FUNCTION desk_shortcut();

CREATE FUNCTION desk_key(scope bigint,label text,operation text,version_id bigint DEFAULT NULL)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('text',label,'action','post_desk','selection',
        jsonb_strip_nulls(jsonb_build_object('op',operation,'binding',bound_by,'version',version_id)))
      FROM channel_bindings WHERE space_id=scope AND channel_id IS NOT NULL
$$;

ALTER FUNCTION channel_page(bigint,text) RENAME TO page_before_desk;
CREATE FUNCTION channel_page(scope bigint,body text) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    page jsonb := page_before_desk(scope,body);
    entry jsonb := desk_key(scope,'📰 Редакция','desk');
BEGIN
    IF entry IS NOT NULL THEN
        page := jsonb_insert(page,'{buttons,0}',entry);
    END IF;
    RETURN page;
END $$;

CREATE FUNCTION desk_overview(cfg channel_policies) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    suggestion record;
    topics text;
    results text;
    sources integer := jsonb_array_length(news_feeds(cfg.space_id,cfg));
    monitoring boolean := EXISTS (SELECT FROM market_news_watch WHERE space_id=cfg.space_id AND enabled);
    publish_time text;
BEGIN
    SELECT * INTO suggestion FROM ranked_voices(cfg.space_id) LIMIT 1;
    SELECT string_agg(topic,' · ') INTO topics FROM (SELECT * FROM audience_topics(cfg.space_id) LIMIT 3) top;
    SELECT string_agg(format('%s — %s проб, %s понравилось или вышло, %s отклонено%s',label,uses,likes,skips,
           CASE WHEN attention IS NOT NULL THEN ', реакций '||attention ELSE '' END),E'\n')
        INTO results FROM ranked_voices(cfg.space_id) WHERE uses>0;
    SELECT to_char(local_time,'HH24:MI')||' '||zone INTO publish_time FROM schedules WHERE id=cfg.schedule_id AND enabled;
    RETURN jsonb_build_object('text',format(E'📰 **Редакция канала**\n%s · лент %s · мониторинг новостей %s\n\n'
        'Запросы читателей — %s\n\n**Следующая подача · %s**\n%s\n\n%s\n\n'
        'Ежедневный подбор — /channel time 09:00. Пауза — /channel pause.\n'
        'Для поиска в интернете напиши «Присылай важные новости рынка». Проверка каждые полчаса с расходом модели.\n'
        'Авторские колонки в дни без новостей — %s. /channel author on или /channel author off. Нужна модель «Посты».\n'
        'Посмотреть интересы — /channel audience. Итоги голосований — /post results.',
        CASE WHEN cfg.paused THEN 'Пауза' ELSE COALESCE(publish_time,'Без расписания') END,
        sources,CASE WHEN monitoring THEN 'включён' ELSE 'выключен' END,
        COALESCE(topics,'пока мало данных'),suggestion.label,suggestion.direction,
        COALESCE(E'**Последние пробы**\n'||results,'Первые результаты появятся после подготовки постов.'),
        CASE WHEN EXISTS (SELECT FROM channel_bindings WHERE space_id=cfg.space_id AND author_since IS NOT NULL)
            THEN 'разрешены' ELSE 'выключены' END),
        'buttons',jsonb_build_array(desk_key(cfg.space_id,'🔎 Что выложить сегодня','radar'),
            desk_key(cfg.space_id,'✍️ Авторская колонка','author'),
            desk_key(cfg.space_id,'📊 Опрос','poll'),desk_key(cfg.space_id,'🧠 Викторина','quiz'),
            channel_key('⬅️ Назад','status')));
END $$;

-- Existing monitors keep their own opt-ins. This step only reads completed,
-- still valid observations in this binding and cannot reach an account.
-- These suggestions are private. They are never public payloads.
CREATE FUNCTION desk_backup(cfg channel_policies,src updates,run_id bigint,at_time timestamptz,zone_name text,reason text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    selected bigint;
    article text;
    contract text;
    direction text;
    stamp text;
    result jsonb;
    binding bigint;
BEGIN
    SELECT bound_by INTO binding FROM channel_bindings
      WHERE space_id=cfg.space_id AND channel_id=cfg.channel_id AND bound_by<run_id;
    IF NOT FOUND OR cfg.paused OR cfg.mode='auto' THEN
        RETURN jsonb_build_object('text',reason);
    END IF;

    SELECT j.id,u.event->>'text' INTO selected,article
      FROM jobs j JOIN updates u USING(bot_id,update_id) JOIN market_news_watch w ON w.space_id=u.memory_id
      WHERE (u.memory_id,u.memory_generation,u.profile_revision)=(src.memory_id,src.memory_generation,src.profile_revision)
        AND u.event->>'kind'='market_news_scan' AND u.event ? 'scan_job' AND u.update_id<0 AND j.state='succeeded'
        AND w.enabled AND (u.event->>'web_checked')::timestamptz>=w.enabled_since
        AND (u.event->>'web_checked')::timestamptz BETWEEN now()-interval '6 hours' AND now()
        AND jsonb_array_length(u.event->'web_sources')>=3 AND telegram_units(u.event->>'text') BETWEEN 40 AND 3300
        AND j.id>binding AND NOT EXISTS (SELECT FROM updates x WHERE x.memory_id=cfg.space_id
            AND x.event->>'desk_pick'=j.id::text AND x.update_id<>src.update_id)
      ORDER BY audience_match(cfg.space_id,u.event->>'text') DESC,j.id DESC LIMIT 1;

    IF FOUND THEN
        article := format(E'**Как понять, что новость действительно меняет картину?**\n\n%s\n\n'
            'Я бы записал, какое последствие жду от этого события, и вернулся к записи после следующей публикации. Что проверили бы вы?',
            regexp_replace(article,E'^🔔 [*]+Важное на рынке[*]+\\s*',''));
    ELSE
        SELECT r.job_id,r.snapshot#>>'{instrument,contract}',r.decision#>>'{levels,side}',
               to_char(to_timestamp((r.period_end_ms+1)::numeric/1000) AT TIME ZONE 'UTC','DD.MM HH24:MI')
          INTO selected,contract,direction,stamp FROM market_runs r
          JOIN jobs j ON j.id=r.job_id JOIN updates u USING(bot_id,update_id)
          JOIN wallet_notifications w ON w.space_id=r.space_id AND w.enabled AND NOT w.muted_by_owner
          JOIN walt_settings s ON s.space_id=w.space_id AND s.mode IN ('readonly','confirm')
          WHERE r.space_id=cfg.space_id AND r.job_id>binding AND r.mode='signal' AND r.shown AND r.source_job=r.job_id
            AND (u.memory_id,u.memory_generation,u.profile_revision)=(src.memory_id,src.memory_generation,src.profile_revision)
            AND r.valid_until>clock_timestamp() AND r.decision->>'status'='candidate' AND j.state='succeeded'
            AND r.snapshot#>>'{instrument,venue}'='Wallet MCP · Walt' AND r.snapshot->>'reason'='ready'
            AND r.snapshot#>>'{instrument,price_type}'='mark' AND r.snapshot#>>'{instrument,contract}' ~ '^[A-Z0-9]{1,15}-USDC$'
            AND r.decision#>>'{levels,side}' IN ('long','short') AND r.period_end_ms IS NOT NULL
            AND to_timestamp((r.period_end_ms+1)::numeric/1000) BETWEEN now()-interval '1 hour' AND now()
            AND r.snapshot#>>'{instrument,mode}'=CASE WHEN current_setting('atlas.live_channel',true)='on'
                THEN 'direct' ELSE 'fixture' END
            AND NOT EXISTS (SELECT FROM updates x WHERE x.memory_id=cfg.space_id
                AND x.event->>'desk_pick'=r.job_id::text AND x.update_id<>src.update_id)
          ORDER BY r.job_id DESC LIMIT 1;
        IF FOUND THEN
            article := format(E'%s**%s · что делать с сигналом, если цена уже ушла?**\n\n'
                'На закрытии в %s UTC фильтр отметил сценарий на %s. Это снимок на момент закрытия свечи.\n\n'
                '> Я бы сначала проверил, при каком движении идея перестаёт работать.\n\n'
                'Если точка отмены осталась прежней, как изменился риск при новой цене?\n\nИсточник — Wallet MCP, цена маркировки.',
                CASE WHEN current_setting('atlas.live_channel',true)='on' THEN '' ELSE E'Демо · Синтетические данные\n' END,
                contract,stamp,CASE direction WHEN 'long' THEN 'рост' ELSE 'снижение' END);
        END IF;
    END IF;

    IF selected IS NOT NULL THEN
        UPDATE updates SET event=event||jsonb_build_object('desk_pick',selected),memory_data=true
          WHERE bot_id=src.bot_id AND update_id=src.update_id;
        RETURN jsonb_build_object('text',reason||E'\n\n📝 Личный набросок · перед публикацией нужна новая проверка\n\n'||article);
    END IF;

    IF EXISTS (SELECT FROM channel_bindings WHERE space_id=cfg.space_id AND author_since<run_id)
       AND active_task_profiles(src) ? 'posts' AND NOT EXISTS (
           SELECT FROM updates x JOIN jobs j USING(bot_id,update_id)
             WHERE x.memory_id=cfg.space_id AND x.event ? 'desk_topic' AND j.id>binding
               AND j.id>=COALESCE((SELECT max(v.id) FROM post_versions v
                   WHERE v.space_id=cfg.space_id AND v.channel_id=cfg.channel_id AND v.send_format='poll'),0)) THEN
        RETURN column_request(cfg,src,run_id,reason);
    END IF;
    result := create_channel_activity(cfg,src,run_id,at_time,zone_name);
    RETURN jsonb_set(result,'{text}',to_jsonb(reason||E'\n\nВместо новости предлагаю вопрос читателям.\n\n'||(result->>'text')));
END $$;

CREATE FUNCTION desk_options(scope bigint,n news_observations,goal integer,previous bigint DEFAULT NULL)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    WITH profile AS (
        SELECT CASE WHEN channel_style_profile(scope)->>'heading'='market'
                    THEN E'**Важное на рынке**\n\n' ELSE '' END AS prefix
    ), choices AS (
        SELECT r.ordinality AS rank,r.voice,p.prefix||s.body AS body
        FROM ranked_voices(scope) WITH ORDINALITY r JOIN editorial_stories(n) s USING(voice)
          CROSS JOIN profile p
        WHERE NOT EXISTS (SELECT FROM post_versions v WHERE v.root_id=previous AND v.body=p.prefix||s.body)
    )
    SELECT jsonb_agg(jsonb_build_object('voice',voice,'body',body) ORDER BY rank)
      FROM choices WHERE length(body)<=COALESCE(goal,510) AND telegram_units(body||n.primary_url)<=750
$$;

-- Prefer a non-conflicting alternative to a popular but disputed story.
-- Deduplication is across editions of the same destination, including rejects.
CREATE FUNCTION desk_story(cfg channel_policies,run_id bigint,rubric text)
RETURNS news_observations LANGUAGE sql STABLE AS $$
    SELECT n.* FROM news_observations n
      WHERE n.job_id=run_id AND NOT n.recheck AND n.kind IN ('api','rss','search') AND n.space_id=cfg.space_id
        AND NOT news_conflict(n,run_id)
        AND NOT EXISTS (SELECT FROM post_versions v JOIN news_observations old ON old.id=v.observation_id
            WHERE v.channel_id=cfg.channel_id AND v.note IS NULL
              AND v.created_at>=n.checked_at-make_interval(days=>cfg.history_days) AND news_similar(n,old))
        AND NOT EXISTS (SELECT FROM channel_examples e WHERE e.space_id=cfg.space_id AND e.expires_at>now()
            AND e.published_at>=n.checked_at-make_interval(days=>cfg.history_days)
            AND (strpos(e.body,n.primary_url)>0 OR (length(n.fact)>=30 AND strpos(e.body,n.fact)>0)))
      ORDER BY audience_match(cfg.space_id,n.title||' '||n.fact) DESC,
        ts_rank(to_tsvector('russian',n.title||' '||n.fact),plainto_tsquery('russian',rubric)) DESC,
        n.published_at DESC,n.id LIMIT 1
$$;

ALTER FUNCTION prepare_edition(channel_policies,editorial_profiles,bigint,date,jsonb) RENAME TO prepare_before_desk;
CREATE FUNCTION prepare_edition(cfg channel_policies,profile editorial_profiles,run_id bigint,
        local_day date,failed jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    n news_observations;
    rubric text := profile.rubrics[extract(isodow FROM local_day)::integer];
    options jsonb;
    plan jsonb;
    stamp timestamptz := publication_clock();
    zone_name text;
    is_radar boolean;
    reason text;
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN channel_bindings c ON c.space_id=u.memory_id AND c.channel_id=cfg.channel_id AND c.bound_by<j.id
      WHERE j.id=run_id AND u.memory_id=cfg.space_id;
    IF NOT FOUND THEN
        RETURN prepare_before_desk(cfg,profile,run_id,local_day,failed);
    END IF;
    is_radar := src.event->>'kind'='edition' OR src.event->>'text'='/post radar' OR EXISTS (
        SELECT FROM buttons WHERE reserved_by=run_id AND action='post_desk' AND selection->>'op'='radar');
    n := desk_story(cfg,run_id,rubric);
    IF n.id IS NULL OR jsonb_array_length(failed)>0 THEN
        IF is_radar AND cfg.mode<>'auto' THEN
            SELECT zone INTO zone_name FROM schedule_settings WHERE (bot_id,owner_id)=(src.bot_id,src.owner_id);
            reason := CASE WHEN jsonb_array_length(failed)>0 THEN 'Не все ленты ответили. Новость отложил.'
                WHEN EXISTS (SELECT FROM news_observations a WHERE a.job_id=run_id AND news_conflict(a,run_id))
                    THEN 'Источники расходятся. Новость отложил.'
                ELSE 'Свежих неповторяющихся новостей в лентах нет.' END;
            RETURN desk_backup(cfg,src,run_id,stamp,COALESCE(zone_name,'UTC'),reason);
        END IF;
        IF n.id IS NULL AND NOT EXISTS (SELECT FROM news_observations a WHERE a.job_id=run_id AND news_conflict(a,run_id))
           AND jsonb_array_length(failed)=0 THEN
            RETURN '{"text":"Выпуск пропущен. Нет новых событий за сутки или все события уже использованы."}';
        END IF;
        RETURN prepare_before_desk(cfg,profile,run_id,local_day,failed);
    END IF;

    options := desk_options(cfg.space_id,n,profile.target_length);
    plan := jsonb_build_object('op','render','observation',n.id,'title',n.title,'topic',rubric,
        'revision',cfg.revision,'body',COALESCE(options#>>'{0,body}',n.fact),'theme',
        CASE WHEN channel_style_profile(cfg.space_id)->>'cover' IN ('illustration','chart') THEN 'illustration' ELSE 'cover' END);
    -- Scheduled issues stay local and incur no model call. For a requested
    -- edition the posts specialist can pick an alternative and suggest a
    -- fresh, private follow-up. No free-form output enters the sealed caption.
    IF src.event->>'kind'='text' AND options IS NOT NULL AND src.task_profiles ? 'posts' THEN
        plan := plan||jsonb_build_object('context',jsonb_build_object('choices',
            (SELECT jsonb_agg(item ORDER BY ord) FROM jsonb_array_elements(options) WITH ORDINALITY AS t(item,ord) WHERE ord<=3),
            'rubric',rubric,'audience',profile.audience,'style',profile.style));
    END IF;
    RETURN plan;
END $$;

-- The first preview is built before version_root is assigned to a dialogue.
-- Match the immutable source and body so a later edit isn't credited to it.
CREATE FUNCTION desk_trial(v post_versions) RETURNS editorial_trials LANGUAGE sql STABLE AS $$
    SELECT t.* FROM editorial_trials t
      JOIN channel_bindings c ON c.space_id=t.space_id AND c.bound_by=t.binding AND c.channel_id=v.channel_id
      JOIN news_observations n ON n.id=v.observation_id AND n.space_id=t.space_id
      LEFT JOIN dialogue_posts d ON d.job_id=t.job_id
      LEFT JOIN post_versions initial ON initial.id=t.job_id AND initial.space_id=t.space_id
      WHERE t.space_id=v.space_id AND t.expires_at>now() AND t.issue IS NULL AND
        ((initial.root_id,initial.observation_id,initial.body)=(v.root_id,v.observation_id,v.body)
         OR (n.kind='dialogue' AND n.source_id=-t.job_id AND d.body=v.body))
$$;

ALTER FUNCTION post_preview(post_versions,boolean) RENAME TO preview_before_desk;
CREATE FUNCTION post_preview(v post_versions,can_approve boolean) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    expired boolean := v.origin='daily' AND publication_clock()>v.release_at+interval '15 minutes';
    result jsonb := preview_before_desk(v,can_approve AND NOT expired);
    trial editorial_trials;
    extras jsonb;
BEGIN
    IF expired AND can_approve AND v.state='draft' AND telegram_units(result->>'text')<=910 THEN
        result := jsonb_set(result,'{text}',to_jsonb((result->>'text')||
            E'\n\nВремя выпуска прошло. Назначь новое через /post at ГГГГ-ММ-ДД ЧЧ:ММ.'));
    END IF;
    IF v.state<>'draft' OR v.note IS NOT NULL OR v.send_format='poll' THEN
        RETURN result;
    END IF;
    trial := desk_trial(v);
    IF trial.job_id IS NULL THEN
        RETURN result;
    END IF;
    extras := jsonb_build_array(desk_key(v.space_id,
        CASE WHEN trial.preference=1 THEN '👍 Учтено' ELSE '👍 Чаще так' END,'like',v.id));
    IF EXISTS (SELECT FROM news_observations WHERE id=v.observation_id AND kind IN ('api','rss','search')) THEN
        extras := extras||jsonb_build_array(desk_key(v.space_id,'🔄 Другая подача','remix',v.id));
    ELSE
        extras := extras||jsonb_build_array(desk_key(v.space_id,
            CASE WHEN trial.preference=-1 THEN '👎 Учтено' ELSE '👎 Реже так' END,'less',v.id));
    END IF;
    RETURN jsonb_set(result,'{buttons}',COALESCE(result->'buttons','[]')||extras);
END $$;

CREATE FUNCTION desk_feedback(cfg channel_policies,src updates,run_id bigint,at_time timestamptz,zone_name text,
                              operation text,wanted bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v post_versions;
    n news_observations;
    trial bigint;
    options jsonb;
    spec jsonb;
    goal integer;
BEGIN
    SELECT * INTO v FROM post_versions WHERE space_id=cfg.space_id AND channel_id=cfg.channel_id
      AND state IN ('draft','blocked','approved') ORDER BY id DESC LIMIT 1 FOR UPDATE;
    IF NOT FOUND OR (wanted IS NOT NULL AND wanted<>v.id) OR v.state<>'draft' OR v.note IS NOT NULL
       OR v.revision<>cfg.revision OR v.zone<>zone_name OR v.live_channel<>COALESCE(current_setting('atlas.live_channel',true)='on',false) THEN
        RETURN '{"text":"Открой актуальную версию через /post."}';
    END IF;
    trial := (desk_trial(v)).job_id;
    IF trial IS NULL THEN
        RETURN '{"text":"Эта версия без эксперимента. Для нового разбора используй /post radar."}';
    END IF;
    IF operation='remix' THEN
        SELECT * INTO n FROM news_observations WHERE id=v.observation_id AND space_id=cfg.space_id
            AND kind IN ('api','rss','search') AND published_at BETWEEN at_time-interval '24 hours' AND at_time;
        IF NOT FOUND THEN
            RETURN '{"text":"Для новой подачи нужна свежая новость из ленты. Текущую версию сохранил."}';
        END IF;
        SELECT target_length INTO goal FROM editorial_profiles WHERE space_id=cfg.space_id;
        options := desk_options(cfg.space_id,n,goal,v.root_id);
        IF options IS NULL THEN
            RETURN '{"text":"Другой вариант не помещается или его уже пробовали. Текущую версию сохранил."}';
        END IF;
        spec := version_request(v,cfg,'',at_time)||jsonb_build_object('body',options#>>'{0,body}');
        IF spec->>'op' IS DISTINCT FROM 'render' THEN
            RETURN spec;
        END IF;
    END IF;
    UPDATE editorial_trials SET preference=CASE WHEN operation='like' THEN 1 ELSE -1 END WHERE job_id=trial;
    IF operation='remix' THEN
        RETURN store_edition(cfg,src,run_id,jsonb_build_object('spec',spec,'image',encode(v.image,'base64')),at_time,zone_name);
    END IF;
    RETURN post_preview(v,cfg.mode<>'draft' AND NOT cfg.paused AND publication_enabled(cfg.space_id,src.received_at));
END $$;

ALTER FUNCTION publication_start(updates,channel_policies,bigint,timestamptz,text) RENAME TO start_before_desk;
CREATE FUNCTION publication_start(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    line text := btrim(src.event->>'text');
    zone_used text := COALESCE(zone_name,'UTC');
    op text;
    wanted bigint;
    result jsonb;
BEGIN
    IF src.event->>'kind'='callback' AND EXISTS (SELECT FROM buttons WHERE reserved_by=run_id AND action='post_desk') THEN
        SELECT b.selection->>'op',(b.selection->>'version')::bigint INTO op,wanted
          FROM buttons b JOIN topics t ON t.current_menu=b.job_id
          JOIN jobs j ON j.id=b.job_id JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
          JOIN channel_bindings c ON c.space_id=u.memory_id AND c.channel_id=cfg.channel_id
            AND c.bound_by::text=b.selection->>'binding'
          WHERE b.action='post_desk' AND b.token::text=src.event->>'button' AND b.reserved_by=run_id
            AND b.used_at IS NULL AND b.expires_at>clock_timestamp() AND b.job_id=(src.event->>'message_id')::bigint
            AND (u.memory_id,u.memory_generation)=(src.memory_id,src.memory_generation)
            AND (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id);
        IF NOT FOUND THEN
            RETURN '{"text":"Настройки изменились. Открой /channel desk заново."}';
        END IF;
        IF op IN ('poll','quiz') THEN
            RETURN create_channel_activity(cfg,src,run_id,at_time,zone_used,op);
        END IF;
    ELSIF src.event->>'kind'='text' AND NOT src.event ? 'reply_to' THEN
        IF line IN ('/channel author on','/channel author off') AND NOT src.event ? 'assistant_action' THEN
            RETURN column_setting(cfg,src,run_id,line='/channel author on');
        END IF;
        op := CASE WHEN line='/channel desk' THEN 'desk'
                   WHEN line IN ('/post radar','/post author','/post remix','/post like','/post less') THEN split_part(line,' ',2) END;
    END IF;
    IF op='desk' THEN
        RETURN desk_overview(cfg);
    ELSIF op='author' THEN
        RETURN column_request(cfg,src,run_id,NULL);
    ELSIF op IN ('like','less','remix') THEN
        RETURN desk_feedback(cfg,src,run_id,at_time,zone_used,op,wanted);
    ELSIF op='radar' THEN
        IF cfg.paused THEN
            RETURN '{"text":"Подбор на паузе. Продолжить — /channel resume."}';
        END IF;
        src.event := src.event||'{"kind":"text","text":"/post new"}';
    END IF;
    result := start_before_desk(src,cfg,run_id,at_time,zone_name);
    IF (op='radar' OR src.event->>'kind'='edition') AND cfg.mode<>'auto' AND NOT cfg.paused
       AND result->>'text' LIKE 'Выпуск пропущен. Добавь%' AND jsonb_array_length(news_feeds(cfg.space_id,cfg))=0 THEN
        RETURN desk_backup(cfg,src,run_id,at_time,zone_used,'Нет подключённых лент для свежей новости.');
    END IF;
    RETURN result;
END $$;

-- Separate provider suggestions from the public projection, even for
-- a review immediately followed by approval.
ALTER FUNCTION store_edition(channel_policies,updates,bigint,jsonb,timestamptz,text) RENAME TO store_before_desk;
CREATE FUNCTION store_edition(cfg channel_policies,src updates,run_id bigint,req jsonb,
                              at_time timestamptz,zone_name text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    answer jsonb;
    question text := req#>>'{spec,follow_up}';
    hint text;
BEGIN
    IF req#>>'{spec,op}'='column' THEN
        RETURN store_column(cfg,src,run_id,req->'spec',at_time,zone_name);
    END IF;
    answer := store_before_desk(cfg,src,run_id,req,at_time,zone_name);
    IF src.event->>'kind'='text' AND question ~ '^[А-ЯЁ][а-яА-ЯЁё ,—-]{14,128}[?]$'
       AND EXISTS (SELECT FROM editorial_trials WHERE job_id=run_id AND space_id=cfg.space_id) THEN
        hint := E'\n\n💡 Для следующего разбора · '||question;
        IF telegram_units((answer->>'text')||hint)<=1024 THEN
            answer := jsonb_set(answer,'{text}',to_jsonb((answer->>'text')||hint));
        END IF;
    END IF;
    RETURN answer;
END $$;
