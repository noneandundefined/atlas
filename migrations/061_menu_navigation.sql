BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=61) AS installed \gset
\if :installed
\else

-- The outbox keeps each version and its own delivery receipt. Only the edit
-- attempt needs a separate record: a rejected edit may be followed by a send.
CREATE TABLE telegram_menu_edits (
    outbox_id bigint NOT NULL REFERENCES outbox ON DELETE CASCADE,
    attempt integer NOT NULL,
    source_job bigint NOT NULL REFERENCES jobs,
    message_id bigint NOT NULL CHECK (message_id>0),
    state text NOT NULL DEFAULT 'unknown'
        CHECK (state IN ('unknown','sent','unchanged','fallback','retry','failed')),
    PRIMARY KEY (outbox_id,attempt)
);
CREATE INDEX telegram_menu_source ON telegram_menu_edits(source_job);

CREATE FUNCTION telegram_menu_target(delivery bigint,jid bigint,attempt_no integer)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    previous bigint;
    target bigint;
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE j.id=jid;
    IF src.event->>'kind'='callback' THEN
        SELECT b.job_id INTO previous FROM buttons b
          WHERE b.job_id=(src.event->>'message_id')::bigint AND b.token::text=src.event->>'button'
            AND b.used_at IS NOT NULL AND (b.reserved_by IS NULL OR b.reserved_by=jid)
            AND (b.action IN ('select','providers','custom','protocols','address','keys','models',
                'review','activate','manual','search','tooken_add','cancel','setup_home','channel_nav','running_menu')
                OR left(b.action,6)='saved_' OR left(b.action,4)='mcp_')
            AND (b.action<>'mcp_walt' OR b.selection->>'op' IS DISTINCT FROM 'signal_rate'
                 OR EXISTS (SELECT FROM buttons WHERE job_id=jid AND action='mcp_walt'
                            AND selection->>'op'='signal_rate'));
    ELSIF src.event ? 'prompt_id' THEN
        SELECT job_id INTO previous FROM prompts WHERE job_id=(src.event->>'prompt_id')::bigint
          AND action IN ('name_input','address_input','search_input','model_input','rename_input',
                         'mcp_url','mcp_args','mcp_key');
    ELSIF src.event ? 'tooken_key' THEN
        previous := (src.event->>'tooken_menu')::bigint;
    ELSIF src.event->>'kind'='channel_info' THEN
        previous := (src.event->>'channel_menu')::bigint;
    ELSIF src.event->>'kind' IN ('walt_connected','walt_login_failed') THEN
        previous := (src.event->>'login_job')::bigint;
    END IF;
    IF previous IS NULL OR previous>=jid THEN
        RETURN NULL;
    END IF;

    -- Never derive a destination from an incoming Telegram message number.
    -- Only a confirmed text receipt in this conversation may be edited.
    SELECT e.external_id::bigint INTO target
      FROM external_operations e JOIN jobs j ON j.id=e.job_id
      JOIN updates u USING(bot_id,update_id) JOIN topics t USING(bot_id,owner_id,topic_id)
      WHERE e.job_id=previous AND e.operation='local.sendMessage' AND e.state='sent'
        AND e.external_id ~ '^[1-9][0-9]{0,17}$'
        AND (u.bot_id,u.owner_id,u.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
        AND (t.current_menu=jid OR (src.event->>'kind' IN ('walt_connected','walt_login_failed')
                                    AND t.current_menu=previous))
        AND NOT EXISTS (SELECT FROM telegram_menu_edits a WHERE a.source_job=previous
                        AND a.state IN ('sent','unchanged','fallback'));
    IF target IS NULL THEN
        RETURN NULL;
    END IF;

    -- OAuth completes outside finish_job. Retire the consent keyboard only
    -- if it is still the active page, including a retry of the same notice.
    IF src.event->>'kind' IN ('walt_connected','walt_login_failed') THEN
        UPDATE topics SET current_menu=jid
          WHERE (bot_id,owner_id,topic_id)=(src.bot_id,src.owner_id,src.topic_id)
            AND current_menu IN (previous,jid);
        IF NOT FOUND THEN
            RETURN NULL;
        END IF;
    END IF;

    INSERT INTO telegram_menu_edits(outbox_id,attempt,source_job,message_id)
      VALUES(delivery,attempt_no,previous,target);
    RETURN target;
END $$;

INSERT INTO atlas_migrations(version) VALUES(61);
\endif
COMMIT;
