-- Existing rules keep the original source-only post and the separate news analysis.
ALTER TABLE automations ADD COLUMN prompt text NOT NULL DEFAULT ''
    CHECK (length(prompt)<=2000 AND (prompt='' OR NOT auto_publish));

CREATE OR REPLACE FUNCTION content_rule(data jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    a automations;
    channels jsonb := coalesce(data->'channels','["telegram"]');
    instruction text := btrim(coalesce(data->>'prompt',''), E' \t\r\n');
    automatic boolean := coalesce((data->>'auto_publish')::boolean,false);
BEGIN
    IF channels NOT IN ('["telegram"]','["threads"]','["telegram","threads"]','["threads","telegram"]') OR
        (data->>'output'='video' AND (data ? 'channels' OR automatic)) THEN
        RETURN '{"error":"invalid_channels"}';
    END IF;
    IF jsonb_typeof(data->'prompt')<>'string' OR length(data->>'prompt')>2000 THEN
        RETURN '{"error":"invalid_rule_prompt"}';
    END IF;
    IF automatic AND instruction<>'' THEN
        RETURN '{"error":"manual_review_required"}';
    END IF;
    INSERT INTO automations(request_key,category,output,channels,auto_publish,enabled,prompt)
    VALUES(data->>'key',data->>'category',data->>'output',channels,automatic,
           coalesce((data->>'enabled')::boolean,false),instruction)
    ON CONFLICT(request_key) DO NOTHING RETURNING * INTO a;
    IF NOT FOUND THEN
        SELECT * INTO a FROM automations WHERE request_key=data->>'key';
        IF a.category<>data->>'category' OR a.output<>data->>'output' OR a.channels<>channels
            OR a.auto_publish<>automatic OR a.prompt<>instruction THEN
            RETURN '{"error":"key_conflict"}';
        END IF;
    END IF;
    RETURN to_jsonb(a)-'request_key';
END;
$$;

-- Keep the editorial instruction separate from untrusted article text and the public caption.
CREATE OR REPLACE FUNCTION media_news(n bigint, k text, instruction text) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    p jsonb;
BEGIN
    IF k IS NULL OR length(k) NOT BETWEEN 1 AND 100 THEN RETURN NULL; END IF;
    SELECT jsonb_build_object('kind','news','news_id',id,'idea',left(title || '. ' || summary,900),
                              'source',url,'published_at',published_at,'demo',demo)
    INTO p FROM news WHERE id=n AND NOT withdrawn;
    IF NOT FOUND THEN RETURN NULL; END IF;
    IF instruction<>'' THEN
        p := p || jsonb_build_object('prompt',instruction);
    END IF;
    RETURN media_enqueue(CASE WHEN k LIKE 'user:%' THEN k ELSE 'news:' || k END,p);
END;
$$;

CREATE OR REPLACE FUNCTION media_news(n bigint, k text) RETURNS bigint LANGUAGE sql AS $$
    SELECT media_news(n,k,'');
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
    draft jsonb;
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
    ELSIF a.prompt<>'' AND coalesce(explanation,'') !~ '[^[:space:]]' THEN
        failure := 'generation_unavailable';
    ELSE
        draft := jsonb_build_object('key',request_key,'source','news','source_id',job.article,'channels',a.channels);
        IF a.prompt<>'' THEN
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
