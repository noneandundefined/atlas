BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=85) AS installed \gset
\if :installed
\else

-- Only a previously validated public search topic can be reused. It has
-- the same lifetime as the turn and is never extracted from a web page.
CREATE TABLE post_research (
    job_id bigint PRIMARY KEY REFERENCES memory_turns ON DELETE CASCADE,
    topic text NOT NULL CHECK (length(topic) BETWEEN 1 AND 220),
    fresh boolean NOT NULL
);

CREATE FUNCTION index_comparison(line text) RETURNS boolean LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT owner_lower(line) ~ '(^|[^а-яa-z0-9])((s[[:space:]]*&?[[:space:]]*p|сп|сипи)[[:space:]‑–—-]*500|spx|gspc)([^а-яa-z0-9]|$)'
       AND owner_lower(line) ~ '(^|[^а-яa-z0-9])((nasdaq|на[сз]дак)[[:space:]‑–—-]*100|ndx)([^а-яa-z0-9]|$)'
$$;

-- Accept a single missing letter in the rewrite verb. Never apply fuzzy
-- matching to subjects, approvals or other commands.
CREATE FUNCTION post_wording(line text) RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT regexp_replace(owner_lower(line),
        '(^|[^а-яa-z0-9])('||string_agg(overlay('переделай' placing '' from pos for 1),'|')||
        ')(?=$|[^а-яa-z0-9])','\1переделай','g')
      FROM generate_series(1,length('переделай')) pos
$$;

-- An additional subject, date, URL or asset ends the chain. An explicit
-- Telegram reply always goes through the more restrictive quote handler.
CREATE FUNCTION post_followup(line text) RETURNS boolean LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT owner_lower(line) ~ '(^|[^а-я])(переделай|перепиши|сделай|подготовь|оформи|напиши|давай)([^а-я]|$)'
       AND owner_lower(line) ~ '^([[:space:]!,.?–—-]|да|давай|ну|тогда|пожалуйста|переделай|перепиши|сделай|подготовь|оформи|напиши|еще|раз|из|по|это|этот|этого|этому|его|него|про|материал|текст|нормальный|готовый|понятный|аналитический|пост|в|для|мой|моего|тг|телеграм|telegram|канал|канала)+$'
$$;

CREATE FUNCTION post_search_plan(src updates,jid bigint) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    line text := src.event->>'text';
    implicit boolean;
    prev record;
    pair constant text := 'S&P 500 Nasdaq-100';
    plan jsonb := '{"mode":"post"}';
BEGIN
    IF line IS NULL OR src.event ? 'reply_to' THEN
        RETURN NULL;
    END IF;
    line := post_wording(line);
    implicit := line !~ '(^|[^а-я])(пост|публикацию)([^а-я]|$)';
    IF (implicit AND (line !~ '(переделай|перепиши)' OR NOT post_followup(line)))
       OR (NOT implicit AND NOT channel_question(line))
       OR line !~ '(^|[^а-я])(сделай|создай|напиши|подготовь|оформи|переделай|перепиши|придумай|нужен|хочу|давай)([^а-я]|$)'
       OR line ~ '(^|[^а-я])(не|нет|отмена|отмени)([^а-я]|$)|без (поиска|интернета|сети|источников)|опубликуй|отправь' THEN
        RETURN NULL;
    END IF;
    IF line ~ '(фото|картинк|иллюстрац|обложк|изображени)' THEN
        plan := '{"mode":"photo_post"}';
    END IF;
    IF line ~ 'https?://' THEN
        RETURN plan;
    END IF;
    IF index_comparison(line) THEN
        RETURN plan||jsonb_build_object('query',pair);
    END IF;
    IF NOT post_followup(line) THEN
        RETURN plan;
    END IF;

    FOR prev IN
        SELECT t.question,r.topic,r.fresh,u.event ? 'web_checked' AS researched,
               u.event ? 'reply_to' AS quoted,u.profile_revision,u.event ? 'compose' AS drafted
          FROM memory_turns t JOIN jobs j ON j.id=t.job_id JOIN updates u USING(bot_id,update_id)
          LEFT JOIN post_research r ON r.job_id=t.job_id
          WHERE t.space_id=src.memory_id AND t.job_id<jid AND t.expires_at>now() AND j.state='succeeded'
            AND (u.bot_id,u.owner_id,u.topic_id,u.memory_id,u.memory_generation)=
                (src.bot_id,src.owner_id,src.topic_id,src.memory_id,src.memory_generation)
            AND u.received_at BETWEEN src.received_at-interval '24 hours' AND src.received_at
          ORDER BY t.job_id DESC LIMIT 4
    LOOP
        EXIT WHEN prev.quoted OR prev.profile_revision IS DISTINCT FROM src.profile_revision;
        EXIT WHEN implicit AND prev.researched AND NOT prev.drafted AND NOT channel_question(prev.question);
        IF prev.researched AND prev.topic IS NOT NULL THEN
            RETURN plan||jsonb_build_object('query',prev.topic,'fresh',prev.fresh);
        END IF;
        -- Older releases kept sources but no search topic. Recover only
        -- the two known names, never the owner's message or a source title.
        IF prev.researched AND index_comparison(prev.question) THEN
            RETURN plan||jsonb_build_object('query',pair);
        END IF;
        EXIT WHEN NOT post_followup(post_wording(prev.question))
            AND owner_lower(btrim(prev.question)) !~ '^(че|что) это[?!. ]*$';
    END LOOP;
    RETURN CASE WHEN NOT implicit THEN plan END;
