BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=86) AS installed \gset
\if :installed
\else

-- Only presentation choices survive the screenshot. The schema deliberately
-- has no field for names, claims, quotations or instructions.
CREATE FUNCTION valid_channel_style(style jsonb) RETURNS boolean LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT (
        jsonb_typeof(style)='object'
        AND style-'heading'-'paragraphs'-'emphasis'-'sources'-'cover'='{}'
        AND style->'heading' IN ('"market"','"topic"','"none"')
        AND style->'paragraphs' IN ('"separate"','"compact"')
        AND style->'emphasis' IN ('"selective"','"none"')
        AND style->'sources' IN ('"footer"','"inline"','"none"')
        AND style->'cover' IN ('"editorial_photo"','"illustration"','"chart"','"none"')
    ) IS TRUE
$$;

CREATE TABLE channel_style_references (
    space_id bigint PRIMARY KEY REFERENCES memory_spaces ON DELETE CASCADE,
    job_id bigint NOT NULL REFERENCES jobs,
    style jsonb NOT NULL CHECK (valid_channel_style(style)),
    expires_at timestamptz NOT NULL DEFAULT now()+interval '90 days'
);

CREATE FUNCTION forget_channel_style() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM channel_style_references WHERE space_id=OLD.id;
    RETURN NEW;
END $$;

CREATE TRIGGER clear_channel_style AFTER UPDATE OF generation ON memory_spaces
    FOR EACH ROW WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION forget_channel_style();

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_post_style;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_post_style();
    DELETE FROM channel_style_references WHERE expires_at<=now();
END $$;

CREATE FUNCTION channel_style_requested(line text) RETURNS boolean LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT owner_lower(btrim(line)) ~
        '^(вот[[:space:]]+)?(в (таком|этом) стиле (должен быть|делай|оформляй|пиши) пост|запомни (этот )?стиль( постов| канала)?|(используй|сохрани|возьми) (этот )?(стиль (канала|постов)|пример оформления))[.![:space:]]*$'
$$;

