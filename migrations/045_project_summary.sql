BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=45) AS installed \gset
\if :installed
\else

-- Only aggregate projections leave the host. A tool cannot choose a space,
-- supply an SQL field, or read the names or contents of individual files.
CREATE FUNCTION project_summary(b bigint,o bigint,jid bigint,attempt_no integer,args jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    space bigint;
    section text := args->>'text';
BEGIN
    SELECT m.id INTO space FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.attempt=attempt_no
        AND j.state='running' AND j.lease_until>now()
        AND NOT EXISTS (SELECT FROM module_decisions WHERE bot_id=b AND owner_id=o
            AND (module='project' OR (section='education' AND module='education')) AND NOT enabled);
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    CASE section
      WHEN 'editorial' THEN
        RETURN (SELECT jsonb_build_object('Черновики',count(*) FILTER(WHERE state='draft'),
          'Одобрено',count(*) FILTER(WHERE state='approved'),'Отправлено',count(*) FILTER(WHERE state='sent'))
          FROM post_versions WHERE space_id=space);
      WHEN 'materials' THEN
        RETURN (SELECT jsonb_build_object('Доступные материалы',count(*),'Сохранено',count(*) FILTER(WHERE saved))
          FROM materials WHERE space_id=space AND expires_at>now());
      WHEN 'education' THEN
        RETURN (SELECT jsonb_build_object('Активный урок',count(*)) FROM lesson_views WHERE space_id=space AND expires_at>now());
      WHEN 'tasks' THEN
        RETURN (SELECT jsonb_build_object('В плане',count(*) FILTER(WHERE stage='planned'),
          'В работе',count(*) FILTER(WHERE stage='doing'),'Готово',count(*) FILTER(WHERE stage='done'))
          FROM work_items WHERE space_id=space AND service<>'calendar');
      WHEN 'schedules' THEN
        RETURN (SELECT jsonb_build_object('Включённые расписания',count(*),'На паузе',count(*) FILTER(WHERE held_at IS NOT NULL))
          FROM schedules WHERE space_id=space AND enabled);
      WHEN 'reports' THEN
        RETURN (SELECT jsonb_build_object('Доступные отчёты',count(*)) FROM report_snapshots WHERE space_id=space AND expires_at>now());
      ELSE
        RETURN NULL;
    END CASE;
END $$;

INSERT INTO atlas_migrations(version) VALUES (45);
\endif
COMMIT;
