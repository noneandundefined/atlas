BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=75) AS installed \gset
\if :installed
\else

-- A private explanation is not an edition. Retain the source ID for an
-- audit, but never add it to post_versions, dialogue_posts or model history.
ALTER FUNCTION publication_start(updates,channel_policies,bigint,timestamptz,text) RENAME TO start_before_editorial_notes;
CREATE FUNCTION publication_start(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    line text := btrim(src.event->>'text');
    previous bigint;
    source news_observations;
    profile editorial_profiles;
BEGIN
    IF src.event->>'kind'='text' AND src.event ? 'reply_to' AND line LIKE '/post%' THEN
        previous := dialogue_receipt(src);
        IF EXISTS (SELECT FROM jobs j JOIN updates u USING(bot_id,update_id)
                   WHERE j.id=previous AND u.event ? 'editorial_note') THEN
            RETURN '{"text":"Это личный разбор без публикации. Для правок ответь на исходный выпуск."}';
        END IF;
    END IF;
    IF src.event->>'kind'<>'text' OR line IS NULL OR line NOT IN ('/post translate','/post explain') THEN
        RETURN start_before_editorial_notes(src,cfg,run_id,at_time,zone_name);
    END IF;
    SELECT n.* INTO source FROM post_versions v JOIN news_observations n ON n.id=v.observation_id
      WHERE v.id=previous AND v.space_id=cfg.space_id AND v.channel_id=cfg.channel_id
        AND v.state IN ('draft','approved','sent') AND v.note IS NULL AND v.public_payload=project_post(v)
        AND n.space_id=v.space_id AND n.kind IN ('api','rss','search') AND NOT n.recheck
        AND EXISTS (SELECT FROM editorial_materials m WHERE m.space_id=cfg.space_id AND m.id=n.source_id
                    AND m.kind='source' AND m.content=n.address AND m.terms=n.terms);
    IF NOT FOUND THEN
        RETURN '{"text":"Ответь этой командой на проверенный выпуск из разрешённой ленты."}';
    END IF;
    SELECT * INTO profile FROM editorial_profiles WHERE space_id=cfg.space_id;
    UPDATE updates SET event=event||jsonb_build_object('editorial_note',source.id)
      WHERE (bot_id,update_id)=(src.bot_id,src.update_id);
    RETURN jsonb_build_object('op','editorial_note','url',source.primary_url,
        'checked',to_char(source.checked_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI UTC'),
        'context',jsonb_build_object('mode',split_part(line,' ',2),'fact',source.fact,'title',source.title,
            'language',COALESCE(profile.language,'ru'),'style',profile.style,'audience',profile.audience));
END $$;

INSERT INTO atlas_migrations(version) VALUES(75);
\endif
COMMIT;
