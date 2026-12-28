BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=98) AS installed \gset
\if :installed
\else

-- This fingerprint only pins retries of the private receipt. No message
-- text, credential, or approval is recovered from the edit ledger.
ALTER TABLE telegram_menu_edits ADD COLUMN receipt_hash bytea;

ALTER FUNCTION telegram_menu_target(bigint,bigint,integer) RENAME TO menu_before_channel_receipts;
CREATE FUNCTION telegram_menu_target(delivery bigint,jid bigint,attempt_no integer)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    source_id bigint;
    target bigint;
    fingerprint bytea;
    src updates;
BEGIN
    IF NOT EXISTS (SELECT FROM channel_deliveries WHERE job_id=jid) THEN
        RETURN menu_before_channel_receipts(delivery,jid,attempt_no);
    END IF;

    -- The public message and the private preview have different chat IDs
    -- and different receipts. Only the latter is ever an edit destination.
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE j.id=jid AND j.state='succeeded' AND u.event->>'kind'='callback';
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;

    SELECT b.job_id,e.external_id::bigint,sha256(convert_to(notice.payload::text,'UTF8'))
      INTO source_id,target,fingerprint
      FROM channel_deliveries d
      JOIN post_versions v ON v.id=d.version_id AND v.channel_id=d.channel_id AND v.space_id=src.memory_id
      JOIN post_decisions a ON a.version_id=v.id AND a.job_id=d.job_id AND a.channel_id=v.channel_id AND NOT a.automatic
      JOIN external_operations sent ON sent.job_id=d.job_id AND sent.operation='channel.sendMessage'
        AND sent.external_id=d.message_id::text AND sent.state=CASE WHEN v.live_channel THEN 'sent' ELSE 'simulated' END
      JOIN buttons b ON b.reserved_by=d.job_id AND b.action='post_approve' AND b.used_at IS NOT NULL
        AND b.token::text=src.event->>'button' AND b.selection->>'id'=v.id::text
      JOIN jobs j ON j.id=b.job_id AND j.id<jid AND j.state='succeeded'
      JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN external_operations e ON e.job_id=j.id AND e.operation='local.sendMessage' AND e.state='sent'
      JOIN outbox preview ON preview.job_id=j.id AND preview.kind=e.operation
      JOIN outbox notice ON notice.id=delivery AND notice.job_id=jid AND notice.kind='local.sendMessage'
      WHERE d.job_id=jid AND d.state='sent' AND d.confirmed_by IS NULL AND d.message_id>0
        AND v.state='sent' AND v.send_format='article' AND v.origin='manual'
        AND b.job_id::text=src.event->>'message_id' AND t.current_menu IN (b.job_id,jid)
        AND (u.bot_id,u.owner_id,u.topic_id,u.memory_id,u.memory_generation,u.profile_revision)=
            (src.bot_id,src.owner_id,src.topic_id,src.memory_id,src.memory_generation,src.profile_revision)
        AND e.external_id ~ '^[1-9][0-9]{0,17}$' AND preview.payload->>'chat_id'=src.owner_id::text
        AND notice.payload->>'chat_id'=src.owner_id::text AND NOT notice.payload ? 'reply_markup'
        AND COALESCE(preview.payload->>'message_thread_id','0')=src.topic_id::text
        AND COALESCE(notice.payload->>'message_thread_id','0')=src.topic_id::text
        AND strpos(preview.payload->>'text',v.caption)>0 AND strpos(notice.payload->>'text',d.link)>0
        AND NOT telegram_long_text(preview.payload->>'text')
        AND NOT EXISTS (SELECT FROM telegram_menu_edits x WHERE x.source_job=j.id AND x.state IN ('sent','unchanged','fallback'));
    IF target IS NULL OR EXISTS (SELECT FROM telegram_menu_edits x WHERE x.outbox_id=delivery
        AND (x.source_job,x.message_id,x.receipt_hash) IS DISTINCT FROM (source_id,target,fingerprint)) THEN
        RETURN NULL;
    END IF;

    UPDATE topics SET current_menu=jid
      WHERE (bot_id,owner_id,topic_id)=(src.bot_id,src.owner_id,src.topic_id)
        AND current_menu IN (source_id,jid);
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    INSERT INTO telegram_menu_edits(outbox_id,attempt,source_job,message_id,receipt_hash)
        VALUES(delivery,attempt_no,source_id,target,fingerprint);
    RETURN target;
END $$;

INSERT INTO atlas_migrations(version) VALUES(98);
\endif
COMMIT;
