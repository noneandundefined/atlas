BEGIN;
SET LOCAL plpgsql.check_asserts=on;
DO $$
DECLARE
    src updates;
    other updates;
    pid uuid;
    jid bigint;
    aid bigint;
    v studio_versions;
    r studio_renders;
    d studio_releases;
    body text;
    csv text;
    observed bigint := floor(extract(epoch FROM now()-interval '2 hours'));
BEGIN
    IF current_database()<>'atlas_test' OR current_user<>'atlas_test' THEN
        RAISE EXCEPTION 'expected disposable test database';
    END IF;
    INSERT INTO owners VALUES(98004,98005,98005);
    INSERT INTO provider_profiles(bot_id,owner_id,settings)
        VALUES(98004,98005,'{"name":"demo","model":"test","protocol":"responses","base_url":"https://example.org","secret_ref":"fixture"}');
    INSERT INTO provider_routes SELECT bot_id,owner_id,'chat',id FROM provider_profiles WHERE bot_id=98004;
    PERFORM sync_chat_profile(98004,98005);
    PERFORM enqueue(98004,98005,'{"topic_id":3,"kind":"text","update_id":1,"text":"/studio metrics"}',100);
    SELECT * INTO STRICT src FROM updates WHERE bot_id=98004 AND update_id=1;
    SELECT id INTO STRICT jid FROM jobs WHERE bot_id=98004 AND update_id=1;
    INSERT INTO studio_projects(space_id,generation,profile_revision,source)
        VALUES(src.memory_id,src.memory_generation,src.profile_revision,'{}') RETURNING id INTO pid;
    INSERT INTO studio_settings(space_id,profile_revision,feedback) VALUES(src.memory_id,src.profile_revision,'{"likes":1}') ON CONFLICT(space_id)
        DO UPDATE SET feedback=excluded.feedback;
    INSERT INTO studio_versions(id,project_id,version,change,brief,result)
        VALUES(jid,pid,1,'original','{}',jsonb_build_object(
            'manifest',jsonb_build_object('duration',16,'width',1080,'height',1920,'sha256',repeat('1',64),'bytes',512),
            'quality','{"ok":true,"warnings":[]}'::jsonb,
            'plan','{"title":"Проверка","caption":"Учебная симуляция","facts":{"kind":"simulation"}}'::jsonb))
        RETURNING * INTO v;
    INSERT INTO studio_renders(version_id,state,mode,artifact)
        VALUES(jid,'ready','master',gen_random_uuid()) RETURNING * INTO r;
    INSERT INTO studio_releases(version_id,target,package,state,external_id,sent_at)
        VALUES(jid,-10012345,'{"live":false}','unknown','101',now()-interval '4 days') RETURNING * INTO d;
    ASSERT studio_metrics_page(src,'')->>'text' LIKE 'Нет данных%';
    UPDATE studio_releases SET state='published' WHERE id=d.id RETURNING * INTO d;
    ASSERT studio_metric_due(d)=ARRAY[24,72];
    body := studio_metrics_page(src,'')->>'text';
    ASSERT body LIKE 'Эмулятор%Пока нет данных%24, 72 ч%',body;

    csv := format(E'csv %s\nplatform,version,observed_utc,sample_size,metric,value\ntelegram,%s,%s,150,views,150',
                  jid,jid,observed);
    body := studio_metrics_page(src,csv||format(E'\ntelegram,%s,%s,150,retention_15s,50',jid,observed))->>'text';
    ASSERT body LIKE 'Замеры не сохранены%',body;
    ASSERT NOT EXISTS (SELECT FROM studio_metrics WHERE release_id=d.id);
    body := studio_metrics_page(src,csv)->>'text';
    ASSERT body LIKE '%Просмотры — 150. Досмотры — нет данных%',body;
    ASSERT studio_metric_due(d)=ARRAY[24];
    ASSERT studio_metrics_page(src,csv)->>'text' LIKE '%Проверено строк%';
    ASSERT studio_metrics_page(src,replace(csv,'views,150','views,42'))->>'text' LIKE 'Замеры не сохранены%';
    ASSERT studio_metrics_page(src,replace(csv,'views,150','views,=1'))->>'text' LIKE 'Замеры не сохранены%';
    ASSERT studio_metrics_page(src,jid||' 17')->>'text' LIKE '%17 (малая)%';
    ASSERT studio_metrics_page(src,jid||' 0')->>'text' LIKE '%Просмотры — 0%';
    ASSERT studio_metrics_page(src,'9999999999999999999')->>'text' LIKE 'Замеры не сохранены%';

    other := src;
    other.topic_id := 4;
    ASSERT studio_metrics_page(other,jid||' 250')->>'text' LIKE 'Нет данных%';
    ASSERT studio_metrics_page(other,'reset')->>'text' LIKE 'Нет доступных%';
    ASSERT (SELECT feedback FROM studio_settings WHERE space_id=src.memory_id)='{"likes":1}'::jsonb;
    other := src;
    other.profile_revision := other.profile_revision+1;
    ASSERT studio_metrics_page(other,'')->>'text' LIKE 'Нет данных%';
    ASSERT studio_metrics_page(src,'reset')->>'text' LIKE 'Предпочтения сброшены%';
    ASSERT (SELECT feedback FROM studio_settings WHERE space_id=src.memory_id)='{}'::jsonb;
    ASSERT (SELECT count(*) FROM studio_metrics WHERE release_id=d.id)=3;

    PERFORM enqueue(98004,98005,'{"topic_id":3,"kind":"text","update_id":2,"text":"/studio platforms"}',100);
    SELECT id INTO STRICT aid FROM jobs WHERE bot_id=98004 AND update_id=2;
    ASSERT studio_platforms_page(other,aid,v,r,'tiktok')->>'text' LIKE '%выбери проверенную%';
    ASSERT NOT EXISTS (SELECT FROM studio_exports WHERE job_id=aid);
    ASSERT studio_platforms_page(src,aid,v,r,'tiktok')->>'text' LIKE '%ручной экспорт%Публикации не было%Учебная симуляция%';
    ASSERT studio_platforms_page(src,aid,v,r,'tiktok')->>'text' LIKE 'Экспорт уже запрошен%';
    ASSERT (SELECT count(*) FROM outbox WHERE job_id=aid AND kind='local.sendDocument')=1;
    ASSERT (SELECT state FROM studio_export_receipts WHERE job_id=aid)='sending';
    UPDATE external_operations SET state='simulated',external_id='47' WHERE job_id=aid AND operation='local.sendDocument';
    INSERT INTO external_operations VALUES(aid,'local.sendMessage',NULL,'unknown');
    ASSERT (SELECT state FROM studio_export_receipts WHERE job_id=aid)='unknown';
    UPDATE external_operations SET state='simulated',external_id='48' WHERE job_id=aid AND operation='local.sendMessage';
    ASSERT (SELECT state FROM studio_export_receipts WHERE job_id=aid)='exported';
    ASSERT studio_platforms_page(src,aid,v,r,'')->>'text' LIKE '%файл и текст доставлены%';
    ASSERT NOT EXISTS (SELECT FROM studio_releases WHERE version_id=jid AND platform='tiktok');
    INSERT INTO studio_telegram_files(bot_id,transport,artifact,version,sha256,kind,file_id)
        VALUES(98004,'fixture',r.artifact,1,repeat('1',64),'document','file_fixture');
    DELETE FROM studio_projects WHERE id=pid;
    ASSERT NOT EXISTS (SELECT FROM studio_telegram_files WHERE artifact=r.artifact);
    ASSERT NOT EXISTS (SELECT FROM outbox WHERE job_id=aid AND payload ? 'studio');
END $$;
ROLLBACK;
