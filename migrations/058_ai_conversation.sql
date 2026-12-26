BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=58) AS installed \gset
\if :installed
\else

-- Free text enters as a distinct event, never as input to chat_action().
-- Its original text is subject to the same erasure rules as conversation history.
CREATE FUNCTION assistant_input() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.memory_data := true;
    RETURN NEW;
END $$;
CREATE TRIGGER z_assistant_input BEFORE INSERT ON updates FOR EACH ROW
    WHEN (NEW.event->>'kind'='assistant') EXECUTE FUNCTION assistant_input();

CREATE FUNCTION assistant_context(b bigint,o bigint,jid bigint,attempt_no integer)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    src updates;
    channel jsonb := '{}';
    wallet jsonb := '{}';
    recent jsonb;
    pending text;
    routes jsonb;
    editorial jsonb;
    services jsonb;
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles c ON (c.bot_id,c.owner_id,c.revision)=(u.bot_id,u.owner_id,u.profile_revision)
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.attempt=attempt_no
        AND j.state='running' AND j.lease_until>now() AND u.event->>'kind'='assistant'
        AND u.event ? 'text' AND c.profile->>'id'=m.provider_id::text;
    IF NOT FOUND THEN
        RETURN '{}';
    END IF;
    IF to_regprocedure('channel_binding_context(bigint)') IS NOT NULL THEN
        channel := channel_binding_context(src.memory_id);
    END IF;
    IF to_regprocedure('wallet_context(bigint)') IS NOT NULL THEN
        wallet := wallet_context(src.memory_id);
    END IF;
    -- Keep private labels separate from system facts. Never serialize a provider
    -- profile, an integration endpoint, an account, a feed URL or a Telegram ID.
    SELECT jsonb_strip_nulls(jsonb_build_object('audience',left(audience,180),
        'style',left(style,180),'language',left(language,48),'target_length',target_length,
        'posts_per_week',per_week)) INTO editorial FROM editorial_profiles WHERE space_id=src.memory_id;
    routes := active_task_profiles(src);
    services := jsonb_build_object(
        'enabled_models',(SELECT count(*) FROM provider_profiles WHERE (bot_id,owner_id)=(b,o) AND enabled),
        'specialists',jsonb_build_object('posts',routes ? 'posts','lessons',routes ? 'lessons',
            'analytics',routes ? 'analytics','images',routes ? 'images','speech',routes ? 'speech'),
        'enabled_mcp_servers',(SELECT count(*) FROM mcp_endpoints WHERE (bot_id,owner_id)=(b,o) AND enabled),
        'timezone',(SELECT zone FROM schedule_settings WHERE (bot_id,owner_id)=(b,o)),
        'active_schedules',(SELECT count(*) FROM schedules WHERE (bot_id,owner_id,topic_id)=(b,o,src.topic_id)
            AND enabled AND (space_id=src.memory_id OR purpose='reminder')),
        'configured_feeds',(SELECT count(*) FROM editorial_materials
            WHERE space_id=src.memory_id AND kind='source' AND feed_kind IS NOT NULL),
        'planned_tasks',(SELECT count(*) FROM ideas WHERE space_id=src.memory_id AND state='planned'),
        'project_review',EXISTS (SELECT FROM project_initiative WHERE space_id=src.memory_id AND enabled AND reviewing));
    SELECT jsonb_agg(action ORDER BY id) INTO recent FROM (
        SELECT j.id,u.event->>'assistant_action' AS action
        FROM jobs j JOIN updates u USING(bot_id,update_id)
        WHERE u.memory_id=src.memory_id AND u.memory_generation=src.memory_generation
          AND u.event ? 'assistant_action' AND j.id<jid AND j.state='succeeded'
          AND u.received_at>now()-interval '24 hours' ORDER BY j.id DESC LIMIT 5
    ) h;
    SELECT p.selection->>'command' INTO pending FROM prompts p JOIN topics t ON p.job_id=t.current_menu
      JOIN jobs j ON j.id=p.job_id JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
      WHERE (t.bot_id,t.owner_id,t.topic_id)=(b,o,src.topic_id) AND p.expires_at>now()
        AND (u.memory_id,u.memory_generation)=(src.memory_id,src.memory_generation)
        AND p.action='learn_topic' AND p.resumed_by IS NULL;
    RETURN jsonb_build_object('channel',channel,'wallet',wallet,'services',services,
        'editorial_profile',COALESCE(editorial,'{}'),'recent_actions',COALESCE(recent,'[]'),
        'pending_topic',pending,'utc',to_char(now() AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI'));
END $$;

-- Validate the model's typed result. Never interpret a model-provided string as
-- a command, callback, approval, destination, credentials or trading authority.
CREATE FUNCTION assistant_command(d jsonb) RETURNS text LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
    op text := d->>'action';
    value text;
BEGIN
    IF jsonb_typeof(d)<>'object' OR jsonb_typeof(d->'action') IS DISTINCT FROM 'string' THEN
        RETURN NULL;
    END IF;
    IF d-'action'='{}' THEN
        RETURN CASE op
            WHEN 'channel_connect' THEN '/channel connect' WHEN 'channel_status' THEN '/channel'
            WHEN 'channel_disconnect' THEN '/channel disconnect' WHEN 'channel_approval' THEN '/channel approval'
            WHEN 'channel_draft' THEN '/channel draft' WHEN 'channel_pause' THEN '/channel pause'
            WHEN 'channel_resume' THEN '/channel resume' WHEN 'news' THEN '/post new'
            WHEN 'archive' THEN '/archive' WHEN 'sources' THEN '/editor list'
            WHEN 'walt_signal' THEN '/walt signal' WHEN 'walt_signals_on' THEN '/walt signals_on'
            WHEN 'walt_signals_off' THEN '/walt signals_off' WHEN 'walt_connect' THEN '/walt connect'
            WHEN 'walt_disconnect' THEN '/walt disconnect' WHEN 'walt_account' THEN '/walt account'
            WHEN 'walt_orders' THEN '/walt orders'
            WHEN 'walt_positions' THEN '/walt positions' WHEN 'walt_journal' THEN '/walt journal'
            WHEN 'walt_reconcile' THEN '/walt reconcile' WHEN 'walt_halt' THEN '/walt halt'
            WHEN 'status' THEN '/status' WHEN 'providers' THEN '/providers' WHEN 'integrations' THEN '/mcp'
            WHEN 'memory' THEN '/memory' WHEN 'forget_request' THEN '/forget' WHEN 'recall_draft' THEN '/recall_post'
            WHEN 'plan' THEN '/plan' WHEN 'progress' THEN '/progress' WHEN 'stats' THEN '/stats'
            WHEN 'running' THEN '/running' WHEN 'schedule' THEN '/schedule' WHEN 'ideas' THEN '/digest'
            WHEN 'project_review' THEN '/insights review' WHEN 'suggestions' THEN '/insights proposals'
            WHEN 'proactive' THEN '/insights proactive' WHEN 'silent' THEN '/insights silent'
            WHEN 'question' THEN '/insights question' WHEN 'skip_question' THEN '/insights skip'
            WHEN 'lesson_shorter' THEN '/study revise short' WHEN 'lesson_simpler' THEN '/study revise simple'
            ELSE NULL END;
    END IF;
    IF op IN ('walt_signal','walt_orders') AND d-'action'-'symbol'='{}' AND jsonb_typeof(d->'symbol')='string'
        AND d->>'symbol' ~ '^[A-Z0-9]{1,15}(-USDC)?$' THEN
        value := d->>'symbol';
        IF op='walt_orders' THEN
            RETURN '/walt orders '||value||CASE WHEN right(value,5)='-USDC' THEN '' ELSE '-USDC' END;
        END IF;
        RETURN '/walt signal '||value;
    ELSIF op='report' AND d-'action'-'period'='{}' AND d->>'period' IN ('day','week') THEN
        RETURN '/report '||(d->>'period');
    ELSIF op IN ('course','lesson','quiz') AND d-'action'-'topic'='{}' AND jsonb_typeof(d->'topic')='string' THEN
        value := btrim(d->>'topic');
        IF length(value) BETWEEN 1 AND 240 AND value !~ '[[:cntrl:]|/]|^(files|source|revise)( |$)|^\?$' THEN
            RETURN CASE op WHEN 'course' THEN '/course ' WHEN 'lesson' THEN '/study ' ELSE '/quiz ' END||value;
        END IF;
    ELSIF op IN ('preference','goal','rule','project','timezone','audience','style')
      AND d-'action'-'text'='{}' AND jsonb_typeof(d->'text')='string' THEN
        value := btrim(d->>'text');
        IF length(value) BETWEEN 1 AND 240 AND value !~ '[[:cntrl:]]' THEN
            RETURN CASE op WHEN 'preference' THEN '/prefer ' WHEN 'goal' THEN '/goal ' WHEN 'rule' THEN '/policy '
                WHEN 'project' THEN '/project ' WHEN 'timezone' THEN '/timezone '
                WHEN 'audience' THEN '/editor audience ' ELSE '/editor style ' END||value;
        END IF;
    ELSIF op='source_add' AND d-'action'-'url'='{}' AND jsonb_typeof(d->'url')='string'
        AND length(d->>'url')<=512 AND d->>'url' ~ '^https://[a-z0-9.-]+(/[a-zA-Z0-9_./~-]*)?$' THEN
        RETURN '/editor source '||(d->>'url');
    ELSIF op='source_enable' AND d-'action'-'id'-'format'-'terms'='{}' AND jsonb_typeof(d->'id')='number'
        AND d->>'id' ~ '^[1-9][0-9]{0,17}$' AND d->>'format' IN ('api','rss','search')
        AND jsonb_typeof(d->'terms')='string' AND length(btrim(d->>'terms')) BETWEEN 1 AND 300
        AND d->>'terms' !~ '[[:cntrl:]]' THEN
        RETURN '/feed '||(d->>'id')||' '||(d->>'format')||' '||btrim(d->>'terms');
    ELSIF op IN ('daily_posts','daily_report','weekly_report','schedule_post') AND d-'action'-'time'='{}' AND
          d->>'time' ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' THEN
        RETURN CASE op WHEN 'daily_posts' THEN '/channel drafts ' WHEN 'weekly_report' THEN '/reports weekly 7 '
            WHEN 'schedule_post' THEN '/post tomorrow ' ELSE '/reports daily ' END||(d->>'time');
    ELSIF op='reminder' AND d-'action'-'day'-'time'-'text'='{}' AND d->>'day' IN ('today','tomorrow','daily')
        AND d->>'time' ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' AND jsonb_typeof(d->'text')='string'
        AND length(btrim(d->>'text')) BETWEEN 1 AND 240 AND d->>'text' !~ '[[:cntrl:]]' THEN
        RETURN CASE WHEN d->>'day'='daily' THEN '/daily ' ELSE '/remind '||(d->>'day')||' ' END
            ||(d->>'time')||' '||btrim(d->>'text');
    END IF;
    RETURN NULL;
END $$;

-- A specialist model may consume the remaining budget once. A crash or
-- concurrent worker must not be able to submit this second call again.
ALTER TABLE model_usage ADD COLUMN assistant_followup boolean NOT NULL DEFAULT false;

CREATE FUNCTION assistant_decide(b bigint,o bigint,jid bigint,attempt_no integer,request jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    d jsonb := request->'intent';
    op text := d->>'action';
    charge jsonb := request->'usage';
    line text;
    ev jsonb;
    old_post bigint;
    text_reply text;
    routes_snapshot jsonb;
    invalid jsonb := '{"invalid":true}';
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles c ON (c.bot_id,c.owner_id,c.revision)=(u.bot_id,u.owner_id,u.profile_revision)
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.attempt=attempt_no
        AND j.state='running' AND j.lease_until>now() AND u.event->>'kind'='assistant'
        AND u.event ? 'text' AND c.profile->>'id'=m.provider_id::text FOR UPDATE OF j,u,m,t,c;
    IF NOT FOUND THEN
        RETURN '{"blocked":true}';
    END IF;
    IF jsonb_typeof(d) IS DISTINCT FROM 'object' OR jsonb_typeof(d->'action') IS DISTINCT FROM 'string' THEN
        RETURN invalid;
    END IF;

    ev := (src.event-'reply_to')||jsonb_build_object('kind','text','assistant_action',op);
    routes_snapshot := src.task_profiles;
    IF op='owner_name' THEN
        text_reply := btrim(d->>'name');
        IF d-'action'-'name'<>'{}' OR jsonb_typeof(d->'name') IS DISTINCT FROM 'string'
           OR length(text_reply) NOT BETWEEN 1 AND 40 OR text_reply !~ '^[A-Za-zА-Яа-яЁё]+([ -][A-Za-zА-Яа-яЁё]+)*$'
           OR strpos(src.event->>'text',text_reply)=0 THEN
            RETURN invalid;
        END IF;
        UPDATE memory_spaces SET notes=jsonb_set(notes,'{owner_name}',to_jsonb(text_reply))
          WHERE id=src.memory_id AND generation=src.memory_generation;
        text_reply := format('В этом проекте буду обращаться к тебе «%s».',text_reply);
    ELSIF op IN ('draft','answer','task') THEN
        text_reply := btrim(d->>'text');
        IF d-'action'-'text'<>'{}' OR jsonb_typeof(d->'text') IS DISTINCT FROM 'string' OR
            length(text_reply) NOT BETWEEN 1 AND 3950 THEN
            RETURN invalid;
        END IF;
        IF op='draft' THEN
            ev := ev||'{"compose":true}';
            text_reply := E'📝 Черновик для обсуждения\n\n'||text_reply;
        ELSIF op='task' THEN
            IF length(text_reply)>400 OR text_reply ~ '[[:cntrl:]]' THEN
                RETURN invalid;
            END IF;
            INSERT INTO ideas(space_id,kind,basis,reason,result,minutes,state)
                VALUES(src.memory_id,'goal','task:'||jid,'Задача',text_reply,0,'planned');
            text_reply := E'📌 Добавил задачу в план проекта\n'||text_reply;
        END IF;
    ELSE
        line := assistant_command(d);
        IF line IS NULL OR (op='source_add' AND strpos(src.event->>'text',d->>'url')=0)
            OR (op='source_enable' AND (strpos(src.event->>'text',d->>'id')=0 OR
                                     strpos(src.event->>'text',d->>'terms')=0)) THEN
            RETURN invalid;
        END IF;
        ev := ev||jsonb_build_object('text',line,'assistant_usage',charge);
        IF op='status' THEN
            -- The same status handler serves both a direct command and a model
            -- request. It accepts only diagnostics in the fast lane.
            UPDATE jobs SET fast=true WHERE id=jid;
        ELSIF op IN ('course','lesson','quiz','lesson_shorter','lesson_simpler') THEN
            IF op IN ('course','lesson','quiz') THEN
                ev := ev||'{"study_request":true}';
            END IF;
            IF NOT routes_snapshot ? 'lessons' THEN
                SELECT jsonb_set(routes_snapshot,'{lessons}',v.profile) INTO routes_snapshot FROM profile_versions v
                  WHERE (v.bot_id,v.owner_id,v.revision)=(b,o,src.profile_revision);
                ev := ev||'{"chat_lesson":true}';
            END IF;
        ELSIF op='recall_draft' THEN
            SELECT mt.job_id INTO old_post FROM memory_turns mt JOIN jobs j ON j.id=mt.job_id
              JOIN updates u USING(bot_id,update_id)
              WHERE mt.space_id=src.memory_id AND mt.expires_at>now() AND mt.job_id<jid
                AND u.memory_generation=src.memory_generation AND u.event ? 'compose'
              ORDER BY mt.job_id DESC LIMIT 1;
            IF old_post IS NOT NULL THEN
                ev := ev||jsonb_build_object('draft_job',old_post);
            END IF;
        END IF;
    END IF;

    UPDATE model_usage SET input_tokens=(charge->>'input')::bigint,output_tokens=(charge->>'output')::bigint,
        cost_microusd=(charge->>'microusd')::bigint,estimated=(charge->>'estimated')::boolean
      WHERE job_id=jid AND attempt=attempt_no AND input_tokens IS NULL;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Missing assistant receipt';
    END IF;
    UPDATE updates SET event=ev,task_profiles=routes_snapshot
      WHERE (bot_id,update_id)=(b,src.update_id) RETURNING * INTO src;
    IF text_reply IS NOT NULL THEN
        IF NOT finish_dialog(b,o,jid,attempt_no,jsonb_build_object('text',text_reply,'record_turn',true),1) THEN
            RAISE EXCEPTION 'Assistant reply expired';
        END IF;
        RETURN '{"finished":true}';
    END IF;
    RETURN jsonb_build_object('event',ev,'task_profiles',active_task_profiles(src));
END $$;

INSERT INTO atlas_migrations(version) VALUES(58);
\endif
COMMIT;
