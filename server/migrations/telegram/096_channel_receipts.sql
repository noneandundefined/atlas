BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=96) AS installed \gset
\if :installed
\else

-- Preserve every reservation, including the daily uniqueness fence. Only an
-- unresolved delivery prevents the channel from accepting another version.
ALTER TABLE channel_deliveries DROP CONSTRAINT channel_deliveries_state_check;
ALTER TABLE channel_deliveries
    ADD CHECK (state IN ('unknown','sent','rejected','absent')),
    ADD CHECK (state NOT IN ('rejected','absent') OR (message_id IS NULL AND link IS NULL)),
    ADD CHECK (state<>'absent' OR confirmed_by IS NOT NULL),
    ADD COLUMN http_status integer CHECK (http_status BETWEEN 100 AND 599),
    ADD COLUMN failure_code text CHECK (failure_code IN ('telegram_rejected','not_sent','unconfirmed')),
    ADD COLUMN failure_detail text CHECK (failure_detail IN
        ('rate_limit','access','format','size','bad_request','policy','preflight','payload',
         'invalid_reply','cancelled','transport','chat_mismatch'));

ALTER FUNCTION publication_result(bigint,jsonb) RENAME TO result_before_channel_receipts;
CREATE FUNCTION publication_result(target bigint,req jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    delivery channel_deliveries;
    status_code integer := NULLIF(req->>'http_status','0')::integer;
    failure text := req->>'failure_code';
    detail text := req->>'detail';
    explanation text;
BEGIN
    -- Verification is an owner's separate attestation or the emulator's read.
    -- It cannot turn a failed read into a confirmed non-delivery.
    IF req->>'op' IS DISTINCT FROM 'receipt' THEN
        RETURN result_before_channel_receipts(target,req);
    END IF;

    SELECT * INTO delivery FROM channel_deliveries
      WHERE channel_id=target AND version_id=(req->>'id')::bigint FOR UPDATE;
    IF NOT FOUND OR delivery.state<>'unknown' OR delivery.confirmed_by IS NOT NULL THEN
        RETURN '{"text":"Состояние отправки изменилось. Проверь /archive."}';
    END IF;
    IF COALESCE((req->>'message_id')::bigint,0)>0 AND NOT EXISTS (
        SELECT FROM channel_deliveries WHERE channel_id=target AND message_id=(req->>'message_id')::bigint) THEN
        UPDATE channel_deliveries SET http_status=status_code WHERE version_id=delivery.version_id;
        RETURN result_before_channel_receipts(target,req);
    END IF;

    IF failure='telegram_rejected' AND status_code IN (400,401,403,429) AND req->'message_id'='0' THEN
        explanation := format('Telegram отклонил публикацию #%s (HTTP %s). ',delivery.version_id,status_code)||
            CASE detail WHEN 'access' THEN 'Проверь доступ бота к каналу.'
                        WHEN 'rate_limit' THEN 'Достигнут лимит запросов. Подожди перед новой попыткой.'
                        WHEN 'format' THEN 'Проверь оформление и ссылки.'
                        WHEN 'size' THEN 'Проверь размер текста и файла.'
                        ELSE 'Проверь текст, оформление и настройки канала.' END;
    ELSIF failure='not_sent' AND status_code IS NULL AND req->'message_id'='0' THEN
        explanation := format('Отправка #%s остановлена до обращения в Telegram. ',delivery.version_id)||
            CASE detail WHEN 'preflight' THEN 'Срок выполнения истёк или задание остановлено.'
                        WHEN 'policy' THEN 'Проверь разрешения на публикацию.'
                        ELSE 'Не удалось подготовить сообщение.' END;
    END IF;

    IF explanation IS NOT NULL THEN
        UPDATE channel_deliveries SET state='rejected',http_status=status_code,
            failure_code=failure,failure_detail=detail WHERE version_id=delivery.version_id;
        UPDATE post_versions SET state='blocked',reason=explanation
            WHERE id=delivery.version_id AND state='unknown';
        UPDATE external_operations SET state='failed'
            WHERE job_id=delivery.job_id AND operation IN ('channel.sendMessage','channel.sendPhoto') AND state='unknown';
        RETURN jsonb_build_object('text',explanation||' Повтора не будет. Для новой версии потребуется одобрение.');
    END IF;

    UPDATE channel_deliveries SET http_status=status_code,failure_code='unconfirmed',
        failure_detail=COALESCE(NULLIF(detail,''),'invalid_reply') WHERE version_id=delivery.version_id;
    RETURN jsonb_build_object('text',format(E'Результат неизвестен. Повтор заблокирован. Проверь канал.\n'
        'Если выпуск есть — /post verify %s ID_СООБЩЕНИЯ.\nЕсли выпуска нет — /post absent %s.',
        delivery.version_id,delivery.version_id));
END $$;

-- A missing post is a private owner decision, never a Telegram receipt. The
-- original job must have stopped before an absence can be confirmed.
CREATE FUNCTION confirm_post_absence(src updates,cfg channel_policies,run_id bigint)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    confirming boolean := src.event->>'kind'='callback';
    choice buttons;
    version_key bigint;
    binding bigint;
    delivery channel_deliveries;
    stale jsonb := '{"text":"Проверь номер несверенной версии в /archive и текущий канал."}';
BEGIN
    SELECT bound_by INTO binding FROM channel_bindings
        WHERE space_id=cfg.space_id AND channel_id=cfg.channel_id FOR SHARE;
    IF confirming THEN
        SELECT b.* INTO choice FROM buttons b JOIN topics t ON t.current_menu=b.job_id
          JOIN jobs j ON j.id=b.job_id JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
          WHERE b.action='post_absent' AND b.token::text=src.event->>'button' AND b.reserved_by=run_id
            AND b.used_at IS NULL AND b.expires_at>clock_timestamp() AND b.job_id=(src.event->>'message_id')::bigint
            AND (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
            AND (u.memory_id,u.memory_generation,u.profile_revision)=(src.memory_id,src.memory_generation,src.profile_revision)
            AND u.event->>'kind'='text' AND NOT u.event ? 'assistant_action'
            AND btrim(u.event->>'text')='/post absent '||(b.selection->>'id')
            AND b.selection->>'channel'=cfg.channel_id::text
            AND (b.selection->>'binding')::bigint IS NOT DISTINCT FROM binding FOR UPDATE OF b;
        IF NOT FOUND THEN
            RETURN stale;
        END IF;
        version_key := (choice.selection->>'id')::bigint;
    ELSIF src.event->>'kind'='text' AND NOT src.event ? 'assistant_action' THEN
        version_key := substring(btrim(src.event->>'text') FROM '^/post absent ([1-9][0-9]{0,17})$')::bigint;
    END IF;
    IF version_key IS NULL THEN
        RETURN stale;
    END IF;

    PERFORM pg_advisory_xact_lock(cfg.channel_id);
    SELECT d.* INTO delivery FROM channel_deliveries d
      JOIN jobs j ON j.id=d.job_id JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
      JOIN post_versions v ON v.id=d.version_id AND v.channel_id=d.channel_id AND v.space_id=cfg.space_id
      WHERE d.version_id=version_key AND d.channel_id=cfg.channel_id AND d.state='unknown'
        AND d.message_id IS NULL AND d.confirmed_by IS NULL AND v.state='unknown'
        AND v.live_channel=COALESCE(current_setting('atlas.live_channel',true)='on',false)
        AND j.state IN ('succeeded','failed','cancelled','unknown') AND j.id<run_id
        AND (u.bot_id,u.owner_id,u.memory_id,u.memory_generation)=
            (src.bot_id,src.owner_id,src.memory_id,src.memory_generation) FOR UPDATE OF d;
    IF NOT FOUND THEN
        RETURN stale;
    END IF;
    IF NOT confirming THEN
        RETURN jsonb_build_object('text',format(E'Проверь выпуск #%s в канале проекта. Поста точно нет?\n'
            'После подтверждения разблокирую следующие публикации. Этот пост не повторю. '
            'При задержке доставки возможен дубль.\n'
            'Если пост нашёлся — /post verify %s ID_СООБЩЕНИЯ.',
            version_key,version_key),
            'buttons',jsonb_build_array(jsonb_build_object('text','Подтвердить отсутствие','action','post_absent',
                'selection',jsonb_build_object('id',version_key,'channel',cfg.channel_id,'binding',binding))));
    END IF;

    UPDATE channel_deliveries SET state='absent',confirmed_by=run_id WHERE version_id=version_key;
    UPDATE post_versions SET state='blocked',reason='Владелец подтвердил отсутствие поста. Квитанции Telegram нет.'
        WHERE id=version_key;
    RETURN jsonb_build_object('text',format('Выпуск #%s отмечен как отсутствующий по твоему подтверждению. '
        'Повторной отправки не было. Блокировка следующих выпусков снята.',version_key));
END $$;

ALTER FUNCTION publication_start(updates,channel_policies,bigint,timestamptz,text) RENAME TO start_before_channel_receipts;
CREATE FUNCTION publication_start(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    line text := btrim(src.event->>'text');
    answer jsonb;
BEGIN
    IF line ~ '^/post +absent( |$)' OR EXISTS (SELECT FROM buttons WHERE reserved_by=run_id AND action='post_absent') THEN
        RETURN confirm_post_absence(src,cfg,run_id);
    END IF;
    answer := start_before_channel_receipts(src,cfg,run_id,at_time,zone_name);
    IF line ~ '^/archive( |$)' AND answer->>'text' LIKE 'Нужна сверка%' THEN
        answer := jsonb_set(answer,'{text}',to_jsonb(regexp_replace(answer->>'text',
            '^Нужна сверка · /post verify ([0-9]+) ID_СООБЩЕНИЯ',E'\\&\nЕсли поста нет — /post absent \\1')));
    END IF;
    RETURN answer;
END $$;

INSERT INTO atlas_migrations(version) VALUES(96);
\endif
COMMIT;
