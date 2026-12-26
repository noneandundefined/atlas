BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=72) AS installed \gset
\if :installed
\else

-- A fixed-channel grant from an older deployment is never a grant for a
-- forwarded channel. Keep the approved schedule and feeds with the binding.
ALTER TABLE channel_bindings ADD COLUMN auto_spec jsonb;
ALTER TABLE channel_bindings ADD COLUMN auto_by bigint REFERENCES jobs;
ALTER TABLE channel_bindings ADD COLUMN auto_since timestamptz;
CREATE FUNCTION revoke_bound_auto() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.auto_spec := NULL;
    NEW.auto_by := NULL;
    NEW.auto_since := NULL;
    RETURN NEW;
END $$;
CREATE TRIGGER revoke_bound_auto BEFORE UPDATE OF bound_by,channel_id ON channel_bindings
    FOR EACH ROW EXECUTE FUNCTION revoke_bound_auto();

CREATE FUNCTION bound_auto_spec(cfg channel_policies,binding bigint) RETURNS jsonb
LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('channel',cfg.channel_id,'binding',binding,'schedule',s.id,
        'time',to_char(s.local_time,'HH24:MI'),'zone',s.zone,'feeds',news_feeds(cfg.space_id,cfg))
      FROM schedules s JOIN schedule_settings t USING(bot_id,owner_id)
      WHERE s.id=cfg.schedule_id AND s.space_id=cfg.space_id AND s.purpose='edition'
        AND s.enabled AND s.zone=t.zone AND active_space(s)
$$;

ALTER FUNCTION channel_page(bigint,text) RENAME TO page_before_bound_auto;
CREATE FUNCTION channel_page(scope bigint,body text) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    status text;
BEGIN
    IF body IS NULL THEN
        SELECT format('Канал %s · автопубликация · %s · %s %s. Отключить — /channel approval.',
            c.channel_id,CASE WHEN c.paused THEN 'пауза'
                WHEN b.auto_spec IS DISTINCT FROM bound_auto_spec(c,b.bound_by) THEN 'нужно повторное согласие'
                ELSE 'согласована' END,b.auto_spec->>'time',b.auto_spec->>'zone') INTO status
          FROM channel_bindings b JOIN channel_policies c USING(space_id,channel_id)
          WHERE b.space_id=scope AND c.mode='auto' AND b.auto_by IS NOT NULL;
    END IF;
    RETURN page_before_bound_auto(scope,COALESCE(body,status));
END $$;

