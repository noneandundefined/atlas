BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=63) AS installed \gset
\if :installed
\else

-- Keep the existing profile id, credential binding, memory and channel.
-- Previously admitted jobs retain their immutable profile snapshots.
UPDATE provider_profiles SET settings=settings||jsonb_build_object(
    'max_tokens',4096,'image_model','gpt-image-2.5-sunburst',
    'capabilities',COALESCE(settings->'capabilities','{}')||'{"images":true}'::jsonb),
    version=version+1
  WHERE settings @> '{"base_url":"https://tooken.club/v1","protocol":"chat_completions","auth":"bearer"}';

CREATE FUNCTION assign_tooken_tasks(b bigint,o bigint,selected uuid) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT FROM provider_profiles p WHERE (p.bot_id,p.owner_id,p.id)=(b,o,selected)
        AND p.enabled AND p.settings @> '{"base_url":"https://tooken.club/v1","protocol":"chat_completions",
            "auth":"bearer","image_model":"gpt-image-2.5-sunburst"}') THEN
        INSERT INTO provider_routes(bot_id,owner_id,task,profile_id)
          SELECT b,o,task,selected FROM unnest(ARRAY['posts','lessons','analytics','images']) task
          ON CONFLICT (bot_id,owner_id,task) DO UPDATE SET profile_id=excluded.profile_id;
    END IF;
END $$;

CREATE FUNCTION follow_tooken_chat() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM assign_tooken_tasks(NEW.bot_id,NEW.owner_id,NEW.profile_id);
    RETURN NEW;
END $$;
CREATE TRIGGER tooken_chat_routes AFTER INSERT OR UPDATE OF profile_id ON provider_routes
    FOR EACH ROW WHEN (NEW.task='chat') EXECUTE FUNCTION follow_tooken_chat();

DO $$
DECLARE r provider_routes;
BEGIN
    FOR r IN SELECT * FROM provider_routes WHERE task='chat' LOOP
        PERFORM assign_tooken_tasks(r.bot_id,r.owner_id,r.profile_id);
        PERFORM sync_chat_profile(r.bot_id,r.owner_id);
    END LOOP;
END $$;

-- The model selects a private draft or an image. It cannot provide a URL
-- for the media API, a file, an approval or a publication destination.
ALTER FUNCTION assistant_command(jsonb) RENAME TO command_before_media;
CREATE FUNCTION assistant_command(d jsonb) RETURNS text LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
    op text := d->>'action';
    prompt text := btrim(d->>'prompt');
BEGIN
    IF op NOT IN ('draw','redraw','photo_post') THEN
        RETURN command_before_media(d);
    END IF;
    IF jsonb_typeof(d->'prompt') IS DISTINCT FROM 'string' OR length(prompt) NOT BETWEEN 1 AND 900
       OR octet_length(prompt)>4096 THEN
        RETURN NULL;
    END IF;
    IF op='photo_post' THEN
        IF d-'action'-'prompt'-'text'-'links'<>'{}' OR jsonb_typeof(d->'text') IS DISTINCT FROM 'string'
           OR length(btrim(d->>'text')) NOT BETWEEN 1 AND 3500
           OR (d ? 'links' AND jsonb_typeof(d->'links')<>'boolean') THEN
            RETURN NULL;
        END IF;
    ELSIF d-'action'-'prompt'<>'{}' THEN
        RETURN NULL;
    END IF;
    RETURN CASE WHEN op='redraw' THEN '/redraw ' ELSE '/draw ' END || prompt;
END $$;

ALTER FUNCTION assistant_decide(bigint,bigint,bigint,integer,jsonb) RENAME TO decide_before_media;
CREATE FUNCTION assistant_decide(b bigint,o bigint,jid bigint,attempt_no integer,request jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    result jsonb := decide_before_media(b,o,jid,attempt_no,request);
    d jsonb := request->'intent';
    caption text;
    ev jsonb;
BEGIN
    IF result#>>'{event,assistant_action}' IS DISTINCT FROM 'photo_post' THEN
        RETURN result;
    END IF;
    caption := btrim(d->>'text');
    IF d->'links'='true'::jsonb THEN
        caption := caption||E'\n\nБанк России · https://www.cbr.ru/\nФинансовая культура · https://fincult.info/';
    END IF;
    UPDATE updates u SET event=u.event||jsonb_build_object('compose',true,'photo_caption',caption)
      FROM jobs j WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o
        AND (j.bot_id,j.update_id)=(u.bot_id,u.update_id) RETURNING u.event INTO STRICT ev;
    RETURN jsonb_set(result,'{event}',ev);
END $$;

CREATE FUNCTION clear_photo_caption() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.event := NEW.event-'photo_caption';
    RETURN NEW;
END $$;
CREATE TRIGGER clear_photo_caption BEFORE UPDATE OF event ON updates
    FOR EACH ROW WHEN (NEW.event ? 'photo_caption' AND NOT NEW.event ? 'text')
    EXECUTE FUNCTION clear_photo_caption();

INSERT INTO atlas_migrations(version) VALUES(63);
\endif
COMMIT;
