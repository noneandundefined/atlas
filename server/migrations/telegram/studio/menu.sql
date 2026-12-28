CREATE FUNCTION studio_home(current_version bigint DEFAULT NULL) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_object('text','🎬 Atlas Studio'||CASE WHEN current_version IS NOT NULL
         THEN E'\nПоследняя работа · №'||current_version ELSE E'\nСоздай ролик по учебным данным или ответь на материал.' END,
        'buttons',jsonb_build_array(studio_key('Создать','create'),studio_key('Из поста или урока','from'),
          studio_key('Идеи','ideas'),studio_key('Мои ролики','archive'),studio_key('Расписание','schedule'),
          studio_key('Площадки','platforms'),studio_key('Статистика','metrics'),studio_key('Настройки','settings'))||
          CASE WHEN current_version IS NULL THEN '[]'::jsonb
               ELSE jsonb_build_array(studio_key('Открыть работу','show',current_version)) END)
$$;

CREATE FUNCTION studio_state(v studio_versions,r studio_renders) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT format('№%s · версия %s · %s',v.id,v.version,CASE r.state
        WHEN 'queued' THEN 'в очереди' WHEN 'planning' THEN 'сравниваю замыслы'
        WHEN 'validating' THEN 'проверяю цифры' WHEN 'checking' THEN 'сверяю звук и титры'
        WHEN 'rendering' THEN format('готово %s из %s кадров',r.frame,
            CASE WHEN r.mode='sample' THEN 60 ELSE (v.brief->>'seconds')::integer*30 END)
        WHEN 'ready' THEN COALESCE(v.result#>>'{plan,title}','Готово')
        WHEN 'cancelled' THEN 'остановлено' ELSE COALESCE(r.detail,'нужно уточнение') END)
$$;

CREATE FUNCTION studio_options(v studio_versions) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    choices jsonb := v.result#>'{plan,concepts}';
    item jsonb;
    keys jsonb := '[]';
    body text := 'Замыслы для учебного примера';
BEGIN
    IF choices IS NULL THEN
        RETURN '{"text":"Пока выбираю постановку. Статус доступен через /studio status."}';
    END IF;
    FOR item IN SELECT * FROM jsonb_array_elements(choices) LOOP
        body := body||E'\n'||(item->>'id')||' · '||(item->>'hook');
        keys := keys||studio_key('Собрать '||(item->>'id'),'pick',v.id,item->>'id');
    END LOOP;
    IF jsonb_array_length(choices)<5 THEN
        body := body||E'\nДругие варианты повторяются или несовместимы с этими данными.';
    END IF;
    RETURN jsonb_build_object('text',body,'buttons',keys||studio_key('Пробы начала','samples',v.id));
END $$;

CREATE FUNCTION studio_archive(scope bigint,offset_no integer) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    item record;
    body text := 'История Atlas Studio';
    keys jsonb := '[]';
BEGIN
    FOR item IN SELECT v.id,studio_state(v,r) AS status,d.state,d.external_id,d.package FROM studio_current p
        JOIN studio_versions v ON v.project_id=p.id JOIN studio_renders r ON r.version_id=v.id
        LEFT JOIN LATERAL (SELECT state,external_id,package FROM studio_releases WHERE version_id=v.id
            ORDER BY created_at DESC LIMIT 1) d ON true
        WHERE p.space_id=scope AND v.expires_at>now() ORDER BY v.id DESC LIMIT 6 OFFSET offset_no LOOP
        IF jsonb_array_length(keys)=5 THEN
            keys := keys||studio_key('Дальше','archive',NULL,(offset_no+5)::text);
            EXIT;
        END IF;
        keys := keys||studio_key('Открыть №'||item.id,'show',item.id);
        body := body||E'\n'||item.status||COALESCE(' · '||CASE item.state WHEN 'published' THEN 'отправлено · '||item.external_id
           WHEN 'unknown' THEN format(E'проверь канал вручную\n/studio verify %s ID_СООБЩЕНИЯ или /studio verify %s absent',item.id,item.id)
           WHEN 'awaiting_approval' THEN 'ждёт одобрения'
           WHEN 'scheduled' THEN format(E'по плану %s · %s\nОтозвать — /studio cancel %s',
               item.package->>'local_time',item.package->>'release_zone',item.id)
           WHEN 'revoked' THEN 'отозвано' WHEN 'failed' THEN 'отклонено' ELSE 'в работе' END,'');
    END LOOP;
    IF offset_no>0 THEN
        keys := keys||studio_key('Назад','archive',NULL,greatest(offset_no-5,0)::text);
    END IF;
    RETURN jsonb_build_object('text',body,'buttons',keys||studio_key('В Studio','home'));
END $$;

-- Consume text extracted locally by Atlas. Do not mix fragments from different files.
CREATE FUNCTION studio_material_topic(m materials) RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE WHEN jsonb_array_length(m.facts)=1 AND reply_text_allowed(m.facts#>>'{0,text}')
                    THEN m.facts#>>'{0,text}'
                WHEN jsonb_array_length(m.facts)=0 AND reply_text_allowed(m.caption) THEN m.caption END
$$;

CREATE FUNCTION studio_origin_matches(src updates,job bigint) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT FROM jobs j JOIN updates u USING(bot_id,update_id)
        WHERE j.id=job AND j.state='succeeded' AND u.received_at<=src.received_at
          AND u.received_at>now()-interval '30 days'
          AND (u.bot_id,u.owner_id,u.topic_id,u.memory_id,u.memory_generation,u.profile_revision)=
              (src.bot_id,src.owner_id,src.topic_id,src.memory_id,src.memory_generation,src.profile_revision))
$$;

-- Snapshot only a known, scoped source. The raw body stays inside this transaction.
CREATE FUNCTION studio_source(src updates,job bigint,origin text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    snapshot jsonb;
    ref bigint;
    body text;
    medium text;
    revision integer := 1;
    origin_job bigint;
BEGIN
    IF src.event ? 'reply_to' THEN
        -- Restore the literal question preceding dispatch through /studio.
        src.event := jsonb_set(src.event,'{text}',to_jsonb(regexp_replace(src.event->>'text','^/studio +','')));
        ref := (src.event->>'reply_to')::bigint;
        IF EXISTS (SELECT FROM updates u JOIN jobs j USING(bot_id,update_id)
             LEFT JOIN external_operations e ON e.job_id=j.id
             WHERE u.memory_id=src.memory_id AND u.profile_revision<>src.profile_revision
               AND (u.event->>'message_id'=ref::text OR e.external_id=ref::text)) THEN
            RETURN NULL;
        END IF;
        snapshot := assistant_reply_context(src,job);
        body := snapshot->>'text';
        medium := snapshot->>'kind';
        IF src.event->>'reply_from'=src.owner_id::text THEN
            SELECT mat.job_id INTO origin_job FROM materials mat JOIN jobs j ON j.id=mat.job_id
              JOIN updates u USING(bot_id,update_id)
             WHERE mat.space_id=src.memory_id AND mat.expires_at>now() AND j.id<job
               AND u.event->>'message_id'=ref::text AND u.event->>'kind' IN ('document','photo')
               AND studio_origin_matches(src,j.id);
            IF FOUND THEN
                SELECT studio_material_topic(mat),'material' INTO body,medium FROM materials mat WHERE mat.job_id=origin_job;
            END IF;
        ELSIF body IS NULL AND src.event->>'reply_from'=src.bot_id::text THEN
            SELECT l.content->>'command','lesson',l.job_id INTO body,medium,origin_job
              FROM lesson_views l JOIN external_operations e ON e.job_id=l.job_id
             WHERE l.space_id=src.memory_id AND l.expires_at>now() AND e.external_id=ref::text
               AND e.operation IN ('local.sendMessage','local.sendPhoto','local.sendDocument')
               AND e.state IN ('sent','simulated') AND studio_origin_matches(src,e.job_id);
        END IF;
    ELSIF origin='lesson' THEN
        SELECT job_id,content->>'command','lesson' INTO ref,body,medium FROM lesson_views
            WHERE space_id=src.memory_id AND expires_at>now() AND studio_origin_matches(src,job_id);
    ELSIF origin='post' THEN
        SELECT p.id,p.body,'post',p.version INTO ref,body,medium,revision FROM post_versions p
            WHERE p.space_id=src.memory_id AND p.state='draft' AND p.note IS NULL
              AND studio_origin_matches(src,p.id) AND reply_text_allowed(p.body) ORDER BY p.id DESC LIMIT 1;
    ELSIF origin='material' THEN
        SELECT m.job_id,studio_material_topic(m),'material' INTO ref,body,medium FROM materials m
           WHERE m.space_id=src.memory_id AND m.expires_at>now() AND studio_origin_matches(src,m.job_id)
           ORDER BY m.job_id DESC LIMIT 1;
    ELSIF origin='news' THEN
        SELECT id,fact,'news' INTO ref,body,medium FROM news_observations
           WHERE space_id=src.memory_id AND kind IN ('api','rss','search') AND checked_at>now()-interval '24 hours'
             AND checked_at<=now() AND studio_origin_matches(src,job_id) AND reply_text_allowed(fact)
           ORDER BY checked_at DESC,id DESC LIMIT 1;
    ELSE
        RETURN jsonb_build_object('kind','example','ref',job,'topic',src.event->>'text');
    END IF;
    IF body IS NULL THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_strip_nulls(jsonb_build_object('kind',medium,'ref',ref,'version',revision,'job',origin_job,
        'topic',body,'sha256',encode(sha256(convert_to(body,'UTF8')),'hex')));
END $$;

CREATE FUNCTION studio_brief(line text,settings studio_settings) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    s text := owner_lower(btrim(line));
    spec text[];
    mech text;
    amount integer;
    length_arg text;
    audio text;
    data jsonb;
    remaining text;
    numbers constant text[] := ARRAY['один','два','три','четыре','пять','шесть','семь','восемь','девять','десять',
        'одиннадцать','двенадцать','тринадцать','четырнадцать','пятнадцать','шестнадцать','семнадцать',
        'восемнадцать','девятнадцать','двадцать'];
BEGIN
    IF s IS NULL OR length(s)>8192 OR s ~ '[0-9]{7}' OR regexp_count(s,'[0-9]+ *сек')>1 THEN
        RETURN NULL;
    END IF;
    length_arg := (regexp_match(s,'([0-9]{1,6}) *сек'))[1];
    IF length_arg::int NOT BETWEEN 8 AND 30 THEN
        RETURN NULL;
    END IF;
    audio := CASE WHEN s ~ 'без звука|беззвучн' AND s NOT LIKE '%понятно без звука%' THEN 'silent'
                  WHEN s ~ 'без диктор|без голос' THEN 'music'
                  WHEN s ~ 'озвуч|с диктор|с голос' THEN 'speech' ELSE settings.audio END;
    mech := CASE WHEN s ~ '^(coins|scales|hands|rewind|chart|audit|towers|receipt|pipe)$' THEN s
                 WHEN s ~ 'удвоени|удвой|удваива' THEN 'coins'
                 WHEN s ~ 'весы|весах' THEN 'scales' WHEN s ~ 'купюр|руками' THEN 'hands'
                 WHEN s ~ 'перемот' THEN 'rewind' WHEN s ~ 'повтор.*(плат|спис)|мелкие списан' THEN 'receipt'
                 WHEN s ~ 'подмен' THEN 'audit' WHEN s ~ 'башн' THEN 'towers' WHEN s ~ 'график' THEN 'chart'
                 WHEN s ~ 'сдел(ок|ки)|сделк|ledger' THEN 'scales' WHEN s ~ 'труб|комисси' THEN 'pipe' END;
    remaining := regexp_replace(s,'[0-9]+ *сек','');
    spec := regexp_match(s,'^ledger ([0-9]{1,2}) ([0-9]{1,6}) ([0-9]{1,2}) ([0-9]{1,6})$');
    IF spec IS NULL THEN
        spec := regexp_match(s,'^([0-9]{1,2}) (?:побед|прибыльных сделок) по ([0-9]{1,4}) ₽, ([0-9]{1,2}) (?:потер[ияь]|убытка|убытков) по ([0-9]{1,4}) ₽[.]?$');
        IF spec IS NOT NULL THEN
            mech := 'scales';
            spec[2] := (spec[2]::int*100)::text;
            spec[4] := (spec[4]::int*100)::text;
        END IF;
    END IF;
    IF spec IS NOT NULL THEN
        IF spec[1]::int+spec[3]::int>16 OR 0=ANY(spec::int[]) THEN
            RETURN NULL;
        END IF;
        data := jsonb_build_object('wins',spec[1]::int,'gain_minor',spec[2]::int,
                                    'losses',spec[3]::int,'loss_minor',spec[4]::int);
    ELSIF mech='coins' THEN
        amount := COALESCE((regexp_match(remaining,'([0-9]{1,6}) +удво'))[1]::int,
            array_position(numbers,(regexp_match(remaining,'([а-я]+) +удво'))[1]),20);
        remaining := regexp_replace(remaining,'(^| )('||array_to_string(numbers,'|')||'|[0-9]+) +удво',' ');
        IF amount NOT BETWEEN 1 AND 20 OR remaining ~ '[0-9]' OR
           remaining ~ ('(^| )('||array_to_string(numbers,'|')||'|ноль|сто|тридцать|сорок|пятьдесят)( |$)') THEN
            RETURN NULL;
        END IF;
        data := jsonb_build_object('steps',amount,'target_minor',100000000);
    ELSE
        IF mech IN ('scales','hands','rewind') AND s ~ 'придумай|учебн' THEN
            remaining := regexp_replace(remaining,'(^| )(семь|7) (сделок )?из (десяти|10)( |$)',' ');
        END IF;
        IF mech IS NULL OR s LIKE 'ledger%' OR remaining ~ '[0-9]' OR
           remaining ~ ('(^| )('||array_to_string(numbers,'|')||'|ноль|две|триста|сто|тысяч[аи]?)( |$)') THEN
            RETURN NULL;
        END IF;
    END IF;
    RETURN jsonb_strip_nulls(jsonb_build_object('v',1,'mechanic',mech,'audio',audio,'track',0,
        'seconds',COALESCE(length_arg::int,settings.seconds),'seed',3741,'inputs',data,
        'auto',mech='scales' AND s !~ 'весы|весах|^scales$'));
END $$;

CREATE FUNCTION studio_queue(src updates,jid bigint,mode_name text,snapshot jsonb,spec jsonb,
                             prior studio_versions,operation text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    pid uuid := prior.project_id;
    number integer;
    history jsonb;
    issued jsonb;
    opts studio_settings;
    v studio_versions;
BEGIN
    IF spec IS NULL OR snapshot IS NULL OR spec->>'mechanic' IS NULL THEN
        RETURN '{"text":"Какие числа показать? Для учебных сделок укажи число выигрышей, выигрыш в копейках, число потерь и потерю в копейках. Например /studio ledger 7 10000 3 30000. Для удвоений — /studio 20 удвоений рубля."}';
    END IF;
    IF (SELECT count(*) FROM studio_renders r JOIN studio_versions w ON w.id=r.version_id
        JOIN studio_current p ON p.id=w.project_id WHERE p.space_id=src.memory_id AND r.state IN
            ('queued','planning','validating','rendering','checking'))>=6 THEN
        RETURN '{"text":"В очереди уже шесть сборок. Открой /studio status."}';
    END IF;
    IF pid IS NULL THEN
        SELECT * INTO opts FROM studio_settings
            WHERE (space_id,profile_revision)=(src.memory_id,src.profile_revision);
        IF NOT FOUND THEN
            RETURN '{"text":"Профиль изменился. Открой /studio заново."}';
        END IF;
        INSERT INTO studio_projects(space_id,generation,profile_revision,source)
            VALUES(src.memory_id,src.memory_generation,src.profile_revision,snapshot-'topic') RETURNING id INTO pid;
        SELECT jsonb_agg(fp) INTO history FROM (SELECT x.result#>'{plan,fingerprint}' AS fp FROM studio_versions x
            JOIN studio_current p ON p.id=x.project_id JOIN studio_renders r ON r.version_id=x.id
            WHERE p.space_id=src.memory_id AND r.state='ready' AND r.mode='master' AND x.expires_at>now()
            ORDER BY x.id DESC LIMIT 30) h;
        SELECT jsonb_agg(fp) INTO issued FROM (SELECT x.result#>'{plan,fingerprint}' AS fp FROM studio_versions x
            JOIN studio_current p ON p.id=x.project_id JOIN studio_releases d ON d.version_id=x.id
            WHERE p.space_id=src.memory_id AND d.state='published' ORDER BY x.id DESC LIMIT 30) h;
        spec := spec||jsonb_build_object('source',snapshot->>'ref','scope',pid::text,
            'source_version',COALESCE((snapshot->>'version')::int,1),
            'checked_at',to_char(now() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS"Z"'),
            'history',COALESCE(history,'[]'),'published',COALESCE(issued,'[]'),'feedback',opts.feedback);
    ELSIF mode_name='master' THEN
        UPDATE studio_releases SET state='revoked' WHERE version_id IN
            (SELECT id FROM studio_versions WHERE project_id=pid) AND state IN ('awaiting_approval','approved','scheduled');
    END IF;
    SELECT COALESCE(max(version),0)+1 INTO number FROM studio_versions WHERE project_id=pid;
    INSERT INTO studio_versions(id,project_id,version,parent,change,brief)
        VALUES(jid,pid,number,prior.id,operation,spec) RETURNING * INTO v;
    INSERT INTO studio_renders(version_id,mode) VALUES(jid,mode_name);
    IF mode_name='sample' THEN
        UPDATE studio_versions SET expires_at=now()+interval '24 hours' WHERE id=jid;
    END IF;
    RETURN jsonb_build_object('text',format(E'№%s · версия %s · %s\nУчебный пример · %s с · источник %s. Поставил в очередь.',
        jid,number,CASE operation WHEN 'opening' THEN 'меняю первые две секунды' WHEN 'undo' THEN 'возвращаю предыдущую версию'
        WHEN 'music' THEN 'меняю музыку' WHEN 'silent' THEN 'убираю звук' WHEN 'ideas' THEN 'выбираю идеи'
        WHEN 'correct' THEN 'пересчитываю суммы'
        WHEN 'audio' THEN 'заменяю музыку твоей записью'
        ELSE 'Atlas Studio' END,CASE WHEN mode_name='sample' THEN '2' ELSE spec->>'seconds' END,spec->>'source'),
        'buttons',jsonb_build_array(studio_key('Что с роликом?','status',jid),studio_key('Другие идеи','ideas',jid),
                                    studio_key('Стоп','cancel',jid)));
END $$;
