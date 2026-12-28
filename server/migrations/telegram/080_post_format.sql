BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=80) AS installed \gset
\if :installed
\else

-- Existing approvals retain the original literal representation. For new
-- author drafts seal the format along with the text before owner approval.
ALTER TABLE post_versions ADD COLUMN send_format text CHECK (send_format IN ('article','caption'));
ALTER TABLE post_versions DROP CONSTRAINT post_versions_caption_check;
ALTER TABLE post_versions ADD CONSTRAINT post_versions_caption_check CHECK (
    length(caption) BETWEEN 1 AND CASE WHEN send_format='article' AND origin='manual' THEN 4096 ELSE 1024 END);

CREATE FUNCTION telegram_units(body text) RETURNS integer LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT length(body)+length(regexp_replace(body,U&'[^\+010000-\+10FFFF]','','g'))
$$;

-- An indexed evidence key has a much smaller limit than a Telegram message.
-- The full text remains in the immutable version and its hash is rechecked.
CREATE FUNCTION dialogue_fact(body text) RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE WHEN octet_length(body)>2000 THEN 'sha256:'||encode(sha256(convert_to(body,'UTF8')),'hex') ELSE body END
$$;

ALTER FUNCTION supported_text(text,news_observations) RENAME TO supported_before_articles;
CREATE FUNCTION supported_text(article text,n news_observations) RETURNS boolean LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF n.kind='dialogue' AND n.fact=dialogue_fact(article) THEN
        n.fact := article;
    END IF;
    RETURN supported_before_articles(article,n);
END $$;

ALTER FUNCTION project_post(post_versions) RENAME TO project_before_articles;
CREATE FUNCTION project_post(v post_versions) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    payload jsonb := project_before_articles(v);
BEGIN
    IF v.send_format IS NULL OR payload IS NULL THEN
        RETURN payload;
    END IF;
    IF v.origin<>'manual' OR NOT EXISTS (SELECT FROM news_observations WHERE id=v.observation_id AND kind='dialogue') THEN
        RETURN NULL;
    END IF;
    IF v.send_format='article' THEN
        payload := jsonb_set(payload,'{attachments}','[]');
    END IF;
    RETURN payload||jsonb_build_object('format',v.send_format);
END $$;

ALTER FUNCTION post_preview(post_versions,boolean) RENAME TO preview_before_articles;
CREATE FUNCTION post_preview(v post_versions,can_approve boolean) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    answer jsonb := preview_before_articles(v,can_approve);
BEGIN
    IF v.send_format='article' THEN
        answer := (answer-'material')||jsonb_build_object('text',format(E'Текст без фото · %s · #%s v%s\n%s %s\n%s\n\n%s',
            v.channel_id,v.root_id,v.version,to_char(v.release_at AT TIME ZONE v.zone,'YYYY-MM-DD HH24:MI'),v.zone,
            COALESCE(v.note,'Проверь факты перед одобрением.'),v.caption));
    ELSIF v.send_format='caption' AND telegram_units(answer->>'text')>1024 THEN
        -- Telegram uses the entire private reply as the photo caption.
        -- Show the full photo here and move approval to a bound text view.
        answer := answer||jsonb_build_object('text',v.caption,'buttons',jsonb_build_array(
            jsonb_build_object('text','Сверить канал и время','action','post_dialogue',
                'selection',jsonb_build_object('version',v.id,'review',true))));
    END IF;
    RETURN answer;
END $$;

