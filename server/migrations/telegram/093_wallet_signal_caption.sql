BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=93) AS installed \gset
\if :installed
\else

-- A failed PNG render still has the verified plan in this market_run.
CREATE FUNCTION wallet_signal_text(card market_runs) RETURNS text LANGUAGE plpgsql STABLE STRICT AS $$
DECLARE
    symbol text := card.snapshot#>>'{instrument,contract}';
    side text := card.decision#>>'{levels,side}';
    step numeric := walt_amount(card.snapshot#>>'{instrument,step_units}')/100000000;
    entry numeric := walt_amount(card.decision#>>'{levels,entry}');
    stop numeric := walt_amount(card.decision#>>'{levels,stop}');
    target numeric := walt_amount(card.decision#>>'{levels,target}');
    risk numeric := walt_amount(card.decision#>>'{levels,risk_ticks}');
    rsi numeric := walt_amount(card.decision#>>'{indicators,rsi_bps}')/100;
    direction text;
    stamp text;
    fixture text := CASE WHEN card.snapshot#>>'{instrument,mode}'='fixture'
                         THEN ' · Синтетические данные' ELSE '' END;
BEGIN
    IF COALESCE(symbol,'') !~ '^[A-Z0-9]{1,15}-USDC$' OR side IS NULL OR side NOT IN ('long','short')
       OR COALESCE(step,0)<=0 OR COALESCE(entry,0)<=0 OR COALESCE(stop,0)<=0 OR COALESCE(target,0)<=0
       OR rsi IS NULL OR rsi NOT BETWEEN 0 AND 100 OR COALESCE(risk,0)<=0 OR card.period_end_ms IS NULL THEN
        RETURN 'Не удалось подготовить график и сводку сигнала.';
    END IF;

    direction := CASE side
        WHEN 'short' THEN CASE WHEN rsi<=40 THEN '🔴 Сильный шорт ' ELSE '🔴 Шорт ' END
        ELSE CASE WHEN rsi>=60 THEN '🟢 Сильный лонг ' ELSE '🟢 Лонг ' END
    END;
    stamp := to_char(to_timestamp((card.period_end_ms+1)::numeric/1000) AT TIME ZONE 'UTC','DD.MM HH24:MI');
    RETURN format(E'**%s%s**%s\n%s USDC · стоп %s · цель %s\nWallet MCP · закрытие %s UTC\n'||
                  E'Закрытие и EMA 12 %s EMA 26 · RSI 14 %s\nРиск до стопа ≈ %s%% цены входа с издержками\nГрафик недоступен.',
        direction,symbol,fixture,trim_scale(entry*step),trim_scale(stop*step),trim_scale(target*step),stamp,
        CASE side WHEN 'short' THEN 'ниже' ELSE 'выше' END,trim_scale(rsi),trim_scale(round(risk*100/entry,2)));
END $$;

-- The graphic caption already contains all market observations. Wallet
-- still checks the card, recent delivery and the owner's action rights.
CREATE OR REPLACE FUNCTION chart_before_signal_calculation(src updates,jid bigint,answer jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    card market_runs;
    title text;
    caption text;
    actions jsonb;
    cfg walt_settings;
    rendered boolean := jsonb_typeof(answer->'material')='object' AND NULLIF(answer->>'text','') IS NOT NULL;
BEGIN
    SELECT * INTO card FROM market_runs WHERE job_id=jid AND space_id=src.memory_id
        AND NOT shown AND valid_until>clock_timestamp() FOR UPDATE;
    IF NOT FOUND THEN
        RETURN '{"text":"Сигнал устарел. Запроси свежую карточку."}';
    END IF;
    IF src.event->>'kind'='wallet_scan' THEN
        UPDATE wallet_notifications SET last_sent=now(),last_close_ms=card.period_end_ms
          WHERE space_id=src.memory_id AND pending=jid AND wallet_can_notify(src.memory_id)
            AND (last_close_ms IS NULL OR last_close_ms<card.period_end_ms);
        IF NOT FOUND THEN
            RETURN '{"silent":true}';
        END IF;
    END IF;

    title := CASE card.decision#>>'{levels,side}' WHEN 'long' THEN '↗️ Лонг ' ELSE '↘️ Шорт ' END||
        (card.snapshot#>>'{instrument,base}');
    caption := CASE WHEN rendered THEN answer->>'text' ELSE wallet_signal_text(card) END;
    actions := jsonb_build_array(wallet_button(title,'signal_rate',jid,'open'),
        wallet_button('⚡ Следующий сигнал','next',jid),wallet_button('🔄 Обновить график','refresh',jid));
    SELECT * INTO cfg FROM walt_settings WHERE space_id=src.memory_id;
    IF cfg.mode IS DISTINCT FROM 'confirm' OR NOT cfg.trading THEN
        actions := actions-0;
        caption := caption||E'\nТолько чтение. Подготовка и отправка заявок отключены.';
    ELSIF NOT cfg.wallet_policies ? (card.snapshot#>>'{instrument,contract}') THEN
        actions := actions-0;
        caption := caption||E'\nДля предпросмотра задай лимиты через /walt limits и запроси новый сигнал.';
    END IF;
    UPDATE market_runs SET shown=true WHERE job_id=jid;
    RETURN jsonb_build_object('text',caption,'buttons',actions)||
        CASE WHEN rendered THEN jsonb_build_object('material',answer->'material') ELSE '{}' END;
END $$;

-- The executor can return the reason for one contract. Never apply the
-- best-ranked result's reason to every contract in a scan.
CREATE FUNCTION wallet_no_signal_note(symbol text,response jsonb) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE
        WHEN NOT COALESCE(symbol,'') ~ '^[A-Z0-9]{1,15}-USDC$' THEN
            'Подходящих условий нет среди проверенных контрактов Wallet.'
        ELSE symbol||' · нет сигнала. '||CASE
            WHEN response#>>'{snapshot,instrument,contract}' IS DISTINCT FROM symbol THEN
                'Данных для определения причины недостаточно.'
            ELSE CASE response#>>'{decision,reason}'
                WHEN 'weak_trend' THEN 'EMA, RSI и ATR по закрытым свечам не дали совместного сигнала.'
                WHEN 'gap' THEN 'В ряду закрытых свечей есть пропуск.'
                WHEN 'stale' THEN 'Нет последней ожидаемой закрытой свечи.'
                WHEN 'warmup' THEN 'Для индикаторов нужно 40 закрытых свечей подряд.'
                WHEN 'costs' THEN 'Уровни не прошли проверку с учётом издержек.'
                WHEN 'precision' THEN 'Цены свечей не прошли проверку точности.'
                ELSE 'Данных для определения причины недостаточно.'
            END
        END
    END
$$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_wallet_signal_reason;
CREATE FUNCTION finish_dialog(b bigint,o bigint,jid bigint,attempt_no integer,answer jsonb,ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    r jsonb := answer->'walt_response';
    note text;
    finished boolean;
BEGIN
    IF r IS NOT NULL AND NOT r ? 'error' AND r#>>'{decision,status}' IS DISTINCT FROM 'candidate' THEN
        SELECT wallet_no_signal_note(req.proposal->>'symbol',r) INTO note
          FROM walt_requests req JOIN walt_executors e ON e.bot_id=b AND e.owner_id=o AND e.pid=pg_backend_pid()
          WHERE req.job_id=jid AND req.attempt=attempt_no AND req.started
            AND req.proposal->>'op'='signal' AND NOT req.proposal ? 'background';
    END IF;
    finished := finish_before_wallet_signal_reason(b,o,jid,attempt_no,answer,ttl);
    IF finished AND note IS NOT NULL THEN
        UPDATE outbox SET payload=jsonb_set(payload,'{text}',to_jsonb(note))
          WHERE job_id=jid AND kind='local.sendMessage' AND payload->>'text'='Подходящих условий нет. Данные из Wallet MCP.';
    END IF;
    RETURN finished;
END $$;

INSERT INTO atlas_migrations(version) VALUES(93);
\endif
COMMIT;
