BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=18) AS installed \gset
\if :installed
\else

CREATE FUNCTION reserve_publication(cfg channel_policies,run_id bigint,req jsonb,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v post_versions;
    n news_observations;
    decision post_decisions;
    problem text;
BEGIN
    SELECT * INTO v FROM post_versions WHERE id=(req->>'id')::bigint AND space_id=cfg.space_id
      AND channel_id=cfg.channel_id AND state='approved' FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('text','Версия отменена, изменена или уже отправлена.');
    END IF;
    SELECT * INTO STRICT decision FROM post_decisions WHERE version_id=v.id;
    SELECT * INTO STRICT n FROM news_observations WHERE id=v.observation_id;

    IF cfg.paused OR cfg.mode='draft' OR v.revision<>cfg.revision OR (decision.automatic AND cfg.mode<>'auto')
       OR decision.channel_id<>v.channel_id OR v.release_at<>decision.release_at
       OR decision.caption_hash<>sha256(convert_to(v.caption,'UTF8')) OR decision.image_hash<>sha256(v.image)
       OR v.note IS NOT NULL OR NOT supported_text(v.body,n) THEN
        problem := 'Одобрение больше не соответствует выпуску.';
    ELSIF v.zone<>zone_name OR v.release_at>at_time OR at_time-v.release_at>interval '15 minutes'
        OR (v.release_at AT TIME ZONE v.zone)::date<>(at_time AT TIME ZONE v.zone)::date THEN
        problem := 'Время отправки изменилось или истекло. Назначь новое время через /post at.';
    ELSIF req->'admin' IS DISTINCT FROM 'true'::jsonb THEN
        problem := 'Нет подтверждённых прав администратора на публикацию.';
    ELSIF n.published_at NOT BETWEEN at_time-interval '24 hours' AND at_time
       OR req->'feeds' IS DISTINCT FROM news_feeds(cfg.space_id,cfg)
       OR jsonb_array_length(req->'failed')<>0
       OR NOT EXISTS (SELECT FROM news_observations a WHERE a.job_id=run_id AND a.recheck AND a.source_id=n.source_id
           AND a.terms=n.terms AND a.address=n.address AND a.primary_url=n.primary_url AND a.event_key=n.event_key
           AND a.published_at=n.published_at AND a.fact=n.fact AND a.title=n.title)
       OR news_conflict(n,run_id) THEN
        problem := 'Источник недоступен, изменился или устарел. Нужна повторная проверка.';
    END IF;

    -- Serialize only the reservation. HTTP happens after commit.
    PERFORM pg_advisory_xact_lock(cfg.channel_id);
    IF problem IS NULL AND EXISTS (SELECT FROM channel_deliveries WHERE channel_id=v.channel_id AND state='unknown') THEN
        problem := 'Есть несверенная отправка. Проверь /archive.';
    END IF;
    IF problem IS NULL THEN
        INSERT INTO channel_deliveries(version_id,job_id,channel_id,local_day,origin,checked_at,caption_hash,image_hash)
            VALUES (v.id,run_id,v.channel_id,(at_time AT TIME ZONE v.zone)::date,v.origin,at_time,decision.caption_hash,decision.image_hash)
            ON CONFLICT DO NOTHING;
        IF NOT FOUND THEN
            problem := 'Ежедневный выпуск за эту местную дату уже зарегистрирован.';
        END IF;
    END IF;
    IF problem IS NOT NULL THEN
        UPDATE post_versions SET state='blocked',reason=problem WHERE id=v.id;
        RETURN jsonb_build_object('text','Отправка остановлена. '||problem);
    END IF;
    UPDATE post_versions SET state='unknown' WHERE id=v.id;
    INSERT INTO external_operations VALUES (run_id,'channel.sendPhoto',NULL,'unknown');
    RETURN jsonb_build_object('op','send','id',v.id,'caption',v.caption,'image',replace(encode(v.image,'base64'),E'\n',''));
END $$;

CREATE FUNCTION publication_result(target bigint,req jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    delivery channel_deliveries;
    msg bigint := (req->>'message_id')::bigint;
    url text;
BEGIN
    SELECT * INTO delivery FROM channel_deliveries WHERE channel_id=target AND version_id=(req->>'id')::bigint
        AND state='unknown' FOR UPDATE;
    IF NOT FOUND OR COALESCE(msg,0)<=0 OR EXISTS (
        SELECT FROM channel_deliveries WHERE channel_id=target AND message_id=msg) THEN
        RETURN jsonb_build_object('text','Результат неизвестен. Повтор заблокирован. Для сверки — /post verify ВЕРСИЯ ID_СООБЩЕНИЯ.');
    END IF;
    url := 'https://t.me/c/'||substr(target::text,5)||'/'||msg;
    UPDATE channel_deliveries SET state='sent',message_id=msg,link=url WHERE version_id=delivery.version_id;
    UPDATE post_versions SET state='sent' WHERE id=delivery.version_id;
    UPDATE external_operations SET state='simulated',external_id=msg::text
      WHERE job_id=delivery.job_id AND operation='channel.sendPhoto';
    RETURN jsonb_build_object('text','Демо · доставка в эмулятор подтверждена · версия #'||delivery.version_id||E'\n'||url);
END $$;

CREATE FUNCTION publication_start(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    line text := btrim(src.event->>'text');
    cmd text := split_part(line,' ',1);
    args text := btrim(substr(line,length(cmd)+1));
    kind text := src.event->>'kind';
    v post_versions;
    choice buttons;
    fields text[];
    summary text;
    delivery channel_deliveries;
    frequency integer;
    profile editorial_profiles;
    zone_used text := COALESCE(zone_name,'UTC');
BEGIN
    INSERT INTO editorial_profiles(space_id) VALUES(src.memory_id) ON CONFLICT DO NOTHING;
    SELECT * INTO STRICT profile FROM editorial_profiles WHERE space_id=src.memory_id;
    IF cmd='/channel' THEN
        RETURN jsonb_build_object('text',channel_config(src,cfg,args,at_time,zone_name));
    ELSIF cmd='/feed' THEN
        fields := regexp_match(args,'^([0-9]+) (api|search|rss) (.+)$');
        IF length(fields[3]) BETWEEN 1 AND 300 THEN
            UPDATE editorial_materials em SET feed_kind=fields[2],terms=fields[3]
              WHERE em.kind='source' AND space_id=cfg.space_id AND id::text=fields[1];
            IF FOUND THEN
                RETURN jsonb_build_object('text','Источник разрешён для сбора. Для поиска укажи /channel query ТЕМА.');
            END IF;
        END IF;
        RETURN jsonb_build_object('text','Укажи ID из /editor list, тип api, rss или search и условия разрешённого использования. Пример — /feed 1 rss С указанием источника.');
    ELSIF cmd='/archive' THEN
        SELECT string_agg(entry,E'\n' ORDER BY id DESC) INTO summary FROM (
            SELECT p.id,format('#%s v%s · ID %s · %s · %s · %s · %s · %s',
                p.root_id,p.version,p.id,p.origin,p.state,to_char(p.release_at AT TIME ZONE p.zone,'YYYY-MM-DD HH24:MI'),
                left(p.body,60),COALESCE(d.link||' · '||d.cost_microusd||' мкUSD',p.reason,p.note,'')) entry
             FROM post_versions p LEFT JOIN channel_deliveries d ON d.version_id=p.id
             WHERE p.space_id=cfg.space_id AND p.channel_id=cfg.channel_id AND
                strpos(lower(p.caption||' '||p.topic||' '||COALESCE(p.reason,'')),lower(args))>0
             ORDER BY p.id DESC LIMIT 10) history;
        SELECT d.* INTO delivery FROM channel_deliveries d JOIN jobs j ON j.id=d.job_id
            JOIN updates u USING(bot_id,update_id)
          WHERE d.channel_id=cfg.channel_id AND d.state='unknown' AND u.memory_id=cfg.space_id;
        IF FOUND THEN
            summary := 'Нужна сверка · /post verify '||delivery.version_id||E' ID_СООБЩЕНИЯ\n'||COALESCE(summary,'');
        END IF;
        RETURN jsonb_build_object('text',COALESCE(summary,'В архиве ничего не найдено.'));
    ELSIF kind='release' THEN
        SELECT p.* INTO v FROM post_versions p JOIN schedules s ON s.active_version=p.id
          JOIN schedule_runs r ON r.schedule_id=s.id AND r.planned_at=p.release_at
          WHERE r.job_id=run_id AND r.origin='clock' AND s.purpose='release' AND p.state='approved'
            AND p.space_id=cfg.space_id AND p.channel_id=cfg.channel_id AND p.release_at<=at_time;
        IF NOT FOUND THEN
            RETURN jsonb_build_object('text','Выпуск отменён или его версия устарела.');
        END IF;
        RETURN news_request(cfg,at_time,zone_used,'check',v.id);
    ELSIF kind='edition' OR (cmd='/post' AND args='new') THEN
        IF kind='edition' THEN
            IF cfg.paused OR NOT EXISTS (SELECT FROM schedules s JOIN schedule_runs r ON r.schedule_id=s.id
                WHERE s.id=cfg.schedule_id AND s.enabled AND s.purpose='edition' AND r.job_id=run_id
                  AND r.origin='clock' AND active_space(s) AND at_time-r.planned_at BETWEEN interval '0' AND s.late_limit) THEN
                RETURN jsonb_build_object('text','Выпуск пропущен. Пауза или расписание изменилось.');
            END IF;
            frequency := COALESCE(profile.per_week,7);
            IF extract(isodow FROM at_time AT TIME ZONE zone_used)>frequency THEN
                RETURN jsonb_build_object('text','Сегодня выпуск не запланирован по частоте редакции.');
            END IF;
        END IF;
        IF jsonb_array_length(news_feeds(cfg.space_id,cfg))=0 THEN
            RETURN jsonb_build_object('text','Выпуск пропущен. Разреши источник через /editor source и задай условия через /feed.');
        END IF;
        RETURN news_request(cfg,at_time,zone_used,'collect');
    END IF;

    IF kind='callback' THEN
        SELECT b.* INTO choice FROM buttons b JOIN topics t ON t.current_menu=b.job_id
          WHERE b.token::text=src.event->>'button' AND b.reserved_by=run_id AND b.used_at IS NULL
            AND b.expires_at>now() AND (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id);
        IF NOT FOUND OR choice.action NOT IN ('post_cancel','post_approve') THEN
            RETURN jsonb_build_object('text','Кнопка устарела.');
        END IF;
        args := CASE WHEN choice.action='post_cancel' THEN 'cancel' ELSE 'approve' END;
    ELSIF args LIKE 'verify %' THEN
        fields := regexp_match(args,'^verify ([0-9]{1,18}) ([0-9]{1,18})$');
        SELECT d.* INTO delivery FROM channel_deliveries d JOIN jobs j ON j.id=d.job_id
            JOIN updates u USING(bot_id,update_id)
          WHERE d.channel_id=cfg.channel_id AND d.state='unknown' AND u.memory_id=cfg.space_id
            AND d.version_id=fields[1]::bigint;
        IF NOT FOUND THEN
            RETURN jsonb_build_object('text','Укажи ID несверенной версии из /archive и ID сообщения.');
        END IF;
        RETURN jsonb_build_object('op','verify','id',delivery.version_id,'message_id',fields[2]::bigint,
            'caption_hash',encode(delivery.caption_hash,'hex'),'media',encode(delivery.image_hash,'hex'));
    END IF;
    SELECT * INTO v FROM post_versions WHERE space_id=cfg.space_id AND channel_id=cfg.channel_id
      AND state IN ('draft','approved','blocked') ORDER BY id DESC LIMIT 1 FOR UPDATE;
    IF NOT FOUND OR (kind='callback' AND (choice.selection->>'id')::bigint IS DISTINCT FROM v.id) THEN
        RETURN jsonb_build_object('text','Нет актуальной версии. Создать ручной выпуск — /post new.');
    END IF;
    IF args='approve' AND kind='callback' THEN
        IF zone_name IS NULL AND v.release_at>at_time THEN
            RETURN jsonb_build_object('text','Выбери /timezone перед отложенной отправкой.');
        END IF;
        RETURN decide_post(cfg,v.id,run_id,false,at_time,zone_used);
    ELSIF args='cancel' OR args LIKE 'reject %' THEN
        UPDATE schedules SET enabled=false WHERE purpose='release' AND active_version=v.id;
        UPDATE post_versions SET state=CASE WHEN args='cancel' THEN 'cancelled' ELSE 'rejected' END,
            reason=CASE WHEN args='cancel' THEN 'Отмена владельцем' ELSE left(substr(args,8),200) END
          WHERE id=v.id;
        RETURN jsonb_build_object('text','Выпуск отменён. Причина сохранена в /archive.');
    ELSIF args='' AND v.revision=cfg.revision AND v.state='draft' AND v.zone=zone_used THEN
        RETURN post_preview(v,cfg.mode<>'draft' AND NOT cfg.paused);
    ELSIF args='' AND v.state='approved' THEN
        RETURN jsonb_build_object('text','Выпуск одобрен. Изменить время — /post at ГГГГ-ММ-ДД ЧЧ:ММ. Отменить — /post cancel.');
    END IF;
    RETURN version_request(v,cfg,args,at_time);
END $$;

CREATE FUNCTION publication_step(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,req jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    cfg channel_policies;
    profile editorial_profiles;
    target bigint := (req->>'channel')::bigint;
    operation text := req->>'op';
    at_time timestamptz := publication_clock();
    zone_name text;
    v post_versions;
    stage text;
BEGIN
    -- A late receipt still belongs to the reserved operation after cancellation.
    IF operation='receipt' AND EXISTS (
        SELECT FROM channel_deliveries d JOIN jobs j ON j.id=d.job_id JOIN updates u USING(bot_id,update_id)
          WHERE d.job_id=p_job AND d.version_id=(req->>'id')::bigint AND d.channel_id=target
            AND j.bot_id=p_bot AND u.owner_id=p_owner) THEN
        RETURN publication_result(target,req);
    END IF;
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
       JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
       JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
       JOIN chat_profiles p ON p.bot_id=m.bot_id AND p.owner_id=m.owner_id AND p.profile->>'id'=m.provider_id::text
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now()
        AND (u.event->>'space' IS NULL OR u.event->>'space'=m.id::text) FOR UPDATE OF j,m;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('text','Контекст изменился. Открой проект заново.');
    END IF;
    INSERT INTO channel_policies(space_id,channel_id) VALUES(src.memory_id,target) ON CONFLICT DO NOTHING;
    SELECT * INTO STRICT cfg FROM channel_policies WHERE space_id=src.memory_id AND channel_id=target FOR UPDATE;
    SELECT zone INTO zone_name FROM schedule_settings WHERE bot_id=p_bot AND owner_id=p_owner;

    IF operation='start' THEN
        UPDATE updates SET memory_data=true WHERE bot_id=p_bot AND update_id=src.update_id;
        SELECT state INTO stage FROM channel_deliveries WHERE job_id=p_job;
        IF FOUND THEN
            RETURN jsonb_build_object('text','Отправка уже зарегистрирована · '||stage||'. Проверь /archive.');
        END IF;
        SELECT * INTO v FROM post_versions WHERE id=p_job;
        IF FOUND THEN
            RETURN post_preview(v,false);
        END IF;
        RETURN publication_start(src,cfg,p_job,at_time,zone_name);
    ELSIF operation='verified' THEN
        IF EXISTS (SELECT FROM channel_deliveries d JOIN jobs j ON j.id=d.job_id JOIN updates u USING(bot_id,update_id)
                   WHERE u.memory_id=cfg.space_id AND d.channel_id=target
                    AND d.version_id=(req->>'id')::bigint AND d.state='unknown') THEN
            RETURN publication_result(target,req);
        END IF;
    ELSIF operation='allowed' THEN
        RETURN jsonb_build_object('allowed',cfg.revision=(req->>'revision')::bigint
            AND req->'feeds'=news_feeds(cfg.space_id,cfg));
    ELSIF operation IN ('collect','check') THEN
        IF req->'feeds' IS DISTINCT FROM news_feeds(cfg.space_id,cfg) OR cfg.revision<>(req->>'revision')::bigint THEN
            RETURN jsonb_build_object('text','Источники или настройки изменились. Повтори проверку.');
        END IF;
        PERFORM record_news(cfg,p_job,req->'items',at_time,operation='check');
        IF operation='check' THEN
            RETURN reserve_publication(cfg,p_job,req,at_time,COALESCE(zone_name,'UTC'));
        END IF;
        SELECT * INTO STRICT profile FROM editorial_profiles WHERE space_id=cfg.space_id;
        RETURN prepare_edition(cfg,profile,p_job,(at_time AT TIME ZONE COALESCE(zone_name,'UTC'))::date,req->'failed');
    ELSIF operation='store' THEN
        RETURN store_edition(cfg,src,p_job,req,at_time,COALESCE(zone_name,'UTC'));
    ELSIF operation='approve' AND src.event->>'kind'='edition' THEN
        RETURN decide_post(cfg,p_job,p_job,true,at_time,COALESCE(zone_name,'UTC'));
    END IF;
    RETURN jsonb_build_object('text','Действие недоступно.');
END $$;

ALTER FUNCTION schedule_command(updates,timestamptz,integer) RENAME TO before_publication_schedule;
CREATE FUNCTION schedule_command(src updates,at_time timestamptz,p_limit integer)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    fields text[] := regexp_split_to_array(src.event->>'text',' +');
BEGIN
    IF fields[1] IN ('/run','/snooze','/unschedule') AND EXISTS (
        SELECT FROM schedules s WHERE s.id::text=fields[2] AND s.purpose='release'
            AND s.space_id=src.memory_id AND s.enabled) THEN
        RETURN 'Меняй время или отменяй одобренный выпуск через /post at и /post cancel.';
    END IF;
    RETURN before_publication_schedule(src,at_time,p_limit);
END $$;

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_news;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_news();
    DELETE FROM news_observations n WHERE checked_at<publication_clock()-interval '30 days'
        AND NOT EXISTS (SELECT FROM post_versions WHERE observation_id=n.id);
END $$;

CREATE OR REPLACE FUNCTION office_report(src updates,p_job bigint,weekly boolean,fixture boolean,checked bigint[])
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    tz text := COALESCE((SELECT zone FROM schedule_settings WHERE bot_id=src.bot_id AND owner_id=src.owner_id),'UTC');
    local_now timestamp := now() AT TIME ZONE tz;
    first_day date := local_now::date-CASE WHEN weekly THEN 6 ELSE 0 END;
    counts integer[];
    lines text[];
    details text[];
    failed text;
    costs text;
    result jsonb;
BEGIN
    SELECT CASE WHEN count(cost_microusd)=0 THEN 'нет данных'
           ELSE round(sum(cost_microusd)/1000000::numeric,6)||' USD'||
              CASE WHEN bool_or(estimated) THEN ' (оценка)' ELSE '' END END||
           format(' · учтено %s из %s',count(cost_microusd),count(*))
      INTO costs FROM model_usage mu JOIN jobs j ON j.id=mu.job_id JOIN updates u USING(bot_id,update_id)
      WHERE u.memory_id=src.memory_id AND mu.started_at>=first_day::timestamp AT TIME ZONE tz AND mu.started_at<=now();

    SELECT ARRAY[count(*) FILTER(WHERE stage='idea'),count(*) FILTER(WHERE stage='planned'),
                 count(*) FILTER(WHERE stage='doing'),count(*) FILTER(WHERE stage='done')],
           string_agg(DISTINCT service,', ') FILTER(WHERE NOT job_id=ANY(checked)),
           array_agg(format('%s · %s · %s · %s · %s · %s',service,task_key,fields[2],
                    stage_label(stage),fields[5],fields[6])||
                    CASE WHEN NOT job_id=ANY(checked) THEN ' (без сверки)' ELSE '' END ORDER BY job_id)
        INTO counts,failed,details FROM work_items WHERE space_id=src.memory_id AND service<>'calendar';

    lines := ARRAY[
        CASE WHEN fixture THEN 'Демо · ' ELSE '' END||CASE WHEN weekly THEN 'Недельный обзор' ELSE 'Дневной отчёт' END||
            ' · текущий проект',
        first_day::text||' 00:00 — '||to_char(local_now,'YYYY-MM-DD HH24:MI:SS')||' '||tz,
        'Расчёт '||to_char(now() AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI:SS')||' UTC · покрытие неполное',
        'Модели (Atlas) — '||costs,
        'Сервисы, курс RUB — нет данных',
        'Публикации (эмулятор) — '||(SELECT count(*) FROM channel_deliveries d
            JOIN post_versions p ON p.id=d.version_id WHERE p.space_id=src.memory_id AND d.state='sent'
              AND d.checked_at>=first_day::timestamp AT TIME ZONE tz AND d.checked_at<=now()),
        'Аудитория канала, стратегии — нет данных',
        format('Доски на момент расчёта · Идеи %s · Запланировано %s · В работе %s · Готово %s',
               counts[1],counts[2],counts[3],counts[4]),
        'Предложения (Atlas), открыто — '||(SELECT count(*) FROM ideas WHERE space_id=src.memory_id AND state='open'),
        CASE WHEN failed IS NULL THEN 'Источники — журнал Atlas и подключённые доски'
             ELSE 'Не удалось сверить '||failed||' · показаны последние известные стадии' END
    ];
    result := jsonb_build_object('lines',lines,'details',COALESCE(details,'{}'::text[]),'counts',counts,
        'from',first_day::timestamp AT TIME ZONE tz,'calculated_at',now(),'zone',tz);
    INSERT INTO report_snapshots(job_id,space_id,data) VALUES (p_job,src.memory_id,result)
        ON CONFLICT DO NOTHING;
    RETURN (SELECT data FROM report_snapshots WHERE job_id=p_job AND space_id=src.memory_id);
END $$;

INSERT INTO atlas_migrations(version) VALUES (18);
\endif
COMMIT;
