BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=54) AS installed \gset
\if :installed
\else

-- Bind the requested scope to the one pending browser flow. A read grant
-- cannot be promoted in place and reconnecting never re-arms a schedule.
ALTER TABLE walt_settings ADD COLUMN login_trade boolean NOT NULL DEFAULT false;

-- This flag is only a status hint for the owner. The executor checks the
-- actual grant, guide and operation again for each preview and execution.
ALTER TABLE walt_executors ADD COLUMN unattended boolean NOT NULL DEFAULT false;
CREATE FUNCTION walt_pulse(b bigint,o bigint,capacity int,ceiling_mode text,scope bigint,gen bigint,
    adapter text,connected boolean,autonomous boolean) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    valid boolean := walt_pulse(b,o,capacity,ceiling_mode,scope,gen,adapter,connected);
BEGIN
    UPDATE walt_executors SET unattended=valid AND connected AND autonomous AND ceiling_mode='auto'
      WHERE bot_id=b AND owner_id=o AND pid=pg_backend_pid();
    RETURN valid;
END $$;

ALTER FUNCTION walt_summary(bigint,bigint,jsonb,jsonb,boolean) RENAME TO walt_before_trade_login;
CREATE FUNCTION walt_summary(scope bigint,jid bigint,p jsonb,r jsonb,fixture boolean)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    body text;
BEGIN
    IF r ? 'link' AND p->>'op' IN ('trade','connect') THEN
        UPDATE walt_settings SET login_trade=p->>'op'='trade' WHERE space_id=scope;
        IF p->>'op'='trade' THEN
            IF r->'trade' IS DISTINCT FROM 'true'::jsonb OR NOT EXISTS (
                SELECT FROM walt_executors WHERE pid=pg_backend_pid() AND ceiling IN ('confirm','auto')) THEN
                RETURN 'Торговый доступ не разрешён. Проверь настройки исполнителя.';
            END IF;
            UPDATE walt_executors SET connected_space=NULL WHERE pid=pg_backend_pid();
            UPDATE walt_settings SET login_job=jid,login_until=clock_timestamp()+interval '3 minutes'
              WHERE space_id=scope;
            RETURN E'🔐 Торговый доступ Walt · perps.trade\nВыбери агентский субсчёт и подтверди право открывать позиции в течение трёх минут. '||
                CASE WHEN fixture THEN '🧪 Эмулятор Walt.' ELSE 'Это реальные сделки с риском потери средств.' END||
                E' Автоматические входы выключены.\n'||(r->>'link');
        END IF;
    END IF;
    body := walt_before_trade_login(scope,jid,p,r,fixture);
    IF NOT fixture THEN
        body := replace(body,'perps.trade · демо','perps.trade');
        IF p->>'op'='price' AND NOT r ? 'error' AND EXISTS (
            SELECT FROM buttons bt JOIN walt_executors e ON e.pid=pg_backend_pid()
              WHERE bt.reserved_by=jid AND bt.selection->>'op'='signal_rate'
                AND e.transport='direct' AND e.ceiling IN ('confirm','auto')) THEN
            body := body||E'\n\nДля входа по сигналу напиши «Настрой торговлю».';
        END IF;
    END IF;
    RETURN body;
END $$;

