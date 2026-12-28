-- The dispatcher only sees the scoped, numeric brief. No source body or credential leaves Postgres.
CREATE FUNCTION studio_notify(vid bigint,action text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    p studio_current;
BEGIN
    SELECT sc.* INTO p FROM studio_current sc JOIN studio_versions v ON v.project_id=sc.id WHERE v.id=vid;
    IF FOUND THEN
        PERFORM enqueue(p.bot_id,p.owner_id,jsonb_build_object('kind','text','topic_id',p.topic_id,
            'update_id',-nextval('scheduled_update_ids'),'text','/studio '||action,'studio_version',vid),1000);
    END IF;
END $$;

CREATE FUNCTION studio_tick(b bigint,o bigint,stamp timestamptz) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    t record;
BEGIN
    FOR t IN SELECT s.space_id,s.profile_revision,m.topic_id,(stamp AT TIME ZONE s.zone)::date AS day
        FROM studio_settings s JOIN memory_spaces m ON m.id=s.space_id
        JOIN schedule_settings z ON (z.bot_id,z.owner_id,z.zone)=(m.bot_id,m.owner_id,s.zone)
        JOIN topics q ON (q.bot_id,q.owner_id,q.topic_id,q.project)=(b,o,m.topic_id,m.project)
        JOIN chat_profiles c ON (c.bot_id,c.owner_id,c.revision)=(b,o,s.profile_revision)
            AND c.profile->>'id'=m.provider_id::text
        WHERE (m.bot_id,m.owner_id)=(b,o) AND s.scheduled AND studio_enabled(b,o)
          AND extract(isodow FROM stamp AT TIME ZONE s.zone) <= 5
          AND (stamp AT TIME ZONE s.zone)::time >= time '09:00' AND (stamp AT TIME ZONE s.zone)::time < time '09:15'
          AND s.last_day IS DISTINCT FROM (stamp AT TIME ZONE s.zone)::date
          AND (z.quiet_from IS NULL OR CASE WHEN z.quiet_from<z.quiet_to
               THEN time '09:00' NOT BETWEEN z.quiet_from AND z.quiet_to
               ELSE time '09:00' BETWEEN z.quiet_to AND z.quiet_from END)
        FOR UPDATE OF s SKIP LOCKED FOR SHARE OF c SKIP LOCKED LOOP
        IF enqueue(b,o,jsonb_build_object('kind','text','topic_id',t.topic_id,
            'update_id',-nextval('scheduled_update_ids'),'text','/studio ideas','studio_schedule',true),1000) THEN
            UPDATE studio_settings SET last_day=t.day
                WHERE (space_id,profile_revision)=(t.space_id,t.profile_revision);
        END IF;
    END LOOP;
END $$;

CREATE FUNCTION studio_take(b bigint,o bigint,max_bytes integer) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    r studio_renders;
    v studio_versions;
    prior jsonb;
BEGIN
    IF NOT pg_try_advisory_xact_lock(hashtextextended('studio:'||b,0)) OR max_bytes NOT BETWEEN 1 AND 50000000 THEN
        RETURN '{}';
    END IF;
    PERFORM studio_tick(b,o,now());
    UPDATE studio_releases SET state='unknown' WHERE state='sending' AND NOT EXISTS
        (SELECT FROM jobs WHERE id=approved_by AND attempt=approved_attempt AND state='running' AND lease_until>now());
    UPDATE studio_renders x SET state='cancelled',lease_until=NULL,detail='Контекст изменился'
        FROM studio_versions w JOIN jobs j ON j.id=w.id
        WHERE j.bot_id=b AND x.version_id=w.id AND x.state IN ('queued','planning','validating','rendering','checking')
          AND NOT EXISTS (SELECT FROM studio_current p WHERE p.id=w.project_id);
    IF EXISTS (SELECT FROM studio_renders a JOIN jobs j ON j.id=a.version_id
        WHERE j.bot_id=b AND a.lease_until>now()) THEN
        RETURN '{}';
    END IF;
    SELECT x.* INTO r FROM studio_renders x JOIN studio_versions w ON w.id=x.version_id
        JOIN studio_current p ON p.id=w.project_id JOIN jobs j ON j.id=w.id
        WHERE (p.bot_id,p.owner_id)=(b,o) AND j.state='succeeded' AND w.expires_at>now()
          AND (x.state='queued' OR x.lease_until<=now()) ORDER BY x.version_id LIMIT 1 FOR UPDATE OF x SKIP LOCKED;
    IF NOT FOUND THEN
        RETURN '{}';
    END IF;
    IF r.attempt>=3 THEN
        UPDATE studio_renders SET state='failed',lease_until=NULL,detail='Три попытки прерваны. Нажми «Продолжить».'
            WHERE version_id=r.version_id;
        PERFORM studio_notify(r.version_id,'notice');
        RETURN '{}';
    END IF;
    SELECT * INTO STRICT v FROM studio_versions WHERE id=r.version_id;
    SELECT jsonb_build_object('artifact',x.artifact,'key',w.result#>>'{manifest,picture_key}',
                              'sha256',w.result#>>'{manifest,sha256}','bytes',w.result#>'{manifest,bytes}')
      INTO prior FROM studio_renders x JOIN studio_versions w ON w.id=x.version_id
      WHERE x.version_id=v.parent AND w.project_id=v.project_id AND w.expires_at>now()
        AND x.state='ready' AND x.mode='master' AND w.result#>'{quality,ok}'='true';
    UPDATE studio_renders SET state='planning',artifact=gen_random_uuid(),attempt=attempt+1,frame=0,
        updated_at=now(),lease_until=now()+interval '12 seconds',detail=NULL
        WHERE version_id=r.version_id RETURNING * INTO r;
    RETURN jsonb_build_object('brief',v.brief,'mode',r.mode,'artifact',r.artifact,'limit',max_bytes,
                              'previous',prior,'width',CASE WHEN r.mode='master' THEN 1080 ELSE 540 END);
END $$;

CREATE FUNCTION studio_pulse(b bigint,o bigint,a uuid,progress jsonb) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    r studio_renders;
    prev integer;
    stage text := progress->>'stage';
    position integer := (progress->>'frame')::integer;
BEGIN
    SELECT x.* INTO r FROM studio_renders x JOIN studio_versions v ON v.id=x.version_id
        JOIN studio_current p ON p.id=v.project_id WHERE (p.bot_id,p.owner_id)=(b,o)
        AND x.artifact=a AND x.lease_until>clock_timestamp() FOR UPDATE OF x;
    IF NOT FOUND OR (stage IS NOT NULL AND stage NOT IN ('planning','validating','rendering','checking')) THEN
        RETURN false;
    END IF;
    prev := r.frame;
    UPDATE studio_renders SET lease_until=now()+interval '12 seconds',updated_at=now(),
        frame=greatest(frame,position),state=COALESCE(stage,state) WHERE artifact=a;
    IF position/120>prev/120 AND stage='rendering' THEN
        PERFORM studio_notify(r.version_id,'progress');
    END IF;
    RETURN true;
END $$;

CREATE FUNCTION studio_done(b bigint,o bigint,a uuid,report jsonb) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    r studio_renders;
    v studio_versions;
    reason text;
BEGIN
    IF NOT studio_pulse(b,o,a,NULL) THEN
        RETURN false;
    END IF;
    SELECT * INTO STRICT r FROM studio_renders WHERE artifact=a;
    SELECT * INTO STRICT v FROM studio_versions WHERE id=r.version_id FOR UPDATE;
    IF report ? 'error' THEN
        reason := CASE report->>'error'
            WHEN '3' THEN 'Недостаточно места в архиве. Освободи место и нажми «Продолжить».'
            WHEN '2' THEN 'Проверка данных, длительности или качества не пройдена. Уточни параметры примера.'
            ELSE 'Сбой рендера. Проверь studio-doctor и нажми «Продолжить».' END;
    ELSIF report#>>'{plan,facts,scope}' IS DISTINCT FROM v.project_id::text
       OR (r.mode<>'ideas' AND (report#>'{quality,ok}' IS DISTINCT FROM 'true' OR
          COALESCE(report#>>'{manifest,sha256}','') !~ '^[0-9a-f]{64}$' OR
          (report#>>'{manifest,bytes}')::bigint NOT BETWEEN 1 AND 50000000)) THEN
        reason := 'Не удалось подтвердить целостность ролика.';
    END IF;
    IF reason IS NOT NULL THEN
        UPDATE studio_renders SET state=CASE WHEN report->>'error'='2' THEN 'blocked' ELSE 'failed' END,
            lease_until=NULL,detail=reason,updated_at=now() WHERE artifact=a;
        PERFORM studio_notify(v.id,'notice');
        RETURN true;
    END IF;
    UPDATE studio_versions SET result=report WHERE id=v.id RETURNING * INTO v;
    UPDATE studio_renders SET state='ready',lease_until=NULL,updated_at=now(),
        frame=COALESCE((report#>>'{manifest,frames}')::int,0) WHERE artifact=a;
    IF r.mode='ideas' THEN
        PERFORM studio_notify(v.id,'ideas');
    ELSE
        PERFORM studio_card(v.id,v,false);
    END IF;
    RETURN true;
END $$;
