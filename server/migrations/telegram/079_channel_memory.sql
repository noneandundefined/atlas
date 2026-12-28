BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=79) AS installed \gset
\if :installed
\else

-- A bound channel is a read-only source of examples. Its messages have no
-- route into the owner's inbox or command dispatcher.
ALTER TABLE channel_bindings ADD COLUMN examples_since timestamptz NOT NULL DEFAULT now();
UPDATE channel_bindings c SET examples_since=u.received_at
    FROM jobs j JOIN updates u USING(bot_id,update_id) WHERE j.id=c.bound_by;

CREATE TABLE channel_examples (
    space_id bigint NOT NULL REFERENCES channel_bindings ON DELETE CASCADE,
    message_id bigint NOT NULL CHECK (message_id>0),
    published_at timestamptz NOT NULL,
    changed_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL DEFAULT now()+interval '90 days',
    body text NOT NULL CHECK (length(body)<=4096),
    layout jsonb NOT NULL,
    photo_id text,
    visual text,
    retry_after timestamptz,
    PRIMARY KEY(space_id,message_id)
);
CREATE INDEX channel_examples_latest ON channel_examples(space_id,published_at DESC,message_id DESC);
CREATE INDEX channel_examples_expire ON channel_examples(expires_at);

CREATE FUNCTION reset_channel_examples() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF (NEW.channel_id,NEW.bound_by) IS DISTINCT FROM (OLD.channel_id,OLD.bound_by) OR NEW.examples_since IS DISTINCT FROM OLD.examples_since THEN
        NEW.examples_since := clock_timestamp();
        DELETE FROM channel_examples WHERE space_id=OLD.space_id;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER channel_examples_reset BEFORE UPDATE OF channel_id,bound_by,examples_since ON channel_bindings
    FOR EACH ROW EXECUTE FUNCTION reset_channel_examples();

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_channel_examples;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_channel_examples();
    DELETE FROM channel_examples WHERE expires_at<=now();
END $$;

CREATE FUNCTION remember_channel_post(scope bigint,sample jsonb) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    body_text text := btrim(sample->>'body');
    number bigint := (sample->>'number')::bigint;
    stamp bigint := (sample->>'date')::bigint;
    edited bigint := COALESCE((sample->>'edited')::bigint,0);
    media text := sample->>'photo';
BEGIN
    IF number IS NULL OR number<=0 OR stamp<1 OR stamp>extract(epoch FROM now())+300
       OR edited>extract(epoch FROM now())+300 OR body_text IS NULL OR length(body_text)>4096
       OR (body_text='' AND media IS NULL) OR length(media)>512 OR
       body_text ~* '(^/|[[:<:]](bearer|password|api[-_]?key|token|secret)[[:>:]]|[[:<:]]sk-|ghp_|tc_(live|test)_|AIza|-----BEGIN|[0-9]{6,12}:[a-z0-9_-]{30,}|[?&](code|key|state)=|[a-z0-9_=-]{64,})' THEN
        RETURN false;
    END IF;

    INSERT INTO channel_examples(space_id,message_id,published_at,changed_at,body,layout,photo_id)
        VALUES(scope,number,to_timestamp(stamp),to_timestamp(greatest(stamp,edited)),
               body_text,COALESCE(sample->'layout','[]'),media)
        ON CONFLICT(space_id,message_id) DO UPDATE SET
          changed_at=excluded.changed_at,body=excluded.body,layout=excluded.layout,photo_id=excluded.photo_id,
          visual=CASE WHEN channel_examples.photo_id=excluded.photo_id THEN channel_examples.visual END,
          retry_after=NULL
        WHERE excluded.changed_at>channel_examples.changed_at OR
              (excluded.changed_at=channel_examples.changed_at AND channel_examples.photo_id IS NULL AND excluded.photo_id IS NOT NULL);
    DELETE FROM channel_examples WHERE space_id=scope AND message_id IN (
        SELECT message_id FROM channel_examples WHERE space_id=scope
          ORDER BY published_at DESC,message_id DESC OFFSET 200);
    RETURN EXISTS (SELECT FROM channel_examples WHERE space_id=scope AND message_id=number);
END $$;

CREATE FUNCTION channel_intake(b bigint,o bigint,ev jsonb,capacity integer,live boolean)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    sample jsonb := ev->'channel_sample';
    target bigint := (ev->>'origin_channel_id')::bigint;
    scope bigint;
    connected channel_bindings;
    accepted boolean;
    saved boolean;
