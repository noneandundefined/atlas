BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=28) AS installed \gset
\if :installed
\else

-- No capability survives a migration or a process restart. The proposal is
-- only the typed, non-secret input needed to prepare a replacement preview.
UPDATE walt_previews SET state='expired' WHERE state='waiting_approval';
ALTER TABLE walt_previews ADD COLUMN proposal jsonb;
ALTER TABLE walt_previews DROP CONSTRAINT walt_previews_state_check;
ALTER TABLE walt_previews ADD CHECK (state IN
    ('waiting_approval','expired','declined','approved_demo','submitted'));

CREATE TABLE walt_intents (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    preview_id bigint NOT NULL UNIQUE REFERENCES jobs,
    space_id bigint NOT NULL REFERENCES walt_settings ON DELETE CASCADE,
    symbol text NOT NULL,
    order_id uuid NOT NULL UNIQUE,
    arguments jsonb NOT NULL,
    version bigint NOT NULL,
    state text NOT NULL DEFAULT 'unknown' CHECK (state IN
        ('unknown','accepted','filled','partially_filled','failed')),
    volume numeric,
    price numeric,
    fee numeric,
    funding numeric,
    pnl numeric,
    submitted_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    checked_at timestamptz
);
CREATE UNIQUE INDEX walt_unresolved ON walt_intents(space_id,symbol)
    WHERE state IN ('unknown','accepted');

CREATE FUNCTION walt_result(item walt_intents) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT format(E'#%s · %s %s · %s\n%s UTC · заявка %s\nОбъём %s · цена %s · комиссия %s · фандинг %s · PnL %s USDC',
        item.preview_id,item.symbol,item.arguments->>'side',
        CASE item.state WHEN 'unknown' THEN 'результат неизвестен. Повтор запрещён. Проверь /walt reconcile'
            WHEN 'accepted' THEN 'заявка принята, исполнение не подтверждено. Проверь /walt reconcile'
            WHEN 'failed' THEN 'отказ или отмена'
            WHEN 'partially_filled' THEN 'частично исполнена'
            WHEN 'filled' THEN 'исполнена' END,
        to_char(item.submitted_at AT TIME ZONE 'UTC','DD.MM.YYYY HH24:MI:SS'),item.order_id,
        COALESCE(item.volume::text,'—'),COALESCE(item.price::text,'—'),COALESCE(item.fee::text,'—'),
        COALESCE(item.funding::text,'—'),COALESCE(item.pnl::text,'—'))
$$;

-- The normal lane can have exhausted its attempts after the fast callback
-- handoff. Recover the notification in the lease transaction itself. The
-- delivery job succeeds while the independent operation can remain unknown.
CREATE FUNCTION walt_recover_review() RETURNS trigger LANGUAGE plpgsql AS $$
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
            'text',E'ДЕМО · связь с исполнителем прервалась. Повторной отправки нет.\n'||walt_result(item))));
    INSERT INTO external_operations VALUES(OLD.id,'local.sendMessage',NULL,'pending');
    NEW.state := 'succeeded';
    NEW.reason := 'walt_recovered';
    RETURN NEW;
END $$;
CREATE TRIGGER walt_recover_review BEFORE UPDATE OF state ON jobs FOR EACH ROW
    WHEN (OLD.state='running' AND OLD.reason='walt_review' AND NEW.reason='lease_expired')
    EXECUTE FUNCTION walt_recover_review();

-- The stop belongs to the owner, not to the current model or topic. A
-- duplicated update cannot stop a later session or release another stop.
CREATE TABLE walt_halts (
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    job_id bigint NOT NULL REFERENCES jobs,
    resumed_by bigint REFERENCES jobs,
    PRIMARY KEY (bot_id,owner_id),
    FOREIGN KEY (bot_id,owner_id) REFERENCES owners
);

