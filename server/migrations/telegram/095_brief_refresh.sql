BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=95) AS installed \gset
\if :installed
\else

-- This one-shot private button carries no trade arguments.
ALTER FUNCTION assistant_decide(bigint,bigint,bigint,integer,jsonb) RENAME TO decide_before_brief_refresh;
CREATE FUNCTION assistant_decide(b bigint,o bigint,jid bigint,attempt_no integer,request jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    result jsonb;
BEGIN
    IF request->'brief_refresh' IS DISTINCT FROM 'true'::jsonb OR request#>>'{intent,action}' IS DISTINCT FROM 'answer' THEN
        RETURN decide_before_brief_refresh(b,o,jid,attempt_no,request-'brief_refresh');
    END IF;
    UPDATE updates u SET event=u.event||'{"brief_refresh":true}'
      FROM jobs j WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no)
        AND (u.bot_id,u.update_id)=(j.bot_id,j.update_id) AND j.state='running' AND j.lease_until>now()
        AND u.event->>'kind'='assistant' AND NOT u.event ? 'reply_to'
        AND investment_brief_topic(u.event->>'text')->>'kind' IN ('spot','index','news');
    result := decide_before_brief_refresh(b,o,jid,attempt_no,request-'brief_refresh');
    IF result->'finished' IS DISTINCT FROM 'true'::jsonb THEN
        UPDATE updates u SET event=u.event-'brief_refresh'
          FROM jobs j WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no)
            AND (u.bot_id,u.update_id)=(j.bot_id,j.update_id) AND j.state='running' AND j.lease_until>now();
    END IF;
    RETURN result;
END $$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_brief_refresh;
CREATE FUNCTION finish_dialog(b bigint,o bigint,jid bigint,attempt_no integer,answer jsonb,ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    plan jsonb;
BEGIN
    IF answer->'record_turn'='true' THEN
        SELECT investment_brief_topic(u.event->>'text') INTO plan
          FROM jobs j JOIN updates u USING(bot_id,update_id)
          WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no) AND j.state='running'
            AND u.event->>'assistant_action'='answer' AND u.event->'brief_refresh'='true' AND NOT u.event ? 'reply_to';
        IF plan->>'kind' IN ('spot','index','news') THEN
            answer := answer||jsonb_build_object('buttons',COALESCE(answer->'buttons','[]')||jsonb_build_array(
                jsonb_build_object('text','🔄 Обновить бриф','action','brief_refresh','selection','{}'::jsonb)));
            ttl := greatest(ttl,900);
        END IF;
    END IF;
    RETURN finish_before_brief_refresh(b,o,jid,attempt_no,answer,ttl);
END $$;

ALTER FUNCTION defer_callback(bigint,bigint,bigint,integer) RENAME TO defer_before_brief_refresh;
CREATE FUNCTION defer_callback(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    selected buttons;
BEGIN
    IF NOT defer_before_brief_refresh(p_bot,p_owner,p_job,p_attempt) THEN
        RETURN false;
    END IF;
    SELECT * INTO selected FROM buttons WHERE reserved_by=p_job AND action='brief_refresh';
    IF NOT FOUND THEN
        RETURN true;
    END IF;

    UPDATE updates u SET event=(u.event-'button'-'callback_id'-'message_id')||
        jsonb_build_object('kind','assistant','text',original.event->>'text','shortcut','brief_refresh')
      FROM jobs j JOIN jobs previous ON previous.id=selected.job_id
      JOIN updates original ON (original.bot_id,original.update_id)=(previous.bot_id,previous.update_id)
      JOIN memory_spaces m ON m.id=original.memory_id AND m.generation=original.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON (p.bot_id,p.owner_id,p.revision)=(original.bot_id,original.owner_id,original.profile_revision)
                            AND p.profile->>'id'=m.provider_id::text
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner
        AND (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
        AND (u.bot_id,u.owner_id,u.topic_id)=(m.bot_id,m.owner_id,m.topic_id)
        AND (u.memory_id,u.memory_generation,u.profile_revision)=(m.id,m.generation,p.revision)
        AND t.current_menu=selected.job_id AND selected.used_at IS NULL AND selected.expires_at>clock_timestamp()
        AND previous.state='succeeded' AND original.event->>'assistant_action'='answer'
        AND original.event->'brief_refresh'='true'
        AND investment_brief_topic(original.event->>'text')->>'kind' IN ('spot','index','news');
    IF NOT FOUND THEN
        UPDATE jobs SET state='cancelled',reason='stale_brief_refresh' WHERE id=p_job;
        RETURN false;
    END IF;
    UPDATE buttons SET used_at=now() WHERE reserved_by=p_job AND action='brief_refresh';
    RETURN true;
END $$;

INSERT INTO atlas_migrations(version) VALUES(95);
\endif
COMMIT;
