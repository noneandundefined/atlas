BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=64) AS installed \gset
\if :installed
\else

CREATE TABLE market_news_watch (
    space_id bigint PRIMARY KEY REFERENCES memory_spaces ON DELETE CASCADE,
    enabled boolean NOT NULL DEFAULT false,
    next_at timestamptz NOT NULL DEFAULT now(),
    pending bigint REFERENCES jobs,
    last_checked timestamptz,
    last_sent timestamptz,
    outcome text
);

CREATE TABLE news_seen (
    space_id bigint REFERENCES market_news_watch ON DELETE CASCADE,
    signature text NOT NULL CHECK (length(signature) BETWEEN 1 AND 128),
    expires_at timestamptz NOT NULL,
    headline text,
    PRIMARY KEY (space_id,signature)
);

CREATE FUNCTION reset_market_news() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM market_news_watch WHERE space_id=NEW.id;
    RETURN NEW;
END $$;
CREATE TRIGGER reset_market_news AFTER UPDATE OF generation ON memory_spaces
    FOR EACH ROW WHEN (NEW.generation<>OLD.generation) EXECUTE FUNCTION reset_market_news();

CREATE FUNCTION clear_web_sources() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.event := NEW.event-'web_sources';
    RETURN NEW;
END $$;
CREATE TRIGGER clear_web_sources BEFORE UPDATE OF event ON updates
    FOR EACH ROW WHEN (NEW.event ? 'web_sources' AND NOT NEW.event ? 'text')
    EXECUTE FUNCTION clear_web_sources();

ALTER FUNCTION assistant_context(bigint,bigint,bigint,integer) RENAME TO context_before_web;
CREATE FUNCTION assistant_context(b bigint,o bigint,jid bigint,attempt_no integer)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN ctx='{}' THEN ctx ELSE ctx||jsonb_build_object(
        'web',jsonb_build_object('search',true,'read_https',true,'now_utc',now(),
          'market_alerts',COALESCE(w.enabled,false),'last_check',w.last_checked,'last_result',w.outcome)) END
    FROM (SELECT context_before_web(b,o,jid,attempt_no) ctx) q
    JOIN jobs j ON j.id=jid AND j.bot_id=b JOIN updates u USING(bot_id,update_id)
    LEFT JOIN market_news_watch w ON w.space_id=u.memory_id WHERE u.owner_id=o
$$;

