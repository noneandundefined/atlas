BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=70) AS installed \gset
\if :installed
\else

-- A private draft is not yet a publication. Deleting its memory turn also
-- deletes the draft. The photo stays in materials with its own shorter TTL.
CREATE TABLE dialogue_posts (
    job_id bigint PRIMARY KEY REFERENCES memory_turns ON DELETE CASCADE,
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    binding bigint REFERENCES jobs,
    body text NOT NULL CHECK (length(body) BETWEEN 1 AND 3950),
    has_image boolean NOT NULL,
    version_root bigint UNIQUE REFERENCES jobs
);
CREATE INDEX dialogue_recent ON dialogue_posts(space_id,job_id DESC);

-- Resolve a Telegram reply only against successfully delivered messages in
-- this generation. Ambiguous receipts and other projects never fall back.
CREATE FUNCTION dialogue_receipt(src updates) RETURNS bigint LANGUAGE sql STABLE AS $$
    SELECT min(j.id) FROM external_operations e JOIN jobs j ON j.id=e.job_id
      JOIN updates u USING(bot_id,update_id)
      WHERE (j.bot_id,u.owner_id,u.topic_id,u.memory_id,u.memory_generation)=
            (src.bot_id,src.owner_id,src.topic_id,src.memory_id,src.memory_generation)
        AND j.state='succeeded' AND e.operation IN ('local.sendMessage','local.sendPhoto')
        AND e.state IN ('sent','simulated') AND e.external_id=src.event->>'reply_to'
      HAVING count(*)=1
$$;

