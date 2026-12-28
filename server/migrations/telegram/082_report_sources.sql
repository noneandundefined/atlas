BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=82) AS installed \gset
\if :installed
\else

-- Check the same grant before the Telegram read and after the network wait.
-- Draft mode and the publishing pause govern writes, not membership counts.
CREATE FUNCTION report_channel_access(b bigint,o bigint,jid bigint,attempt_no integer,src jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    incoming updates;
    target bigint := (src->>'channel')::bigint;
    binding bigint := (src->>'binding')::bigint;
    active channel_bindings;
    policy channel_policies;
    disabled jsonb := '{"allowed":false,"status":"Доступ к каналу отключён"}';
    changed jsonb := '{"allowed":false,"status":"Привязка канала изменилась"}';
BEGIN
    SELECT u.* INTO incoming FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON (p.bot_id,p.owner_id,p.revision)=(b,o,u.profile_revision)
      WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no)
        AND (m.bot_id,m.owner_id,m.topic_id)=(b,o,u.topic_id) AND p.profile->>'id'=m.provider_id::text
        AND j.state='running' AND j.lease_until>now();
    IF NOT FOUND OR NOT action_allowed(b,o,'channel',incoming.received_at)
       OR EXISTS (SELECT FROM module_decisions WHERE (bot_id,owner_id,module)=(b,o,'channel') AND NOT enabled) THEN
        RETURN disabled;
    END IF;
    SELECT * INTO active FROM channel_bindings WHERE space_id=incoming.memory_id;
    IF src->'managed'='true' THEN
        IF active.channel_id IS NULL THEN
            RETURN '{"allowed":false,"status":"Канал не подключён в этой теме"}';
        END IF;
        IF (active.channel_id,active.bound_by,active.direct) IS DISTINCT FROM
           (target,binding,src->>'mode'='direct') OR binding>=jid THEN
            RETURN changed;
        END IF;
    ELSIF active.space_id IS NOT NULL OR src->>'mode' IS DISTINCT FROM 'fixture'
          OR binding IS DISTINCT FROM 0 OR src->'publishing' IS DISTINCT FROM 'true'::jsonb
          OR NOT audience_allowed(b,o,jid,attempt_no,target) THEN
        RETURN disabled;
    END IF;
    SELECT * INTO policy FROM channel_policies WHERE space_id=incoming.memory_id AND channel_id=target;
    IF NOT FOUND OR target>=0 OR NOT COALESCE(src->>'mode' IN ('direct','fixture','local'),false) THEN
        RETURN changed;
    END IF;
    RETURN jsonb_build_object('allowed',true,'status',CASE
        WHEN policy.paused THEN 'Публикации приостановлены'
        WHEN policy.mode='draft' OR src->'publishing' IS DISTINCT FROM 'true'::jsonb THEN 'Только черновики'
        WHEN policy.mode='auto' THEN 'Автопубликация'
        ELSE 'Публикация с подтверждением' END);
END $$;

-- A forwarded post, an observed post and a delivery receipt may all refer
-- to the same Telegram message. Prefer the receipt and its original date.
CREATE FUNCTION report_publications(scope bigint,src jsonb,first_at timestamptz,last_at timestamptz)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    WITH sent AS (
        SELECT d.message_id,d.checked_at,d.link FROM channel_deliveries d
          JOIN post_versions v ON v.id=d.version_id AND v.channel_id=d.channel_id
          WHERE v.space_id=scope AND d.channel_id=(src->>'channel')::bigint
            AND d.job_id>(src->>'binding')::bigint AND d.state='sent'
            AND v.live_channel=(src->>'mode'='direct')
    ), posts AS (
        SELECT link FROM sent WHERE checked_at BETWEEN first_at AND last_at
        UNION ALL
        SELECT NULL FROM channel_examples e WHERE e.space_id=scope AND src->'managed'='true'
          AND e.published_at BETWEEN first_at AND last_at AND e.expires_at>now()
          AND NOT EXISTS (SELECT FROM sent s WHERE s.message_id=e.message_id)
    )
    SELECT jsonb_build_object('count',count(*),'links',COALESCE(
        jsonb_agg('Публикация · '||link ORDER BY link) FILTER(WHERE link IS NOT NULL),'[]')) FROM posts
