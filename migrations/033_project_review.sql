BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=33) AS installed \gset
\if :installed
\else

-- Existing notification consent does not authorize new background model calls.
ALTER TABLE project_initiative
    DROP CONSTRAINT project_initiative_subject_check,
    ADD CHECK (subject IN ('goal','measure','review')),
    ADD COLUMN reviewing boolean NOT NULL DEFAULT false,
    ADD COLUMN revision bigint NOT NULL DEFAULT 0,
    ADD COLUMN reviewed bigint NOT NULL DEFAULT 0,
    ADD COLUMN seen jsonb NOT NULL DEFAULT '{}',
    ADD COLUMN review_error boolean NOT NULL DEFAULT false;

ALTER TABLE ideas DROP CONSTRAINT ideas_kind_check,
    ADD CHECK (kind IN ('goal','feedback','experiment','failure','usage','spec','review'));

CREATE TABLE review_history (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    space_id bigint NOT NULL REFERENCES project_initiative ON DELETE CASCADE,
    evidence text NOT NULL,
    kind text NOT NULL CHECK (kind IN ('task','question')),
    body text NOT NULL,
    idea_id bigint REFERENCES ideas ON DELETE CASCADE,
    answer text,
    CHECK ((kind='task')=(idea_id IS NOT NULL))
);
CREATE INDEX recent_reviews ON review_history(space_id,job_id DESC);
CREATE INDEX review_by_idea ON review_history(idea_id) WHERE idea_id IS NOT NULL;

-- Re-reading the board updates checked_at even when nothing has changed.
-- Order the window by actual stage changes, not by reads.
ALTER TABLE work_items ADD COLUMN stage_changed_at timestamptz;
CREATE INDEX review_work ON work_items(space_id,stage_changed_at DESC NULLS LAST,job_id DESC)
    WHERE service<>'calendar';
CREATE FUNCTION note_stage_change() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP='INSERT' OR OLD.stage IS DISTINCT FROM NEW.stage THEN
        NEW.stage_changed_at := now();
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER note_stage_change BEFORE INSERT OR UPDATE OF stage ON work_items
    FOR EACH ROW EXECUTE FUNCTION note_stage_change();

-- A button replaces the lesson view's job_id on every page change.
-- Keep the lesson identity stable across navigation, tests and exports.
ALTER TABLE lesson_views ADD COLUMN review_origin bigint REFERENCES jobs;
UPDATE lesson_views SET review_origin=job_id;
ALTER TABLE lesson_views ALTER COLUMN review_origin SET NOT NULL;
CREATE FUNCTION remember_lesson_origin() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.review_origin := NEW.job_id;
    IF TG_OP='UPDATE' AND EXISTS (SELECT FROM jobs j JOIN updates u USING(bot_id,update_id)
        WHERE j.id=NEW.job_id AND u.event->>'kind'='callback') THEN
        NEW.review_origin := OLD.review_origin;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER remember_lesson_origin BEFORE INSERT OR UPDATE OF job_id ON lesson_views
    FOR EACH ROW EXECUTE FUNCTION remember_lesson_origin();

ALTER FUNCTION provider_jobs(bigint,bigint,uuid) RENAME TO provider_jobs_before_reviews;
CREATE FUNCTION provider_jobs(p_bot bigint,p_owner bigint,p_id uuid)
RETURNS SETOF bigint LANGUAGE sql STABLE AS $$
    SELECT * FROM provider_jobs_before_reviews(p_bot,p_owner,p_id)
    UNION ALL
    SELECT j.id FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id
      WHERE j.bot_id=p_bot AND u.owner_id=p_owner AND m.provider_id=p_id
        AND j.state IN ('queued','running','retry_wait','waiting_approval')
        AND u.event->>'initiative_event'='review'
    ORDER BY 1
$$;

-- A burst of changes advances one cursor. No scans of project content on idle ticks.
CREATE FUNCTION mark_project_change() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE project_initiative SET revision=revision+1
        WHERE space_id=NEW.space_id AND reviewing AND enabled;
    RETURN NEW;
END $$;
CREATE TRIGGER review_board AFTER INSERT ON work_items
    FOR EACH ROW WHEN (NEW.service<>'calendar') EXECUTE FUNCTION mark_project_change();
CREATE TRIGGER review_stage AFTER UPDATE OF stage ON work_items
    FOR EACH ROW WHEN (NEW.service<>'calendar' AND OLD.stage IS DISTINCT FROM NEW.stage)
    EXECUTE FUNCTION mark_project_change();
CREATE TRIGGER review_post AFTER INSERT OR UPDATE OF state ON post_versions
    FOR EACH ROW EXECUTE FUNCTION mark_project_change();
CREATE TRIGGER review_lesson AFTER INSERT ON lesson_views
    FOR EACH ROW EXECUTE FUNCTION mark_project_change();
CREATE TRIGGER review_new_lesson AFTER UPDATE OF job_id ON lesson_views
    FOR EACH ROW WHEN (OLD.review_origin<>NEW.review_origin) EXECUTE FUNCTION mark_project_change();
CREATE TRIGGER review_observation AFTER INSERT ON ideas
    FOR EACH ROW WHEN (NEW.kind IN ('feedback','experiment','spec')) EXECUTE FUNCTION mark_project_change();
CREATE TRIGGER review_plan AFTER UPDATE OF state ON ideas
    FOR EACH ROW WHEN (NEW.kind<>'review' AND NEW.state='planned' AND OLD.state<>'planned')
    EXECUTE FUNCTION mark_project_change();
