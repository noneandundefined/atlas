-- Run exclusively against an empty, isolated PostgreSQL container with /sql
-- mounted read-only. Test the upgrade of existing content, not just a fresh DB.
\set ON_ERROR_STOP 1
BEGIN;
DO $$
BEGIN
    IF current_database()<>'atlas_server' OR EXISTS(SELECT FROM pg_tables WHERE schemaname='public') THEN
        RAISE EXCEPTION 'This check requires an empty test database';
    END IF;
END $$;
\i /sql/001_owner.sql
\i /sql/010_ai.sql
\i /sql/015_oidc.sql
\i /sql/030_market.sql
\i /sql/040_content.sql
\i /sql/050_media.sql
\i /sql/060_telegram_login.sql
\i /sql/070_model_types.sql
\i /sql/080_preferences.sql
\i /sql/081_trading_guard.sql
\i /sql/090_delivery_preferences.sql
\i /sql/100_rule_prompt.sql
\i /sql/101_course.sql
\i /sql/102_automatic_orders.sql
\i /sql/110_channel.sql
\i /sql/111_news.sql
\i /sql/120_post_entities.sql
\i /sql/130_chat_attachments.sql

INSERT INTO installation(owner_id,bot_id,demo) VALUES(1,2,false);
INSERT INTO posts(request_key,request_hash,source,snapshot,body,links,channels,status,demo)
    SELECT status,'test','custom','{}','Post','["https://example.test/a"]','["telegram"]',status,false
    FROM unnest(ARRAY['draft','review','scheduled','published']) status;

\i /sql/140_post_links.sql
\i /sql/150_studio_video.sql

DO $$
DECLARE
    article bigint;
    job_id bigint;
    request jsonb;
BEGIN
    ASSERT (SELECT content_telegram(p) FROM posts p WHERE status='draft') NOT LIKE '%https%';
    ASSERT (SELECT count(*) FROM posts p WHERE status<>'draft' AND content_telegram(p) LIKE '%https%')=3;
    ASSERT media_enqueue('missing','{"kind":"atlas"}') IS NULL;
    INSERT INTO models(model,capability) VALUES('muse-video-2.0-720p','video'),('deepseek-v4-pro','text');
    INSERT INTO assignments(task,model) VALUES('video','muse-video-2.0-720p'),('studio','deepseek-v4-pro');
    UPDATE media_settings SET youtube='UC'||repeat('a',22),auto_release=true;
    INSERT INTO news(title,summary,url,category,published_at,checked_at,demo,important)
        VALUES('Same','Same','https://example.test/one','markets',now(),now(),false,true) RETURNING id INTO article;
    request:=jsonb_build_object('kind','news','news_id',article,'style','report','seconds',12,'audio','speech');
    ASSERT studio_submit('wrongmode',request,true) IS NULL;
    job_id:=studio_submit('snapshot',request,false);
    ASSERT job_id IS NOT NULL AND studio_submit('snapshot',request,false)=job_id;
    ASSERT (SELECT spec->>'idea'='Same' AND NOT auto_release FROM media_jobs WHERE id=job_id);
    UPDATE media_jobs SET state='review',ready_at=now()-interval '49 hours',
        result='{"quality":{"ok":true},"video_model":"muse-video-2.0-720p","mechanic":"generated_video"}'
        WHERE id=job_id;
    ASSERT media_reserve() IS NULL;
    UPDATE media_jobs SET state='approved' WHERE id=job_id;
    ASSERT (media_reserve()->>'id')::bigint=job_id;
    UPDATE news SET withdrawn=true WHERE id=article;
    UPDATE media_jobs SET state='approved' WHERE id=job_id;
    ASSERT media_reserve() IS NULL;
    ASSERT (SELECT state FROM media_jobs WHERE id=job_id)='export_only';
    job_id:=media_enqueue('daily','{"kind":"atlas"}');
    ASSERT (SELECT NOT auto_release AND spec->>'video_model'='muse-video-2.0-720p' FROM media_jobs WHERE id=job_id);
END $$;
ROLLBACK;
\echo Studio news snapshots, manual approval and Telegram draft upgrade OK