END $$;

ALTER FUNCTION assistant_context(bigint,bigint,bigint,integer) RENAME TO context_before_post_research;
CREATE FUNCTION assistant_context(b bigint,o bigint,jid bigint,attempt_no integer)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    ctx jsonb := context_before_post_research(b,o,jid,attempt_no);
    src updates;
    plan jsonb;
    archive jsonb := ctx#>'{editorial_profile,channel_archive}';
BEGIN
    IF ctx IS NULL OR ctx='{}' THEN
        RETURN ctx;
    END IF;
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no);
    plan := post_search_plan(src,jid);
    IF plan IS NULL THEN
        RETURN ctx;
    END IF;
    IF archive ? 'examples' AND (plan ? 'query' OR owner_lower(src.event->>'text') ~
            '(аналитик|аналитическ|сравни|котиров|по данным|по источникам|со ссылк|найди в|поищи)') THEN
        archive := (archive-'examples')||jsonb_build_object('layout',channel_layout(src.memory_id));
        ctx := jsonb_set(ctx,'{editorial_profile,channel_archive}',archive);
    END IF;
    RETURN ctx||jsonb_build_object('web_post_plan',plan);
END $$;

ALTER FUNCTION assistant_decide(bigint,bigint,bigint,integer,jsonb) RENAME TO decide_before_post_research;
CREATE FUNCTION assistant_decide(b bigint,o bigint,jid bigint,attempt_no integer,request jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    result jsonb;
    note text;
BEGIN
    result := decide_before_post_research(b,o,jid,attempt_no,request-'public_query'-'search_fresh'-'analysis_only');
    IF result->'finished' IS DISTINCT FROM 'true'::jsonb OR jsonb_typeof(request->'web_sources') IS DISTINCT FROM 'array' THEN
        RETURN result;
    END IF;
    IF jsonb_typeof(request->'public_query')='string' AND jsonb_typeof(request->'search_fresh')='boolean'
       AND request#>>'{intent,action}' IN ('answer','draft') THEN
        INSERT INTO post_research(job_id,topic,fresh)
          SELECT job_id,request->>'public_query',(request->>'search_fresh')::boolean FROM memory_turns WHERE job_id=jid;
    END IF;

    -- The evidence warning belongs to the owner, not to the publishable
    -- body. Update the private transcript and its outgoing message together.
    IF request->'analysis_only'='true' AND request#>>'{intent,action}'='draft' AND request->'web_sources'='[]' THEN
        UPDATE memory_turns t SET answer=E'📝 Черновик для обсуждения · без свежих данных\nНе удалось сверить цифры. Ниже сценарный разбор.\n\n'||d.body
          FROM dialogue_posts d WHERE d.job_id=jid AND t.job_id=d.job_id RETURNING t.answer INTO note;
        IF FOUND THEN
            UPDATE outbox SET payload=jsonb_set(payload,'{text}',to_jsonb(note))
              WHERE job_id=jid AND kind='local.sendMessage';
        END IF;
    END IF;
    RETURN result;
END $$;

INSERT INTO atlas_migrations(version) VALUES(85);
\endif
COMMIT;
