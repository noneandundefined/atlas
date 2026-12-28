-- Null marks an earlier approved representation with literal URLs. Never
-- rewrite a scheduled delivery, a post under review, or published history.
ALTER TABLE posts ADD COLUMN link_titles jsonb CHECK (jsonb_typeof(link_titles)='array');

CREATE FUNCTION content_default_titles(urls jsonb) RETURNS jsonb
LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT coalesce(jsonb_agg(CASE WHEN jsonb_array_length(urls)=1 THEN 'Читать источник'
        ELSE 'Источник ' || ordinal END ORDER BY ordinal),'[]'::jsonb)
    FROM jsonb_array_elements(CASE WHEN jsonb_typeof(urls)='array' THEN urls ELSE '[]' END)
        WITH ORDINALITY AS u(url,ordinal);
$$;

CREATE FUNCTION content_titles_valid(urls jsonb, titles jsonb) RETURNS boolean
LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    IF jsonb_typeof(titles) IS DISTINCT FROM 'array' OR jsonb_typeof(urls) IS DISTINCT FROM 'array' THEN
        RETURN false;
    END IF;
    RETURN jsonb_array_length(titles)=jsonb_array_length(urls) AND NOT EXISTS (
        SELECT FROM jsonb_array_elements(titles) AS t(label)
        WHERE jsonb_typeof(label)<>'string' OR length(label#>>'{}') NOT BETWEEN 1 AND 80
           OR btrim(label#>>'{}')<>(label#>>'{}') OR (label#>>'{}') ~* '[[:cntrl:]]|https?://'
    );
END;
$$;

UPDATE posts SET link_titles=content_default_titles(links),
    version=version+CASE WHEN links='[]'::jsonb THEN 0 ELSE 1 END
WHERE status='draft';

-- Keep the plain wire format for Threads, exported TXT files and automatic
-- source comparisons. Telegram uses the same labelled caption for review and delivery.
CREATE FUNCTION content_telegram(p posts) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN p.link_titles IS NULL THEN content_wire(p,'telegram')
        ELSE p.body || coalesce(E'\n\n' || (SELECT string_agg(label,E'\n' ORDER BY ordinal)
            FROM jsonb_array_elements_text(p.link_titles) WITH ORDINALITY AS t(label,ordinal)),'') END;
$$;

ALTER FUNCTION content_view(posts) RENAME TO content_plain_view;

CREATE FUNCTION content_view(p posts) RETURNS jsonb
LANGUAGE sql STABLE AS $$
    SELECT content_plain_view(p) || jsonb_build_object(
        'telegram',CASE WHEN p.channels ? 'telegram' THEN content_telegram(p) END);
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
        WHERE url IS NULL OR length(url)>600 OR position(chr(92) IN url)>0 OR url ~ '[[:cntrl:]]' OR url !~ '^https://[a-zA-Z0-9.-]+(/[^[:space:]@]*)?$'
    ) THEN
        RETURN 'invalid_links';
    END IF;
    IF length(p.body)>12000 OR (final AND p.body !~ '[^[:space:]]') THEN
        RETURN 'invalid_text';
    END IF;
    IF final AND p.link_titles IS NOT NULL AND NOT content_titles_valid(p.links,p.link_titles) THEN
        RETURN 'invalid_link_titles';
    END IF;
    IF final AND p.channels ? 'telegram' AND length(content_telegram(p)) >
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
    p.entities := coalesce(data->'entities','[]'::jsonb);
    p.links := coalesce(data->'links',p.snapshot->'links');
    p.link_titles := coalesce(data->'link_titles',content_default_titles(p.links));
    IF NOT content_titles_valid(p.links,p.link_titles) THEN
        RETURN '{"error":"invalid_link_titles"}';
    END IF;
    p.channels := coalesce(data->'channels','["telegram"]'::jsonb);
    p.threads_text := data->>'threads_text';
    p.auto_publish := false;
    reason := content_validate(p,false);
    IF reason IS NOT NULL THEN
        RETURN jsonb_build_object('error',reason);
    END IF;

    INSERT INTO posts(request_key,request_hash,source,source_id,snapshot,body,entities,links,link_titles,channels,threads_text,rule,demo)
    VALUES (k,hash,p.source,p.source_id,p.snapshot,p.body,p.entities,p.links,p.link_titles,p.channels,p.threads_text,automation,demo_mode)
    RETURNING * INTO p;
    RETURN content_view(p);
END;
$$;

-- Keep title edits in the original transactional approval state machine.
-- Changing a destination without specifying titles resets the captions.
ALTER FUNCTION content_change(text,jsonb,text,text) RENAME TO content_change_formatted;

CREATE FUNCTION content_change(action text, data jsonb, attachment text DEFAULT NULL, destination text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    outcome jsonb;
    current_post posts;
    urls jsonb;
    titles jsonb;
BEGIN
    IF action='edit' OR (action='review' AND (data->>'auto_publish')::boolean) THEN
        SELECT * INTO current_post FROM posts WHERE id=(data->>'id')::bigint
            AND version=(data->>'version')::int FOR UPDATE;
        IF FOUND AND action='edit' THEN
            urls := coalesce(data->'links',current_post.links);
            titles := coalesce(data->'link_titles',
                CASE WHEN urls=current_post.links THEN current_post.link_titles END,
                content_default_titles(urls));
            IF NOT content_titles_valid(urls,titles) THEN
                RETURN '{"error":"invalid_link_titles"}';
            END IF;
        ELSIF FOUND AND current_post.link_titles IS NOT NULL
              AND current_post.link_titles<>content_default_titles(current_post.links) THEN
            RETURN '{"error":"manual_review_required"}';
        END IF;
    END IF;

    outcome := content_change_formatted(action,data,attachment,destination);
    IF action='edit' AND outcome ? 'id' THEN
        UPDATE posts SET link_titles=titles WHERE id=current_post.id
            RETURNING content_view(posts) INTO outcome;
    END IF;
    RETURN outcome;
END;
$$;

CREATE OR REPLACE FUNCTION content_claim(demo_mode boolean, manual_allowed boolean, auto_allowed boolean, destination text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    delivery jsonb;
BEGIN
    delivery := content_reserve_delivery(demo_mode,manual_allowed,auto_allowed,destination);
    IF delivery->>'channel'='telegram' THEN
        RETURN delivery || (SELECT jsonb_build_object(
            'text',content_telegram(p),'entities',p.entities,'body_bytes',octet_length(p.body),
            'source_urls',CASE WHEN p.link_titles IS NOT NULL THEN p.links END)
            FROM posts p WHERE p.id=(delivery->>'id')::bigint);
    END IF;
    RETURN delivery;
END;
$$;
