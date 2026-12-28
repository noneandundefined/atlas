BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=102) AS installed \gset
\if :installed
\else

-- Keep votes separate from lesson content, file excerpts and generation inputs.
ALTER TABLE lesson_profiles ADD COLUMN layout text NOT NULL DEFAULT 'auto'
    CHECK (layout IN ('auto','research','workbook','dialogue'));
CREATE TABLE lesson_layouts (
    space_id bigint REFERENCES lesson_profiles ON DELETE CASCADE,
    layout text CHECK (layout IN ('research','workbook','dialogue')),
    score integer NOT NULL DEFAULT 0 CHECK (score BETWEEN -3 AND 3),
    issues bigint NOT NULL DEFAULT 0,
    last_issue bigint NOT NULL,
    PRIMARY KEY (space_id,layout)
);

ALTER FUNCTION lesson_settings(updates) RENAME TO settings_before_books;
CREATE FUNCTION lesson_settings(src updates) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    args text := btrim(substr(src.event->>'text',7));
    mode text;
    summary text;
    votes text;
BEGIN
    IF args ~ '^layout( |$)' THEN
        mode := btrim(substr(args,7));
        IF mode NOT IN ('auto','research','workbook','dialogue','reset') THEN
            RETURN 'Выбери /learn layout auto, research, workbook, dialogue или reset.';
        END IF;
        IF mode='reset' THEN
            DELETE FROM lesson_layouts WHERE space_id=src.memory_id;
            mode := 'auto';
        END IF;
        INSERT INTO lesson_profiles(space_id,layout) VALUES(src.memory_id,mode)
            ON CONFLICT (space_id) DO UPDATE SET layout=excluded.layout;
        src.event := jsonb_set(src.event,'{text}','"/learn"');
    END IF;
    summary := settings_before_books(src);
    SELECT layout INTO mode FROM lesson_profiles WHERE space_id=src.memory_id;
    SELECT string_agg(layout||' '||score,', ' ORDER BY layout) INTO votes
        FROM lesson_layouts WHERE space_id=src.memory_id;
    RETURN summary||format(E'\n\nКурсы и PDF · %s\n/course pdf комиссии\n/learn layout auto — менять подачу с учётом оценок.\nresearch — разбор, workbook — практикум, dialogue — вопросы и ответы.\nОценки · %s. Сброс — /learn layout reset.',mode,COALESCE(votes,'пока нет'));
END $$;

-- Try unseen formats first. Keep exploring even after repeated approval.
CREATE FUNCTION next_lesson_layout(space bigint,previous text) RETURNS text LANGUAGE sql STABLE AS $$
    WITH options AS (
        SELECT candidate,priority,COALESCE(s.score,0) AS score,s.last_issue,
               max(s.last_issue) OVER () AS latest,sum(s.issues) OVER () AS issued
          FROM unnest(ARRAY['research','workbook','dialogue']) WITH ORDINALITY AS choices(candidate,priority)
          LEFT JOIN lesson_layouts s ON (s.space_id,s.layout)=(space,candidate)
    )
    SELECT candidate FROM options
      WHERE candidate IS DISTINCT FROM previous
      ORDER BY last_issue IS NOT NULL,
               CASE WHEN last_issue=latest THEN 1 ELSE 0 END,
               CASE WHEN issued % 4=0 THEN 0 ELSE score END DESC,last_issue,priority LIMIT 1
$$;

