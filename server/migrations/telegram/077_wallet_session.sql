BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=77) AS installed \gset
\if :installed
\else

-- A model suggestion alone cannot start, replace or revoke a Wallet grant.
-- Re-read the original turn before any conversion to a slash command.
ALTER FUNCTION assistant_decide(bigint,bigint,bigint,integer,jsonb) RENAME TO decide_before_wallet_session;
CREATE FUNCTION assistant_decide(b bigint,o bigint,jid bigint,attempt_no integer,request jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    op text := request#>>'{intent,action}';
    line text;
    scope bigint;
    pair text[];
BEGIN
    IF left(op,5)='walt_' OR request ? 'outlook' THEN
        SELECT owner_lower(btrim(u.event->>'text')),u.memory_id INTO line,scope
            FROM jobs j JOIN updates u USING(bot_id,update_id)
            JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
            WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.attempt=attempt_no
              AND j.state='running' AND j.lease_until>now() AND u.event->>'kind'='assistant';
        IF line IS NULL THEN
            RETURN '{"blocked":true}';
        END IF;
        pair := regexp_match(line,
            '^(?:можешь |можно |пожалуйста,? )?(?:расскажи|рассказать|объясни|сделай обзор|дай обзор) '||
            '(?:мне )?(?:про |о |об )?(?:монету |токен |пару )?([a-z0-9]{1,15})[-/ ]?(usdt|usdc)[?.! ]*$');
        IF pair IS NOT NULL AND left(op,5)='walt_' THEN
            RETURN jsonb_build_object('public_market_query',upper(pair[1]||' '||pair[2]));
        END IF;
        IF (op='walt_connect' AND line !~ '^(?:хочу |пожалуйста,? )?(?:подключи|подключить|connect) (wallet|walt)( mcp)?[!. ]*$')
           OR (op='walt_disconnect' AND line !~ '^(?:хочу |пожалуйста,? )?(?:отключи|отключить|disconnect) (wallet|walt)( mcp)?[!. ]*$') THEN
            RETURN '{"invalid":true}';
        END IF;
        IF request ? 'outlook' AND (pair IS NOT NULL OR wallet_context(scope)->'connected' IS DISTINCT FROM 'true'::jsonb) THEN
            request := request-'outlook';
        END IF;
    END IF;
    RETURN decide_before_wallet_session(b,o,jid,attempt_no,request);
END $$;

-- A single process and subaccount per owner. The access token, browser code,
-- session id, pending proposals and execution capabilities are never saved.
CREATE TABLE walt_grants (
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    space_id bigint NOT NULL REFERENCES walt_settings ON DELETE CASCADE,
    generation bigint NOT NULL,
    login_job bigint NOT NULL UNIQUE REFERENCES jobs,
    transport text NOT NULL CHECK (transport IN ('fixture','direct')),
    trade boolean NOT NULL,
    sealed bytea NOT NULL CHECK (octet_length(sealed) BETWEEN 29 AND 4124),
    PRIMARY KEY (bot_id,owner_id)
);

-- Retire the durable grant before attempting network revocation. A crash
-- during a disconnect cannot resurrect the old session on the next boot.
CREATE FUNCTION walt_drop_grant() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM walt_grants WHERE space_id=NEW.space_id;
    RETURN NEW;
END $$;
CREATE TRIGGER walt_drop_grant AFTER INSERT ON walt_requests
    FOR EACH ROW WHEN (NEW.proposal->>'op' IN ('disconnect','off','paper','connect','trade'))
    EXECUTE FUNCTION walt_drop_grant();

-- The original reset trigger removes the settings when no obligations
-- remain. Only an outstanding position or order may retain read monitoring.
CREATE FUNCTION walt_move_monitor_grant() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE walt_grants SET generation=NEW.generation WHERE space_id=NEW.id
        AND generation=OLD.generation AND walt_outstanding(NEW.id);
    RETURN NEW;
END $$;
CREATE TRIGGER walt_move_monitor_grant AFTER UPDATE OF generation ON memory_spaces
    FOR EACH ROW WHEN (NEW.generation<>OLD.generation) EXECUTE FUNCTION walt_move_monitor_grant();

-- A reset can commit between the generation lookup and the final check
-- inside walt_pulse. Serialize those two reads with /forget, then use a
-- fresh snapshot for the original scope and outstanding-order checks.
-- The lock ends with the heartbeat statement, before any provider I/O.
ALTER FUNCTION walt_session_generation(bigint,bigint,bigint,bigint,boolean) RENAME TO walt_monitor_generation;
CREATE FUNCTION walt_session_generation(b bigint,o bigint,scope bigint,gen bigint,connected boolean)
RETURNS bigint LANGUAGE plpgsql VOLATILE AS $$
BEGIN
    IF connected AND scope>0 THEN
        PERFORM 1 FROM memory_spaces m WHERE (m.id,m.bot_id,m.owner_id)=(scope,b,o) FOR SHARE OF m;
    END IF;
    RETURN walt_monitor_generation(b,o,scope,gen,connected);
END $$;

ALTER FUNCTION walt_complete_login(bigint,bigint,jsonb) RENAME TO login_before_wallet_session;
CREATE FUNCTION walt_complete_login(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    response jsonb := login_before_wallet_session(b,o,input-'sealed');
BEGIN
    IF response->'valid'='true' AND input->'success'='true' AND input ? 'sealed' THEN
        INSERT INTO walt_grants(bot_id,owner_id,space_id,generation,login_job,transport,trade,sealed)
            SELECT b,o,m.id,m.generation,s.login_job,e.transport,s.login_trade,decode(input->>'sealed','hex')
            FROM walt_executors e JOIN memory_spaces m ON (m.bot_id,m.owner_id,m.id)=(b,o,e.connected_space)
            JOIN walt_settings s ON s.space_id=m.id
            WHERE (e.bot_id,e.owner_id,e.pid)=(b,o,pg_backend_pid()) AND s.login_job=(input->>'job')::bigint
            ON CONFLICT (bot_id,owner_id) DO UPDATE SET space_id=excluded.space_id,generation=excluded.generation,
                login_job=excluded.login_job,transport=excluded.transport,trade=excluded.trade,sealed=excluded.sealed;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Session changed before storage';
        END IF;
    END IF;
    RETURN response;
END $$;

-- Validate the current executor and the original owner, topic, project,
-- generation, profile and transport both before and after the network read.
CREATE FUNCTION walt_grant(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    op text := input->>'op';
    grant_row walt_grants;
    m memory_spaces;
BEGIN
    IF op='notify' THEN
        FOR m IN SELECT * FROM memory_spaces WHERE bot_id=b AND owner_id=o AND walt_outstanding(id)
            AND id IS DISTINCT FROM (input->>'restored')::bigint LOOP
            PERFORM walt_monitor_notice(m.id,'⚠️ После перезапуска сверка приостановлена. Проверь заявки и защиту в Wallet. '||
                'Для продолжения подключи тот же субсчёт в исходном проекте через /walt readonly. Новые входы запрещены.');
        END LOOP;
        RETURN '{"ok":true}';
    END IF;
    IF op='discard' THEN
        DELETE FROM walt_grants g USING walt_executors e
            WHERE (g.bot_id,g.owner_id,g.login_job)=(b,o,(input->>'login')::bigint)
              AND (e.bot_id,e.owner_id,e.pid,e.transport)=(b,o,pg_backend_pid(),g.transport);
        RETURN '{"ok":true}';
    END IF;
    SELECT g.* INTO grant_row FROM walt_grants g
      JOIN walt_executors e USING(bot_id,owner_id,transport)
      JOIN walt_settings s ON s.space_id=g.space_id
      JOIN memory_spaces x ON (x.bot_id,x.owner_id,x.id,x.generation)=(b,o,g.space_id,g.generation)
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(b,o,x.topic_id,x.project)
      JOIN chat_profiles p ON (p.bot_id,p.owner_id)=(b,o) AND p.profile->>'id'=x.provider_id::text
      WHERE (g.bot_id,g.owner_id,e.pid)=(b,o,pg_backend_pid()) AND e.ceiling IN ('readonly','confirm')
        AND (NOT g.trade OR e.ceiling='confirm')
        AND (op='load' OR (g.login_job,g.generation)=((input->>'login')::bigint,(input->>'generation')::bigint))
        AND NOT EXISTS (SELECT FROM walt_requests r WHERE r.space_id=g.space_id
            AND r.proposal->>'op' IN ('connect','trade','off','disconnect','paper'))
      FOR UPDATE OF s,g FOR SHARE OF t,x,p;
    IF NOT FOUND THEN
        RETURN '{}';
    END IF;
    IF op='load' THEN
        RETURN jsonb_build_object('space',grant_row.space_id,'generation',grant_row.generation,
            'login',grant_row.login_job,'trade',grant_row.trade,'sealed',encode(grant_row.sealed,'hex'));
    ELSIF op='rotate' THEN
        UPDATE walt_grants SET sealed=decode(input->>'sealed','hex') WHERE login_job=grant_row.login_job;
    ELSIF op='resume' THEN
        UPDATE walt_settings SET mode='readonly',trading=false,login_trade=false,version=version+1
            WHERE space_id=grant_row.space_id AND mode='off' AND login_job IS NULL;
        IF NOT FOUND THEN
            RETURN '{}';
        END IF;
        UPDATE walt_executors SET connected_space=grant_row.space_id,checked_at=clock_timestamp()
            WHERE (bot_id,owner_id,pid)=(b,o,pg_backend_pid());
    ELSE
        RETURN '{}';
    END IF;
    RETURN '{"ok":true}';
END $$;

INSERT INTO atlas_migrations(version) VALUES(77);
\endif
COMMIT;