ALTER FUNCTION telegram_publication(bigint,bigint,bigint,integer,jsonb,text) RENAME TO publication_before_bound_auto;
CREATE FUNCTION telegram_publication(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,req jsonb,policy text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    op text := req->>'op';
    manual text := CASE policy WHEN 'auto' THEN 'approval' WHEN 'fixture_auto' THEN 'fixture' ELSE policy END;
    src updates;
    answer jsonb;
    active channel_bindings;
    cfg channel_policies;
    spec jsonb;
    consent buttons;
    sources text;
    line text;
    stale jsonb := '{"text":"Настройки изменились. Проверь канал, время и источники через /channel auto."}';
BEGIN
    IF req->'managed' IS DISTINCT FROM 'true'::jsonb OR policy IS NULL OR policy NOT IN ('auto','fixture_auto') THEN
        RETURN publication_before_bound_auto(p_bot,p_owner,p_job,p_attempt,req,policy);
    END IF;
    IF op='receipt' THEN
        RETURN publication_before_bound_auto(p_bot,p_owner,p_job,p_attempt,req,manual);
    END IF;
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles c ON (c.bot_id,c.owner_id)=(m.bot_id,m.owner_id) AND c.profile->>'id'=m.provider_id::text
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j,m FOR SHARE OF t,c;
    IF NOT FOUND THEN
        RETURN stale;
    END IF;
    IF src.event->>'kind'='callback' THEN
        SELECT b.* INTO consent FROM buttons b JOIN topics t ON t.current_menu=b.job_id
          JOIN jobs j ON j.id=b.job_id JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
          WHERE b.action='post_auto' AND b.reserved_by=p_job AND b.used_at IS NULL AND b.expires_at>clock_timestamp()
            AND b.token::text=src.event->>'button' AND b.job_id=(src.event->>'message_id')::bigint
            AND (t.bot_id,t.owner_id,t.topic_id)=(p_bot,p_owner,src.topic_id)
            AND (u.memory_id,u.memory_generation)=(src.memory_id,src.memory_generation)
            AND u.event->>'kind'='text' AND btrim(u.event->>'text')='/channel auto' FOR UPDATE OF b;
    END IF;
    IF op='target' THEN
        answer := publication_before_bound_auto(p_bot,p_owner,p_job,p_attempt,req,manual);
        IF consent.job_id IS NOT NULL AND answer ? 'channel' THEN
            answer := answer||'{"check_admin":true}'::jsonb;
        END IF;
        RETURN answer;
    END IF;
    SELECT * INTO active FROM channel_bindings WHERE space_id=src.memory_id AND channel_id=(req->>'channel')::bigint
      AND bound_by=(req->>'binding')::bigint AND bound_by<=p_job AND direct=(policy='auto') FOR UPDATE;
    IF NOT FOUND THEN
        RETURN stale;
    END IF;
    SELECT * INTO STRICT cfg FROM channel_policies WHERE space_id=src.memory_id AND channel_id=active.channel_id FOR UPDATE;
    line := btrim(src.event->>'text');
    IF op='start' AND ((src.event->>'kind'='text' AND line='/channel auto') OR consent.job_id IS NOT NULL) THEN
        spec := bound_auto_spec(cfg,active.bound_by);
        IF cfg.paused OR NOT publication_enabled(cfg.space_id,src.received_at) THEN
            RETURN '{"text":"Публикации на паузе. Проверь /actions и /channel resume."}';
        ELSIF spec IS NULL OR jsonb_array_length(spec->'feeds')=0 THEN
            RETURN '{"text":"Сначала укажи часовой пояс, разреши источники и задай ежедневное время через /channel time ЧЧ:ММ."}';
        ELSIF EXISTS (SELECT FROM channel_deliveries WHERE channel_id=active.channel_id AND state='unknown') THEN
            RETURN '{"text":"Есть несверенная отправка. Проверь /archive и /post verify."}';
        END IF;
        IF consent.job_id IS NULL THEN
            SELECT string_agg((f->>'address')||COALESCE(' · '||(f->>'query'),''),', ')
              INTO sources FROM jsonb_array_elements(spec->'feeds') f;
            IF length(sources)>3300 THEN
                RETURN '{"text":"Список источников слишком длинный для подтверждения. Сократи его в редакции."}';
            END IF;
            RETURN jsonb_build_object('text',format(E'Канал %s · ежедневно в %s %s\nИсточники — %s\nНе более одного автоматического выпуска за местную дату. Без отдельной кнопки для каждого поста. Пауза — /channel pause. Ручной режим — /channel approval.',
                active.channel_id,spec->>'time',spec->>'zone',sources),
                'buttons',jsonb_build_array(jsonb_build_object('text','Включить автопубликацию','action','post_auto',
                    'selection',jsonb_build_object('spec',spec,'revision',cfg.revision)),channel_key('Отмена','status')));
        END IF;
        IF consent.selection->'spec' IS DISTINCT FROM spec OR
           consent.selection->>'revision' IS DISTINCT FROM cfg.revision::text THEN
            RETURN stale;
        ELSIF req->'admin' IS DISTINCT FROM 'true'::jsonb THEN
            RETURN '{"text":"Нет подтверждённых прав администратора на публикацию."}';
        END IF;
        PERFORM channel_config(src,cfg,'auto',publication_clock(),spec->>'zone');
        UPDATE channel_bindings SET auto_spec=spec,auto_by=p_job,auto_since=clock_timestamp()
            WHERE space_id=cfg.space_id;
        UPDATE channel_policies SET auto_grant=policy WHERE space_id=cfg.space_id AND channel_id=cfg.channel_id;
        RETURN jsonb_build_object('text',format('Автопубликация включена для %s · %s %s. Пауза — /channel pause.',
            cfg.channel_id,spec->>'time',spec->>'zone'));
    END IF;

    -- The existing fixed-channel policy checks schedule_runs.origin, the
    -- public projection, source freshness and the single delivery reservation.
    IF src.event->>'kind'='edition' AND cfg.mode='auto' AND op IN ('start','store','approve','check') THEN
        IF active.auto_by IS NULL OR active.auto_by>=p_job OR active.auto_since IS NULL
           OR active.auto_since>=src.received_at OR active.auto_spec IS NULL
           OR active.auto_spec IS DISTINCT FROM bound_auto_spec(cfg,active.bound_by)
           OR cfg.auto_grant IS DISTINCT FROM policy OR cfg.paused OR NOT publication_enabled(cfg.space_id,src.received_at) THEN
            RETURN stale;
        END IF;
        RETURN telegram_fixed_publication(p_bot,p_owner,p_job,p_attempt,req,policy);
    END IF;
    answer := publication_before_bound_auto(p_bot,p_owner,p_job,p_attempt,req,manual);
    IF op='start' AND line LIKE '/channel%' AND cfg.mode='auto' THEN
        IF EXISTS (SELECT FROM channel_policies WHERE space_id=cfg.space_id AND channel_id=cfg.channel_id
            AND (mode<>'auto' OR schedule_id IS DISTINCT FROM cfg.schedule_id)) THEN
            UPDATE channel_bindings SET auto_spec=NULL,auto_by=NULL,auto_since=NULL WHERE space_id=cfg.space_id;
            UPDATE channel_policies SET mode=CASE WHEN mode='auto' THEN 'approval' ELSE mode END,auto_grant=NULL
              WHERE space_id=cfg.space_id AND channel_id=cfg.channel_id;
            IF line LIKE '/channel time %' OR line LIKE '/channel drafts %' THEN
                RETURN '{"text":"Расписание изменилось. Автопубликация выключена. Проверь /channel auto."}';
            END IF;
        ELSIF line IN ('/channel','/channel resume','/channel pause') THEN
            RETURN channel_page(cfg.space_id,format('Канал %s · автопубликация · %s · %s %s. Отключить — /channel approval.',
                cfg.channel_id,CASE WHEN (SELECT paused FROM channel_policies WHERE space_id=cfg.space_id
                    AND channel_id=cfg.channel_id) THEN 'пауза'
                    WHEN active.auto_spec IS DISTINCT FROM bound_auto_spec(cfg,active.bound_by) THEN 'нужно повторное согласие'
                    ELSE 'активен' END,active.auto_spec->>'time',active.auto_spec->>'zone'));
        END IF;
    END IF;
    RETURN answer;
END $$;

INSERT INTO atlas_migrations(version) VALUES(72);
\endif
COMMIT;