ALTER FUNCTION learning_request(bigint,bigint,bigint,integer,jsonb) RENAME TO request_before_books;
CREATE FUNCTION learning_request(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,selection jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    plan jsonb := request_before_books(p_bot,p_owner,p_job,p_attempt,selection);
    v jsonb := plan->'lesson';
    op text := selection->>'op';
    space bigint;
    mode text;
    cmd text;
    topic text;
BEGIN
    IF v IS NULL THEN
        RETURN plan;
    END IF;
    SELECT u.memory_id INTO STRICT space FROM jobs j JOIN updates u USING(bot_id,update_id)
        WHERE j.id=p_job AND u.bot_id=p_bot AND u.owner_id=p_owner;
    v := v-'layout_feedback';
    IF op='like_layout' AND v ? 'layout' AND NOT v ? 'liked' THEN
        v := v||'{"liked":true,"layout_feedback":"like"}'::jsonb;
        plan := plan||'{"layout_liked":true}'::jsonb;
    ELSIF op='change_layout' THEN
        v := (v-'liked')||jsonb_build_object('layout',next_lesson_layout(space,v->>'layout'),
                                             'layout_feedback','change');
    ELSIF NOT v ? 'layout' THEN
        SELECT layout INTO mode FROM lesson_profiles WHERE space_id=space;
        IF mode IS NULL OR mode='auto' THEN
            mode := next_lesson_layout(space,NULL);
        END IF;
        v := v||jsonb_build_object('layout',mode);
        cmd := split_part(v->>'command',' ',1);
        topic := COALESCE(v->>'reading',substr(v->>'command',length(cmd)+2));
        IF cmd IN ('/course','/study') AND NOT v ?| ARRAY['data','sources','revision_request']
            AND owner_lower(topic) ~ '^(pdf .+|.+ в pdf)$' THEN
            topic := btrim(CASE WHEN owner_lower(topic) LIKE 'pdf %' THEN substr(topic,5)
                                ELSE left(topic,length(topic)-6) END);
            IF topic='' THEN
                RETURN '{"text":"Укажи тему, например /course pdf комиссии."}';
            END IF;
            IF v ? 'reading' THEN
                v := v||jsonb_build_object('reading',topic);
                topic := 'source '||topic;
            ELSE
                topic := study_topic(topic);
            END IF;
            v := v||jsonb_build_object('format','pdf','command',cmd||' '||topic);
        END IF;
    END IF;
    IF v->>'format' IN ('course','pdf') AND NOT v ? 'layout_seen' THEN
        v := v||'{"layout_seen":true,"layout_feedback":"new"}'::jsonb;
    END IF;
    RETURN jsonb_set(plan,'{lesson}',v);
END $$;

-- Count only accepted, current owner results. Replays, navigation, cancelled
-- jobs and rejected renders cannot change the next lesson.
CREATE FUNCTION remember_lesson_layout() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    feedback text := NEW.content->>'layout_feedback';
    mode text := NEW.content->>'layout';
BEGIN
    IF feedback='change' AND TG_OP='UPDATE' AND NOT OLD.content ? 'liked' THEN
        UPDATE lesson_layouts SET score=greatest(-3,score-1)
            WHERE space_id=NEW.space_id AND layout=OLD.content->>'layout';
    END IF;
    INSERT INTO lesson_profiles(space_id) VALUES(NEW.space_id) ON CONFLICT DO NOTHING;
    INSERT INTO lesson_layouts(space_id,layout,last_issue,score,issues)
        VALUES(NEW.space_id,mode,NEW.job_id,CASE WHEN feedback='like' THEN 1 ELSE 0 END,
               CASE WHEN feedback='like' THEN 0 ELSE 1 END)
        ON CONFLICT (space_id,layout) DO UPDATE SET last_issue=excluded.last_issue,
            issues=lesson_layouts.issues+excluded.issues,
            score=least(3,lesson_layouts.score+excluded.score);
    RETURN NULL;
END $$;
CREATE TRIGGER remember_lesson_layout AFTER INSERT OR UPDATE OF job_id ON lesson_views
    FOR EACH ROW WHEN (NEW.content ? 'layout_feedback')
    EXECUTE FUNCTION remember_lesson_layout();

ALTER FUNCTION lesson_menu(jsonb) RENAME TO menu_before_books;
CREATE FUNCTION lesson_menu(v jsonb) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT menu_before_books(v)||CASE WHEN v->>'format' IN ('pdf','course') AND v ? 'layout'
        THEN lesson_button('Хочу иначе','change_layout')||
            CASE WHEN v ? 'liked' THEN '[]'::jsonb ELSE lesson_button('Чаще так','like_layout') END
        ELSE '[]'::jsonb END
$$;

INSERT INTO atlas_migrations(version) VALUES (102);
\endif
COMMIT;
