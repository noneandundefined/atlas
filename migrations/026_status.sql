BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=26) AS installed \gset
\if :installed
\else

-- The session identity also includes its start time. A recycled PID is not
-- evidence that the worker is still connected.
CREATE TABLE worker_heartbeats (
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    service text NOT NULL CHECK (service IN ('worker','fast','scheduler')),
    pid integer NOT NULL,
    started_at timestamptz NOT NULL,
    checked_at timestamptz NOT NULL,
    PRIMARY KEY (bot_id,owner_id,service)
);

CREATE FUNCTION record_pulse(p_bot bigint,p_owner bigint,p_service text)
RETURNS void LANGUAGE sql AS $$
    INSERT INTO worker_heartbeats
        SELECT p_bot,p_owner,p_service,pid,backend_start,clock_timestamp()
        FROM pg_stat_activity WHERE pid=pg_backend_pid()
    ON CONFLICT (bot_id,owner_id,service) DO UPDATE
        SET pid=excluded.pid,started_at=excluded.started_at,checked_at=excluded.checked_at
$$;

-- Only the result and time of an actual attempt, never the request, response,
-- URL, provider name, key, or exception text.
CREATE TABLE connection_health (
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    service text NOT NULL CHECK (service IN ('delivery','model','market')),
    outcome text NOT NULL CHECK (outcome IN ('ok','failed','stale')),
    checked_at timestamptz NOT NULL,
    PRIMARY KEY (bot_id,owner_id,service)
);