CREATE TRIGGER review_signals AFTER UPDATE OF tool_calls,failures ON insight_settings
    FOR EACH ROW WHEN (NEW.failures>OLD.failures OR NEW.tool_calls/3>OLD.tool_calls/3)
    EXECUTE FUNCTION mark_project_change();
CREATE TRIGGER review_measure AFTER UPDATE OF measure ON project_initiative
    FOR EACH ROW WHEN (NEW.measure IS DISTINCT FROM OLD.measure) EXECUTE FUNCTION mark_project_change();

CREATE FUNCTION change_review_goal() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    -- The answer to a previous goal must not become evidence for the next one.
    UPDATE review_history SET answer='' WHERE space_id=NEW.id AND kind='question';
    UPDATE project_initiative SET revision=revision+1 WHERE space_id=NEW.id AND reviewing;
    RETURN NEW;
END $$;
CREATE TRIGGER review_goal AFTER UPDATE OF notes ON memory_spaces FOR EACH ROW
    WHEN (OLD.notes->>'goal' IS DISTINCT FROM NEW.notes->>'goal') EXECUTE FUNCTION change_review_goal();

CREATE OR REPLACE FUNCTION count_failed_job() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE insight_settings i SET failures=failures+1 FROM updates u JOIN memory_spaces m
        ON m.id=u.memory_id AND m.generation=u.memory_generation
        WHERE (u.bot_id,u.update_id)=(NEW.bot_id,NEW.update_id) AND i.space_id=m.id
          AND i.since<=u.received_at AND NOT u.event ? 'initiative_event';
    RETURN NEW;
END $$;

-- Only owner-designated fields. No chat, connection data, file contents, board links,
-- publication bodies, trading details or model-generated tool requests.
CREATE FUNCTION review_text(value text) RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE WHEN value !~* '(://|www\.|[[:cntrl:]]|bearer[ ]|sk-[a-z0-9_-]{8}|[a-z0-9_-]{40}|[0-9]{6,}:[a-z0-9_-]{10}|(api[ _-]?key|token|password|secret)[ :=])'
        THEN NULLIF(left(btrim(value),200),'') END
$$;

CREATE FUNCTION review_facts(m memory_spaces,cfg project_initiative)
RETURNS TABLE(id text,label text) LANGUAGE sql STABLE AS $$
    SELECT 'goal',review_text(m.notes->>'goal')
    UNION ALL SELECT 'measure',review_text(cfg.measure)
    UNION ALL
    (SELECT 'answer:'||h.job_id,review_text(h.answer) FROM review_history h
        WHERE h.space_id=m.id AND h.answer<>'' ORDER BY h.job_id DESC LIMIT 3)
    UNION ALL
    (SELECT i.kind||':'||i.id,review_text(i.reason)
       FROM ideas i JOIN insight_settings s USING(space_id)
       WHERE i.space_id=m.id AND i.kind IN ('feedback','experiment') AND i.state<>'rejected'
       ORDER BY i.id DESC LIMIT 5)
    UNION ALL
    (SELECT 'work:'||w.job_id,review_text(w.fields[2])||' · '||stage_label(w.stage)
       FROM work_items w WHERE w.space_id=m.id AND w.service<>'calendar'
         AND NOT EXISTS (SELECT FROM office_settings o WHERE (o.bot_id,o.owner_id)=(m.bot_id,m.owner_id)
             AND w.service=ANY(o.disabled))
       ORDER BY w.stage_changed_at DESC NULLS LAST,w.job_id DESC LIMIT 5)
    UNION ALL
    (SELECT 'post:'||v.id,review_text(v.topic)||' · '||
           CASE v.state WHEN 'draft' THEN 'черновик' WHEN 'approved' THEN 'одобрено'
              WHEN 'sent' THEN CASE WHEN live_channel THEN 'отправлено' ELSE 'демо' END
              WHEN 'rejected' THEN 'отклонено' WHEN 'blocked' THEN 'заблокировано'
              WHEN 'unknown' THEN 'нужна сверка' ELSE 'отменено' END
       FROM post_versions v WHERE v.space_id=m.id AND v.state<>'replaced'
       ORDER BY v.id DESC LIMIT 3)
    UNION ALL
    SELECT 'lesson:'||l.review_origin,'Урок · карточек '||review_text(l.content->>'limit')
      FROM lesson_views l WHERE l.space_id=m.id AND l.expires_at>now()
    UNION ALL
    (SELECT 'plan:'||i.id,review_text(i.result) FROM ideas i
       WHERE i.space_id=m.id AND i.state='planned' AND i.kind<>'review' ORDER BY i.id DESC LIMIT 4)
    UNION ALL
    SELECT 'failures',format('Ошибки с начала наблюдений — %s',s.failures)
      FROM insight_settings s WHERE s.space_id=m.id AND s.failures>0
    UNION ALL
    SELECT 'usage',format('Вызовы инструментов с начала наблюдений — не менее %s',s.tool_calls/3*3)
      FROM insight_settings s WHERE s.space_id=m.id AND s.tool_calls>=3
$$;

CREATE FUNCTION review_hash(value text) RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT encode(sha256(convert_to(value,'UTF8')),'hex')
$$;

