-- Only a channel's own retained history affects its next experiment.
-- An outcome belongs to the draft that was shown, never to the last job in a chat.
CREATE TABLE editorial_trials (
    job_id bigint PRIMARY KEY REFERENCES jobs ON DELETE CASCADE,
    space_id bigint NOT NULL REFERENCES channel_bindings ON DELETE CASCADE,
    binding bigint NOT NULL REFERENCES jobs,
    voice text NOT NULL,
    preference smallint NOT NULL DEFAULT 0 CHECK (preference BETWEEN -1 AND 1),
    issue text CHECK (issue IN ('opening','format')),
    expires_at timestamptz NOT NULL DEFAULT now()+interval '90 days'
);
CREATE INDEX editorial_trials_recent ON editorial_trials(space_id,job_id DESC);

CREATE FUNCTION clear_editorial_trials() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM editorial_trials WHERE space_id=OLD.space_id;
    RETURN NEW;
END $$;

CREATE TRIGGER editorial_trials_reset AFTER UPDATE ON channel_bindings FOR EACH ROW
    WHEN ((OLD.channel_id,OLD.bound_by,OLD.examples_since) IS DISTINCT FROM
          (NEW.channel_id,NEW.bound_by,NEW.examples_since))
    EXECUTE FUNCTION clear_editorial_trials();

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_trials;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_trials();
    DELETE FROM editorial_trials WHERE expires_at<=now();
END $$;

CREATE FUNCTION editorial_voices() RETURNS TABLE(voice text,label text,direction text) LANGUAGE sql IMMUTABLE AS $$
    VALUES
        ('case','Ситуация читателя','Поставь читателя перед конкретным выбором. Разбери на простом примере, что изменит решение.'),
        ('fork','Два сценария','Сопоставь разные объяснения одного факта. Какое наблюдение поможет отличить одно от другого?'),
        ('trap','Ловушка','Начни с соблазнительного, но поспешного вывода в форме вопроса. Покажи, что в нём упущено.'),
        ('note','Заметка на полях','Дай короткое наблюдение. Отдельной строкой выдели деталь, мимо которой легко пройти.'),
        ('check','Практикум','Предложи маленький эксперимент. Покажи ход проверки и разбор возможной ошибки.'),
        ('debate','Дискуссия','Предложи читателю занять одну из двух позиций, дай довод для каждой и спроси, что перевесит.'),
        ('brief','Короткий разбор','Начни сразу с главного факта. Закончи одним конкретным вопросом к первоисточнику.')
$$;

