-- Only the isolated, disposable database from tests/compose.yaml.
DO $$ BEGIN
    IF current_database()<>'atlas_test' OR current_user<>'atlas_test' THEN
        RAISE EXCEPTION 'expected disposable test database';
    END IF;
END $$;
CREATE SCHEMA upgrade_fixture;
SET search_path=upgrade_fixture;

\ir ../migrations/telegram/001_inbox.sql
\ir ../migrations/telegram/002_dialog.sql
\ir ../migrations/telegram/003_modules.sql
\ir ../migrations/telegram/004_profile_versions.sql
\ir ../migrations/telegram/005_key_wait.sql

INSERT INTO owners VALUES (10,20,20);
INSERT INTO chat_profiles(bot_id,owner_id,profile)
    VALUES (10,20,'{"name":"old","base_url":"https://api.openai.com/v1","model":"previous",
                    "protocol":"responses","secret_ref":"fixture-default"}');

SELECT enqueue(10,20,'{"topic_id":5,"kind":"text","update_id":100,"text":"fixture"}',100);
\ir ../migrations/telegram/006_providers.sql

SELECT enqueue(10,20,'{"topic_id":5,"kind":"text","update_id":101,"text":"fixture"}',100);
\ir ../migrations/telegram/007_memory.sql
\ir ../migrations/telegram/008_materials.sql
\ir ../migrations/telegram/009_schedules.sql
\ir ../migrations/telegram/010_notifications.sql
INSERT INTO schedule_settings(bot_id,owner_id,zone,daily_limit,quiet_from,quiet_to)
    VALUES (10,20,'UTC',1,'22:00','08:00');
INSERT INTO schedules(bot_id,owner_id,topic_id,kind,zone,message,next_at,held_at,resume_at)
    VALUES(10,20,5,'once','UTC','synthetic',now(),now(),now()+interval '1 day');
\ir ../migrations/telegram/011_initiatives.sql
\ir ../migrations/telegram/012_automations.sql
\ir ../migrations/telegram/013_mcp_connections.sql
\ir ../migrations/telegram/014_notifications.sql
\ir ../migrations/telegram/015_office.sql
\ir ../migrations/telegram/016_editorial.sql
\ir ../migrations/telegram/017_news.sql
\ir ../migrations/telegram/018_publication.sql
\ir ../migrations/telegram/019_learning.sql
\ir ../migrations/telegram/020_running.sql
\ir ../migrations/telegram/021_controls.sql
\ir ../migrations/telegram/022_market.sql
\ir ../migrations/telegram/023_signals.sql
\ir ../migrations/telegram/024_simulation.sql
\ir ../migrations/telegram/025_paper.sql
\ir ../migrations/telegram/026_status.sql
\ir ../migrations/telegram/027_walt.sql
\ir ../migrations/telegram/028_walt_execution.sql
\ir ../migrations/telegram/029_walt_protection.sql
\ir ../migrations/telegram/030_release.sql
\ir ../migrations/telegram/031_conversation.sql
\ir ../migrations/telegram/032_initiative.sql
\ir ../migrations/telegram/033_project_review.sql

-- Save the channel decision in the last released schema, including the
-- old auto preference. Upgrading cannot grant live auto publication.
DO $$
DECLARE
    sid bigint := (SELECT memory_id FROM updates WHERE update_id=101);
    jid bigint := (SELECT id FROM jobs WHERE update_id=101);
    observation bigint;