BEGIN
    IF ev->>'kind'='channel_observation' THEN
        FOR connected IN SELECT c.* FROM channel_bindings c JOIN memory_spaces m ON m.id=c.space_id
            WHERE (m.bot_id,m.owner_id,c.channel_id,c.direct)=(b,o,target,live)
              AND greatest((sample->>'date')::bigint,(sample->>'edited')::bigint)>=floor(extract(epoch FROM c.examples_since))
            ORDER BY c.space_id FOR UPDATE OF c
        LOOP
            PERFORM remember_channel_post(connected.space_id,sample);
        END LOOP;
        RETURN true;
    END IF;
    IF ev->>'kind' IS DISTINCT FROM 'channel_info' THEN
        RETURN false;
    END IF;

    -- The forward used to bind a channel is always metadata only. Older
    -- examples require a separate forward from the owner in the bound topic.
    -- A late retry must not turn a binding into an example or undo a clear.
    PERFORM pg_advisory_xact_lock(hashtextextended('channel-forward:'||b::text,(ev->>'update_id')::bigint));
    IF EXISTS (SELECT FROM updates WHERE (bot_id,update_id)=(b,(ev->>'update_id')::bigint)) THEN
        RETURN true;
    END IF;
    ev := ev-'channel_sample';
    accepted := CASE WHEN live THEN private_telegram_enqueue(b,o,ev,capacity) ELSE enqueue(b,o,ev,capacity) END;
    IF NOT accepted THEN
        RETURN false;
    END IF;
    SELECT memory_id INTO scope FROM updates WHERE (bot_id,owner_id,update_id)=(b,o,(ev->>'update_id')::bigint)
        AND event->>'kind'='channel_info';
    SELECT * INTO connected FROM channel_bindings WHERE (space_id,channel_id,direct)=(scope,target,live)
        AND COALESCE(prompt_until<=now(),true) FOR UPDATE;
    IF FOUND THEN
        saved := remember_channel_post(scope,sample);
        UPDATE updates SET event=event||jsonb_build_object('channel_saved',saved,'sample_binding',connected.bound_by)
            WHERE (bot_id,owner_id,update_id)=(b,o,(ev->>'update_id')::bigint);
    END IF;
    RETURN true;
END $$;

-- Telegram does not guarantee a channel update for messages sent by this
-- bot. Only a confirmed receipt may contribute an Atlas publication.
CREATE FUNCTION remember_channel_delivery() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    scope bigint;
    sample jsonb;
BEGIN
    SELECT v.space_id,jsonb_build_object('number',NEW.message_id,'body',v.caption,
        'date',floor(extract(epoch FROM now()))::bigint)
      INTO scope,sample FROM post_versions v JOIN channel_bindings c USING(space_id,channel_id)
      WHERE v.id=NEW.version_id AND c.channel_id=NEW.channel_id
        AND v.live_channel=c.direct FOR UPDATE OF c;
    IF FOUND THEN
        PERFORM remember_channel_post(scope,sample);
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER channel_example_receipt AFTER INSERT OR UPDATE OF state ON channel_deliveries
    FOR EACH ROW WHEN (NEW.state='sent' AND NEW.message_id IS NOT NULL) EXECUTE FUNCTION remember_channel_delivery();

ALTER FUNCTION channel_page(bigint,text) RENAME TO page_before_examples;
CREATE FUNCTION channel_page(scope bigint,body text) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    page jsonb := page_before_examples(scope,body);
    binding bigint;
BEGIN
    SELECT bound_by INTO binding FROM channel_bindings WHERE space_id=scope;
    IF binding IS NOT NULL THEN
        IF body LIKE '%Канал подключён%' THEN
            page := jsonb_set(page,'{text}',to_jsonb((page->>'text')||E'\n\n📚 Новые публикации сохраняю для идей и стиля. Старые можно переслать сюда. Подробнее — /channel memory.'));
        END IF;
        page := jsonb_insert(page,'{buttons,1}',jsonb_build_object('action','channel_nav','text','📚 Память канала',
            'selection',jsonb_build_object('op','examples','binding',binding)));
    END IF;
    RETURN page;
END $$;

