BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=6) AS installed \gset
\if :installed
\else

CREATE TABLE provider_profiles (
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    version bigint NOT NULL DEFAULT 1,
    enabled boolean NOT NULL DEFAULT true,
    settings jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (bot_id,owner_id,id),
    FOREIGN KEY (bot_id,owner_id) REFERENCES owners,
    CHECK (jsonb_typeof(settings)='object' AND settings ?& ARRAY['name','model','base_url','protocol','secret_ref']),
    CHECK (NOT (settings ?| ARRAY['secret','api_key','token','authorization','id','version']))
);

CREATE TABLE provider_routes (
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    task text NOT NULL CHECK (task IN ('chat','posts','analytics','lessons','images','speech')),
    profile_id uuid NOT NULL,
    PRIMARY KEY (bot_id,owner_id,task),
    FOREIGN KEY (bot_id,owner_id,profile_id) REFERENCES provider_profiles ON DELETE CASCADE
);

CREATE FUNCTION provider_for_task(p_bot bigint, p_owner bigint, p_task text)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT p.settings || jsonb_build_object('id',p.id,'version',p.version)
    FROM provider_routes r JOIN provider_profiles p
      ON (p.bot_id,p.owner_id,p.id)=(r.bot_id,r.owner_id,r.profile_id)
    WHERE r.bot_id=p_bot AND r.owner_id=p_owner AND r.task=p_task AND p.enabled;
$$;

-- Preserve the existing snapshot table so accepted jobs stay bound to the previous version.
CREATE FUNCTION sync_chat_profile(p_bot bigint, p_owner bigint)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO chat_profiles (bot_id,owner_id,profile)
        VALUES (p_bot,p_owner,COALESCE(provider_for_task(p_bot,p_owner,'chat'),'{}'::jsonb))
        ON CONFLICT (bot_id,owner_id) DO UPDATE SET profile=excluded.profile,
            revision=chat_profiles.revision+1
        WHERE chat_profiles.profile IS DISTINCT FROM excluded.profile;
END $$;

INSERT INTO provider_profiles (bot_id,owner_id,settings)
    SELECT bot_id,owner_id,profile FROM chat_profiles WHERE profile<>'{}'::jsonb;
INSERT INTO provider_routes
    SELECT bot_id,owner_id,'chat',id FROM provider_profiles;
SELECT sync_chat_profile(bot_id,owner_id) FROM provider_profiles;

CREATE FUNCTION provider_jobs(p_bot bigint, p_owner bigint, p_id uuid)
RETURNS SETOF bigint LANGUAGE sql STABLE AS $$
    SELECT j.id FROM jobs j JOIN updates u USING (bot_id,update_id)
    JOIN profile_versions v ON (v.bot_id,v.owner_id,v.revision)=(u.bot_id,u.owner_id,u.profile_revision)
    WHERE j.bot_id=p_bot AND u.owner_id=p_owner AND v.profile->>'id'=p_id::text
      AND j.state IN ('queued','running','retry_wait','waiting_approval')
      AND u.event->>'kind'='text' AND (u.event->>'text' NOT LIKE '/%' OR u.event->>'text' LIKE '/ask %')
      AND NOT (u.event ? 'prompt_id') ORDER BY j.id;
$$;

CREATE FUNCTION saved_providers(p_bot bigint, p_owner bigint)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'id',p.id,'version',p.version,'enabled',p.enabled,'settings',p.settings,
        'tasks',COALESCE((SELECT jsonb_agg(task ORDER BY task) FROM provider_routes r
            WHERE (r.bot_id,r.owner_id,r.profile_id)=(p.bot_id,p.owner_id,p.id)),'[]'),
        'jobs',ARRAY(SELECT provider_jobs(p_bot,p_owner,p.id) LIMIT 11)
    ) ORDER BY p.created_at,p.id),'[]')
    FROM provider_profiles p WHERE p.bot_id=p_bot AND p.owner_id=p_owner;
$$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_profiles;

