ALTER FUNCTION assistant_command(jsonb) RENAME TO command_before_studio;
CREATE FUNCTION assistant_command(d jsonb) RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE WHEN d='{"action":"studio"}' THEN '/studio' ELSE command_before_studio(d) END
$$;

-- Only the menu can be opened by a model. Creation and edits here are literal owner input.
CREATE FUNCTION studio_intent(line text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE
        WHEN t ~ '^((накидай|предложи) (пять|5) идей( на сегодня)?|идеи для ролика)$' THEN 'ideas'
        WHEN t ~ '^каждый будний день к 09:00 предлагай ролик' THEN 'schedule'
        WHEN t='хочу выбрать сам' THEN 'samples'
        WHEN t ~ '^(что с роликом|статус ролика)$' THEN 'status'
        WHEN t IN ('стоп','останови ролик') THEN 'cancel'
        WHEN t IN ('продолжи','продолжи ролик') THEN 'resume'
        WHEN t ~ '^(оставь все, )?замени первые (две|2) секунды' THEN 'opening'
        WHEN t IN ('убери голос','без диктора','смени музыку','замени музыку') THEN 'music'
        WHEN t IN ('убери звук','без звука') THEN 'silent'
        WHEN t IN ('верни предыдущий','верни предыдущую версию') THEN 'undo'
        WHEN t ~ '^исправь суммы (ledger )?[0-9]' THEN 'correct '||regexp_replace(t,'^исправь суммы (ledger )?','')
        WHEN t ~ '^(сделай|создай|собери|подготовь).{0,55}(ролик|шортс|shorts|видео)' THEN line
    END FROM (SELECT owner_lower(btrim(line,' .!?')) AS t) x
$$;

ALTER FUNCTION enqueue(bigint,bigint,jsonb,integer) RENAME TO enqueue_before_studio;
CREATE FUNCTION enqueue(p_bot bigint,p_owner bigint,p_event jsonb,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    op text;
    active boolean;
    topic bigint := (p_event->>'topic_id')::bigint;
BEGIN
    IF current_setting('atlas.studio',true)='on' AND p_event->>'kind' IN ('text','assistant','cancel')
       AND NOT p_event ?| ARRAY['file_id','prompt_id','studio_version'] THEN
        op := CASE WHEN p_event->>'kind'='cancel' THEN 'cancel' ELSE studio_intent(p_event->>'text') END;
        IF split_part(op,' ',1) IN ('cancel','resume','music','silent','undo','opening','samples','correct') THEN
            SELECT EXISTS (SELECT FROM studio_current p JOIN studio_versions v ON v.project_id=p.id
                JOIN studio_renders r ON r.version_id=v.id WHERE (p.bot_id,p.owner_id,p.topic_id)=(p_bot,p_owner,topic)
                  AND v.expires_at>now() AND (op<>'cancel' OR r.state IN ('queued','planning','validating','rendering','checking')))
                INTO active;
            IF NOT active OR (p_event->>'kind'='cancel' AND EXISTS (
                SELECT FROM jobs j JOIN updates u USING(bot_id,update_id)
                 WHERE (j.bot_id,u.owner_id,u.topic_id)=(p_bot,p_owner,topic) AND NOT j.fast
                  AND j.state IN ('queued','running','retry_wait','waiting_approval')
                  AND NOT u.event ? 'studio_version')) THEN
                op := NULL;
            END IF;
        END IF;
        IF op IS NOT NULL THEN
            p_event := p_event||jsonb_build_object('kind','text','text','/studio '||op);
        END IF;
    END IF;
    IF NOT enqueue_before_studio(p_bot,p_owner,p_event,p_limit) THEN
        RETURN false;
    END IF;
    IF p_event->>'text' IN ('/studio cancel','/studio status') THEN
        UPDATE jobs SET fast=true WHERE bot_id=p_bot AND update_id=(p_event->>'update_id')::bigint AND state='queued';
    END IF;
    RETURN true;
END $$;

CREATE FUNCTION studio_menu(src updates,jid bigint,live boolean) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    args text := btrim(substr(src.event->>'text',9));
    op text := COALESCE(NULLIF(split_part(args,' ',1),''),'home');
    arg text;
    vid bigint;
    selected jsonb;
    v studio_versions;
    prior studio_versions;
    r studio_renders;
    options studio_settings;
    snapshot jsonb;
    spec jsonb;
    item jsonb;
    body text;
    keys jsonb;
    zone_name text;
    pending integer;
BEGIN
    IF NOT studio_enabled(src.bot_id,src.owner_id) THEN
        RETURN '{"text":"Atlas Studio отключена. Проверь модуль через /preview studio 7 10000 3 30000."}';
    END IF;
    PERFORM 1 FROM memory_spaces m JOIN topics t USING(bot_id,owner_id,topic_id,project)
        JOIN chat_profiles c ON (c.bot_id,c.owner_id,c.revision)=(m.bot_id,m.owner_id,src.profile_revision)
        WHERE (m.id,m.generation,m.bot_id,m.owner_id,m.topic_id)=
          (src.memory_id,src.memory_generation,src.bot_id,src.owner_id,src.topic_id)
          AND c.profile->>'id'=m.provider_id::text FOR UPDATE OF t,m FOR SHARE OF c;
    IF NOT FOUND THEN
        RETURN '{"text":"Открой /start и подключи профиль в этом проекте."}';
    END IF;
    IF src.event->>'kind'='callback' THEN
        SELECT k.selection INTO selected FROM buttons k JOIN topics t ON k.job_id=t.current_menu
            JOIN jobs j ON j.id=k.job_id JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
            WHERE k.token::text=src.event->>'button' AND k.action='studio' AND k.used_at IS NULL
              AND (k.reserved_by IS NULL OR k.reserved_by=jid) AND k.expires_at>clock_timestamp()
              AND k.job_id=(src.event->>'message_id')::bigint
              AND (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
              AND (u.memory_id,u.memory_generation,u.profile_revision)=(src.memory_id,src.memory_generation,src.profile_revision);
        IF NOT FOUND THEN
            RETURN '{"text":"Кнопка устарела. Открой /studio."}';
        END IF;
        op := COALESCE(selected->>'op','home');
        arg := selected->>'arg';
        vid := (selected->>'version')::bigint;
    ELSIF src.update_id<0 THEN
        vid := (src.event->>'studio_version')::bigint;
        arg := src.event->>'studio_arg';
    ELSIF src.event ? 'reply_to' AND op IN ('undo','opening','music','speech','silent','edit','show','status','samples','correct') THEN
        arg := btrim(substr(args,length(op)+1));
        SELECT y.version_id INTO vid FROM external_operations e JOIN jobs j ON j.id=e.job_id
            JOIN updates u USING(bot_id,update_id)
            JOIN outbox x ON x.job_id=e.job_id AND x.kind=e.operation
            JOIN studio_renders y ON y.artifact::text=x.payload#>>'{studio,artifact}'
          WHERE (u.memory_id,u.memory_generation,u.profile_revision)=(src.memory_id,src.memory_generation,src.profile_revision)
          AND e.operation='local.sendVideo' AND e.state IN ('sent','simulated') AND e.external_id=src.event->>'reply_to';
        IF NOT FOUND THEN
            RETURN '{"text":"Не удалось определить версию. Выбери её в /studio archive."}';
        END IF;
    ELSE
        arg := btrim(substr(args,length(op)+1));
        IF op='at' THEN
            IF arg !~ '^[1-9][0-9]{0,17} [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}$' THEN
                RETURN '{"text":"Укажи номер работы, дату и местное время. Формат /studio at НОМЕР ГГГГ-ММ-ДД ЧЧ:ММ. Перед отправкой потребуется подтверждение."}';
            END IF;
            vid := split_part(arg,' ',1)::bigint;
            arg := right(arg,16);
        ELSIF op IN ('show','status','cancel','resume') AND arg ~ '^[0-9]{1,18}$' THEN
            vid := arg::bigint;
        END IF;
    END IF;
    INSERT INTO studio_settings(space_id,profile_revision) VALUES(src.memory_id,src.profile_revision)
        ON CONFLICT(space_id) DO UPDATE SET profile_revision=excluded.profile_revision,
            audio=DEFAULT,seconds=DEFAULT,scheduled=false,zone=NULL,last_day=NULL,feedback='{}'
        WHERE studio_settings.profile_revision<>excluded.profile_revision;
    SELECT * INTO STRICT options FROM studio_settings
        WHERE (space_id,profile_revision)=(src.memory_id,src.profile_revision);
    IF src.update_id<0 AND src.event->'studio_schedule'='true' AND NOT options.scheduled THEN
        RETURN '{"text":"Расписание Studio отключено."}';
    END IF;
    IF op='verify' THEN
        RETURN studio_reconcile(src,jid,live,arg);
    END IF;
    IF op IN ('deliver','approve') OR (op='approve_at' AND selected IS NULL) THEN
        RETURN '{"text":"Сначала посмотри видео и подтверди выпуск кнопкой в редакции."}';
    END IF;
    IF vid IS NULL AND op IN ('status','cancel') THEN
        SELECT count(*),max(x.id) INTO pending,vid FROM studio_versions x JOIN studio_current p ON p.id=x.project_id
          JOIN studio_renders y ON y.version_id=x.id WHERE p.space_id=src.memory_id AND y.state IN
            ('queued','planning','validating','rendering','checking');
        IF pending>1 THEN
            RETURN studio_archive(src.memory_id,0);
        END IF;
    END IF;
    SELECT x.* INTO v FROM studio_versions x JOIN studio_current p ON p.id=x.project_id
        WHERE p.space_id=src.memory_id AND x.expires_at>now() AND (vid IS NULL OR x.id=vid)
        ORDER BY x.id DESC LIMIT 1;
    IF vid IS NOT NULL AND v.id IS NULL THEN
        RETURN '{"text":"Версия недоступна в этой теме."}';
    END IF;
    SELECT * INTO r FROM studio_renders WHERE version_id=v.id;
    IF op='home' THEN
        RETURN studio_home(v.id);
    ELSIF op='create' THEN
        RETURN jsonb_build_object('text','Выбери учебный пример или опиши ролик своими словами.',
          'buttons',jsonb_build_array(studio_key('20 удвоений рубля','new',NULL,'coins'),
          studio_key('Семь побед и убыток','new',NULL,'ledger_demo'),studio_key('Проверка ИИ','new',NULL,'audit'),
          studio_key('Повтор платежа','new',NULL,'receipt'),studio_key('Будущее графика','new',NULL,'chart'),
          studio_key('Сравнить башни','new',NULL,'towers'),studio_key('Поток комиссий','new',NULL,'pipe')));
    ELSIF op='from' THEN
        RETURN jsonb_build_object('text','Выбери источник или ответь на сообщение «Сделай из этого ролик». В кадр попадёт только учебный пример.',
            'buttons',jsonb_build_array(studio_key('Черновик','source',NULL,'post'),studio_key('Урок','source',NULL,'lesson'),
                studio_key('Материал','source',NULL,'material'),studio_key('Новость','source',NULL,'news')));
    ELSIF op='archive' THEN
        RETURN studio_archive(src.memory_id,CASE WHEN selected IS NOT NULL THEN COALESCE(arg::int,0) ELSE 0 END);
    ELSIF op='platforms' THEN
        RETURN studio_platforms_page(src,jid,v,r,COALESCE(arg,''));
    ELSIF op='metrics' THEN
        RETURN studio_metrics_page(src,COALESCE(arg,''));
    ELSIF op='audio' THEN
        RETURN '{"text":"Ответь на нужное полное видео документом WAV, OGG или FLAC с подписью /studio audio. До 30 секунд. Используй свою запись или разрешённую музыку. При публикации её услышит весь канал."}';
    ELSIF op='settings' THEN
        IF arg IN ('speech','music','silent') THEN
            UPDATE studio_settings SET audio=arg
                WHERE (space_id,profile_revision)=(src.memory_id,src.profile_revision) RETURNING * INTO options;
        END IF;
        RETURN jsonb_build_object('text',format('Русский · %s с · %s. Для другой длительности укажи от 8 до 30 секунд в запросе.',
            options.seconds,CASE options.audio WHEN 'silent' THEN 'без звука' WHEN 'speech' THEN 'диктор' ELSE 'музыка' END),
            'buttons',jsonb_build_array(studio_key('Музыка','settings',NULL,'music'),studio_key('Без звука','settings',NULL,'silent'),
              studio_key('Диктор','settings',NULL,'speech')));
    ELSIF op='schedule' THEN
        SELECT zone INTO zone_name FROM schedule_settings WHERE (bot_id,owner_id)=(src.bot_id,src.owner_id);
        IF zone_name IS NULL THEN
            RETURN '{"text":"Сначала задай часовой пояс, например /timezone Asia/Yekaterinburg."}';
        END IF;
        IF selected IS NOT NULL AND arg IN ('on','off') AND selected->>'zone'=zone_name THEN
            UPDATE studio_settings SET scheduled=arg='on',zone=zone_name
                WHERE (space_id,profile_revision)=(src.memory_id,src.profile_revision) RETURNING * INTO options;
        END IF;
        RETURN jsonb_build_object('text',format('По будням в 09:00 · %s · один список идей о сделках в личный чат. Без платных вызовов и публикации. %s',
            zone_name,CASE WHEN options.scheduled AND options.zone=zone_name THEN 'Включено' ELSE 'Выключено' END),
            'buttons',jsonb_build_array(jsonb_set(studio_key('Включить','schedule',NULL,'on'),'{selection,zone}',to_jsonb(zone_name)),
                                        jsonb_set(studio_key('Выключить','schedule',NULL,'off'),'{selection,zone}',to_jsonb(zone_name))));
    ELSIF op='ideas' AND vid IS NOT NULL THEN
        RETURN studio_options(v);
    ELSIF op='ideas' OR op='new' OR op='source' OR op NOT IN
        ('show','edit','feedback','status','cancel','resume','info','review','shelve','notice','progress','samples','sample',
         'download','pick','opening','music','silent','speech','undo','at','approve_at','correct','numbers') THEN
        snapshot := studio_source(src,jid,CASE WHEN op='source' THEN arg END);
        body := CASE WHEN op='ideas' OR arg='ledger_demo' THEN 'сделки' WHEN op='new' THEN arg
            WHEN src.event ? 'reply_to' OR op='source' THEN snapshot->>'topic' ELSE args END;
        spec := studio_brief(body,options);
        IF op='ideas' THEN
            spec := spec||'{"auto":false}';
        END IF;
        RETURN studio_queue(src,jid,CASE WHEN op='ideas' THEN 'ideas' ELSE 'master' END,
                            snapshot,spec,NULL,CASE WHEN op='ideas' THEN 'ideas' ELSE 'create' END);
    END IF;
    IF v.id IS NULL THEN
        RETURN studio_home();
    END IF;
    IF op='show' AND r.state='ready' AND r.mode='ideas' THEN
        RETURN studio_options(v);
    ELSIF op IN ('show','download') AND r.state='ready' AND r.mode<>'ideas' THEN
        RETURN jsonb_build_object('text',studio_state(v,r),'studio_card',v.id,'download',op='download');
    ELSIF op='cancel' THEN
        UPDATE studio_renders SET state='cancelled',lease_until=NULL,detail='Остановлено владельцем'
          WHERE version_id=v.id AND state IN ('queued','planning','validating','rendering','checking');
        UPDATE studio_releases SET state='revoked' WHERE version_id=v.id AND state IN ('approved','scheduled','awaiting_approval');
        IF EXISTS (SELECT FROM studio_releases WHERE version_id=v.id AND state IN ('sending','unknown','published')) THEN
            RETURN studio_archive(src.memory_id,0);
        END IF;
        RETURN jsonb_build_object('text','Новые действия остановлены. Сохранённые ролики остались в истории.',
            'buttons',jsonb_build_array(studio_key('Продолжить','resume',v.id),studio_key('История','archive')));
    ELSIF op='shelve' THEN
        UPDATE studio_releases SET state='revoked' WHERE version_id=v.id AND state IN ('awaiting_approval','scheduled');
        IF EXISTS (SELECT FROM studio_releases WHERE version_id=v.id AND state IN ('sending','unknown','published')) THEN
            RETURN studio_archive(src.memory_id,0);
        END IF;
        RETURN '{"text":"Оставил в истории. Публикация не назначена."}';
    ELSIF op='review' THEN
        RETURN studio_review(src,v,r,live);
    ELSIF op='at' THEN
        RETURN studio_review(src,v,r,live,arg);
    ELSIF op='approve_at' THEN
        RETURN studio_schedule_release(src,jid,live,v,r,arg);
    ELSIF op='progress' THEN
        RETURN jsonb_build_object('text',studio_state(v,r));
    ELSIF op IN ('show','notice','status') OR (r.state<>'ready' AND op<>'resume') THEN
        RETURN jsonb_build_object('text',studio_state(v,r),'buttons',jsonb_build_array(
            studio_key('Открыть','show',v.id),studio_key('Стоп','cancel',v.id),studio_key('Продолжить','resume',v.id)));
    ELSIF op='info' THEN
        SELECT source INTO snapshot FROM studio_projects WHERE id=v.project_id;
        RETURN jsonb_build_object('text',format(E'%s\n\nИсточник · %s №%s. Учебная симуляция.\nСборка · %s с. Размер · %s байт. Вызовов модели · 0.',
            v.result#>>'{plan,caption}',CASE WHEN v.brief->>'source'=snapshot->>'ref' THEN snapshot->>'kind'
                ELSE 'уточнение владельца' END,v.brief->>'source',v.result#>>'{usage,total_s}',v.result#>>'{manifest,bytes}'),
            'buttons',jsonb_build_array(studio_key('Площадки','platforms',v.id),studio_key('История','archive')));
    ELSIF op='feedback' THEN
        IF arg IN ('boring','repeat','like_opening','too_much_text') AND v.result IS NOT NULL THEN
            IF NOT options.feedback ? (v.result#>>'{plan,fingerprint}') AND
               (SELECT count(*) FROM jsonb_object_keys(options.feedback))>=60 THEN
                RETURN '{"text":"Сохранено 60 оценок. Для замены набора открой /studio metrics reset."}';
            END IF;
            UPDATE studio_settings SET feedback=feedback||jsonb_build_object(v.result#>>'{plan,fingerprint}',arg)
              WHERE (space_id,profile_revision)=(src.memory_id,src.profile_revision);
            RETURN '{"text":"Учту в следующих постановках."}';
        END IF;
        RETURN jsonb_build_object('text','Что изменить в следующем ролике?','buttons',jsonb_build_array(
            studio_key('Скучно','feedback',v.id,'boring'),studio_key('Повтор','feedback',v.id,'repeat'),
            studio_key('Нравится начало','feedback',v.id,'like_opening'),studio_key('Много текста','feedback',v.id,'too_much_text')));
    ELSIF op='numbers' THEN
        RETURN jsonb_build_object('text',format(E'Ответь на нужное видео командой /studio correct 7 10000 3 30000.\nЧисло выигрышей, сумма каждого в копейках, число потерь, сумма каждой в копейках. Сейчас открыта версия №%s.',v.id));
    ELSIF op='edit' THEN
        RETURN jsonb_build_object('text','Создам новую версию. Исходная останется в истории.',
            'buttons',jsonb_build_array(studio_key('Заменить начало','opening',v.id),studio_key('Сменить музыку','music',v.id),
             studio_key('Без звука','silent',v.id),studio_key('Добавить голос','speech',v.id),studio_key('Вернуть предыдущий','undo',v.id),
             studio_key('Свой звук','audio',v.id))||
             CASE WHEN v.result#>>'{plan,facts,domain}'='ledger' THEN jsonb_build_array(studio_key('Изменить суммы','numbers',v.id))
                  ELSE '[]'::jsonb END);
    ELSIF op='samples' THEN
        FOR item IN SELECT * FROM jsonb_array_elements(v.result#>'{plan,concepts}') LIMIT 3 LOOP
            PERFORM enqueue(src.bot_id,src.owner_id,jsonb_build_object('kind','text','topic_id',src.topic_id,
                'update_id',-nextval('scheduled_update_ids'),'text','/studio sample','studio_version',v.id,'studio_arg',item->>'id'),1000);
        END LOOP;
        RETURN '{"text":"Соберу до трёх вступлений по две секунды без звука. Остальные варианты доступны в идеях."}';
    END IF;
    IF op='resume' THEN
        IF r.state NOT IN ('cancelled','failed','blocked') THEN
            RETURN jsonb_build_object('text',studio_state(v,r));
        END IF;
        spec := v.brief;
    ELSE
        spec := v.brief||jsonb_build_object('auto',false,'mechanic',v.result#>>'{plan,mechanic}',
            'opening',v.result#>'{plan,opening}','inputs',v.result#>'{plan,facts,inputs}');
        IF op='undo' THEN
            SELECT * INTO prior FROM studio_versions WHERE id=v.parent AND project_id=v.project_id AND expires_at>now();
            IF NOT FOUND THEN
                RETURN '{"text":"Нет сохранённой предыдущей версии."}';
            END IF;
            spec := prior.brief;
        ELSIF op='correct' THEN
            item := studio_brief('ledger '||arg,options);
            IF v.result#>>'{plan,facts,domain}' IS DISTINCT FROM 'ledger' OR item->'inputs' IS NULL THEN
                RETURN '{"text":"Для ролика о сделках укажи четыре целых числа. Например /studio correct 5 12000 2 18000. Суммы в копейках."}';
            END IF;
            spec := spec||jsonb_build_object('inputs',item->'inputs','source',jid::text,'source_version',1,
                'checked_at',to_char(now() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS"Z"'));
            IF spec->>'mechanic' IN ('chart','towers') THEN
                spec := spec||'{"mechanic":"scales"}';
            END IF;
        ELSIF op IN ('music','speech','silent') THEN
            spec := (spec-'owner_sha256')||jsonb_build_object('audio',op,'track',((spec->>'track')::int+1)%3);
        ELSIF op='opening' THEN
            spec := spec||jsonb_build_object('opening',((spec->>'opening')::int+1)%3);
        ELSIF op IN ('pick','sample') THEN
            SELECT value INTO item FROM jsonb_array_elements(v.result#>'{plan,concepts}') WHERE value->>'id'=arg;
            IF NOT FOUND THEN
                RETURN '{"text":"Вариант недоступен. Открой идеи заново."}';
            END IF;
            spec := spec||jsonb_build_object('mechanic',item->>'mechanic','opening',item->'opening');
            IF op='sample' THEN
                spec := spec-'owner_sha256';
            END IF;
        ELSE
            RETURN '{"text":"Выбери действие в /studio."}';
        END IF;
    END IF;
    RETURN studio_queue(src,jid,CASE WHEN op='sample' THEN 'sample' WHEN op='resume' THEN r.mode ELSE 'master' END,'{}',spec,v,op);
END $$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_studio;
CREATE FUNCTION finish_dialog(b bigint,o bigint,jid bigint,attempt_no integer,answer jsonb,ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    chosen studio_versions;
BEGIN
    IF answer->'studio_action'='true' OR answer ? 'studio_pcm' THEN
        SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
          WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.state='running' AND j.attempt=attempt_no
            AND j.lease_until>clock_timestamp() FOR UPDATE OF j;
        IF NOT FOUND THEN
            RETURN false;
        END IF;
        IF answer ? 'studio_pcm' THEN
            answer := studio_add_audio(src,jid,attempt_no,answer->>'studio_pcm');
        ELSE
            answer := studio_menu(src,jid,(answer->>'studio_live')::boolean);
        END IF;
        -- Consent and its queued delivery must roll back if the callback loses its lease.
        IF finish_before_studio(b,o,jid,attempt_no,answer-'studio_card'-'download',ttl) IS NOT TRUE THEN
            RAISE EXCEPTION USING ERRCODE='AS104', MESSAGE='Studio job lost its lease';
        END IF;
        IF answer ? 'studio_card' THEN
            SELECT * INTO STRICT chosen FROM studio_versions WHERE id=(answer->>'studio_card')::bigint;
            PERFORM studio_card(jid,chosen,(answer->>'download')::boolean);
        END IF;
        RETURN true;
    ELSIF answer ? 'buttons' AND NOT studio_enabled(b,o) THEN
        answer := jsonb_set(answer,'{buttons}',COALESCE((SELECT jsonb_agg(item)
            FROM jsonb_array_elements(answer->'buttons') item WHERE item->>'action'<>'studio'),'[]'));
    END IF;
    RETURN finish_before_studio(b,o,jid,attempt_no,answer,ttl);
EXCEPTION WHEN SQLSTATE 'AS104' THEN
    RETURN false;
END $$;

ALTER FUNCTION telegram_menu_target(bigint,bigint,integer) RENAME TO menu_before_studio;
CREATE FUNCTION telegram_menu_target(delivery bigint,jid bigint,attempt_no integer)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    target bigint;
    original bigint;
BEGIN
    SELECT e.external_id::bigint,e.job_id INTO target,original FROM jobs j JOIN updates u USING(bot_id,update_id)
        JOIN studio_versions v ON v.id=(u.event->>'studio_version')::bigint
        JOIN studio_current p ON p.id=v.project_id AND p.space_id=u.memory_id AND p.generation=u.memory_generation
        JOIN external_operations e ON e.job_id=v.id AND e.operation='local.sendMessage' AND e.state='sent'
        WHERE j.id=jid AND u.update_id<0 AND u.event->>'text' IN ('/studio progress','/studio notice')
          AND e.external_id ~ '^[1-9][0-9]{0,17}$';
    IF NOT FOUND THEN
        RETURN menu_before_studio(delivery,jid,attempt_no);
    END IF;
    INSERT INTO telegram_menu_edits(outbox_id,attempt,source_job,message_id) VALUES(delivery,attempt_no,original,target);
    RETURN target;
END $$;
