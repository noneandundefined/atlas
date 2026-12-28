-- Offsets refer to UTF-16 code units in the plain body. The API validates
-- ranges before storage. Telegram source links are appended after that body.
ALTER TABLE posts ADD COLUMN entities jsonb NOT NULL DEFAULT '[]'::jsonb
    CHECK (jsonb_typeof(entities)='array'),
    ADD CONSTRAINT post_entities_need_review CHECK (NOT auto_publish OR entities='[]'::jsonb);

-- Store the text and its spans in the original INSERT. A replay of a create
-- request must only read the current revision, even if it has since been edited.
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
    p.channels := coalesce(data->'channels','["telegram"]'::jsonb);
    p.threads_text := data->>'threads_text';
    p.auto_publish := false;
    reason := content_validate(p,false);
    IF reason IS NOT NULL THEN
        RETURN jsonb_build_object('error',reason);
    END IF;

    INSERT INTO posts(request_key,request_hash,source,source_id,snapshot,body,entities,links,channels,threads_text,rule,demo)
    VALUES (k,hash,p.source,p.source_id,p.snapshot,p.body,p.entities,p.links,p.channels,p.threads_text,automation,demo_mode)
    RETURNING * INTO p;
    RETURN content_view(p);
END;
$$;

-- Keep the existing revision, validation and approval state machine. Only a
-- successful edit can replace formatting, under the same row lock and version.
ALTER FUNCTION content_change(text,jsonb,text,text) RENAME TO content_change_revision;

CREATE FUNCTION content_change(action text, data jsonb, attachment text DEFAULT NULL, destination text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    outcome jsonb;
    spans jsonb := data->'entities';
BEGIN
    -- Emphasis can alter what a reader takes from otherwise identical text.
    -- Preserve the same manual-review boundary as for a changed news body.
    IF action='review' AND (data->>'auto_publish')::boolean AND EXISTS (
        SELECT FROM posts WHERE id=(data->>'id')::bigint AND version=(data->>'version')::int
            AND status='draft' AND source='news' AND entities<>'[]'::jsonb FOR UPDATE
    ) THEN
        RETURN '{"error":"manual_review_required"}';
    END IF;

    IF action='edit' AND spans IS NULL AND data->>'text' IS NOT NULL THEN
        -- Clients predating formatting can still edit links without losing
        -- the existing spans. Offsets become invalid when the body changes.
        SELECT CASE WHEN body<>data->>'text' THEN '[]'::jsonb END INTO spans
        FROM posts WHERE id=(data->>'id')::bigint FOR UPDATE;
    END IF;

    outcome := content_change_revision(action,data,attachment,destination);
    IF action='edit' AND outcome ? 'id' AND spans IS NOT NULL AND spans IS DISTINCT FROM outcome->'entities' THEN
        UPDATE posts SET entities=spans WHERE id=(outcome->>'id')::bigint;
        outcome := outcome || jsonb_build_object('entities',spans);
    END IF;
    RETURN outcome;
END;
$$;

-- The reservation holds a lock on the approved version through this read.
-- Threads continues to receive only its own plain text.
ALTER FUNCTION content_claim(boolean,boolean,boolean,text) RENAME TO content_reserve_delivery;

CREATE FUNCTION content_claim(demo_mode boolean, manual_allowed boolean, auto_allowed boolean, destination text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    delivery jsonb;
BEGIN
    delivery := content_reserve_delivery(demo_mode,manual_allowed,auto_allowed,destination);
    IF delivery->>'channel'='telegram' THEN
        RETURN delivery || jsonb_build_object('entities',
            (SELECT entities FROM posts WHERE id=(delivery->>'id')::bigint));
    END IF;
    RETURN delivery;
END;
$$;

-- Install generated spans before review. Older schedulers provide no post
-- field and retain the original behavior until the rolling update completes.
CREATE OR REPLACE FUNCTION content_finish(work jsonb, explanation text, demo_mode boolean, destination text)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    job automation_runs;
    a automations;
    request_key text;
    outcome jsonb;
    item bigint;
    failure text;
    draft jsonb;
    generated jsonb := work->'post';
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
    ELSIF a.prompt='' AND explanation IS NULL THEN
        failure := 'analysis_unavailable';
    ELSIF a.output='video' THEN
        item := media_news(job.article,request_key,a.prompt);
        IF item IS NULL THEN
            failure := 'render_unavailable';
        END IF;
    ELSIF generated IS NOT NULL AND (
        jsonb_typeof(generated->'text') IS DISTINCT FROM 'string' OR generated->>'text' !~ '[^[:space:]]'
        OR jsonb_typeof(generated->'entities') IS DISTINCT FROM 'array'
    ) THEN
        failure := 'generation_unavailable';
    ELSIF a.prompt<>'' AND coalesce(explanation,'') !~ '[^[:space:]]' THEN
        failure := 'generation_unavailable';
    ELSE
        draft := jsonb_build_object('key',request_key,'source','news','source_id',job.article,'channels',a.channels);
        IF generated IS NOT NULL THEN
            draft := draft || jsonb_build_object('text',generated->>'text','entities',generated->'entities');
        ELSIF a.prompt<>'' THEN
            draft := draft || jsonb_build_object('text',explanation);
        END IF;
        outcome := content_create(draft,demo_mode,a.id);
        IF outcome ? 'id' THEN
            item := (outcome->>'id')::bigint;
            outcome := content_change('review',jsonb_build_object('id',item,'version',1,'auto_publish',a.auto_publish),NULL,destination);
            IF outcome->>'error' IS NOT NULL AND a.auto_publish THEN
                outcome := content_change('review',jsonb_build_object('id',item,'version',1),NULL,destination);
            END IF;
        END IF;
        failure := outcome->>'error';
    END IF;

    UPDATE automation_runs SET output_id=item,analysis=CASE WHEN a.prompt='' THEN explanation END,
      error=failure,due_at=now()+interval '60 seconds',
      status=CASE WHEN failure IS NULL THEN CASE a.output WHEN 'video' THEN 'rendering' ELSE 'review' END
                  WHEN failure IN ('analysis_unavailable','generation_unavailable','render_unavailable')
                       AND attempts<3 THEN 'queued'
                  ELSE 'failed' END
    WHERE rule=job.rule AND article=job.article;
    RETURN true;
END;
$$;