ALTER FUNCTION channel_target(updates,bigint,boolean,boolean) RENAME TO target_before_examples;
CREATE FUNCTION channel_target(src updates,jid bigint,live boolean,can_publish boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    c channel_bindings;
    line text := btrim(src.event->>'text');
    nav text;
    summary text;
BEGIN
    IF src.event->>'kind'='callback' THEN
        SELECT k.selection->>'op' INTO nav FROM buttons k JOIN topics t ON t.current_menu=k.job_id
          JOIN jobs j ON j.id=k.job_id JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
          JOIN channel_bindings a ON a.space_id=u.memory_id AND a.bound_by::text=k.selection->>'binding'
          WHERE k.reserved_by=jid AND k.token::text=src.event->>'button' AND k.used_at IS NULL
            AND k.job_id=(src.event->>'message_id')::bigint AND k.expires_at>clock_timestamp()
            AND k.action='channel_nav' AND (u.memory_id,u.memory_generation)=(src.memory_id,src.memory_generation)
            AND (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id) FOR UPDATE OF a;
        line := CASE WHEN nav='examples' THEN '/channel memory' END;
    END IF;
    IF src.event ? 'channel_saved' THEN
        SELECT * INTO c FROM channel_bindings WHERE space_id=src.memory_id AND direct=live
            AND bound_by::text=src.event->>'sample_binding';
        RETURN jsonb_build_object('text',CASE WHEN FOUND AND src.event->'channel_saved'='true' THEN
            '📚 Публикация есть в памяти канала. Можно переслать ещё или попросить идеи для постов.'
            ELSE 'Пример не добавлен. Проверь привязку, тип публикации и отсутствие закрытых данных.' END);
    END IF;
    IF line IS NULL OR line NOT IN ('/channel memory','/channel memory clear')
       OR src.event ? 'assistant_action' OR src.event->>'kind' NOT IN ('text','callback') THEN
        RETURN target_before_examples(src,jid,live,can_publish);
    END IF;

    SELECT * INTO c FROM channel_bindings WHERE space_id=src.memory_id AND direct=live AND channel_id IS NOT NULL
      AND bound_by<jid FOR UPDATE;
    IF NOT FOUND THEN
        RETURN '{"text":"Сначала подключи свой канал через /channel connect в этой теме."}';
    END IF;
    IF line<>'/channel memory' THEN
        IF c.changed_by>jid THEN
            RETURN '{"text":"Открой актуальные настройки памяти канала."}';
        END IF;
        UPDATE channel_bindings SET examples_since=clock_timestamp(),changed_by=jid WHERE space_id=c.space_id;
        RETURN '{"text":"Архив очищен. Новые публикации снова будут пополнять память канала."}';
    END IF;

    SELECT format(E'📚 Память канала · %s\nПубликаций — %s, с фото — %s. Храню до 200 примеров на 90 дней.\n\n'
        'Для идей, анализа и черновиков передаю модели фрагменты постов и признаки оформления. '
        'Цвета и композицию обложек определяю локально.\n\n'
        'Чтобы добавить старые публикации, перешли их сюда из этого канала с видимым источником. '
        'Попробуй «Предложи идеи по моему каналу» или «Сделай пост с фото в стиле канала».\n'
        'Очистить архив — /channel memory clear.',c.channel_id,count(*),count(photo_id)) INTO summary
        FROM channel_examples WHERE space_id=c.space_id AND expires_at>now();
    RETURN jsonb_build_object('text',summary,'buttons',jsonb_build_array(channel_key('⬅️ Назад','status')));
END $$;

-- Backfill only receipts for this exact connection. Drafts and uncertain
-- deliveries are not history, and a previous binding cannot be revived.
INSERT INTO channel_examples(space_id,message_id,published_at,changed_at,body,layout,expires_at)
SELECT space_id,message_id,checked_at,checked_at,caption,'[]',checked_at+interval '90 days' FROM (
    SELECT v.space_id,d.message_id,d.checked_at,v.caption,
           row_number() OVER (PARTITION BY v.space_id ORDER BY d.checked_at DESC) AS position
    FROM channel_deliveries d JOIN post_versions v ON v.id=d.version_id AND v.channel_id=d.channel_id
      JOIN channel_bindings c ON c.space_id=v.space_id AND c.channel_id=v.channel_id AND c.direct=v.live_channel
    WHERE d.state='sent' AND d.message_id>0 AND d.job_id>c.bound_by AND d.checked_at>=c.examples_since
      AND d.checked_at>now()-interval '90 days' AND d.checked_at<=now()
      AND v.state='sent' AND v.caption !~* '(bearer |password|api[-_]?key|token=|secret|[[:<:]]sk-|ghp_|tc_(live|test)_|AIza|-----BEGIN)'
) recent WHERE position<=200;

CREATE FUNCTION channel_question(line text) RETURNS boolean LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT owner_lower(line) ~ '(^|[^а-яa-z])(пост(ы|а|у|е|ов|ом|ами|ах)?([^а-я]|$)|публикац|обложк|канал|стил[еяь]|рубрик|контент|иде[июяй]|блог|channel|posts?)'
       AND owner_lower(line) !~ '(подключ|отключ|согласов|одобри|расписан|запланир|поставь|планиру|добавь источник|завтра в|приостанов|не предлагай|возобнови|урок|отчет|задач|напомни|настрой|разреш[аи]|доступ|кошелек|wallet)'
$$;

-- A web research run may see the presentation conventions, never the
-- original examples as material for searches or for the cited facts.
CREATE FUNCTION channel_layout(scope bigint) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object(
        'bold_opening',count(*) FILTER(WHERE layout @> '[{"type":"bold","offset":0}]' OR body LIKE '**%')*2>=count(*),
        'blank_lines',count(*) FILTER(WHERE strpos(body,E'\n\n')>0)*2>=count(*),
        'bullet_list',count(*) FILTER(WHERE body ~ '(^|\n)[•—-] ')*2>=count(*),
        'closing_question',count(*) FILTER(WHERE right(btrim(body),1)='?')*2>=count(*))
    FROM (SELECT body,layout FROM channel_examples WHERE space_id=scope AND expires_at>now() AND body<>''
          ORDER BY published_at DESC,message_id DESC LIMIT 12) posts HAVING count(*)>0
$$;

-- Pictures stay in Telegram. The worker may fetch a thumbnail only for a
-- request in the same live scope. The model never sees file identifiers.
CREATE FUNCTION channel_visual(b bigint,o bigint,jid bigint,attempt_no integer,request jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    scope bigint;
    item channel_examples;
BEGIN
    SELECT m.id INTO scope FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON (p.bot_id,p.owner_id,p.revision)=(u.bot_id,u.owner_id,u.profile_revision)
      JOIN channel_bindings c ON c.space_id=m.id AND c.channel_id IS NOT NULL AND c.bound_by<jid
      WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no)
        AND u.event->>'kind'='assistant' AND channel_question(u.event->>'text')
        AND j.state='running' AND j.lease_until>now() AND p.profile->>'id'=m.provider_id::text
      FOR SHARE OF c;
    IF NOT FOUND THEN
        RETURN '{}';
    END IF;
    IF request ? 'layout' THEN
        RETURN COALESCE(channel_layout(scope),'{}');
    END IF;
    IF request ? 'number' THEN
        UPDATE channel_examples SET visual=left(request->>'visual',200),retry_after=now()+interval '1 hour'
          WHERE space_id=scope AND message_id=(request->>'number')::bigint
            AND photo_id=request->>'file_id' AND expires_at>now() AND visual IS NULL;
        RETURN jsonb_build_object('covers',(SELECT COALESCE(jsonb_agg(visual),'[]') FROM
            (SELECT visual FROM channel_examples WHERE space_id=scope AND expires_at>now() AND visual IS NOT NULL
             ORDER BY published_at DESC,message_id DESC LIMIT 3) designs));
    END IF;
    SELECT * INTO item FROM channel_examples WHERE space_id=scope AND expires_at>now()
        AND photo_id IS NOT NULL AND visual IS NULL AND (retry_after IS NULL OR retry_after<now())
        ORDER BY published_at DESC,message_id DESC LIMIT 1;
    IF NOT FOUND THEN
        RETURN '{}';
    END IF;
    RETURN jsonb_build_object('number',item.message_id,'file_id',item.photo_id,'kind','photo');
END $$;

CREATE FUNCTION channel_examples_context(scope bigint,line text) RETURNS jsonb
LANGUAGE sql STABLE AS $$
    WITH posts AS (
        SELECT message_id,published_at,body,layout,photo_id IS NOT NULL AS illustrated,visual
          FROM channel_examples WHERE space_id=scope AND expires_at>now()
    ), ranked AS (
        SELECT *,row_number() OVER (ORDER BY published_at DESC,message_id DESC) AS ordinal,
          (SELECT count(*) FROM (SELECT DISTINCT word FROM regexp_split_to_table(owner_lower(left(line,512)),'[^а-яa-z0-9]+') word
               WHERE length(word)>=5 AND strpos(owner_lower(body),word)>0) matching) AS score
          FROM posts WHERE body<>''
    ), selected AS (
        SELECT * FROM ranked ORDER BY (ordinal<=4) DESC,score DESC,ordinal LIMIT 8
    )
    SELECT jsonb_build_object('stored',count(*),'with_photos',count(*) FILTER(WHERE illustrated),
        'examples',(SELECT jsonb_agg(jsonb_build_object(
            'day',to_char(published_at AT TIME ZONE 'UTC','YYYY-MM-DD'),
            'excerpt',left(regexp_replace(body,'https?://[^[:space:]]+|@[[:alnum:]_]+','…','gi'),420),
            'formatting',(SELECT COALESCE(jsonb_agg(e),'[]') FROM (SELECT e FROM jsonb_array_elements(layout) e LIMIT 5) spans),
            'with_photo',illustrated) ORDER BY ordinal) FROM selected),
        'covers',(SELECT COALESCE(jsonb_agg(visual),'[]') FROM (SELECT visual FROM posts WHERE visual IS NOT NULL
            ORDER BY published_at DESC,message_id DESC LIMIT 3) designs))
    FROM posts
$$;

ALTER FUNCTION assistant_context(bigint,bigint,bigint,integer) RENAME TO context_before_examples;
CREATE FUNCTION assistant_context(b bigint,o bigint,jid bigint,attempt_no integer)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    ctx jsonb := context_before_examples(b,o,jid,attempt_no);
    src updates;
    samples jsonb;
    c channel_bindings;
BEGIN
    IF ctx IS NULL OR ctx='{}' THEN
        RETURN ctx;
    END IF;
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no) AND channel_question(u.event->>'text');
    IF NOT FOUND THEN
        RETURN ctx;
    END IF;
    SELECT * INTO c FROM channel_bindings WHERE space_id=src.memory_id AND bound_by<jid FOR SHARE;
    IF NOT FOUND THEN
        RETURN ctx;
    END IF;
    samples := channel_examples_context(src.memory_id,src.event->>'text');
    IF NOT src.event ? 'reply_to' AND owner_lower(src.event->>'text') ~
        '(новост|новую статью|последн[иые].*событи|в интернете|в сети|источники в|https?://|сегодняшн[ию].*(событи|курс|котиров))' THEN
        samples := (samples-'examples')||jsonb_build_object('layout',channel_layout(src.memory_id));
    END IF;
    IF samples->>'stored'='0' THEN
        RETURN jsonb_set(ctx,'{editorial_profile,channel_archive}',samples);
    END IF;
    UPDATE updates SET event=event||jsonb_build_object('example_binding',c.bound_by,'example_since',c.examples_since)
      WHERE (bot_id,update_id)=(b,src.update_id);
    RETURN jsonb_set(ctx,'{editorial_profile,channel_archive}',samples);
