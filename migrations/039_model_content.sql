BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=39) AS installed \gset
\if :installed
\else

-- Restyling and navigation reuse the stored result. Only explicit rewrites
-- perform another model call and only to the same approved destination.
ALTER FUNCTION learning_input(bigint,bigint,bigint,integer,jsonb) RENAME TO learning_before_content;
CREATE FUNCTION learning_input(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,selection jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    plan jsonb := learning_before_content(p_bot,p_owner,p_job,p_attempt,selection);
    v jsonb := plan->'lesson';
    previous jsonb;
BEGIN
    IF v ? 'generated_topic' AND selection->>'op' IN ('short','simple','example') THEN
        SELECT l.content INTO previous FROM lesson_views l JOIN buttons b USING(job_id)
          JOIN jobs j ON j.id=p_job JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
          WHERE b.reserved_by=p_job AND l.space_id=u.memory_id AND l.expires_at>now()
            AND l.content->'model_id'=u.task_profiles#>'{lessons,id}';
        IF NOT FOUND THEN
            RETURN jsonb_build_object('text','Профиль уроков изменился. Для новой модели задай тему заново.');
        END IF;
        v := (v-'data')||jsonb_build_object('command',previous->>'command',
            'revision_request',selection->>'op','previous_sections',previous#>'{data,sections}');
        plan := jsonb_set(plan,'{lesson}',v);
    END IF;
    RETURN plan;
END $$;

ALTER FUNCTION lesson_menu(jsonb) RENAME TO menu_before_content;
CREATE FUNCTION lesson_menu(v jsonb) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT menu_before_content(CASE WHEN v ? 'generated_topic' THEN v||'{"goal":null}'::jsonb ELSE v END)
$$;

ALTER FUNCTION prepare_edition(channel_policies,editorial_profiles,bigint,date,jsonb) RENAME TO prepare_before_content;
CREATE FUNCTION prepare_edition(cfg channel_policies,profile editorial_profiles,run_id bigint,
        local_day date,failed jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    plan jsonb := prepare_before_content(cfg,profile,run_id,local_day,failed);
    context jsonb;
BEGIN
    IF plan->>'op'='render' AND plan->>'note' IS NULL THEN
        SELECT jsonb_build_object('fact',n.fact,'title',n.title,'source',n.primary_url,'date',n.published_at,
            'rubric',plan->>'topic','audience',profile.audience,'style',profile.style,
            'target_length',COALESCE(profile.target_length,510),'examples',COALESCE((
                SELECT jsonb_agg(content ORDER BY id) FROM (
                    SELECT id,content FROM editorial_materials WHERE space_id=cfg.space_id AND kind='example'
                    ORDER BY id DESC LIMIT 3) e),'[]')) INTO context
          FROM news_observations n WHERE n.id=(plan->>'observation')::bigint AND n.job_id=run_id;
        plan := plan||jsonb_build_object('context',context);
    END IF;
    RETURN plan;
END $$;

-- Keep factual statements verbatim. Free prose cannot self-certify its
-- evidence. The model may select a framing question, but cannot add claims.
ALTER FUNCTION supported_text(text,news_observations) RENAME TO supported_before_content;
CREATE FUNCTION supported_text(article text,n news_observations) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT supported_before_content(article,n) OR
      (n.kind IN ('api','rss','search','education') AND split_part(article,E'\n',1) IN
        ('Что изменилось?','На что обратить внимание?','Что проверить перед выводами?') AND
        supported_before_content(substr(article,strpos(article,E'\n')+1),n))
$$;

INSERT INTO atlas_migrations(version) VALUES (39);
\endif
COMMIT;
