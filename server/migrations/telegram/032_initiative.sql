BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=32) AS installed \gset
\if :installed
\else

-- One opt-in per topic, project and provider. No fixed wall-clock schedule.
CREATE TABLE project_initiative (
    space_id bigint PRIMARY KEY REFERENCES memory_spaces ON DELETE CASCADE,
    enabled boolean NOT NULL DEFAULT true,
    enabled_at timestamptz NOT NULL DEFAULT now(),
    pending bigint REFERENCES jobs,
    asked_at timestamptz,
    question bigint REFERENCES jobs,
    subject text CHECK (subject IN ('goal','measure')),
    measure text,
    CHECK ((question IS NULL)=(subject IS NULL))
);

CREATE TABLE unreported_failures (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    space_id bigint NOT NULL REFERENCES project_initiative ON DELETE CASCADE
);

CREATE FUNCTION track_project_failure() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO unreported_failures(job_id,space_id)
      SELECT NEW.id,u.memory_id FROM updates u JOIN project_initiative p ON p.space_id=u.memory_id
        WHERE (u.bot_id,u.update_id)=(NEW.bot_id,NEW.update_id)
          AND p.enabled AND u.received_at>=p.enabled_at AND NOT u.event ? 'initiative_event'
          AND NOT EXISTS (SELECT FROM outbox WHERE job_id=NEW.id AND kind IN
              ('local.sendMessage','local.sendPhoto','local.sendDocument'))
      ON CONFLICT DO NOTHING;
    RETURN NEW;
END $$;
CREATE TRIGGER project_job_failed AFTER UPDATE OF state ON jobs FOR EACH ROW
    WHEN (NEW.state='failed' AND OLD.state<>'failed') EXECUTE FUNCTION track_project_failure();

CREATE FUNCTION reset_project_initiative() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.generation<>OLD.generation THEN
        DELETE FROM project_initiative WHERE space_id=NEW.id;
    ELSIF NEW.notes->>'goal' IS DISTINCT FROM OLD.notes->>'goal' THEN
        UPDATE project_initiative SET question=NULL,subject=NULL,measure=NULL WHERE space_id=NEW.id;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER reset_initiative AFTER UPDATE OF notes,generation ON memory_spaces
    FOR EACH ROW EXECUTE FUNCTION reset_project_initiative();

ALTER FUNCTION chat_action(text) RENAME TO chat_before_initiative;
CREATE FUNCTION chat_action(input text) RETURNS text LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
    line text := translate(btrim(input,' .!?'),'АБВГДЕЁЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯё',
                                               'абвгдеежзийклмнопрстуфхцчшщъыьэюяе');
BEGIN
    IF line IN ('пиши сам','пиши первым','пиши по делу','пиши без расписания','давай без расписания',
                'присылай идеи и вопросы сразу','пиши сам, когда есть идеи или вопросы','пиши сразу',
                'пиши как только появятся идеи или вопросы','пиши сам без расписания','пиши по событиям',
                'пиши сразу, когда есть идеи или вопросы','пиши, когда есть идеи или вопросы') THEN
        RETURN '/insights proactive';
    ELSIF line IN ('не пиши первым','не пиши сам','отключи инициативу','поставь инициативу на паузу') THEN
        RETURN '/insights silent';
    ELSIF line IN ('какой вопрос ты задал','какой у тебя вопрос','какие у тебя вопросы','о чем ты хотел спросить') THEN
        RETURN '/insights question';
    ELSIF line IN ('пропусти вопрос','не спрашивай об этом') THEN
        RETURN '/insights skip';
    ELSIF line ~ '^мой ответ( [—-]|:) .+' THEN
        RETURN '/insights answer '||regexp_replace(btrim(input),'^[^ ]+ [^ :]+( [—-]|:) ','');
    END IF;
    RETURN chat_before_initiative(input);
END $$;