CREATE OR REPLACE FUNCTION walt_complete_login(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    scope bigint := (input->>'space')::bigint;
    original bigint := (input->>'job')::bigint;
    topic bigint;
    fixture boolean;
    connected boolean;
    incoming bigint;
    jid bigint;
    kind_name text;
    body text;
BEGIN
    SELECT m.topic_id,e.transport='fixture' INTO topic,fixture
      FROM walt_settings s JOIN memory_spaces m ON m.id=s.space_id
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON p.bot_id=b AND p.owner_id=o AND p.profile->>'id'=m.provider_id::text
      JOIN jobs j ON j.id=s.login_job JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
      JOIN walt_executors e ON e.bot_id=b AND e.owner_id=o AND e.pid=pg_backend_pid()
      WHERE s.space_id=scope AND s.login_job=original AND s.login_until>clock_timestamp()
        AND m.bot_id=b AND m.owner_id=o AND m.generation=(input->>'generation')::bigint
        AND s.mode='off' AND NOT s.trading AND j.state='succeeded' AND j.bot_id=b AND u.owner_id=o
        AND u.topic_id=m.topic_id AND u.memory_id=scope AND u.memory_generation=m.generation
        AND e.transport IS NOT NULL AND s.login_trade=COALESCE((input->>'trade')::boolean,false)
        AND (e.ceiling IN ('confirm','auto') OR (e.ceiling='readonly' AND NOT s.login_trade))
        AND (NOT s.login_trade OR s.policy IS NOT NULL)
        AND NOT EXISTS (SELECT FROM walt_requests r WHERE r.space_id=scope AND r.job_id>original
          AND r.proposal->>'op' IN ('connect','trade','off','disconnect','paper'))
      FOR UPDATE OF e FOR SHARE OF t,m,p FOR UPDATE OF s;
    IF NOT FOUND THEN
        RETURN '{"valid":false}';
    END IF;
    IF NOT input ? 'success' THEN
        RETURN '{"valid":true}';
    END IF;

    connected := input->'success'='true'::jsonb;
    IF input->'trade'='true'::jsonb AND EXISTS (
        SELECT FROM walt_halts h WHERE h.bot_id=b AND h.owner_id=o
          AND (h.resumed_by IS NULL OR h.resumed_by>=original)) THEN
        -- A browser callback already in flight cannot override an emergency stop.
        UPDATE walt_settings SET login_until=NULL WHERE space_id=scope;
        RETURN '{"valid":false}';
    END IF;
    UPDATE walt_settings SET login_until=NULL,trading=connected AND login_trade,
      mode=CASE WHEN connected AND login_trade THEN 'confirm' WHEN connected THEN 'readonly' ELSE 'off' END
      WHERE space_id=scope;
    UPDATE walt_executors SET connected_space=CASE WHEN connected THEN scope END,checked_at=clock_timestamp()
      WHERE bot_id=b AND owner_id=o AND pid=pg_backend_pid();

    incoming := -nextval('scheduled_update_ids');
    kind_name := CASE WHEN connected THEN 'walt_connected' ELSE 'walt_login_failed' END;
    body := walt_login_message(connected,fixture);
    IF connected AND input->'trade'='true'::jsonb THEN
        body := CASE WHEN fixture THEN E'🧪 Эмулятор Walt\n' ELSE '' END ||
            E'✅ Walt успешно подключён для торговли.\nАвтоматические входы выключены. Напиши «Дай сигнал» и нажми «Лонг» или «Шорт» на карточке. Перед отправкой заявки я покажу условия и попрошу подтвердить их.';
    END IF;
    INSERT INTO updates(bot_id,owner_id,topic_id,update_id,event,memory_data)
      VALUES(b,o,topic,incoming,jsonb_build_object('kind',kind_name,'topic_id',topic,
             'update_id',incoming,'login_job',original),true);
    INSERT INTO jobs(bot_id,update_id,fast,state,reason)
      VALUES(b,incoming,true,'succeeded',kind_name) RETURNING id INTO jid;
    INSERT INTO outbox(job_id,kind,payload) VALUES(jid,'local.sendMessage',
        jsonb_strip_nulls(jsonb_build_object('chat_id',o,'message_thread_id',NULLIF(topic,0),'text',body)));
    INSERT INTO external_operations VALUES(jid,'local.sendMessage',NULL,'pending');
    RETURN '{"valid":true}';
END $$;

-- A delayed notification must still belong to the same owner, project,
-- provider and live executor when the Telegram sender picks it up.
CREATE OR REPLACE FUNCTION walt_connection_current(src updates) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT FROM memory_spaces m JOIN walt_settings s ON s.space_id=m.id
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON p.bot_id=m.bot_id AND p.owner_id=m.owner_id AND p.profile->>'id'=m.provider_id::text
      JOIN walt_executors e ON e.bot_id=m.bot_id AND e.owner_id=m.owner_id
      JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
      WHERE m.id=src.memory_id AND m.generation=src.memory_generation AND m.bot_id=src.bot_id
        AND m.owner_id=src.owner_id AND m.topic_id=src.topic_id AND s.login_job=(src.event->>'login_job')::bigint
        AND s.login_until IS NULL AND e.checked_at>now()-interval '45 seconds'
        AND src.received_at>now()-interval '3 minutes'
        AND ((src.event->>'kind'='walt_connected' AND e.connected_space=m.id
            AND ((s.mode='readonly' AND NOT s.login_trade) OR (s.login_trade AND s.trading AND s.mode IN ('confirm','auto'))))
          OR (src.event->>'kind'='walt_login_failed' AND e.connected_space IS NULL AND s.mode='off')))
$$;

CREATE OR REPLACE FUNCTION finish_private_status(b bigint,o bigint,jid bigint,attempt_no integer,quotes text)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    account text;
    extra text;