-- Counts cover the whole local project, including rows outside the short list
-- of named items. No invented due dates, readership or completion percentages.
CREATE FUNCTION review_summary(m memory_spaces) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object(
        'board',(SELECT jsonb_build_object(
            'planned',count(*) FILTER (WHERE stage='planned'),
            'in_progress',count(*) FILTER (WHERE stage='doing'),
            'done',count(*) FILTER (WHERE stage='done'),
            'unverified',count(*) FILTER (WHERE stage IS NULL))
            FROM work_items w WHERE w.space_id=m.id AND w.service<>'calendar'
              AND NOT EXISTS (SELECT FROM office_settings o WHERE (o.bot_id,o.owner_id)=(m.bot_id,m.owner_id)
                AND w.service=ANY(o.disabled))),
        'publications',(SELECT jsonb_build_object(
            'draft',count(*) FILTER (WHERE state='draft'),
            'approved',count(*) FILTER (WHERE state='approved'),
            'blocked',count(*) FILTER (WHERE state IN ('unknown','blocked')),
            'published',count(*) FILTER (WHERE state='sent' AND live_channel),
            'demo',count(*) FILTER (WHERE state='sent' AND NOT live_channel))
            FROM post_versions WHERE space_id=m.id))
$$;

CREATE FUNCTION review_context(m memory_spaces,cfg project_initiative,observed timestamptz)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    WITH facts AS (
        SELECT id,label,review_hash(label) IS DISTINCT FROM cfg.seen->>id AS fresh
            FROM review_facts(m,cfg) WHERE label IS NOT NULL
    ), history AS (
        SELECT h.job_id,h.kind,review_text(h.body) AS text,h.evidence,
            COALESCE(i.state,CASE WHEN h.answer IS NULL AND cfg.question=h.job_id THEN 'waiting'
                WHEN h.answer<>'' THEN 'answered' ELSE 'skipped' END) AS state
          FROM review_history h LEFT JOIN ideas i ON i.id=h.idea_id
          WHERE h.space_id=m.id ORDER BY h.job_id DESC LIMIT 8
    )
    SELECT jsonb_build_object('review_version',1,'project',COALESCE(review_text(m.project),'проект'),
        'summary',review_summary(m),
        'allow_question',cfg.question IS NULL AND (cfg.asked_at IS NULL OR cfg.asked_at+interval '6 hours'<=observed),
        'facts',COALESCE((SELECT jsonb_agg(to_jsonb(f) ORDER BY fresh DESC,id) FROM facts f),'[]'),
        'history',COALESCE((SELECT jsonb_agg(to_jsonb(h)-'job_id' ORDER BY job_id DESC) FROM history h),'[]'))
$$;

