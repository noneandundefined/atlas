BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=11) AS installed \gset
\if :installed
\else

CREATE TABLE insight_settings (
    space_id bigint PRIMARY KEY REFERENCES memory_spaces ON DELETE CASCADE,
    since timestamptz NOT NULL DEFAULT now(),
    model_calls bigint NOT NULL DEFAULT 0,
    tool_calls bigint NOT NULL DEFAULT 0,
    failures bigint NOT NULL DEFAULT 0
);

CREATE TABLE ideas (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    kind text NOT NULL CHECK (kind IN ('goal','feedback','experiment','failure','usage','spec')),
    basis text NOT NULL,
    reason text NOT NULL,
    result text NOT NULL,
    minutes integer NOT NULL,
    state text NOT NULL DEFAULT 'open' CHECK (state IN ('open','planned','discussing','later','rejected')),
    available_at timestamptz NOT NULL DEFAULT now(),
    shown_at timestamptz,
    UNIQUE (space_id,kind,basis)
);
CREATE INDEX ideas_queue ON ideas(space_id,state,available_at);

-- A repeated observation keeps the existing decision, even across restarts.
CREATE FUNCTION record_idea(p_space bigint,p_kind text,p_reason text,p_result text,p_minutes integer,
                            p_state text DEFAULT 'open')
RETURNS void LANGUAGE sql AS $$
    INSERT INTO ideas(space_id,kind,basis,reason,result,minutes,state)
        VALUES (p_space,p_kind,lower(regexp_replace(btrim(p_reason),'\s+',' ','g')),
                p_reason,p_result,p_minutes,p_state)
        ON CONFLICT (space_id,kind,basis) DO NOTHING;
$$;

CREATE FUNCTION idea_digest(p_space bigint,p_clock timestamptz)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    item ideas;
    metrics insight_settings;
    goal text;
    choices jsonb;
BEGIN
    SELECT notes->>'goal' INTO goal FROM memory_spaces WHERE id=p_space;
    SELECT * INTO metrics FROM insight_settings WHERE space_id=p_space;
    IF metrics.failures>0 THEN
        PERFORM record_idea(p_space,'failure','Были ошибки при выполнении заданий',
            'Разобрать причины отказов и составить список проверок перед повтором.',20);
    END IF;
    IF metrics.tool_calls>=3 THEN
        PERFORM record_idea(p_space,'usage','Инструменты использовались три раза или чаще',
            'Выбрать повторяющееся действие и проверить его через /automate.',15);
    END IF;
    IF goal IS NOT NULL THEN
        PERFORM record_idea(p_space,'goal',goal,'Разбить цель на три шага и назначить срок первого шага.',15);
    END IF;

    SELECT * INTO item FROM ideas WHERE space_id=p_space AND state IN ('open','later')
       AND available_at<=p_clock AND (kind<>'goal' OR basis=lower(regexp_replace(btrim(goal),'\s+',' ','g')))
       ORDER BY shown_at NULLS FIRST,id DESC LIMIT 1 FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('text','Новых предложений нет. Задать цель можно через /goal.');
    END IF;
    UPDATE ideas SET shown_at=p_clock WHERE id=item.id;
    SELECT jsonb_agg(jsonb_build_object('text',label,'action',action,
                           'selection',jsonb_build_object('idea',item.id)) ORDER BY n)
      INTO choices FROM (VALUES (1,'В план','idea_plan'),(2,'Обсудить','idea_discuss'),
                     (3,'Отложить','idea_later'),(4,'Отклонить','idea_reject')) AS menu(n,label,action);
    RETURN jsonb_build_object('text',format(E'Идея #%s · %s\nОснование — %s\nРезультат — %s\nОценка — около %s мин.',
        item.id,CASE item.kind WHEN 'feedback' THEN 'Отзыв' WHEN 'goal' THEN 'Цель'
        WHEN 'experiment' THEN 'Эксперимент' WHEN 'usage' THEN 'Использование' ELSE 'Ошибки' END,
        item.reason,item.result,item.minutes),'buttons',choices);
END $$;

CREATE FUNCTION initiative_reply(p_source updates,p_action text,p_selection jsonb,p_clock timestamptz)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    scope bigint := p_source.memory_id;
    line text := btrim(p_source.event->>'text');
    cmd text := split_part(line,' ',1);
    args text := btrim(substr(line,length(cmd)+1));
    item ideas;
    metrics insight_settings;
    answer text;
