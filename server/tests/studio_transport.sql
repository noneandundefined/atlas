-- Validate message_id translation independently of the fixture's HTTP IDs.
BEGIN;
DO $$
DECLARE
    jid bigint;
    token_id uuid;
    payload jsonb;
    ev jsonb;
BEGIN
    IF current_database()<>'atlas_test' OR current_user<>'atlas_test' THEN
        RAISE EXCEPTION 'expected disposable test database';
    END IF;
    PERFORM enqueue(99004,99005,'{"kind":"text","topic_id":3,"update_id":1,"text":"/start"}',100);
    SELECT id INTO STRICT jid FROM jobs WHERE bot_id=99004 AND update_id=1;
    UPDATE topics SET current_menu=jid WHERE bot_id=99004 AND owner_id=99005 AND topic_id=3;
    INSERT INTO buttons(job_id,action,selection,expires_at)
        VALUES(jid,'studio','{}',now()+interval '1 minute') RETURNING token INTO token_id;
    payload := jsonb_build_object('chat_id',99005,'message_thread_id',3,'caption','Проверка','studio','{}'::jsonb,
        'reply_markup',jsonb_build_object('inline_keyboard',jsonb_build_array(jsonb_build_array(
            jsonb_build_object('text','Изменить','callback_data',token_id)))));
    PERFORM studio_video_enqueue(jid,'local.sendVideo',payload);
    PERFORM studio_video_enqueue(jid,'local.sendVideo',payload);
    IF (SELECT count(*) FROM outbox WHERE job_id=jid AND kind='local.sendVideo')<>1 THEN
        RAISE EXCEPTION 'duplicate private message';
    END IF;
    UPDATE external_operations SET state='sent',external_id='43' WHERE job_id=jid AND operation='local.sendVideo';
    INSERT INTO external_operations VALUES(jid,'local.sendMessage','42','sent');
    INSERT INTO outbox(job_id,kind,payload) VALUES(jid,'local.sendMessage','{"text":"status"}');
    ev := jsonb_build_object('kind','callback','topic_id',3,'update_id',2,'message_id',43,
                            'button',token_id,'callback_id','cb');
    IF private_telegram_enqueue(99004,99005,ev||'{"message_id":42}',100)
       OR private_telegram_enqueue(99004,99005,ev||'{"topic_id":5}',100)
       OR private_telegram_enqueue(99004,99006,ev,100)
       OR NOT private_telegram_enqueue(99004,99005,ev,100)
       OR private_telegram_enqueue(99004,99005,ev,100) THEN
        RAISE EXCEPTION 'invalid receipt scoping';
    END IF;
    IF NOT EXISTS (SELECT FROM updates WHERE bot_id=99004 AND update_id=2 AND event->>'message_id'=jid::text) THEN
        RAISE EXCEPTION 'external ID not translated';
    END IF;
    UPDATE buttons SET used_at=now() WHERE token=token_id;
    IF private_telegram_enqueue(99004,99005,ev||'{"update_id":3}',100) THEN
        RAISE EXCEPTION 'reused callback';
    END IF;
END $$;
ROLLBACK;

SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=104) AS studio_installed \gset
\if :studio_installed
\ir studio_releases.sql
\endif
