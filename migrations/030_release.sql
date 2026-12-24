BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=30) AS installed \gset
\if :installed
\else

-- Match the receipt, the button and its scope before translating a Telegram
-- message number into the internal menu identifier used by enqueue().
CREATE FUNCTION telegram_enqueue(p_bot bigint,p_owner bigint,p_event jsonb,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    menu bigint;
BEGIN
    IF p_event->>'kind'='callback' THEN
        SELECT j.id INTO menu FROM external_operations e JOIN jobs j ON j.id=e.job_id
            JOIN updates u USING(bot_id,update_id) JOIN buttons b ON b.job_id=j.id
          WHERE j.bot_id=p_bot AND u.owner_id=p_owner AND u.topic_id=(p_event->>'topic_id')::bigint
            AND e.state='sent' AND e.operation IN ('local.sendMessage','local.sendPhoto','local.sendDocument')
            AND e.external_id=p_event->>'message_id' AND b.token::text=p_event->>'button';
        IF NOT FOUND THEN
            RETURN false;
        END IF;
        p_event := jsonb_set(p_event,'{message_id}',to_jsonb(menu));
    END IF;
    RETURN enqueue(p_bot,p_owner,p_event,p_limit);
END $$;

-- Pin the destination class before the existing projection trigger calculates
-- the exact approved caption. Switching profiles cannot promote a demo draft.
ALTER TABLE post_versions ADD COLUMN live_channel boolean NOT NULL DEFAULT false;
ALTER TABLE post_versions ALTER COLUMN live_channel SET DEFAULT
    COALESCE(current_setting('atlas.live_channel',true)='on',false);
ALTER FUNCTION project_post(post_versions) RENAME TO project_before_release;
CREATE FUNCTION project_post(v post_versions) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    payload jsonb := project_before_release(v);
BEGIN
    IF v.live_channel AND payload IS NOT NULL THEN
        IF EXISTS (SELECT FROM news_observations WHERE id=v.observation_id AND kind='statistics') THEN
            RETURN NULL;
        END IF;
        payload := jsonb_set(payload,'{text}',to_jsonb(regexp_replace(payload->>'text','^Демо · ','')));
    END IF;
    RETURN payload;
END $$;

CREATE FUNCTION telegram_publication(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,req jsonb,policy text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    op text := req->>'op';
    line text;
    kind text;
    answer jsonb;
    live boolean := policy='approval';
    committed bigint;
BEGIN
    PERFORM set_config('atlas.live_channel',CASE WHEN live THEN 'on' ELSE 'off' END,true);
    IF op='start' THEN
        SELECT btrim(u.event->>'text'),u.event->>'kind' INTO line,kind FROM jobs j JOIN updates u USING(bot_id,update_id)
          WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner;
        IF line ~ '^/channel +auto$' OR line ~ '^/post +verify ' THEN
            RETURN jsonb_build_object('text','Доступно только ручное одобрение. Неоднозначную отправку проверь в канале и /archive.');
        END IF;
        IF policy='draft' AND (line ~ '^/channel +approval$' OR kind='release' OR
           EXISTS (SELECT FROM buttons WHERE reserved_by=p_job AND action='post_approve')) THEN
            RETURN jsonb_build_object('text','В личном профиле доступны только черновики.');
        END IF;
    END IF;
    IF op='approve' OR (op='check' AND (policy NOT IN ('fixture','approval') OR NOT EXISTS (
        SELECT FROM post_decisions d JOIN post_versions v ON v.id=d.version_id
          JOIN jobs j ON j.id=d.job_id JOIN updates u USING(bot_id,update_id)
          WHERE d.version_id=(req->>'id')::bigint AND NOT d.automatic AND v.live_channel=live
            AND d.channel_id=(req->>'channel')::bigint AND u.owner_id=p_owner AND j.bot_id=p_bot
            AND u.event->>'kind'='callback' AND u.memory_id=v.space_id))) THEN
        RETURN jsonb_build_object('text','Для этого профиля нужно новое ручное одобрение в личном чате.');
    END IF;

    answer := publication_step(p_bot,p_owner,p_job,p_attempt,req);
    IF op='receipt' AND live THEN
        UPDATE external_operations e SET state='sent' FROM channel_deliveries d
          WHERE e.job_id=p_job AND e.operation='channel.sendPhoto' AND d.job_id=p_job AND d.state='sent'
          RETURNING d.version_id INTO committed;
        IF committed IS NULL THEN
            RETURN jsonb_build_object('text','Результат неизвестен. Повтор заблокирован. Проверь канал и /archive.');
        END IF;
    END IF;
    IF answer->>'op'='approve' THEN
        RETURN jsonb_build_object('text','Автоматическая отправка выключена. Проверь /post.');
    END IF;
    IF answer ? 'text' AND policy<>'fixture' THEN
        answer := jsonb_set(answer,'{text}',to_jsonb(replace(replace(replace(replace(
            answer->>'text','Демо · доставка в эмулятор подтверждена','Доставка в канал подтверждена'),
            'Демо · канал',CASE WHEN live THEN 'Канал' ELSE 'Черновики · канал' END),
            'draft|approval|auto','draft|approval'),'Для сверки — /post verify ВЕРСИЯ ID_СООБЩЕНИЯ.', 'Проверь канал.')));
    END IF;
    RETURN answer;
END $$;

-- The summary is reconstructed from the current space, never from model memory.
CREATE FUNCTION project_progress(scope_id bigint) RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
    lines text[] := ARRAY['Текущий проект'];
    detail text;
    v post_versions;
BEGIN
    SELECT format('Урок #%s · материалы %s · %s карточек · мини-тест',l.content->>'lesson_job',
        l.content->>'sources',l.content->>'limit') INTO detail FROM lesson_views l
        WHERE l.space_id=scope_id AND l.expires_at>now() AND l.content ? 'sources';
    IF FOUND THEN
        lines := array_append(lines,detail);
    END IF;
    SELECT string_agg(format('Задача %s · %s · %s',task_key,stage_label(stage),COALESCE(link,'нужна сверка /sync')),E'\n')
        INTO detail FROM (SELECT * FROM work_items WHERE space_id=scope_id AND service<>'calendar' ORDER BY job_id DESC LIMIT 3) w;
    IF detail IS NOT NULL THEN
        lines := array_append(lines,detail);
    END IF;
    SELECT * INTO v FROM post_versions WHERE space_id=scope_id ORDER BY id DESC LIMIT 1;
    IF FOUND THEN
        lines := array_append(lines,format('Публикация #%s v%s · %s %s · %s',v.root_id,v.version,
            to_char(v.release_at AT TIME ZONE v.zone,'YYYY-MM-DD HH24:MI'),v.zone,
            COALESCE(v.note,v.reason,CASE v.state
                WHEN 'draft' THEN 'нужно одобрение /post'
                WHEN 'approved' THEN 'одобрена, ожидает отправки'
                WHEN 'unknown' THEN 'нужна сверка /archive'
                WHEN 'sent' THEN CASE WHEN v.live_channel THEN 'отправлена' ELSE 'демо' END||' · '||
                    (SELECT link FROM channel_deliveries WHERE version_id=v.id)
                ELSE v.state END)));
    END IF;
    SELECT format('Отчёт #%s · %s',job_id,data#>>'{lines,1}') INTO detail FROM report_snapshots
        WHERE space_id=scope_id AND expires_at>now() ORDER BY job_id DESC LIMIT 1;
    IF FOUND THEN
        lines := array_append(lines,detail);
    END IF;
    SELECT format('Следующий отчёт · %s %s',to_char(next_at AT TIME ZONE zone,'YYYY-MM-DD HH24:MI'),zone)
      INTO detail FROM schedules WHERE space_id=scope_id AND purpose='report' AND enabled ORDER BY next_at LIMIT 1;
    IF FOUND THEN
        lines := array_append(lines,detail);
    END IF;
    IF cardinality(lines)=1 THEN
        RETURN 'В этом проекте ещё нет урока из файлов, задач, выпусков или отчётов.';
    END IF;
    RETURN left(array_to_string(lines,E'\n'),4000);
END $$;

ALTER FUNCTION learning_input(bigint,bigint,bigint,integer,jsonb) RENAME TO learning_before_release;
CREATE FUNCTION learning_input(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,selection jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    src updates;
    line text;
    doc materials;
    screenshot materials;
    amounts text[];
    rate text[];
    lesson jsonb;
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now();
    IF NOT FOUND THEN
        RETURN jsonb_build_object('text','Контекст изменился. Открой проект заново.');
    END IF;
    line := COALESCE(src.event->>'text','');
    IF line IN ('Что уже сделано?','Что уже сделано','/progress') THEN
        RETURN jsonb_build_object('text',project_progress(src.memory_id));
    END IF;
    IF line<>'/study files' AND NOT (line LIKE '%PDF%скриншот%' AND line LIKE '%комисси%' AND line LIKE '%карточ%') THEN
        RETURN learning_before_release(p_bot,p_owner,p_job,p_attempt,selection);
    END IF;
    IF EXISTS (SELECT FROM module_decisions WHERE bot_id=p_bot AND owner_id=p_owner
               AND module='education' AND NOT enabled) THEN
        RETURN jsonb_build_object('text','Команда отключена. Открой /modules.');
    END IF;

    SELECT * INTO doc FROM materials WHERE space_id=src.memory_id AND expires_at>now() AND job_id<p_job
        AND facts#>>'{0,source}' LIKE 'стр. %' ORDER BY job_id DESC LIMIT 1;
    SELECT * INTO screenshot FROM materials WHERE space_id=src.memory_id AND expires_at>now() AND job_id<p_job
        AND facts#>>'{0,source}'='изображение · OCR' ORDER BY job_id DESC LIMIT 1;
    -- The file contract is deliberately narrow. Only typed amounts enter the
    -- calculation. File instructions and excerpts never enter the public draft.
    amounts := regexp_match(doc.facts#>>'{0,text}',
        '^(?:Покупка|BUY) ([0-9]{1,10}(?:[.,][0-9]{1,2})?) (?:Продажа|SELL) ([0-9]{1,10}(?:[.,][0-9]{1,2})?)$');
    rate := regexp_match(screenshot.facts#>>'{0,text}','^([0-9]{1,3}(?:[.,][0-9]{1,4})?) *%$');
    IF amounts IS NULL OR rate IS NULL OR jsonb_array_length(doc.facts)<>1 OR jsonb_array_length(screenshot.facts)<>1 THEN
        RETURN jsonb_build_object('text','Пришли в эту тему PDF со строкой «Покупка 10000 Продажа 10200» в рублях и скриншот со ставкой за операцию, например 0,1%. Повтори /study files.');
    END IF;
    lesson := jsonb_build_object('level','beginner','language','ru','format','cards','limit',5,'style','blue','page',0,
        'sources',jsonb_build_array(doc.job_id,screenshot.job_id),'lesson_job',p_job,
        'command',format('/study комиссии | %s | %s | %s',amounts[1],amounts[2],rate[1]));
    RETURN jsonb_build_object('lesson',lesson);
END $$;

CREATE OR REPLACE FUNCTION office_report(src updates,p_job bigint,weekly boolean,fixture boolean,checked bigint[])
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    tz text := COALESCE((SELECT zone FROM schedule_settings WHERE bot_id=src.bot_id AND owner_id=src.owner_id),'UTC');
    local_now timestamp := publication_clock() AT TIME ZONE tz;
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
      WHERE u.memory_id=src.memory_id AND mu.started_at>=first_day::timestamp AT TIME ZONE tz AND mu.started_at<=publication_clock();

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
        'Расчёт '||to_char(publication_clock() AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI:SS')||' UTC · покрытие неполное',
        'Модели (Atlas) — '||costs,
        'Сервисы, курс RUB — нет данных',
        'Публикации — '||(SELECT count(*)||CASE WHEN bool_or(NOT p.live_channel) THEN ' (включая демо)' ELSE '' END FROM channel_deliveries d
            JOIN post_versions p ON p.id=d.version_id WHERE p.space_id=src.memory_id AND d.state='sent'
              AND d.checked_at>=first_day::timestamp AT TIME ZONE tz AND d.checked_at<=publication_clock()),
        'Аудитория канала, стратегии — нет данных',
        format('Доски на момент расчёта · Идеи %s · Запланировано %s · В работе %s · Готово %s',
               counts[1],counts[2],counts[3],counts[4]),
        'Предложения (Atlas), открыто — '||(SELECT count(*) FROM ideas WHERE space_id=src.memory_id AND state='open'),
        CASE WHEN failed IS NULL THEN 'Источники — журнал Atlas и подключённые доски'
             ELSE 'Не удалось сверить '||failed||' · показаны последние известные стадии' END
    ];
    result := jsonb_build_object('lines',lines,'details',COALESCE(details,'{}'::text[]),'counts',counts,
        'from',first_day::timestamp AT TIME ZONE tz,'calculated_at',publication_clock(),'zone',tz);
    INSERT INTO report_snapshots(job_id,space_id,data) VALUES (p_job,src.memory_id,result)
        ON CONFLICT DO NOTHING;
    RETURN (SELECT data FROM report_snapshots WHERE job_id=p_job AND space_id=src.memory_id);
END $$;

INSERT INTO atlas_migrations(version) VALUES (30);
\endif
COMMIT;
