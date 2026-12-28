-- Export uses two private Telegram receipts. It never grants authority to
-- change a third-party account or to publish via the channel dispatcher.
CREATE TABLE studio_exports (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    version_id bigint NOT NULL REFERENCES studio_versions ON DELETE CASCADE,
    platform text NOT NULL CHECK (platform IN ('youtube','instagram','tiktok')),
    package jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CHECK (package->>'platform'=platform AND package->>'visibility'='manual')
);
CREATE INDEX studio_export_version ON studio_exports(version_id,platform,created_at DESC);

-- A reset or deletion of the owner's memory space removes cached file IDs
-- immediately, even when the transport's ordinary retention period has not ended.
CREATE FUNCTION studio_forget_delivery() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM studio_telegram_files WHERE artifact=OLD.artifact;
    UPDATE outbox SET delivery_after=NULL,payload=payload-'studio'-'reply_markup'-'caption'
        WHERE payload ? 'studio' AND payload#>>'{studio,artifact}'=OLD.artifact::text;
    RETURN OLD;
END $$;
CREATE TRIGGER studio_forget_video AFTER DELETE ON studio_renders
    FOR EACH ROW WHEN (OLD.artifact IS NOT NULL) EXECUTE FUNCTION studio_forget_delivery();

CREATE VIEW studio_export_receipts AS
    SELECT x.job_id,x.version_id,x.platform,x.created_at,
           CASE WHEN doc.state IN ('sent','simulated') AND note.state=doc.state
                     AND doc.external_id IS NOT NULL AND note.external_id IS NOT NULL THEN 'exported'
                WHEN 'unknown' IN (doc.state,note.state) THEN 'unknown'
                WHEN 'failed' IN (doc.state,note.state) THEN 'failed'
                ELSE 'sending' END AS state
    FROM studio_exports x
    LEFT JOIN external_operations doc ON doc.job_id=x.job_id AND doc.operation='local.sendDocument'
    LEFT JOIN external_operations note ON note.job_id=x.job_id AND note.operation='local.sendMessage';

CREATE FUNCTION studio_platforms_page(src updates,jid bigint,v studio_versions,r studio_renders,arg text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    ready boolean := false;
    dest text;
    label text;
    prior text;
    description text;
    title text;
    packet jsonb;
    keys jsonb := '[]';
    body text := 'Площадки · личный экспорт';
BEGIN
    IF v.id IS NOT NULL THEN
        SELECT EXISTS (
            SELECT FROM studio_current p JOIN studio_versions actual ON actual.project_id=p.id
              JOIN studio_renders rendered ON rendered.version_id=actual.id
            WHERE (p.bot_id,p.owner_id,p.topic_id,p.space_id,p.generation,p.profile_revision)=
                  (src.bot_id,src.owner_id,src.topic_id,src.memory_id,src.memory_generation,src.profile_revision)
              AND actual.id=v.id AND actual.expires_at>now() AND actual.result=v.result
              AND rendered.artifact=r.artifact AND rendered.state='ready' AND rendered.mode='master'
              AND actual.result#>'{quality,ok}'='true' AND actual.result#>'{quality,warnings}'='[]'
        ) INTO ready;
    END IF;
    IF ready THEN
        body := body||format(E'\n№%s · версия %s · %s с · MP4 и текст придут в личный чат.',
            v.id,v.version,v.result#>>'{manifest,duration}');
        keys := keys||studio_key('Telegram · в редакцию','review',v.id);
    ELSE
        body := body||E'\nДля экспорта выбери проверенную полную версию без предупреждений.';
    END IF;

    FOREACH dest IN ARRAY ARRAY['youtube','instagram','tiktok'] LOOP
        label := CASE dest WHEN 'youtube' THEN 'YouTube Shorts' WHEN 'instagram' THEN 'Instagram Reels' ELSE 'TikTok' END;
        IF ready AND arg=dest THEN
            title := v.result#>>'{plan,title}';
            description := v.result#>>'{plan,caption}';
            IF COALESCE(length(title),0) NOT BETWEEN 1 AND 100 OR COALESCE(length(description),0) NOT BETWEEN 1 AND 2048
               OR title ~ '[<>]' OR description ~ '[<>]' OR (dest='youtube' AND octet_length(description)>5000) THEN
                RETURN '{"text":"Проверь длину и формат заголовка или подписи перед экспортом."}';
            END IF;
            packet := jsonb_build_object('v',1,'platform',dest,'visibility','manual','version',v.version,
                'title',title,'description',description,'synthetic',true,'duration',v.result#>'{manifest,duration}',
                'sha256',v.result#>>'{manifest,sha256}','source',v.result#>'{plan,facts}');
            INSERT INTO studio_exports(job_id,version_id,platform,package)
                VALUES(jid,v.id,dest,packet) ON CONFLICT(job_id) DO NOTHING;
            IF NOT FOUND THEN
                RETURN '{"text":"Экспорт уже запрошен. Проверь квитанцию в «Площадках»."}';
            END IF;
            PERFORM studio_card(jid,v,true);
            RETURN jsonb_build_object('text',format(E'%s · ручной экспорт №%s. Публикации не было.\n\n%s\n\n%s',
                label,v.id,title,description),'buttons',jsonb_build_array(studio_key('Площадки','platforms',v.id),
                                                                           studio_key('В Studio','home')));
        END IF;

        IF ready THEN
            SELECT state INTO prior FROM studio_export_receipts WHERE version_id=v.id AND platform=dest
              ORDER BY created_at DESC,job_id DESC LIMIT 1;
            keys := keys||studio_key(label||' · экспорт','platforms',v.id,dest);
        END IF;
        body := body||E'\n'||label||CASE dest WHEN 'tiktok' THEN ' · ручная загрузка' ELSE ' · аккаунт не подключён' END
                ||CASE prior WHEN 'exported' THEN ' · файл и текст доставлены'
                             WHEN 'unknown' THEN ' · проверь получение в чате'
                             WHEN 'failed' THEN ' · проверь файл и подпись'
                             WHEN 'sending' THEN ' · отправляю в чат' ELSE '' END;
    END LOOP;
    body := body||E'\nTelegram · отдельное согласование через «В редакцию».\nПеред ручной загрузкой проверь права на звук и отметку о синтетическом контенте.';
    RETURN jsonb_build_object('text',body,'buttons',keys||studio_key('Мои ролики','archive')||studio_key('В Studio','home'));
END $$;
