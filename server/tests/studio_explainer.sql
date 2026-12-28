BEGIN;
SET LOCAL plpgsql.check_asserts=on;
SET LOCAL atlas.studio='on';

DO $$
DECLARE
    message constant text := 'сделай шортс на 16сек с что такое инвестции и как на них зарабатывать';
    b constant bigint := 98120;
    o constant bigint := 98121;
    req jsonb;
    script jsonb;
    jid bigint;
    provider uuid;
BEGIN
    IF current_database()<>'atlas_test' OR current_user<>'atlas_test' THEN
        RAISE EXCEPTION 'expected disposable database';
    END IF;
    ASSERT studio_intent(message)=message;
    req := studio_topic(message,12);
    ASSERT req->>'subject'='investments' AND req->>'seconds'='16' AND req->>'audio'='speech';
    ASSERT studio_topic('Сделай шортс на 9 с про акции без звука',16)->>'audio'='silent';
    ASSERT studio_topic('Собери видео про облигации на 30 секунд без диктора',16)->>'subject'='bonds';
    ASSERT studio_topic('Сделай видео на 30 секунд про акции без диктора',16)->>'audio'='music';
    ASSERT studio_topic('Сними видео о том, как вулканы извергаются',16)->>'topic'='как вулканы извергаются';
    ASSERT studio_topic('Сделай шортс на 8сек про маскировку животных',16)->>'count'='2';
    ASSERT studio_topic('Сделай шортс на 7 секунд про звёзды',16) ? 'error';
    ASSERT studio_topic('Сделай ролик на 11 сек или 15сек про науку',16) ? 'error';
    ASSERT studio_topic('Сделай ролик на 16.5 сек про ледники',16) ? 'error';
    ASSERT studio_topic('Сделай шортс на 16 секунд про 20 удвоений рубля',16) IS NULL;
    ASSERT studio_topic('Сделай видео про 7 сделок из 10',16) IS NULL;
    ASSERT studio_topic('Сделай видео про мой кошелёк',16) ? 'error';
    ASSERT studio_topic('Сделай видео про https://example.com',16) ? 'error';
    ASSERT studio_topic('Сделай шортс про инвестиции в недвижимость',16)->>'subject' IS NULL;
    ASSERT studio_topic('ledger 7 10000 3 30000',16) IS NULL;
    ASSERT studio_topic('status',16) IS NULL;

    INSERT INTO owners VALUES(b,o,o);
    INSERT INTO provider_profiles(bot_id,owner_id,settings)
        VALUES(b,o,'{"name":"demo","model":"test","protocol":"responses","base_url":"https://example.org","secret_ref":"fixture"}')
        RETURNING id INTO provider;
    INSERT INTO provider_routes VALUES(b,o,'chat',provider);
    PERFORM sync_chat_profile(b,o);
    ASSERT enqueue(b,o,'{"kind":"text","topic_id":3,"update_id":100,"text":"Сделай шортс на 8сек про цвет неба"}',10);
    UPDATE jobs SET state='running',attempt=1,lease_until=now()+interval '1 minute'
        WHERE bot_id=b AND update_id=100 RETURNING id INTO STRICT jid;
    req := studio_script_request(b,o,jid,1);
    ASSERT req='{"topic":"цвет неба","seconds":8,"count":2,"limit":56}'::jsonb;
    ASSERT studio_script_request(b,o+1,jid,1) IS NULL;
    ASSERT studio_script_request(b,o,jid,2) IS NULL;
    script := '{"title":"Почему небо голубое?","scenes":[
        {"visual":"idea","heading":"Воздух","line":"Откуда берётся цвет?"},
        {"visual":"result","heading":"Свет","line":"Молекулы воздуха рассеивают свет."}]}';
    ASSERT studio_checked_script(script,req);
    ASSERT NOT studio_checked_script(script||'{"publish":true}',req);
    ASSERT NOT studio_checked_script(jsonb_set(script,'{scenes,0,visual}','"shell"'),req);
    ASSERT NOT studio_checked_script(jsonb_set(script,'{scenes,0,line}','"https://example.org"'),req);
    ASSERT NOT studio_checked_script(jsonb_set(script,'{scenes,0,line}',script#>'{scenes,1,line}'),req);
    ASSERT NOT studio_checked_script(script#-'{scenes,1}',req);
    UPDATE updates SET event=event||'{"reply_to":10}' WHERE bot_id=b AND update_id=100;
    ASSERT studio_script_request(b,o,jid,1) IS NULL;
    UPDATE updates SET event=event-'reply_to' WHERE bot_id=b AND update_id=100;
    UPDATE provider_profiles SET version=version+1,settings=settings||'{"model":"other"}' WHERE id=provider;
    PERFORM sync_chat_profile(b,o);
    ASSERT studio_script_request(b,o,jid,1) IS NULL;
END $$;
ROLLBACK;
