-- Refreshing just the tool capability on the same connection preserves the
-- owner's input. A new endpoint, model, key, permission or profile does not.
CREATE FUNCTION owner_reply_tool_upgrade(prior jsonb,current_profile jsonb)
RETURNS boolean LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT prior#>'{capabilities,tools}'='false' AND current_profile#>'{capabilities,tools}'='true'
       AND prior ?& ARRAY['id','model','base_url','secret_ref','version']
       AND current_profile ? 'version'
       AND jsonb_set(prior-'version','{capabilities,tools}','true')=current_profile-'version'
$$;

-- An owner message can remain kind=assistant when a handler answers directly
-- or the model fails before deciding an action. Its input still belongs to
-- the scoped inbox and is erased by redact_memory with other conversation data.
CREATE OR REPLACE FUNCTION assistant_reply_context(src updates,jid bigint) RETURNS jsonb
LANGUAGE plpgsql STABLE AS $$
DECLARE
    parent text := src.event->>'reply_to';
    original record;
BEGIN
    IF parent IS NULL OR parent !~ '^[1-9][0-9]{0,17}$' OR reply_text_allowed(src.event->>'text') IS NOT TRUE THEN
        RETURN NULL;
    END IF;
    IF src.event ? 'reply_from' AND src.event->>'reply_from' IS DISTINCT FROM src.owner_id::text THEN
        RETURN reply_context_before_owner(src,jid);
    END IF;

    SELECT j.id,j.state,u.event,u.received_at,u.memory_data,u.profile_revision,count(*) OVER () AS hits
      INTO original FROM updates u JOIN jobs j USING(bot_id,update_id)
      WHERE u.update_id>=0 AND u.event ? 'message_id' AND u.event->>'message_id'=parent
        AND u.event->>'kind' IN ('assistant','text','photo','document','voice')
        AND NOT u.event ?| ARRAY['prompt_id','shortcut','callback_id','button']
        AND (u.bot_id,u.owner_id,u.topic_id,u.memory_id,u.memory_generation)=
            (src.bot_id,src.owner_id,src.topic_id,src.memory_id,src.memory_generation);
    IF NOT FOUND THEN
        RETURN reply_context_before_owner(src,jid);
    END IF;
    IF original.hits<>1 OR NOT EXISTS (
        SELECT FROM memory_spaces m JOIN topics t USING(bot_id,owner_id,topic_id,project)
          JOIN chat_profiles c ON (c.bot_id,c.owner_id,c.revision)=(m.bot_id,m.owner_id,src.profile_revision)
          WHERE (m.id,m.generation,m.bot_id,m.owner_id,m.topic_id)=
                (src.memory_id,src.memory_generation,src.bot_id,src.owner_id,src.topic_id)
            AND c.profile->>'id'=m.provider_id::text
            AND (original.profile_revision=src.profile_revision OR (
                original.event->>'kind'='assistant' AND original.profile_revision=src.profile_revision-1
                AND EXISTS (SELECT FROM profile_versions v
                    WHERE (v.bot_id,v.owner_id,v.revision)=(src.bot_id,src.owner_id,original.profile_revision)
                      AND owner_reply_tool_upgrade(v.profile,c.profile))))) THEN
        RETURN NULL;
    END IF;
    -- Preserve the existing checks for captions, recorded answers and drafts.
    IF original.event->>'kind'<>'assistant' THEN
        RETURN reply_context_before_owner(src,jid);
    END IF;

    IF original.id>=jid OR original.state<>'succeeded' OR NOT original.memory_data
       OR original.received_at<=now()-interval '30 days' OR original.received_at>src.received_at
       OR original.event ?| ARRAY['assistant_action','assistant_usage','market_outlook','walt_request',
            'review_question','editorial_note','input_skipped','file_id','forward_origin']
       OR reply_text_allowed(original.event->>'text') IS NOT TRUE OR EXISTS (
            SELECT FROM memory_turns t WHERE t.job_id=original.id
              AND (t.space_id<>src.memory_id OR t.expires_at<=now() OR t.question<>original.event->>'text')) THEN
        RETURN NULL;
    END IF;
    -- A minimal envelope must not resolve an ambiguous bot receipt as owner input.
    IF NOT src.event ? 'reply_from' AND (EXISTS (
        SELECT FROM external_operations e JOIN jobs j ON j.id=e.job_id
          WHERE j.bot_id=src.bot_id AND e.external_id=parent AND e.state IN ('sent','simulated')
            AND e.operation IN ('local.sendMessage','local.sendPhoto')) OR EXISTS (
        SELECT FROM telegram_message_parts p JOIN outbox o ON o.id=p.outbox_id JOIN jobs j ON j.id=o.job_id
          WHERE j.bot_id=src.bot_id AND p.message_id=parent::bigint AND p.state IN ('sent','simulated'))) THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object('author','owner','kind','message','text',left(original.event->>'text',4096),
        'sent_utc',to_char(original.received_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI'));
END $$;
