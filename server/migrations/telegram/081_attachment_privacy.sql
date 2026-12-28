BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=81) AS installed \gset
\if :installed
\else

-- An unfinished upload has no materials row, so its original attachment
-- would otherwise escape the normal material deletion trigger.
CREATE FUNCTION redact_pending_attachments() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE updates SET event=event-'file_id'-'file_name'-'text'
      WHERE memory_id=OLD.id AND memory_generation=OLD.generation AND event ? 'file_id';
    IF TG_OP='DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER clear_pending_attachments BEFORE UPDATE OF generation ON memory_spaces
    FOR EACH ROW WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION redact_pending_attachments();
CREATE TRIGGER drop_pending_attachments BEFORE DELETE ON memory_spaces
    FOR EACH ROW EXECUTE FUNCTION redact_pending_attachments();

-- Resolve the original task at the same instant as the model reservation.
-- The album can have its caption on a later photo. Only a single audio
-- transcription uses the speech route. All other analyses use analytics.
CREATE FUNCTION attachment_model_allowed(b bigint,o bigint,jid bigint,attempt_no integer)
RETURNS boolean LANGUAGE sql STABLE AS $$
    WITH upload AS (
        SELECT j.id,u.memory_id,u.memory_generation,u.profile_revision,u.topic_id,u.task_profiles,
               u.event->>'media_group_id' AS album,
               CASE WHEN u.event->>'text'='/transcribe' THEN 'speech' ELSE 'analytics' END AS route
          FROM jobs j JOIN updates u USING(bot_id,update_id)
          JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
          JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
          JOIN chat_profiles p ON (p.bot_id,p.owner_id,p.revision)=(u.bot_id,u.owner_id,u.profile_revision)
          WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no) AND j.album_parent IS NULL
            AND j.state='running' AND j.lease_until>now() AND NOT j.fast
            AND (m.bot_id,m.owner_id,m.topic_id)=(b,o,u.topic_id)
            AND p.profile->>'id'=m.provider_id::text AND p.profile=provider_for_task(b,o,'chat')
    )
    -- Never filter out a redacted or expired member and silently send the rest.
    SELECT count(*) BETWEEN 1 AND 10 AND bool_and((
          (u.bot_id,u.owner_id,u.topic_id,u.memory_id,u.memory_generation,u.profile_revision)=
          (b,o,s.topic_id,s.memory_id,s.memory_generation,s.profile_revision)
          AND u.task_profiles->s.route=s.task_profiles->s.route
          AND u.task_profiles->s.route=provider_for_task(b,o,s.route)
          AND u.update_id>=0 AND u.received_at>now()-interval '24 hours'
          AND u.event->>'kind' IN ('photo','document','voice') AND length(u.event->>'file_id')>0
          AND (j.id=s.id OR (j.state='succeeded' AND s.route='analytics' AND u.event->>'media_group_id'=s.album))
    ) IS TRUE)
      FROM upload s JOIN jobs j ON j.id=s.id OR j.album_parent=s.id
      JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
$$;

INSERT INTO atlas_migrations(version) VALUES(81);
\endif
COMMIT;
