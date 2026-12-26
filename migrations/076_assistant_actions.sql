BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=76) AS installed \gset
\if :installed
\else

-- Fixed read/preview intents only. Buttons and model decisions share the
-- same typed command validator and ordinary permission checks.
CREATE FUNCTION owner_shortcuts() RETURNS TABLE(ordinal int,label text,intent jsonb)
LANGUAGE sql IMMUTABLE AS $$
    VALUES (1,'📈 Сигнал','{"action":"walt_signal"}'::jsonb),
           (2,'📝 Пост','{"action":"news"}'::jsonb),
           (3,'📋 План','{"action":"plan"}'::jsonb),
           (4,'📊 Отчёт','{"action":"report","period":"week"}'::jsonb)
$$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_shortcuts;
CREATE FUNCTION finish_dialog(b bigint,o bigint,jid bigint,attempt_no integer,answer jsonb,ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    choices jsonb;
BEGIN
    -- Activation was admitted under the previous profile, possibly without
    -- a memory space. Only a subsequent menu can bind the new revision.
    IF answer ? 'activate' THEN
        answer := answer-'shortcuts';
    ELSIF answer->'shortcuts'='true' THEN
        SELECT jsonb_agg(jsonb_build_object('text',label,'action','shortcut','selection',intent) ORDER BY ordinal)
          INTO choices FROM owner_shortcuts() WHERE assistant_command(intent) IS NOT NULL;
        answer := jsonb_set(answer-'shortcuts','{buttons}',answer->'buttons'||COALESCE(choices,'[]'));
    END IF;
    RETURN finish_before_shortcuts(b,o,jid,attempt_no,answer,ttl);
END $$;

ALTER FUNCTION defer_callback(bigint,bigint,bigint,integer) RENAME TO defer_before_shortcuts;
CREATE FUNCTION defer_callback(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    choice buttons;
    command text;
BEGIN
    IF NOT defer_before_shortcuts(p_bot,p_owner,p_job,p_attempt) THEN
        RETURN false;
    END IF;
    SELECT * INTO choice FROM buttons WHERE reserved_by=p_job AND action='shortcut';
    IF NOT FOUND THEN
        RETURN true;
    END IF;
    SELECT assistant_command(intent) INTO command FROM owner_shortcuts() WHERE intent=choice.selection;
    -- The fast lane already verified the callback receipt and acknowledged
    -- it. Consume this one-shot button before handing off to the normal lane.
    UPDATE updates u SET event=(u.event-'button'-'callback_id')||
        jsonb_build_object('kind','text','text',command,'shortcut',choice.selection->>'action')
      FROM jobs j JOIN jobs previous ON previous.id=choice.job_id
      JOIN updates original ON (original.bot_id,original.update_id)=(previous.bot_id,previous.update_id)
      JOIN memory_spaces m ON m.id=original.memory_id AND m.generation=original.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
        AND command IS NOT NULL AND t.current_menu=choice.job_id AND choice.expires_at>clock_timestamp()
        AND (u.memory_id,u.memory_generation,u.profile_revision)=(m.id,m.generation,original.profile_revision);
    IF NOT FOUND THEN
        UPDATE jobs SET state='cancelled',reason='stale_shortcut' WHERE id=p_job;
        RETURN false;
    END IF;
    UPDATE buttons SET used_at=now() WHERE reserved_by=p_job;
    RETURN true;
END $$;

-- Continue a model-selected, read-only SDK conversation without asking the
-- router twice or losing the first call's budget and uncertainty fence.
ALTER FUNCTION assistant_command(jsonb) RENAME TO command_before_local_tools;
CREATE FUNCTION assistant_command(d jsonb) RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE WHEN d='{"action":"local_tools"}' THEN '/local_tools' ELSE command_before_local_tools(d) END
$$;

ALTER FUNCTION assistant_decide(bigint,bigint,bigint,integer,jsonb) RENAME TO decide_before_local_tools;
CREATE FUNCTION assistant_decide(b bigint,o bigint,jid bigint,attempt_no integer,request jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    answer jsonb;
    usage jsonb := request->'usage';
    ev jsonb;
BEGIN
    IF request->'intent' IS DISTINCT FROM '{"action":"local_tools"}'::jsonb THEN
        RETURN decide_before_local_tools(b,o,jid,attempt_no,request);
    END IF;
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN profile_versions v ON (v.bot_id,v.owner_id,v.revision)=(u.bot_id,u.owner_id,u.profile_revision)
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.attempt=attempt_no
        AND j.state='running' AND j.lease_until>now() AND u.event->>'kind'='assistant'
        AND v.profile#>'{capabilities,tools}'='true' AND u.event->>'text' NOT LIKE '/%' FOR UPDATE OF j,u;
    IF NOT FOUND THEN
        RETURN '{"invalid":true}';
    END IF;
    answer := decide_before_local_tools(b,o,jid,attempt_no,request);
    IF answer#>>'{event,assistant_action}' IS DISTINCT FROM 'local_tools' THEN
        RETURN answer;
    END IF;
    ev := jsonb_set(answer->'event','{text}',src.event->'text');
    UPDATE updates SET event=ev WHERE (bot_id,update_id)=(b,src.update_id);
    INSERT INTO dialog_runs(job_id,root_id,space_id,phase,data) VALUES(jid,jid,src.memory_id,'ready',
        jsonb_build_object('query',src.event->>'text','steps','[]'::jsonb,'usage',usage,
            'tokens',(usage->>'input')::bigint+(usage->>'output')::bigint,'cost',usage->'microusd'));
    RETURN jsonb_set(answer,'{event}',ev);
END $$;

INSERT INTO atlas_migrations(version) VALUES(76);
\endif
COMMIT;
