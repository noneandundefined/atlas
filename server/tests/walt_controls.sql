\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts=on;

-- All rows are local to this transaction, including the executor heartbeat.
DO $$
DECLARE
    b bigint := 9810001;
    o bigint := 9810002;
    profile_id uuid;
    src updates;
    click updates;
    jid bigint;
    follow bigint;
    sid bigint;
    result jsonb;
    choice jsonb;
    approved walt_strategy;
    halt bigint;
    resumed bigint;
    request jsonb := '{"walt_request":true,"private_walt":true,"wallet_ui":true}';
    snap jsonb;
    decision jsonb := '{"status":"candidate","compact":true,"levels":{"side":"long","entry":20000,"target":21000,"stop":19600}}';
    gate_input jsonb;
    preview bigint;
    card_id bigint;
    tok uuid;
    tested text;
BEGIN
    IF current_database()<>'atlas_test' OR current_user<>'atlas_test' THEN
        RAISE EXCEPTION 'fixture database required';
    END IF;
    ASSERT walt_chat_action('Дай отчёт про торговлю') IS NULL;
    ASSERT walt_chat_action('Напиши статью «Включи автоторговлю»') IS NULL;
    ASSERT walt_chat_action('Стоп торговля!')='/walt halt';
    ASSERT walt_chat_action('Снять запрет') IS NULL;
    ASSERT chat_action('Сними запрет на торговлю 123')='/walt resume 123';
    ASSERT chat_action('Покажи журнал сделок')='/walt journal';
    ASSERT chat_action('Сверь заявки')='/walt reconcile';
    ASSERT chat_action('Автоторговля BTC каждый час на 2 часа')='/walt automatic BTC-USDC 1h 2';
    ASSERT chat_action('Вход ETH маржа 2,35 USDT плечо 3 тейк 1,25% стоп 0,7%')='/walt setup ETH-USDC 2.35 3 1.25 0.7';

    INSERT INTO owners VALUES(b,o,o);
    INSERT INTO provider_profiles(bot_id,owner_id,settings)
        VALUES(b,o,'{"name":"test","model":"test","base_url":"https://example.org","protocol":"responses","secret_ref":"fixture"}')
        RETURNING id INTO profile_id;
    INSERT INTO provider_routes VALUES(b,o,'chat',profile_id);
    PERFORM sync_chat_profile(b,o);
    PERFORM enqueue(b,o,'{"kind":"text","topic_id":3,"update_id":1,"text":"Настрой торговлю"}',100);
    SELECT u.* INTO STRICT src FROM updates u WHERE u.bot_id=b AND u.update_id=1;
    SELECT id INTO STRICT jid FROM jobs WHERE bot_id=b AND update_id=1;
    ASSERT src.event->>'text'='/walt settings';
    ASSERT src.memory_id IS NOT NULL;
    INSERT INTO walt_executors(bot_id,owner_id,pid,started_at,checked_at,ceiling,transport,connected_space)
        SELECT b,o,pg_backend_pid(),backend_start,clock_timestamp(),'auto','fixture',src.memory_id
        FROM pg_stat_activity WHERE pid=pg_backend_pid();
    INSERT INTO walt_settings(space_id,mode) VALUES(src.memory_id,'readonly');
    result := walt_controls(src,jid,1);
    ASSERT result->>'text' LIKE '%Лимиты BTC%';
    ASSERT result->'buttons'='[]'::jsonb;

    src.event := jsonb_build_object('kind','text','text',
        chat_action('Лимиты BTC плечо 3 риск 10 в день 40 экспозиция 200 позиций 2 остаток 20 данные 30 отклонение 50'));
    result := walt_controls(src,jid,1);
    ASSERT result->>'text' LIKE '%Лимиты сохранены%';
    ASSERT result->>'text' LIKE '%Вход BTC%';

    FOREACH tested IN ARRAY ARRAY['BTC-USDC 10 2 5 0','ETH-USDC 10 2 5 2','BTC-USDC 10 4 5 2',
                                 'BTC-USDC 101 2 5 2','BTC-USDC 90 2 5 8','BTC-USDC 1e4 2 5 2'] LOOP
        src.event := jsonb_build_object('kind','text','text','/walt setup '||tested);
        result := walt_controls(src,jid,1);
        ASSERT result->>'text' LIKE '%не сохранены%';
        ASSERT NOT EXISTS (SELECT FROM walt_strategy WHERE space_id=src.memory_id);
    END LOOP;

    src.event := jsonb_build_object('kind','text','text',chat_action('Вход BTC маржа 10 плечо 2 тейк 5% стоп 2%'));
    result := walt_controls(src,jid,1);
    ASSERT result#>>'{buttons,0,selection,op}'='trade_connect';
    ASSERT EXISTS (SELECT FROM walt_strategy r JOIN walt_settings s USING(space_id)
        WHERE r.space_id=src.memory_id AND r.version=s.version AND s.mode='readonly' AND NOT s.trading
          AND r.pair='BTCUSDT' AND r.margin=10 AND r.leverage=2 AND r.tp_pct=5 AND r.sl_pct=2);
    src.event := jsonb_build_object('kind','text','text',chat_action('Автоторговля BTC 1h на 6 часов'));
    result := walt_controls(src,jid,1);
    ASSERT result->'buttons' IS NULL;

    UPDATE walt_settings SET trading=true,mode='confirm' WHERE space_id=src.memory_id;
    result := walt_controls(src,jid,1);
    ASSERT result->>'text' LIKE '%Следи за BTC 1h%';
    INSERT INTO schedule_settings(bot_id,owner_id,zone) VALUES(b,o,'UTC') ON CONFLICT DO NOTHING;
    INSERT INTO schedules(bot_id,owner_id,topic_id,kind,zone,local_time,message,next_at,purpose,space_id,
                          active_version,scan_symbol,scan_frame,scan_since)
        VALUES(b,o,3,'daily','UTC','00:00','test',now()+interval '1 hour','scan',src.memory_id,
               jid,'BTCUSDT','1h',clock_timestamp()) RETURNING id INTO sid;
    result := walt_controls(src,jid,1);
    choice := result#>'{buttons,0,selection}';
    ASSERT choice->>'op'='trade_auto' AND choice->>'hours'='6' AND choice->>'frame'='1h';
    ASSERT result->>'text' LIKE '%Маржа 10 USDT%объём 20 USDC%';
    ASSERT NOT walt_auto_allowed(src.memory_id,sid);

    UPDATE topics SET current_menu=jid WHERE (bot_id,owner_id,topic_id)=(b,o,3);
    INSERT INTO buttons(job_id,action,selection,expires_at)
        VALUES(jid,'mcp_walt',choice,clock_timestamp()+interval '2 minutes') RETURNING token INTO tok;
    PERFORM enqueue(b,o,jsonb_build_object('kind','callback','topic_id',3,'update_id',2,'message_id',jid,
                                         'button',tok,'callback_id','test'),100);
    SELECT u.* INTO STRICT click FROM updates u WHERE u.bot_id=b AND u.update_id=2;
    SELECT id INTO STRICT follow FROM jobs WHERE bot_id=b AND update_id=2;
    ASSERT walt_controls(click,follow,1) IS NULL;
    UPDATE buttons SET reserved_by=follow WHERE token=tok;
    UPDATE walt_executors SET ceiling='confirm' WHERE bot_id=b;
    result := walt_controls(click,follow,1);
    ASSERT result->>'text' LIKE '%разрешение сервера%';
    UPDATE walt_executors SET ceiling='auto' WHERE bot_id=b;
    UPDATE schedules SET enabled=false WHERE id=sid;
    UPDATE schedules SET enabled=true WHERE id=sid;
    result := walt_controls(click,follow,1);
    ASSERT result->>'text' LIKE '%Наблюдение изменилось%';
    ASSERT NOT walt_auto_allowed(src.memory_id,sid);
    result := walt_controls(src,jid,1);
    UPDATE buttons SET selection=result#>'{buttons,0,selection}' WHERE token=tok;
    result := walt_controls(click,follow,1);
    ASSERT result#>>'{buttons,0,selection,op}'='trade_stop';
    ASSERT NOT walt_auto_allowed(src.memory_id,sid);
    UPDATE jobs SET state='succeeded' WHERE id=follow;
    ASSERT walt_auto_allowed(src.memory_id,sid);
    ASSERT NOT walt_auto_allowed(src.memory_id,sid+1);
    ASSERT NOT walt_auto_allowed(src.memory_id+1,sid);
    UPDATE walt_executors SET transport='direct' WHERE bot_id=b;
    ASSERT walt_auto_allowed(src.memory_id,sid);
    UPDATE walt_executors SET checked_at=clock_timestamp()-interval '30 seconds' WHERE bot_id=b;
    ASSERT NOT walt_auto_allowed(src.memory_id,sid);
    UPDATE walt_executors SET checked_at=clock_timestamp(),connected_space=NULL WHERE bot_id=b;
    ASSERT NOT walt_auto_allowed(src.memory_id,sid);
    UPDATE walt_executors SET connected_space=src.memory_id WHERE bot_id=b;
    ASSERT walt_auto_allowed(src.memory_id,sid);
    SELECT * INTO STRICT approved FROM walt_strategy WHERE space_id=src.memory_id;
    UPDATE schedules SET scan_since=clock_timestamp()-interval '2 hours' WHERE id=sid;
    UPDATE walt_strategy SET approved_at=clock_timestamp()-interval '1 hour',auto_until=clock_timestamp()-interval '1 second'
        WHERE space_id=src.memory_id;
    ASSERT NOT walt_auto_allowed(src.memory_id,sid);
    UPDATE walt_strategy SET approved_at=approved.approved_at,auto_until=approved.auto_until WHERE space_id=src.memory_id;
    ASSERT walt_auto_allowed(src.memory_id,sid);

    PERFORM enqueue(b,o,'{"kind":"text","topic_id":3,"update_id":3,"prompt_id":42,"text":"Отключи автоторговлю"}',100);
    ASSERT NOT walt_auto_allowed(src.memory_id,sid);
    ASSERT EXISTS (SELECT FROM walt_settings WHERE space_id=src.memory_id AND mode='confirm');
    ASSERT EXISTS (SELECT FROM walt_strategy WHERE space_id=src.memory_id AND auto_job IS NULL);
    result := walt_controls(click,follow,1);
    ASSERT result->>'text' LIKE '%изменились%';
    PERFORM private_telegram_enqueue(b,o,
        '{"kind":"text","topic_id":3,"update_id":4,"prompt_id":42,"reply_to":4,"text":"Останови торговлю"}',100);
    SELECT job_id INTO STRICT halt FROM walt_halts WHERE bot_id=b AND resumed_by IS NULL;
    ASSERT EXISTS (SELECT FROM outbox WHERE job_id=halt AND kind='local.sendMessage' AND
        payload->>'text' LIKE '%Снять запрет '||halt||'%');
    ASSERT EXISTS (SELECT FROM walt_settings WHERE space_id=src.memory_id AND mode='readonly');
    PERFORM enqueue(b,o,jsonb_build_object('kind','text','topic_id',3,'update_id',5,'text','Снять запрет '||halt),100);
    SELECT id INTO STRICT resumed FROM jobs WHERE bot_id=b AND update_id=5;
    SELECT u.* INTO STRICT src FROM updates u WHERE u.bot_id=b AND u.update_id=5;
    PERFORM walt_submit(src,resumed,1);
    ASSERT EXISTS (SELECT FROM walt_halts WHERE bot_id=b AND resumed_by=resumed);
    ASSERT NOT walt_auto_allowed(src.memory_id,sid);
    ASSERT EXISTS (SELECT FROM walt_settings WHERE space_id=src.memory_id AND mode='readonly');
    ASSERT NOT private_telegram_enqueue(b,o,'{"kind":"text","topic_id":3,"update_id":4,"text":"Стоп торговля"}',100);
    ASSERT EXISTS (SELECT FROM walt_halts WHERE bot_id=b AND resumed_by=resumed);
    src.event := jsonb_build_object('kind','text','text',chat_action('Настрой торговлю'));
    result := walt_controls(src,resumed,1);
    ASSERT result#>>'{buttons,0,selection,op}'='trade_confirm';
    ASSERT NOT EXISTS (SELECT FROM walt_requests WHERE space_id=src.memory_id);

    -- Test the direct worker's SQL path, including real button translation.
    -- No HTTP or executor process is running. The response is synthetic.
    UPDATE walt_settings SET trading=false WHERE space_id=src.memory_id;
    UPDATE walt_executors SET ceiling='confirm',transport='direct',connected_space=NULL WHERE bot_id=b;
    ASSERT private_telegram_enqueue(b,o,'{"kind":"text","topic_id":3,"update_id":6,"text":"/walt signal"}',100);
    UPDATE jobs SET state='running',attempt=1,lease_until=clock_timestamp()+interval '30 seconds'
        WHERE bot_id=b AND update_id=6 RETURNING id INTO STRICT jid;
    ASSERT finish_dialog(b,o,jid,1,request,120);
    SELECT token INTO STRICT tok FROM buttons WHERE job_id=jid AND selection->>'op'='connect';
    UPDATE external_operations SET state='sent',external_id='731' WHERE job_id=jid AND operation='local.sendMessage';
    ASSERT private_telegram_enqueue(b,o,jsonb_build_object('kind','callback','topic_id',3,'update_id',7,
                                  'message_id',731,'button',tok,'callback_id','test_connect'),100);
    UPDATE jobs SET state='running',attempt=1,lease_until=clock_timestamp()+interval '30 seconds'
        WHERE bot_id=b AND update_id=7 RETURNING id INTO STRICT follow;
    UPDATE buttons SET reserved_by=follow WHERE token=tok;
    ASSERT finish_dialog(b,o,follow,1,request,120);
    ASSERT EXISTS (SELECT FROM walt_requests WHERE job_id=follow AND proposal->>'op'='trade' AND NOT started);
    ASSERT EXISTS (SELECT FROM walt_settings WHERE space_id=src.memory_id AND mode='off' AND NOT trading);
    UPDATE walt_requests SET started=true WHERE job_id=follow;
    ASSERT finish_dialog(b,o,follow,1,'{"walt_response":{"link":"https://example.invalid","trade":true}}',120);
    ASSERT EXISTS (SELECT FROM outbox WHERE job_id=follow AND payload->>'text' LIKE '%perps.trade%');
    result := walt_complete_login(b,o,jsonb_build_object('space',src.memory_id,'job',follow,
        'generation',src.memory_generation,'trade',true,'success',true));
    ASSERT result->'valid'='true'::jsonb;
    ASSERT EXISTS (SELECT FROM walt_settings s WHERE s.space_id=src.memory_id AND s.mode='confirm' AND s.trading);
    ASSERT NOT walt_auto_allowed(src.memory_id,sid);
    ASSERT NOT EXISTS (SELECT FROM walt_intents WHERE space_id=src.memory_id);

    -- Simulate a Telegram photo receipt and the two callbacks. The mock
    -- executor below is this SQL transaction, with no network capability.
    ASSERT private_telegram_enqueue(b,o,'{"kind":"text","topic_id":3,"update_id":8,"text":"Дай сигнал"}',100);
    UPDATE jobs SET state='running',attempt=1,lease_until=clock_timestamp()+interval '30 seconds'
        WHERE bot_id=b AND update_id=8 RETURNING id INTO STRICT card_id;
    INSERT INTO market_runs(job_id,space_id,mode,source_job,snapshot,decision,shown,valid_until)
        VALUES(card_id,src.memory_id,'signal',card_id,
          '{"instrument":{"contract":"BTCUSDT","base":"BTC","mode":"fixture"},"closed_ms":1,"reason":"ready"}',
          decision,true,clock_timestamp()+interval '5 minutes');
    ASSERT (SELECT walt_signal_plan(m,false) IS NULL FROM market_runs m WHERE m.job_id=card_id);
    UPDATE market_runs SET snapshot=jsonb_set(snapshot,'{instrument,mode}','"direct"') WHERE job_id=card_id;
    ASSERT NOT EXISTS (SELECT FROM walt_requests WHERE space_id=src.memory_id);
    UPDATE market_runs SET snapshot=jsonb_set(snapshot,'{instrument}',
        '{"venue":"Wallet MCP · Walt","contract":"BTC-USDC","base":"BTC","mode":"direct","price_type":"mark","step_units":10000000}')
        WHERE job_id=card_id;
    ASSERT finish_job(b,o,card_id,1,jsonb_build_object('text','test','buttons',
        jsonb_build_array(wallet_button('Long','signal_rate',card_id,'open'))),120);
    SELECT token INTO STRICT tok FROM buttons WHERE job_id=card_id AND selection->>'op'='signal_rate';
    UPDATE external_operations SET state='sent',external_id='732' WHERE job_id=card_id AND operation='local.sendMessage';
    ASSERT private_telegram_enqueue(b,o,jsonb_build_object('kind','callback','topic_id',3,'update_id',9,
                                  'message_id',732,'button',tok,'callback_id','test_long'),100);
    UPDATE jobs SET state='running',attempt=1,lease_until=clock_timestamp()+interval '30 seconds'
        WHERE bot_id=b AND update_id=9 RETURNING id INTO STRICT preview;
    UPDATE buttons SET reserved_by=preview WHERE token=tok;
    ASSERT finish_dialog(b,o,preview,1,request,120);
    ASSERT walt_claim(b,o)->>'op'='preview';
    snap := jsonb_set('{
        "readiness":{"ready":true,"issues":0},"accounts":[{"type":"agent","available":"100","currency":"USDT"}],
        "contract":{"contract_name":"BTC-USDC","contract_id":1,"tick_size":"0.1","max_leverage":5,
                    "min_margin_quote":"2","taker_fee_rate":"0.0005"},
        "rate":{"contract_id":1,"price":"2000"},"positions":[],"orders":[],"results":{"daily_loss_quote":"0"}
    }','{rate,timestamp_ms}',to_jsonb(trunc(extract(epoch FROM clock_timestamp())*1000)));
    gate_input := jsonb_build_object('job',preview,'attempt',1,'snapshot',snap);
    UPDATE walt_settings SET wallet_policies='{}' WHERE space_id=src.memory_id;
    ASSERT walt_gate(b,o,gate_input)->>'error'='policy';
    UPDATE walt_settings SET wallet_policies=jsonb_build_object('BTC-USDC',wallet_limits) WHERE space_id=src.memory_id;
    result := walt_gate(b,o,gate_input);
    ASSERT result#>>'{arguments,takeProfit}'='2100' AND result#>>'{arguments,stopLoss}'='1960';
    result := result||jsonb_build_object('expiresAt',trunc(extract(epoch FROM clock_timestamp())*1000)+60000,
                                         'warnings','[]'::jsonb,'autonomous',false);
    ASSERT finish_dialog(b,o,preview,1,jsonb_build_object('walt_response',result,'fixture',false),120);
    ASSERT EXISTS (SELECT FROM outbox WHERE job_id=preview AND kind='local.sendMessage'
        AND payload->>'text' LIKE '%Лонг BTC%' AND payload::text NOT ILIKE '%демо%');
    SELECT token INTO STRICT tok FROM buttons WHERE job_id=preview AND selection->>'decision'='approve';
    UPDATE external_operations SET state='sent',external_id='733' WHERE job_id=preview AND operation='local.sendMessage';
    ASSERT private_telegram_enqueue(b,o,jsonb_build_object('kind','callback','topic_id',3,'update_id',10,
                                  'message_id',733,'button',tok,'callback_id','test_approve'),100);
    UPDATE jobs SET state='running',attempt=1,lease_until=clock_timestamp()+interval '30 seconds'
        WHERE bot_id=b AND update_id=10 RETURNING id INTO STRICT follow;
    UPDATE buttons SET reserved_by=follow WHERE token=tok;
    ASSERT finish_dialog(b,o,follow,1,request,120);
    ASSERT walt_claim(b,o)->>'decision'='approve';
    gate_input := gate_input||jsonb_build_object('job',follow,'preview',preview,'executable',true,
                                                'order','aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa');
    ASSERT walt_gate(b,o,gate_input)->>'execute'='true';
    ASSERT walt_gate(b,o,gate_input)->>'error'='policy';
    ASSERT EXISTS (SELECT FROM walt_intents WHERE job_id=follow AND live AND order_id IS NULL AND state='unknown');
    ASSERT (SELECT walt_result(i) LIKE '%не вернул номер заявки%' FROM walt_intents i WHERE i.job_id=follow);
    result := walt_reconcile(b,o,jsonb_build_object('job',follow,'order','real-format-id-1','snapshot',snap));
    ASSERT result->>'report' LIKE '%результат неизвестен%' AND result->>'report' NOT ILIKE '%демо%';
    ASSERT EXISTS (SELECT FROM external_operations WHERE job_id=follow AND operation='walt.execute'
                   AND external_id='real-format-id-1' AND state='unknown');
    ASSERT finish_dialog(b,o,follow,1,jsonb_build_object('walt_response',result,'fixture',false),120);
    ASSERT (SELECT walt_signal_plan(m,false) IS NULL FROM market_runs m WHERE m.job_id=card_id);
END $$;

ROLLBACK;