BEGIN
    INSERT INTO action_policies(bot_id,owner_id,board,calendar,channel)
        VALUES(10,20,false,true,false);
    INSERT INTO channel_policies(space_id,channel_id,mode) VALUES(sid,-10012345,'auto');
    INSERT INTO news_observations(job_id,space_id,source_id,recheck,address,kind,terms,event_key,
        primary_url,title,fact,lexemes,published_at,checked_at)
        VALUES(jid,sid,1,false,'fixture','api','test','event','https://example.org','News','Fact','{}',now(),now())
        RETURNING id INTO observation;
    INSERT INTO post_versions(id,space_id,channel_id,revision,topic,root_id,version,origin,zone,
        release_at,observation_id,body,caption,theme,image,state)
        VALUES(jid,sid,-10012345,1,'test',jid,1,'manual','UTC',now()+interval '1 hour',observation,
               'Fact','Fact','cover',decode('89504e470d0a1a0a','hex'),'approved');
    INSERT INTO post_decisions(version_id,job_id,automatic,channel_id,release_at,caption_hash,image_hash)
        SELECT jid,jid,false,channel_id,release_at,sha256(convert_to(caption,'UTF8')),sha256(image) FROM post_versions;
END $$;
\ir ../migrations/telegram/apply.sql
\ir ../migrations/telegram/apply.sql

DO $$
BEGIN
    IF EXISTS (SELECT FROM schedule_settings s WHERE to_jsonb(s) ? 'daily_limit') OR
        NOT EXISTS (SELECT FROM schedule_settings WHERE quiet_from='22:00' AND quiet_to='08:00') OR
        NOT EXISTS (SELECT FROM schedules WHERE enabled AND held_at IS NOT NULL AND resume_at<=now()) THEN
        RAISE EXCEPTION 'upgrade did not release quotas or preserve quiet hours';
    END IF;
    IF (SELECT count(*) FROM provider_profiles)<>1 OR
       NOT EXISTS (SELECT FROM action_policies WHERE bot_id=10 AND owner_id=20
                   AND NOT board AND calendar AND NOT channel AND NOT paused) OR
       EXISTS (SELECT FROM channel_policies WHERE auto_grant IS NOT NULL) OR EXISTS (SELECT FROM idea_boards) OR
       NOT EXISTS (SELECT FROM post_versions v JOIN post_decisions d ON v.id=d.version_id
           WHERE v.state='approved' AND NOT d.automatic AND v.release_at=d.release_at
             AND d.image_hash=sha256(v.image) AND d.caption_hash=sha256(convert_to(v.caption,'UTF8'))) OR
       provider_for_task(10,20,'chat')->>'model' IS DISTINCT FROM 'previous' OR
       provider_for_task(10,20,'images') IS NOT NULL OR
       (SELECT count(*) FROM jobs WHERE state='queued')<>2 OR
       (SELECT profile_revision FROM updates WHERE update_id=100) IS DISTINCT FROM 1 OR
       (SELECT profile_revision FROM updates WHERE update_id=101) IS DISTINCT FROM 2 OR
       (SELECT memory_id FROM updates WHERE update_id=101) IS NULL OR
       EXISTS(SELECT FROM memory_turns) THEN
        RAISE EXCEPTION 'upgrade did not preserve the route, queue and memory boundaries';
    END IF;
END $$;
\echo 'upgrade: saved provider, existing queue, isolated memory and replay ok'

-- The two restored jobs fill the ordinary lane. A diagnostic must still be
-- accepted and can be taken over if the fast worker dies after claiming it.
DO $$
DECLARE
    event jsonb := '{"kind":"text","text":"/status","update_id":102,"topic_id":5}';
    picked record;
    retry record;
BEGIN
    IF NOT enqueue(10,20,event,2) THEN
        RAISE EXCEPTION 'full ordinary lane blocked diagnostics';
    END IF;
    IF enqueue(10,20,event,2) THEN
        RAISE EXCEPTION 'diagnostic was queued twice';
    END IF;

    SELECT * INTO STRICT picked FROM claim_job(10,20,true,5,2);
    UPDATE jobs SET lease_until=now()-interval '5 seconds' WHERE id=picked.job_id;
    SELECT * INTO STRICT retry FROM claim_job(10,20,false,5,2);
    IF retry.generation<>2 OR retry.job_id<>picked.job_id OR retry.payload->>'text' IS DISTINCT FROM '/status' THEN
        RAISE EXCEPTION 'lost diagnostic after lease expiry';
    END IF;
    IF finish_status(10,20,picked.job_id,picked.generation) OR finish_status(10,21,retry.job_id,retry.generation) THEN
        RAISE EXCEPTION 'stale attempt or wrong owner accepted';
    END IF;
    IF NOT finish_status(10,20,retry.job_id,retry.generation) THEN
        RAISE EXCEPTION 'new worker could not finish diagnostic';
    END IF;

    IF (SELECT count(*) FROM outbox WHERE kind='local.sendMessage' AND job_id=retry.job_id)<>1 OR
       (SELECT count(*) FROM jobs WHERE state='queued')<>2 THEN
        RAISE EXCEPTION 'diagnostic affected unrelated jobs or duplicated its answer';
    END IF;
