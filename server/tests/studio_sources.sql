BEGIN;
SET LOCAL plpgsql.check_asserts=on;
SET LOCAL atlas.studio='on';

DO $$
DECLARE
    b constant bigint := 98110;
    o constant bigint := 98111;
    src updates;
    other updates;
    jid bigint;
    first_job bigint;
    observation bigint;
    snap jsonb;
    opts studio_settings;
    spec jsonb;
BEGIN
    IF current_database()<>'atlas_test' OR current_user<>'atlas_test' THEN
        RAISE EXCEPTION 'expected disposable test database';
    END IF;
    INSERT INTO owners VALUES(b,o,o);
    INSERT INTO provider_profiles(bot_id,owner_id,settings)
        VALUES(b,o,'{"name":"demo","model":"test","protocol":"responses","base_url":"https://example.org","secret_ref":"fixture"}');
    INSERT INTO provider_routes SELECT bot_id,owner_id,'chat',id FROM provider_profiles WHERE bot_id=b;
    PERFORM sync_chat_profile(b,o);
    PERFORM enqueue(b,o,'{"topic_id":3,"kind":"document","file_id":"fixture","message_id":801,"update_id":1,"text":"учебные операции"}',100);
    UPDATE jobs SET state='succeeded' WHERE bot_id=b AND update_id=1 RETURNING id INTO first_job;
    PERFORM enqueue(b,o,'{"topic_id":3,"kind":"text","update_id":2,"text":"Сделай из этого ролик","reply_to":801,"reply_from":98111}',100);
    SELECT * INTO STRICT src FROM updates WHERE bot_id=b AND update_id=2;
    SELECT id INTO STRICT jid FROM jobs WHERE bot_id=b AND update_id=2;
    INSERT INTO materials(job_id,space_id,caption,facts)
        VALUES(first_job,src.memory_id,'учебные операции','[{"text":"5 побед по 120 ₽, 2 потери по 180 ₽"}]');
    snap := studio_source(src,jid,NULL);
    ASSERT snap->>'kind'='material' AND snap->>'ref'='801';
    PERFORM studio_menu(src,jid,false);
    SELECT * INTO STRICT opts FROM studio_settings WHERE space_id=src.memory_id;
    SELECT brief INTO STRICT spec FROM studio_versions WHERE id=jid;
    ASSERT spec->'inputs'='{"wins":5,"losses":2,"gain_minor":12000,"loss_minor":18000}';
    ASSERT (SELECT NOT source ? 'topic' AND source->>'sha256'=snap->>'sha256' FROM studio_projects WHERE space_id=src.memory_id);
    ASSERT studio_brief('ledger 2 3 2 1000000',opts) IS NULL;
    ASSERT studio_brief('5 побед по 120 ₽, 2 потери по 180 ₽. Отправь в канал',opts) IS NULL;
    ASSERT studio_brief('16 секунд про 20 удвоений рубля',opts)#>>'{inputs,steps}'='20';
    ASSERT studio_brief('21 удвоение рубля',opts) IS NULL;
    ASSERT studio_brief('два удвоения рубля',opts)#>>'{inputs,steps}'='2';
    ASSERT studio_brief('5 удвоений или 7 удвоений',opts) IS NULL;
    ASSERT studio_brief('ролик на 11 секунд или 15 секунд про сделки',opts) IS NULL;
    ASSERT studio_brief('пять сделок в плюс',opts) IS NULL;
    ASSERT studio_brief('ролик про 7 сделок из 10 в плюс, учебный пример',opts)->>'mechanic'='scales';
    ASSERT studio_brief('Сделай короткий ролик про то, как я мог закрыть семь сделок из десяти в плюс и всё равно потерять деньги. Без диктора, чтобы было понятно без звука. Пример придумай сам.',opts)->>'audio'='music';
    PERFORM enqueue(b,o,'{"topic_id":4,"kind":"text","update_id":3,"text":"Сделай из этого ролик","reply_to":801,"reply_from":98111}',100);
    SELECT * INTO STRICT other FROM updates WHERE bot_id=b AND update_id=3;
    ASSERT studio_source(other,jid,NULL) IS NULL;
    src.event := src.event-'reply_to'-'reply_from';
    ASSERT studio_source(src,jid,'material')->>'kind'='material';
    UPDATE materials SET expires_at=now()-interval '1 second' WHERE job_id=first_job;
    ASSERT studio_source(src,jid,'material') IS NULL;
    INSERT INTO lesson_views(space_id,job_id,content) VALUES(src.memory_id,first_job,'{"command":"20 удвоений рубля"}');
    ASSERT studio_source(src,jid,'lesson')->>'kind'='lesson';
    INSERT INTO editorial_profiles(space_id) VALUES(src.memory_id) ON CONFLICT DO NOTHING;
    INSERT INTO editorial_materials(space_id,kind,content,feed_kind)
        VALUES(src.memory_id,'source','https://example.org/news','rss');
    INSERT INTO news_observations(job_id,space_id,source_id,recheck,address,kind,terms,event_key,primary_url,title,fact,
                                  lexemes,published_at,checked_at)
        VALUES(first_job,src.memory_id,1,false,'local','rss','demo','example','https://example.org/news','demo',
               'ledger 2 1000 2 500','{}',now(),now()) RETURNING id INTO observation;
    ASSERT studio_source(src,jid,'news')->>'kind'='news';
    INSERT INTO channel_policies(space_id,channel_id) VALUES(src.memory_id,-10099);
    INSERT INTO post_versions(id,space_id,channel_id,revision,topic,root_id,version,origin,zone,release_at,
                              observation_id,body,caption,theme,image)
        VALUES(first_job,src.memory_id,-10099,1,'test',first_job,1,'manual','UTC',now(),observation,
               'ledger 2 1000 2 500','test','cover',decode('89504e470d0a1a0a','hex'));
    ASSERT studio_source(src,jid,'post')->>'kind'='post';
    src.profile_revision := src.profile_revision+1;
    ASSERT studio_source(src,jid,'post') IS NULL;
    ASSERT studio_source(src,jid,'news') IS NULL;
    ASSERT studio_source(src,jid,'lesson') IS NULL;
END $$;
ROLLBACK;
