-- Store the plan once. A lease change creates a new local directory, but
-- neither the approved model nor the provider's shot identifiers may change.
CREATE TABLE studio_plans (
    job bigint PRIMARY KEY REFERENCES media_jobs ON DELETE CASCADE,
    plan jsonb NOT NULL CHECK (jsonb_typeof(plan->'scenes') = 'array')
);

CREATE TABLE studio_shots (
    job bigint REFERENCES studio_plans ON DELETE CASCADE,
    shot integer NOT NULL CHECK (shot BETWEEN 0 AND 9),
    seconds integer NOT NULL CHECK (seconds BETWEEN 1 AND 15),
    usage_id bigint NOT NULL UNIQUE REFERENCES ai_usage,
    remote_id text,
    PRIMARY KEY (job,shot)
);

ALTER FUNCTION media_enqueue(text,jsonb) RENAME TO media_enqueue_local;

CREATE FUNCTION media_enqueue(k text, p jsonb) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    selected text;
    result_id bigint;
    duration integer;
BEGIN
    SELECT model INTO selected FROM assignments WHERE task='video' FOR SHARE;
    IF selected IS NULL THEN
        IF NOT (p ? 'video_model') AND EXISTS(SELECT FROM installation WHERE demo) THEN
            RETURN media_enqueue_local(k,p);
        END IF;
        RETURN NULL;
    END IF;
    IF (p ? 'video_model' AND p->>'video_model' IS DISTINCT FROM selected)
        OR NOT EXISTS(SELECT FROM assignments WHERE task='studio') THEN
        RETURN NULL;
    END IF;

    -- Scheduled and news jobs use complete clips, including providers whose
    -- native unit is five or three seconds. Interactive input was validated by the API.
    duration := coalesce((p->>'seconds')::int,16);
    IF selected IN ('happywan-720p','grok-imagine-video-480p') AND duration=16 THEN
        duration := 15;
    END IF;
    p := jsonb_build_object('style','auto','audio','speech') || p ||
         jsonb_build_object('video_model',selected,'seconds',duration);
    result_id := media_enqueue_local(k,p);
    IF result_id IS NOT NULL THEN
        UPDATE media_jobs SET auto_release=false WHERE id=result_id AND auto_release AND state='queued';
    END IF;
    RETURN result_id;
END $$;

CREATE FUNCTION studio_submit(k text, p jsonb, demo_mode boolean) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    source jsonb;
BEGIN
    IF p->>'kind'='news' THEN
        SELECT jsonb_build_object('idea',left(concat_ws('. ',title,nullif(summary,title)),900),
               'source',url,'published_at',published_at,'demo',demo)
          INTO source FROM news WHERE id=(p->>'news_id')::bigint AND demo=demo_mode AND NOT withdrawn;
        IF NOT FOUND THEN RETURN NULL; END IF;
        p := p || source;
    END IF;
    RETURN media_enqueue('user:'||k, p);
END $$;

-- The durable marker precedes the only paid POST. A missing remote_id on
-- recovery is ambiguous and must never cause another creation request.
CREATE FUNCTION studio_begin(token uuid, scene int, duration int, daily_limit bigint)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    j media_jobs;
    existing studio_shots;
    usage_row jsonb;
BEGIN
    SELECT * INTO j FROM media_jobs WHERE artifact=token AND state='rendering'
        AND lease_until>now() FOR UPDATE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    IF NOT EXISTS(SELECT FROM assignments WHERE task='video' AND model=j.spec->>'video_model' FOR SHARE) THEN
        RETURN jsonb_build_object('error','video_model_changed');
    END IF;
    SELECT * INTO existing FROM studio_shots WHERE job=j.id AND shot=scene;
    IF FOUND THEN
        IF existing.remote_id IS NULL THEN RETURN jsonb_build_object('error','video_unknown'); END IF;
        RETURN jsonb_build_object('usage',existing.usage_id::text,'remote',existing.remote_id);
    END IF;
    -- Video is metered in seconds, not text tokens. Keep the provider concurrency
    -- and budget gate without reporting fictitious token usage or currency.
    usage_row := reserve_ai('video',0,daily_limit);
    IF usage_row IS NULL THEN RETURN jsonb_build_object('error','video_budget'); END IF;
    INSERT INTO studio_shots(job,shot,seconds,usage_id)
        VALUES(j.id,scene,duration,(usage_row->>'id')::bigint);
    RETURN jsonb_build_object('usage',usage_row->>'id');
END $$;

-- Match the snapshot in media_news and studio_submit even when a feed only
-- supplies a headline. A generated film always requires manual approval.
CREATE OR REPLACE FUNCTION media_reserve() RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    j media_jobs;
    cfg media_settings;
    automatic boolean;
BEGIN
    SELECT * INTO cfg FROM media_settings FOR UPDATE;
    SELECT * INTO j FROM media_jobs WHERE kind='studio' AND
      (state='approved' OR (state='review' AND auto_release AND cfg.auto_release
                            AND ready_at <= now()-interval '48 hours'))
    ORDER BY id LIMIT 1 FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN RETURN NULL; END IF;
    automatic := j.state='review';
    IF j.destination='' OR cfg.revision IS DISTINCT FROM j.revision OR cfg.youtube<>j.destination
       OR j.result#>>'{quality,ok}' IS DISTINCT FROM 'true'
       OR (j.spec ? 'video_model' AND (automatic OR j.spec->>'video_model' IS DISTINCT FROM j.result->>'video_model'
           OR j.result->>'mechanic' IS DISTINCT FROM 'generated_video'))
       OR (automatic AND (j.spec->>'kind' IS DISTINCT FROM 'atlas'
           OR j.result#>>'{facts,kind}' IS DISTINCT FROM 'simulation'))
       OR j.spec->>'kind'='news' AND NOT EXISTS (
           SELECT FROM news WHERE id=(j.spec->>'news_id')::bigint AND NOT withdrawn AND NOT demo
           AND url=j.spec->>'source' AND published_at>now()-interval '48 hours'
           AND left(concat_ws('. ',title,nullif(summary,title)),900)=j.spec->>'idea'
       ) THEN
        UPDATE media_jobs SET state='export_only',issue='check_destination_or_policy' WHERE id=j.id;
        RETURN NULL;
    END IF;
    UPDATE media_jobs SET state='sending',lease_until=now()+interval '12 minutes' WHERE id=j.id;
    RETURN jsonb_build_object('artifact',j.artifact,'destination',j.destination,'data',j.result,
                              'id',j.id,'auto',automatic,'revision',j.revision);
END;
$$;