ALTER FUNCTION assistant_decide(bigint,bigint,bigint,integer,jsonb) RENAME TO decide_before_web;
CREATE FUNCTION assistant_decide(b bigint,o bigint,jid bigint,attempt_no integer,request jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    op text := request#>>'{intent,action}';
    scope bigint;
    result jsonb;
    notice text;
    watch market_news_watch;
BEGIN
    IF op IN ('market_news_on','market_news_off','market_news_status') THEN
        IF (request->'intent')-'action'<>'{}' THEN
            RETURN '{"invalid":true}';
        END IF;
        SELECT m.id INTO scope FROM jobs j JOIN updates u USING(bot_id,update_id)
          JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
          WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o FOR UPDATE OF m;
        IF NOT FOUND THEN
            RETURN '{"blocked":true}';
        END IF;
        SELECT * INTO watch FROM market_news_watch WHERE space_id=scope;
        notice := CASE
            WHEN op='market_news_off' THEN '🔕 Мониторинг новостей в этом проекте выключен.'
            WHEN op='market_news_status' AND NOT COALESCE(watch.enabled,false)
              THEN '🔕 Мониторинг выключен. Напиши «Присылай важные новости рынка».'
            ELSE E'🔔 Проверяю новости каждые 30 минут. Пришлю только свежие важные события с независимым освещением, реакцией и ссылками. При отсутствии подтверждений промолчу.\n\nЧтобы остановить, напиши «Отключи новости».'
            END;
        IF op='market_news_status' AND watch.last_checked IS NOT NULL THEN
            notice := notice||E'\n\nПоследняя проверка '||to_char(watch.last_checked AT TIME ZONE 'UTC','DD.MM HH24:MI')||' UTC. '||
              CASE watch.outcome WHEN 'sent' THEN 'Новость отобрана.' WHEN 'error' THEN 'Часть проверки не удалась.'
                ELSE 'Новых подтверждённых событий для уведомления нет.' END;
        END IF;
        request := jsonb_set(request,'{intent}',jsonb_build_object('action','answer','text',notice));
    END IF;
    result := decide_before_web(b,o,jid,attempt_no,request);
    IF result ? 'invalid' OR result ? 'blocked' THEN
        RETURN result;
    END IF;
    IF op IN ('market_news_on','market_news_off') THEN
        INSERT INTO market_news_watch(space_id,enabled) VALUES(scope,op='market_news_on')
        ON CONFLICT(space_id) DO UPDATE SET enabled=excluded.enabled,
            pending=CASE WHEN excluded.enabled THEN market_news_watch.pending END,
            next_at=CASE WHEN market_news_watch.enabled THEN market_news_watch.next_at ELSE now() END;
    ELSIF op='silent' THEN
        UPDATE market_news_watch w SET enabled=false,pending=NULL FROM jobs j JOIN updates u USING(bot_id,update_id)
          WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND w.space_id=u.memory_id;
    END IF;
    IF jsonb_typeof(request->'web_sources')='array' AND op IN ('answer','draft','photo_post') THEN
        UPDATE updates u SET event=u.event||jsonb_build_object('web_sources',request->'web_sources','web_checked',now())
          FROM jobs j WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND (j.bot_id,j.update_id)=(u.bot_id,u.update_id);
    END IF;
    RETURN result;
END $$;

CREATE FUNCTION news_allowed(scope bigint,stamp timestamptz) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT FROM market_news_watch w JOIN memory_spaces m ON m.id=w.space_id
      JOIN topics t USING(bot_id,owner_id,topic_id,project)
      JOIN chat_profiles c USING(bot_id,owner_id) LEFT JOIN schedule_settings z USING(bot_id,owner_id)
      WHERE m.id=scope AND w.enabled AND c.profile->>'id'=m.provider_id::text
        AND (z.bot_id IS NULL OR quiet_end(z,stamp)<=stamp)
        AND NOT EXISTS (SELECT FROM action_policies a WHERE a.bot_id=m.bot_id AND a.owner_id=m.owner_id AND a.paused)
        AND NOT EXISTS (SELECT FROM prompts WHERE job_id=t.current_menu AND expires_at>stamp))
$$;

CREATE FUNCTION market_news_delivery_allowed(src updates) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT FROM memory_spaces m JOIN market_news_watch w ON w.space_id=m.id
      JOIN chat_profiles c USING(bot_id,owner_id)
      WHERE m.id=src.memory_id AND m.generation=src.memory_generation
        AND (m.bot_id,m.owner_id)=(src.bot_id,src.owner_id) AND c.revision=src.profile_revision
        AND w.last_sent=(src.event->>'web_checked')::timestamptz
        AND w.last_sent>now()-interval '30 minutes' AND news_allowed(m.id,now()))
$$;

ALTER FUNCTION schedule_tick(bigint,bigint,timestamptz,integer) RENAME TO tick_before_web;
CREATE FUNCTION schedule_tick(b bigint,o bigint,stamp timestamptz,capacity integer)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
    total integer := tick_before_web(b,o,stamp,capacity);
    m memory_spaces;
    incoming bigint;
BEGIN
    FOR m IN SELECT s.* FROM market_news_watch w JOIN memory_spaces s ON s.id=w.space_id
      WHERE s.bot_id=b AND s.owner_id=o AND w.enabled AND w.next_at<=stamp AND news_allowed(s.id,stamp)
        AND NOT EXISTS (SELECT FROM jobs WHERE id=w.pending AND state IN ('queued','retry_wait','running'))
      ORDER BY w.next_at FOR UPDATE OF w SKIP LOCKED LOOP
        BEGIN
            incoming := -nextval('scheduled_update_ids');
            IF enqueue(b,o,jsonb_build_object('kind','market_news_scan','topic_id',m.topic_id,
                'update_id',incoming,'observed',stamp),capacity) THEN
                UPDATE market_news_watch SET next_at=stamp+interval '30 minutes',
                  pending=(SELECT id FROM jobs WHERE bot_id=b AND update_id=incoming) WHERE space_id=m.id;
                total := total+1;
            END IF;
        EXCEPTION WHEN raise_exception THEN
            IF SQLERRM='queue_full' THEN EXIT; END IF;
            RAISE;
        END;
    END LOOP;
    RETURN total;
END $$;