-- The worker reads this snapshot before model admission and again before sending.
-- The queue contains the revision and the fingerprint, never the prompt.
CREATE FUNCTION project_review_input(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    WITH snapshot AS MATERIALIZED (
        SELECT review_context(m,p,(u.event->>'observed')::timestamptz) AS data,u.event->>'fingerprint' AS expected
          FROM jobs j JOIN updates u USING(bot_id,update_id)
          JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
            AND (m.bot_id,m.owner_id,m.topic_id)=(u.bot_id,u.owner_id,u.topic_id)
          JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
          JOIN chat_profiles c ON (c.bot_id,c.owner_id,c.revision)=(u.bot_id,u.owner_id,u.profile_revision)
          JOIN project_initiative p ON p.space_id=m.id
          WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
            AND j.state='running' AND j.lease_until>now() AND c.profile->>'id'=m.provider_id::text
            AND u.event->>'initiative_event'='review' AND u.event->>'space'=m.id::text
            AND p.enabled AND p.reviewing AND p.pending=j.id AND p.revision::text=u.event->>'revision'
    )
    SELECT COALESCE((SELECT data FROM snapshot WHERE review_hash(data::text)=expected),'{}'::jsonb)
$$;

ALTER FUNCTION dispatch_initiative(memory_spaces,timestamptz,integer) RENAME TO dispatch_without_review;
CREATE FUNCTION dispatch_initiative(m memory_spaces,p_clock timestamptz,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    cfg project_initiative;
    context jsonb;
    incoming bigint;
    payload jsonb;
    category text;
    postponed bigint;
    menu bigint;
BEGIN
    SELECT * INTO cfg FROM project_initiative WHERE space_id=m.id AND enabled FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN
        RETURN false;
    END IF;
    IF NOT cfg.reviewing OR EXISTS (SELECT FROM unreported_failures WHERE space_id=m.id) THEN
        RETURN dispatch_without_review(m,p_clock,p_limit);
    END IF;
    IF EXISTS (SELECT FROM jobs WHERE id=cfg.pending AND state NOT IN ('cancelled','failed','succeeded')) THEN
        RETURN false;
    END IF;

    SELECT id INTO postponed FROM ideas WHERE space_id=m.id AND state='later'
        AND available_at<=p_clock AND available_at>shown_at AND (kind<>'goal' OR reason=m.notes->>'goal')
        ORDER BY available_at,id LIMIT 1;
    IF postponed IS NULL AND cfg.revision=cfg.reviewed THEN
        RETURN false;
    END IF;

    SELECT current_menu INTO menu FROM topics WHERE (bot_id,owner_id,topic_id)=(m.bot_id,m.owner_id,m.topic_id);
    IF EXISTS (SELECT FROM prompts WHERE job_id=menu AND expires_at>now())
       OR EXISTS (SELECT FROM buttons WHERE job_id=menu AND expires_at>now()
           AND action IN ('select','keys','review','activate','custom','manual','address')) THEN
        RETURN false;
    END IF;
    IF postponed IS NOT NULL THEN
        category := 'idea';
    ELSE
        context := review_context(m,cfg,p_clock);
        IF context->'facts'='[]' AND m.notes->>'goal' IS NULL AND cfg.measure IS NULL
           AND (context->>'allow_question')::boolean THEN
            category := 'goal';
        ELSIF context->'facts' @> '[{"fresh":true}]' THEN
            category := 'review';
        ELSE
            UPDATE project_initiative SET reviewed=revision WHERE space_id=m.id;
            RETURN false;
        END IF;
    END IF;

    incoming := -nextval('scheduled_update_ids');
    payload := jsonb_build_object('kind','digest','topic_id',m.topic_id,'update_id',incoming,'space',m.id,
        'initiative_event',category,'idea',postponed,'observed',p_clock,'revision',cfg.revision,
        'fingerprint',review_hash(context::text));
    IF NOT enqueue(m.bot_id,m.owner_id,payload,p_limit) THEN
        RETURN false;
    END IF;
    -- Consume this revision on enqueue, including after a deliberate /cancel.
    -- A concurrent edit advances the revision and invalidates the old answer.
    UPDATE project_initiative SET pending=(SELECT id FROM jobs WHERE bot_id=m.bot_id AND update_id=incoming),
        reviewed=CASE WHEN postponed IS NULL THEN revision ELSE reviewed END WHERE space_id=m.id;
    RETURN true;
END $$;

ALTER FUNCTION chat_action(text) RENAME TO chat_before_reviews;
CREATE FUNCTION chat_action(input text) RETURNS text LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
    line text := translate(btrim(input,' .!?'),'АБВГДЕЁЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯё',
                                                'абвгдеежзийклмнопрстуфхцчшщъыьэюяе');
    parts text[];
BEGIN
    IF line IN ('анализируй проект','анализируй проект сам','анализируй проект и предлагай задачи',
        'анализируй проект без расписания','сам анализируй проект','анализируй этот проект',
        'следи за проектом и предлагай задачи','включи самостоятельный анализ проекта') THEN
        RETURN '/insights review';
    ELSIF line IN ('отключи анализ проекта','перестань анализировать проект') THEN
        RETURN '/insights silent';
    ELSIF line IN ('учитывай отзывы и эксперименты','учитывай отзывы','включи сбор отзывов') THEN
        RETURN '/insights on';
    ELSIF line='удали отзывы, эксперименты, ответы и предложения ии' THEN
        RETURN '/insights off';
    ELSIF line IN ('не учитывай отзывы','удали отзывы и эксперименты') THEN
        RETURN '/insights explain_clear';
    ELSIF line IN ('покажи предложения','покажи предложенные задачи','что ты предлагаешь') THEN
        RETURN '/insights proposals';
    END IF;
    IF length(input)<=440 AND input !~ '[[:cntrl:]]' THEN
        parts := regexp_match(line,'^(отзыв|итог эксперимента|результат эксперимента)( [—-]|:) (.+)$');
        IF parts IS NOT NULL THEN
            RETURN CASE parts[1] WHEN 'отзыв' THEN '/feedback ' ELSE '/experiment ' END||
                   regexp_replace(btrim(input),'^[^:—-]+[—:-] ','');
        END IF;
        parts := regexp_match(line,'^(добавь в план|в план|отклони|отложи|обсудим) #?([1-9][0-9]{0,17})$');
        IF parts IS NOT NULL THEN
            RETURN '/insights decide '||CASE parts[1] WHEN 'отклони' THEN 'reject' WHEN 'отложи' THEN 'later'
                WHEN 'обсудим' THEN 'discuss' ELSE 'plan' END||' '||parts[2];
        END IF;
    END IF;
    RETURN chat_before_reviews(input);
END $$;

-- Revoke permission on acceptance, even when the ordinary worker is waiting
-- for a model response. Duplicates and rolled-back events have no effect.
CREATE FUNCTION stop_project_review() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE project_initiative p SET enabled=false,reviewing=false,pending=NULL
      FROM memory_spaces m WHERE p.space_id=NEW.memory_id AND p.space_id=m.id AND p.reviewing
        AND m.generation=NEW.memory_generation AND (m.bot_id,m.owner_id,m.topic_id)=(NEW.bot_id,NEW.owner_id,NEW.topic_id);
    RETURN NEW;
END $$;
CREATE TRIGGER stop_review AFTER INSERT ON updates FOR EACH ROW
    WHEN (NEW.event->>'kind'='text' AND NEW.event->>'text'='/insights silent' AND NOT NEW.event ? 'prompt_id')
    EXECUTE FUNCTION stop_project_review();

-- Keep the question marker in the event even after forgetting its text, so a
-- late reply to an old question can never become an unrelated model prompt.
ALTER FUNCTION enqueue(bigint,bigint,jsonb,integer) RENAME TO enqueue_before_reviews;
CREATE FUNCTION enqueue(p_bot bigint,p_owner bigint,p_event jsonb,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    question_job bigint;
BEGIN
    IF p_event->>'kind'='text' AND NOT p_event ? 'prompt_id' AND p_event ? 'reply_to'
       AND chat_action(p_event->>'text')='/insights silent' THEN
        p_event := jsonb_set(p_event,'{text}','"/insights silent"');
    END IF;
    IF p_event->>'kind'='text' AND p_event ? 'reply_to' AND NOT p_event ? 'prompt_id'
       AND p_event->>'text' NOT LIKE '/%' THEN
        SELECT j.id INTO question_job FROM jobs j JOIN updates u USING(bot_id,update_id)
          JOIN external_operations e ON e.job_id=j.id
          WHERE j.bot_id=p_bot AND u.owner_id=p_owner AND u.event ? 'review_question'
            AND e.operation='local.sendMessage' AND e.state IN ('sent','simulated')
            AND e.external_id=p_event->>'reply_to';
        IF FOUND THEN
            p_event := p_event||jsonb_build_object('question_job',question_job,'text',
                CASE WHEN chat_action(p_event->>'text')='/insights skip' THEN '/insights skip'
                     ELSE '/insights answer '||(p_event->>'text') END);
        END IF;
    END IF;
    RETURN enqueue_before_reviews(p_bot,p_owner,p_event,p_limit);
END $$;

CREATE FUNCTION review_decision(src updates,choice text,proposal_id bigint,stamp timestamptz)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    proposal ideas;
    note text;
    current_job bigint;
    reply jsonb;
BEGIN
    SELECT * INTO proposal FROM ideas WHERE id=proposal_id AND space_id=src.memory_id AND kind='review'
        AND state IN ('open','later') AND available_at<=stamp FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('text','Предложение уже обработано или недоступно в этом проекте.');
    END IF;
    IF choice='idea_discuss' THEN
        SELECT id INTO STRICT current_job FROM jobs WHERE (bot_id,update_id)=(src.bot_id,src.update_id);
        UPDATE project_initiative SET question=current_job,subject='review',asked_at=stamp
            WHERE space_id=src.memory_id AND enabled AND reviewing AND question IS NULL;
        IF NOT FOUND THEN
            RETURN jsonb_build_object('text','Сначала ответь на открытый вопрос или пропусти его.');
        END IF;
        note := format('Что изменить в задаче «%s», чтобы она помогла проекту?',split_part(proposal.result,E'\n',1));
        INSERT INTO review_history(job_id,space_id,evidence,kind,body)
            VALUES(current_job,src.memory_id,'plan:'||proposal.id,'question',note);
        UPDATE updates SET event=event||'{"review_question":true}'::jsonb
            WHERE (bot_id,update_id)=(src.bot_id,src.update_id);
        note := note||E'\n\nОтветь на это сообщение или напиши «Мой ответ — …».';
    ELSIF choice='idea_plan' THEN
        note := format(E'Добавил задачу #%s в план проекта.\n%s',proposal.id,proposal.result);
    ELSIF choice='idea_later' THEN
        note := 'Отложил предложение на 24 часа.';
    ELSE
        note := 'Отклонено. Повторять это предложение не буду.';
    END IF;
    UPDATE ideas SET state=CASE choice WHEN 'idea_plan' THEN 'planned' WHEN 'idea_discuss' THEN 'discussing'
            WHEN 'idea_later' THEN 'later' ELSE 'rejected' END,
        available_at=CASE WHEN choice='idea_later' THEN stamp+interval '24 hours' ELSE available_at END
        WHERE id=proposal.id;
    reply := jsonb_build_object('text',note);
    IF src.event->>'kind'='callback' THEN
        reply := reply||'{"buttons":[]}'::jsonb;
    END IF;
    RETURN reply;
END $$;

ALTER FUNCTION initiative_reply(updates,text,jsonb,timestamptz) RENAME TO initiative_before_reviews;
CREATE FUNCTION initiative_reply(p_source updates,p_action text,p_selection jsonb,p_clock timestamptz)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    scope bigint := p_source.memory_id;
    line text := p_source.event->>'text';
    cfg project_initiative;
    note text;
    value text;
    item_id bigint;
BEGIN
    SELECT * INTO cfg FROM project_initiative WHERE space_id=scope FOR UPDATE;
    IF line='/insights review' OR cfg.reviewing OR line='/insights proposals' OR line LIKE '/insights decide %'
       OR p_action LIKE 'idea_%' THEN
        IF NOT EXISTS (SELECT FROM memory_spaces m JOIN topics t USING(bot_id,owner_id,topic_id,project)
             JOIN chat_profiles c USING(bot_id,owner_id)
             WHERE m.id=scope AND m.generation=p_source.memory_generation AND m.provider_id::text=c.profile->>'id'
               AND c.revision=p_source.profile_revision) THEN
            RETURN jsonb_build_object('text','Проект или модель изменились. Вернись в исходную тему.');
        END IF;
    END IF;
    IF line='/insights review' THEN
        UPDATE schedules SET enabled=false WHERE space_id=scope AND purpose='digest' AND enabled;
        INSERT INTO project_initiative(space_id,reviewing,revision) VALUES(scope,true,1)
          ON CONFLICT (space_id) DO UPDATE SET enabled=true,enabled_at=now(),reviewing=true,
              revision=project_initiative.revision+1,pending=NULL,review_error=false
            WHERE NOT project_initiative.reviewing OR project_initiative.review_error;
        RETURN jsonb_build_object('text',
            'Буду анализировать этот проект без расписания. При изменениях передам подключённой модели цель, ответы, краткие сведения о задачах, уроках и публикациях. Отзывы и эксперименты учту при включённом сборе. Вызовы могут быть платными. Напиши «Не пиши первым», чтобы остановить анализ.');
    ELSIF line='/insights silent' THEN
        UPDATE project_initiative SET reviewing=false WHERE space_id=scope;
        RETURN initiative_before_reviews(p_source,p_action,p_selection,p_clock);
    ELSIF line='/insights explain_clear' THEN
        RETURN jsonb_build_object('text','Отключение сбора удаляет также ответы и предложения ИИ, включая задачи в плане. Для очистки напиши «Удали отзывы, эксперименты, ответы и предложения ИИ». Чтобы только остановить анализ, скажи «Не пиши первым».');
    ELSIF line='/insights off' THEN
        -- A question can depend on several observations, not just its citation.
        DELETE FROM review_history WHERE space_id=scope;
        UPDATE project_initiative SET revision=revision+1,reviewed=revision+1,
            question=CASE WHEN subject<>'review' THEN question END,subject=NULLIF(subject,'review')
          WHERE space_id=scope;
        PERFORM initiative_before_reviews(p_source,p_action,p_selection,p_clock);
        RETURN jsonb_build_object('text','Сбор выключен. Удалил отзывы, эксперименты, счётчики, ответы на вопросы ИИ и связанные предложения.');
    ELSIF line='/insights on' AND cfg.reviewing THEN
        PERFORM initiative_before_reviews(p_source,p_action,p_selection,p_clock);
        RETURN jsonb_build_object('text','Буду учитывать отзывы, эксперименты и счётчики этого проекта. Напиши «Отзыв — …» или «Итог эксперимента — …».');
    ELSIF line ~ '^/(feedback|experiment) ' AND cfg.reviewing THEN
        IF NOT EXISTS (SELECT FROM insight_settings WHERE space_id=scope) THEN
            RETURN jsonb_build_object('text','Сбор выключен. Для включения напиши «Учитывай отзывы и эксперименты». Затем пришли сообщение повторно.');
        END IF;
        value := btrim(substr(line,strpos(line,' ')+1));
        IF review_text(value) IS DISTINCT FROM value THEN
            RETURN jsonb_build_object('text','Напиши одну строку до 200 символов без ссылок и ключей.');
        END IF;
        PERFORM initiative_before_reviews(p_source,p_action,p_selection,p_clock);
        RETURN jsonb_build_object('text','Учту это при анализе проекта.');
    END IF;

    IF cfg.subject='review' AND (line IN ('/insights question','/insights skip') OR line LIKE '/insights answer %') THEN
        IF p_source.event ? 'question_job' AND cfg.question<>(p_source.event->>'question_job')::bigint THEN
            RETURN jsonb_build_object('text','Сейчас нет открытого вопроса для этого ответа.');
        END IF;
        IF line='/insights question' THEN
            SELECT body INTO note FROM review_history WHERE job_id=cfg.question AND space_id=scope;
            RETURN jsonb_build_object('text',note||E'\n\nНапиши «Мой ответ — …» или «Пропусти вопрос».');
        ELSIF line='/insights skip' THEN
            value := '';
            note := 'Вопрос пропущен. Больше не буду его повторять.';
        ELSE
            value := btrim(substr(line,length('/insights answer ')+1));
            IF review_text(value) IS DISTINCT FROM value THEN
                RETURN jsonb_build_object('text','Ответь одной строкой до 200 символов без ссылок и ключей.');
            END IF;
            note := 'Запомнил ответ. Учту его при следующем анализе проекта.';
        END IF;
        UPDATE review_history SET answer=value WHERE job_id=cfg.question AND space_id=scope AND answer IS NULL;
        IF NOT FOUND THEN
            RETURN jsonb_build_object('text','Вопрос уже закрыт.');
        END IF;
        UPDATE project_initiative SET question=NULL,subject=NULL,revision=revision+(value<>'')::int WHERE space_id=scope;
        RETURN jsonb_build_object('text',note);
    END IF;

    IF line ~ '^/insights decide (plan|discuss|reject|later) [1-9][0-9]{0,17}$' THEN
        RETURN review_decision(p_source,'idea_'||split_part(line,' ',3),split_part(line,' ',4)::bigint,p_clock);
    ELSIF p_action LIKE 'idea_%' THEN
        item_id := (p_selection->>'idea')::bigint;
        IF EXISTS (SELECT FROM ideas WHERE id=item_id AND kind='review') THEN
            RETURN review_decision(p_source,p_action,item_id,p_clock);
        END IF;
    END IF;
    IF line='/insights proposals' OR (line='/digest' AND cfg.reviewing) THEN
        SELECT string_agg('#'||id||' · '||result,E'\n\n' ORDER BY id DESC) INTO note
          FROM (SELECT * FROM ideas WHERE space_id=scope AND kind='review' AND state='open'
            ORDER BY id DESC LIMIT 4) i;
        RETURN jsonb_build_object('text',COALESCE(note||E'\n\nНапиши «В план #номер», «Обсудим #номер», «Отложи #номер» или «Отклони #номер».',
            'Открытых предложений ИИ пока нет.'));
    ELSIF line='/plan' AND EXISTS (SELECT FROM ideas WHERE space_id=scope AND kind='review' AND state IN ('planned','discussing')) THEN
        SELECT string_agg('#'||id||CASE WHEN state='planned' THEN ' · В плане' ELSE ' · Обсуждение' END||
            E'\n'||left(result,650),E'\n\n' ORDER BY id DESC) INTO note
          FROM (SELECT * FROM ideas WHERE space_id=scope AND state IN ('planned','discussing') ORDER BY id DESC LIMIT 5) i;
        RETURN jsonb_build_object('text',note);
    END IF;
    RETURN initiative_before_reviews(p_source,p_action,p_selection,p_clock);
END $$;

ALTER FUNCTION project_progress(bigint) RENAME TO progress_before_reviews;
CREATE FUNCTION project_progress(scope_id bigint) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT left(concat_ws(E'\n',progress_before_reviews(scope_id),
        (SELECT 'Цель — '||review_text(notes->>'goal') FROM memory_spaces WHERE id=scope_id),
        (SELECT 'Последнее уточнение — '||h.answer FROM review_history h
            WHERE h.space_id=scope_id AND h.answer<>'' ORDER BY job_id DESC LIMIT 1),
        (SELECT 'В плане — '||split_part(result,E'\n',1) FROM ideas WHERE space_id=scope_id
            AND kind='review' AND state='planned' ORDER BY id DESC LIMIT 1)),4000)
$$;

CREATE FUNCTION review_task_card(m memory_spaces,item ideas,menu bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    body text := format(E'💡 Задача #%s для проекта «%s»\n\n%s\n\nОснование — %s\nОценка ИИ — около %s мин.',
        item.id,m.project,item.result,item.reason,item.minutes);
    choices jsonb;
BEGIN
    IF EXISTS (SELECT FROM buttons WHERE job_id=menu AND used_at IS NULL AND expires_at>now()
            AND action NOT IN ('chat','providers','market') AND action NOT LIKE 'idea_%')
        OR EXISTS (SELECT FROM prompts WHERE job_id=menu AND expires_at>now()) THEN
        RETURN jsonb_build_object('text',body||format(E'\n\nЧтобы сохранить задачу, напиши «В план #%s».',item.id));
    END IF;
    SELECT jsonb_agg(jsonb_build_object('text',label,'action',action,
        'selection',jsonb_build_object('idea',item.id)) ORDER BY n) INTO choices
        FROM (VALUES (1,'В план','idea_plan'),(2,'Обсудить','idea_discuss'),
                     (3,'Отложить','idea_later'),(4,'Отклонить','idea_reject')) AS menu(n,label,action);
    RETURN jsonb_build_object('text',body,'buttons',choices);
END $$;

CREATE FUNCTION save_review(m memory_spaces,context jsonb,result jsonb,run_id bigint,observed timestamptz,menu bigint)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    label text;
    source text;
    entry ideas;
    suggestion text;
    is_question boolean := result->>'kind'='question';
BEGIN
    SELECT fact->>'label' INTO label FROM jsonb_array_elements(context->'facts') fact
        WHERE fact->>'id'=result->>'evidence' AND fact->'fresh'='true';
    IF label IS NULL THEN
        RETURN NULL;
    END IF;
    source := CASE split_part(result->>'evidence',':',1)
        WHEN 'goal' THEN 'цель' WHEN 'measure' THEN 'критерий' WHEN 'answer' THEN 'твой ответ'
        WHEN 'work' THEN 'доска' WHEN 'post' THEN 'публикация' WHEN 'lesson' THEN 'урок'
        WHEN 'plan' THEN 'план' WHEN 'feedback' THEN 'отзыв' WHEN 'experiment' THEN 'эксперимент'
        ELSE 'наблюдения' END||' · '||label;
    suggestion := CASE WHEN is_question THEN result->>'question' ELSE result->>'title' END;
    IF EXISTS (SELECT FROM review_history WHERE space_id=m.id AND body=suggestion) THEN
        RETURN NULL;
    END IF;
    IF is_question AND context->'allow_question'='true' THEN
        UPDATE project_initiative SET question=run_id,subject='review',asked_at=observed
          WHERE space_id=m.id AND question IS NULL;
        IF NOT FOUND THEN
            RETURN NULL;
        END IF;
        INSERT INTO review_history(job_id,space_id,evidence,kind,body)
            VALUES(run_id,m.id,result->>'evidence','question',suggestion);
        RETURN jsonb_build_object('text',format(E'💬 Вопрос по проекту «%s»\n\n%s\n\nОснование — %s\n\nОтветь на это сообщение или напиши «Пропусти вопрос».',
            m.project,suggestion,source));
    ELSIF result->>'kind'='task' THEN
        INSERT INTO ideas(space_id,kind,basis,reason,result,minutes,shown_at)
          VALUES(m.id,'review',lower(regexp_replace(suggestion,'\s+',' ','g')),source,
              format(E'%s\nЗачем — %s\nКритерий готовности — %s',suggestion,result->>'benefit',result->>'done'),
              (result->>'minutes')::integer,observed)
          ON CONFLICT DO NOTHING RETURNING * INTO entry;
        IF FOUND THEN
            INSERT INTO review_history(job_id,space_id,evidence,kind,body,idea_id)
                VALUES(run_id,m.id,result->>'evidence','task',suggestion,entry.id);
            RETURN review_task_card(m,entry,menu);
        END IF;
    END IF;
    RETURN NULL;
END $$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_reviews;
CREATE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,p_reply jsonb,p_ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    m memory_spaces;
    cfg project_initiative;
    context jsonb;
    menu bigint;
    result jsonb := p_reply->'review';
    usage jsonb := p_reply->'usage';
    answer jsonb;
    outcome text := 'review_skipped';
BEGIN
    IF p_reply ? 'project_status' THEN
        SELECT u.* INTO STRICT src FROM jobs j JOIN updates u USING(bot_id,update_id)
            WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner;
        SELECT s.* INTO m FROM memory_spaces s JOIN topics t USING(bot_id,owner_id,topic_id,project)
             JOIN chat_profiles c USING(bot_id,owner_id)
          WHERE s.id=src.memory_id AND s.generation=src.memory_generation AND s.provider_id::text=c.profile->>'id'
          FOR UPDATE OF s;
        answer := jsonb_build_object('text',CASE WHEN FOUND THEN project_progress(m.id) ELSE 'Контекст изменился.' END);
        UPDATE updates SET memory_data=true,insight_data=true WHERE (bot_id,update_id)=(p_bot,src.update_id);
        RETURN finish_before_reviews(p_bot,p_owner,p_job,p_attempt,answer,p_ttl);
    ELSIF result IS NULL THEN
        RETURN finish_before_reviews(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
    END IF;
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
        WHERE j.id=p_job AND j.bot_id=p_bot AND j.attempt=p_attempt AND u.owner_id=p_owner
          AND j.state='running' AND j.lease_until>now() AND u.event->>'initiative_event'='review'
        FOR UPDATE OF j;
    IF NOT FOUND THEN
        RETURN false;
    END IF;

    -- The cost still belongs to this attempt even if its answer became stale.
    IF usage IS NOT NULL THEN
        UPDATE model_usage SET input_tokens=(usage->>'input')::bigint,output_tokens=(usage->>'output')::bigint,
            cost_microusd=(usage->>'microusd')::bigint,estimated=(usage->>'estimated')::boolean
          WHERE job_id=p_job AND attempt=p_attempt;
    END IF;
    SELECT * INTO m FROM memory_spaces WHERE id=src.memory_id FOR UPDATE;
    SELECT current_menu INTO menu FROM topics WHERE (bot_id,owner_id,topic_id)=(p_bot,p_owner,src.topic_id) FOR UPDATE;
    PERFORM 1 FROM chat_profiles WHERE (bot_id,owner_id)=(p_bot,p_owner) FOR SHARE;
    SELECT * INTO cfg FROM project_initiative WHERE space_id=m.id AND pending=p_job FOR UPDATE;
    IF (usage->>'input')::bigint>0 THEN
        UPDATE insight_settings SET model_calls=model_calls+1 WHERE space_id=m.id AND since<=src.received_at;
    END IF;
    context := project_review_input(p_bot,p_owner,p_job,p_attempt);
    IF context='{}' OR result->>'kind'='stale' THEN
        outcome := 'review_superseded';
    ELSIF result->>'kind'='error' THEN
        IF NOT cfg.review_error THEN
            answer := jsonb_build_object('text',format(
                'Не удалось получить проверяемый ответ модели по проекту «%s». Предложений не сохранил. Для новой попытки напиши «Анализируй проект».',m.project));
        END IF;
        UPDATE project_initiative SET review_error=true WHERE space_id=m.id;
        outcome := 'review_unavailable';
    ELSE
        IF result->>'kind' IN ('question','task') THEN
            answer := save_review(m,context,result,p_job,(src.event->>'observed')::timestamptz,menu);
        END IF;
        UPDATE project_initiative SET review_error=false,
            seen=(SELECT jsonb_object_agg(f->>'id',review_hash(f->>'label')) FROM jsonb_array_elements(context->'facts') f)
          WHERE space_id=m.id;
    END IF;
    UPDATE project_initiative SET pending=NULL WHERE space_id=m.id AND pending=p_job;
    IF answer IS NULL THEN
        UPDATE jobs SET state=CASE WHEN outcome='review_superseded' THEN 'cancelled' ELSE 'succeeded' END,
            reason=outcome,lease_until=NULL WHERE id=p_job;
        RETURN true;
    END IF;

    UPDATE updates SET memory_data=true,insight_data=true,
        event=CASE WHEN result->>'kind'='question' THEN event||'{"review_question":true}'::jsonb ELSE event END
      WHERE (bot_id,update_id)=(p_bot,src.update_id);
    IF NOT finish_before_reviews(p_bot,p_owner,p_job,p_attempt,answer,p_ttl) THEN
        RAISE EXCEPTION 'review_delivery_expired';
    END IF;
    RETURN true;
END $$;

-- Build the progress reply under the same lock as deletion of project memory.
ALTER FUNCTION learning_input(bigint,bigint,bigint,integer,jsonb) RENAME TO learning_before_reviews;
CREATE FUNCTION learning_input(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,selection jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF EXISTS (SELECT FROM jobs j JOIN updates u USING(bot_id,update_id)
        WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
          AND u.event->>'text' IN ('Что уже сделано?','Что уже сделано','/progress')) THEN
        RETURN '{"project_status":true}'::jsonb;
    END IF;
    RETURN learning_before_reviews(p_bot,p_owner,p_job,p_attempt,selection);
END $$;

-- A paused or retried delivery must still belong to the active chat scope.
CREATE FUNCTION review_delivery_allowed(src updates) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT FROM project_initiative p JOIN memory_spaces m ON m.id=p.space_id
        JOIN topics t USING(bot_id,owner_id,topic_id,project) JOIN chat_profiles c USING(bot_id,owner_id)
        LEFT JOIN schedule_settings s USING(bot_id,owner_id)
        WHERE m.id=src.memory_id AND m.generation=src.memory_generation AND p.enabled AND p.reviewing
          AND p.enabled_at<=src.received_at AND c.revision=src.profile_revision AND c.profile->>'id'=m.provider_id::text
          AND (s.bot_id IS NULL OR quiet_end(s,now())<=now()))
$$;

INSERT INTO atlas_migrations(version) VALUES (33);
\endif
COMMIT;
