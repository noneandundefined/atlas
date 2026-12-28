CREATE TABLE IF NOT EXISTS news (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    title text NOT NULL CHECK (length(title) BETWEEN 1 AND 440),
    summary text NOT NULL CHECK (length(summary) BETWEEN 1 AND 440),
    url text UNIQUE NOT NULL,
    image_url text,
    category text NOT NULL,
    published_at timestamptz NOT NULL,
    checked_at timestamptz NOT NULL DEFAULT now(),
    demo boolean NOT NULL,
    important boolean NOT NULL,
    withdrawn boolean NOT NULL DEFAULT false,
    UNIQUE (title, summary, published_at)
);

CREATE INDEX IF NOT EXISTS news_recent ON news (published_at DESC, id DESC);

CREATE TABLE IF NOT EXISTS content_clock (
    task text PRIMARY KEY,
    next_at timestamptz NOT NULL DEFAULT now(),
    last_success timestamptz,
    error text
);
INSERT INTO content_clock(task) VALUES ('feeds') ON CONFLICT DO NOTHING;

CREATE TABLE IF NOT EXISTS automations (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    request_key text NOT NULL UNIQUE,
    category text NOT NULL CHECK (category IN ('rates','regulation','markets','all')),
    output text NOT NULL CHECK (output IN ('post','video')),
    channels jsonb NOT NULL,
    auto_publish boolean NOT NULL DEFAULT false,
    enabled boolean NOT NULL DEFAULT false,
    enabled_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS automation_runs (
    rule bigint REFERENCES automations NOT NULL,
    article bigint REFERENCES news NOT NULL,
    status text NOT NULL CHECK (status IN ('queued','running','failed','review','rendering')),
    attempts int NOT NULL DEFAULT 0,
    due_at timestamptz NOT NULL DEFAULT now(),
    analysis text,
    output_id bigint,
    error text,
    PRIMARY KEY (rule,article)
);

CREATE TABLE IF NOT EXISTS posts (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    request_key text UNIQUE NOT NULL,
    request_hash bytea NOT NULL,
    version int NOT NULL DEFAULT 1,
    source text NOT NULL CHECK (source IN ('custom','course','news','analysis','signal')),
    source_id bigint,
    snapshot jsonb NOT NULL,
    body text NOT NULL,
    links jsonb NOT NULL,
    channels jsonb NOT NULL,
    threads_text text,
    file_name text,
    file_data text,
    image_data text,
    logo boolean NOT NULL DEFAULT false,
    status text NOT NULL DEFAULT 'draft'
        CHECK (status IN ('draft','review','scheduled','sending','cancelled','published','failed','unknown')),
    rule bigint REFERENCES automations,
    auto_publish boolean NOT NULL DEFAULT false,
    ready_at timestamptz,
    due_at timestamptz,
    checked_at timestamptz,
    channel_id text,
    threads_rev text,
    updated_at timestamptz NOT NULL DEFAULT now(),
    error text,
    demo boolean NOT NULL,
    CHECK (source <> 'course' OR (NOT auto_publish AND channels = '["telegram"]')),
    CHECK (NOT auto_publish OR (source = 'news' AND ready_at IS NOT NULL AND due_at >= ready_at + interval '48 hours')),
    CHECK (jsonb_typeof(links)='array' AND jsonb_array_length(links)<=10),
    CHECK (jsonb_typeof(channels)='array' AND jsonb_array_length(channels) BETWEEN 1 AND 2
           AND channels <@ '["telegram","threads"]' AND jsonb_array_length(channels) =
           ((channels ? 'telegram')::int + (channels ? 'threads')::int)),
    CHECK (file_data IS NULL OR image_data IS NULL)
);

CREATE INDEX IF NOT EXISTS posts_due ON posts(due_at) WHERE status IN ('review','scheduled','sending');

-- Each destination has an independent receipt. Once a send has started, the
-- approved version and its destinations are immutable, even after a timeout.
CREATE TABLE IF NOT EXISTS post_deliveries (
    post_id bigint REFERENCES posts NOT NULL,
    channel text NOT NULL CHECK (channel IN ('telegram','threads')),
    version int NOT NULL,
    status text NOT NULL CHECK (status IN ('queued','sending','published','unknown','failed')),
    attempts int NOT NULL DEFAULT 0,
    next_at timestamptz NOT NULL DEFAULT now(),
    container_id text,
    remote_id text,
    error text,
    PRIMARY KEY (post_id,channel)
);

CREATE TABLE IF NOT EXISTS content_alerts (
    target text PRIMARY KEY,
    kind text NOT NULL,
    summary text NOT NULL
);

CREATE OR REPLACE FUNCTION content_ingest(data jsonb, demo_mode boolean) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
    article record;
    count_new int := 0;
BEGIN
    FOR article IN
        SELECT * FROM jsonb_to_recordset(data) AS x(title text, fact text, url text, published timestamptz,
                                                    image_url text)
        WHERE published BETWEEN now() - interval '30 days' AND now()
    LOOP
        -- A correction is not fresh corroboration of the earlier claim.
        UPDATE news SET checked_at=now(),
            withdrawn=withdrawn OR title<>article.title OR summary<>article.fact OR published_at<>article.published
        WHERE url=article.url AND demo=demo_mode;
        IF FOUND THEN
            CONTINUE;
        END IF;

        WITH classified AS (
            SELECT CASE WHEN article.title || ' ' || article.fact ~*
                       '(interest rate|monetary|inflation|ставк|инфляц|FOMC|rate decision)' THEN 'rates'
                        WHEN article.title || ' ' || article.fact ~*
                       '(регулир|лицензи|санкци|sanction|restriction|regulat|enforcement)' THEN 'regulation'
                        ELSE 'markets' END AS topic
        ), inserted AS (
            INSERT INTO news(title,summary,url,image_url,category,published_at,important,demo)
            SELECT article.title,article.fact,article.url,article.image_url,topic,article.published,
                   topic <> 'markets' OR article.title ~* '(crisis|банкрот|прекращ|emergency)',demo_mode
            FROM classified
            ON CONFLICT DO NOTHING RETURNING *
        ), alerts AS (
            INSERT INTO content_alerts(target,kind,summary)
            SELECT 'news_'||id,'news',left(title,160) FROM inserted
            WHERE important AND published_at > now()-interval '24 hours'
        )
        SELECT count_new + count(*) INTO count_new FROM inserted;
    END LOOP;

    INSERT INTO automation_runs(rule,article,status)
    SELECT a.id,n.id,'queued' FROM automations a JOIN news n
    ON a.enabled AND a.category IN ('all',n.category)
    WHERE n.important AND NOT n.withdrawn AND n.demo=demo_mode
      AND n.published_at BETWEEN greatest(a.enabled_at,now()-interval '24 hours') AND now()
    ON CONFLICT DO NOTHING;
    RETURN count_new;
END;
$$;

CREATE OR REPLACE FUNCTION content_source(kind text, item bigint, demo_mode boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    CASE kind
    WHEN 'custom' THEN
        RETURN jsonb_build_object('text','','links','[]'::jsonb);
    WHEN 'news' THEN
        RETURN (SELECT jsonb_build_object('id',id,'title',title,'summary',summary,'published_at',published_at,
                 'text',title || E'\n\n' || summary,'links',jsonb_build_array(url))
                FROM news WHERE id=item AND demo=demo_mode AND NOT withdrawn);
    WHEN 'course' THEN
        RETURN (SELECT jsonb_build_object('id',id,'title',title,'text',title,'links',sources,
                                         'artifact',artifact,'files',metadata->'files')
                FROM courses WHERE id=item AND status='ready');
    WHEN 'analysis','signal' THEN
        RETURN (SELECT jsonb_build_object('id',id,'text',data->>'summary','links',jsonb_build_array(data->>'source'),
                                         'data',data,'expires_at',expires_at)
                FROM market_signals WHERE id=item AND expires_at>now() AND (data->>'demo')::boolean=demo_mode);
    ELSE
        RETURN NULL;
    END CASE;
END;
$$;

-- Byte budget is conservative for Threads (in particular, emoji). Keep
-- every source intact. An author may supply a separate short version.
CREATE OR REPLACE FUNCTION content_wire(p posts, destination text) RETURNS text
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    suffix text;
    main text := p.body;
BEGIN
    SELECT coalesce(E'\n\n' || string_agg(link,E'\n'),'') INTO suffix
    FROM jsonb_array_elements_text(p.links) AS x(link);
    IF destination='threads' THEN
        main := coalesce(p.threads_text,p.body);
        IF p.threads_text IS NULL AND octet_length(main||suffix)>500 THEN
            main := left(main,497);
            WHILE length(main)>0 AND octet_length(main||'…'||suffix)>500 LOOP
                main := left(main,-1);
            END LOOP;
            main := regexp_replace(main,'[^[:space:]]+$','') || '…';
        END IF;
    END IF;
    RETURN main || suffix;
END;
$$;

CREATE OR REPLACE FUNCTION content_view(p posts) RETURNS jsonb
LANGUAGE sql STABLE AS $$
    SELECT (to_jsonb(p)-'file_data'-'image_data'-'request_key'-'request_hash'-'threads_rev'-'body')
      || jsonb_build_object('text',p.body,'has_image',p.image_data IS NOT NULL,
                            'telegram',CASE WHEN p.channels ? 'telegram' THEN content_wire(p,'telegram') END,
                            'threads',CASE WHEN p.channels ? 'threads' THEN content_wire(p,'threads') END,
                            'deliveries',coalesce((SELECT jsonb_agg(to_jsonb(d)-'container_id') FROM post_deliveries d
                                                  WHERE d.post_id=p.id),'[]'::jsonb));
$$;

CREATE OR REPLACE FUNCTION content_validate(p posts, final boolean) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    IF p.source='course' AND (p.channels <> '["telegram"]' OR p.auto_publish) THEN
        RETURN 'course_manual_telegram_only';
    END IF;
    IF p.source<>'news' AND p.auto_publish THEN
        RETURN 'auto_requires_news';
    END IF;
    IF jsonb_typeof(p.channels) IS DISTINCT FROM 'array' OR jsonb_typeof(p.links) IS DISTINCT FROM 'array' THEN
        RETURN 'invalid_lists';
    END IF;
    IF p.channels NOT IN ('["telegram"]','["threads"]','["telegram","threads"]','["threads","telegram"]') THEN
        RETURN 'invalid_channels';
    END IF;
    IF jsonb_array_length(p.links)>10 OR EXISTS (
        SELECT FROM jsonb_array_elements_text(p.links) AS x(url)
        WHERE url IS NULL OR length(url)>600 OR url !~ '^https://[a-zA-Z0-9.-]+(/[^[:space:]@]*)?$'
    ) THEN
        RETURN 'invalid_links';
    END IF;
    IF length(p.body)>12000 OR (final AND p.body !~ '[^[:space:]]') THEN
        RETURN 'invalid_text';
    END IF;
    IF final AND p.channels ? 'telegram' AND length(content_wire(p,'telegram')) >
                 (CASE WHEN p.image_data IS NOT NULL OR p.file_data IS NOT NULL THEN 1024 ELSE 4096 END) THEN
        RETURN 'telegram_length';
    END IF;
    IF final AND p.channels ? 'threads' AND
       (octet_length(content_wire(p,'threads'))>500 OR content_wire(p,'threads') LIKE '…%'
         OR p.threads_text !~ '[^[:space:]]' OR p.file_data IS NOT NULL OR p.image_data IS NOT NULL) THEN
        RETURN 'threads_requires_short_text_only';
    END IF;
    RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION content_create(data jsonb, demo_mode boolean, automation bigint DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    p posts;
    k text := data->>'key';
    hash bytea := sha256(convert_to(data::text,'UTF8'));
    reason text;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended(k,400));
    SELECT * INTO p FROM posts WHERE request_key=k;
    IF FOUND THEN
        IF p.request_hash<>hash THEN
            RETURN '{"error":"key_conflict"}';
        END IF;
        RETURN content_view(p);
    END IF;

    p.source := coalesce(data->>'source','custom');
    p.source_id := (data->>'source_id')::bigint;
    p.snapshot := content_source(p.source,p.source_id,demo_mode);
    IF p.snapshot IS NULL THEN
        RETURN '{"error":"source_unavailable"}';
    END IF;
    p.body := coalesce(data->>'text',p.snapshot->>'text','');
    p.links := coalesce(data->'links',p.snapshot->'links');
    p.channels := coalesce(data->'channels','["telegram"]'::jsonb);
    p.threads_text := data->>'threads_text';
    p.auto_publish := false;
    reason := content_validate(p,false);
    IF reason IS NOT NULL THEN
        RETURN jsonb_build_object('error',reason);
    END IF;

    INSERT INTO posts(request_key,request_hash,source,source_id,snapshot,body,links,channels,threads_text,rule,demo)
    VALUES (k,hash,p.source,p.source_id,p.snapshot,p.body,p.links,p.channels,p.threads_text,automation,demo_mode)
    RETURNING * INTO p;
    RETURN content_view(p);
END;
$$;

CREATE OR REPLACE FUNCTION content_change(action text, data jsonb, attachment text DEFAULT NULL, destination text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    p posts;
    reason text;
    when_due timestamptz;
BEGIN
    SELECT * INTO p FROM posts WHERE id=(data->>'id')::bigint FOR UPDATE;
    IF NOT FOUND THEN
        RETURN '{"error":"post_not_found"}';
    END IF;
    IF p.version IS DISTINCT FROM (data->>'version')::int THEN
        RETURN '{"error":"stale_version"}';
    END IF;
    IF p.status NOT IN ('draft','review','scheduled') THEN
        RETURN '{"error":"final_or_sending"}';
    END IF;

    CASE action
    WHEN 'cancel' THEN
        p.status := 'cancelled';
        p.due_at := NULL;
        p.auto_publish := false;
    WHEN 'review' THEN
        IF p.status <> 'draft' THEN
            RETURN '{"error":"draft_required"}';
        END IF;
        p.status := 'review';
        p.ready_at := now();
        p.channel_id := destination;
        p.threads_rev := (SELECT encode(sha256(sealed),'hex') FROM credentials WHERE name='threads' AND available);
        p.auto_publish := coalesce((data->>'auto_publish')::boolean,false);
        IF p.auto_publish THEN
            p.due_at := p.ready_at + interval '48 hours';
        END IF;
        IF p.auto_publish AND p.source='news' AND
           (p.body IS DISTINCT FROM p.snapshot->>'text' OR p.links IS DISTINCT FROM p.snapshot->'links'
            OR p.threads_text IS NOT NULL OR p.file_data IS NOT NULL OR p.image_data IS NOT NULL
            OR (p.channels ? 'threads' AND content_wire(p,'threads')<>content_wire(p,'telegram'))) THEN
            RETURN '{"error":"manual_review_required"}';
        END IF;
    WHEN 'approve','schedule' THEN
        IF p.status <> 'review' THEN
            RETURN '{"error":"review_required"}';
        END IF;
        IF action='schedule' THEN
            IF p.source='course' THEN
                RETURN '{"error":"course_manual_telegram_only"}';
            END IF;
            IF (data->>'due_at') IS NULL OR (data->>'due_at') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{5,8}Z$' THEN
                RETURN '{"error":"invalid_schedule"}';
            END IF;
            when_due := (data->>'due_at')::timestamptz;
            IF when_due<=now() THEN
                RETURN '{"error":"invalid_schedule"}';
            END IF;
        END IF;
        p.status := 'scheduled';
        p.auto_publish := false;
        p.due_at := coalesce(when_due,now());
    WHEN 'edit','file','image','remove' THEN
        IF action='edit' THEN
            p.body := coalesce(data->>'text',p.body);
            p.channels := coalesce(data->'channels',p.channels);
            p.links := coalesce(data->'links',p.links);
            IF data ? 'threads_text' THEN
                p.threads_text := data->>'threads_text';
            END IF;
        ELSIF action='file' THEN
            IF p.image_data IS NOT NULL THEN
                RETURN '{"error":"remove_image_first"}';
            END IF;
            IF data->>'format'='brief' AND attachment IS NOT NULL THEN
                p.file_name := 'atlas-investing-brief.txt';
                p.file_data := replace(encode(convert_to('Atlas Investing' || E'\n\n' ||
                             attachment || E'\n\n' || coalesce((SELECT string_agg(url,E'\n')
                             FROM jsonb_array_elements_text(p.links) AS l(url)),''), 'UTF8'),'base64'),E'\n','');
            ELSIF attachment IS NOT NULL THEN
                p.file_name := 'atlas-course.' || (data->>'format');
                p.file_data := attachment;
            ELSE
                p.file_name := 'atlas-investing.txt';
                p.file_data := replace(encode(convert_to('Atlas Investing' || E'\n\n' ||
                              content_wire(p,'telegram') || E'\n','UTF8'),'base64'),E'\n','');
            END IF;
        ELSIF action='image' THEN
            IF p.file_data IS NOT NULL OR attachment IS NULL THEN
                RETURN '{"error":"remove_attachment_first"}';
            END IF;
            p.logo := coalesce((data->>'logo')::boolean,false);
            p.image_data := attachment;
        ELSE
            p.file_name := NULL;
            p.file_data := NULL;
            p.image_data := NULL;
            p.logo := false;
        END IF;
        p.status := 'draft';
        p.version := p.version + 1;
        p.ready_at := NULL;
        p.due_at := NULL;
        p.auto_publish := false;
    ELSE
        RETURN '{"error":"unknown_action"}';
    END CASE;

    reason := content_validate(p,p.status IN ('review','scheduled'));
    IF reason IS NOT NULL THEN
        RETURN jsonb_build_object('error',reason);
    END IF;

    UPDATE posts SET version=p.version,body=p.body,links=p.links,channels=p.channels,threads_text=p.threads_text,
        file_data=p.file_data,file_name=p.file_name,image_data=p.image_data,logo=p.logo,
        status=p.status,ready_at=p.ready_at,auto_publish=p.auto_publish,due_at=p.due_at,error=NULL,updated_at=now(),
        channel_id=p.channel_id,threads_rev=p.threads_rev
    WHERE id=p.id RETURNING * INTO p;

    IF action='review' THEN
        INSERT INTO content_alerts VALUES ('post_'||p.id||'_'||p.version,'review','Черновик готов к проверке')
        ON CONFLICT DO NOTHING;
    END IF;
    RETURN content_view(p);
EXCEPTION WHEN invalid_datetime_format OR datetime_field_overflow THEN
    RETURN '{"error":"invalid_schedule"}';
END;
$$;

CREATE OR REPLACE FUNCTION content_authorized(p posts) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    n news;
BEGIN
    IF p.source IN ('news','analysis','signal','course')
       AND content_source(p.source,p.source_id,p.demo) IS DISTINCT FROM p.snapshot THEN
        RETURN false;
    END IF;
    IF NOT p.auto_publish THEN
        RETURN true;
    END IF;
    IF p.source <> 'news' OR p.ready_at IS NULL OR now() < p.ready_at+interval '48 hours'
       OR p.body IS DISTINCT FROM p.snapshot->>'text' OR p.links IS DISTINCT FROM p.snapshot->'links'
       OR p.threads_text IS NOT NULL OR p.file_data IS NOT NULL OR p.image_data IS NOT NULL
       OR (p.channels ? 'threads' AND content_wire(p,'threads')<>content_wire(p,'telegram'))
       OR (p.rule IS NOT NULL AND NOT EXISTS (
           SELECT FROM automations WHERE id=p.rule AND enabled AND auto_publish AND enabled_at<=p.ready_at
       )) THEN
        RETURN false;
    END IF;
    SELECT * INTO n FROM news WHERE id=p.source_id;
    RETURN FOUND AND NOT n.withdrawn AND n.important AND n.checked_at>=now()-interval '30 minutes'
           AND n.checked_at>=p.ready_at+interval '48 hours' AND n.published_at BETWEEN now()-interval '72 hours' AND now()
           AND n.title<>n.summary AND n.summary !~* '(гарантир|обеща.*доход|guaranteed|без риска)'
           AND length(n.summary)>=32;
END;
$$;

CREATE OR REPLACE FUNCTION content_settle(item bigint) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    result text;
BEGIN
    SELECT CASE WHEN bool_or(status IN ('sending','queued')) THEN 'sending'
                WHEN bool_or(status='unknown') THEN 'unknown'
                WHEN bool_or(status='failed') THEN 'failed'
                ELSE 'published' END INTO result
    FROM post_deliveries WHERE post_id=item;

    UPDATE posts SET status=result,updated_at=now(),error=(
        SELECT error FROM post_deliveries WHERE post_id=item AND error IS NOT NULL LIMIT 1
    ) WHERE id=item;
    IF result<>'sending' THEN
        INSERT INTO content_alerts VALUES ('delivery_'||item,'publication',
            CASE result WHEN 'published' THEN 'Публикация подтверждена'
                        WHEN 'unknown' THEN 'Требуется сверка публикации'
                        ELSE 'Ошибка публикации' END) ON CONFLICT DO NOTHING;
    END IF;
END;
$$;

-- Every transition into sending commits before I/O. Only a definitely
-- rejected request or a completed container creation can be retried.
CREATE OR REPLACE FUNCTION content_claim(demo_mode boolean, manual_allowed boolean, auto_allowed boolean, destination text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    p posts;
    d post_deliveries;
    item bigint;
BEGIN
    FOR item IN UPDATE post_deliveries SET status='unknown',error='interrupted'
                WHERE status='sending' AND next_at<now() RETURNING post_id LOOP
        PERFORM content_settle(item);
    END LOOP;

    SELECT * INTO p FROM posts WHERE (status='scheduled' OR (status='review' AND auto_publish))
        AND due_at<=now() AND demo=demo_mode ORDER BY due_at,id LIMIT 1 FOR UPDATE SKIP LOCKED;
    IF FOUND THEN
        IF NOT manual_allowed OR (p.auto_publish AND NOT auto_allowed)
           OR content_validate(p,true) IS NOT NULL OR NOT content_authorized(p) THEN
            UPDATE posts SET status='draft',auto_publish=false,due_at=NULL,checked_at=now(),updated_at=now(),
                error=CASE WHEN NOT manual_allowed OR (p.auto_publish AND NOT auto_allowed)
                           THEN 'publishing_disabled' ELSE 'revalidation_failed' END WHERE id=p.id;
            INSERT INTO content_alerts VALUES ('blocked_'||p.id||'_'||p.version,'publication',
                                              'Выпуск остановлен, проверьте источник и разрешения')
            ON CONFLICT DO NOTHING;
        ELSE
            UPDATE posts SET status='sending',updated_at=now(),checked_at=now() WHERE id=p.id;
            INSERT INTO post_deliveries(post_id,channel,version,status)
            SELECT p.id,value,p.version,'queued' FROM jsonb_array_elements_text(p.channels);
        END IF;
    END IF;
    SELECT * INTO d FROM post_deliveries WHERE status='queued' AND next_at<=now()
        ORDER BY next_at,post_id,channel LIMIT 1 FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    SELECT * INTO p FROM posts WHERE id=d.post_id FOR UPDATE;
    IF NOT manual_allowed OR p.demo<>demo_mode OR (p.auto_publish AND NOT auto_allowed)
       OR (d.channel='telegram' AND (destination IS NULL OR destination IS DISTINCT FROM p.channel_id))
       OR (d.channel='threads' AND NOT demo_mode AND NOT EXISTS (
           SELECT FROM credentials WHERE name='threads' AND available AND encode(sha256(sealed),'hex')=p.threads_rev
       ))
       OR p.version<>d.version OR p.status<>'sending' OR NOT content_authorized(p) THEN
        UPDATE post_deliveries SET status='failed',error='authorization_changed'
        WHERE post_id=p.id AND channel=d.channel;
        PERFORM content_settle(p.id);
        RETURN NULL;
    END IF;
    UPDATE post_deliveries SET status='sending',attempts=attempts+1,next_at=now()+interval '3 minutes'
        WHERE post_id=p.id AND channel=d.channel;
    RETURN jsonb_build_object('id',p.id,'channel',d.channel,'text',content_wire(p,d.channel),
        'file_name',p.file_name,'file',coalesce(p.file_data,p.image_data),'container',d.container_id,'threads_rev',p.threads_rev);
END;
$$;

CREATE OR REPLACE FUNCTION content_receipt(item bigint,destination text,result text,receipt text,reason text,delay int)
RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    UPDATE post_deliveries SET
        status=CASE WHEN result='queued' AND attempts>=5 THEN 'failed' ELSE result END,
        container_id=CASE WHEN result='queued' THEN coalesce(receipt,container_id) ELSE container_id END,
        remote_id=CASE WHEN result='published' THEN receipt END,
        error=reason,next_at=now()+make_interval(secs=>delay)
    WHERE post_id=item AND channel=destination AND status='sending';
    IF FOUND THEN
        PERFORM content_settle(item);
        RETURN true;
    END IF;
    RETURN false;
END;
$$;


CREATE OR REPLACE FUNCTION content_rule(data jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    a automations;
    channels jsonb := coalesce(data->'channels','["telegram"]');
BEGIN
    IF channels NOT IN ('["telegram"]','["threads"]','["telegram","threads"]','["threads","telegram"]') OR
        (data->>'output'='video' AND (data ? 'channels' OR data->'auto_publish'='true')) THEN
        RETURN '{"error":"invalid_channels"}';
    END IF;
    INSERT INTO automations(request_key,category,output,channels,auto_publish,enabled)
    VALUES(data->>'key',data->>'category',data->>'output',channels,coalesce((data->>'auto_publish')::boolean,false),
           coalesce((data->>'enabled')::boolean,false))
    ON CONFLICT(request_key) DO NOTHING RETURNING * INTO a;
    IF NOT FOUND THEN
        SELECT * INTO a FROM automations WHERE request_key=data->>'key';
        IF a.category<>data->>'category' OR a.output<>data->>'output' OR a.channels<>channels
            OR a.auto_publish<>coalesce((data->>'auto_publish')::boolean,false) THEN
            RETURN '{"error":"key_conflict"}';
        END IF;
    END IF;
    RETURN to_jsonb(a)-'request_key';
END;
$$;

CREATE OR REPLACE FUNCTION content_work(demo_mode boolean) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    job automation_runs;
BEGIN
    UPDATE automation_runs SET status='failed',error='interrupted'
    WHERE status='running' AND due_at<=now() AND attempts>=3;
    SELECT r.* INTO job FROM automation_runs r JOIN automations a ON a.id=r.rule JOIN news n ON n.id=r.article
      WHERE a.enabled AND n.demo=demo_mode AND r.status IN ('queued','running') AND r.due_at<=now()
      ORDER BY r.due_at LIMIT 1 FOR UPDATE OF r SKIP LOCKED;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    UPDATE automation_runs SET status='running',attempts=attempts+1,due_at=now()+interval '5 minutes'
    WHERE rule=job.rule AND article=job.article RETURNING * INTO job;
    RETURN to_jsonb(job) || jsonb_build_object('source',content_source('news',job.article,demo_mode));
END;
$$;

CREATE OR REPLACE FUNCTION content_finish(work jsonb, explanation text, demo_mode boolean, destination text)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    job automation_runs;
    a automations;
    request_key text;
    outcome jsonb;
    item bigint;
    failure text;
BEGIN
    SELECT * INTO job FROM automation_runs
    WHERE rule=(work->>'rule')::bigint AND article=(work->>'article')::bigint
          AND status='running' AND attempts=(work->>'attempts')::int FOR UPDATE;
    IF NOT FOUND THEN
        RETURN false;
    END IF;

    SELECT * INTO a FROM automations WHERE id=job.rule FOR UPDATE;
    request_key := 'auto:'||a.id||':'||job.article;
    IF NOT a.enabled OR NOT EXISTS (
        SELECT FROM news WHERE id=job.article AND demo=demo_mode AND NOT withdrawn
          AND published_at>=greatest(a.enabled_at,now()-interval '24 hours')
    ) THEN
        failure := 'disabled_or_expired';
    ELSIF explanation IS NULL THEN
        failure := 'analysis_unavailable';
    ELSIF a.output='video' THEN
        item := media_news(job.article,request_key);
        IF item IS NULL THEN
            failure := 'render_unavailable';
        END IF;
    ELSE
        outcome := content_create(jsonb_build_object('key',request_key,'source','news','source_id',job.article,
                                                    'channels',a.channels),demo_mode,a.id);
        IF outcome ? 'id' THEN
            item := (outcome->>'id')::bigint;
            outcome := content_change('review',jsonb_build_object('id',item,'version',1,'auto_publish',a.auto_publish),NULL,destination);
            IF outcome->>'error' IS NOT NULL AND a.auto_publish THEN
                outcome := content_change('review',jsonb_build_object('id',item,'version',1),NULL,destination);
            END IF;
        END IF;
        failure := outcome->>'error';
    END IF;

    UPDATE automation_runs SET output_id=item,analysis=explanation,error=failure,due_at=now()+interval '60 seconds',
      status=CASE WHEN failure IS NULL THEN CASE a.output WHEN 'video' THEN 'rendering' ELSE 'review' END
                  WHEN failure IN ('analysis_unavailable','render_unavailable') AND attempts<3 THEN 'queued'
                  ELSE 'failed' END
    WHERE rule=job.rule AND article=job.article;
    RETURN true;
END;
$$;