BEGIN
    IF p_action LIKE 'idea_%' THEN
        SELECT * INTO item FROM ideas WHERE id=(p_selection->>'idea')::bigint
            AND space_id=scope AND state IN ('open','later') AND available_at<=p_clock FOR UPDATE;
        IF NOT FOUND THEN
            answer := 'Предложение устарело. Открой /digest.';
        ELSE
            IF p_action='idea_plan' THEN
                item.state := 'planned';
                answer := 'Добавлено в /plan. Исполнение требует отдельного решения.';
            ELSIF p_action='idea_later' THEN
                item.state := 'later';
                item.available_at := p_clock+interval '24 hours';
                answer := 'Отложено на 24 часа.';
            ELSIF p_action='idea_discuss' THEN
                item.state := 'discussing';
                answer := 'Что изменить в предложении #'||item.id||'? '||item.result||
                          ' Уточни ожидаемый результат через /feedback. Обсуждение доступно в /plan.';
            ELSE
                item.state := 'rejected';
                answer := 'Отклонено. Без нового основания эта идея не вернётся.';
            END IF;
            UPDATE ideas SET state=item.state,available_at=item.available_at WHERE id=item.id;
        END IF;
        RETURN jsonb_build_object('text',answer,'buttons','[]'::jsonb);
    END IF;

    IF cmd='/digest' OR p_source.event->>'kind'='digest' THEN
        RETURN idea_digest(scope,p_clock);
    ELSIF cmd='/plan' THEN
        SELECT string_agg('#'||id||' · '||
            CASE WHEN kind='spec' THEN 'Разработка' WHEN state='discussing' THEN 'Обсуждение' ELSE 'В плане' END||
            ' · '||left(reason,90)||' → '||left(result,115),E'\n' ORDER BY id DESC)
          INTO answer FROM (SELECT * FROM ideas WHERE space_id=scope AND state IN ('planned','discussing')
                             ORDER BY id DESC LIMIT 12) AS recent;
        RETURN jsonb_build_object('text',COALESCE(answer,'План пока пуст. Открой /digest.'));
    END IF;

    IF cmd='/insights' AND args='on' THEN
        INSERT INTO insight_settings(space_id) VALUES (scope) ON CONFLICT DO NOTHING;
        answer := 'Сбор включён для этого проекта. /feedback — отзыв, /experiment — результат теста, /stats — счётчики.';
    ELSIF cmd='/insights' AND args='off' THEN
        DELETE FROM insight_settings WHERE space_id=scope;
        DELETE FROM ideas WHERE space_id=scope AND kind NOT IN ('goal','spec');
        answer := 'Сбор выключен. Счётчики, отзывы, эксперименты и связанные идеи удалены.';
    ELSE
        SELECT * INTO metrics FROM insight_settings WHERE space_id=scope;
        IF NOT FOUND THEN
            answer := 'Сбор выключен. /insights on разрешит учитывать отзывы, итоги экспериментов, число вызовов и ошибок в этом проекте. /insights off удалит эти данные.';
        ELSIF cmd IN ('/stats','/insights') THEN
            answer := format(E'Сбор включён с %s UTC\nВызовы модели — %s · инструментов — %s · ошибки — %s\nОтзывы — %s · эксперименты — %s\nОтключить и очистить — /insights off',
                              to_char(metrics.since AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI'),metrics.model_calls,
                              metrics.tool_calls,metrics.failures,
                              (SELECT count(*) FROM ideas WHERE space_id=scope AND kind='feedback'),
                              (SELECT count(*) FROM ideas WHERE space_id=scope AND kind='experiment'));
        ELSIF length(args) NOT BETWEEN 1 AND 400 THEN
            answer := 'Добавь текст длиной до 400 символов.';
        ELSIF cmd='/feedback' THEN
            PERFORM record_idea(scope,'feedback',args,'Описать изменение по отзыву и проверить его на одном примере.',20);
            answer := 'Отзыв учтён. Предложения доступны в /digest.';
        ELSE
            PERFORM record_idea(scope,'experiment',args,'Сравнить результат с исходным вариантом и выбрать следующий тест.',30);
            answer := 'Результат эксперимента учтён. Посмотреть /digest.';
        END IF;
    END IF;
    RETURN jsonb_build_object('text',answer);
END $$;

CREATE FUNCTION clear_initiatives() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM insight_settings WHERE space_id=NEW.id;
    DELETE FROM ideas WHERE space_id=NEW.id;
    UPDATE schedules SET enabled=false WHERE space_id=NEW.id;
    UPDATE updates SET event=event-'reminder' WHERE memory_id=NEW.id AND event ? 'space'
        AND event->>'space' IS NOT NULL;
    RETURN NEW;
END $$;
CREATE TRIGGER forget_initiatives AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION clear_initiatives();

CREATE FUNCTION remove_space_schedules() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE schedules SET enabled=false WHERE space_id=OLD.id;
    PERFORM redact_memory(OLD.id,'infinity');
    RETURN OLD;
END $$;
CREATE TRIGGER remove_schedules BEFORE DELETE ON memory_spaces FOR EACH ROW
    EXECUTE FUNCTION remove_space_schedules();

CREATE FUNCTION count_failed_job() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE insight_settings i SET failures=failures+1 FROM updates u JOIN memory_spaces m
        ON m.id=u.memory_id AND m.generation=u.memory_generation
        WHERE (u.bot_id,u.update_id)=(NEW.bot_id,NEW.update_id) AND i.space_id=m.id AND i.since<=u.received_at;
    RETURN NEW;
END $$;
CREATE TRIGGER count_failure AFTER UPDATE OF state ON jobs FOR EACH ROW
    WHEN (NEW.state='failed' AND OLD.state<>'failed') EXECUTE FUNCTION count_failed_job();

ALTER TABLE updates ADD COLUMN insight_data boolean NOT NULL DEFAULT false;
CREATE INDEX feedback_history ON updates(memory_id) WHERE insight_data;

CREATE FUNCTION redact_insights(p_space bigint) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    WITH cleared AS (
        UPDATE updates SET event=event-'text',insight_data=false WHERE memory_id=p_space AND insight_data
            RETURNING bot_id,update_id
    )
    UPDATE outbox o SET payload=(payload-'reply_markup')||jsonb_build_object('text','Данные удалены.')
        FROM jobs j JOIN cleared USING(bot_id,update_id)
        WHERE o.job_id=j.id AND o.kind='local.sendMessage';
END $$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_ideas;
CREATE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,
                              p_reply jsonb,p_ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    source updates;
    answer jsonb := p_reply;
    private_action boolean := p_reply ? 'initiative' OR p_reply ? 'personal_notice';
    choice buttons;
    counted_model boolean := COALESCE((p_reply->'usage'->>'input')::bigint,0)>0;
    counted_tool boolean := p_reply ? 'tool_status';
    failure boolean := COALESCE((p_reply->>'tool_status')::int,0)<>0 OR p_reply->'record_turn'='false'::jsonb
                       OR p_reply->'model_error'='true'::jsonb;
BEGIN
    IF NOT private_action AND NOT counted_model AND NOT counted_tool AND NOT COALESCE(failure,false) THEN
        RETURN finish_before_ideas(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
    END IF;
    SELECT u.* INTO STRICT source FROM jobs j JOIN updates u USING(bot_id,update_id)
        WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner;

    IF private_action THEN
        PERFORM 1 FROM memory_spaces m WHERE m.id=source.memory_id
          AND m.generation=source.memory_generation AND (m.bot_id,m.owner_id,m.topic_id)=(p_bot,p_owner,source.topic_id)
          AND (source.event->>'space' IS NULL OR source.event->>'space'=m.id::text) FOR UPDATE;
        IF NOT FOUND THEN
            answer := jsonb_build_object('text','Контекст изменился. Открой /memory.');
        ELSIF p_reply ? 'initiative' THEN
            IF source.event->>'kind'='callback' THEN
                SELECT * INTO choice FROM buttons WHERE token::text=source.event->>'button' AND action LIKE 'idea_%';
            END IF;
            answer := initiative_reply(source,choice.action,choice.selection,now());
        END IF;
    END IF;

    -- If a lease or a menu expired while preparing the reply, discard the
    -- decision too. The normal finish path records stale callbacks as cancelled.
    IF NOT finish_before_ideas(p_bot,p_owner,p_job,p_attempt,answer,p_ttl) THEN
        RAISE SQLSTATE 'A0101';
    END IF;
    IF private_action THEN
        IF btrim(source.event->>'text')='/insights off' THEN
            PERFORM redact_insights(source.memory_id);
        END IF;
        UPDATE updates SET memory_data=true,insight_data=p_reply ? 'initiative',event=event-'text'-'reminder'
            WHERE bot_id=p_bot AND update_id=source.update_id;
    ELSIF counted_model OR counted_tool OR failure THEN
        UPDATE insight_settings i SET model_calls=model_calls+counted_model::int,
                tool_calls=tool_calls+counted_tool::int, failures=failures+COALESCE(failure,false)::int
            FROM memory_spaces m WHERE i.space_id=m.id AND m.id=source.memory_id
              AND m.generation=source.memory_generation AND i.since<=source.received_at;
    END IF;
    RETURN true;
EXCEPTION WHEN SQLSTATE 'A0101' THEN
    RETURN finish_before_ideas(p_bot,p_owner,p_job,p_attempt,jsonb_build_object('text','Действие устарело.'),p_ttl);
END $$;

INSERT INTO atlas_migrations(version) VALUES (11);
\endif
COMMIT;