BEGIN
    IF NOT finish_status(b,o,jid,attempt_no) THEN
        RETURN false;
    END IF;
    SELECT CASE WHEN e.connected_space=m.id AND s.trading AND s.mode='auto' THEN 'подключён · проверь срок автовходов в настройках торговли'
                WHEN e.connected_space=m.id AND s.trading AND s.mode='confirm' THEN 'подключён · входы с подтверждением'
                WHEN e.connected_space=m.id THEN 'подключён · только чтение'
                ELSE 'нет сеанса в этом проекте' END INTO account
      FROM walt_executors e JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
      JOIN jobs j ON j.bot_id=e.bot_id AND j.id=jid
      JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id)=(u.bot_id,u.owner_id,u.topic_id)
      LEFT JOIN chat_profiles p ON (p.bot_id,p.owner_id)=(t.bot_id,t.owner_id)
      LEFT JOIN memory_spaces m ON (m.bot_id,m.owner_id,m.topic_id,m.project,m.provider_id::text)=
          (t.bot_id,t.owner_id,t.topic_id,t.project,p.profile->>'id')
      LEFT JOIN walt_settings s ON s.space_id=m.id
      WHERE (e.bot_id,e.owner_id)=(b,o) AND e.transport='direct' AND e.ceiling IN ('readonly','confirm','auto')
        AND e.checked_at>=now()-interval '10 seconds';
    extra := format(E'\nКотировки — %s\nСчёт Walt — %s',
        CASE WHEN quotes LIKE 'демо%' THEN 'источник отключён' ELSE quotes END,
        COALESCE(account,'нет свежих данных'));
    UPDATE outbox SET payload=jsonb_set(payload,'{text}',to_jsonb(
        CASE WHEN EXISTS (SELECT FROM walt_executors WHERE (bot_id,owner_id)=(b,o)
                          AND (transport IS DISTINCT FROM 'direct' OR ceiling NOT IN ('readonly','confirm','auto')))
             THEN regexp_replace(payload->>'text',E'\nWalt — [^\n]*',E'\nWalt — прямое чтение недоступно')
             ELSE payload->>'text' END||extra))
      WHERE job_id=jid AND kind='local.sendMessage';
    RETURN true;
END $$;

-- operationId is not proof of an order. For real accounts bind only the
-- order id in the execution receipt, and leave an ambiguous write unknown.
ALTER TABLE walt_intents ALTER COLUMN order_id TYPE text USING order_id::text,
    ALTER COLUMN order_id DROP NOT NULL,
    ADD COLUMN live boolean NOT NULL DEFAULT false;

ALTER FUNCTION walt_result(walt_intents) RENAME TO walt_before_live_result;
CREATE FUNCTION walt_result(item walt_intents) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT CASE
        WHEN NOT item.live THEN walt_before_live_result(item)
        WHEN item.order_id IS NULL THEN format(
            E'#%s · %s %s · результат неизвестен.\nWalt не вернул номер заявки. Повтор запрещён. Проверь историю ордеров и открытые позиции в Walt.',
            item.preview_id,item.symbol,item.arguments->>'side')
        ELSE replace(walt_before_live_result(item),'Проверь /walt reconcile','Напиши «Сверь заявки»')
    END
$$;

