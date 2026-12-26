BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=59) AS installed \gset
\if :installed
\else

-- The active destination is separate from the history of earlier channels.
-- The bot, owner, topic, project and provider are all part of a memory space.
CREATE TABLE channel_bindings (
    space_id bigint PRIMARY KEY REFERENCES memory_spaces ON DELETE CASCADE,
    channel_id bigint CHECK (channel_id::text ~ '^-100[0-9]{1,12}$' AND channel_id::text !~ '^-1000+$'),
    direct boolean NOT NULL,
    bound_by bigint REFERENCES jobs,
    prompt_job bigint REFERENCES jobs,
    prompt_until timestamptz,
    changed_by bigint NOT NULL REFERENCES jobs,
    CHECK ((channel_id IS NULL)=(bound_by IS NULL)),
    CHECK ((prompt_job IS NULL)=(prompt_until IS NULL)),
    FOREIGN KEY(space_id,channel_id) REFERENCES channel_policies ON DELETE CASCADE
);

CREATE FUNCTION forget_channel_binding() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM channel_bindings WHERE space_id=NEW.id;
    RETURN NEW;
END $$;
CREATE TRIGGER clear_channel_binding AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION forget_channel_binding();

-- The model only sees workflow state. A forwarded post is never model input.
CREATE FUNCTION channel_binding_context(scope bigint) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('connected',b.channel_id IS NOT NULL,'mode',COALESCE(p.mode,'draft'),
            'paused',COALESCE(p.paused,false),'awaiting_post',COALESCE(b.prompt_until>now(),false))
    FROM (SELECT scope AS space_id) s LEFT JOIN channel_bindings b USING(space_id)
      LEFT JOIN channel_policies p ON (p.space_id,p.channel_id)=(b.space_id,b.channel_id)
$$;

CREATE FUNCTION retire_channel(scope bigint,target bigint) RETURNS void LANGUAGE plpgsql STRICT AS $$
BEGIN
    UPDATE schedules SET enabled=false,owner_paused=false,held_at=NULL,resume_at=NULL
      WHERE space_id=scope AND (
        (purpose='edition' AND id=(SELECT schedule_id FROM channel_policies WHERE space_id=scope AND channel_id=target))
        OR (purpose='release' AND active_version IN (
            SELECT id FROM post_versions WHERE space_id=scope AND channel_id=target AND state='approved')));
    UPDATE post_versions SET state='blocked',reason='Канал отключён. Нужно новое подтверждение.'
      WHERE space_id=scope AND channel_id=target AND state='approved';
    UPDATE channel_policies SET mode='draft',paused=true,auto_grant=NULL,schedule_id=NULL,revision=revision+1
      WHERE space_id=scope AND channel_id=target;
END $$;

CREATE FUNCTION channel_key(label text,op text) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_object('text',label,'action','channel_nav','selection',jsonb_build_object('op',op))
$$;

CREATE FUNCTION channel_page(scope bigint,body text) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    actions jsonb := '[]';
    target bigint;
    approval boolean;
BEGIN
    SELECT b.channel_id,p.mode='approval' INTO target,approval FROM channel_bindings b
      JOIN channel_policies p USING(space_id,channel_id) WHERE b.space_id=scope;
    IF target IS NULL THEN
        actions := jsonb_build_array(channel_key('🔗 Подключить канал','connect'));
    ELSE
        actions := jsonb_build_array(channel_key('📝 Настройки публикации','policy'),
            channel_key('🔄 Сменить канал','connect'),channel_key('⏏️ Отключить канал','confirm_disconnect'));
    END IF;
    RETURN jsonb_build_object('text',COALESCE(body,CASE WHEN target IS NULL THEN '📣 Канал не подключён.'
        ELSE format(E'📣 **Канал** · %s\n%s',target,CASE WHEN approval THEN 'Публикации с подтверждением'
        ELSE 'Только черновики' END) END),
        'buttons',actions||'[{"text":"⬅️ Назад","action":"mcp_home"}]'::jsonb);
END $$;

