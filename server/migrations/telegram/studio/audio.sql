-- Only decoded, bounded PCM survives the attachment parser. No file path in a ticket.
CREATE TABLE studio_tracks (
    project_id uuid NOT NULL REFERENCES studio_projects ON DELETE CASCADE,
    digest text NOT NULL CHECK (digest ~ '^[0-9a-f]{64}$'),
    pcm bytea NOT NULL CHECK (octet_length(pcm) BETWEEN 2 AND 960000 AND octet_length(pcm)%2=0),
    expires_at timestamptz NOT NULL DEFAULT now()+interval '30 days',
    PRIMARY KEY (project_id,digest),
    CHECK (encode(sha256(pcm),'hex')=digest)
);

CREATE FUNCTION studio_audio_target(b bigint,o bigint,jid bigint,n integer)
RETURNS bigint LANGUAGE sql STABLE AS $$
    SELECT v.id FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN studio_current p ON (p.bot_id,p.owner_id,p.topic_id,p.space_id,p.generation,p.profile_revision)=
         (b,o,u.topic_id,u.memory_id,u.memory_generation,u.profile_revision)
      JOIN studio_versions v ON v.project_id=p.id
      JOIN studio_renders r ON r.version_id=v.id AND r.mode='master' AND r.state='ready'
      JOIN external_operations sent ON sent.external_id=u.event->>'reply_to' AND sent.operation='local.sendVideo'
      JOIN outbox x ON x.job_id=sent.job_id AND x.kind=sent.operation AND x.payload->'studio'=studio_artifact(v,r)
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.state='running' AND j.attempt=n
        AND j.lease_until>now() AND u.update_id>0 AND u.event->>'kind'='document'
        AND u.event->>'text'='/studio audio' AND u.event ? 'file_id' AND NOT u.event ? 'media_group_id'
        AND (NOT u.event ? 'reply_from' OR u.event->>'reply_from'=b::text)
        AND v.expires_at>now() AND sent.state IN ('sent','simulated') AND studio_origin_matches(u,sent.job_id)
$$;

CREATE FUNCTION studio_add_audio(src updates,jid bigint,n integer,encoded text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    parent studio_versions;
    data bytea;
    mark text;
    spec jsonb;
    response jsonb;
BEGIN
    SELECT v.* INTO parent FROM studio_versions v JOIN studio_projects p ON p.id=v.project_id
        WHERE v.id=studio_audio_target(src.bot_id,src.owner_id,jid,n) FOR UPDATE OF p;
    IF NOT FOUND OR encoded IS NULL OR length(encoded) NOT BETWEEN 4 AND 1300000 THEN
        RETURN '{"text":"Не удалось привязать звук. Ответь на полное видео одним файлом с подписью /studio audio."}';
    END IF;
    data := decode(encoded,'base64');
    IF octet_length(data) NOT BETWEEN 2 AND 960000 OR octet_length(data)%2<>0 THEN
        RETURN '{"text":"Нужна дорожка продолжительностью до 30 секунд."}';
    END IF;
    mark := encode(sha256(data),'hex');
    spec := parent.brief||jsonb_build_object('auto',false,'mechanic',parent.result#>>'{plan,mechanic}',
        'opening',parent.result#>'{plan,opening}','inputs',parent.result#>'{plan,facts,inputs}',
        'audio','music','owner_sha256',mark);
    response := studio_queue(src,jid,'master','{}',spec,parent,'audio');
    IF EXISTS (SELECT FROM studio_versions WHERE id=jid AND project_id=parent.project_id) THEN
        INSERT INTO studio_tracks(project_id,digest,pcm) VALUES(parent.project_id,mark,data)
           ON CONFLICT(project_id,digest) DO UPDATE SET expires_at=excluded.expires_at;
    END IF;
    RETURN response;
END $$;

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_studio;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_studio();
    DELETE FROM studio_tracks a WHERE a.expires_at<=now() AND NOT EXISTS (
        SELECT FROM studio_versions v WHERE v.project_id=a.project_id
            AND v.brief->>'owner_sha256'=a.digest AND v.expires_at>now());
END $$;
