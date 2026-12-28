-- The numeric event key is part of the Bank of Russia permalink. No other
-- query strings, additional parameters or external domains are accepted.
CREATE FUNCTION official_event_link(n news_observations) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT COALESCE(n.kind='rss' AND n.address='https://www.cbr.ru/rss/eventrss'
       AND n.primary_url ~ '^https://www\.cbr\.ru/press/event/\?id=[1-9][0-9]{0,9}$',false)
$$;

-- Only the topic classifier sees this copy. The original source, headline
-- and fact remain intact in the article and in the evidence record.
ALTER FUNCTION editorial_angles(news_observations) RENAME TO angles_before_official_feeds;
CREATE FUNCTION editorial_angles(n news_observations)
RETURNS TABLE(dilemma text,contrast text,checklist text,discussion text) LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    IF n.kind='rss' AND n.address IN ('https://www.federalreserve.gov/feeds/press_all.xml',
            'https://www.federalreserve.gov/feeds/speeches.xml','https://www.cbr.ru/rss/eventrss') THEN
        IF owner_lower(n.fact) !~ '(ключев.{0,6} ставк|ставк.{0,20}(цб|фрс)|federal funds rate|fomc statement|interest rate decision)' THEN
            n.title := '';
            n.fact := regexp_replace(owner_lower(n.fact),'(фрс|federal reserve|fomc|банк россии|центробанк)','','g');
        END IF;
    END IF;
    RETURN QUERY SELECT * FROM angles_before_official_feeds(n);
END $$;

-- Keep the validation of the original public projection in migration 021.
CREATE OR REPLACE FUNCTION project_before_statistics(v post_versions) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    n news_observations;
    url text;
    links jsonb := '[]';
    caption text;
BEGIN
    SELECT * INTO n FROM news_observations WHERE id=v.observation_id AND space_id=v.space_id;
    IF NOT FOUND OR v.note IS NOT NULL OR NOT supported_text(v.body,n)
       OR substring(v.image FROM 1 FOR 8)<>decode('89504e470d0a1a0a','hex')
       OR (n.title||' '||v.body) ~* '(://|www\.|t\.me/|@|[[:<:]](token|session|secret|password|api_key)[[:>:]]|(^|[[:space:]])/[a-z]|[a-z0-9-]+\.[a-z]{2,}|[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)' THEN
        RETURN NULL;
    END IF;
    IF n.kind='education' THEN
        IF n.primary_url<>'учебный расчёт Atlas' OR lesson_fact(n.terms::jsonb) IS DISTINCT FROM n.fact THEN
            RETURN NULL;
        END IF;
    ELSE
        IF (n.primary_url !~ '^https://([a-z0-9-]+\.)+[a-z]{2,63}/[a-zA-Z0-9_./~-]+$'
            AND NOT official_event_link(n))
            OR n.primary_url ~* '(\.\.|//[^/]*(localhost|intranet)|\.(local|internal|lan|home|localhost|onion|invalid)/|t\.me/|telegram\.(me|org)/|(^|[./_-])(admin|login|session|secret|token|private|oauth|auth|api|bot|webhook|invite|redirect)([./_-]|$))'
            OR NOT EXISTS (SELECT FROM editorial_materials permitted WHERE permitted.space_id=v.space_id
                AND permitted.kind='source' AND split_part(permitted.content,'/',3)=split_part(n.primary_url,'/',3)) THEN
            RETURN NULL;
        END IF;
        links := jsonb_build_array(n.primary_url);
    END IF;
    caption := 'Демо · '||v.body||E'\n\nИсточник — '||n.primary_url;
    IF v.public_function IS NOT NULL THEN
        url := standalone_url(v.space_id,v.public_function);
        IF url IS NULL THEN
            RETURN NULL;
        END IF;
        links := links||jsonb_build_array(url);
        caption := caption||E'\nИнструмент — '||url;
    END IF;
    IF length(caption)>850 THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object('text',caption,'links',links,
        'attachments',jsonb_build_array(jsonb_build_object('type','image/png','sha256',encode(sha256(v.image),'hex'))));
END $$;