-- Strongly discount immediate repeats, even when they have more reactions.
-- Raw reactions measure attention only. Owner feedback has more weight.
CREATE FUNCTION ranked_voices(scope bigint)
RETURNS TABLE(voice text,label text,direction text,uses bigint,likes bigint,skips bigint,attention bigint)
LANGUAGE sql STABLE AS $$
    WITH recent AS MATERIALIZED (
        SELECT t.job_id,t.voice,t.preference,row_number() OVER (ORDER BY t.job_id DESC) pos
        FROM editorial_trials t JOIN channel_bindings c ON c.space_id=t.space_id AND c.bound_by=t.binding
        WHERE t.space_id=scope AND t.expires_at>now() ORDER BY t.job_id DESC LIMIT 24
    ), outcomes AS (
        SELECT r.*,v.state,audience_reactions(scope,d.message_id) reactions
        FROM recent r LEFT JOIN dialogue_posts p ON p.job_id=r.job_id
        LEFT JOIN post_versions initial ON initial.id=COALESCE(p.version_root,r.job_id)
            AND initial.space_id=scope AND initial.send_format<>'poll'
        LEFT JOIN LATERAL (
            SELECT revision.id,revision.state FROM post_versions revision
            WHERE revision.root_id=initial.root_id AND revision.space_id=scope
              AND revision.observation_id=initial.observation_id AND revision.body=initial.body
            ORDER BY revision.id DESC LIMIT 1
        ) v ON true
        LEFT JOIN channel_deliveries d ON d.version_id=v.id AND d.state='sent'
    ), preferences AS (
        SELECT array_agg(CASE code WHEN 'short' THEN 'brief' WHEN 'plain' THEN 'note'
            WHEN 'example' THEN 'case' WHEN 'lively' THEN 'debate' WHEN 'source' THEN 'check' END) AS priorities
        FROM audience_feedback(scope)
    ), summary AS (
        SELECT f.voice,f.label,f.direction,count(o.job_id) uses,
            count(*) FILTER (WHERE preference=1 OR (state='sent' AND preference=0)) likes,
            count(*) FILTER (WHERE preference=-1 OR state='rejected') skips,
            sum(reactions) attention,min(pos) last_used,
            count(*) FILTER (WHERE pos<=7) recent_uses
        FROM editorial_voices() f LEFT JOIN outcomes o USING(voice)
        GROUP BY f.voice,f.label,f.direction
    )
    SELECT s.voice,s.label,s.direction,s.uses,s.likes,s.skips,s.attention FROM summary s CROSS JOIN preferences
    ORDER BY COALESCE(last_used<=2,false),
        (least(likes,3)*2-least(skips,3)*4-recent_uses*3+least(COALESCE(attention,0),2)
            +CASE WHEN uses=0 THEN 4 ELSE 0 END+CASE WHEN s.voice=ANY(priorities) THEN 3 ELSE 0 END) DESC,
        last_used DESC NULLS FIRST, array_position(ARRAY['case','fork','trap','note','check','debate','brief'],s.voice)
$$;

CREATE FUNCTION next_editorial_voice(scope bigint) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('voice',voice,'direction',direction)
    FROM ranked_voices(scope) LIMIT 1
$$;

ALTER FUNCTION channel_layout(bigint) RENAME TO layout_before_trials;
CREATE FUNCTION channel_layout(scope bigint) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT COALESCE(layout_before_trials(scope),'{}')||
        jsonb_build_object('editorial_experiment',next_editorial_voice(scope))
$$;

ALTER FUNCTION assistant_context(bigint,bigint,bigint,integer) RENAME TO context_before_trials;
CREATE FUNCTION assistant_context(b bigint,o bigint,jid bigint,attempt_no integer)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    ctx jsonb := context_before_trials(b,o,jid,attempt_no);
    experiment jsonb;
BEGIN
    IF ctx IS NULL OR ctx='{}' THEN
        RETURN ctx;
    END IF;
    SELECT next_editorial_voice(u.memory_id) INTO experiment FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN channel_bindings c ON c.space_id=u.memory_id AND c.bound_by<jid
      WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no)
        AND (channel_question(u.event->>'text') OR ctx ? 'web_post_plan');
    IF experiment IS NOT NULL THEN
        UPDATE updates u SET event=u.event||jsonb_build_object('voice',experiment->>'voice')
          FROM jobs j WHERE j.id=jid AND j.bot_id=b AND (u.bot_id,u.update_id)=(j.bot_id,j.update_id);
        ctx := jsonb_set(ctx,'{editorial_profile,editorial_experiment}',experiment);
    END IF;
    RETURN ctx;
END $$;

CREATE FUNCTION remember_author_direction() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO editorial_trials(job_id,space_id,binding,voice)
        SELECT NEW.job_id,NEW.space_id,c.bound_by,u.event->>'voice'
        FROM jobs j JOIN updates u USING(bot_id,update_id)
        JOIN channel_bindings c ON c.space_id=u.memory_id AND c.bound_by=NEW.binding
        WHERE j.id=NEW.job_id AND u.memory_id=NEW.space_id AND u.event ? 'voice'
        ON CONFLICT DO NOTHING;
    RETURN NEW;
END $$;
CREATE TRIGGER dialogue_direction AFTER INSERT ON dialogue_posts FOR EACH ROW
    EXECUTE FUNCTION remember_author_direction();
