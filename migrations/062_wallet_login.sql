BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=62) AS installed \gset
\if :installed
\else

-- Consume the grant and enqueue exactly one owner notice with the existing
-- checks on login job, scope, generation, executor and emergency stop.
ALTER FUNCTION walt_complete_login(bigint,bigint,jsonb) RENAME TO login_before_receipt;
CREATE FUNCTION walt_complete_login(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    result jsonb := login_before_receipt(b,o,input);
    original bigint := (input->>'job')::bigint;
    connected boolean := input->'success'='true'::jsonb;
    stage text := input->>'stage';
    notice bigint;
    topic bigint;
    fixture boolean;
    body text;
    detail text;
    valid_until timestamptz;
    back_token uuid;
    retry_token uuid;
BEGIN
    IF result->'valid' IS DISTINCT FROM 'true'::jsonb OR NOT input ? 'success' THEN
        RETURN result;
    END IF;

    SELECT j.id,u.topic_id,e.transport='fixture',x.payload->>'text'
      INTO STRICT notice,topic,fixture,body
      FROM jobs j JOIN updates u USING(bot_id,update_id) JOIN walt_executors e USING(bot_id,owner_id)
      JOIN outbox x ON x.job_id=j.id AND x.kind='local.sendMessage'
      WHERE j.bot_id=b AND u.owner_id=o AND u.event->'login_job'=input->'job'
        AND u.event->>'kind' IN ('walt_connected','walt_login_failed');

    -- Only fixed, local descriptions can enter the event, browser or chat.
    IF connected THEN
        IF stage='limited' AND input->'trade'='true'::jsonb THEN
            body := CASE WHEN fixture THEN E'🧪 Эмулятор Wallet\n' ELSE '' END ||
                E'✅ Wallet MCP подключён. Доступ к данным подтверждён.\n' ||
                'Готовность к торговле пока не подтверждена. Проверь агентский счёт в Wallet. ' ||
                'Перед заявкой я проверю доступ ещё раз.';
        ELSE
            stage := 'connected';
        END IF;
    ELSE
        detail := CASE stage
            WHEN 'denied' THEN 'Wallet не выдал разрешение на вход.'
            WHEN 'expired' THEN 'Время входа истекло.'
            WHEN 'token' THEN 'Бот получил ответ Wallet, но не смог обменять одноразовый код на доступ.'
            WHEN 'scope' THEN 'Wallet не подтвердил запрошенные права. Проверь выбранный агентский счёт и разрешения.'
            WHEN 'restricted' THEN 'Wallet ограничил доступ. Проверь доступность сервиса в Wallet.'
            WHEN 'unavailable' THEN 'Связь с Wallet прервалась. Попробуй позже.'
            WHEN 'initialize' THEN 'Wallet выдал доступ, но не удалось начать сеанс MCP.'
            WHEN 'catalog' THEN 'Не удалось получить список инструментов Wallet MCP.'
            WHEN 'guide' THEN 'Не удалось получить инструкции Wallet MCP.'
            WHEN 'readiness' THEN 'Не удалось проверить состояние агентского счёта в Wallet MCP.'
        END;
        IF detail IS NULL THEN
            stage := 'unknown';
            detail := 'Не удалось подтвердить доступ.';
        END IF;
        body := CASE WHEN fixture THEN E'🧪 Эмулятор Wallet\n' ELSE '' END ||
            E'⚠️ Wallet MCP не подключён.\n' || detail ||
            CASE WHEN stage='restricted' THEN '' ELSE E'\nДля нового входа напиши «Подключи Wallet».' END;

        -- Keep a newer menu intact and never extend the original button TTL.
        SELECT k.expires_at INTO valid_until FROM buttons k JOIN topics t ON k.job_id=t.current_menu
          WHERE k.job_id=original AND k.action='mcp_home' AND (t.bot_id,t.owner_id,t.topic_id)=(b,o,topic)
            AND k.used_at IS NULL AND k.reserved_by IS NULL AND k.expires_at>clock_timestamp();
        IF FOUND AND stage<>'restricted' AND input->'trade'='true'::jsonb THEN
            INSERT INTO buttons(job_id,action,selection,expires_at)
              VALUES(notice,'mcp_walt','{"op":"connect"}',valid_until) RETURNING token INTO retry_token;
            INSERT INTO buttons(job_id,action,selection,expires_at)
              VALUES(notice,'mcp_home','{}',valid_until) RETURNING token INTO back_token;
            UPDATE topics SET current_menu=notice WHERE (bot_id,owner_id,topic_id)=(b,o,topic);
            UPDATE outbox SET payload=jsonb_set(payload,'{reply_markup}',jsonb_build_object(
                'inline_keyboard',jsonb_build_array(
                    jsonb_build_array(jsonb_build_object('text','🔌 Подключить Wallet','callback_data',retry_token)),
                    jsonb_build_array(jsonb_build_object('text','⬅️ Назад','callback_data',back_token)))))
              WHERE job_id=notice AND kind='local.sendMessage';
        END IF;
    END IF;

    UPDATE updates u SET event=u.event||jsonb_build_object('wallet_status',stage)
      FROM jobs j WHERE j.id=notice AND (j.bot_id,j.update_id)=(u.bot_id,u.update_id);
    UPDATE outbox SET payload=jsonb_set(payload,'{text}',to_jsonb(body))
      WHERE job_id=notice AND kind='local.sendMessage';
    RETURN result||jsonb_build_object('message',body);
END $$;

INSERT INTO atlas_migrations(version) VALUES(62);
\endif
COMMIT;