ALTER FUNCTION material_input(bigint,bigint,bigint,integer) RENAME TO material_before_post_style;
CREATE FUNCTION material_input(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN EXISTS (SELECT FROM jsonb_array_elements(input->'parts') p
                 WHERE p->>'kind' IN ('photo','document') AND channel_style_requested(p->>'text')) THEN
               input||jsonb_build_object('style_reference',true) ELSE input END
      FROM (SELECT material_before_post_style(p_bot,p_owner,p_job,p_attempt) AS input) source
$$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_post_style;
CREATE FUNCTION finish_dialog(b bigint,o bigint,jid bigint,attempt_no integer,answer jsonb,ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    style jsonb := answer->'style_reference';
    scope bigint;
    saved boolean;
BEGIN
    IF style IS NULL THEN
        RETURN finish_before_post_style(b,o,jid,attempt_no,answer,ttl);
    END IF;

    answer := answer-'style_reference';
    SELECT m.id INTO scope FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON (m.id,m.generation)=(u.memory_id,u.memory_generation)
      WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no)
        AND j.state='running' AND j.lease_until>now()
      FOR UPDATE OF m;

    IF NOT valid_channel_style(style)
       OR scope IS NULL OR NOT attachment_model_allowed(b,o,jid,attempt_no)
       OR material_input(b,o,jid,attempt_no)->'style_reference' IS DISTINCT FROM 'true'::jsonb THEN
        RETURN finish_before_post_style(b,o,jid,attempt_no,
            (answer-'material')||'{"text":"Не удалось сохранить образец оформления. Пришли изображение поста с подписью «Запомни этот стиль постов»."}',
            ttl);
    END IF;
    INSERT INTO channel_style_references(space_id,job_id,style) VALUES(scope,jid,style)
      ON CONFLICT(space_id) DO UPDATE SET job_id=excluded.job_id,style=excluded.style,expires_at=excluded.expires_at
      WHERE channel_style_references.job_id<excluded.job_id RETURNING true INTO saved;
    IF NOT COALESCE(saved,false) THEN
        answer := jsonb_set(answer,'{text}',to_jsonb('Для этого проекта уже сохранён более новый образец оформления.'::text));
    END IF;
    IF NOT finish_before_post_style(b,o,jid,attempt_no,answer,ttl) THEN
        RAISE EXCEPTION 'style reference lost its running job';
    END IF;
    RETURN true;
END $$;

-- If the owner has yet to select a screenshot, use the market rubric only
-- when it is the prevailing opening in the most recent channel posts.
CREATE FUNCTION channel_style_profile(scope bigint) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT COALESCE((SELECT style FROM channel_style_references WHERE space_id=scope AND expires_at>now()),
        (SELECT jsonb_build_object('heading','market','paragraphs','separate','emphasis','selective','sources','footer',
            'cover',CASE WHEN count(photo_id)*2>=count(*) THEN 'editorial_photo' ELSE 'none' END)
         FROM (SELECT body,photo_id FROM channel_examples WHERE space_id=scope AND expires_at>now() AND body<>''
               ORDER BY published_at DESC,message_id DESC LIMIT 12) posts
         HAVING count(*)>0 AND count(*) FILTER(WHERE owner_lower(body) ~
             '^[*_[:space:]]*важное на рынке([[:space:]|*_—–-]|$)')*2>count(*)))
$$;

ALTER FUNCTION channel_layout(bigint) RENAME TO layout_before_post_style;
CREATE FUNCTION channel_layout(scope bigint) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN style IS NULL THEN layout ELSE
        COALESCE(layout,'{}')||jsonb_build_object('reference',style) END
      FROM (SELECT layout_before_post_style(scope) AS layout,channel_style_profile(scope) AS style) profile
$$;

ALTER FUNCTION assistant_context(bigint,bigint,bigint,integer) RENAME TO context_before_post_style;
CREATE FUNCTION assistant_context(b bigint,o bigint,jid bigint,attempt_no integer)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    ctx jsonb := context_before_post_style(b,o,jid,attempt_no);
    src updates;
    style jsonb;
    archive jsonb;
BEGIN
    IF ctx IS NULL OR ctx='{}' THEN
        RETURN ctx;
    END IF;
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no)
        AND (channel_question(u.event->>'text') OR ctx ? 'web_post_plan');
    IF NOT FOUND THEN
        RETURN ctx;
    END IF;
    style := channel_style_profile(src.memory_id);
    IF style IS NULL THEN
        RETURN ctx;
    END IF;
    archive := COALESCE(ctx#>'{editorial_profile,channel_archive}','{"stored":0}');
    RETURN jsonb_set(ctx,'{editorial_profile,channel_archive}',archive||jsonb_build_object('reference',style));
END $$;

ALTER FUNCTION assistant_decide(bigint,bigint,bigint,integer,jsonb) RENAME TO decide_before_post_style;
CREATE FUNCTION assistant_decide(b bigint,o bigint,jid bigint,attempt_no integer,request jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    style jsonb;
    body text := btrim(request#>>'{intent,text}');
    prompt text := btrim(request#>>'{intent,prompt}');
    op text := request#>>'{intent,action}';
    headline constant text := '**Важное на рынке**';
    cover text;
BEGIN
    IF op NOT IN ('draft','photo_post') THEN
        RETURN decide_before_post_style(b,o,jid,attempt_no,request);
    END IF;
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no)
        AND j.state='running' AND j.lease_until>now() AND u.event->>'kind'='assistant';
    style := channel_style_profile(src.memory_id);
    IF style IS NULL OR owner_lower(src.event->>'text') ~ '(без (оформления|заголовка)|другой стиль)' THEN
        RETURN decide_before_post_style(b,o,jid,attempt_no,request);
    END IF;
    -- Prefix only a known rubric, keeping the author's title and body intact.
    IF style->>'heading'='market' AND jsonb_typeof(request#>'{intent,text}')='string' AND body<>''
       AND owner_lower(body) !~ '^[*_[:space:]]*важное на рынке([[:space:]|*_—–-]|$)'
       AND length(body)+length(headline)+2<=(CASE WHEN op='photo_post' THEN 480 ELSE 3950 END) THEN
        request := jsonb_set(request,'{intent,text}',to_jsonb(headline||E'\n\n'||body));
    END IF;
    IF op='photo_post' AND jsonb_typeof(request#>'{intent,prompt}')='string' AND length(prompt) BETWEEN 1 AND 300 THEN
        cover := CASE style->>'cover'
            WHEN 'editorial_photo' THEN 'Горизонтальный кадр как редакционная фотография. Реалистичный свет, узнаваемые предметы и чистая композиция.'
            WHEN 'illustration' THEN 'Редакционная иллюстрация с ясной композицией и несколькими крупными объектами.'
            WHEN 'chart' THEN 'Концептуальная редакционная инфографика без цифр, шкал и имитации котировок.'
        END;
        IF cover IS NOT NULL THEN
            request := jsonb_set(request,'{intent,prompt}',
                to_jsonb(prompt||E'\n'||cover||' Новый сюжет, без интерфейса Telegram, текста и логотипов.'));
        END IF;
    END IF;
    RETURN decide_before_post_style(b,o,jid,attempt_no,request);
END $$;

INSERT INTO atlas_migrations(version) VALUES(86);
\endif
COMMIT;