ALTER FUNCTION enqueue(bigint,bigint,jsonb,integer) RENAME TO enqueue_before_walt_halt;
CREATE FUNCTION enqueue(p_bot bigint,p_owner bigint,p_event jsonb,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    topic bigint := (p_event->>'topic_id')::bigint;
    incoming bigint := (p_event->>'update_id')::bigint;
    jid bigint;
BEGIN
    IF p_event->>'kind' IS DISTINCT FROM 'text' OR p_event->>'text' IS DISTINCT FROM '/walt halt' THEN
        RETURN enqueue_before_walt_halt(p_bot,p_owner,p_event,p_limit);
    END IF;
    INSERT INTO owners VALUES(p_bot,p_owner,p_owner) ON CONFLICT DO NOTHING;
    INSERT INTO topics(bot_id,owner_id,topic_id) VALUES(p_bot,p_owner,topic) ON CONFLICT DO NOTHING;
    INSERT INTO updates(bot_id,update_id,owner_id,topic_id,event)
        VALUES(p_bot,incoming,p_owner,topic,p_event) ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN
        RETURN false;
    END IF;

    -- Apply the local interlock at intake, even if the worker is down. Only
    -- the outbox sends the acknowledgement. No external operation runs here.
    PERFORM pg_advisory_xact_lock(hashtextextended(p_bot::text,1));
    INSERT INTO jobs(bot_id,update_id,fast,state,reason)
        VALUES(p_bot,incoming,true,'succeeded','walt_halt') RETURNING id INTO jid;
    INSERT INTO walt_halts VALUES(p_bot,p_owner,jid,NULL) ON CONFLICT (bot_id,owner_id)
        DO UPDATE SET job_id=excluded.job_id,resumed_by=NULL;
    UPDATE walt_settings s SET mode='readonly' FROM memory_spaces m WHERE s.space_id=m.id
        AND m.bot_id=p_bot AND m.owner_id=p_owner AND s.mode IN ('confirm','auto');
    UPDATE walt_previews v SET state='expired' FROM memory_spaces m WHERE v.space_id=m.id
        AND m.bot_id=p_bot AND m.owner_id=p_owner AND v.state='waiting_approval';
    INSERT INTO outbox(job_id,kind,payload) VALUES(jid,'local.sendMessage',
        jsonb_strip_nulls(jsonb_build_object('chat_id',p_owner,'message_thread_id',NULLIF(topic,0),
            'text',format(E'⛔ Walt · новые входы запрещены во всех темах. Открытые позиции и уже отправленные заявки остаются.\n/walt positions · /walt journal\nСнять запрет — /walt resume %s',jid))));
    INSERT INTO external_operations VALUES(jid,'local.sendMessage',NULL,'pending');
    RETURN true;
END $$;

ALTER FUNCTION status_report(bigint,bigint,bigint,timestamptz) RENAME TO status_before_walt_halt;
CREATE FUNCTION status_report(p_bot bigint,p_owner bigint,p_job bigint,stamp timestamptz)
RETURNS text LANGUAGE sql STABLE AS $$
    SELECT status_before_walt_halt(p_bot,p_owner,p_job,stamp)||COALESCE((
        SELECT E'\nWalt · новые входы запрещены. Снять запрет — /walt resume '||job_id
          FROM walt_halts WHERE bot_id=p_bot AND owner_id=p_owner AND resumed_by IS NULL),'')
$$;

ALTER FUNCTION walt_submit(updates,bigint,int) RENAME TO walt_submit_v27;
CREATE FUNCTION walt_submit(src updates,jid bigint,attempt_no int) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    words text[] := regexp_split_to_array(btrim(src.event->>'text'),' +');
    scope bigint := src.memory_id;
    listing text;
    pair text;
BEGIN
    IF src.event->>'kind'='text' AND words[2]='resume' THEN
        UPDATE walt_halts SET resumed_by=jid WHERE bot_id=src.bot_id AND owner_id=src.owner_id
          AND resumed_by IS NULL AND cardinality(words)=3 AND job_id::text=words[3] AND job_id<jid;
        RETURN CASE WHEN FOUND THEN 'Запрет снят. Для новых входов отдельно включи /walt mode confirm.'
            ELSE 'Укажи номер действующей остановки из /status.' END;
    END IF;
    IF src.event->>'kind'='text' AND (words[2]='preview' OR (words[2]='mode' AND words[3] IN ('confirm','auto')))
       AND EXISTS (SELECT FROM walt_halts WHERE bot_id=src.bot_id AND owner_id=src.owner_id
          AND (resumed_by IS NULL OR jid<resumed_by)) THEN
        RETURN 'Новые входы запрещены. Проверь /status и /walt positions.';
    END IF;
    IF src.event->>'kind'='text' AND words[2]='journal' AND cardinality(words)=2 THEN
        SELECT string_agg(walt_result(x),E'\n\n' ORDER BY x.job_id DESC) INTO listing
          FROM walt_intents x WHERE x.job_id IN
            (SELECT job_id FROM walt_intents WHERE space_id=scope ORDER BY job_id DESC LIMIT 8);
        RETURN E'ДЕМО · журнал Walt\n'||COALESCE(listing,'Заявок нет.');
    ELSIF src.event->>'kind'='text' AND words[2]='reconcile' THEN
        SELECT symbol INTO pair FROM walt_intents WHERE space_id=scope AND state IN ('unknown','accepted')
          AND (cardinality(words)=2 OR (cardinality(words)=3 AND symbol=words[3])) ORDER BY job_id LIMIT 1;
        IF NOT FOUND THEN
            RETURN 'Нет заявок для сверки. Открой /walt journal.';
        END IF;
        IF NOT EXISTS (SELECT FROM walt_settings s JOIN walt_executors e
              ON e.bot_id=src.bot_id AND e.owner_id=src.owner_id
              JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
              WHERE s.space_id=scope AND s.mode IN ('readonly','confirm','auto')
                AND e.ceiling IN ('readonly','confirm','auto') AND e.checked_at>now()-interval '45 seconds') THEN
            RETURN 'Сначала подключи чтение через /walt connect.';
        END IF;
        INSERT INTO walt_requests VALUES(jid,attempt_no,scope,jsonb_build_object('space',scope,
              'op','reconcile','symbol',pair,'generation',src.memory_generation),false);
        UPDATE jobs SET lease_until=now()+interval '12 seconds',reason='walt_reconcile' WHERE id=jid;
        RETURN NULL;
    END IF;
    listing := walt_submit_v27(src,jid,attempt_no);
    IF words[2] IS NULL OR words[2]='help' THEN
        RETURN listing||E'\n/walt journal · /walt reconcile · /walt halt';
    END IF;
    RETURN listing;
END $$;

CREATE OR REPLACE FUNCTION walt_decide(src updates,jid bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    choice jsonb;
    item walt_previews;
    cfg walt_settings;
    previous walt_intents;
BEGIN
    SELECT * INTO previous FROM walt_intents WHERE job_id=jid AND space_id=src.memory_id;
    IF FOUND THEN
        RETURN jsonb_build_object('text',E'ДЕМО · повторной отправки нет.\n'||walt_result(previous),'buttons','[]'::jsonb);
    END IF;

    SELECT selection INTO choice FROM buttons b JOIN topics t ON b.job_id=t.current_menu
      WHERE b.reserved_by=jid AND b.action='walt_decide' AND b.token::text=src.event->>'button'
        AND b.expires_at>clock_timestamp() AND b.used_at IS NULL AND t.bot_id=src.bot_id
        AND t.owner_id=src.owner_id AND t.topic_id=src.topic_id
        AND b.job_id=(src.event->>'message_id')::bigint AND b.job_id=(selection->>'id')::bigint
      FOR UPDATE OF b,t;
    SELECT * INTO cfg FROM walt_settings WHERE space_id=src.memory_id FOR UPDATE;
    SELECT * INTO item FROM walt_previews WHERE job_id=(choice->>'id')::bigint AND space_id=src.memory_id FOR UPDATE;
    IF NOT FOUND OR item.version<>cfg.version OR cfg.mode NOT IN ('confirm','auto') OR NOT cfg.trading
       OR item.proposal IS NULL OR (item.state<>'waiting_approval' AND
            (item.state<>'expired' OR item.expires_at>clock_timestamp())) OR NOT EXISTS (
            SELECT FROM walt_executors e JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at
            WHERE e.bot_id=src.bot_id AND e.owner_id=src.owner_id AND e.ceiling IN ('confirm','auto')) THEN
        RETURN jsonb_build_object('text','Предпросмотр устарел. Запроси /walt preview заново.','buttons','[]'::jsonb);
    END IF;
    IF choice->>'decision'='reject' THEN
        UPDATE walt_previews SET state='declined' WHERE job_id=item.job_id;
        RETURN jsonb_build_object('text','Предпросмотр отклонён. Заявка не отправлена.','buttons','[]'::jsonb);
    END IF;

    INSERT INTO walt_requests SELECT jid,attempt,src.memory_id,
        item.proposal||jsonb_build_object('review',item.job_id,'decision',choice->>'decision'),false
        FROM jobs WHERE id=jid;
    UPDATE jobs SET lease_until=now()+interval '12 seconds',reason='walt_review' WHERE id=jid;
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION walt_preview(scope bigint,jid bigint,p jsonb,r jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    deadline timestamptz;
    a jsonb := r->'arguments';
    app boolean := r ? 'app_required';
    body text;
    cfg walt_settings;
BEGIN
    SELECT * INTO STRICT cfg FROM walt_settings WHERE space_id=scope FOR UPDATE;
    IF cfg.version IS DISTINCT FROM (r->>'version')::bigint OR NOT cfg.trading OR cfg.mode NOT IN ('confirm','auto')
        OR COALESCE(r->>'expiresAt','') !~ '^[0-9]{13}$' THEN
        RETURN jsonb_build_object('text','Условия изменились. Запроси новый предпросмотр.');
    END IF;
    deadline := 'epoch'::timestamptz+(r->>'expiresAt')::bigint*interval '1 millisecond';
    IF deadline<=clock_timestamp() OR deadline>now()+interval '3 minutes' THEN
        RETURN jsonb_build_object('text','Срок предпросмотра истёк. Запроси новый.');
    END IF;

    UPDATE walt_previews SET state='expired' WHERE space_id=scope AND state='waiting_approval';
    INSERT INTO walt_previews(job_id,space_id,version,projection,expires_at,proposal)
      VALUES(jid,scope,cfg.version,r,deadline,p-'decision'-'review');
    body := format(E'ДЕМО · предпросмотр #%s · политика v%s\n%s %s · маржа %s USDT · %sx\nНаблюдение %s · ориентир входа %s USDC\nЦель %s · стоп %s\nРасчёт комиссий %s · риск до стопа %s USDT\nПредупреждение · только эмулятор\nДо %s UTC.',
        jid,cfg.version,p->>'symbol',a->>'side',a->>'margin',a->>'leverage',p->>'observed',a->>'price',
        a->>'takeProfit',a->>'stopLoss',r->>'fee',r->>'risk',
        to_char(deadline AT TIME ZONE 'UTC','DD.MM HH24:MI:SS'));
    IF r ? 'renewed' THEN
        body := E'Предпросмотр устарел или изменились условия. Нужна новая проверка.\n'||body;
    END IF;
    body := body||CASE WHEN app THEN E'\nТребуется подтверждение в Walt. Проверь статус после решения в приложении.'
                      ELSE E'\nПодтверди эту версию для отправки на эмулятор.' END;
    IF cfg.mode='auto' OR app THEN
        body := body||E'\nАвтономное исполнение недоступно · waiting_approval.';
    END IF;
    RETURN jsonb_build_object('text',body,'buttons',jsonb_build_array(
        jsonb_build_object('text',CASE WHEN app THEN 'Проверить в Walt' ELSE 'Подтвердить демо' END,
            'action','walt_decide','selection',jsonb_build_object('id',jid,
                'decision',CASE WHEN app THEN 'inspect' ELSE 'approve' END)),
        jsonb_build_object('text','Отклонить','action','walt_decide','selection',jsonb_build_object('id',jid,'decision','reject'))));
END $$;

-- Called in autocommit mode after refreshing grants, tool schemas, price,
-- orders and positions. No lock or transaction is held during the RPC.
CREATE FUNCTION walt_gate(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    jid bigint := (input->>'job')::bigint;
    p jsonb;
    scope bigint;
    item walt_previews;
    checked jsonb;
    deny jsonb := '{"error":"policy"}';
BEGIN
    SELECT r.proposal,r.space_id INTO p,scope FROM walt_requests r
      JOIN jobs j ON j.id=r.job_id JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=r.space_id AND m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles profile ON profile.bot_id=b AND profile.owner_id=o AND profile.profile->>'id'=m.provider_id::text
      JOIN walt_settings s ON s.space_id=m.id
      JOIN walt_executors e ON e.bot_id=b AND e.owner_id=o AND e.pid=pg_backend_pid()
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND r.started AND j.state='running'
        AND r.attempt=j.attempt AND j.attempt=(input->>'attempt')::int AND j.lease_until>clock_timestamp()
        AND r.proposal->>'op'='preview' AND m.bot_id=b AND m.owner_id=o
        AND s.mode IN ('confirm','auto') AND (e.ceiling=s.mode OR e.ceiling='auto')
        AND s.trading AND s.version=(r.proposal->>'version')::bigint
        AND (r.proposal->>'generation')::bigint=m.generation AND (r.proposal->>'space')::bigint=m.id
        AND ((u.event->>'kind'='text' AND NOT r.proposal ? 'review') OR
            (u.event->>'kind'='callback' AND EXISTS (
              SELECT FROM buttons bt WHERE bt.reserved_by=j.id AND bt.job_id=t.current_menu
                AND bt.job_id=(u.event->>'message_id')::bigint AND bt.token::text=u.event->>'button'
                AND bt.job_id=(r.proposal->>'review')::bigint AND bt.action='walt_decide'
                AND bt.selection->>'decision'=r.proposal->>'decision'
                AND bt.used_at IS NULL AND bt.expires_at>clock_timestamp())))
      FOR UPDATE OF j,t,m,s;
    IF NOT FOUND OR EXISTS (SELECT FROM walt_halts WHERE bot_id=b AND owner_id=o AND resumed_by IS NULL)
       OR EXISTS (SELECT FROM walt_intents i JOIN jobs j ON j.id=i.job_id
        WHERE j.bot_id=b AND i.symbol=p->>'symbol' AND i.state IN ('unknown','accepted')) THEN
        RETURN deny;
    END IF;
    IF EXISTS (SELECT FROM jsonb_array_elements(input#>'{snapshot,orders}') x
        WHERE COALESCE(x->>'status','') NOT IN ('filled','partially_filled','failed','canceled')) THEN
        RETURN deny;
    END IF;
    checked := walt_check(b,o,input);
    -- Transport decimal totals without a binary floating-point round trip.
    IF checked ? 'arguments' THEN
        checked := checked||jsonb_build_object('risk',checked->>'risk','fee',checked->>'fee');
    END IF;
    IF NOT p ? 'review' OR NOT checked ? 'arguments' THEN
        RETURN checked;
    END IF;

    SELECT * INTO item FROM walt_previews WHERE job_id=(p->>'review')::bigint AND space_id=scope
      AND job_id=(input->>'preview')::bigint AND proposal=p-'review'-'decision' FOR UPDATE;
    IF NOT FOUND OR item.state NOT IN ('waiting_approval','expired')
       OR item.version IS DISTINCT FROM (checked->>'version')::bigint THEN
        RETURN deny;
    END IF;
    IF item.expires_at<=clock_timestamp() OR item.projection->'arguments' IS DISTINCT FROM checked->'arguments'
       OR NOT item.projection @> checked THEN
        UPDATE walt_previews SET state='expired' WHERE job_id=item.job_id;
        RETURN checked||'{"renewed":true}'::jsonb;
    END IF;
    IF item.state<>'waiting_approval' THEN
        RETURN deny;
    END IF;
    IF item.projection ? 'app_required' AND p->>'decision'='inspect' THEN
        RETURN checked||'{"inspect":true}'::jsonb;
    END IF;
    IF item.projection ? 'app_required' OR p->>'decision' IS DISTINCT FROM 'approve'
       OR input->'executable' IS DISTINCT FROM 'true'::jsonb
       OR COALESCE(input->>'order','') !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' THEN
        RETURN '{"error":"schema"}';
    END IF;

    INSERT INTO walt_intents(job_id,preview_id,space_id,symbol,order_id,arguments,version)
        VALUES(jid,item.job_id,scope,p->>'symbol',(input->>'order')::uuid,checked->'arguments',item.version)
        ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN
        RETURN deny;
    END IF;
    INSERT INTO external_operations(job_id,operation,external_id,state)
      VALUES(jid,'fixture.walt.execute',input->>'order','unknown');
    UPDATE walt_previews SET state='submitted' WHERE job_id=item.job_id;
    RETURN '{"execute":true}';
END $$;

-- The fixture supplies an order identifier at preparation. A recently filled
-- order on the same contract alone is never evidence for this intent.
CREATE FUNCTION walt_reconcile(b bigint,o bigint,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    jid bigint := (input->>'job')::bigint;
    snap jsonb := input->'snapshot';
    item walt_intents;
    matched jsonb;
    pos jsonb;
    outcome text := 'unknown';
    qualified boolean := false;
BEGIN
    SELECT i.* INTO item FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN walt_intents i ON i.space_id=m.id
      JOIN walt_executors e ON e.bot_id=b AND e.owner_id=o AND e.pid=pg_backend_pid()
      WHERE j.id=jid AND j.bot_id=b AND u.owner_id=o AND i.state IN ('unknown','accepted')
        AND (i.job_id=j.id OR EXISTS (SELECT FROM walt_requests r WHERE r.job_id=j.id AND r.started
            AND r.space_id=i.space_id AND r.proposal->>'op'='reconcile' AND r.proposal->>'symbol'=i.symbol))
      FOR UPDATE OF i;
    IF NOT FOUND THEN
        RETURN '{"error":"unavailable"}';
    END IF;

    IF walt_projection(snap,item.symbol) IS NOT NULL AND
       (SELECT count(*) FROM jsonb_array_elements(snap->'orders') x WHERE x->>'order_id'=item.order_id::text)=1 THEN
        SELECT x INTO matched FROM jsonb_array_elements(snap->'orders') x
          WHERE x->>'order_id'=item.order_id::text AND x->>'contract_id'=item.arguments->>'contractId';
        IF matched->>'status' IN ('pending','processing','processed') THEN
            outcome := 'accepted';
        ELSIF matched->>'status' IN ('failed','canceled') THEN
            outcome := 'failed';
        ELSIF matched->>'status' IN ('filled','partially_filled') THEN
            SELECT x INTO pos FROM jsonb_array_elements(snap->'positions') x
              WHERE x->>'id'=matched->>'position_id' AND x->>'contract_name'=item.symbol
                AND x->>'side'=item.arguments->>'side' AND x->>'status'='open';
            IF walt_amount(matched->>'filled_price')>0 AND walt_amount(matched->>'filled_base_amount')>0
                AND walt_amount(pos->>'value_base')=walt_amount(matched->>'filled_base_amount')
                AND walt_amount(pos->>'avg_entry_price')=walt_amount(matched->>'filled_price')
                AND walt_amount(matched->>'total_fee_charged')>=0 THEN
                outcome := matched->>'status';
                qualified := true;
            END IF;
        END IF;
    END IF;
    UPDATE walt_intents SET state=outcome,checked_at=clock_timestamp(),
        volume=CASE WHEN qualified THEN walt_amount(matched->>'filled_base_amount') END,
        price=CASE WHEN qualified THEN walt_amount(matched->>'filled_price') END,
        fee=CASE WHEN qualified THEN walt_amount(matched->>'total_fee_charged') END,
        funding=CASE WHEN qualified THEN walt_amount(pos->>'funding_paid_quote') END,
        pnl=CASE WHEN qualified THEN walt_amount(matched->>'pnl_quote') END
      WHERE job_id=item.job_id RETURNING * INTO item;
    UPDATE external_operations SET state=outcome WHERE job_id=item.job_id AND operation='fixture.walt.execute';
    RETURN jsonb_build_object('report',E'ДЕМО · сверка Walt\n'||walt_result(item));
END $$;

CREATE OR REPLACE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt int,p_reply jsonb,p_ttl int)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    p jsonb;
    r jsonb := p_reply->'walt_response';
    answer jsonb;
    body text;
    fixture boolean := p_reply->'fixture'='true'::jsonb;
BEGIN
    IF NOT (p_reply ? 'walt_request' OR p_reply ? 'walt_response') THEN
        RETURN finish_before_walt(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
    END IF;
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles profile ON profile.bot_id=m.bot_id AND profile.owner_id=m.owner_id
        AND profile.profile->>'id'=m.provider_id::text
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j,t,m;
    IF NOT FOUND THEN
        UPDATE jobs SET state='cancelled',reason='walt_scope_changed',lease_until=NULL
          WHERE id=p_job AND bot_id=p_bot AND attempt=p_attempt AND state='running'
            AND lease_until>now() AND EXISTS(SELECT FROM updates u WHERE u.bot_id=p_bot
              AND u.update_id=jobs.update_id AND u.owner_id=p_owner);
        RETURN FOUND;
    END IF;
    IF src.event->>'kind'='callback' AND r IS NULL THEN
        answer := walt_decide(src,p_job);
        IF answer IS NULL THEN
            RETURN true;
        END IF;
    ELSIF src.event->>'kind' IN ('walt_tick','callback') OR (src.event->>'kind'='text' AND src.event->>'text' ~ '^/walt( |$)') THEN
        IF r IS NULL THEN
            body := walt_submit(src,p_job,p_attempt);
            IF body IS NULL THEN
                RETURN true;
            END IF;
        ELSE
            SELECT proposal INTO p FROM walt_requests WHERE job_id=p_job AND attempt=p_attempt AND started
              AND space_id=src.memory_id AND (proposal->>'generation')::bigint=src.memory_generation;
            IF NOT FOUND THEN
                RETURN false;
            END IF;
            IF fixture AND r ? 'report' AND p->>'op' IN ('preview','reconcile') THEN
                body := r->>'report';
            ELSIF fixture AND p->>'op'='preview' AND r ? 'arguments' THEN
                answer := walt_preview(src.memory_id,p_job,p,r);
            ELSIF fixture AND r->>'error'='declined' THEN
                body := 'ДЕМО · подтверждение в Walt отклонено. Заявка не отправлена.';
            ELSE
                body := walt_summary(src.memory_id,p_job,p,r,fixture);
            END IF;
            IF p ? 'review' AND answer IS NULL THEN
                UPDATE walt_previews SET state=CASE WHEN r->>'error'='declined' THEN 'declined' ELSE 'expired' END
                    WHERE job_id=(p->>'review')::bigint AND state='waiting_approval';
                answer := jsonb_build_object('text',body,'buttons','[]'::jsonb);
            END IF;
        END IF;
    ELSE
        RETURN false;
    END IF;

    UPDATE updates SET memory_data=true,event=event-'text' WHERE bot_id=p_bot AND update_id=src.update_id;
    IF body='' THEN
        UPDATE jobs SET state='succeeded',reason='walt_silent',lease_until=NULL WHERE id=p_job;
        RETURN true;
    END IF;
    IF NOT finish_job(p_bot,p_owner,p_job,p_attempt,COALESCE(answer,jsonb_build_object('text',body)),p_ttl) THEN
        RAISE SQLSTATE 'A0127';
    END IF;
    RETURN true;
EXCEPTION WHEN SQLSTATE 'A0127' THEN
    RETURN false;
END $$;

INSERT INTO atlas_migrations(version) VALUES(28);
\endif
COMMIT;