-- Mutations and the one-use owner button are committed together. A stale button
-- from another topic cannot replace a profile that was just changed.
CREATE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,
                              p_reply jsonb,p_ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    incoming jsonb := p_reply->'activate';
    change jsonb := COALESCE(incoming,p_reply->'manage');
    operation text := CASE WHEN incoming IS NOT NULL THEN 'save' ELSE change->>'operation' END;
    requested uuid := (change->>'id')::uuid;
    current_profile provider_profiles;
    assignment text;
    blocked text;
BEGIN
    IF change IS NULL THEN
        RETURN finish_before_profiles(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
    END IF;

    PERFORM 1 FROM owners WHERE bot_id=p_bot AND owner_id=p_owner FOR UPDATE;
    IF requested IS NOT NULL THEN
        SELECT * INTO current_profile FROM provider_profiles
          WHERE bot_id=p_bot AND owner_id=p_owner AND id=requested FOR UPDATE;
        IF NOT FOUND OR current_profile.version IS DISTINCT FROM (change->>'version')::bigint THEN
            blocked := 'Профиль изменился. Открой /providers заново.';
        ELSIF operation='save' AND
              (current_profile.settings->>'base_url',current_profile.settings->>'protocol') IS DISTINCT FROM
              (incoming->>'base_url',incoming->>'protocol') THEN
            blocked := 'Для другого адреса или протокола создай новое подключение в /providers.';
        ELSIF operation='route' AND NOT current_profile.enabled THEN
            blocked := 'Подключение отключено. Сначала проверь его.';
        ELSIF operation IN ('delete','disable') AND EXISTS (SELECT FROM provider_jobs(p_bot,p_owner,requested)) THEN
            blocked := 'Остались зависимые задания. Заверши их или отмени через /cancel.';
        END IF;
    ELSIF operation IS DISTINCT FROM 'save' THEN
        blocked := 'Профиль недоступен. Открой /providers.';
    ELSIF (SELECT count(*) FROM provider_profiles WHERE bot_id=p_bot AND owner_id=p_owner)>=24 THEN
        blocked := 'Сохранено 24 подключения. Удали ненужный профиль через /providers.';
    END IF;

    IF blocked IS NOT NULL THEN
        RETURN finish_before_profiles(p_bot,p_owner,p_job,p_attempt,jsonb_build_object('text',blocked,'buttons','[]'::jsonb),p_ttl);
    END IF;

    IF NOT finish_before_profiles(p_bot,p_owner,p_job,p_attempt,p_reply-'activate'-'manage',p_ttl) THEN
        RETURN false;
    END IF;

    IF operation='save' AND requested IS NULL THEN
        INSERT INTO provider_profiles(bot_id,owner_id,settings)
            VALUES (p_bot,p_owner,incoming) RETURNING id INTO requested;
        assignment := 'chat';
    ELSIF operation='save' THEN
        UPDATE provider_profiles SET settings=incoming-'id'-'version',enabled=true,version=version+1
            WHERE bot_id=p_bot AND owner_id=p_owner AND id=requested;
    ELSIF operation='route' THEN
        assignment := change->>'task';
    ELSIF operation='rename' THEN
        UPDATE provider_profiles SET settings=jsonb_set(settings,'{name}',change->'name'),version=version+1
            WHERE bot_id=p_bot AND owner_id=p_owner AND id=requested;
    ELSIF operation='disable' THEN
        UPDATE provider_profiles SET enabled=false,version=version+1
            WHERE bot_id=p_bot AND owner_id=p_owner AND id=requested;
        DELETE FROM provider_routes WHERE bot_id=p_bot AND owner_id=p_owner AND profile_id=requested;
    ELSIF operation='delete' THEN
        DELETE FROM provider_profiles WHERE bot_id=p_bot AND owner_id=p_owner AND id=requested;
    ELSE
        RAISE EXCEPTION 'invalid_profile_operation';
    END IF;

    IF assignment IS NOT NULL THEN
        INSERT INTO provider_routes VALUES (p_bot,p_owner,assignment,requested)
            ON CONFLICT (bot_id,owner_id,task) DO UPDATE SET profile_id=excluded.profile_id;
    END IF;

    PERFORM sync_chat_profile(p_bot,p_owner);
    RETURN true;
END $$;

INSERT INTO atlas_migrations (version) VALUES (6);
\endif
COMMIT;
