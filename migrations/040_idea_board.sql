BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=40) AS installed \gset
\if :installed
\else

-- Consent belongs to a project, its memory generation and a concrete board.
-- An owner who changes the board must opt in again.
CREATE TABLE idea_boards (
    space_id bigint PRIMARY KEY REFERENCES memory_spaces ON DELETE CASCADE,
    service text NOT NULL,
    target text NOT NULL,
    enabled_at timestamptz NOT NULL DEFAULT now()
);

CREATE FUNCTION forget_idea_board() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM idea_boards WHERE space_id=NEW.id;
    RETURN NEW;
END $$;
CREATE TRIGGER forget_idea_board AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION forget_idea_board();

CREATE FUNCTION reset_idea_board() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM idea_boards b USING memory_spaces m WHERE b.space_id=m.id
        AND (m.bot_id,m.owner_id)=(NEW.bot_id,NEW.owner_id)
        AND (b.service<>NEW.board OR b.service=ANY(NEW.disabled));
    RETURN NEW;
END $$;
CREATE TRIGGER reset_idea_board AFTER INSERT OR UPDATE ON office_settings
    FOR EACH ROW EXECUTE FUNCTION reset_idea_board();

ALTER TABLE work_items ADD COLUMN idea_id bigint UNIQUE REFERENCES ideas ON DELETE SET NULL;
-- Initial synchronization is not new evidence for a new proposal.
DROP TRIGGER review_board ON work_items;
DROP TRIGGER review_stage ON work_items;
CREATE TRIGGER review_board AFTER INSERT ON work_items
    FOR EACH ROW WHEN (NEW.service<>'calendar' AND NEW.idea_id IS NULL) EXECUTE FUNCTION mark_project_change();
CREATE TRIGGER review_stage AFTER UPDATE OF stage ON work_items
    FOR EACH ROW WHEN (NEW.service<>'calendar' AND OLD.stage IS DISTINCT FROM NEW.stage
        AND (NEW.idea_id IS NULL OR OLD.remote_id IS NOT NULL)) EXECUTE FUNCTION mark_project_change();

ALTER FUNCTION office_step(bigint,bigint,bigint,integer,jsonb) RENAME TO office_before_idea_board;
CREATE FUNCTION office_step(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,req jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    board text;
    target_name text;
    grant_row idea_boards;
    proposal ideas;
    item work_items;
    line text;
    ref bigint;
    task text;
    details text[];
    op text := req->>'op';
BEGIN
    IF op='allow' AND req->'write'='true' AND EXISTS (
        SELECT FROM work_items w WHERE w.job_id=p_job AND w.idea_id IS NOT NULL
          AND NOT EXISTS (SELECT FROM idea_boards b WHERE (b.space_id,b.service,b.target)=(w.space_id,w.service,w.target))) THEN
        RETURN '{"allowed":false}';
    END IF;
    IF op<>'prepare' OR req->'idea_board' IS DISTINCT FROM 'true'::jsonb THEN
        RETURN office_before_idea_board(p_bot,p_owner,p_job,p_attempt,req);
    END IF;
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON p.bot_id=m.bot_id AND p.owner_id=m.owner_id AND p.profile->>'id'=m.provider_id::text
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j,m;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('text','Контекст изменился. Открой проект и повтори команду.');
    END IF;

    line := src.event->>'text';
    SELECT COALESCE((SELECT s.board FROM office_settings s WHERE bot_id=p_bot AND owner_id=p_owner),'github') INTO board;
    IF action_allowed(p_bot,p_owner,'board',src.received_at)
       AND NOT EXISTS (SELECT FROM office_settings s WHERE bot_id=p_bot AND owner_id=p_owner AND s.board=ANY(s.disabled)) THEN
        target_name := req->'targets'->>board;
    END IF;
    IF line='/services' THEN
        RETURN jsonb_build_object('text',office_settings_command(src)||E'\n\n'||
            CASE WHEN req->'fixture'='true' THEN 'Демо · все сервисы эмулируются.' ELSE 'Прямой адаптер.' END||
            CASE WHEN target_name IS NULL THEN E'\nЗапись на доску недоступна. Предложения останутся в плане проекта.'
                 ELSE E'\nДля записи настроена доска '||board||'. Права сервиса проверяются при обращении.' END||
            CASE WHEN EXISTS (SELECT FROM idea_boards b WHERE b.space_id=src.memory_id AND b.target=target_name)
                 THEN E'\n«В план» добавляет задачу на доску. Отключить — /sync ideas off.'
                 ELSE E'\n«В план» сохраняет локальную задачу. Подключить доску — /sync ideas on.' END);
    ELSIF line='/sync ideas off' THEN
        DELETE FROM idea_boards WHERE space_id=src.memory_id;
        RETURN jsonb_build_object('text','Синхронизация предложений выключена. План остаётся в проекте.');
    ELSIF line='/sync ideas on' THEN
        IF target_name IS NULL THEN
            RETURN jsonb_build_object('text','Запись недоступна. Проверь /actions и /services. План остаётся в проекте.');
        END IF;
        INSERT INTO idea_boards VALUES(src.memory_id,board,target_name,now()) ON CONFLICT(space_id)
          DO UPDATE SET service=excluded.service,target=excluded.target,enabled_at=now();
        RETURN jsonb_build_object('text',CASE WHEN target_name LIKE 'fixture/%' THEN 'Демо · ' ELSE '' END||
            'Кнопка «В план» добавит предложение ИИ на доску '||board||'. Отключить — /sync ideas off.');
    END IF;

    IF src.event->>'kind'='callback' THEN
        SELECT (b.selection->>'idea')::bigint INTO ref FROM buttons b WHERE b.reserved_by=p_job
          AND b.action='idea_plan' AND b.used_at IS NULL AND b.expires_at>now() AND b.token::text=src.event->>'button';
    ELSE
        ref := substring(line FROM '^/insights decide plan ([1-9][0-9]{0,17})$')::bigint;
    END IF;
    SELECT * INTO proposal FROM ideas WHERE id=ref AND space_id=src.memory_id AND kind='review' FOR UPDATE;
    IF NOT FOUND THEN
        RETURN '{"initiative":true}';
    END IF;
    SELECT * INTO item FROM work_items WHERE idea_id=ref AND space_id=src.memory_id;
    IF FOUND THEN
        RETURN jsonb_build_object('text',COALESCE('Задача уже создана · '||item.link,
            'Результат неизвестен. Проверь доску. Повторное создание запрещено.'));
    END IF;
    SELECT * INTO grant_row FROM idea_boards b WHERE b.space_id=src.memory_id AND b.service=board
      AND b.target=target_name AND b.enabled_at<=src.received_at;
    IF NOT FOUND OR proposal.state NOT IN ('open','later') OR proposal.available_at>now() THEN
        RETURN '{"initiative":true}';
    END IF;

    task := 'idea:'||ref;
    details := string_to_array(proposal.result,E'\n');
    UPDATE ideas SET state='planned' WHERE id=ref;
    INSERT INTO work_items(job_id,space_id,service,task_key,fields,target,idea_id)
        VALUES(p_job,src.memory_id,board,task,ARRAY[task,details[1],details[2],details[3],'normal',''],target_name,ref)
        RETURNING * INTO item;
    INSERT INTO external_operations VALUES(p_job,board||'.create',NULL,'unknown');
    RETURN jsonb_build_object('item',to_jsonb(item),'fresh',true);
END $$;

INSERT INTO atlas_migrations(version) VALUES (40);
\endif
COMMIT;