-- A stopped ordinary worker must not block diagnostics behind its backlog.
ALTER FUNCTION enqueue(bigint,bigint,jsonb,integer) RENAME TO enqueue_before_status;
CREATE FUNCTION enqueue(p_bot bigint,p_owner bigint,p_event jsonb,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    topic bigint := (p_event->>'topic_id')::bigint;
    incoming bigint := (p_event->>'update_id')::bigint;
BEGIN
    IF p_event->>'kind' IS DISTINCT FROM 'text' OR p_event->>'text' IS DISTINCT FROM '/status' THEN
        RETURN enqueue_before_status(p_bot,p_owner,p_event,p_limit);
    END IF;
    INSERT INTO owners VALUES (p_bot,p_owner,p_owner) ON CONFLICT DO NOTHING;
    INSERT INTO topics(bot_id,owner_id,topic_id) VALUES (p_bot,p_owner,topic) ON CONFLICT DO NOTHING;
    INSERT INTO updates(bot_id,update_id,owner_id,topic_id,event)
        VALUES (p_bot,incoming,p_owner,topic,p_event) ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN
        RETURN false;
    END IF;

    PERFORM pg_advisory_xact_lock(hashtextextended(p_bot::text,1));
    IF (SELECT count(*) FROM jobs WHERE bot_id=p_bot AND fast
          AND state IN ('queued','running','retry_wait'))>=p_limit THEN
        RAISE EXCEPTION 'queue_full';
    END IF;
    INSERT INTO jobs(bot_id,update_id,fast) VALUES (p_bot,incoming,true);
    RETURN true;
END $$;

-- Either worker can serve diagnostics. Never steal callbacks or cancellation.
ALTER FUNCTION claim_job(bigint,bigint,boolean,integer,integer) RENAME TO claim_before_status;
CREATE FUNCTION claim_job(p_bot bigint,p_owner bigint,p_fast boolean,p_lease integer,p_limit integer)
RETURNS TABLE(job_id bigint,generation integer,payload jsonb,button_action text,selection jsonb,active_profile jsonb)
LANGUAGE plpgsql AS $$
DECLARE
    task jobs;
BEGIN
    IF NOT p_fast THEN
        SELECT j.* INTO task FROM jobs j JOIN updates u USING(bot_id,update_id)
          WHERE j.bot_id=p_bot AND u.owner_id=p_owner AND j.fast
            AND ((j.state IN ('queued','retry_wait') AND j.available_at<=now())
              OR (j.state='running' AND j.lease_until<=now()))
            AND u.event->>'kind'='text' AND u.event->>'text'='/status'
          ORDER BY j.available_at,j.id LIMIT 1 FOR UPDATE OF j SKIP LOCKED;
        IF FOUND THEN
            IF task.state='running' THEN
                UPDATE jobs SET state=CASE WHEN attempt>=p_limit THEN 'failed' ELSE 'retry_wait' END,
                    lease_until=NULL,reason='lease_expired',available_at=now() WHERE id=task.id;
            END IF;
            IF task.attempt<p_limit THEN
                UPDATE jobs SET state='running',reason='claimed',attempt=attempt+1,
                    lease_until=now()+make_interval(secs=>p_lease) WHERE id=task.id;
                RETURN QUERY SELECT task.id,task.attempt+1,u.event,NULL::text,'{}'::jsonb,'{}'::jsonb
                    FROM updates u WHERE u.bot_id=p_bot AND u.update_id=task.update_id;
                RETURN;
            END IF;
        END IF;
    END IF;
    RETURN QUERY SELECT * FROM claim_before_status(p_bot,p_owner,p_fast,p_lease,p_limit);
END $$;

CREATE FUNCTION status_report(p_bot bigint,p_owner bigint,p_job bigint,stamp timestamptz)
RETURNS text LANGUAGE sql STABLE AS $$
    WITH workers AS (
        SELECT string_agg(v.label||' — '||CASE
                WHEN h.pid IS NULL THEN 'нет данных'
                WHEN a.pid IS NULL THEN 'остановлен'
                WHEN h.checked_at<stamp-interval '10 seconds' THEN 'нет свежих данных'
                ELSE 'работает' END ||
                COALESCE(' · '||to_char(h.checked_at AT TIME ZONE 'UTC','DD.MM HH24:MI:SS'),''),
                E'\n' ORDER BY v.ord) AS body
        FROM (VALUES (1,'worker','Основной'),(2,'fast','Быстрый'),(3,'scheduler','Планировщик')) v(ord,service,label)
        LEFT JOIN worker_heartbeats h ON h.service=v.service AND h.bot_id=p_bot AND h.owner_id=p_owner
        LEFT JOIN pg_stat_activity a ON a.pid=h.pid AND a.backend_start=h.started_at
    ), queue AS (
        SELECT format(E'В очереди %s · выполняются %s · ждут повтора %s\nБез активного исполнителя %s · ошибок заданий %s\nЖдут подтверждения %s · из них без ключа %s',
            count(*) FILTER (WHERE state='queued'),count(*) FILTER (WHERE state='running' AND lease_until>stamp),
            count(*) FILTER (WHERE state='retry_wait'),count(*) FILTER (WHERE state='running' AND lease_until<=stamp),
            count(*) FILTER (WHERE state='failed'),count(*) FILTER (WHERE state='waiting_approval'),
            count(*) FILTER (WHERE state='waiting_approval' AND reason='key_unavailable')) AS body
        FROM jobs j JOIN updates u USING(bot_id,update_id)
        WHERE j.bot_id=p_bot AND u.owner_id=p_owner AND j.id<>p_job
          AND state IN ('queued','retry_wait','running','waiting_approval','failed')
    ), operations AS (
        SELECT format('Операции с ошибкой %s · с неизвестным исходом %s',
            count(*) FILTER (WHERE e.state='failed'),count(*) FILTER (WHERE e.state='unknown')) AS body
        FROM external_operations e JOIN jobs j ON j.id=e.job_id JOIN updates u USING(bot_id,update_id)
        WHERE j.bot_id=p_bot AND u.owner_id=p_owner AND e.state IN ('failed','unknown')
    ), connections AS (
        SELECT string_agg(v.label||' — '||CASE
                WHEN c.checked_at IS NULL THEN 'нет данных'
                WHEN c.checked_at<stamp-interval '5 minutes' OR c.outcome='stale' THEN
                    'нет свежих данных' || CASE WHEN c.outcome='failed' THEN ' · был сбой' ELSE '' END
                WHEN c.outcome='failed' THEN 'сбой'
                ELSE 'успешно' END ||
                COALESCE(' · '||to_char(c.checked_at AT TIME ZONE 'UTC','DD.MM HH24:MI:SS'),''),
                E'\n' ORDER BY v.ord) AS body
        FROM (VALUES (1,'delivery','Доставка'),(2,'model','Модель'),(3,'market','Рынок')) v(ord,service,label)
        LEFT JOIN connection_health c ON c.service=v.service AND c.bot_id=p_bot AND c.owner_id=p_owner
    )
    SELECT format(E'Проверка · %s UTC\n%s\n\n%s\n%s\n\nПоследние обращения · UTC\n%s',
        to_char(stamp AT TIME ZONE 'UTC','DD.MM.YYYY HH24:MI:SS'),workers.body,queue.body,operations.body,connections.body)
    FROM workers,queue,operations,connections
$$;

-- A read-only interaction must not replace the owner's current buttons or
-- consume a pending prompt. Preserve the same job fence and outbox transaction.
CREATE FUNCTION finish_status(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    topic bigint;
    body text;
BEGIN
    SELECT u.topic_id INTO topic FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE j.bot_id=p_bot AND u.owner_id=p_owner AND j.id=p_job AND j.fast
        AND j.attempt=p_attempt AND j.state='running' AND j.lease_until>now()
        AND u.event->>'kind'='text' AND u.event->>'text'='/status' FOR UPDATE OF j;
    IF NOT FOUND THEN
        RETURN false;
    END IF;
    body := status_report(p_bot,p_owner,p_job,clock_timestamp());
    INSERT INTO outbox(job_id,kind,payload) VALUES (p_job,'local.sendMessage',
        jsonb_strip_nulls(jsonb_build_object('chat_id',p_owner,'message_thread_id',NULLIF(topic,0),'text',body)));
    INSERT INTO external_operations VALUES (p_job,'local.sendMessage',NULL,'pending');
    UPDATE jobs SET state='succeeded',reason='status',lease_until=NULL WHERE id=p_job;
    RETURN true;
END $$;

INSERT INTO atlas_migrations(version) VALUES (26);
\endif
COMMIT;
