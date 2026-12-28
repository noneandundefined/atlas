BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=84) AS installed \gset
\if :installed
\else

-- This is the action validator introduced in 058 and renamed in 063.
-- Private answers can span messages. Publication drafts and task titles
-- still have to fit their own schemas. Keep the original receipt and locks.
CREATE OR REPLACE FUNCTION decide_before_media(b bigint,o bigint,jid bigint,attempt_no integer,request jsonb)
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
            text_reply='' OR (op='draft' AND length(text_reply)>3950) THEN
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

-- The public section can span messages as well. Its length must not skip
-- validation of terms or silently drop the owner's separately computed note.
CREATE OR REPLACE FUNCTION decide_before_dialogue_posts(b bigint,o bigint,jid bigint,attempt_no integer,request jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    d jsonb := request->'intent';
    terms jsonb;
    analysis jsonb;
    result jsonb;
BEGIN
    IF request ? 'outlook' AND d->>'action'='answer' AND d-'action'-'text'='{}'
       AND jsonb_typeof(d->'text')='string' AND length(btrim(d->>'text'))>0 THEN
        SELECT outlook_terms(u.event->>'text',request->'outlook') INTO terms
          FROM jobs j JOIN updates u USING(bot_id,update_id)
          WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.attempt=attempt_no
            AND u.event->>'kind'='assistant';
    END IF;
    IF terms IS NULL THEN
        RETURN decide_before_outlook(b,o,jid,attempt_no,request-'outlook');
    END IF;

    analysis := jsonb_build_object('terms',terms,'public',d->>'text',
        'symbol',regexp_replace(terms->>'pair','[/-]?USD[CT]$','')||'-USDC');
    result := decide_before_outlook(b,o,jid,attempt_no,
        jsonb_set(request-'outlook','{intent}','{"action":"walt_positions"}'));
    IF result#>>'{event,assistant_action}' IS DISTINCT FROM 'walt_positions' THEN
        RETURN result;
    END IF;
    UPDATE updates u SET event=u.event||jsonb_build_object('market_outlook',analysis)
      FROM jobs j WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o
        AND (j.bot_id,j.update_id)=(u.bot_id,u.update_id);
    RETURN result;
END $$;

-- Filter the entire answer for sensitive content. Keep the shorter limit
-- for incoming quotes and publication fields, not for outgoing chat text.
CREATE OR REPLACE FUNCTION decide_before_examples(b bigint,o bigint,jid bigint,attempt_no integer,request jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    op text := request#>>'{intent,action}';
    prompt text := request#>>'{intent,prompt}';
    line text;
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.attempt=attempt_no
        AND u.event->>'kind'='assistant' AND u.event ? 'reply_to';
    IF FOUND THEN
        IF assistant_reply_context(src,jid) IS NULL THEN
            RETURN '{"blocked":true}';
        END IF;
        line := owner_lower(src.event->>'text');
        IF NOT COALESCE(
            (op='answer' AND reply_source_safe(request#>>'{intent,text}')) OR
            (op='draft' AND reply_text_allowed(request#>>'{intent,text}')) OR
            (op='photo_post' AND line ~ '(пост|канал|публикаци)' AND line ~ '(фото|фотк|обложк|картинк|иллюстраци)'
                AND reply_text_allowed(request#>>'{intent,text}')
                AND reply_text_allowed(prompt) AND prompt !~* '(https?://|www\.|@)') OR
            (op='schedule_post' AND line ~ 'завтра' AND strpos(line,request#>>'{intent,time}')>0) OR
            (op='redraw' AND line ~ '(измен|обнов|замен|перерис|сделай фон)'
                AND reply_text_allowed(prompt) AND prompt !~* '(https?://|www\.|@)'),false) THEN
            RETURN '{"invalid":true}';
        END IF;
    END IF;
    RETURN decide_before_replies(b,o,jid,attempt_no,request);
END $$;

INSERT INTO atlas_migrations(version) VALUES(84);
\endif
COMMIT;