$$;

ALTER FUNCTION office_step(bigint,bigint,bigint,integer,jsonb) RENAME TO office_before_report_sources;
CREATE FUNCTION office_step(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,req jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src jsonb := req->'audience';
    access jsonb;
    snapshot jsonb;
    scope bigint;
    posts jsonb;
    members bigint;
    opened integer;
    board_demo boolean;
    has_tasks boolean;
    details jsonb;
    lines jsonb;
    audience text;
    demo boolean := src->>'mode' IS DISTINCT FROM 'direct';
BEGIN
    IF req->>'op'='audience' THEN
        RETURN report_channel_access(p_bot,p_owner,p_job,p_attempt,src);
    END IF;
    IF req->>'op' IS DISTINCT FROM 'snapshot' OR EXISTS (SELECT FROM report_snapshots WHERE job_id=p_job) THEN
        RETURN office_before_report_sources(p_bot,p_owner,p_job,p_attempt,req);
    END IF;
    -- Preserve the existing period, task reconciliation, cost and backtest
    -- calculations. The office adapter alone says nothing about Telegram.
    snapshot := office_before_report_sources(p_bot,p_owner,p_job,p_attempt,
        (req-'audience')||jsonb_build_object('fixture',demo));
    SELECT space_id INTO scope FROM report_snapshots WHERE job_id=p_job;
    IF NOT FOUND OR NOT snapshot ? 'lines' THEN
        RETURN snapshot;
    END IF;
    access := report_channel_access(p_bot,p_owner,p_job,p_attempt,src);
    IF access->'allowed'='true' THEN
        IF src->>'count' ~ '^[0-9]{1,18}$' THEN
            members := (src->>'count')::bigint;
        END IF;
        posts := report_publications(scope,src,(snapshot->>'from')::timestamptz,(snapshot->>'calculated_at')::timestamptz);
    END IF;
    SELECT count(*) INTO opened FROM ideas WHERE space_id=scope AND state='open';
    SELECT count(*)>0,COALESCE(bool_or(target LIKE 'fixture/%'),false) INTO has_tasks,board_demo
      FROM work_items WHERE space_id=scope AND service<>'calendar';
    SELECT COALESCE(jsonb_agg(line ORDER BY ord),'[]') INTO details
      FROM jsonb_array_elements_text(snapshot->'details') WITH ORDINALITY AS d(line,ord)
      WHERE NOT starts_with(line,'Публикация · ');
    audience := CASE WHEN members IS NOT NULL THEN
        CASE WHEN demo THEN 'демо · ' ELSE 'Telegram · ' END||'участников '||members
        WHEN posts IS NOT NULL THEN 'нет ответа Telegram, проверь доступ бота'
        ELSE 'нет данных' END;
    lines := snapshot->'lines';
    lines := jsonb_set(lines,'{4}',to_jsonb('Канал — '||(access->>'status')));
    lines := jsonb_set(lines,'{5}',to_jsonb('Публикации — '||COALESCE((posts->>'count')||' по данным Atlas','нет данных')));
    lines := jsonb_set(lines,'{6}',to_jsonb('Аудитория — '||audience||
        substr(lines->>6,strpos(lines->>6,E'\n'))));
    IF NOT has_tasks THEN
        lines := jsonb_set(lines,'{7}','"На досках нет задач этого проекта."');
        lines := jsonb_set(lines,'{9}','"Источник — журнал Atlas"');
    ELSIF board_demo THEN
        lines := jsonb_set(lines,'{7}',to_jsonb((lines->>7)||' · есть демо-данные'));
    END IF;
    snapshot := snapshot||jsonb_build_object('lines',lines,'details',details||COALESCE(posts->'links','[]'),
        'metrics',jsonb_build_object('members',members,'publications',posts->'count','open_ideas',opened,
            'channel_status',access->>'status','boards',has_tasks,'board_demo',board_demo,'demo',demo));
    UPDATE report_snapshots SET data=snapshot WHERE job_id=p_job AND space_id=scope;
    RETURN snapshot;
END $$;

INSERT INTO atlas_migrations(version) VALUES(82);
\endif
COMMIT;
