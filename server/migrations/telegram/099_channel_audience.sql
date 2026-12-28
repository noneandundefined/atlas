BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=99) AS installed \gset
\if :installed
\else

-- Consent belongs to one channel binding in one private workspace.
CREATE TABLE channel_audience (
    space_id bigint PRIMARY KEY REFERENCES channel_bindings ON DELETE CASCADE,
    discussion_id bigint CHECK (discussion_id::text ~ '^-100[0-9]{1,12}$' AND discussion_id::text !~ '^-1000+$'),
    enabled_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE TABLE audience_comments (
    space_id bigint REFERENCES channel_audience ON DELETE CASCADE,
    update_id bigint NOT NULL CHECK (update_id>=0),
    post_id bigint NOT NULL,
    observed_at timestamptz NOT NULL,
    topics text[] NOT NULL,
    question boolean NOT NULL,
    request boolean NOT NULL,
    feedback text CHECK (feedback IN ('source','plain','short','example','lively')),
    PRIMARY KEY(space_id,update_id),
    FOREIGN KEY(space_id,post_id) REFERENCES channel_examples ON DELETE CASCADE
);
CREATE INDEX audience_comments_post ON audience_comments(space_id,post_id);
CREATE INDEX audience_comments_time ON audience_comments(observed_at);

CREATE TABLE audience_reaction_counts (
    space_id bigint REFERENCES channel_audience ON DELETE CASCADE,
    post_id bigint NOT NULL,
    update_id bigint NOT NULL CHECK (update_id>=0),
    observed_at timestamptz NOT NULL,
    total integer NOT NULL CHECK (total>=0),
    PRIMARY KEY(space_id,post_id),
    FOREIGN KEY(space_id,post_id) REFERENCES channel_examples ON DELETE CASCADE
);
CREATE INDEX audience_reaction_time ON audience_reaction_counts(observed_at);

CREATE FUNCTION reset_channel_audience() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM channel_audience WHERE space_id=OLD.space_id;
    RETURN NEW;
END $$;
CREATE TRIGGER audience_binding_reset AFTER UPDATE ON channel_bindings FOR EACH ROW
    WHEN ((OLD.bound_by,OLD.channel_id,OLD.direct,OLD.examples_since)
          IS DISTINCT FROM (NEW.bound_by,NEW.channel_id,NEW.direct,NEW.examples_since))
    EXECUTE FUNCTION reset_channel_audience();

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_audience;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_audience();
    DELETE FROM audience_comments WHERE observed_at<=now()-interval '30 days';
    DELETE FROM audience_reaction_counts WHERE observed_at<=now()-interval '30 days';
END $$;

-- Passive updates never enter updates, jobs, the assistant or the outbox.
-- Serialize the opt-in check and intake with disconnect, clear and rebinding.
ALTER FUNCTION channel_intake(bigint,bigint,jsonb,integer,boolean) RENAME TO intake_before_audience;
CREATE FUNCTION channel_intake(b bigint,o bigint,ev jsonb,capacity integer,live boolean)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    kind text := ev->>'kind';
    sample jsonb := ev->'channel_sample';
    observed bigint := (ev->>'date')::bigint;
    post bigint := (ev->>'post')::bigint;
    target bigint := (ev->>'origin_channel_id')::bigint;
    discussion bigint := (ev->>'group')::bigint;
    subscription channel_audience;
BEGIN
    IF kind NOT IN ('channel_thread','channel_comment','channel_reactions') THEN
        RETURN intake_before_audience(b,o,ev,capacity,live);
    END IF;
    IF observed IS NULL OR observed>extract(epoch FROM now())+300
       OR observed<=extract(epoch FROM now()-interval '30 days')
       OR (kind<>'channel_reactions' AND (discussion IS NULL OR discussion=target
           OR discussion::text !~ '^-100[0-9]{1,12}$' OR discussion::text ~ '^-1000+$')) THEN
        RETURN true;
    END IF;

    FOR subscription IN
        SELECT a.* FROM channel_bindings c JOIN memory_spaces m ON m.id=c.space_id
          JOIN channel_audience a ON a.space_id=c.space_id
          JOIN channel_examples p ON p.space_id=c.space_id AND p.message_id=post
        WHERE (m.bot_id,m.owner_id,c.channel_id,c.direct)=(b,o,target,live)
          AND observed>=extract(epoch FROM a.enabled_at) AND p.expires_at>now()
          AND (kind='channel_reactions' OR a.discussion_id IS NULL OR a.discussion_id=discussion)
        ORDER BY c.space_id FOR UPDATE OF c,a
    LOOP
        IF kind='channel_reactions' THEN
            -- Telegram delivers replacement snapshots, including removals.
            INSERT INTO audience_reaction_counts(space_id,post_id,update_id,observed_at,total)
                VALUES(subscription.space_id,post,(ev->>'update_id')::bigint,to_timestamp(observed),(sample->>'total')::integer)
                ON CONFLICT(space_id,post_id) DO UPDATE SET total=excluded.total,
                    observed_at=excluded.observed_at,update_id=excluded.update_id
                WHERE (excluded.observed_at,excluded.update_id)>
                      (audience_reaction_counts.observed_at,audience_reaction_counts.update_id);
            CONTINUE;
        END IF;

        -- Only Telegram's automatic forward of this exact archived post
        -- can establish the discussion group. Manual forwards are ignored.
        IF subscription.discussion_id IS NULL THEN
            UPDATE channel_audience SET discussion_id=discussion WHERE space_id=subscription.space_id;
        END IF;
        IF kind='channel_thread' OR (SELECT count(*) FROM audience_comments
                WHERE space_id=subscription.space_id AND post_id=post AND observed_at>now()-interval '30 days')>=100 THEN
            CONTINUE;
        END IF;
        INSERT INTO audience_comments(space_id,update_id,post_id,observed_at,topics,question,request,feedback)
            VALUES(subscription.space_id,(ev->>'update_id')::bigint,post,to_timestamp(observed),
                   ARRAY(SELECT jsonb_array_elements_text(sample->'topics')),
                   (sample->>'question')::boolean,(sample->>'request')::boolean,sample->>'feedback')
            ON CONFLICT DO NOTHING;
    END LOOP;
    RETURN true;
END $$;

CREATE FUNCTION audience_reactions(scope bigint,post_id bigint) RETURNS integer LANGUAGE sql STABLE STRICT AS $$
    SELECT r.total FROM audience_reaction_counts r
      WHERE r.space_id=$1 AND r.post_id=$2 AND r.observed_at>now()-interval '30 days'
$$;

-- Optional polls are installed separately. A vote is never counted as a
-- comment or a question. Raw poll option strings are not feedback tags.
CREATE FUNCTION audience_votes(scope bigint) RETURNS TABLE(topic text,votes bigint)
LANGUAGE plpgsql STABLE STRICT AS $$
BEGIN
    IF to_regprocedure('poll_topics(bigint)') IS NOT NULL AND EXISTS (SELECT FROM channel_audience WHERE space_id=scope) THEN
        RETURN QUERY SELECT p.topic,p.votes FROM poll_topics(scope) p WHERE p.votes>0;
    END IF;
END $$;

CREATE FUNCTION audience_topics(scope bigint)
RETURNS TABLE(topic text,mentions bigint,questions bigint,requests bigint,weight bigint)
LANGUAGE sql STABLE STRICT AS $$
    WITH per_post AS (
        SELECT tag,post_id,count(*) AS mentions,count(*) FILTER(WHERE question) AS questions,
               count(*) FILTER(WHERE request) AS requests,
               least(8,sum((1+question::integer+2*request::integer) *
                       CASE WHEN observed_at>now()-interval '7 days' THEN 2 ELSE 1 END)) AS score
          FROM audience_comments,unnest(topics) tag
          WHERE space_id=scope AND observed_at>now()-interval '30 days'
          GROUP BY tag,post_id
    ), signals AS (
        SELECT tag,mentions,questions,requests,score FROM per_post
        UNION ALL
        SELECT p.topic,0,0,0,least(p.votes,10) FROM audience_votes(scope) p
    )
    SELECT tag,sum(mentions)::bigint,sum(questions)::bigint,sum(requests)::bigint,sum(score)::bigint
      FROM signals GROUP BY tag ORDER BY sum(score) DESC,sum(requests) DESC,sum(questions) DESC,tag
$$;

-- A small ranking bonus among eligible facts. Interest alone cannot make
-- an unsupported, duplicate or stale item eligible for publication.
CREATE FUNCTION audience_match(scope bigint,body text) RETURNS integer LANGUAGE sql STABLE AS $$
    WITH lexicon(tag,pattern) AS (VALUES
        ('Облигации','облигац|офз|купон|бонд|bond|treasur'),
        ('Акции','акци|stock|equities|shares'),
        ('Дивиденды','дивиденд|dividend'),
        ('Налоги','налог|ндфл|вычет|иис|tax'),
        ('Ставка','ставк|фрс|инфляц|центробанк|цб|inflation|fomc|interest rate|federal reserve'),
        ('Риски','риск|стоп|просадк|убыт|risk|drawdown'),
        ('Фонды','фонд |фонды|фонда|фондов |etf|бпиф|паев|fund'),
        ('Валюта','валют|доллар|юан|рубл|евро|usd|forex|dollar'),
        ('Криптовалюты','крипт|битко|btc|эфир|eth|bitcoin|crypto'),
        ('Нефть','нефт|brent|wti|oil'),
        ('Комиссии','комисси|тариф|спред|fee'),
        ('Обучение','урок|нович|обуч|викторин|учеб|практик|lesson')
    )
    SELECT COALESCE(max(least(5,1+(t.weight-1)/2)),0)::integer FROM audience_topics(scope) t
      JOIN lexicon l ON l.tag=t.topic
      WHERE owner_lower(left(body,8192)) ~ ('(^|[^а-яa-z])('||l.pattern||')')
$$;

-- Repeated messages under a single article cannot change the voice.
-- These short suggestions are written here, never by a reader.
CREATE FUNCTION audience_feedback(scope bigint) RETURNS TABLE(code text,mentions bigint,advice text)
LANGUAGE sql STABLE STRICT AS $$
    SELECT feedback,count(*),CASE feedback
        WHEN 'source' THEN 'Покажи, откуда взят ключевой факт и как проверить расчёт.'
        WHEN 'example' THEN 'Поясни мысль на конкретном примере.'
        WHEN 'plain' THEN 'Объясни главный термин простыми словами.'
        WHEN 'short' THEN 'Сократи вступление и оставь один главный вывод.'
        WHEN 'lively' THEN 'Начни с живой ситуации, убери канцелярские обороты.'
    END
      FROM audience_comments WHERE space_id=scope AND feedback IS NOT NULL AND observed_at>now()-interval '30 days'
      GROUP BY feedback HAVING count(DISTINCT post_id)>=2
      ORDER BY count(*) DESC,max(observed_at) DESC,feedback
$$;

ALTER FUNCTION channel_examples_context(bigint,text) RENAME TO examples_before_audience;
CREATE FUNCTION channel_examples_context(scope bigint,line text) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT examples_before_audience(scope,line)||COALESCE((
        SELECT jsonb_build_object('audience',jsonb_agg(to_jsonb(t) ORDER BY weight DESC,topic))
          FROM (SELECT * FROM audience_topics(scope) LIMIT 5) t HAVING count(*)>0
    ),'{}'::jsonb)||COALESCE((
        SELECT jsonb_build_object('audience_guidance',jsonb_agg(to_jsonb(g)))
          FROM (SELECT * FROM audience_feedback(scope) LIMIT 2) g HAVING count(*)>0
    ),'{}'::jsonb)
$$;

CREATE FUNCTION audience_key(label text,op text,c channel_bindings) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('action','channel_nav','text',label,'selection',
        jsonb_build_object('op',op,'binding',c.bound_by,'version',c.changed_by))
$$;

ALTER FUNCTION channel_page(bigint,text) RENAME TO page_before_audience;
CREATE FUNCTION channel_page(scope bigint,body text) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    page jsonb := page_before_audience(scope,body);
    c channel_bindings;
BEGIN
    SELECT * INTO c FROM channel_bindings WHERE space_id=scope AND bound_by IS NOT NULL;
    IF FOUND THEN
        page := jsonb_insert(page,'{buttons,2}',audience_key('💬 Аудитория','audience',c));
    END IF;
    RETURN page;
END $$;

CREATE FUNCTION audience_page(c channel_bindings) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    a channel_audience;
    title text := format(E'💬 **Аудитория** · %s\n',c.channel_id);
    detail text;
    ranking text;
    guidance text;
    reactions text;
    action jsonb;
BEGIN
    SELECT * INTO a FROM channel_audience WHERE space_id=c.space_id;
    IF NOT FOUND THEN
        detail := E'Аналитика выключена.\n\nМогу учитывать прямые ответы под постами, счётчики реакций и голоса '
            'за темы. Сводка за 30 дней поможет выбирать новые сюжеты и попадёт в контекст идей для канала. '
            'Тексты комментариев и данные читателей не сохраняю.\n\nДобавь бота в группу обсуждений с доступом '
            'к сообщениям. Определю её по автоматической пересылке из канала. Для реакций нужны права администратора канала.';
        action := audience_key('Учитывать отклик','audience_on',c);
    ELSE
        SELECT format(E'За 30 дней · комментариев %s, вопросов %s, просьб %s.\n',
            count(*),count(*) FILTER(WHERE question),count(*) FILTER(WHERE request)) INTO detail
            FROM audience_comments WHERE space_id=c.space_id AND observed_at>now()-interval '30 days';
        SELECT format('Реакций %s · постов со счётчиками %s.',sum(total),count(*))||
            CASE WHEN sum(total)>0 THEN format(' Больше всего у поста №%s.',
                (array_agg(post_id ORDER BY total DESC,observed_at DESC,post_id DESC))[1]) ELSE '' END INTO reactions
            FROM audience_reaction_counts WHERE space_id=c.space_id AND observed_at>now()-interval '30 days' HAVING count(*)>0;
        SELECT string_agg(format('• %s · упоминаний %s, вопросов %s, просьб %s, голосов %s',
                  t.topic,t.mentions,t.questions,t.requests,COALESCE(v.votes,0)),E'\n' ORDER BY t.weight DESC,t.topic)
          INTO ranking FROM (SELECT * FROM audience_topics(c.space_id) LIMIT 5) t LEFT JOIN audience_votes(c.space_id) v USING(topic);
        SELECT string_agg(format('• %s (%s)',advice,mentions),E'\n') INTO guidance
          FROM (SELECT * FROM audience_feedback(c.space_id) LIMIT 2) g;
        detail := CASE WHEN a.discussion_id IS NULL THEN E'Ожидаю автоматическую пересылку в группу обсуждений.\n'
                  ELSE format(E'Группа обсуждений · %s\n',a.discussion_id) END
            ||detail||COALESCE(reactions,'Нет данных о реакциях.')||E'\n\n'
            ||COALESCE(E'**Темы для следующих выпусков**\n'||ranking,'Пока нет узнаваемых тем. Проверь доступ к новым комментариям.')
            ||COALESCE(E'\n\n**Что стоит изменить по повторным замечаниям**\n'||guidance,'')
            ||E'\n\nУчитываю до 100 прямых ответов на пост. Темы определяю по словам. Реакции показывают активность, '
            'а не оценку материала. Отключение удалит сводку и счётчики.';
        action := audience_key('Отключить и очистить','audience_off',c);
    END IF;
    RETURN jsonb_build_object('text',title||detail,'buttons',jsonb_build_array(action,channel_key('⬅️ Назад','status')));
END $$;

ALTER FUNCTION channel_target(updates,bigint,boolean,boolean) RENAME TO target_before_audience;
CREATE FUNCTION channel_target(src updates,jid bigint,live boolean,can_publish boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    line text := btrim(src.event->>'text');
    c channel_bindings;
    desired bigint;
BEGIN
    IF src.event->>'kind'='callback' THEN
        SELECT CASE k.selection->>'op' WHEN 'audience' THEN '/channel audience'
                   WHEN 'audience_on' THEN '/channel audience on' WHEN 'audience_off' THEN '/channel audience off' END
          INTO line FROM buttons k JOIN topics t ON t.current_menu=k.job_id
          JOIN jobs j ON j.id=k.job_id JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
          JOIN channel_bindings a ON a.space_id=u.memory_id AND a.bound_by::text=k.selection->>'binding'
            AND a.changed_by::text=k.selection->>'version'
          WHERE k.reserved_by=jid AND k.token::text=src.event->>'button' AND k.used_at IS NULL
            AND k.job_id=(src.event->>'message_id')::bigint AND k.expires_at>clock_timestamp()
            AND k.action='channel_nav' AND (u.memory_id,u.memory_generation)=(src.memory_id,src.memory_generation)
            AND (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id) FOR UPDATE OF a;
    END IF;
    IF line IS NULL OR line !~ '^/channel audience( |$)' OR src.event ? 'assistant_action'
       OR src.event->>'kind' NOT IN ('text','callback') THEN
        RETURN target_before_audience(src,jid,live,can_publish);
    END IF;

    SELECT * INTO c FROM channel_bindings WHERE space_id=src.memory_id AND direct=live AND channel_id IS NOT NULL
      AND bound_by<jid FOR UPDATE;
    IF NOT FOUND THEN
        RETURN '{"text":"Сначала подключи свой канал через /channel connect в этой теме."}';
    END IF;
    IF line='/channel audience' THEN
        RETURN audience_page(c);
    END IF;
    IF c.changed_by>jid THEN
        RETURN '{"text":"Настройка устарела. Проверь /channel audience."}';
    END IF;

    IF line='/channel audience off' THEN
        DELETE FROM channel_audience WHERE space_id=c.space_id;
    ELSIF line='/channel audience on' THEN
        INSERT INTO channel_audience(space_id) VALUES(c.space_id) ON CONFLICT DO NOTHING;
    ELSIF line ~ '^/channel audience -100[0-9]{1,12}$' AND line !~ ' -1000+$'
          AND split_part(line,' ',3)<>c.channel_id::text THEN
        desired := split_part(line,' ',3)::bigint;
        DELETE FROM channel_audience WHERE space_id=c.space_id AND discussion_id IS DISTINCT FROM desired;
        INSERT INTO channel_audience(space_id,discussion_id) VALUES(c.space_id,desired) ON CONFLICT DO NOTHING;
    ELSE
        RETURN '{"text":"Открой /channel audience. Для привязки вручную укажи числовой ID группы обсуждений после команды."}';
    END IF;
    UPDATE channel_bindings SET changed_by=jid WHERE space_id=c.space_id RETURNING * INTO c;
    RETURN audience_page(c);
END $$;

INSERT INTO atlas_migrations(version) VALUES(99);
\endif
COMMIT;
