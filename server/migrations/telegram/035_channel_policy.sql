BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=35) AS installed \gset
\if :installed
\else

-- An old local 'auto' setting never enables delivery after changing transport.
ALTER TABLE channel_policies ADD COLUMN auto_grant text CHECK (auto_grant IN ('auto','fixture_auto'));
ALTER TABLE channel_deliveries ADD COLUMN confirmed_by bigint REFERENCES jobs;

CREATE OR REPLACE FUNCTION telegram_publication(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,req jsonb,policy text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    op text := req->>'op';
    target bigint := (req->>'channel')::bigint;
    live boolean := policy IN ('approval','auto');
    automated boolean := policy IN ('auto','fixture_auto');
    src updates;
    line text;
    answer jsonb;
    cfg channel_policies;
    feeds text;
    topics_list text;
    confirmed bigint;
BEGIN
    IF policy IS NULL OR policy NOT IN ('draft','fixture','approval','auto','fixture_auto') THEN
        RETURN jsonb_build_object('text','Режим публикации не разрешён.');
    END IF;
    PERFORM set_config('atlas.live_channel',CASE WHEN live THEN 'on' ELSE 'off' END,true);
    SELECT u.* INTO STRICT src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner;
    line := btrim(src.event->>'text');

    IF op='start' THEN
        IF line ~ '^/channel +auto$' AND NOT automated THEN
            RETURN jsonb_build_object('text','Автопубликация запрещена настройками сервера. Для канала доступно ручное одобрение при PUBLISH_MODE=approval.');
        END IF;
        IF policy='draft' AND (line ~ '^/channel +approval$' OR src.event->>'kind'='release' OR
           EXISTS (SELECT FROM buttons WHERE reserved_by=p_job AND action='post_approve')) THEN
            RETURN jsonb_build_object('text','В личном профиле доступны только черновики.');
        END IF;
        IF line ~ '^/post +verify ' AND policy='draft' THEN
            RETURN jsonb_build_object('text','Для сверки открой профиль канала.');
        END IF;
    END IF;

    IF op='approve' OR (op='check' AND EXISTS (
        SELECT FROM post_decisions WHERE version_id=(req->>'id')::bigint AND automatic)) THEN
        IF NOT automated OR src.event->>'kind' IS DISTINCT FROM 'edition' OR NOT EXISTS (
            SELECT FROM post_versions v JOIN channel_policies c USING(space_id,channel_id)
              JOIN news_observations n ON n.id=v.observation_id AND n.space_id=v.space_id
              JOIN schedule_runs r ON r.schedule_id=c.schedule_id AND r.job_id=p_job AND r.origin='clock'
              JOIN schedules s ON s.id=r.schedule_id AND s.enabled AND s.purpose='edition'
            WHERE v.id=p_job AND v.id=(req->>'id')::bigint AND v.live_channel=live AND v.channel_id=target
              AND v.space_id=src.memory_id AND v.origin='daily' AND v.version=1 AND v.note IS NULL
              AND c.mode='auto' AND c.auto_grant=policy AND NOT c.paused AND c.revision=v.revision
              AND n.kind IN ('api','rss','search') AND n.job_id=p_job AND NOT n.recheck
              AND v.public_payload IS NOT NULL AND active_space(s)) THEN
            RETURN jsonb_build_object('text','Автопубликация не разрешена для этого выпуска. Проверь /channel.');
        END IF;
    ELSIF op='check' AND (policy='draft' OR NOT EXISTS (
        SELECT FROM post_decisions d JOIN post_versions v ON v.id=d.version_id
          JOIN jobs j ON j.id=d.job_id JOIN updates u USING(bot_id,update_id)
          WHERE d.version_id=(req->>'id')::bigint AND NOT d.automatic AND v.live_channel=live
            AND d.channel_id=target AND u.owner_id=p_owner AND j.bot_id=p_bot
            AND u.event->>'kind'='callback' AND u.memory_id=v.space_id)) THEN
        RETURN jsonb_build_object('text','Для этого профиля нужно новое ручное одобрение в личном чате.');
    END IF;

    answer := publication_step(p_bot,p_owner,p_job,p_attempt,req);
    IF op='start' AND src.event->>'kind'='text' AND line ~ '^/channel( |$)' AND answer->>'text' LIKE 'Демо · канал %' THEN
        IF line ~ '^/channel +(auto|approval|draft)$' THEN
            UPDATE channel_policies SET auto_grant=CASE WHEN mode='auto' AND automated THEN policy END
              WHERE space_id=src.memory_id AND channel_id=target;
        END IF;
        SELECT * INTO cfg FROM channel_policies WHERE space_id=src.memory_id AND channel_id=target;
        SELECT string_agg(f->>'address',', ') INTO feeds FROM jsonb_array_elements(news_feeds(src.memory_id,cfg)) f;
        SELECT array_to_string(rubrics,', ') INTO topics_list FROM editorial_profiles WHERE space_id=src.memory_id;
        answer := jsonb_build_object('text',left((answer->>'text')||format(
            E'\nРубрики — %s\nИсточники — %s\nЛимит — один ежедневный выпуск за местную дату. Пауза, конфликт данных, потеря прав или несверенная отправка останавливают доставку.',
            COALESCE(topics_list,'не заданы'),COALESCE(feeds,'не заданы')),4000));
    END IF;

    IF answer->>'op'='approve' AND NOT automated THEN
        RETURN jsonb_build_object('text','Автоматическая отправка выключена. Проверь /post.');
    END IF;

    -- Telegram has no arbitrary getMessage endpoint. Record the owner's
    -- attestation separately, never invent a Bot API receipt.
    IF answer->>'op'='verify' AND src.event->>'kind'='text' THEN
        PERFORM pg_advisory_xact_lock(target);
        UPDATE channel_deliveries d SET confirmed_by=p_job
          FROM post_versions v WHERE v.id=d.version_id AND v.space_id=src.memory_id AND v.live_channel=live
          AND d.channel_id=target AND d.version_id=(answer->>'id')::bigint AND d.state='unknown'
          AND (answer->>'message_id')::bigint>0 AND NOT EXISTS (
              SELECT FROM channel_deliveries other WHERE other.channel_id=target AND other.message_id=(answer->>'message_id')::bigint)
          RETURNING d.job_id INTO confirmed;
        IF NOT FOUND THEN
            RETURN jsonb_build_object('text','Проверь версию, канал и номер сообщения в /archive.');
        END IF;
        answer := publication_result(target,answer);
        UPDATE external_operations SET state='unknown',external_id=NULL
          WHERE job_id=confirmed AND operation='channel.sendPhoto';
        RETURN jsonb_build_object('text','Доставка подтверждена владельцем вручную. Квитанции Telegram нет.'||E'\n'||
            (SELECT link FROM channel_deliveries WHERE job_id=confirmed));
    END IF;

    IF op='receipt' AND live THEN
        UPDATE external_operations e SET state='sent' FROM channel_deliveries d
          WHERE e.job_id=p_job AND e.operation='channel.sendPhoto' AND d.job_id=p_job AND d.state='sent'
            AND d.confirmed_by IS NULL;
    END IF;
    IF answer ? 'text' AND policy NOT IN ('fixture','fixture_auto') THEN
        answer := jsonb_set(answer,'{text}',to_jsonb(replace(replace(answer->>'text',
            'Демо · доставка в эмулятор подтверждена','Доставка в канал подтверждена'),
            'Демо · канал',CASE WHEN live THEN 'Канал' ELSE 'Черновики · канал' END)));
    END IF;
    RETURN answer;
END $$;

INSERT INTO atlas_migrations(version) VALUES (35);
\endif
COMMIT;
