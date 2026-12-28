BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=37) AS installed \gset
\if :installed
\else

-- Buttons refer to an immutable original. For a textual follow-up use the
-- most recent generated image, never an arbitrary private attachment.
CREATE FUNCTION generated_image(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('id',m.job_id,'prompt',m.caption,'image',replace(encode(m.content,'base64'),E'\n',''),
        'same_route',old.task_profiles->'images'=u.task_profiles->'images')
    FROM jobs j JOIN updates u USING(bot_id,update_id)
    JOIN memory_spaces s ON s.id=u.memory_id AND s.generation=u.memory_generation
    JOIN materials m ON m.space_id=s.id AND m.filename='atlas-ai.png' AND m.expires_at>now() AND m.job_id<p_job
    JOIN jobs previous ON previous.id=m.job_id
    JOIN updates old ON (old.bot_id,old.update_id)=(previous.bot_id,previous.update_id)
    WHERE j.bot_id=p_bot AND j.id=p_job AND u.owner_id=p_owner AND j.attempt=p_attempt
      AND j.state='running' AND j.lease_until>now() AND (u.event->>'kind'='text' OR EXISTS (
        SELECT FROM buttons b WHERE b.reserved_by=p_job AND b.used_at IS NULL AND b.expires_at>now()
          AND b.job_id=m.job_id AND b.action IN ('image_file','image_again','post_image')))
    ORDER BY m.job_id DESC LIMIT 1;
$$;

ALTER TABLE post_versions ADD COLUMN generated_from bigint REFERENCES jobs;
ALTER FUNCTION publication_start(updates,channel_policies,bigint,timestamptz,text) RENAME TO start_before_images;
CREATE FUNCTION publication_start(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    original jsonb;
    v post_versions;
    spec jsonb;
    reply jsonb;
    prior post_versions;
BEGIN
    IF src.event->>'kind'='text' AND src.event->>'text'='/post compare' THEN
        SELECT * INTO v FROM post_versions WHERE space_id=src.memory_id AND channel_id=cfg.channel_id
            ORDER BY id DESC LIMIT 1;
        SELECT * INTO prior FROM post_versions WHERE root_id=v.root_id AND space_id=v.space_id
            AND channel_id=v.channel_id AND version=v.version-1;
        IF NOT FOUND THEN
            RETURN jsonb_build_object('text','У последнего выпуска нет предыдущей версии. История — /archive.');
        END IF;
        RETURN jsonb_build_object('text',format(E'Выпуск #%s · обложка %s\n\nv%s · %s %s\n%s\n\nv%s · %s %s\n%s',
            v.root_id,CASE WHEN prior.image=v.image THEN 'прежняя' ELSE 'изменена' END,
            prior.version,prior.release_at AT TIME ZONE prior.zone,prior.zone,prior.body,
            v.version,v.release_at AT TIME ZONE v.zone,v.zone,v.body));
    END IF;
    IF EXISTS (SELECT FROM buttons WHERE reserved_by=run_id AND action='post_image') THEN
        SELECT generated_image(src.bot_id,src.owner_id,run_id,j.attempt) INTO original FROM jobs j WHERE j.id=run_id;
        SELECT * INTO v FROM post_versions WHERE space_id=src.memory_id AND channel_id=cfg.channel_id
            AND state IN ('draft','approved','blocked') ORDER BY id DESC LIMIT 1 FOR UPDATE;
        IF NOT FOUND OR original IS NULL THEN
            RETURN jsonb_build_object('text','Открой актуальный черновик и проверь срок хранения изображения.');
        END IF;
        spec := version_request(v,cfg,'',at_time);
        reply := store_edition(cfg,src,run_id,jsonb_build_object('spec',spec,'image',original->'image'),at_time,COALESCE(zone_name,'UTC'));
        UPDATE post_versions SET generated_from=(original->>'id')::bigint WHERE id=run_id;
        RETURN reply;
    END IF;
    reply := start_before_images(src,cfg,run_id,at_time,zone_name);
    IF reply->>'op'='render' AND reply ? 'parent' AND src.event->>'text' NOT LIKE '/post cover %' THEN
        SELECT * INTO v FROM post_versions WHERE id=(reply->>'parent')::bigint AND generated_from IS NOT NULL;
        IF FOUND THEN
            reply := store_edition(cfg,src,run_id,jsonb_build_object('spec',reply,'image',encode(v.image,'base64')),at_time,COALESCE(zone_name,'UTC'));
            UPDATE post_versions SET generated_from=v.generated_from WHERE id=run_id;
        END IF;
    END IF;
    RETURN reply;
END $$;

INSERT INTO atlas_migrations(version) VALUES (37);
\endif
COMMIT;
