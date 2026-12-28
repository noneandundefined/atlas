-- Reserved attempts, scoped previews, action revocation and manual reconciliation.
BEGIN;
SET LOCAL plpgsql.check_asserts=on;
DO $$
DECLARE
    src updates;
    pid uuid;
    vid bigint;
    child bigint;
    binding bigint;
    approval bigint;
    review bigint;
    confirmation bigint;
    token_id uuid;
    v studio_versions;
    r studio_renders;
    payload jsonb;
    answer jsonb;
    ask jsonb := '{"studio_action":true,"studio_live":false}';
    expected text;
    args text;
    base integer;
BEGIN
    IF current_database()<>'atlas_test' OR current_user<>'atlas_test' THEN
        RAISE EXCEPTION 'expected disposable test database';
    END IF;
    INSERT INTO owners VALUES(98034,98035,98035);
    INSERT INTO provider_profiles(bot_id,owner_id,settings)
        VALUES(98034,98035,'{"name":"demo","model":"test","protocol":"responses","base_url":"https://example.org","secret_ref":"fixture"}');
    INSERT INTO provider_routes SELECT bot_id,owner_id,'chat',id FROM provider_profiles WHERE bot_id=98034;
    PERFORM sync_chat_profile(98034,98035);
    PERFORM enqueue(98034,98035,'{"topic_id":3,"kind":"text","update_id":1,"text":"/studio"}',100);
    SELECT * INTO STRICT src FROM updates WHERE bot_id=98034 AND update_id=1;
    SELECT id INTO STRICT binding FROM jobs WHERE bot_id=98034 AND update_id=1;
    INSERT INTO channel_policies(space_id,channel_id,mode) VALUES(src.memory_id,-1007654321,'approval');
    INSERT INTO channel_bindings(space_id,channel_id,direct,bound_by,changed_by)
        VALUES(src.memory_id,-1007654321,false,binding,binding);
    INSERT INTO action_policies(bot_id,owner_id) VALUES(98034,98035);
    FOR base IN 1..3 LOOP
        PERFORM enqueue(98034,98035,jsonb_build_object('topic_id',3,'kind','text','update_id',base*10,'text','/studio'),100);
        SELECT * INTO STRICT src FROM updates WHERE bot_id=98034 AND update_id=base*10;
        SELECT id INTO STRICT vid FROM jobs WHERE bot_id=98034 AND update_id=base*10;
        INSERT INTO studio_projects(space_id,generation,profile_revision,source)
            VALUES(src.memory_id,src.memory_generation,src.profile_revision,'{}') RETURNING id INTO pid;
        INSERT INTO studio_versions(id,project_id,version,change,brief,result)
            VALUES(vid,pid,1,'original','{}',jsonb_build_object(
                'manifest',jsonb_build_object('duration',16,'width',1080,'height',1920,'sha256',repeat('1',64),'bytes',512),
                'quality','{"ok":true,"warnings":[]}'::jsonb,
                'plan','{"title":"Проверка","caption":"Учебная симуляция","facts":{"kind":"simulation"}}'::jsonb))
            RETURNING * INTO v;
        INSERT INTO studio_renders(version_id,state,mode,artifact)
            VALUES(vid,'ready','master',gen_random_uuid()) RETURNING * INTO r;
        payload := jsonb_build_object('chat_id',98035,'message_thread_id',3,'caption','Проверка','studio',studio_artifact(v,r));
        PERFORM studio_video_enqueue(vid,'local.sendVideo',payload);
        UPDATE external_operations SET state='sent',external_id='43' WHERE job_id=vid AND operation='local.sendVideo';
        INSERT INTO studio_telegram_files(bot_id,transport,artifact,version,sha256,kind,file_id)
            VALUES(98034,'fixture',r.artifact,1,repeat('1',64),'video','fixture');
        ASSERT NOT studio_preview_sent(src,v,r,false);
        UPDATE studio_telegram_files SET preview_job=vid WHERE artifact=r.artifact;
        ASSERT studio_preview_sent(src,v,r,false) AND NOT studio_preview_sent(src,v,r,true);
        PERFORM enqueue(98034,98035,jsonb_build_object('topic_id',3,'kind','text','update_id',base*10+1,'text','/studio'),100);
        SELECT id INTO STRICT child FROM jobs WHERE bot_id=98034 AND update_id=base*10+1;
        INSERT INTO studio_versions(id,project_id,version,change,brief) VALUES(child,pid,2,'sample','{}');
        INSERT INTO studio_renders(version_id,state,mode,artifact) VALUES(child,'ready','sample',gen_random_uuid());
        ASSERT studio_current_master(v,r);
        UPDATE studio_renders SET mode='master' WHERE version_id=child;
        ASSERT NOT studio_current_master(v,r);
        UPDATE studio_renders SET state='cancelled' WHERE version_id=child;
        ASSERT studio_current_master(v,r);

        UPDATE action_policies SET paused=true WHERE bot_id=98034;
        ASSERT studio_review(src,v,r,false)->>'text' LIKE '%/actions%';
        UPDATE action_policies SET paused=false WHERE bot_id=98034;
        answer := studio_review(src,v,r,false);
        ASSERT answer ? 'buttons',answer::text;
        UPDATE jobs SET state='running',attempt=1,lease_until=now()+interval '1 minute' WHERE id=vid;
        ASSERT finish_dialog(98034,98035,vid,1,answer,300);
        SELECT token INTO STRICT token_id FROM buttons WHERE job_id=vid AND selection->>'op'='approve';
        ASSERT enqueue(98034,98035,jsonb_build_object('topic_id',3,'kind','callback','update_id',base*10+2,
            'message_id',vid,'button',token_id,'callback_id','approve'),100);
        SELECT id INTO STRICT approval FROM jobs WHERE bot_id=98034 AND update_id=base*10+2;
        UPDATE jobs SET state='running',attempt=1,lease_until=now()+interval '1 minute' WHERE id=approval;
        ASSERT defer_callback(98034,98035,approval,1);
        UPDATE jobs SET state='running',attempt=2,lease_until=now()+interval '1 minute' WHERE id=approval;
        payload := jsonb_build_object('channel',-1007654321,'binding',binding,'live',false);
        ASSERT studio_reserve(98034,98035,approval,2,payload) ? 'studio';
        ASSERT studio_reserve(98034,98035,approval,2,payload)='{}';
        ASSERT studio_authorized(98034,98035,approval,2);
        UPDATE action_policies SET channel=false WHERE bot_id=98034;
        ASSERT NOT studio_authorized(98034,98035,approval,2);
        UPDATE action_policies SET channel=true,channel_after=clock_timestamp() WHERE bot_id=98034;
        ASSERT NOT studio_authorized(98034,98035,approval,2);
        UPDATE action_policies SET channel_after='-infinity' WHERE bot_id=98034;

        IF base=1 THEN
            UPDATE jobs SET state='retry_wait',lease_until=NULL WHERE id=approval;
            UPDATE jobs SET state='running',attempt=3,lease_until=now()+interval '1 minute' WHERE id=approval;
            PERFORM studio_take(98034,98035,45000000);
            ASSERT (SELECT state FROM studio_releases WHERE version_id=vid)='unknown';
            ASSERT studio_receipt(98034,98035,approval,3,'{"message":900}')->>'text' LIKE 'Нет новой%';
            ASSERT studio_receipt(98034,98035,approval,2,'{"message":901}')->>'text' LIKE '%подтвердил%';
            ASSERT (SELECT external_id FROM studio_releases WHERE version_id=vid)='901';
            CONTINUE;
        END IF;
        answer := studio_receipt(98034,98035,approval,2,'{"message":0,"failure":"unconfirmed"}');
        ASSERT answer->>'text' LIKE '%/studio verify%';
        ASSERT finish_dialog(98034,98035,approval,2,answer,300);
        args := vid||CASE WHEN base=2 THEN ' absent' ELSE ' 902' END;
        PERFORM enqueue(98034,98035,jsonb_build_object('topic_id',3,'kind','text','update_id',base*10+3,
            'text','/studio verify '||args),100);
        SELECT id INTO STRICT review FROM jobs WHERE bot_id=98034 AND update_id=base*10+3;
        UPDATE jobs SET state='running',attempt=1,lease_until=now()+interval '1 minute' WHERE id=review;
        ASSERT finish_dialog(98034,98035,review,1,ask,300);
        ASSERT (SELECT state FROM studio_releases WHERE version_id=vid)='unknown';
        SELECT token INTO STRICT token_id FROM buttons WHERE job_id=review AND selection->>'op'='verify';
        ASSERT enqueue(98034,98035,jsonb_build_object('topic_id',3,'kind','callback','update_id',base*10+4,
            'message_id',review,'button',token_id,'callback_id','verify'),100);
        SELECT id INTO STRICT confirmation FROM jobs WHERE bot_id=98034 AND update_id=base*10+4;
        UPDATE jobs SET state='running',attempt=1,lease_until=now()+interval '1 minute' WHERE id=confirmation;
        SELECT * INTO STRICT src FROM updates WHERE bot_id=98034 AND update_id=base*10+4;
        ASSERT studio_reconcile(src,confirmation,true,args)->>'text' LIKE 'Сверка недоступна%';
        ASSERT studio_reconcile(src,confirmation,false,vid||' 903')->>'text' LIKE 'Сверка недоступна%';
        ASSERT studio_reconcile(src,confirmation,false,vid||' 901')->>'text' LIKE 'Этот номер%';
        ASSERT finish_dialog(98034,98035,confirmation,1,ask,300);
        expected := CASE WHEN base=2 THEN 'failed' ELSE 'published' END;
        ASSERT (SELECT state FROM studio_releases WHERE version_id=vid AND reconciled_by=confirmation)=expected;
        ASSERT studio_reconcile(src,confirmation,false,args)->>'text' LIKE 'Сверка недоступна%';
        ASSERT studio_receipt(98034,98035,approval,2,'{"message":999}')->>'text' LIKE 'Нет новой%';
    END LOOP;
END $$;
ROLLBACK;
