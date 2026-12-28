BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=65) AS installed \gset
\if :installed
\else

-- A later alert must not invalidate an earlier send waiting on Telegram.
-- Revoking a subscription still invalidates all its pending deliveries.
ALTER TABLE market_news_watch ADD COLUMN enabled_since timestamptz NOT NULL DEFAULT '-infinity';
ALTER TABLE news_seen ADD COLUMN evidence text[];

CREATE FUNCTION news_subscription_changed() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.enabled_since := now();
    RETURN NEW;
END $$;
CREATE TRIGGER news_subscription_changed BEFORE UPDATE OF enabled ON market_news_watch
    FOR EACH ROW WHEN (NEW.enabled AND NOT OLD.enabled) EXECUTE FUNCTION news_subscription_changed();

CREATE OR REPLACE FUNCTION market_news_delivery_allowed(src updates) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT FROM memory_spaces m JOIN market_news_watch w ON w.space_id=m.id
      JOIN chat_profiles c USING(bot_id,owner_id)
      WHERE m.id=src.memory_id AND m.generation=src.memory_generation
        AND (m.bot_id,m.owner_id,m.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
        AND c.revision=src.profile_revision AND news_allowed(m.id,now())
        AND (src.event->>'web_checked')::timestamptz>=w.enabled_since
        AND (src.event->>'web_checked')::timestamptz>now()-interval '30 minutes')
$$;

-- Each message needs its own (job_id, operation) for receipts, rate limits
-- and recovery. No child is exposed to a worker while the scan commits.
CREATE FUNCTION queue_market_news(src updates,scan bigint,story jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    incoming bigint := -nextval('scheduled_update_ids');
    delivery bigint;
    bound updates;
BEGIN
    INSERT INTO updates(bot_id,owner_id,topic_id,update_id,event,memory_data)
      VALUES(src.bot_id,src.owner_id,src.topic_id,incoming,jsonb_build_object(
        'kind','market_news_scan','topic_id',src.topic_id,'update_id',incoming,'scan_job',scan,
        'text',story->>'text','web_checked',now(),'web_sources',story->'sources'),true)
      RETURNING * INTO bound;
    IF (bound.memory_id,bound.memory_generation,bound.profile_revision) IS DISTINCT FROM
       (src.memory_id,src.memory_generation,src.profile_revision) THEN
        RAISE EXCEPTION 'market news scope changed';
    END IF;
    INSERT INTO jobs(bot_id,update_id,fast,state,reason,attempt,lease_until)
      VALUES(src.bot_id,incoming,false,'running','news_delivery',1,now()+interval '30 seconds')
      RETURNING id INTO delivery;
    IF NOT finish_job(src.bot_id,src.owner_id,delivery,1,jsonb_build_object('text',story->>'text'),1) THEN
        RAISE EXCEPTION 'market news receipt failed';
    END IF;
END $$;

CREATE OR REPLACE FUNCTION market_news_step(b bigint,o bigint,jid bigint,attempt_no integer,req jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    w market_news_watch;
    allowed boolean;
    charge jsonb := req->'usage';
    sent boolean := false;
    story jsonb;
    signatures text[];
    links text[];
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
           'recent',COALESCE((SELECT jsonb_agg(headline ORDER BY expires_at DESC) FROM news_seen
              WHERE space_id=w.space_id AND expires_at>now() AND headline IS NOT NULL),'[]'));
    END IF;
    IF req->>'op' IS DISTINCT FROM 'finish' THEN RETURN NULL; END IF;
    IF charge IS NOT NULL THEN
        UPDATE model_usage SET input_tokens=(charge->>'input')::bigint,output_tokens=(charge->>'output')::bigint,
            cost_microusd=(charge->>'microusd')::bigint,estimated=(charge->>'estimated')::boolean
          WHERE job_id=jid AND attempt=attempt_no;
    END IF;
    IF allowed THEN
        DELETE FROM news_seen WHERE space_id=w.space_id AND expires_at<=now();
        -- Concurrent scans can report the same public event in different topics.
        -- Compare only fingerprints across spaces, never their private context.
        PERFORM 1 FROM owners WHERE bot_id=b AND owner_id=o FOR UPDATE;
        FOR story IN SELECT value FROM jsonb_array_elements(CASE
            WHEN jsonb_typeof(req->'alerts')='array' THEN req->'alerts'
            WHEN req ? 'event_key' THEN jsonb_build_array(req)
            ELSE '[]' END)
        LOOP
            IF NOT COALESCE(story->>'event_key' ~ '^event:[a-f0-9]{64}$'
               AND length(story->>'text') BETWEEN 1 AND 3900
               AND jsonb_array_length(story->'sources')>=3 AND (story->>'published')::bigint BETWEEN
                   extract(epoch FROM now()-interval '6 hours') AND extract(epoch FROM now()),false) THEN
                CONTINUE;
            END IF;

            signatures := array_remove(ARRAY[story->>'event_key',story->>'headline_key',story->>'lead_key'],NULL);
            links := ARRAY(SELECT DISTINCT value FROM jsonb_array_elements_text(story->'source_keys'));
            -- Two shared articles can identify a reprint even if the model
            -- changed the event name. A single shared reference is insufficient.
            IF EXISTS (SELECT FROM news_seen s JOIN memory_spaces m ON m.id=s.space_id
                       WHERE m.bot_id=b AND m.owner_id=o AND s.expires_at>now()
                         AND (s.signature=ANY(signatures) OR (s.evidence && links AND
                             (SELECT count(*) FROM unnest(links) k WHERE k=ANY(s.evidence))>=2))) THEN
                CONTINUE;
            END IF;

            PERFORM queue_market_news(src,jid,story);
            INSERT INTO news_seen(space_id,signature,expires_at,headline,evidence)
              SELECT DISTINCT w.space_id,key,now()+interval '72 hours',
                 CASE WHEN key=story->>'event_key' THEN left(story->>'text',220) END,
                 CASE WHEN key=story->>'event_key' THEN links END
                FROM unnest(signatures) key;
            sent := true;
        END LOOP;
        INSERT INTO news_seen(space_id,signature,expires_at)
          SELECT DISTINCT w.space_id,key,now()+interval '24 hours' FROM jsonb_array_elements_text(req->'seen') key
           WHERE length(key) BETWEEN 1 AND 128 ON CONFLICT DO NOTHING;
        UPDATE market_news_watch SET pending=NULL,last_checked=now(),
            last_sent=CASE WHEN sent THEN now() ELSE last_sent END,
            outcome=CASE WHEN sent THEN 'sent' WHEN req ? 'error' THEN 'error' ELSE 'quiet' END
          WHERE space_id=w.space_id;
    END IF;
    UPDATE jobs SET state='succeeded',reason=CASE WHEN sent THEN 'news_sent' ELSE 'news_silent' END,
        lease_until=NULL WHERE id=jid;
    RETURN jsonb_build_object('finished',true);
END $$;

INSERT INTO atlas_migrations(version) VALUES(65);
\endif
COMMIT;
