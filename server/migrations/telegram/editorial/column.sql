-- Separate permission for spending on an original column on quiet days.
-- Rebinding the destination invalidates that permission.
ALTER TABLE channel_bindings ADD COLUMN author_since bigint REFERENCES jobs;

CREATE FUNCTION reset_column_permission() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.author_since := NULL;
    RETURN NEW;
END $$;
CREATE TRIGGER column_binding_reset BEFORE UPDATE OF bound_by,channel_id,direct ON channel_bindings
    FOR EACH ROW EXECUTE FUNCTION reset_column_permission();

CREATE FUNCTION column_setting(cfg channel_policies,src updates,run_id bigint,enabled boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    IF enabled AND NOT active_task_profiles(src) ? 'posts' THEN
        RETURN '{"text":"Сначала назначь модель «Посты» в /providers. Платный подбор не включён."}';
    END IF;
    IF enabled AND cfg.mode='auto' THEN
        RETURN '{"text":"Авторские колонки требуют проверки. Сначала выбери /channel approval или /channel draft."}';
    END IF;
    UPDATE channel_bindings SET author_since=CASE WHEN enabled THEN run_id END,changed_by=run_id
      WHERE space_id=cfg.space_id AND channel_id=cfg.channel_id AND bound_by<run_id AND changed_by<=run_id;
    IF NOT FOUND THEN
        RETURN '{"text":"Канал изменился. Открой /channel заново."}';
    END IF;
    IF NOT enabled THEN
        RETURN '{"text":"Авторские колонки по расписанию выключены. Разовый черновик — /post author."}';
    END IF;
    RETURN '{"text":"В дни без новости буду чередовать вопросы и авторские колонки. На колонку уходит один запрос к модели «Посты». Буду присылать только в личный чат. Время подбора — /channel time 09:00. Выключить — /channel author off."}';
END $$;

CREATE FUNCTION column_request(cfg channel_policies,src updates,run_id bigint,reason text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    c channel_bindings;
    subject text;
    voice jsonb;
    guidance jsonb;
    correction text;
BEGIN
    SELECT * INTO c FROM channel_bindings WHERE space_id=cfg.space_id AND channel_id=cfg.channel_id AND bound_by<run_id;
    IF NOT FOUND OR cfg.paused THEN
        RETURN '{"text":"Проверь привязку и паузу в /channel."}';
    END IF;
    IF NOT active_task_profiles(src) ? 'posts' THEN
        RETURN '{"text":"Назначь модель «Посты» в /providers. Без неё могу предложить опрос или викторину через /post activity."}';
    END IF;
    -- The writer sees only vocabulary supplied by Atlas. Neither the
    -- underlying comments nor previous drafts or wallet data leave the DB.
    WITH recent AS (
        SELECT u.event->>'desk_topic' topic,max(j.id) AS last_use
          FROM updates u JOIN jobs j USING(bot_id,update_id)
          WHERE u.memory_id=cfg.space_id AND j.id>c.bound_by AND u.event ? 'desk_topic'
            AND u.received_at>greatest(c.examples_since,now()-interval '30 days')
          GROUP BY 1
    )
    SELECT t.topic INTO subject FROM unnest(ARRAY['Облигации','Риски','Дивиденды','Комиссии','Фонды','Акции',
        'Ставка','Налоги','Валюта','Криптовалюты','Нефть','Обучение']) WITH ORDINALITY t(topic,ord)
        LEFT JOIN recent r USING(topic) LEFT JOIN audience_topics(cfg.space_id) a USING(topic)
        ORDER BY COALESCE(r.last_use IN (SELECT last_use FROM recent ORDER BY last_use DESC LIMIT 2),false),
            COALESCE(a.weight,0) DESC,last_use NULLS FIRST,t.ord LIMIT 1;
    voice := next_editorial_voice(cfg.space_id);
    SELECT jsonb_agg(g.advice) INTO guidance FROM (SELECT advice FROM audience_feedback(cfg.space_id) LIMIT 2) g;
    SELECT CASE t.issue
        WHEN 'opening' THEN 'The previous opening was a repeat. Start inside a different scene, with a specific object or choice. Avoid generic openings.'
        WHEN 'format' THEN 'The previous draft failed validation. Use short paragraphs about a hypothetical decision, without figures, links or advice.'
        END INTO correction
      FROM editorial_trials t JOIN jobs j ON j.id=t.job_id JOIN updates u USING(bot_id,update_id)
      WHERE t.space_id=c.space_id AND t.binding=c.bound_by AND t.expires_at>now() AND u.event ? 'desk_topic'
      ORDER BY t.job_id DESC LIMIT 1;
    IF correction IS NOT NULL THEN
        voice := voice||jsonb_build_object('correction',correction);
    END IF;
    RETURN jsonb_build_object('op','column','revision',cfg.revision,'reason',reason,'consent',c.author_since,
        'context',jsonb_build_object('topic',subject,'editorial_experiment',voice,
            'audience_guidance',COALESCE(guidance,'[]'),'layout',channel_style_profile(cfg.space_id)));
END $$;

CREATE FUNCTION store_column(cfg channel_policies,src updates,run_id bigint,spec jsonb,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    c channel_bindings;
    topic_name text := spec#>>'{context,topic}';
    prose text := btrim(spec->>'body',E' \n\r\t');
    n news_observations;
    alternative jsonb;
    reason text := spec->>'reason';
    issue text;
BEGIN
    SELECT * INTO c FROM channel_bindings WHERE space_id=cfg.space_id AND channel_id=cfg.channel_id AND bound_by<run_id;
    IF NOT FOUND OR cfg.paused OR cfg.revision IS DISTINCT FROM (spec->>'revision')::bigint
       OR (reason IS NOT NULL AND (cfg.mode='auto' OR c.author_since IS NULL
                                   OR c.author_since IS DISTINCT FROM (spec->>'consent')::bigint))
       OR NOT active_task_profiles(src) ? 'posts' THEN
        RETURN '{"text":"Изменились настройки канала или модели. Колонка не сохранена."}';
    END IF;
    n.kind := 'dialogue';
    n.fact := dialogue_fact(prose);
    IF prose IS NULL OR telegram_units(prose) NOT BETWEEN 120 AND 2400
       OR strpos(prose,E'\n\n')=0 OR NOT supported_text(prose,n)
       OR owner_lower(prose) ~ '(гарантир|без риск|покупайте|продавайте|точно выраст|точно упад|как ии|как языковая модель)' THEN
        issue := 'format';
    ELSIF EXISTS (SELECT FROM dialogue_posts d WHERE d.space_id=c.space_id AND d.binding=c.bound_by
                  AND owner_lower(left(d.body,90))=owner_lower(left(prose,90))) OR
          EXISTS (SELECT FROM channel_examples e WHERE e.space_id=c.space_id AND e.expires_at>now()
                  AND owner_lower(left(e.body,90))=owner_lower(left(prose,90))) THEN
        issue := 'opening';
    END IF;
    IF issue IS NOT NULL THEN
        -- An unavailable provider is not evidence against the chosen style.
        -- Keep only a fixed reason code and topic, never the rejected copy.
        IF NULLIF(prose,'') IS NOT NULL THEN
            UPDATE updates SET event=event||jsonb_build_object('desk_topic',topic_name),memory_data=true
              WHERE (bot_id,update_id)=(src.bot_id,src.update_id);
            INSERT INTO editorial_trials(job_id,space_id,binding,voice,preference,issue)
                VALUES(run_id,c.space_id,c.bound_by,spec#>>'{context,editorial_experiment,voice}',-1,issue);
        END IF;
        issue := CASE WHEN issue='opening' THEN 'Начало повторяет прошлый пост. В следующий раз сменю заход.'
                      WHEN prose IS NULL THEN 'Модель не вернула колонку.'
                      ELSE 'Авторский вариант не прошёл проверку текста.' END;
        alternative := create_channel_activity(cfg,src,run_id,at_time,zone_name,'activity',topic_name);
        RETURN jsonb_set(alternative,'{text}',to_jsonb(issue||E' Предлагаю другую подачу.\n\n'||(alternative->>'text')));
    END IF;

    UPDATE updates SET event=event||jsonb_build_object('desk_topic',topic_name,'voice',spec#>>'{context,editorial_experiment,voice}'),
           memory_data=true WHERE (bot_id,update_id)=(src.bot_id,src.update_id);
    INSERT INTO memory_turns(job_id,space_id,question,answer)
        VALUES(run_id,c.space_id,'Авторский черновик редакции · '||topic_name,prose);
    INSERT INTO dialogue_posts(job_id,space_id,binding,body,has_image)
        VALUES(run_id,c.space_id,c.bound_by,prose,false);
    RETURN jsonb_build_object('text',COALESCE(reason||E'\n\n','')||'✍️ Авторский черновик · '||topic_name||
        E'\nПроверь тезисы перед отправкой.\n\n'||prose,'buttons',jsonb_build_array(
        jsonb_build_object('action','post_dialogue','text','В редакцию','selection',
            jsonb_build_object('draft',run_id,'binding',c.bound_by))));
END $$;

CREATE FUNCTION column_text_only() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT FROM news_observations n JOIN jobs j ON j.id=-n.source_id JOIN updates u USING(bot_id,update_id)
               WHERE n.id=NEW.observation_id AND n.kind='dialogue' AND n.space_id=NEW.space_id AND u.event ? 'desk_topic') THEN
        NEW.send_format := 'article';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER column_text_only BEFORE INSERT ON post_versions FOR EACH ROW
    WHEN (NEW.origin='manual' AND NEW.send_format='caption') EXECUTE FUNCTION column_text_only();
