-- Only a literal private request can invoke the writer. Existing interactive
-- actions, attachments, forwarded posts and replies use the scoped 104 routes.
ALTER FUNCTION studio_intent(text) RENAME TO studio_intent_104;
CREATE FUNCTION studio_intent(line text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN owner_lower(btrim(line)) ~
        '^(сделай|создай|собери|подготовь|сгенерируй|смонтируй|запиши|хочу|можешь сделать|сними) .{0,55}(ролик|шортс|shorts|видео)'
      THEN btrim(line) ELSE studio_intent_104(line) END
$$;

CREATE FUNCTION studio_topic(line text,default_seconds integer) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
    body text := regexp_replace(owner_lower(btrim(line)),'[[:space:]]+',' ','g');
    length_pattern constant text := '([0-9]+) *(?:секундах|секунда|секунды|секунд|сек|sec|с|s)(?=$|[ .,!?—:-])';
    topic text;
    duration text;
    seconds integer;
    audio text;
    subject text;
    parts integer;
    bad_duration jsonb := '{"error":"Укажи одну длительность от восьми до тридцати секунд. Например, сделай шортс на 16 сек про инвестиции."}';
BEGIN
    IF body !~ '^(сделай|создай|собери|подготовь|сгенерируй|смонтируй|запиши|хочу|можешь сделать|сними|видео|шортс|ролик|shorts|объясни|что такое|как|почему|про|на тему) ' THEN
        RETURN NULL;
    END IF;
    IF body ~ '^(сделай|создай|собери|подготовь|сгенерируй|смонтируй|запиши|хочу|можешь сделать|сними) ' AND
       body !~ '(шортс|shorts|ролик|видео)' THEN
        RETURN NULL;
    END IF;
    IF length(body)>600 OR NOT reply_text_allowed(body) OR body ~ '(https?://|www\.|@|[<>{}])' THEN
        RETURN '{"error":"Напиши короткую тему без ссылок, личных данных и команд."}';
    END IF;
    duration := (regexp_match(body,length_pattern))[1];
    IF length(duration)>2 OR regexp_count(body,length_pattern)>1 OR
       body ~ '[0-9][.,][0-9]+ *(сек|с |sec)|[0-9]+ *(час|минут|мин |min )' THEN
        RETURN bad_duration;
    END IF;
    seconds := COALESCE(duration::int,default_seconds);
    IF seconds NOT BETWEEN 8 AND 30 THEN
        RETURN bad_duration;
    END IF;

    audio := CASE WHEN body ~ 'без звука|беззвучн' AND body NOT LIKE '%понятно без звука%' THEN 'silent'
                  WHEN body ~ 'без (диктора|голоса|озвучки)|только музык' THEN 'music' ELSE 'speech' END;
    topic := regexp_replace(body,'^.*?(?:шортс|shorts|видеоролик|ролик|видео)(?:[ ,.:—-]+|$)','');
    topic := regexp_replace(topic,'(?:(?:на|длиной|длительностью) +)?'||length_pattern,' ');
    topic := regexp_replace(topic,'(без (звука|диктора|голоса|озвучки)|с (диктором|голосом|озвучкой)|только музыка)',' ','g');
    topic := regexp_replace(btrim(topic,' .!?,—:-«»"'),'^((на тему|по теме|о том|про то|расскажи|объясни|про|об|о|с) *[,.:—-]? +)+','');
    topic := regexp_replace(btrim(topic,' .!?,—:-«»"'),' +',' ','g');
    topic := regexp_replace(topic,'инвестци','инвестици','g');
    IF length(topic)<2 OR topic !~ '[а-яa-z]' THEN
        RETURN '{"error":"О чём сделать ролик? Например, сделай шортс на 16 сек про инвестиции."}';
    END IF;

    -- Keep numerical requests on the exact arithmetic path. Do not have a
    -- language model invent missing trade amounts or replace an owner's data.
    IF topic ~ 'удвоени|удвой|удваива|[0-9].*(сдел|побед|потер)|сдел.*[0-9]|рубл|₽|%|(^| )ledger ' OR
       (topic !~ '^(что |как |зачем |почему |откуда |для чего )' AND
        (topic ~ 'сдел(ок|ки)|сделк|весы|купюр|перемот|подмен|повтор.*(плат|спис)' OR
         topic IN ('башни','график','комиссии','трубы','мелкие списания'))) THEN
        RETURN NULL;
    END IF;
    IF topic ~ '^[0-9]|[0-9]{5,}|(^| )(опубликуй|отправь в|сигнал на|купи|продай) ' THEN
        RETURN '{"error":"Уточни тему короткого объяснения. Числа для расчёта можно задать через /studio ledger."}';
    END IF;

    -- Verified basics are available even if the configured model is offline.
    IF topic ~ '^(что такое |как работают |что значит )?инвестици(и|я)( и как (на них |на этом )?зараб(атывать|отать)( деньги)?)?$'
       OR topic ~ '^как (заработать|зарабатывать)( деньги)? на инвестициях$' THEN
        subject := 'investments';
    ELSIF topic ~ '^(что такое |как работают )?акци(и|я)$|^как (заработать|зарабатывать) на акциях$' THEN
        subject := 'shares';
    ELSIF topic ~ '^(что такое |как работают )?облигаци(и|я)$|^как (заработать|зарабатывать) на облигациях$' THEN
        subject := 'bonds';
    END IF;
    parts := least(6,seconds/4);
    RETURN jsonb_strip_nulls(jsonb_build_object('topic',topic,'seconds',seconds,'count',parts,
        'limit',least(78,seconds*14/parts),'audio',audio,'subject',subject));
END $$;

CREATE FUNCTION studio_explain_request(b bigint,o bigint,jid bigint,n integer) RETURNS jsonb
LANGUAGE sql STABLE AS $$
    SELECT studio_topic(btrim(substr(u.event->>'text',9)),COALESCE(s.seconds,16))
      FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON (m.id,m.generation,m.bot_id,m.owner_id,m.topic_id)=
          (u.memory_id,u.memory_generation,b,o,u.topic_id)
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(b,o,m.topic_id,m.project)
      JOIN chat_profiles c ON (c.bot_id,c.owner_id,c.revision)=(b,o,u.profile_revision)
        AND c.profile->>'id'=m.provider_id::text
      LEFT JOIN studio_settings s ON (s.space_id,s.profile_revision)=(m.id,c.revision)
      WHERE current_setting('atlas.studio',true)='on' AND studio_enabled(b,o)
        AND j.id=jid AND j.bot_id=b AND j.attempt=n AND j.state='running' AND j.lease_until>clock_timestamp()
        AND u.owner_id=o AND u.update_id>0 AND u.event->>'kind'='text' AND u.event->>'text' LIKE '/studio %'
        AND NOT u.event ?| ARRAY['file_id','reply_to','prompt_id','studio_version','forward_origin',
            'assistant_action','assistant_usage','forward_from','media_group_id','button']
$$;

CREATE FUNCTION studio_script_request(b bigint,o bigint,jid bigint,n integer) RETURNS jsonb
LANGUAGE sql STABLE AS $$
    SELECT request-'audio' FROM (SELECT studio_explain_request(b,o,jid,n) AS request) q
    WHERE NOT request ?| ARRAY['subject','error']
$$;

CREATE FUNCTION studio_checked_script(script jsonb,request jsonb) RETURNS boolean LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    scene jsonb;
    line text;
    seen text[] := '{}';
BEGIN
    IF jsonb_typeof(script) IS DISTINCT FROM 'object' THEN
        RETURN false;
    END IF;
    IF script-ARRAY['title','scenes','usage']<>'{}' OR jsonb_typeof(script->'title') IS DISTINCT FROM 'string'
       OR jsonb_typeof(script->'scenes') IS DISTINCT FROM 'array' THEN
        RETURN false;
    END IF;
    IF length(btrim(script->>'title')) NOT BETWEEN 1 AND 48 OR NOT reply_text_allowed(script->>'title')
       OR jsonb_array_length(script->'scenes')<>(request->>'count')::int THEN
        RETURN false;
    END IF;
    FOR scene IN SELECT * FROM jsonb_array_elements(script->'scenes') LOOP
        IF jsonb_typeof(scene)<>'object' THEN
            RETURN false;
        END IF;
        IF scene-ARRAY['heading','line','visual']<>'{}' OR jsonb_typeof(scene->'line') IS DISTINCT FROM 'string'
           OR jsonb_typeof(scene->'heading') IS DISTINCT FROM 'string' OR jsonb_typeof(scene->'visual') IS DISTINCT FROM 'string'
           OR scene->>'visual' NOT IN ('invest','company','dividend','price','risk','compare','time','process','idea','result','bond','portfolio')
           OR length(btrim(scene->>'heading')) NOT BETWEEN 1 AND 32
           OR length(btrim(scene->>'line')) NOT BETWEEN 1 AND (request->>'limit')::int
           OR owner_lower(scene->>'line')=ANY(seen) THEN
            RETURN false;
        END IF;
        FOREACH line IN ARRAY ARRAY[script->>'title',scene->>'heading',scene->>'line'] LOOP
            IF NOT reply_text_allowed(line) OR btrim(line)<>line OR owner_lower(line) !~ '[а-я]'
               OR owner_lower(line) ~ '[^а-яa-z ,!?…«»"''().—–:;-]|[а-яa-z]{23}|www\.|[a-z-]\.[a-z]|без риск|гарантирую|гарантированн[а-я]* (прибыл|доход)' THEN
                RETURN false;
            END IF;
        END LOOP;
        seen := array_append(seen,owner_lower(scene->>'line'));
    END LOOP;
    RETURN true;
END $$;

CREATE FUNCTION studio_explain_submit(src updates,jid bigint,request jsonb,script jsonb) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    inputs jsonb;
    snapshot jsonb;
    spec jsonb;
    response jsonb;
    duration integer := (request->>'seconds')::int;
    local_lesson boolean := request ? 'subject';
BEGIN
    IF request ? 'error' THEN
        RETURN jsonb_build_object('text',request->>'error');
    END IF;
    IF local_lesson THEN
        inputs := jsonb_build_object('subject',request->>'subject');
    ELSIF studio_checked_script(script,request) AND EXISTS (SELECT FROM model_usage WHERE job_id=jid) THEN
        inputs := script-'usage';
    ELSIF script IS NULL THEN
        RETURN '{"text":"Не удалось получить сценарий от модели. Проверь подключение Tooken Club и лимиты. Без неё могу объяснить инвестиции, акции или облигации."}';
    ELSE
        RETURN '{"text":"Не удалось уместить ответ модели в безопасный сценарий. Попробуй сузить тему или увеличить длительность."}';
    END IF;
    INSERT INTO studio_settings(space_id,profile_revision) VALUES(src.memory_id,src.profile_revision)
        ON CONFLICT(space_id) DO NOTHING;
    snapshot := jsonb_build_object('kind',CASE WHEN local_lesson THEN 'lesson' ELSE 'model_draft' END,
        'ref',jid,'sha256',encode(sha256(convert_to(inputs::text,'UTF8')),'hex'));
    spec := jsonb_build_object('v',1,'mechanic','explainer','audio',request->>'audio','track',0,
        'seconds',duration,'auto',false,'seed',3741,'inputs',inputs);
    response := studio_queue(src,jid,'master',snapshot,spec,NULL,'explain');
    IF EXISTS (SELECT FROM studio_versions WHERE id=jid) THEN
        response := jsonb_set(response,'{text}',to_jsonb(format(E'№%s · Собираю ролик на %s с. %s\nПришлю видео сюда, как только оно будет готово.',
            jid,duration,CASE WHEN local_lesson THEN 'Сценарий по проверенным материалам.' ELSE 'Сценарий написала модель. Проверь факты перед публикацией.' END)));
    END IF;
    RETURN response;
END $$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO studio_finish_104;
CREATE FUNCTION finish_dialog(b bigint,o bigint,jid bigint,attempt_no integer,answer jsonb,ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    request jsonb;
    response jsonb;
BEGIN
    IF answer->'studio_action'='true' THEN
        request := studio_explain_request(b,o,jid,attempt_no);
        IF request IS NOT NULL THEN
            -- Acquire the same locks as the menu, after all network activity.
            SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
                JOIN memory_spaces m ON m.id=u.memory_id
                JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(b,o,m.topic_id,m.project)
                JOIN chat_profiles c ON (c.bot_id,c.owner_id,c.revision)=(b,o,u.profile_revision)
                WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.state='running' AND j.attempt=attempt_no
                    AND j.lease_until>clock_timestamp() AND m.generation=u.memory_generation
                FOR UPDATE OF j,t,m FOR SHARE OF c;
            IF NOT FOUND OR studio_explain_request(b,o,jid,attempt_no) IS DISTINCT FROM request THEN
                RETURN false;
            END IF;
            response := studio_explain_submit(src,jid,request,answer->'studio_script');
            IF finish_before_studio(b,o,jid,attempt_no,response,ttl) IS NOT TRUE THEN
                RAISE EXCEPTION USING ERRCODE='AS105', MESSAGE='Explainer job lost its lease';
            END IF;
            RETURN true;
        END IF;
    END IF;
    RETURN studio_finish_104(b,o,jid,attempt_no,answer-'studio_script',ttl);
EXCEPTION WHEN SQLSTATE 'AS105' THEN
    RETURN false;
END $$;

-- The renderer has no model credentials. Attach the actual attempt ledger
-- on return, and keep unverified model text out of the channel by default.
ALTER FUNCTION studio_video_enqueue(bigint,text,jsonb) RENAME TO studio_enqueue_video_104;
CREATE FUNCTION studio_video_enqueue(p_job bigint,p_kind text,p_payload jsonb)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT FROM studio_renders r JOIN studio_versions v ON v.id=r.version_id
        WHERE r.artifact::text=p_payload#>>'{studio,artifact}' AND v.result#>>'{plan,facts,kind}'='model_draft') THEN
        p_payload := jsonb_set(p_payload,'{caption}',to_jsonb(replace(p_payload->>'caption',
            ' · проверено',' · черновик ИИ, проверь факты')));
    END IF;
    PERFORM studio_enqueue_video_104(p_job,p_kind,p_payload);
END $$;

ALTER FUNCTION studio_done(bigint,bigint,uuid,jsonb) RENAME TO studio_done_104;
CREATE FUNCTION studio_done(b bigint,o bigint,a uuid,report jsonb) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    vid bigint;
    cost bigint;
BEGIN
    IF report#>>'{plan,mechanic}'='explainer' AND report ? 'usage' THEN
        SELECT version_id INTO vid FROM studio_renders WHERE artifact=a;
        SELECT CASE WHEN estimated THEN NULL ELSE cost_microusd END INTO cost FROM model_usage WHERE job_id=vid;
        IF FOUND THEN
            report := jsonb_set(report,'{usage}',(report->'usage')||jsonb_build_object('model_calls',1,'model_microusd',cost));
        END IF;
        IF report#>>'{plan,facts,kind}'='model_draft' THEN
            report := jsonb_set(report,'{quality,warnings}','["unverified_script"]');
        END IF;
    END IF;
    RETURN studio_done_104(b,o,a,report);
END $$;

ALTER FUNCTION studio_menu(updates,bigint,boolean) RENAME TO studio_menu_104;
CREATE FUNCTION studio_menu(src updates,jid bigint,live boolean) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    answer jsonb := studio_menu_104(src,jid,live);
    v studio_versions;
    reference text;
BEGIN
    IF answer->>'text' LIKE '🎬 Atlas Studio%' THEN
        RETURN jsonb_set(answer,'{text}',to_jsonb((answer->>'text')||
            E'\nМожно сразу написать «Сделай шортс на 16 сек про инвестиции». Я сам подготовлю сценарий, озвучку и видео.'));
    END IF;
    IF src.event->>'kind'='callback' AND answer->>'text' LIKE '%Учебная симуляция.%' THEN
        SELECT x.* INTO v FROM buttons k JOIN studio_versions x ON x.id::text=k.selection->>'version'
          JOIN studio_current p ON p.id=x.project_id
          WHERE k.token::text=src.event->>'button' AND k.selection->>'op'='info'
            AND p.space_id=src.memory_id AND x.result#>>'{plan,mechanic}'='explainer';
        IF FOUND THEN
            reference := COALESCE(v.result#>>'{plan,facts,reference}','Сценарий модели. Факты требуют проверки. Доступен личный просмотр и скачивание.');
            answer := jsonb_set(answer,'{text}',to_jsonb(format(E'%s\n\n%s\nВызовов модели при сборке этой версии · %s',
                v.result#>>'{plan,caption}',reference,v.result#>>'{usage,model_calls}')));
        END IF;
    END IF;
    RETURN answer;
END $$;