ALTER FUNCTION assistant_decide(bigint,bigint,bigint,integer,jsonb) RENAME TO decide_before_dialogue_posts;
CREATE FUNCTION assistant_decide(b bigint,o bigint,jid bigint,attempt_no integer,request jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    parent jsonb;
    result jsonb;
BEGIN
    IF request#>>'{intent,action}' IN ('schedule_post','redraw','draft','photo_post','recall_draft') THEN
        SELECT u.event->'reply_to' INTO parent FROM jobs j JOIN updates u USING(bot_id,update_id)
          WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no) AND u.event->>'kind'='assistant';
    END IF;
    result := decide_before_dialogue_posts(b,o,jid,attempt_no,request-'button_ttl');
    IF result ? 'invalid' OR result ? 'blocked' THEN
        RETURN result;
    END IF;
    IF parent IS NOT NULL THEN
        UPDATE updates u SET event=u.event||jsonb_build_object('reply_to',parent)
          FROM jobs j WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o
            AND (u.bot_id,u.update_id)=(j.bot_id,j.update_id);
        IF result ? 'event' THEN
            result := jsonb_set(result,'{event,reply_to}',parent);
        END IF;
    END IF;
    -- Text-only answers finish inside assistant_decide, historically with
    -- a one-second expiry because none had buttons. Use the worker's TTL.
    IF request#>>'{intent,action}'='draft' AND result ? 'finished' THEN
        INSERT INTO dialogue_posts(job_id,space_id,binding,body,has_image)
          SELECT t.job_id,t.space_id,c.bound_by,btrim(request#>>'{intent,text}'),false
            FROM memory_turns t LEFT JOIN channel_bindings c USING(space_id)
            WHERE t.job_id=jid;
        UPDATE buttons SET expires_at=now()+make_interval(secs=>(request->>'button_ttl')::int)
          WHERE job_id=jid AND action='post_dialogue' AND request ? 'button_ttl';
    END IF;
    RETURN result;
END $$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_dialogue_posts;
CREATE FUNCTION finish_dialog(b bigint,o bigint,jid bigint,attempt_no integer,answer jsonb,ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    photo boolean := answer#>>'{material,name}'='atlas-ai.png';
BEGIN
    IF answer->'record_turn'='true'::jsonb OR answer ? 'edit_original' THEN
        SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
          WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no);
        IF src.event->>'assistant_action' IN ('draft','photo_post') THEN
            answer := jsonb_set(answer,'{buttons}',COALESCE(answer->'buttons','[]')||jsonb_build_array(
                jsonb_build_object('action','post_dialogue','text','В редакцию','selection',jsonb_build_object('draft',jid))));
        END IF;
    END IF;
    IF NOT finish_before_dialogue_posts(b,o,jid,attempt_no,answer,ttl) THEN
        RETURN false;
    END IF;
    IF src.event->>'assistant_action'='photo_post' AND src.event ? 'photo_caption' THEN
        INSERT INTO dialogue_posts(job_id,space_id,binding,body,has_image)
          SELECT t.job_id,t.space_id,c.bound_by,src.event->>'photo_caption',COALESCE(photo,false)
            FROM memory_turns t LEFT JOIN channel_bindings c USING(space_id)
            WHERE t.job_id=jid AND t.space_id=src.memory_id;
    ELSIF answer ? 'edit_original' THEN
        UPDATE updates SET event=event||jsonb_build_object('edit_original',answer->'edit_original')
          WHERE (bot_id,update_id)=(b,src.update_id);
    END IF;
    RETURN true;
END $$;

-- An explicit reply wins over a pending edit. The image ID selected by a
-- button survives restart and later generations of unrelated pictures.
CREATE OR REPLACE FUNCTION generated_image(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    src updates;
    original bigint;
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces s ON s.id=u.memory_id AND s.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(s.bot_id,s.owner_id,s.topic_id,s.project)
      WHERE (j.bot_id,u.owner_id,j.id,j.attempt)=(p_bot,p_owner,p_job,p_attempt)
        AND j.state='running' AND j.lease_until>now();
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    IF src.event->>'kind'='callback' THEN
        SELECT b.job_id INTO original FROM buttons b JOIN topics t ON t.current_menu=b.job_id
          WHERE b.reserved_by=p_job AND b.used_at IS NULL AND b.expires_at>now()
            AND b.action IN ('image_file','image_again','image_edit','post_image')
            AND (t.bot_id,t.owner_id,t.topic_id)=(p_bot,p_owner,src.topic_id);
    ELSIF src.event->>'kind'='text' AND src.event ? 'reply_to' THEN
        original := dialogue_receipt(src);
    ELSIF src.event->>'kind'='text' THEN
        SELECT (u.event->>'edit_original')::bigint INTO original FROM jobs j JOIN updates u USING(bot_id,update_id)
          WHERE (u.memory_id,u.memory_generation)=(src.memory_id,src.memory_generation)
            AND j.id<p_job AND j.state='succeeded' AND u.received_at>now()-interval '10 minutes'
            AND (u.event ? 'edit_original' OR u.event->>'text' ~ '^(/redraw |Сделай фон )')
          ORDER BY j.id DESC LIMIT 1;
        IF original IS NULL THEN
            SELECT max(job_id) INTO original FROM materials WHERE space_id=src.memory_id AND job_id<p_job
              AND filename='atlas-ai.png' AND expires_at>now();
        END IF;
    END IF;
    RETURN (SELECT jsonb_build_object('id',m.job_id,'prompt',m.caption,'image',replace(encode(m.content,'base64'),E'\n',''),
        'same_route',old.task_profiles->'images'=src.task_profiles->'images')
      FROM materials m JOIN jobs j ON j.id=m.job_id JOIN updates old USING(bot_id,update_id)
      WHERE m.job_id=original AND m.job_id<p_job AND m.space_id=src.memory_id
        AND old.memory_generation=src.memory_generation AND m.filename='atlas-ai.png' AND m.expires_at>now());
END $$;

-- Author drafts have no news feed to corroborate a figure. Only the exact
-- non-numeric copy under manual review and the two app-added links qualify.
-- Private instructions, signatures, arbitrary URLs and attachments stay out.
ALTER FUNCTION supported_text(text,news_observations) RENAME TO supported_before_dialogue;
CREATE FUNCTION supported_text(article text,n news_observations) RETURNS boolean LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    footer text := E'\n\nБанк России · https://www.cbr.ru/\nФинансовая культура · https://fincult.info/';
    prose text := article;
BEGIN
    IF n.kind<>'dialogue' THEN
        RETURN supported_before_dialogue(article,n);
    END IF;
    IF right(prose,length(footer))=footer THEN
        prose := left(prose,-length(footer));
    END IF;
    RETURN article=n.fact AND length(btrim(prose))>0 AND
        prose !~* '([0-9%$₽@<>/]|://|www\.|[a-z0-9-]+\.[a-z]{2,}|[[:<:]](token|session|secret|password|api_key|bearer)[[:>:]]|[[:<:]]sk-|ghp_|tc_live_)';
END $$;

ALTER FUNCTION project_post(post_versions) RENAME TO project_before_dialogue;
CREATE FUNCTION project_post(v post_versions) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    n news_observations;
    links jsonb := '[]';
BEGIN
    SELECT * INTO n FROM news_observations WHERE id=v.observation_id AND kind='dialogue';
    IF NOT FOUND THEN
        RETURN project_before_dialogue(v);
    END IF;
    IF v.origin<>'manual' OR v.note IS NOT NULL OR v.public_function IS NOT NULL OR
       v.space_id<>n.space_id OR NOT supported_text(v.body,n) OR
       substring(v.image FROM 1 FOR 8)<>decode('89504e470d0a1a0a','hex') OR NOT EXISTS (
           SELECT FROM dialogue_posts d JOIN channel_bindings c USING(space_id)
             WHERE d.job_id=-n.source_id AND d.space_id=v.space_id AND d.binding=c.bound_by
               AND c.channel_id=v.channel_id AND (d.version_root IS NULL OR d.version_root=v.root_id)) THEN
        RETURN NULL;
    END IF;
    IF strpos(v.body,'https://')>0 THEN
        links := '["https://www.cbr.ru/","https://fincult.info/"]';
    END IF;
    RETURN jsonb_build_object('text',CASE WHEN v.live_channel THEN '' ELSE 'Демо · ' END||v.body,'links',links,
        'attachments',jsonb_build_array(jsonb_build_object('type','image/png','sha256',encode(sha256(v.image),'hex'))));
END $$;

ALTER FUNCTION post_preview(post_versions,boolean) RENAME TO preview_before_dialogue;
CREATE FUNCTION post_preview(v post_versions,can_approve boolean) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    result jsonb := preview_before_dialogue(v,can_approve);
BEGIN
    IF EXISTS (SELECT FROM news_observations WHERE id=v.observation_id AND kind='dialogue') THEN
        result := jsonb_set(result,'{text}',to_jsonb(format(E'Авторский текст из чата. Проверь факты и личные данные перед одобрением.\n%s',result->>'text')));
    END IF;
    RETURN result;
END $$;

ALTER FUNCTION news_request(channel_policies,timestamptz,text,text,bigint) RENAME TO request_before_dialogue;
CREATE FUNCTION news_request(cfg channel_policies,at_time timestamptz,zone_name text,operation text,
                             version_id bigint DEFAULT NULL) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT request_before_dialogue(cfg,at_time,zone_name,operation,version_id)||
        jsonb_build_object('dialogue',EXISTS (SELECT FROM post_versions v JOIN news_observations n ON n.id=v.observation_id
            WHERE v.id=version_id AND v.space_id=cfg.space_id AND n.kind='dialogue'))
$$;

ALTER FUNCTION reserve_publication(channel_policies,bigint,jsonb,timestamptz,text) RENAME TO reserve_before_dialogue;
CREATE FUNCTION reserve_publication(cfg channel_policies,run_id bigint,req jsonb,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    IF req->'dialogue'='true'::jsonb THEN
        -- Recheck the approved local revision, not an external news source.
        INSERT INTO news_observations(job_id,space_id,recheck,source_id,address,kind,terms,event_key,primary_url,
                                      title,fact,lexemes,published_at,checked_at)
        SELECT run_id,n.space_id,true,n.source_id,n.address,n.kind,n.terms,n.event_key,n.primary_url,
               n.title,n.fact,n.lexemes,n.published_at,at_time
          FROM post_versions v JOIN news_observations n ON n.id=v.observation_id
          JOIN post_decisions d ON d.version_id=v.id AND NOT d.automatic
          JOIN dialogue_posts p ON p.job_id=-n.source_id AND p.version_root=v.root_id
          WHERE v.id=(req->>'id')::bigint AND n.space_id=cfg.space_id AND n.kind='dialogue'
            AND v.origin='manual' AND v.body=n.fact AND v.public_payload=project_post(v)
        ON CONFLICT DO NOTHING;
    END IF;
    RETURN reserve_before_dialogue(cfg,run_id,req,at_time,zone_name);
END $$;

-- A textual edit or new date creates a new immutable local revision. The
-- release date is the effective date of this local copy, not a quotation time.
ALTER FUNCTION store_edition(channel_policies,updates,bigint,jsonb,timestamptz,text) RENAME TO store_before_dialogue;
CREATE FUNCTION store_edition(cfg channel_policies,src updates,run_id bigint,req jsonb,
                              at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    spec jsonb := req->'spec';
    draft dialogue_posts;
    source bigint;
    answer jsonb;
BEGIN
    IF NOT spec ? 'dialogue_job' THEN
        RETURN store_before_dialogue(cfg,src,run_id,req,at_time,zone_name);
    END IF;
    SELECT p.* INTO draft FROM dialogue_posts p JOIN memory_turns t USING(job_id)
      JOIN channel_bindings c ON c.space_id=p.space_id AND c.channel_id=cfg.channel_id
      WHERE p.job_id=(spec->>'dialogue_job')::bigint AND p.space_id=cfg.space_id
        AND t.expires_at>now() AND c.bound_by=(spec->>'binding')::bigint
        AND (p.binding IS NULL OR p.binding=c.bound_by)
        AND ((p.version_root IS NULL AND NOT spec ? 'parent') OR
            EXISTS (SELECT FROM post_versions WHERE id=(spec->>'parent')::bigint AND root_id=p.version_root))
      FOR UPDATE OF p;
    IF NOT FOUND OR spec->>'zone' IS DISTINCT FROM zone_name THEN
        RETURN '{"text":"Канал, часовой пояс или черновик изменился. Открой актуальную версию."}';
    END IF;
    IF draft.binding IS NULL THEN
        UPDATE dialogue_posts SET binding=(spec->>'binding')::bigint WHERE job_id=draft.job_id;
    END IF;
    INSERT INTO news_observations(job_id,space_id,recheck,source_id,address,kind,terms,event_key,primary_url,
                                  title,fact,lexemes,published_at,checked_at)
        VALUES(run_id,cfg.space_id,false,-draft.job_id,'local','dialogue','manual','dialogue-'||draft.job_id,
               'черновик #'||draft.job_id,spec->>'title',spec->>'body','{}',(spec->>'release_at')::timestamptz,at_time)
        ON CONFLICT (job_id,recheck,source_id,primary_url,fact) DO UPDATE SET fact=excluded.fact RETURNING id INTO source;
    req := jsonb_set(req,'{spec,observation}',to_jsonb(source));
    answer := store_before_dialogue(cfg,src,run_id,req,at_time,zone_name);
    UPDATE dialogue_posts d SET version_root=v.root_id FROM post_versions v
      WHERE d.job_id=draft.job_id AND v.id=run_id AND v.observation_id=source;
    RETURN answer;
END $$;

ALTER FUNCTION version_request(post_versions,channel_policies,text,timestamptz) RENAME TO version_before_dialogue;
CREATE FUNCTION version_request(v post_versions,cfg channel_policies,args text,at_time timestamptz)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    draft dialogue_posts;
    moment timestamp;
BEGIN
    SELECT * INTO draft FROM dialogue_posts WHERE version_root=v.root_id AND space_id=v.space_id;
    IF NOT FOUND THEN
        RETURN version_before_dialogue(v,cfg,args,at_time);
    END IF;
    IF args LIKE 'edit %' THEN
        v.body := btrim(substr(args,6));
    ELSIF args IN ('cover cover','cover illustration') THEN
        v.theme := split_part(args,' ',2);
    ELSIF args ~ '^at [0-9]{4}-[0-9]{2}-[0-9]{2} ([01][0-9]|2[0-3]):[0-5][0-9]$'
            AND pg_input_is_valid(substr(args,4),'timestamp') THEN
        moment := substr(args,4)::timestamp;
        v.release_at := moment AT TIME ZONE v.zone;
        IF v.release_at<=at_time OR v.release_at AT TIME ZONE v.zone<>moment THEN
            RETURN '{"text":"Выбери корректное будущее время в своём часовом поясе."}';
        END IF;
    ELSIF args<>'' THEN
        RETURN '{"text":"Для этого черновика укажи /post edit Текст, /post cover cover или /post at ГГГГ-ММ-ДД ЧЧ:ММ."}';
    END IF;
    IF length(v.body) NOT BETWEEN 1 AND 700 THEN
        RETURN '{"text":"Укажи новый текст длиной от 1 до 700 знаков."}';
    END IF;
    RETURN jsonb_build_object('op','render','parent',v.id,'theme',v.theme,'body',v.body,'title',v.topic,
        'topic',v.topic,'release_at',v.release_at,'revision',cfg.revision,'dialogue_job',draft.job_id,
        'binding',draft.binding,'zone',v.zone);
END $$;

-- The selection is server-built. A model may request a time, never an ID,
-- a channel, an approval or a publication method.
CREATE FUNCTION dialogue_select(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    binding_id bigint;
    selected bigint;
    choice jsonb;
    choices jsonb;
    summaries text;
    line text := src.event->>'text';
    slot timestamp;
    args text;
    stale jsonb := '{"text":"Не нашёл этот черновик в текущем канале. Ответь на актуальную версию или выбери «В редакцию»."}';
BEGIN
    SELECT bound_by INTO binding_id FROM channel_bindings
      WHERE space_id=src.memory_id AND channel_id=cfg.channel_id AND bound_by<run_id;
    IF NOT FOUND THEN
        RETURN stale;
    END IF;
    IF src.event->>'kind'='callback' THEN
        SELECT b.selection INTO choice FROM buttons b JOIN topics t ON t.current_menu=b.job_id
          JOIN jobs j ON j.id=b.job_id JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
          WHERE b.action='post_dialogue' AND b.token::text=src.event->>'button' AND b.reserved_by=run_id
            AND b.used_at IS NULL AND b.expires_at>now() AND b.job_id=(src.event->>'message_id')::bigint
            AND (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
            AND (u.memory_id,u.memory_generation)=(src.memory_id,src.memory_generation);
        IF NOT FOUND OR (choice ? 'binding' AND (choice->>'binding')::bigint<>binding_id)
           OR (choice ? 'zone' AND choice->>'zone' IS DISTINCT FROM zone_name) THEN
            RETURN stale;
        END IF;
        RETURN choice||jsonb_build_object('binding',binding_id);
    END IF;
    IF line LIKE '/post tomorrow %' THEN
        IF zone_name IS NULL THEN
            RETURN '{"text":"Сначала укажи часовой пояс, например /timezone Asia/Yekaterinburg."}';
        END IF;
        slot := (at_time AT TIME ZONE zone_name)::date+1+right(line,5)::time;
        args := 'at '||to_char(slot,'YYYY-MM-DD HH24:MI');
    ELSE
        args := btrim(substr(line,6));
    END IF;
    choice := jsonb_build_object('args',args,'binding',binding_id,'zone',zone_name);
    IF src.event ? 'reply_to' THEN
        selected := dialogue_receipt(src);
        IF selected IS NULL THEN
            RETURN stale;
        END IF;
    ELSE
        -- Only an immediately preceding draft is an unambiguous "it".
        SELECT CASE WHEN j.state='succeeded' THEN j.id END INTO selected FROM jobs j JOIN updates u USING(bot_id,update_id)
          WHERE (u.memory_id,u.memory_generation)=(src.memory_id,src.memory_generation)
            AND j.id<run_id AND u.received_at>now()-interval '10 minutes'
            AND u.event->>'kind' IN ('text','callback','assistant')
          ORDER BY j.id DESC LIMIT 1;
    END IF;
    SELECT COALESCE((u.event->>'draft_job')::bigint,j.id) INTO selected
      FROM jobs j JOIN updates u USING(bot_id,update_id) WHERE j.id=selected;
    IF EXISTS (SELECT FROM dialogue_posts WHERE job_id=selected AND space_id=cfg.space_id) THEN
        RETURN choice||jsonb_build_object('draft',selected);
    ELSIF EXISTS (SELECT FROM post_versions WHERE id=selected AND space_id=cfg.space_id AND channel_id=cfg.channel_id) THEN
        RETURN choice||jsonb_build_object('version',selected);
    ELSIF src.event ? 'reply_to' THEN
        RETURN stale;
    END IF;
    SELECT jsonb_agg(jsonb_build_object('action','post_dialogue','text',format('#%s · %s',id,
        CASE kind WHEN 'draft' THEN 'из чата' ELSE 'из редакции' END),
        'selection',choice||jsonb_build_object(kind,id)) ORDER BY id DESC),
        string_agg(format('#%s · %s',id,left(body,70)),E'\n' ORDER BY id DESC) INTO choices,summaries FROM (
        SELECT * FROM (
            SELECT d.job_id AS id,d.body,'draft' AS kind FROM dialogue_posts d JOIN memory_turns t USING(job_id)
              WHERE d.space_id=cfg.space_id AND d.version_root IS NULL AND t.expires_at>now()
                AND (d.binding IS NULL OR d.binding=binding_id)
            UNION ALL
            SELECT id,body,'version' FROM post_versions WHERE space_id=cfg.space_id AND channel_id=cfg.channel_id
              AND state IN ('draft','blocked','approved')
        ) available WHERE id<run_id ORDER BY id DESC LIMIT 6
    ) recent;
    IF choices IS NULL THEN
        RETURN stale;
    END IF;
    RETURN jsonb_build_object('text',E'Какой черновик выбрать? Ничего не изменил.\n'||summaries,'buttons',choices);
END $$;

ALTER FUNCTION publication_start(updates,channel_policies,bigint,timestamptz,text) RENAME TO start_before_dialogue;
CREATE FUNCTION publication_start(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    line text := src.event->>'text';
    choice jsonb;
    draft dialogue_posts;
    v post_versions;
    args text;
    spec jsonb;
    image_data bytea;
    due timestamptz := at_time;
    moment timestamp;
    answer jsonb;
    stale jsonb := '{"text":"Эта версия уже неактуальна. Ответь на новый предпросмотр или открой /post."}';
BEGIN
    IF src.event->>'kind'='text' AND src.event ? 'reply_to' AND btrim(line) ~ '^/post +(cancel|reject .+)$' THEN
        args := btrim(substr(btrim(line),6));
        SELECT p.* INTO v FROM post_versions p
          WHERE p.id=dialogue_receipt(src) AND p.space_id=cfg.space_id AND p.channel_id=cfg.channel_id
            AND p.state IN ('draft','blocked','approved') FOR UPDATE;
        IF NOT FOUND THEN
            RETURN stale;
        END IF;
        UPDATE schedules SET enabled=false WHERE purpose='release' AND active_version=v.id;
        UPDATE post_versions SET state=CASE WHEN args='cancel' THEN 'cancelled' ELSE 'rejected' END,
            reason=CASE WHEN args='cancel' THEN 'Отмена владельцем' ELSE left(substr(args,8),200) END
          WHERE id=v.id;
        RETURN jsonb_build_object('text',format('Выпуск #%s отменён. Причина сохранена в /archive.',v.id));
    END IF;
    IF NOT (EXISTS (SELECT FROM buttons WHERE reserved_by=run_id AND action='post_dialogue')
        OR COALESCE(src.event->>'assistant_action'='schedule_post',false)
        OR (src.event->>'kind'='text' AND line ~ '^/post (edit .+|at .+|tomorrow ([01][0-9]|2[0-3]):[0-5][0-9])$'
            AND (src.event ? 'reply_to' OR EXISTS (
                SELECT FROM dialogue_posts d WHERE d.space_id=cfg.space_id AND d.version_root IS NULL
                  AND d.job_id<run_id AND NOT EXISTS (SELECT FROM post_versions p
                    WHERE p.space_id=cfg.space_id AND p.channel_id=cfg.channel_id AND p.id>d.job_id))))) THEN
        RETURN start_before_dialogue(src,cfg,run_id,at_time,zone_name);
    END IF;
    choice := dialogue_select(src,cfg,run_id,at_time,zone_name);
    IF choice ? 'text' THEN
        RETURN choice;
    END IF;
    args := COALESCE(choice->>'args','');
    IF choice ? 'version' THEN
        SELECT * INTO v FROM post_versions WHERE id=(choice->>'version')::bigint
          AND space_id=cfg.space_id AND channel_id=cfg.channel_id AND state IN ('draft','blocked','approved')
          AND zone=COALESCE(zone_name,'UTC') FOR UPDATE;
        IF NOT FOUND THEN
            RETURN stale;
        END IF;
        spec := version_request(v,cfg,args,at_time);
        IF spec ? 'text' THEN
            RETURN spec;
        END IF;
        image_data := v.image;
    ELSE
        SELECT p.* INTO draft FROM dialogue_posts p JOIN memory_turns t USING(job_id)
          WHERE p.job_id=(choice->>'draft')::bigint AND p.space_id=cfg.space_id
            AND p.version_root IS NULL AND t.expires_at>now() AND p.job_id<run_id
            AND (p.binding IS NULL OR p.binding=(choice->>'binding')::bigint) FOR UPDATE OF p;
        IF NOT FOUND THEN
            RETURN stale;
        END IF;
        IF args LIKE 'at %' THEN
            IF zone_name IS NULL OR NOT pg_input_is_valid(substr(args,4),'timestamp') OR
               args !~ '^at [0-9]{4}-[0-9]{2}-[0-9]{2} ([01][0-9]|2[0-3]):[0-5][0-9]$' THEN
                RETURN '{"text":"Проверь часовой пояс и время. Формат — /post at ГГГГ-ММ-ДД ЧЧ:ММ."}';
            END IF;
            moment := substr(args,4)::timestamp;
            due := moment AT TIME ZONE zone_name;
            IF due<=at_time OR due AT TIME ZONE zone_name<>moment THEN
                RETURN '{"text":"Выбери корректное будущее время в своём часовом поясе."}';
            END IF;
        ELSIF args LIKE 'edit %' THEN
            draft.body := btrim(substr(args,6));
        END IF;
        IF length(draft.body) NOT BETWEEN 1 AND 700 THEN
            RETURN '{"text":"Сократи черновик до 700 знаков и повтори просьбу. Предыдущий выпуск не менялся."}';
        END IF;
        INSERT INTO editorial_profiles(space_id) VALUES(cfg.space_id) ON CONFLICT DO NOTHING;
        spec := jsonb_build_object('op','render','theme','cover','body',draft.body,'title','Авторский пост',
            'topic','Авторский пост','release_at',due,'revision',cfg.revision,'dialogue_job',draft.job_id,
            'binding',choice->'binding','zone',COALESCE(zone_name,'UTC'));
        IF NOT draft.has_image THEN
            RETURN spec;
        END IF;
        SELECT content INTO image_data FROM materials WHERE job_id=draft.job_id AND space_id=draft.space_id
          AND filename='atlas-ai.png' AND expires_at>now();
        IF image_data IS NULL THEN
            RETURN '{"text":"Срок хранения обложки истёк. Создай новый вариант с фото."}';
        END IF;
    END IF;
    answer := store_edition(cfg,src,run_id,jsonb_build_object('spec',spec,'image',encode(image_data,'base64')),
                            at_time,COALESCE(zone_name,'UTC'));
    UPDATE post_versions SET generated_from=COALESCE(draft.job_id,v.generated_from) WHERE id=run_id;
    RETURN answer;
END $$;

INSERT INTO atlas_migrations(version) VALUES(70);
\endif
COMMIT;