ALTER FUNCTION walt_reconcile(bigint,bigint,jsonb) RENAME TO walt_before_receipt;
CREATE FUNCTION walt_reconcile(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    receipt text := input->>'order';
    jid bigint := (input->>'job')::bigint;
    report jsonb;
BEGIN
    IF receipt ~ '^[A-Za-z0-9._:-]{1,128}$' THEN
        UPDATE walt_intents i SET order_id=receipt FROM walt_requests r
          JOIN jobs j ON j.id=r.job_id JOIN updates u USING(bot_id,update_id)
          JOIN walt_executors e ON e.bot_id=b AND e.owner_id=o AND e.pid=pg_backend_pid()
          WHERE i.job_id=jid AND j.id=jid AND j.bot_id=b AND u.owner_id=o AND j.state='running'
            AND r.started AND r.space_id=i.space_id AND r.proposal ? 'signal_job'
            AND i.state='unknown' AND i.order_id IS NULL AND i.live=(e.transport='direct')
            AND NOT EXISTS (SELECT FROM walt_intents WHERE order_id=receipt);
        IF FOUND THEN
            UPDATE external_operations SET external_id=receipt WHERE job_id=jid
              AND operation IN ('fixture.walt.execute','walt.execute');
        END IF;
    END IF;
    report := walt_before_receipt(b,o,input);
    IF report ? 'report' AND EXISTS (SELECT FROM walt_executors WHERE pid=pg_backend_pid() AND transport='direct') THEN
        UPDATE external_operations x SET state=i.state FROM walt_intents i JOIN jobs j ON i.job_id=j.id
          JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
          WHERE x.job_id=i.job_id AND x.operation='walt.execute' AND x.state<>i.state AND i.live
            AND j.bot_id=b AND u.owner_id=o AND (i.job_id=jid OR EXISTS (
              SELECT FROM walt_requests r WHERE r.job_id=jid AND r.space_id=i.space_id
                AND r.proposal->>'op'='reconcile' AND r.proposal->>'symbol'=i.symbol));
        RETURN jsonb_build_object('report',replace(report->>'report','ДЕМО · сверка Walt','Сверка Walt'));
    END IF;
    RETURN report;
END $$;

CREATE OR REPLACE FUNCTION walt_recover_review() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    item walt_intents;
    src updates;
BEGIN
    SELECT * INTO item FROM walt_intents WHERE job_id=OLD.id;
    IF NOT FOUND THEN
        RETURN NEW;
    END IF;
    SELECT u.* INTO src FROM updates u JOIN memory_spaces m
      ON m.id=u.memory_id AND m.generation=u.memory_generation AND m.owner_id=u.owner_id AND m.bot_id=u.bot_id
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON p.bot_id=m.bot_id AND p.owner_id=m.owner_id AND p.profile->>'id'=m.provider_id::text
      WHERE u.bot_id=OLD.bot_id AND u.update_id=OLD.update_id AND m.id=item.space_id;
    IF NOT FOUND THEN
        NEW.state := 'cancelled';
        NEW.reason := 'walt_scope_changed';
        RETURN NEW;
    END IF;
    UPDATE buttons SET used_at=clock_timestamp() WHERE reserved_by=OLD.id AND used_at IS NULL;
    UPDATE updates SET memory_data=true WHERE bot_id=OLD.bot_id AND update_id=OLD.update_id;
    INSERT INTO outbox(job_id,kind,payload) VALUES(OLD.id,'local.sendMessage',
        jsonb_strip_nulls(jsonb_build_object('chat_id',src.owner_id,'message_thread_id',NULLIF(src.topic_id,0),
            'text',CASE WHEN item.live THEN 'Walt · ' ELSE 'ДЕМО · ' END||E'связь с исполнителем прервалась. Повторной отправки нет.\n'||walt_result(item))));
    INSERT INTO external_operations VALUES(OLD.id,'local.sendMessage',NULL,'pending');
    NEW.state := 'succeeded';
    NEW.reason := 'walt_recovered';
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION walt_risk(scope bigint,pair text,problem text,tp numeric,sl numeric)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    m memory_spaces;
    incoming bigint := -nextval('scheduled_update_ids');
    jid bigint;
    body text;
BEGIN
    SELECT * INTO STRICT m FROM memory_spaces WHERE id=scope;
    INSERT INTO updates(bot_id,owner_id,topic_id,update_id,event,memory_data)
      VALUES(m.bot_id,m.owner_id,m.topic_id,incoming,jsonb_build_object('kind','walt_risk',
             'topic_id',m.topic_id,'update_id',incoming),true);
    INSERT INTO jobs(bot_id,update_id,fast,state,reason)
      VALUES(m.bot_id,incoming,true,'succeeded','walt_risk') RETURNING id INTO jid;
    IF EXISTS (SELECT FROM walt_executors WHERE pid=pg_backend_pid() AND transport='direct') THEN
        body := format(E'🚨 Walt · защита %s не подтверждена\n%s\nНовые входы запрещены. Позиция автоматически не закрывается. Проверь позицию, цель %s и стоп %s в Walt.',pair,problem,tp,sl);
    ELSE
        body := format(E'🚨 ДЕМО · защита %s не подтверждена\n%s\nНовые входы запрещены. Позиция автоматически не закрывается.\nПроверь /walt positions и доступ. Для предпросмотра с правами perps.trade — /walt protect %s %s %s',
            pair,problem,pair,tp,sl);
    END IF;
    INSERT INTO outbox(job_id,kind,payload) VALUES(jid,'local.sendMessage',
        jsonb_strip_nulls(jsonb_build_object('chat_id',m.owner_id,'message_thread_id',NULLIF(m.topic_id,0),'text',body)));
    INSERT INTO external_operations VALUES(jid,'local.sendMessage',NULL,'pending');
END $$;

INSERT INTO atlas_migrations(version) VALUES(54);
\endif
COMMIT;
