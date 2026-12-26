BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=41) AS installed \gset
\if :installed
\else

-- Only a live executor can attest to an active session. Never copy account
-- identifiers, OAuth grants or private positions into the diagnostic.
ALTER TABLE walt_executors ADD COLUMN transport text CHECK (transport IN ('fixture','direct')),
    ADD COLUMN connected_space bigint;
CREATE FUNCTION walt_pulse(b bigint,o bigint,capacity int,ceiling_mode text,scope bigint,gen bigint,
    adapter text,connected boolean) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    valid boolean := walt_pulse(b,o,capacity,ceiling_mode,scope,gen);
BEGIN
    UPDATE walt_executors SET transport=adapter,
      connected_space=CASE WHEN valid AND connected AND scope<>0 THEN scope END
      WHERE bot_id=b AND owner_id=o AND pid=pg_backend_pid();
    RETURN valid;
END $$;

CREATE FUNCTION finish_status(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,quotes text)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    scope bigint;
    account text;
    protection text;
    extra text;
BEGIN
    IF NOT finish_status(p_bot,p_owner,p_job,p_attempt) THEN
        RETURN false;
    END IF;
    SELECT m.id INTO scope FROM jobs j JOIN updates u USING(bot_id,update_id)
        JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id)=(u.bot_id,u.owner_id,u.topic_id)
        JOIN memory_spaces m ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
        JOIN chat_profiles c ON c.bot_id=m.bot_id AND c.owner_id=m.owner_id AND c.profile->>'id'=m.provider_id::text
        WHERE j.id=p_job;
    SELECT CASE e.transport WHEN 'fixture' THEN 'эмулятор' WHEN 'direct' THEN 'прямой адаптер · запись недоступна' END||
        CASE WHEN e.connected_space=scope THEN ' · подключён' ELSE ' · нет сеанса в проекте' END
      INTO account FROM walt_executors e JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
      WHERE e.bot_id=p_bot AND e.owner_id=p_owner AND e.checked_at>=now()-interval '10 seconds';
    SELECT CASE
       WHEN bool_or(p.state='unsafe') THEN 'нарушена'
       WHEN bool_or(p.state='pending' OR p.valid_until IS NULL OR p.valid_until<=now()) THEN 'требует сверки'
       WHEN count(*)>0 THEN 'подтверждена на эмуляторе'
       ELSE 'нет отслеживаемых позиций' END INTO protection
      FROM walt_protection p JOIN walt_intents i ON p.entry_id=i.job_id
      WHERE i.space_id=scope AND p.state<>'closed';
    extra := format(E'\nКотировки — %s\nСчёт Walt — %s\nЗащита TP/SL — %s',
                    quotes,COALESCE(account,'нет свежих данных'),protection);
    UPDATE outbox SET payload=jsonb_set(payload,'{text}',to_jsonb((payload->>'text')||extra))
      WHERE job_id=p_job AND kind='local.sendMessage';
    RETURN true;
END $$;

INSERT INTO atlas_migrations(version) VALUES (41);
\endif
COMMIT;