END $$;

ALTER FUNCTION assistant_decide(bigint,bigint,bigint,integer,jsonb) RENAME TO decide_before_examples;
CREATE FUNCTION assistant_decide(b bigint,o bigint,jid bigint,attempt_no integer,request jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    op text := request#>>'{intent,action}';
    prompt text := request#>>'{intent,prompt}';
    style text;
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no) AND u.event ? 'example_binding';
    IF FOUND THEN
        PERFORM 1 FROM channel_bindings c WHERE c.space_id=src.memory_id AND c.bound_by::text=src.event->>'example_binding'
          AND c.examples_since=(src.event->>'example_since')::timestamptz FOR SHARE;
        IF NOT FOUND THEN
            RETURN '{"blocked":true}';
        END IF;
        -- A publication example can influence wording, never dispatch an
        -- external tool, grant a permission, change settings or submit an order.
        IF op NOT IN ('answer','draft','photo_post','recall_draft','archive','channel_status','ideas','draw','redraw') THEN
            RETURN '{"invalid":true}';
        END IF;
        IF op='photo_post' AND jsonb_typeof(request#>'{intent,prompt}')='string' AND length(btrim(prompt)) BETWEEN 1 AND 600 THEN
            SELECT visual INTO style FROM channel_examples WHERE space_id=src.memory_id AND visual IS NOT NULL
              AND expires_at>now() ORDER BY published_at DESC,message_id DESC LIMIT 1;
            IF FOUND THEN
                request := jsonb_set(request,'{intent,prompt}',to_jsonb(prompt||E'\nОформление канала: '||style||
                    '. Новая сцена по теме этого поста. Без копирования прежнего сюжета.'));
            END IF;
        END IF;
    END IF;
    RETURN decide_before_examples(b,o,jid,attempt_no,request);
END $$;

INSERT INTO atlas_migrations(version) VALUES(79);
\endif
COMMIT;