-- Reply metadata is just a number. Only an actual delivery receipt for a
-- question in this owner's topic can turn a Telegram reply into an answer.
ALTER FUNCTION enqueue(bigint,bigint,jsonb,integer) RENAME TO enqueue_before_initiative;
CREATE FUNCTION enqueue(p_bot bigint,p_owner bigint,p_event jsonb,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    question_job bigint;
BEGIN
    IF p_event->>'kind'='text' AND p_event ? 'reply_to' AND NOT p_event ? 'prompt_id'
        AND p_event->>'text' NOT LIKE '/%' THEN
        SELECT j.id INTO question_job FROM jobs j JOIN updates u USING(bot_id,update_id)
          JOIN external_operations e ON e.job_id=j.id
          WHERE j.bot_id=p_bot AND u.owner_id=p_owner
            AND e.operation='local.sendMessage' AND e.state IN ('sent','simulated')
            AND e.external_id=p_event->>'reply_to' AND u.event->>'initiative_event' IN ('goal','measure');
        IF FOUND THEN
            p_event := p_event||jsonb_build_object('text','/insights answer '||(p_event->>'text'),
                                                    'question_job',question_job);
        END IF;
    END IF;
    RETURN enqueue_before_initiative(p_bot,p_owner,p_event,p_limit);
END $$;

CREATE FUNCTION initiative_question(m memory_spaces,subject text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE subject
        WHEN 'goal' THEN format('Что сейчас важнее всего в проекте «%s»? Сохраню ответ как цель проекта.',m.project)
        WHEN 'measure' THEN format('Какой конкретный результат покажет, что цель «%s» достигнута?',m.notes->>'goal')
    END||E'\n\nОтветь на это сообщение или напиши «Мой ответ — …». Можно сказать «Пропусти вопрос».'
$$;

ALTER FUNCTION initiative_reply(updates,text,jsonb,timestamptz) RENAME TO initiative_before_events;
CREATE FUNCTION initiative_reply(p_source updates,p_action text,p_selection jsonb,p_clock timestamptz)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    line text := p_source.event->>'text';
    cfg project_initiative;
    m memory_spaces;
    answer text;
    value text;
BEGIN
    IF line IS NULL OR line !~ '^/insights (proactive|silent|question|skip|answer )' THEN
        RETURN initiative_before_events(p_source,p_action,p_selection,p_clock);
    END IF;
    SELECT s.* INTO m FROM memory_spaces s JOIN topics t USING(bot_id,owner_id,topic_id,project)
        JOIN chat_profiles c USING(bot_id,owner_id)
      WHERE s.id=p_source.memory_id AND s.generation=p_source.memory_generation
        AND s.provider_id::text=c.profile->>'id';
    IF NOT FOUND THEN
        RETURN jsonb_build_object('text','Проект изменился. Вернись в исходную тему.');
    END IF;
    IF line IN ('/insights proactive','/insights silent') THEN
        UPDATE schedules SET enabled=false WHERE space_id=m.id AND purpose='digest' AND enabled;
        IF line='/insights silent' THEN
            UPDATE project_initiative SET enabled=false,pending=NULL,question=NULL,subject=NULL WHERE space_id=m.id;
            DELETE FROM unreported_failures WHERE space_id=m.id;
            WITH cancelled AS (
                UPDATE outbox o SET delivery_after=NULL FROM jobs j JOIN updates u USING(bot_id,update_id)
                  WHERE o.job_id=j.id AND u.memory_id=m.id AND u.event ? 'initiative_event'
                    AND o.kind='local.sendMessage' AND o.delivery_after IS NOT NULL RETURNING o.job_id
            )
            UPDATE external_operations e SET state='cancelled' FROM cancelled
              WHERE e.job_id=cancelled.job_id AND e.operation='local.sendMessage' AND e.state='pending';
            answer := 'Больше не буду присылать идеи и вопросы первым в этом проекте. Заданные напоминания и результаты действий сохранятся.';
        ELSE
            INSERT INTO project_initiative(space_id) VALUES(m.id) ON CONFLICT (space_id)
              DO UPDATE SET enabled=true,enabled_at=now() WHERE NOT project_initiative.enabled;
            answer := 'Буду писать по делу, без расписания. Пришлю новые идеи и сообщу о сбоях. Если не хватает решения, задам вопрос. Чтобы выключить, напиши «Не пиши первым».';
        END IF;
        RETURN jsonb_build_object('text',answer);
    END IF;

    SELECT * INTO cfg FROM project_initiative WHERE space_id=m.id FOR UPDATE;
    IF cfg.question IS NULL OR (p_source.event ? 'question_job' AND cfg.question<>(p_source.event->>'question_job')::bigint) THEN
        answer := CASE WHEN cfg.measure<>'' AND line='/insights question'
            THEN 'Результат, к которому стремимся — '||cfg.measure ELSE 'Сейчас нет открытого вопроса для этого ответа.' END;
    ELSIF line='/insights question' THEN
        answer := initiative_question(m,cfg.subject);
    ELSIF line='/insights skip' THEN
        UPDATE project_initiative SET question=NULL,subject=NULL,measure='' WHERE space_id=m.id;
        answer := 'Вопрос пропущен. Больше не буду его повторять.';
    ELSE
        value := btrim(substr(line,length('/insights answer ')+1));
        IF octet_length(value) NOT BETWEEN 1 AND 300 OR value ~ '[[:cntrl:]]' THEN
            RETURN jsonb_build_object('text','Ответь одной короткой строкой без переносов.');
        END IF;
        IF cfg.subject='goal' THEN
            UPDATE memory_spaces SET notes=jsonb_set(notes,'{goal}',to_jsonb(value)) WHERE id=m.id;
            answer := 'Запомнил цель проекта. Буду учитывать её в предложениях.';
        ELSE
            UPDATE project_initiative SET question=NULL,subject=NULL,measure=value WHERE space_id=m.id;
            answer := 'Сохранил критерий готовности. Он виден в сводке проекта.';
        END IF;
    END IF;
    RETURN jsonb_build_object('text',answer);
END $$;

ALTER FUNCTION project_progress(bigint) RENAME TO progress_before_events;
CREATE FUNCTION project_progress(scope_id bigint) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT concat_ws(E'\n',progress_before_events(scope_id),
        (SELECT 'Критерий готовности — '||NULLIF(measure,'') FROM project_initiative WHERE space_id=scope_id))
$$;

-- Reuse the insight consent boundary. A change of counters creates at most
-- one suggestion per basis until the owner clears project insights.
CREATE FUNCTION observe_project_signals() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT FROM project_initiative WHERE space_id=NEW.space_id AND enabled) THEN
        IF NEW.tool_calls>=3 AND OLD.tool_calls<3 THEN
            PERFORM record_idea(NEW.space_id,'usage','Инструменты использовались три раза или чаще',
                'Выбрать повторяющееся действие и проверить его через /automate.',15);
        END IF;
        IF NEW.failures>OLD.failures THEN
            PERFORM record_idea(NEW.space_id,'failure','Были ошибки при выполнении заданий',
                'Разобрать причины отказов и составить список проверок перед повтором.',20);
        END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER project_signals AFTER UPDATE OF tool_calls,failures ON insight_settings
    FOR EACH ROW EXECUTE FUNCTION observe_project_signals();

-- This query runs on the scheduler's normal event pass, even if the owner
-- has no calendar or timezone. There is no "nothing new" notification.
CREATE FUNCTION dispatch_initiative(m memory_spaces,p_clock timestamptz,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    cfg project_initiative;
    goal text := m.notes->>'goal';
    idea_id bigint;
    failed bigint;
    incoming bigint;
    event_type text;
    payload jsonb;
BEGIN
    SELECT * INTO cfg FROM project_initiative WHERE space_id=m.id AND enabled FOR UPDATE SKIP LOCKED;
    IF NOT FOUND OR EXISTS (SELECT FROM jobs WHERE id=cfg.pending AND state NOT IN ('cancelled','failed','succeeded')) THEN
        RETURN false;
    END IF;
    SELECT job_id INTO failed FROM unreported_failures WHERE space_id=m.id ORDER BY job_id LIMIT 1;
    IF failed IS NOT NULL THEN
        event_type := 'failure';
    ELSE
        IF goal IS NOT NULL AND NOT EXISTS (SELECT FROM ideas WHERE space_id=m.id AND kind='goal'
                AND basis=lower(regexp_replace(btrim(goal),'\s+',' ','g'))) THEN
            PERFORM record_idea(m.id,'goal',goal,'Разбить цель на три шага и назначить срок первого шага.',15);
        END IF;
        SELECT id INTO idea_id FROM ideas WHERE space_id=m.id AND available_at<=p_clock
            AND ((state='open' AND shown_at IS NULL) OR (state='later' AND available_at>shown_at))
            AND (kind<>'goal' OR reason=goal) ORDER BY id LIMIT 1;
        IF idea_id IS NOT NULL THEN
            event_type := 'idea';
        ELSIF cfg.question IS NULL AND cfg.measure IS NULL AND
                (cfg.asked_at IS NULL OR cfg.asked_at+interval '6 hours'<=p_clock) THEN
            event_type := CASE WHEN goal IS NULL THEN 'goal' ELSE 'measure' END;
        ELSE
            RETURN false;
        END IF;
    END IF;

    incoming := -nextval('scheduled_update_ids');
    payload := jsonb_build_object('kind','digest','topic_id',m.topic_id,'update_id',incoming,'space',m.id,
        'initiative_event',event_type,'idea',idea_id,'failure',failed,'observed',p_clock);
    IF NOT enqueue(m.bot_id,m.owner_id,payload,p_limit) THEN
        RETURN false;
    END IF;
    UPDATE project_initiative SET pending=(SELECT id FROM jobs WHERE bot_id=m.bot_id AND update_id=incoming)
        WHERE space_id=m.id;
    RETURN true;
END $$;

ALTER FUNCTION schedule_tick(bigint,bigint,timestamptz,integer) RENAME TO tick_before_initiative;
CREATE FUNCTION schedule_tick(p_bot bigint,p_owner bigint,p_clock timestamptz,p_limit integer)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
    total integer := tick_before_initiative(p_bot,p_owner,p_clock,p_limit);
    m memory_spaces;
    settings schedule_settings;
BEGIN
    SELECT * INTO settings FROM schedule_settings WHERE bot_id=p_bot AND owner_id=p_owner;
    IF FOUND AND quiet_end(settings,p_clock)>p_clock THEN
        RETURN total;
    END IF;
    FOR m IN SELECT s.* FROM memory_spaces s JOIN project_initiative cfg ON cfg.space_id=s.id
          JOIN topics t USING(bot_id,owner_id,topic_id,project) JOIN chat_profiles c USING(bot_id,owner_id)
        WHERE cfg.enabled AND s.bot_id=p_bot AND s.owner_id=p_owner AND s.provider_id::text=c.profile->>'id'
        ORDER BY s.id FOR UPDATE OF s SKIP LOCKED LOOP
        BEGIN
            IF dispatch_initiative(m,p_clock,p_limit) THEN
                total := total+1;
            END IF;
        EXCEPTION WHEN raise_exception THEN
            IF SQLERRM='queue_full' THEN
                EXIT;
            END IF;
            RAISE;
        END;
    END LOOP;
    RETURN total;
END $$;

-- The outbox and the decision to mark an idea as shown are committed together.
-- A stale queued question is cancelled silently after a switch or revocation.
ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_events;
CREATE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,p_reply jsonb,p_ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    m memory_spaces;
    cfg project_initiative;
    item ideas;
    category text;
    observed timestamptz;
    answer jsonb;
    button_list jsonb;
    current_id bigint;
BEGIN
    IF NOT p_reply ? 'initiative' THEN
        RETURN finish_before_events(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
    END IF;
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
        WHERE j.id=p_job AND j.bot_id=p_bot AND j.attempt=p_attempt AND u.owner_id=p_owner
          AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j;
    IF NOT FOUND THEN
        RETURN false;
    END IF;
    category := src.event->>'initiative_event';
    IF category IS NULL THEN
        RETURN finish_before_events(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
    END IF;
    observed := (src.event->>'observed')::timestamptz;
    SELECT s.* INTO m FROM memory_spaces s JOIN topics t USING(bot_id,owner_id,topic_id,project)
        JOIN chat_profiles c USING(bot_id,owner_id)
      WHERE s.id=src.memory_id AND s.generation=src.memory_generation AND s.id=(src.event->>'space')::bigint
        AND s.provider_id::text=c.profile->>'id' AND (s.bot_id,s.owner_id,s.topic_id)=(p_bot,p_owner,src.topic_id)
      FOR UPDATE OF s,t;
    SELECT * INTO cfg FROM project_initiative WHERE space_id=m.id AND enabled AND pending=p_job FOR UPDATE;
    IF FOUND THEN
        IF category IN ('goal','measure') AND cfg.question IS NULL AND cfg.measure IS NULL
          AND (category='goal')=(m.notes->>'goal' IS NULL) THEN
            answer := jsonb_build_object('text',initiative_question(m,category));
            UPDATE project_initiative SET question=p_job,subject=category,asked_at=observed WHERE space_id=m.id;
        ELSIF category='failure' THEN
            DELETE FROM unreported_failures WHERE space_id=m.id AND job_id=(src.event->>'failure')::bigint;
            IF FOUND THEN
                answer := jsonb_build_object('text',format('⚠️ Задание #%s в проекте «%s» завершилось с ошибкой. Проверь состояние перед повтором.',
                    src.event->>'failure',m.project));
            END IF;
        ELSIF category='idea' THEN
            UPDATE ideas SET shown_at=observed,state='open'
              WHERE space_id=m.id AND id=(src.event->>'idea')::bigint AND available_at<=observed
                AND ((state='open' AND shown_at IS NULL) OR (state='later' AND available_at>shown_at))
                AND (kind<>'goal' OR reason=m.notes->>'goal') RETURNING * INTO item;
            IF FOUND THEN
                answer := jsonb_build_object('text',format(E'💡 Идея для проекта «%s»\n\n%s\n\nОснование — %s\nОценка — около %s мин.',
                    m.project,item.result,item.reason,item.minutes));
                IF item.kind='goal' AND cfg.measure IS NULL THEN
                    UPDATE project_initiative SET asked_at=observed WHERE space_id=m.id;
                END IF;
                SELECT current_menu INTO current_id FROM topics WHERE (bot_id,owner_id,topic_id)=(p_bot,p_owner,src.topic_id);
                -- Do not invalidate an outstanding approval or input wizard.
                IF NOT EXISTS (SELECT FROM buttons WHERE job_id=current_id AND used_at IS NULL AND expires_at>now()
                         AND action NOT IN ('chat','providers','market'))
                    AND NOT EXISTS (SELECT FROM prompts WHERE job_id=current_id AND expires_at>now()) THEN
                    SELECT jsonb_agg(jsonb_build_object('text',label,'action',action,
                           'selection',jsonb_build_object('idea',item.id)) ORDER BY n) INTO button_list
                      FROM (VALUES (1,'В план','idea_plan'),(2,'Обсудить','idea_discuss'),
                            (3,'Отложить','idea_later'),(4,'Отклонить','idea_reject')) AS menu(n,label,action);
                    answer := answer||jsonb_build_object('buttons',button_list);
                END IF;
            END IF;
        END IF;
        UPDATE project_initiative SET pending=NULL WHERE space_id=m.id;
    END IF;

    IF answer IS NULL THEN
        UPDATE jobs SET state='cancelled',reason='initiative_superseded',lease_until=NULL WHERE id=p_job;
        RETURN true;
    END IF;
    UPDATE updates SET memory_data=true,insight_data=category='idea' WHERE bot_id=p_bot AND update_id=src.update_id;
    IF NOT finish_before_events(p_bot,p_owner,p_job,p_attempt,answer,p_ttl) THEN
        RAISE EXCEPTION 'initiative_delivery_expired';
    END IF;
    RETURN true;
END $$;

INSERT INTO atlas_migrations(version) VALUES (32);
\endif
COMMIT;
