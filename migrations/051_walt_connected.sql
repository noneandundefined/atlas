BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=51) AS installed \gset
\if :installed
\else

-- Only the original job, never the OAuth state, code or tokens, identifies
-- a pending login in storage. A new login or executor invalidates the old one.
ALTER TABLE walt_settings
    ADD COLUMN login_job bigint REFERENCES jobs,
    ADD COLUMN login_until timestamptz;

ALTER FUNCTION walt_reset(bigint) RENAME TO walt_reset_before_login;
CREATE FUNCTION walt_reset(scope bigint) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM walt_reset_before_login(scope);
    UPDATE walt_settings SET login_job=NULL,login_until=NULL WHERE space_id=scope;
END $$;

ALTER FUNCTION walt_summary(bigint,bigint,jsonb,jsonb,boolean) RENAME TO walt_summary_before_login;
CREATE FUNCTION walt_summary(scope bigint,jid bigint,p jsonb,r jsonb,fixture boolean)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    body text;
BEGIN
    -- A menu opened immediately after disconnect must not see the previous
    -- session while waiting for the executor's next heartbeat.
    IF r ? 'disconnected' OR r ? 'link' OR r->>'error' IN ('restricted','revoked','disconnected') THEN
        UPDATE walt_executors SET connected_space=NULL
          WHERE pid=pg_backend_pid() AND connected_space=scope;
    END IF;
    IF p->>'op'='connect' AND r ? 'link' THEN
        UPDATE walt_settings SET login_job=jid,login_until=clock_timestamp()+interval '3 minutes'
          WHERE space_id=scope;
        RETURN E'🔐 Подключение Walt · только чтение (perps.readonly)\nОткрой ссылку на компьютере с доступом к порту 8765, выбери субсчёт и подтверди доступ в течение трёх минут. Я напишу сюда, когда проверю подключение.\n'||(r->>'link');
    ELSIF r->>'error'='pending' THEN
        RETURN 'Жду подтверждения в Walt. Когда проверю подключение, напишу сюда.';
    END IF;

    body := walt_summary_before_login(scope,jid,p,r,fixture);
    IF p->>'op'='connect' AND r ? 'snapshot' AND NOT r ? 'error'
        AND walt_projection(r->'snapshot',p->>'symbol') IS NOT NULL THEN
        RETURN E'✅ Walt успешно подключён.\n'||body;
    END IF;
    RETURN body;
END $$;

CREATE FUNCTION walt_login_message(connected boolean,fixture boolean)
RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE WHEN fixture THEN E'🧪 Эмулятор Walt\n' ELSE '' END ||
        CASE WHEN connected THEN E'✅ Walt успешно подключён.\nДоступ к агентскому субсчёту только для чтения. Торговля отключена.\n\nМожешь написать «Покажи счёт Walt» или «Покажи позиции Walt».'
             ELSE 'Не удалось подтвердить подключение Walt. Открой «Интеграции» и попробуй снова.' END
$$;

-- The executor checks the binding twice, before and after the network round
-- trip. Consuming login_until and staging the one reply are atomic.
CREATE FUNCTION walt_complete_login(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    scope bigint := (input->>'space')::bigint;
    original bigint := (input->>'job')::bigint;
    topic bigint;
    fixture boolean;
    connected boolean;
    incoming bigint;
    jid bigint;
    kind_name text;
    body text;
BEGIN
    SELECT m.topic_id,e.transport='fixture' INTO topic,fixture
      FROM walt_settings s JOIN memory_spaces m ON m.id=s.space_id
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON p.bot_id=b AND p.owner_id=o AND p.profile->>'id'=m.provider_id::text
      JOIN jobs j ON j.id=s.login_job JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
      JOIN walt_executors e ON e.bot_id=b AND e.owner_id=o AND e.pid=pg_backend_pid()
      WHERE s.space_id=scope AND s.login_job=original AND s.login_until>clock_timestamp()
        AND m.bot_id=b AND m.owner_id=o AND m.generation=(input->>'generation')::bigint
        AND s.mode='off' AND NOT s.trading AND j.state='succeeded' AND j.bot_id=b AND u.owner_id=o
        AND u.topic_id=m.topic_id AND u.memory_id=scope AND u.memory_generation=m.generation
        AND e.ceiling='readonly' AND e.transport IS NOT NULL
        AND NOT EXISTS (SELECT FROM walt_requests r WHERE r.space_id=scope AND r.job_id>original
          AND r.proposal->>'op' IN ('connect','off','disconnect','paper'))
      FOR UPDATE OF e FOR SHARE OF t,m,p FOR UPDATE OF s;
    IF NOT FOUND THEN
        RETURN '{"valid":false}';
    END IF;
    IF NOT input ? 'success' THEN
        RETURN '{"valid":true}';
    END IF;

    connected := input->'success'='true'::jsonb;
    UPDATE walt_settings SET login_until=NULL,mode=CASE WHEN connected THEN 'readonly' ELSE 'off' END
      WHERE space_id=scope;
    UPDATE walt_executors SET connected_space=CASE WHEN connected THEN scope END,checked_at=clock_timestamp()
      WHERE bot_id=b AND owner_id=o AND pid=pg_backend_pid();

    incoming := -nextval('scheduled_update_ids');
    kind_name := CASE WHEN connected THEN 'walt_connected' ELSE 'walt_login_failed' END;
    body := walt_login_message(connected,fixture);
    INSERT INTO updates(bot_id,owner_id,topic_id,update_id,event,memory_data)
      VALUES(b,o,topic,incoming,jsonb_build_object('kind',kind_name,'topic_id',topic,
             'update_id',incoming,'login_job',original),true);
    INSERT INTO jobs(bot_id,update_id,fast,state,reason)
      VALUES(b,incoming,true,'succeeded',kind_name) RETURNING id INTO jid;
    INSERT INTO outbox(job_id,kind,payload) VALUES(jid,'local.sendMessage',
        jsonb_strip_nulls(jsonb_build_object('chat_id',o,'message_thread_id',NULLIF(topic,0),'text',body)));
    INSERT INTO external_operations VALUES(jid,'local.sendMessage',NULL,'pending');
    RETURN '{"valid":true}';
END $$;

-- A delayed notification must still belong to the same owner, project,
-- provider and live executor when the Telegram sender picks it up.
CREATE FUNCTION walt_connection_current(src updates) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT FROM memory_spaces m JOIN walt_settings s ON s.space_id=m.id
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON p.bot_id=m.bot_id AND p.owner_id=m.owner_id AND p.profile->>'id'=m.provider_id::text
      JOIN walt_executors e ON e.bot_id=m.bot_id AND e.owner_id=m.owner_id
      JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
      WHERE m.id=src.memory_id AND m.generation=src.memory_generation AND m.bot_id=src.bot_id
        AND m.owner_id=src.owner_id AND m.topic_id=src.topic_id AND s.login_job=(src.event->>'login_job')::bigint
        AND s.login_until IS NULL AND e.checked_at>now()-interval '45 seconds'
        AND src.received_at>now()-interval '3 minutes'
        AND ((src.event->>'kind'='walt_connected' AND e.connected_space=m.id AND s.mode='readonly')
          OR (src.event->>'kind'='walt_login_failed' AND e.connected_space IS NULL AND s.mode='off')))
$$;

INSERT INTO atlas_migrations(version) VALUES(51);
\endif
COMMIT;