-- Job lease, owner, project, profile and consent are checked before network work
-- and again in the same transaction that queues the private notification.
CREATE FUNCTION market_news_step(b bigint,o bigint,jid bigint,attempt_no integer,req jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    w market_news_watch;
    allowed boolean;
    sig text := req->>'event_key';
    charge jsonb := req->'usage';
    sent boolean := false;
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.state='running' AND j.attempt=attempt_no
        AND j.lease_until>now() AND u.event->>'kind'='market_news_scan' AND u.update_id<0 FOR UPDATE OF j,u;
    IF NOT FOUND THEN RETURN NULL; END IF;

    SELECT n.* INTO w FROM market_news_watch n JOIN memory_spaces m ON m.id=n.space_id
      JOIN chat_profiles c USING(bot_id,owner_id)
      WHERE n.pending=jid AND n.space_id=src.memory_id AND m.generation=src.memory_generation
        AND c.revision=src.profile_revision AND news_allowed(m.id,now()) FOR UPDATE OF n;
    allowed := FOUND;
    IF req->>'op'='check' THEN
        RETURN jsonb_build_object('allowed',allowed,'now',extract(epoch FROM now())::bigint,
           'seen',COALESCE((SELECT jsonb_agg(signature) FROM news_seen WHERE space_id=w.space_id AND expires_at>now()),'[]'),
           'recent',COALESCE((SELECT jsonb_agg(headline) FROM news_seen WHERE space_id=w.space_id
              AND expires_at>now() AND headline IS NOT NULL),'[]'));
    END IF;
    IF req->>'op' IS DISTINCT FROM 'finish' THEN RETURN NULL; END IF;
    IF charge IS NOT NULL THEN
        UPDATE model_usage SET input_tokens=(charge->>'input')::bigint,output_tokens=(charge->>'output')::bigint,
            cost_microusd=(charge->>'microusd')::bigint,estimated=(charge->>'estimated')::boolean
          WHERE job_id=jid AND attempt=attempt_no;
    END IF;
    IF allowed THEN
        -- Serialize the per-owner cooldown across topics and workers.
        PERFORM 1 FROM owners WHERE bot_id=b AND owner_id=o FOR UPDATE;
        DELETE FROM news_seen WHERE space_id=w.space_id AND expires_at<=now();
        IF sig IS NOT NULL AND length(sig) BETWEEN 1 AND 128 AND length(req->>'text') BETWEEN 1 AND 3900
           AND jsonb_array_length(req->'sources')>=3 AND (req->>'published')::bigint BETWEEN
               extract(epoch FROM now()-interval '6 hours') AND extract(epoch FROM now())
           AND NOT EXISTS (SELECT FROM news_seen WHERE space_id=w.space_id AND signature=sig)
           AND NOT EXISTS (SELECT FROM market_news_watch n JOIN memory_spaces m ON m.id=n.space_id
                WHERE m.bot_id=b AND m.owner_id=o AND n.last_sent>now()-interval '3 hours') THEN
            INSERT INTO news_seen VALUES(w.space_id,sig,now()+interval '72 hours',left(req->>'text',220));
            UPDATE updates SET event=event||jsonb_build_object('text',req->>'text','web_sources',req->'sources',
                'web_checked',now()),memory_data=true WHERE (bot_id,update_id)=(b,src.update_id);
            IF NOT finish_job(b,o,jid,attempt_no,jsonb_build_object('text',req->>'text'),1) THEN
                RAISE EXCEPTION 'market news receipt failed';
            END IF;
            sent := true;
        END IF;
        INSERT INTO news_seen(space_id,signature,expires_at)
          SELECT DISTINCT w.space_id,key,now()+interval '24 hours' FROM jsonb_array_elements_text(req->'seen') key
           WHERE length(key) BETWEEN 1 AND 128 ON CONFLICT DO NOTHING;
        UPDATE market_news_watch SET pending=NULL,last_checked=now(),
            last_sent=CASE WHEN sent THEN now() ELSE last_sent END,
            outcome=CASE WHEN sent THEN 'sent' WHEN req ? 'error' THEN 'error' ELSE 'quiet' END
          WHERE space_id=w.space_id;
    END IF;
    IF NOT sent THEN
        UPDATE jobs SET state='succeeded',reason='news_silent',lease_until=NULL WHERE id=jid;
    END IF;
    RETURN jsonb_build_object('finished',true);
END $$;

INSERT INTO atlas_migrations(version) VALUES(64);
\endif
COMMIT;
