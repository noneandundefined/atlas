BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=53) AS installed \gset
\if :installed
\else

-- The emergency interlock is still applied at intake, including when both
-- workers are down. Its acknowledgement must not advertise a test journal.
CREATE FUNCTION private_telegram_enqueue(b bigint,o bigint,ev jsonb,capacity integer)
RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    IF NOT telegram_enqueue(b,o,ev,capacity) THEN
        RETURN false;
    END IF;
    IF ev->>'kind'='text' AND ev->>'text'='/walt halt' THEN
        UPDATE outbox x SET payload=jsonb_set(x.payload,'{text}',to_jsonb(format(
            E'⛔ Walt · новые входы запрещены во всех темах. Открытые позиции и уже отправленные заявки остаются.\nСнять запрет — /walt resume %s',j.id)))
          FROM jobs j WHERE j.bot_id=b AND j.update_id=(ev->>'update_id')::bigint
            AND j.reason='walt_halt' AND x.job_id=j.id AND x.kind='local.sendMessage';
    END IF;
    RETURN true;
END $$;

-- Keep the base health report and local stop, omitting simulated TP/SL.
CREATE FUNCTION finish_private_status(b bigint,o bigint,jid bigint,attempt_no integer,quotes text)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    account text;
    extra text;
BEGIN
    IF NOT finish_status(b,o,jid,attempt_no) THEN
        RETURN false;
    END IF;
    SELECT CASE WHEN e.connected_space=m.id THEN 'подключён · только чтение'
                ELSE 'нет сеанса в этом проекте' END INTO account
      FROM walt_executors e JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
      JOIN jobs j ON j.bot_id=e.bot_id AND j.id=jid
      JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id)=(u.bot_id,u.owner_id,u.topic_id)
      LEFT JOIN chat_profiles p ON (p.bot_id,p.owner_id)=(t.bot_id,t.owner_id)
      LEFT JOIN memory_spaces m ON (m.bot_id,m.owner_id,m.topic_id,m.project,m.provider_id::text)=
          (t.bot_id,t.owner_id,t.topic_id,t.project,p.profile->>'id')
      WHERE (e.bot_id,e.owner_id)=(b,o) AND e.transport='direct' AND e.ceiling='readonly'
        AND e.checked_at>=now()-interval '10 seconds';
    extra := format(E'\nКотировки — %s\nСчёт Walt — %s',
        CASE WHEN quotes LIKE 'демо%' THEN 'источник отключён' ELSE quotes END,
        COALESCE(account,'нет свежих данных'));
    UPDATE outbox SET payload=jsonb_set(payload,'{text}',to_jsonb(
        CASE WHEN EXISTS (SELECT FROM walt_executors WHERE (bot_id,owner_id)=(b,o)
                          AND (transport IS DISTINCT FROM 'direct' OR ceiling<>'readonly'))
             THEN regexp_replace(payload->>'text',E'\nWalt — [^\n]*',E'\nWalt — прямое чтение недоступно')
             ELSE payload->>'text' END||extra))
      WHERE job_id=jid AND kind='local.sendMessage';
    RETURN true;
END $$;

-- Gate only the direct Telegram route. The offline fixture continues to
-- exercise its own grant, preview, approval and reconciliation lifecycle.
ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_private;
CREATE FUNCTION finish_dialog(b bigint,o bigint,jid bigint,attempt_no integer,answer jsonb,ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    line text;
    engine walt_executors;
    permitted boolean;
    resumed boolean;
    ok boolean;
BEGIN
    IF answer->'private_walt' IS DISTINCT FROM 'true'::jsonb OR NOT answer ? 'walt_request' THEN
        RETURN finish_before_private(b,o,jid,attempt_no,answer,ttl);
    END IF;

    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE (j.bot_id,u.owner_id,j.id,j.attempt)=(b,o,jid,attempt_no)
        AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j;
    IF NOT FOUND THEN
        RETURN false;
    END IF;
    line := btrim(regexp_replace(src.event->>'text',' +',' ','g'));
    resumed := line ~ '^/walt resume [0-9]+$';
    IF src.event->>'kind'='callback' THEN
        -- Actual scope, message, expiration and operation checks remain in
        -- walt_decide(). Never pass an old trade approval to that function.
        permitted := EXISTS (SELECT FROM buttons btn WHERE btn.reserved_by=jid AND btn.action='mcp_walt'
            AND btn.token::text=src.event->>'button' AND
            (btn.selection->>'op' IN ('connect','account','positions','disconnect')
             OR (btn.selection->>'op'='signal_rate' AND EXISTS (
                SELECT FROM market_runs r WHERE r.job_id=btn.job_id AND r.space_id=src.memory_id
                  AND r.snapshot#>>'{instrument,mode}'='direct'))));
    ELSIF src.event->>'kind'='text' THEN
        permitted := line ~ '^/walt (connect|disconnect|mode (readonly|off)|contracts|watches|unwatch [0-9]+|watch .+|(account|price|positions|orders|results)( [A-Z0-9]{1,15}-USDC)?)$';
    ELSE
        permitted := src.event->>'kind'='walt_tick';
    END IF;

    SELECT e.* INTO engine FROM walt_executors e
      JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
      WHERE (e.bot_id,e.owner_id)=(b,o) AND e.transport='direct' AND e.ceiling='readonly'
        AND e.checked_at>now()-interval '10 seconds' FOR SHARE OF e;
    IF resumed THEN
        -- Retain the original owner-wide check against the active halt ID.
        ok := finish_before_private(b,o,jid,attempt_no,answer,ttl);
        IF ok AND EXISTS (SELECT FROM walt_halts WHERE (bot_id,owner_id,resumed_by)=(b,o,jid)) THEN
            UPDATE outbox SET payload=jsonb_set(payload,'{text}',to_jsonb('Запрет снят. Walt доступен только для чтения.'::text))
              WHERE job_id=jid AND kind='local.sendMessage';
        END IF;
        RETURN ok;
    ELSIF NOT COALESCE(permitted,false) THEN
        answer := jsonb_build_object('text','Walt доступен только для чтения. Можно проверить субсчёт, цены и позиции. Исполнение заявок отключено.',
                                      'buttons','[]'::jsonb);
    ELSIF engine.pid IS NULL THEN
        IF src.event->>'kind'='walt_tick' THEN
            UPDATE jobs SET state='cancelled',reason='walt_unavailable',lease_until=NULL WHERE id=jid;
            RETURN true;
        END IF;
        answer := jsonb_build_object('text','Нет связи с исполнителем Walt для чтения. Проверь состояние бота.');
    END IF;
    RETURN finish_before_private(b,o,jid,attempt_no,answer,ttl);
END $$;

INSERT INTO atlas_migrations(version) VALUES (53);
\endif
COMMIT;