END $$;
\echo 'status: full queue, expired lease, wrong owner and single recovery ok'

-- Intake must record the stop without a worker, active model or free
-- ordinary queue slot. A subsequent stop invalidates the first resume ID.
DO $$
DECLARE
    stop jsonb := '{"kind":"text","text":"/walt halt","update_id":103,"topic_id":5}';
    original bigint;
BEGIN
    INSERT INTO walt_settings(space_id,mode,trading) SELECT memory_id,'confirm',true FROM updates WHERE update_id=101;
    IF NOT enqueue(10,20,stop,2) THEN
        RAISE EXCEPTION 'full ordinary lane blocked emergency stop';
    END IF;
    SELECT job_id INTO STRICT original FROM walt_halts WHERE bot_id=10 AND owner_id=20;
    IF enqueue(10,20,stop,2) OR EXISTS (SELECT FROM walt_settings WHERE mode<>'readonly')
       OR (SELECT count(*) FROM outbox WHERE job_id=original AND kind='local.sendMessage')<>1
       OR (SELECT count(*) FROM jobs WHERE state='queued')<>2 THEN
        RAISE EXCEPTION 'stop did not fence entries and send exactly one notice';
    END IF;
    IF NOT enqueue(10,20,stop||'{"update_id":104}'::jsonb,2) THEN
        RAISE EXCEPTION 'next stop not accepted';
    END IF;
    IF NOT EXISTS (SELECT FROM walt_halts WHERE bot_id=10 AND owner_id=20 AND job_id>original AND resumed_by IS NULL) THEN
        RAISE EXCEPTION 'earlier release ID is still active';
    END IF;
END $$;
\echo 'walt: intake stop with workers offline and full ordinary lane, replay and supersession ok'

-- A02. A chat change while a lesson is queued must not change its route.
DO $$
DECLARE
    profile uuid := (SELECT id FROM provider_profiles WHERE bot_id=10 AND owner_id=20);
    pinned jsonb;
BEGIN
    INSERT INTO provider_routes VALUES(10,20,'lessons',profile);
    IF NOT enqueue(10,20,'{"topic_id":5,"kind":"text","update_id":105,"text":"/study example"}',100) THEN
        RAISE EXCEPTION 'lesson admission failed';
    END IF;
    UPDATE provider_profiles SET version=version+1,settings=settings||'{"model":"later"}'::jsonb WHERE id=profile;
    PERFORM sync_chat_profile(10,20);
    SELECT active_task_profiles(u)->'lessons' INTO pinned FROM updates u WHERE update_id=105;
    IF pinned->>'model' IS DISTINCT FROM 'previous' OR provider_for_task(10,20,'chat')->>'model' IS DISTINCT FROM 'later'
       OR pinned->>'version' IS NOT DISTINCT FROM provider_for_task(10,20,'lessons')->>'version' THEN
        RAISE EXCEPTION 'admitted lesson moved to a later profile';
    END IF;
    UPDATE provider_profiles SET enabled=false WHERE id=profile;
    IF EXISTS (SELECT FROM updates u WHERE update_id=105 AND active_task_profiles(u) ? 'lessons') THEN
        RAISE EXCEPTION 'disabled model still available to pending job';
    END IF;
END $$;
\echo 'A02: lesson retained its original model and respected revocation'
