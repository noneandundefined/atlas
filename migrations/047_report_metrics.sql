BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=47) AS installed \gset
\if :installed
\else

CREATE FUNCTION audience_allowed(b bigint,o bigint,jid bigint,attempt_no integer,target bigint)
RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN channel_policies c ON c.space_id=m.id AND c.channel_id=target
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.attempt=attempt_no
        AND j.state='running' AND j.lease_until>now() AND NOT c.paused AND c.mode<>'draft'
        AND action_allowed(b,o,'channel',u.received_at))
$$;

ALTER FUNCTION office_step(bigint,bigint,bigint,integer,jsonb) RENAME TO office_before_metrics;
CREATE FUNCTION office_step(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,req jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    snapshot jsonb;
    scope_id bigint;
    first_at timestamptz;
    last_at timestamptz;
    audience text := 'нет доступа или канал отключён';
    history jsonb;
    materials_count int;
    summary text;
BEGIN
    IF req->>'op'='audience' THEN
        RETURN jsonb_build_object('allowed',audience_allowed(p_bot,p_owner,p_job,p_attempt,(req->>'channel')::bigint));
    END IF;
    IF req->>'op' IS DISTINCT FROM 'snapshot' OR EXISTS (SELECT FROM report_snapshots WHERE job_id=p_job) THEN
        RETURN office_before_metrics(p_bot,p_owner,p_job,p_attempt,req);
    END IF;
    snapshot := office_before_metrics(p_bot,p_owner,p_job,p_attempt,req);
    SELECT space_id INTO scope_id FROM report_snapshots WHERE job_id=p_job;
    IF NOT FOUND OR NOT snapshot ? 'lines' THEN
        RETURN snapshot;
    END IF;

    first_at := (snapshot->>'from')::timestamptz;
    last_at := (snapshot->>'calculated_at')::timestamptz;
    IF audience_allowed(p_bot,p_owner,p_job,p_attempt,(req#>>'{audience,channel}')::bigint) THEN
        audience := CASE WHEN req#>>'{audience,count}' ~ '^[0-9]+$' THEN
            (CASE WHEN req#>>'{audience,mode}'='fixture' THEN 'демо · ' ELSE 'Telegram · ' END)
              ||'участников '||(req#>>'{audience,count}')
            ELSE 'нет ответа Telegram' END;
    END IF;

    SELECT count(*) INTO materials_count FROM materials a JOIN jobs j ON j.id=a.job_id
      JOIN updates u USING(bot_id,update_id) WHERE a.space_id=scope_id AND a.expires_at>now()
        AND u.received_at BETWEEN first_at AND last_at;
    -- The latest revision per instrument and source is a standalone experiment.
    -- Summing overlapping windows would count the same trades multiple times.
    SELECT jsonb_agg(line ORDER BY line) INTO history FROM (
        SELECT DISTINCT ON (h.symbol,h.frame,r.snapshot#>>'{instrument,mode}')
          format('Бэктест #%s · %s · %s %s · закрыто %s · после затрат %s тиков · %s UTC',
            r.job_id,CASE r.snapshot#>>'{instrument,mode}' WHEN 'fixture' THEN 'демо'
              WHEN 'direct' THEN 'Binance Spot' ELSE 'источник неизвестен' END,
            h.symbol,h.frame,h.sample,h.net_ticks,to_char(r.created_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI')) AS line
          FROM strategy_reports h JOIN market_runs r USING(job_id,space_id)
          WHERE r.space_id=scope_id AND r.created_at BETWEEN first_at AND last_at
          ORDER BY h.symbol,h.frame,r.snapshot#>>'{instrument,mode}',h.revision DESC
    ) reports;
    summary := 'Аудитория — '||audience||E'\nМатериалы — '||materials_count||
        E'\nСтратегии — '||CASE WHEN history IS NULL THEN 'за период нет бэктестов'
             ELSE 'бэктестов в PDF и XLSX · '||jsonb_array_length(history) END;
    snapshot := jsonb_set(snapshot,'{lines,6}',to_jsonb(summary));
    snapshot := jsonb_set(snapshot,'{details}',snapshot->'details'||COALESCE(history,'[]'::jsonb));
    UPDATE report_snapshots SET data=snapshot WHERE job_id=p_job AND space_id=scope_id;
    RETURN snapshot;
END $$;

INSERT INTO atlas_migrations(version) VALUES (47);
\endif
COMMIT;