CREATE FUNCTION channel_target(src updates,jid bigint,live boolean,can_publish boolean) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    scope bigint := src.memory_id;
    line text := btrim(src.event->>'text');
    current_binding channel_bindings;
    target bigint;
    nav text;
    go_back jsonb := jsonb_build_array(channel_key('⬅️ Назад','cancel'));
    tip text := E'📣 **Подключение канала**\nПерешли в эту тему один пост из своего канала в течение 10 минут. '
                'Выбери «Переслать» и оставь видимым источник. Ссылка или копия текста не подойдут.';
    next_step text := 'Для публикаций добавь бота в администраторы канала с правом публиковать сообщения. '
                      'Затем напиши «Согласовывай публикации со мной».';
BEGIN
    SELECT * INTO current_binding FROM channel_bindings WHERE space_id=scope FOR UPDATE;
    IF FOUND AND current_binding.direct<>live THEN
        RETURN '{"text":"Канал настроен в другом окружении. Для тестов нужна отдельная база."}';
    END IF;

    IF src.event->>'kind'='callback' THEN
        SELECT k.selection->>'op' INTO nav FROM buttons k JOIN topics t ON t.current_menu=k.job_id
          JOIN jobs j ON j.id=k.job_id JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
          WHERE k.reserved_by=jid AND k.token::text=src.event->>'button' AND k.used_at IS NULL
            AND k.job_id=(src.event->>'message_id')::bigint AND k.expires_at>clock_timestamp()
            AND k.action='channel_nav' AND (u.memory_id,u.memory_generation)=(scope,src.memory_generation)
            AND (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id);
        IF nav='cancel' THEN
            UPDATE channel_bindings SET prompt_job=NULL,prompt_until=NULL,changed_by=jid
              WHERE space_id=scope AND prompt_job=(src.event->>'message_id')::bigint;
            RETURN channel_page(scope,NULL);
        ELSIF nav='status' THEN
            RETURN channel_page(scope,NULL);
        ELSIF nav='connect' THEN
            line := '/channel connect';
        ELSIF nav='policy' THEN
            RETURN jsonb_build_object('text',next_step||E'\n\nЧтобы оставить только подготовку текстов, напиши «Только черновики».',
                                      'buttons',go_back);
        ELSIF nav='confirm_disconnect' AND current_binding.channel_id IS NOT NULL THEN
            RETURN jsonb_build_object('text',format('Отключить канал %s? Остановлю расписание и отменю ожидающие публикации.',
                    current_binding.channel_id),'buttons',jsonb_build_array(channel_key('⏏️ Да, отключить','disconnect'))||go_back);
        ELSIF nav='disconnect' AND current_binding.bound_by<(src.event->>'message_id')::bigint THEN
            line := '/channel disconnect';
        ELSIF nav IS NOT NULL THEN
            RETURN channel_page(scope,'Настройки изменились. Открой актуальную карточку канала.');
        END IF;
    END IF;
    IF line IN ('/channel connect','/channel help','/channel disconnect') AND (src.event->>'kind'='text' OR nav IS NOT NULL) THEN
        IF current_binding.changed_by>jid THEN
            RETURN '{"text":"Настройка устарела. Напиши «Что с каналом?»."}';
        END IF;
        IF line='/channel disconnect' THEN
            PERFORM retire_channel(scope,current_binding.channel_id);
            INSERT INTO channel_bindings(space_id,direct,changed_by) VALUES(scope,live,jid)
              ON CONFLICT(space_id) DO UPDATE SET channel_id=NULL,bound_by=NULL,prompt_job=NULL,
                 prompt_until=NULL,changed_by=jid;
            RETURN channel_page(scope,'Канал отключён. Новых отправок не будет. Черновики и история остались в проекте.');
        END IF;

        INSERT INTO channel_bindings(space_id,direct,prompt_job,prompt_until,changed_by)
            VALUES(scope,live,jid,clock_timestamp()+interval '10 minutes',jid)
          ON CONFLICT(space_id) DO UPDATE SET prompt_job=jid,prompt_until=excluded.prompt_until,changed_by=jid;
        IF current_binding.channel_id IS NOT NULL THEN
            tip := tip||format(E'\n\nСейчас подключён канал `%s`. Пересылка из другого канала заменит его и остановит прежнее расписание.',
                               current_binding.channel_id);
        END IF;
        RETURN jsonb_build_object('text',tip||E'\n\nСохраню ID канала. Текст и вложения мне не нужны. Ничего не опубликую.',
                                  'buttons',go_back);
    END IF;

    IF src.event->>'kind'='channel_info' THEN
        IF current_binding.bound_by=jid THEN
            RETURN jsonb_build_object('text',format('✅ Канал `%s` уже подключён.',current_binding.channel_id));
        END IF;
        IF current_binding.prompt_job IS NULL OR current_binding.prompt_job>=jid OR
           current_binding.prompt_until<=clock_timestamp() OR NOT EXISTS (
               SELECT FROM jobs j JOIN updates u USING(bot_id,update_id) JOIN outbox x ON x.job_id=j.id
               WHERE j.id=current_binding.prompt_job AND j.state='succeeded' AND u.memory_id=scope
                 AND u.memory_generation=src.memory_generation AND x.kind='local.sendMessage'
                 AND x.created_at<=src.received_at) THEN
            RETURN '{"text":"Настройки не менялись. Чтобы подключить канал, напиши «Подключи канал» и после приглашения перешли пост ещё раз."}';
        END IF;
        IF jsonb_typeof(src.event->'origin_channel_id') IS DISTINCT FROM 'number' OR
           src.event->>'origin_channel_id' !~ '^-100[0-9]{1,12}$' OR src.event->>'origin_channel_id' ~ '^-1000+$' THEN
            RETURN '{"text":"Не удалось определить ID канала. Перешли исходную публикацию с видимым источником."}';
        END IF;
        target := (src.event->>'origin_channel_id')::bigint;
        UPDATE updates SET memory_data=true,event=event||jsonb_build_object('channel_menu',current_binding.prompt_job)
            WHERE (bot_id,update_id)=(src.bot_id,src.update_id);
        IF current_binding.channel_id=target THEN
            UPDATE channel_bindings SET prompt_job=NULL,prompt_until=NULL,changed_by=jid WHERE space_id=scope;
            RETURN jsonb_build_object('text',format('✅ Канал `%s` уже подключён. Настройки сохранены.',target));
        END IF;

        PERFORM retire_channel(scope,current_binding.channel_id);
        -- A previous grant or release for this destination must not be revived.
        PERFORM retire_channel(scope,target);
        INSERT INTO channel_policies(space_id,channel_id) VALUES(scope,target)
          ON CONFLICT(space_id,channel_id) DO UPDATE SET paused=false;
        UPDATE channel_bindings SET channel_id=target,bound_by=jid,prompt_job=NULL,prompt_until=NULL,changed_by=jid
          WHERE space_id=scope;
        RETURN channel_page(scope,format(E'✅ **Канал подключён** · `%s`\nСейчас готовлю только черновики. '
            'Попробуй «Придумай пост для канала» или «Что с каналом?».\n\n%s',target,
            CASE WHEN can_publish THEN next_step ELSE 'Публикации выключены на сервере.' END));
    END IF;

    IF current_binding.channel_id IS NULL THEN
        RETURN channel_page(scope,'Канал не подключён. Напиши «Подключи канал» и перешли пост после приглашения. Обсудить черновик можно уже сейчас.');
    END IF;
    IF current_binding.bound_by>jid THEN
        RETURN '{"text":"Канал изменился. Повтори запрос в этой теме."}';
    END IF;
    RETURN jsonb_build_object('channel',current_binding.channel_id,'binding',current_binding.bound_by,
                              'check_admin',can_publish AND line='/channel approval');
