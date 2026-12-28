ALTER TABLE news
    ADD COLUMN publisher text CHECK (length(publisher) BETWEEN 1 AND 120),
    ADD COLUMN coverage integer NOT NULL DEFAULT 1 CHECK (coverage BETWEEN 1 AND 500),
    ADD COLUMN reactions jsonb NOT NULL DEFAULT '[]' CHECK (
        jsonb_typeof(reactions)='array' AND jsonb_array_length(reactions)<=3 AND octet_length(reactions::text)<16384);
CREATE INDEX news_important ON news(demo,published_at DESC,id DESC) WHERE important AND NOT withdrawn;
CREATE INDEX news_same_title ON news(demo,lower(title),published_at DESC);

-- Backfill the archive without notifying the owner or running existing rules on
-- stories from before web collection was enabled. Existing drafts stay intact.
ALTER TABLE content_clock ADD COLUMN discovery_since timestamptz NOT NULL DEFAULT now();
UPDATE content_clock SET next_at=now() WHERE task='feeds' AND (SELECT news FROM owner_preferences);

CREATE FUNCTION news_page(demo_mode boolean, topic text, cursor_id bigint, page_size int, term text)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    WITH marker AS (
        SELECT published_at, id FROM news WHERE id=cursor_id AND demo=demo_mode
    ), batch AS MATERIALIZED (
        SELECT n.* FROM news n
        WHERE n.demo=demo_mode AND n.important AND NOT n.withdrawn
          AND (topic='all' OR n.category=topic)
          AND (cursor_id IS NULL OR (n.published_at,n.id)<(SELECT published_at,id FROM marker))
          AND (term='' OR strpos(lower(concat_ws(' ',n.title,n.summary,n.publisher,split_part(n.url,'/',3))),
                                 lower(term))>0)
        ORDER BY n.published_at DESC,n.id DESC LIMIT page_size+1
    ), page AS (
        SELECT * FROM batch ORDER BY published_at DESC,id DESC LIMIT page_size
    )
    SELECT CASE WHEN length(term)<=120 AND (cursor_id IS NULL OR EXISTS (SELECT FROM marker))
        THEN jsonb_build_object(
            'items',coalesce(jsonb_agg(p ORDER BY p.published_at DESC,p.id DESC),'[]'),
            'next_before',CASE WHEN (SELECT count(*) FROM batch)>page_size
                               THEN (SELECT id FROM page ORDER BY published_at,id LIMIT 1) END)
        END FROM page p
$$;

CREATE OR REPLACE FUNCTION content_ingest(data jsonb, demo_mode boolean) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
    article record;
    count_new int := 0;
    topic text;
    significant boolean;
    since timestamptz;
BEGIN
    SELECT CASE WHEN demo_mode THEN '-infinity'::timestamptz ELSE discovery_since END
      INTO since FROM content_clock WHERE task='feeds';
    FOR article IN
        SELECT * FROM jsonb_to_recordset(data) AS x(title text, fact text, url text, published timestamptz,
            image_url text, publisher text, coverage int, reactions jsonb, category text, important boolean)
        WHERE published BETWEEN now()-interval '30 days' AND now()
          AND length(title) BETWEEN 1 AND 440 AND length(fact) BETWEEN 1 AND 440
          AND url LIKE 'https://%' AND length(url)<=1900
    LOOP
        topic := CASE WHEN article.category IN ('rates','regulation','markets') THEN article.category
            WHEN article.title || ' ' || article.fact ~* '(interest rate|monetary|inflation|ставк|инфляц|FOMC|rate decision)' THEN 'rates'
            WHEN article.title || ' ' || article.fact ~* '(регулир|лицензи|санкци|sanction|restriction|regulat|enforcement)' THEN 'regulation'
            ELSE 'markets' END;
        significant := coalesce(article.important,demo_mode AND
            (topic<>'markets' OR article.title ~* '(crisis|банкрот|прекращ|emergency)'));

        -- Discussion counts can change without altering a reviewed source.
        UPDATE news SET checked_at=now(),publisher=coalesce(article.publisher,publisher),
            coverage=greatest(coverage,coalesce(article.coverage,1)),
            reactions=coalesce(article.reactions,reactions),important=significant,
            withdrawn=withdrawn OR title<>article.title OR summary<>article.fact OR published_at<>article.published
        WHERE url=article.url AND demo=demo_mode;
        IF FOUND OR NOT significant THEN
            CONTINUE;
        END IF;

        -- A second distributor can surface the same wire headline in a later poll.
        IF NOT demo_mode AND EXISTS (SELECT FROM news n WHERE NOT n.demo
                AND lower(n.title)=lower(article.title) AND NOT n.withdrawn
                AND n.published_at BETWEEN article.published-interval '2 days' AND article.published+interval '2 days') THEN
            CONTINUE;
        END IF;

        WITH inserted AS (
            INSERT INTO news(title,summary,url,image_url,category,published_at,important,demo,publisher,coverage,reactions)
            VALUES(article.title,article.fact,article.url,article.image_url,topic,article.published,true,demo_mode,
                   article.publisher,coalesce(article.coverage,1),coalesce(article.reactions,'[]'))
            ON CONFLICT DO NOTHING RETURNING *
        ), alerts AS (
            INSERT INTO content_alerts(target,kind,summary)
            SELECT 'news_'||id,'news',left(title,160) FROM inserted
            WHERE published_at>greatest(since,now()-interval '24 hours')
        )
        SELECT count_new + count(*) INTO count_new FROM inserted;
    END LOOP;

    INSERT INTO automation_runs(rule,article,status)
    SELECT a.id,n.id,'queued' FROM automations a JOIN news n
    ON a.enabled AND a.category IN ('all',n.category)
    WHERE n.important AND NOT n.withdrawn AND n.demo=demo_mode
      AND n.published_at BETWEEN greatest(since,a.enabled_at,now()-interval '24 hours') AND now()
    ON CONFLICT DO NOTHING;
    RETURN count_new;
END;
$$;

-- A search index can return a headline without a distinct excerpt.
CREATE OR REPLACE FUNCTION content_source(kind text, item bigint, demo_mode boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    CASE kind
    WHEN 'custom' THEN
        RETURN jsonb_build_object('text','','links','[]'::jsonb);
    WHEN 'news' THEN
        RETURN (SELECT jsonb_build_object('id',id,'title',title,'summary',summary,'published_at',published_at,
                 'text',concat_ws(E'\n\n',title,nullif(summary,title)),'links',jsonb_build_array(url))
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

CREATE OR REPLACE FUNCTION media_news(n bigint, k text, instruction text) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    p jsonb;
BEGIN
    IF k IS NULL OR length(k) NOT BETWEEN 1 AND 100 THEN RETURN NULL; END IF;
    SELECT jsonb_build_object('kind','news','news_id',id,'idea',left(concat_ws('. ',title,nullif(summary,title)),900),
                              'source',url,'published_at',published_at,'demo',demo)
    INTO p FROM news WHERE id=n AND NOT withdrawn;
    IF NOT FOUND THEN RETURN NULL; END IF;
    IF instruction<>'' THEN
        p := p || jsonb_build_object('prompt',instruction);
    END IF;
    RETURN media_enqueue(CASE WHEN k LIKE 'user:%' THEN k ELSE 'news:' || k END,p);
END;
$$;