CREATE FUNCTION store_dialogue_edition(cfg channel_policies,src updates,run_id bigint,req jsonb,
                                       at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    spec jsonb := req->'spec';
    n news_observations;
    parent post_versions;
    v post_versions;
    body_text text := spec->>'body';
    caption_text text := CASE WHEN current_setting('atlas.live_channel',true)='on' THEN '' ELSE 'Демо · ' END||body_text;
    problem text := spec->>'note';
    presentation text := 'caption';
BEGIN
    SELECT * INTO n FROM news_observations WHERE id=(spec->>'observation')::bigint AND space_id=cfg.space_id
      AND job_id=run_id AND kind='dialogue' AND fact=dialogue_fact(body_text);
    IF NOT FOUND OR cfg.revision IS DISTINCT FROM (spec->>'revision')::bigint THEN
        RETURN '{"text":"Контекст изменился. Открой актуальный черновик."}';
    END IF;
    IF telegram_units(caption_text)>1024 THEN
        IF EXISTS (SELECT FROM dialogue_posts WHERE job_id=-n.source_id AND has_image) THEN
            RETURN '{"text":"Подпись с фото превышает лимит Telegram. Сократи подпись до 1024 знаков либо создай отдельный пост без фото."}';
        END IF;
        IF telegram_units(caption_text)>3900 THEN
            RETURN '{"text":"Не хватает места для предпросмотра в Telegram. Раздели текст на два поста."}';
        END IF;
        presentation := 'article';
    END IF;
    IF spec ? 'parent' THEN
        SELECT * INTO parent FROM post_versions WHERE id=(spec->>'parent')::bigint AND space_id=cfg.space_id
          AND channel_id=cfg.channel_id AND state IN ('draft','approved','blocked') FOR UPDATE;
        IF NOT FOUND THEN
            RETURN '{"text":"Эта версия уже неактуальна."}';
        END IF;
        UPDATE schedules SET enabled=false WHERE purpose='release' AND active_version=parent.id;
        UPDATE post_versions SET state='replaced',reason='Новая версия' WHERE id=parent.id;
    END IF;
    IF NOT supported_text(body_text,n) THEN
        problem := 'Проверь числа, ссылки и личные данные. Выпуск пока недоступен.';
    END IF;
    INSERT INTO post_versions(id,space_id,channel_id,revision,topic,root_id,version,origin,zone,
        release_at,observation_id,body,caption,theme,image,note,send_format)
      VALUES (run_id,cfg.space_id,cfg.channel_id,cfg.revision,spec->>'topic',COALESCE(parent.root_id,run_id),
        COALESCE(parent.version+1,1),'manual',zone_name,COALESCE((spec->>'release_at')::timestamptz,at_time),n.id,
        body_text,caption_text,spec->>'theme',decode(req->>'image','base64'),problem,presentation)
      RETURNING * INTO v;
    RETURN post_preview(v,cfg.mode<>'draft' AND NOT cfg.paused AND publication_enabled(cfg.space_id,src.received_at));
END $$;

CREATE OR REPLACE FUNCTION store_edition(cfg channel_policies,src updates,run_id bigint,req jsonb,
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
               'черновик #'||draft.job_id,spec->>'title',dialogue_fact(spec->>'body'),'{}',(spec->>'release_at')::timestamptz,at_time)
        ON CONFLICT (job_id,recheck,source_id,primary_url,fact) DO UPDATE SET fact=excluded.fact RETURNING id INTO source;
    req := jsonb_set(req,'{spec,observation}',to_jsonb(source));
    answer := store_dialogue_edition(cfg,src,run_id,req,at_time,zone_name);
    UPDATE dialogue_posts d SET version_root=v.root_id FROM post_versions v
      WHERE d.job_id=draft.job_id AND v.id=run_id AND v.observation_id=source;
    RETURN answer;
END $$;

CREATE OR REPLACE FUNCTION version_request(v post_versions,cfg channel_policies,args text,at_time timestamptz)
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
    IF length(v.body) NOT BETWEEN 1 AND 3950 THEN
        RETURN '{"text":"Укажи новый текст длиной от 1 до 3950 знаков."}';
    END IF;
    RETURN jsonb_build_object('op','render','parent',v.id,'theme',v.theme,'body',v.body,'title',v.topic,
        'topic',v.topic,'release_at',v.release_at,'revision',cfg.revision,'dialogue_job',draft.job_id,
        'binding',draft.binding,'zone',v.zone);
END $$;

-- Keep the existing ID, receipt and scheduling checks in the 070 dispatcher.
CREATE OR REPLACE FUNCTION start_before_workflows(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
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
        IF choice->'review'='true'::jsonb THEN
            IF v.state<>'draft' OR v.revision<>cfg.revision OR v.send_format IS DISTINCT FROM 'caption' THEN
                RETURN stale;
            END IF;
            RETURN preview_before_articles(v,cfg.mode<>'draft' AND NOT cfg.paused
                AND publication_enabled(cfg.space_id,src.received_at))-'material';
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
        IF length(draft.body) NOT BETWEEN 1 AND 3950 THEN
            RETURN '{"text":"Сократи черновик до 3950 знаков и повтори просьбу. Предыдущий выпуск не менялся."}';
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

CREATE OR REPLACE FUNCTION reserve_publication(cfg channel_policies,run_id bigint,req jsonb,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    reserved jsonb;
    delivery_format text;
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
            AND v.origin='manual' AND dialogue_fact(v.body)=n.fact AND v.public_payload=project_post(v)
        ON CONFLICT DO NOTHING;
    END IF;
    reserved := reserve_before_dialogue(cfg,run_id,req,at_time,zone_name);
    IF reserved->>'op'='send' THEN
        SELECT send_format INTO delivery_format FROM post_versions WHERE id=(reserved->>'id')::bigint;
        IF delivery_format='article' THEN
            UPDATE external_operations SET operation='channel.sendMessage'
              WHERE job_id=run_id AND operation='channel.sendPhoto' AND state='unknown';
            reserved := reserved-'image';
        END IF;
        IF delivery_format IS NOT NULL THEN
            reserved := reserved||jsonb_build_object('send_format',delivery_format);
        END IF;
    END IF;
    RETURN reserved;
END $$;

-- Delivery remains a single Telegram write for either format. Owner-attested
-- recovery does not manufacture a remote API receipt.
CREATE FUNCTION channel_article_receipt() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE external_operations e SET state=CASE WHEN v.live_channel THEN 'sent' ELSE 'simulated' END,
        external_id=NEW.message_id::text FROM post_versions v
      WHERE e.job_id=NEW.job_id AND e.operation='channel.sendMessage' AND v.id=NEW.version_id
        AND v.send_format='article' AND NEW.confirmed_by IS NULL;
    RETURN NEW;
END $$;
CREATE TRIGGER channel_article_delivered AFTER UPDATE OF state ON channel_deliveries
    FOR EACH ROW WHEN (NEW.state='sent' AND NEW.message_id IS NOT NULL) EXECUTE FUNCTION channel_article_receipt();

INSERT INTO atlas_migrations(version) VALUES(80);
\endif
COMMIT;