END $$;

-- Preserve the local regression profile. The personal worker resolves the
-- channel from the database, never from a model parameter or a startup ID.
ALTER FUNCTION telegram_publication(bigint,bigint,bigint,integer,jsonb,text) RENAME TO telegram_fixed_publication;
CREATE FUNCTION telegram_publication(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,req jsonb,policy text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    op text := req->>'op';
    line text;
    target bigint;
    active channel_bindings;
    result jsonb;
    mode_name text;
    stale jsonb := '{"text":"Канал изменился. Открой актуальный черновик в этой теме."}';
BEGIN
    IF req->'managed' IS DISTINCT FROM 'true'::jsonb THEN
        RETURN telegram_fixed_publication(p_bot,p_owner,p_job,p_attempt,req,policy);
    END IF;
    IF policy IS NULL OR policy NOT IN ('approval','fixture','draft') THEN
        RETURN '{"text":"Поддерживаются только черновики и публикации с твоим подтверждением."}';
    END IF;

    -- Keep late receipts pinned to their original reservation even if the
    -- owner switched channels during the Telegram request.
    IF op='receipt' THEN
        RETURN telegram_fixed_publication(p_bot,p_owner,p_job,p_attempt,req,policy);
    END IF;
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON (p.bot_id,p.owner_id)=(m.bot_id,m.owner_id) AND p.profile->>'id'=m.provider_id::text
      WHERE j.id=p_job AND (j.bot_id,u.owner_id,u.topic_id)=(m.bot_id,m.owner_id,m.topic_id)
        AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j,m FOR SHARE OF t,p;
    IF NOT FOUND THEN
        RETURN '{"text":"Сначала выбери модель и открой нужный проект в личном чате. Затем напиши «Подключи канал»."}';
    END IF;
    line := regexp_replace(btrim(src.event->>'text'),' +',' ','g');
    IF op='target' THEN
        RETURN channel_target(src,p_job,req->'direct'='true'::jsonb,policy<>'draft');
    END IF;

    target := (req->>'channel')::bigint;
    SELECT * INTO active FROM channel_bindings WHERE space_id=src.memory_id AND channel_id=target
        AND bound_by=(req->>'binding')::bigint AND bound_by<=p_job
        AND (policy='draft' OR direct=(policy='approval')) FOR SHARE;
    IF NOT FOUND THEN
        RETURN stale;
    END IF;

    IF op='start' THEN
        IF line='/channel auto' THEN
            RETURN '{"text":"Для этого канала каждый выпуск нужно одобрить отдельно."}';
        ELSIF line='/channel approval' THEN
            IF policy='draft' THEN
                RETURN '{"text":"На сервере доступны только черновики. Публикации выключены."}';
            ELSIF NOT publication_enabled(src.memory_id,src.received_at) THEN
                RETURN '{"text":"Публикации приостановлены. Проверь разрешения на действия."}';
            ELSIF req->'admin' IS DISTINCT FROM 'true'::jsonb THEN
                RETURN '{"text":"Не удалось подтвердить право на публикацию. Добавь бота в администраторы канала с правом публиковать сообщения и повтори просьбу."}';
            END IF;
        END IF;
        IF EXISTS (SELECT FROM post_versions v WHERE v.id=p_job AND
                   (v.channel_id,v.space_id) IS DISTINCT FROM (target,src.memory_id)) THEN
            RETURN stale;
        END IF;
    END IF;

    -- Manual approval must postdate the current binding. The existing
    -- reservation checks the exact caption, cover, source, rights and time.
    IF op='approve' OR (op='check' AND NOT EXISTS (
        SELECT FROM post_decisions d JOIN post_versions v ON v.id=d.version_id
          JOIN jobs j ON j.id=d.job_id JOIN updates u USING(bot_id,update_id)
        WHERE d.version_id=(req->>'id')::bigint AND NOT d.automatic AND j.id>active.bound_by
          AND d.channel_id=target AND v.channel_id=target AND v.space_id=src.memory_id
          AND j.bot_id=p_bot AND u.owner_id=p_owner AND u.memory_generation=src.memory_generation
          AND u.event->>'kind'='callback')) THEN
        RETURN '{"text":"Нужно заново одобрить эту версию для подключённого канала."}';
    END IF;

    result := telegram_fixed_publication(p_bot,p_owner,p_job,p_attempt,req,policy);
    IF op='start' AND line LIKE '/channel%' AND result->>'text' ~ '^(Демо · канал |Канал |Черновики · канал )' THEN
        SELECT mode INTO STRICT mode_name FROM channel_policies WHERE space_id=src.memory_id AND channel_id=target;
        result := jsonb_set(result,'{text}',to_jsonb(
            replace(replace(result->>'text',' · draft · ',' · только черновики · '),
                    ' · approval · ',' · с подтверждением · ')||
            CASE WHEN policy='draft' THEN E'\nПубликации выключены на сервере.'
                 WHEN mode_name='draft' THEN E'\nДля публикаций дай боту право публиковать сообщения и напиши «Согласовывай публикации со мной».'
                 ELSE E'\nПеред отправкой покажу текст и обложку. Отключить публикации можно фразой «Только черновики».' END));
        result := result||channel_page(src.memory_id,result->>'text');
    END IF;
    RETURN result;
END $$;

INSERT INTO atlas_migrations(version) VALUES(59);
\endif
COMMIT;
