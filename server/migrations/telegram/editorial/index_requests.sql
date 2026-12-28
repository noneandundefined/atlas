-- Recognise the same public index names as the research validator, including
-- Russian spellings. Do not treat price decimals or longer tickers as indices.
CREATE OR REPLACE FUNCTION index_comparison(line text) RETURNS boolean LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT q ~ '(^|[^а-яa-z0-9_])((s[[:space:]]*&?[[:space:]]*p|сп|си[[:space:]-]*пи|эс[[:space:]-]+[эе]нд[[:space:]-]+пи)[[:space:]‐‑‒–—−-]*500|spx|gspc)(?![а-яa-z0-9_]|[.,][0-9])'
       AND q ~ '(^|[^а-яa-z0-9_])((nasdaq|н[аэ][сз]д[аэ]к)[[:space:]‐‑‒–—−-]*100|ndx)(?![а-яa-z0-9_]|[.,][0-9])'
      FROM (SELECT owner_lower(line) q) normalized
$$;

ALTER FUNCTION post_search_plan(updates,bigint) RENAME TO post_plan_before_index_requests;
CREATE FUNCTION post_search_plan(src updates,jid bigint) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    line text := owner_lower(btrim(src.event->>'text'));
    plan jsonb;
BEGIN
    IF line IS NULL OR src.event ?| ARRAY['file_id','reply_to','prompt_id','forward_origin','quoted'] THEN
        RETURN NULL;
    END IF;
    IF line !~ '(^|[^а-яa-z0-9_])(пост|публикаци[яю])([^а-яa-z0-9_]|$)' THEN
        RETURN post_plan_before_index_requests(src,jid);
    END IF;
    IF line ~ '^[[:space:]]*/|без[[:space:]]+(веба|веб-поиска|онлайна|поиска|интернета|сети|источников)'
       OR line ~ '(^|[^а-я])(выложи|публикуй|размести|опрос|викторин|голосован|видео|купи|продай|ордер|заявк)' THEN
        RETURN NULL;
    END IF;

    -- Normalise only a local copy. The original owner request, including the
    -- horizon and questions, goes to the writer. Keep the existing exclusions
    -- for negations, links, scheduling and requests to publish.
    IF line ~ '(^|[^а-я])(нужно|надо|нужна|нужен|составь|набросай)([^а-я]|$)'
       OR line ~ '^(пост|публикация)[[:space:]]+(в|для|про|о|по)[[:space:]]' THEN
        src.event := jsonb_set(src.event,'{text}',to_jsonb('напиши пост '||line));
    END IF;
    plan := post_plan_before_index_requests(src,jid);
    IF plan->>'mode'='post' AND plan ? 'query' AND index_comparison(line) THEN
        RETURN plan||jsonb_build_object('action','web_search','fresh',line !~ 'без (свежих|актуальных|новых)');
    END IF;
    RETURN plan;
END $$;
