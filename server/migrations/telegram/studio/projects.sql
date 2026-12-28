CREATE TABLE studio_projects (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    generation bigint NOT NULL,
    profile_revision bigint NOT NULL,
    source jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX studio_recent ON studio_projects(space_id,created_at DESC);

CREATE TABLE studio_versions (
    id bigint PRIMARY KEY REFERENCES jobs,
    project_id uuid NOT NULL REFERENCES studio_projects ON DELETE CASCADE,
    version integer NOT NULL CHECK (version>0),
    parent bigint REFERENCES studio_versions,
    change text NOT NULL,
    brief jsonb NOT NULL,
    result jsonb,
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL DEFAULT now()+interval '30 days',
    UNIQUE(project_id,version)
);

CREATE TABLE studio_renders (
    version_id bigint PRIMARY KEY REFERENCES studio_versions ON DELETE CASCADE,
    state text NOT NULL DEFAULT 'queued' CHECK (state IN
        ('queued','planning','validating','rendering','checking','ready','blocked','failed','cancelled','needs_input')),
    mode text NOT NULL CHECK (mode IN ('master','ideas','sample')),
    attempt integer NOT NULL DEFAULT 0,
    artifact uuid UNIQUE,
    frame integer NOT NULL DEFAULT 0 CHECK (frame BETWEEN 0 AND 900),
    lease_until timestamptz,
    detail text,
    updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX studio_queue ON studio_renders(state,lease_until,version_id);

CREATE TABLE studio_releases (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    version_id bigint NOT NULL REFERENCES studio_versions ON DELETE CASCADE,
    platform text NOT NULL DEFAULT 'telegram',
    target bigint NOT NULL,
    package jsonb NOT NULL,
    approval bytea,
    due_at timestamptz,
    release_zone text,
    consent_by bigint UNIQUE REFERENCES jobs,
    consent_token uuid,
    -- For a scheduled release this is the delivery job, distinct from the consent.
    approved_by bigint UNIQUE REFERENCES jobs,
    approved_attempt integer CHECK (approved_attempt>0),
    reserved_at timestamptz,
    reconciled_by bigint UNIQUE REFERENCES jobs,
    reconciled_at timestamptz,
    external_id text,
    state text NOT NULL DEFAULT 'draft' CHECK (state IN ('draft','awaiting_approval','approved','scheduled',
        'sending','published','revoked','failed','unknown','needs_manual_finish','exported')),
    created_at timestamptz NOT NULL DEFAULT now(),
    sent_at timestamptz,
    CHECK ((due_at IS NULL)=(release_zone IS NULL)),
    CHECK ((consent_by IS NULL)=(consent_token IS NULL)),
    CHECK (state<>'scheduled' OR (due_at IS NOT NULL AND consent_by IS NOT NULL
        AND approved_by IS NOT NULL AND approval IS NOT NULL)),
    UNIQUE(version_id,platform,target)
);

-- A cancelled scheduled job or an early exit from the worker (e.g. draft
-- mode) cannot leave a permanent scheduling claim in the archive.
CREATE FUNCTION studio_job_closed() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE studio_releases SET state='revoked' WHERE approved_by=NEW.id AND state='scheduled';
    RETURN NULL;
END $$;
CREATE TRIGGER studio_job_finish AFTER UPDATE OF state ON jobs FOR EACH ROW
    WHEN (NEW.state IN ('succeeded','cancelled','failed','unknown')) EXECUTE FUNCTION studio_job_closed();

CREATE FUNCTION studio_drop_delivery() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF OLD.state='scheduled' AND (TG_OP='DELETE' OR NEW.state='revoked') THEN
        UPDATE jobs SET state='cancelled',reason='studio_revoked'
            WHERE id=OLD.approved_by AND state IN ('queued','retry_wait');
    END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER studio_withdraw AFTER UPDATE OF state OR DELETE ON studio_releases
    FOR EACH ROW EXECUTE FUNCTION studio_drop_delivery();

CREATE TABLE studio_log (
    version_id bigint NOT NULL REFERENCES studio_versions ON DELETE CASCADE,
    at timestamptz NOT NULL DEFAULT clock_timestamp(),
    state text NOT NULL,
    attempt integer,
    artifact uuid,
    detail text
);
CREATE INDEX studio_log_version ON studio_log(version_id,at);

CREATE FUNCTION studio_transition() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP='INSERT' OR OLD.state<>NEW.state OR
       (to_jsonb(OLD)->>'attempt') IS DISTINCT FROM (to_jsonb(NEW)->>'attempt') THEN
        IF TG_TABLE_NAME='studio_renders' THEN
            INSERT INTO studio_log VALUES(NEW.version_id,clock_timestamp(),NEW.state,NEW.attempt,NEW.artifact,NEW.detail);
        ELSE
            INSERT INTO studio_log(version_id,state,detail) VALUES(NEW.version_id,NEW.state,NEW.platform);
        END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER studio_render_change AFTER INSERT OR UPDATE ON studio_renders
    FOR EACH ROW EXECUTE FUNCTION studio_transition();
CREATE TRIGGER studio_release_change AFTER INSERT OR UPDATE ON studio_releases
    FOR EACH ROW EXECUTE FUNCTION studio_transition();

CREATE TABLE studio_settings (
    space_id bigint PRIMARY KEY REFERENCES memory_spaces ON DELETE CASCADE,
    profile_revision bigint NOT NULL CHECK (profile_revision>0),
    audio text NOT NULL DEFAULT 'music' CHECK (audio IN ('music','silent','speech')),
    seconds integer NOT NULL DEFAULT 16 CHECK (seconds BETWEEN 8 AND 30),
    scheduled boolean NOT NULL DEFAULT false,
    zone text, last_day date,
    feedback jsonb NOT NULL DEFAULT '{}'
);

-- A model change can keep the provider UUID and the same memory space.
-- Reconnecting later must never reactivate that profile's old subscription.
CREATE FUNCTION studio_forget_settings() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM studio_settings s USING memory_spaces m
        WHERE s.space_id=m.id AND (m.bot_id,m.owner_id)=(OLD.bot_id,OLD.owner_id);
    UPDATE studio_releases d SET state='revoked' FROM studio_versions v JOIN studio_projects p ON p.id=v.project_id
        JOIN memory_spaces m ON m.id=p.space_id
        WHERE d.version_id=v.id AND d.state IN ('awaiting_approval','scheduled')
          AND (m.bot_id,m.owner_id)=(OLD.bot_id,OLD.owner_id) AND p.profile_revision=OLD.revision;
    RETURN NULL;
END $$;
CREATE TRIGGER studio_chat_revision AFTER UPDATE OF revision ON chat_profiles
    FOR EACH ROW WHEN (OLD.revision<>NEW.revision) EXECUTE FUNCTION studio_forget_settings();

CREATE FUNCTION studio_time_changed() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE studio_releases d SET state='revoked' FROM studio_versions v JOIN studio_projects p ON p.id=v.project_id
        JOIN memory_spaces m ON m.id=p.space_id
        WHERE d.version_id=v.id AND d.state IN ('awaiting_approval','scheduled') AND d.due_at IS NOT NULL
          AND (m.bot_id,m.owner_id)=(OLD.bot_id,OLD.owner_id)
          AND (d.release_zone<>NEW.zone OR quiet_end(NEW::schedule_settings,d.due_at)>d.due_at);
    RETURN NULL;
END $$;
CREATE TRIGGER studio_zone_change AFTER UPDATE OF zone,quiet_from,quiet_to ON schedule_settings
    FOR EACH ROW EXECUTE FUNCTION studio_time_changed();

CREATE TABLE studio_metrics (
    release_id uuid NOT NULL REFERENCES studio_releases ON DELETE CASCADE,
    observed timestamptz NOT NULL DEFAULT now(),
    origin text NOT NULL,
    sample_size bigint NOT NULL CHECK (sample_size>=0),
    metrics jsonb NOT NULL,
    PRIMARY KEY (release_id,observed)
);

CREATE FUNCTION studio_enabled(b bigint,o bigint) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT NOT EXISTS (SELECT FROM module_decisions d WHERE (d.bot_id,d.owner_id,d.module)=(b,o,'studio')
                        AND (NOT d.enabled OR d.version<>'1.0.0'))
$$;

CREATE VIEW studio_current AS
    SELECT p.*,m.bot_id,m.owner_id,m.topic_id FROM studio_projects p
      JOIN memory_spaces m ON m.id=p.space_id AND m.generation=p.generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles c ON (c.bot_id,c.owner_id,c.revision)=(m.bot_id,m.owner_id,p.profile_revision)
     WHERE c.profile->>'id'=m.provider_id::text AND studio_enabled(m.bot_id,m.owner_id);

CREATE FUNCTION studio_reset() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM studio_settings WHERE space_id=NEW.id;
    DELETE FROM studio_projects WHERE space_id=NEW.id;
    RETURN NEW;
END $$;
CREATE TRIGGER studio_clear AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION studio_reset();

CREATE FUNCTION studio_disable() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE studio_settings SET scheduled=false WHERE space_id IN
        (SELECT id FROM memory_spaces WHERE (bot_id,owner_id)=(NEW.bot_id,NEW.owner_id));
    UPDATE studio_renders SET state='cancelled',lease_until=NULL,detail='Модуль отключён'
        WHERE state IN ('queued','planning','validating','rendering','checking') AND version_id IN
        (SELECT id FROM jobs WHERE bot_id=NEW.bot_id);
    UPDATE studio_releases SET state='revoked' WHERE state IN ('awaiting_approval','approved','scheduled')
        AND version_id IN (SELECT id FROM jobs WHERE bot_id=NEW.bot_id);
    DELETE FROM buttons WHERE action='studio' AND job_id IN (SELECT id FROM jobs WHERE bot_id=NEW.bot_id);
    RETURN NEW;
END $$;
CREATE TRIGGER studio_off AFTER INSERT OR UPDATE ON module_decisions FOR EACH ROW
    WHEN (NEW.module='studio' AND NOT NEW.enabled) EXECUTE FUNCTION studio_disable();

CREATE FUNCTION studio_artifact(v studio_versions,r studio_renders) RETURNS jsonb
LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT jsonb_build_object('artifact',r.artifact,'version',v.version,'sha256',v.result#>>'{manifest,sha256}',
        'width',v.result#>'{manifest,width}','height',v.result#>'{manifest,height}',
        'duration',v.result#>'{manifest,duration}','bytes',v.result#>'{manifest,bytes}')
$$;

CREATE OR REPLACE FUNCTION studio_video_allowed(p_job bigint,p_payload jsonb)
RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN studio_current p ON (p.bot_id,p.owner_id,p.topic_id,p.space_id,p.generation,p.profile_revision)=
                               (u.bot_id,u.owner_id,u.topic_id,u.memory_id,u.memory_generation,u.profile_revision)
      JOIN studio_versions v ON v.project_id=p.id
      JOIN studio_renders r ON r.version_id=v.id AND r.state='ready'
      WHERE j.id=p_job AND j.state='succeeded' AND v.expires_at>now() AND v.result#>'{quality,ok}'='true'
        AND r.artifact::text=p_payload#>>'{studio,artifact}' AND studio_artifact(v,r)=p_payload->'studio'
        AND p_payload->>'chat_id'=p.owner_id::text
        AND COALESCE(p_payload->>'message_thread_id','0')=p.topic_id::text)
$$;

CREATE FUNCTION studio_key(label text,op text,vid bigint DEFAULT NULL,arg text DEFAULT NULL)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_object('text',label,'action','studio','selection',
        jsonb_strip_nulls(jsonb_build_object('op',op,'version',vid,'arg',arg)))
$$;

CREATE FUNCTION studio_card(jid bigint,v studio_versions,download boolean) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    r studio_renders;
    p studio_current;
    key jsonb;
    keyboard jsonb := '[]';
    line jsonb := '[]';
    token_id uuid;
    items jsonb;
    caption text;
BEGIN
    SELECT * INTO STRICT r FROM studio_renders WHERE version_id=v.id AND state='ready' AND mode<>'ideas';
    SELECT * INTO STRICT p FROM studio_current WHERE id=v.project_id;
    caption := format(E'%s · %s с · версия %s · проверено\n%s',CASE WHEN r.mode='sample' THEN 'Проба' ELSE 'Atlas Studio' END,
                       v.result#>>'{manifest,duration}',v.version,v.result#>>'{plan,title}');
    IF NOT download THEN
        items := jsonb_build_array(studio_key('Изменить','edit',v.id),studio_key('Другой сюжет','ideas',v.id),
            studio_key('Скачать','download',v.id),studio_key('В редакцию','review',v.id),
            studio_key('Отложить','shelve',v.id),studio_key('Отменить','cancel',v.id),
            studio_key('Источники','info',v.id),studio_key('История','archive'),studio_key('Оценить','feedback',v.id));
        FOR key IN SELECT * FROM jsonb_array_elements(items) LOOP
            INSERT INTO buttons(job_id,action,selection,expires_at)
              VALUES(jid,'studio',key->'selection',now()+interval '15 minutes') RETURNING token INTO token_id;
            line := line||jsonb_build_object('text',key->>'text','callback_data',token_id);
            IF jsonb_array_length(line)=3 THEN
                keyboard := keyboard||jsonb_build_array(line);
                line := '[]';
            END IF;
        END LOOP;
        UPDATE topics SET current_menu=jid WHERE (bot_id,owner_id,topic_id)=(p.bot_id,p.owner_id,p.topic_id)
            AND (current_menu IS NULL OR current_menu<=jid);
        IF NOT FOUND THEN
            keyboard := '[]';
            caption := caption||E'\nОткрой /studio для правок.';
        END IF;
    END IF;
    PERFORM studio_video_enqueue(jid,CASE WHEN download THEN 'local.sendDocument' ELSE 'local.sendVideo' END,
        jsonb_strip_nulls(jsonb_build_object('chat_id',p.owner_id,'message_thread_id',NULLIF(p.topic_id,0),
            'caption',caption,'studio',studio_artifact(v,r),'reply_markup',
            CASE WHEN keyboard<>'[]' THEN jsonb_build_object('inline_keyboard',keyboard) END)));
END $$;
