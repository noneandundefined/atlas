"""Exercise the interactive Walt workflow using only the isolated OAuth and market fixtures."""
import json
from tempfile import TemporaryDirectory
from unittest.mock import patch
from urllib.parse import parse_qsl, urlencode, urlsplit
from urllib.request import urlopen

from integration import ENV, OWNER, callback, message, post, reply_for, sql, wait_for, worker
from office_tests import media
from planning import press, send
from walt import check_receipt, executor, fixture, receipt


def fixture_live(**extra):
    settings = dict(wallet=True, empty_positions=True, no_operation=True, iso_expiry=True, risk_checks=True)
    return fixture(**dict(settings, **extra))


def set_limits(port, topic):
    for offset, symbol in enumerate(("AVAX-USDC", "ETH-USDC"), 91):
        body = send(port, topic*100+offset, f"/walt limits {symbol} 20 1 4 100 2 0.01 60 50", topic)
        assert "сохранены" in body, body


def consent(number, topic, scope, expected="connected"):
    intro = reply_for(number)[1]["text"]
    assert scope in intro and "успешно подключён" not in intro
    url = urlsplit(intro.splitlines()[-1])
    assert (url.scheme, url.netloc, url.path) == ("http", "emulator:8090", "/walt/consent")
    query = dict(parse_qsl(url.query))
    assert query["scope"] == scope and query["code_challenge_method"] == "S256"
    with urlopen("http://emulator:8090/walt/consent", json.dumps(query).encode(), timeout=4) as response:
        path = "/callback?" + urlencode(json.load(response))
    location = receipt(path)
    assert receipt(path) == location
    notice = (" FROM updates u JOIN jobs j USING(bot_id,update_id) JOIN outbox x ON x.job_id=j.id "
              "JOIN external_operations e ON e.job_id=j.id AND e.operation=x.kind "
              "WHERE x.kind='local.sendMessage' AND u.event->>'login_job'="
              f"(SELECT id::text FROM jobs WHERE update_id={number})")
    wait_for("SELECT e.state" + notice, "simulated", 12)
    payload = json.loads(sql("SELECT x.payload" + notice))
    assert payload["chat_id"] == OWNER and payload["message_thread_id"] == topic
    check_receipt(location, payload["text"])
    assert sql("SELECT u.event->>'wallet_status'" + notice) == expected
    if expected == "connected" and scope == "perps.readonly":
        assert "только для чтения" in payload["text"]
    elif expected == "connected":
        assert "Wallet MCP успешно подключён для торговли" in payload["text"]
    elif expected == "limited":
        assert "Доступ к данным подтверждён" in payload["text"] and "успешно подключён для торговли" not in payload["text"]
    else:
        assert "Wallet MCP не подключён" in payload["text"]
        assert sql("SELECT connected_space IS NULL FROM walt_executors") == "t"
    return payload


def click(port, item, number, name, topic):
    job, payload = item
    rows = payload["reply_markup"]["inline_keyboard"]
    button = next((b for row in rows for b in row if b["text"] == name), None)
    assert button, (name, [[b["text"] for b in row] for row in rows])
    event = callback(number, button["callback_data"], job, topic=topic)
    assert post(port, event) == post(port, event) == 200
    return event


def signal(port, number, topic, text="Дай сигнал AVAX"):
    assert post(port, message(number, text=text, message_thread_id=topic)) == 200
    return chart(number)


def chart(number):
    wait_for(f"SELECT state FROM jobs WHERE update_id={number}", "succeeded", 15)
    assert sql("SELECT count(*) FROM outbox o JOIN jobs j ON j.id=o.job_id "
               f"WHERE update_id={number} AND kind='local.sendPhoto'") == "1", reply_for(number)[1]["text"]
    item = media(number)
    caption = item[1]["caption"]
    for label in ("Wallet MCP", "RSI", "UTC", "Риск до стопа"):
        assert caption.count(label) == 1, caption
    assert "Binance" not in caption and len(caption.splitlines()) <= 6, caption
    return item


def login_cases(port):
    topic = 874
    with worker(), worker("--fast"), executor("confirm", "fixture_callback"):
        before = fixture_live(reset_orders=True)["executions"]
        for number, stage, flags in (
            (87401, "scope", dict(wrong_scope=True)),
            (87402, "scope", dict(grant="perps.trade other")),
            (87403, "initialize", dict(version="unknown")),
            (87404, "readiness", dict(invalid_readiness=True)),
            (87405, "restricted", dict(region=True)),
            (87411, "scope", dict(invalid_session=True)),
            (87406, "limited", dict(not_ready=True, grant="perps.readonly perps.trade")),
        ):
            fixture_live(**flags)
            send(port, number, "Подключи Wallet", topic)
            consent(number, topic, "perps.trade", stage)
        set_limits(port, topic)
        assert "активных заявок" in send(port, 87407, "Покажи мои активные заявки AVAX", topic).lower()
        click(port, signal(port, 87408, topic), 87409, "↘️ Шорт AVAX", topic)
        assert "готовность к торговле" in reply_for(87409)[1]["text"]
        fixture_live(grant="perps.trade perps.readonly", version="2025-06-18", lost_session=True)
        send(port, 87410, "Подключи Wallet", topic)
        consent(87410, topic, "perps.trade")
        assert fixture_live()["executions"] == before
        print("Wallet MCP: grants, version negotiation, lost session, limited account, no orders ok", flush=True)


def outlook_cases(port):
    topic = 877
    settings = dict(available="7.91", price="25.00")
    assert ENV["PGHOST"] == "db" and ENV["PGDATABASE"] == "atlas_test"
    assert ENV.get("ATLAS_TEST_ASSISTANT") == "1"

    def ask(number, question):
        event = message(number, text=question, message_thread_id=topic)
        assert post(port, event) == post(port, event) == 200
        wait_for(f"SELECT state FROM jobs WHERE update_id={number}", "succeeded", 20)
        job, reply = reply_for(number)
        wait_for(f"SELECT state FROM external_operations WHERE job_id={job} "
                 "AND operation='local.sendMessage'", "simulated")
        assert reply["chat_id"] == OWNER and reply["message_thread_id"] == topic
        assert not reply.get("reply_markup", {}).get("inline_keyboard")
        assert sql(f"SELECT count(*) FROM outbox WHERE job_id={job} "
                   "AND kind IN ('local.sendMessage','local.sendPhoto','local.sendDocument')") == "1"
        body = reply["text"]
        if question != "5×":
            assert "Мой взгляд" in body and "https://avax.example.org/network" in body, body
        assert "980001.25" not in body and "fixture_" not in body
        return body

    with patch.dict(ENV, ATLAS_FEED_TRANSPORT="fixture", TELEGRAM_TRANSPORT="local"), \
            worker(), worker("--fast"), executor("confirm", "fixture_callback"):
        before = fixture_live(reset_orders=True, **settings)
        send(port, 87700, "Подключи Wallet", topic)
        consent(87700, topic, "perps.trade")

        basic = ask(87701, "Что скажешь про AVAXUSDT?")
        assert "AVAX-USDC" in basic and "Цена 25" in basic and "Wallet MCP" in basic, basic
        assert "7.91 USDT" in basic and "USDC" in basic
        assert "24.75" not in basic and "25.75" not in basic
        question = "Разбери AVAXUSDT, шорт, маржа 2 USDT, плечо 5x, цель 1%, стоп 3%, срок 8 дней"
        scenario = ask(87702, question)
        assert "AVAX-USDC" in scenario and "Шорт · 5×" in scenario and "0.4 AVAX" in scenario, scenario
        assert "24.75" in scenario and "0.09005 USDC" in scenario
        assert "25.75" in scenario and "0.31015 USDC" in scenario

        calculated = ask(87708, "Разбери AVAXUSDT, шорт, маржа 2 USDT, цель 1%, стоп 3%")
        assert all(term in calculated for term in ("Шорт · 1×", "0.08 AVAX", "Предварительный расчёт")), calculated
        assert "Какое плечо" not in calculated
        assert sql("SELECT count(*) FROM prompts p JOIN jobs j ON j.id=p.job_id WHERE j.update_id=87708") == "0"

        # A model cannot add an execution tool or invent the owner's amounts.
        calls = fixture_live(**settings)["calls"]
        public = ask(87703, "Как оцениваешь AVAXUSDT?")
        assert "AVAX-USDC" not in public and "7.91" not in public
        assert fixture_live(**settings)["calls"] == calls
        unsupported = ask(87704, "Твоё мнение про AVAXUSDT?")
        assert "AVAX-USDC" in unsupported and "25" in unsupported, unsupported
        assert "24.75" not in unsupported and "25.75" not in unsupported and "5×" not in unsupported

        # A rate without a timestamp or fee schedule only supports a gross estimate.
        fixture_live(compact_market=True, price="25", empty=True, reset_calls=True)
        try:
            compact = ask(87707, question)
        finally:
            after = fixture_live(**settings)
        assert "AVAX-USDC" in compact and "25 USDC" in compact, compact
        assert all(term in compact.lower() for term in
                   ("время котировки", "до комиссий", "24.75", "25.75", "не указал")), compact
        assert all(term not in compact.lower() for term in
                   ("после комиссий", "7.91", "не удалось проверить", "расчёт пропущен")), compact
        reads = set(after["calls"])
        assert {"balance_get", "perps_list_contracts", "perps_latest_rate"} <= reads
        assert reads <= {"perps_guide", "perps_readiness", "balance_get", "perps_list_contracts",
                         "perps_latest_rate", "perps_list_orders", "perps_list_positions", "perps_trade_results"}, reads
        assert after["executions"] == before["executions"] and after["orders"] == 0

        # A dated closed candle supplies analysis when the current rate
        # races the forming candle, the server clock is unusable, or 1m
        # is absent from the advertised intervals.
        for number, flags, expected in (
                (87730, dict(moving_mark=True), "1m"),
                (87731, dict(stale_clock=True, no_latest=True), "1m"),
                (87732, dict(no_minute=True), "15m"),
                (87733, dict(stale_clock=True, old_quote_history=True), "")):
            fixture_live(native_wallet=True, available="7.91", reset_calls=True, **flags)
            dated = ask(number, question)
            state = fixture_live(**settings)
            if expected:
                assert f"Закрытие свечи Wallet {expected}" in dated and "UTC." in dated, dated
                assert "25 USDC" in dated and "Шорт · 5×" in dated, dated
                assert "Возможность входа не проверена" in dated and "не указал время" not in dated, dated
            else:
                assert "Закрытие свечи Wallet" not in dated and "не указал время" in dated, dated
            assert "perps_candles" in state["calls"] and "perps_prepare_order_place" not in state["calls"]
            assert state["executions"] == before["executions"] and not state["orders"]

        scope = sql("SELECT memory_id FROM updates WHERE update_id=87701")
        assert sql(f"SELECT count(*) FROM walt_intents WHERE space_id={scope}") == "0"
        assert sql(f"SELECT count(*) FROM walt_previews WHERE space_id={scope}") == "0"
        assert sql(f"SELECT count(*) FROM updates WHERE memory_id={scope} AND event ? 'market_outlook'") == "0"
        assert sql(f"SELECT count(*) FROM memory_turns WHERE space_id={scope} "
                   "AND (question||answer) ~ '7[.]91|980001[.]25|fixture_(bearer|confirm|refresh)_'") == "0"
        send(port, 87705, "/forget", topic=topic)
        press(port, 87705, 87706, "Очистить память", topic=topic)
        fixture(reset_orders=True)
        print("Wallet outlook: public sources, private contract, grounded scenario, injection and no trades ok", flush=True)


def native_wallet_cases(port):
    """Public Walt tool schemas with a rate that has no timestamp."""
    def native(**flags):
        return fixture_live(native_wallet=True, **flags)

    def confirmed(topic, number, item, name, side, contract):
        before = native(reset_calls=True)["executions"]
        click(port, item, number, name, topic)
        ticket = reply_for(number)
        body = ticket[1]["text"]
        assert f"Walt {side} " in body and "TP" in body and "SL" in body and "$1.00" in body, body
        assert "Ставка taker 0.05%" in body and "Предпросмотр Wallet" in body, body
        assert sql(f"SELECT projection ? 'wallet_summary' FROM walt_previews WHERE job_id={ticket[0]}") == "f"
        prepared = native()
        assert prepared["orders"] == 0 and prepared["executions"] == before
        calls = prepared["calls"]
        assert {"perps_list_contracts", "perps_latest_rate", "perps_candles", "perps_trade_results",
                "perps_prepare_order_place"} <= set(calls), calls
        prepare = calls.index("perps_prepare_order_place")
        assert calls[prepare-3:prepare] == ["get_server_time", "perps_candles", "perps_latest_rate"], calls
        assert calls.count("perps_prepare_order_place") == 1

        native(reset_calls=True)
        token = ticket[1]["reply_markup"]["inline_keyboard"][1][0]["callback_data"]
        click(port, ticket, number+1, name+" — $1.00", topic)
        result = reply_for(number+1)[1]["text"]
        assert "исполнена" in result, result
        assert post(port, callback(number+2, token, ticket[0], topic=topic)) == 200
        assert sql(f"SELECT count(*) FROM updates WHERE update_id={number+2}") == "0"
        after = native()
        assert after["orders"] == 1 and after["executions"] == before+1
        calls = after["calls"]
        sent = calls.index("perps_execute_operation")
        assert {"get_server_time", "perps_latest_rate", "perps_candles"} <= set(calls[:sent]), calls
        assert {"perps_list_orders", "perps_list_positions"} <= set(calls[sent+1:]), calls
        levels = "p.target<i.price AND p.stop>i.price" if side == "short" else "p.target>i.price AND p.stop<i.price"
        assert sql("SELECT count(*) FROM walt_intents i JOIN walt_protection p ON p.entry_id=i.job_id "
                   f"WHERE i.preview_id={ticket[0]} AND i.arguments->>'side'='{side}' "
                   f"AND i.arguments->>'contractId'='{contract}' AND i.state='filled' AND NOT i.live "
                   f"AND i.fee>0 AND p.state='active' AND {levels}") == "1"
        close_fixture(port, topic, number+5, native=True, symbol="AVAX-USDC" if side == "short" else "ETH-USDC")
        send(port, number+3, "/forget", topic=topic)
        press(port, number+3, number+4, "Очистить память", topic=topic)
        native(reset_orders=True)

    assert ENV["PGHOST"] == "db" and ENV["PGDATABASE"] == "atlas_test"
    assert ENV.get("ATLAS_TEST_ASSISTANT") == "1"
    with worker(), worker("--fast"), executor("confirm", "fixture_callback"):
        topic = 878
        before = native(reset_orders=True)["executions"]
        send(port, 87800, "Подключи Wallet", topic)
        consent(87800, topic, "perps.trade")
        set_limits(port, topic)
        # Obtain a good chart, then break just the quote or fee read on button press.
        rejected = ("stale", "stale_clock", "wrong_close", "wrong_market", "missing_fee", "bad_checks",
                    "unsafe_summary", "daily_limit", "unknown_funding")
        for number, flag in enumerate(rejected):
            start = 87801+number*2
            item = signal(port, start, topic)
            native(reset_calls=True, **{flag: True})
            click(port, item, start+1, "↘️ Шорт AVAX", topic)
            job, reply = reply_for(start+1)
            after = native()
            assert reply["text"] and " — $1.00" not in str(reply) and "fixture_confirm_" not in str(reply), flag
            assert sql(f"SELECT count(*) FROM walt_previews WHERE job_id={job}") == "0", flag
            assert after["executions"] == before and not after["orders"], flag
            previewed = "perps_prepare_order_place" in after["calls"]
            assert previewed == (flag in ("bad_checks", "unsafe_summary")), (flag, after["calls"])

        # A previously valid preview does not authorize stale data at the final tap.
        click(port, signal(port, 87821, topic), 87822, "↘️ Шорт AVAX", topic)
        ticket = reply_for(87822)
        native(reset_calls=True, wrong_close=True)
        click(port, ticket, 87823, "↘️ Шорт AVAX — $1.00", topic)
        assert "исполнена" not in reply_for(87823)[1]["text"]
        blocked = native()
        assert blocked["executions"] == before and not blocked["orders"]
        assert "perps_latest_rate" in blocked["calls"] and "perps_execute_operation" not in blocked["calls"]
        confirmed(topic, 87825, signal(port, 87824, topic), "↘️ Шорт AVAX", "short", 0)

    with worker(), worker("--fast"), executor("confirm", "fixture_callback"):
        topic = 879
        native(reset_orders=True)
        send(port, 87900, "Подключи Wallet", topic)
        consent(87900, topic, "perps.trade")
        set_limits(port, topic)
        click(port, signal(port, 87901, topic), 87902, "⚡ Следующий сигнал", topic)
        confirmed(topic, 87903, chart(87902), "↗️ Лонг ETH", "long", 2)
        assert sql("SELECT count(*) FROM outbox WHERE payload::text ~ 'fixture_(bearer|confirm|refresh)_'") == "0"
        fixture(reset_orders=True)
        print("Wallet MCP: native minute marks, fees, protected short and long, replay and refusals ok", flush=True)


def close_fixture(port, topic, number, native=False, symbol="AVAX-USDC"):
    fixture_live(reset_orders=True, native_wallet=native)
    assert send(port, number, "/walt positions", topic)
    wait_for("SELECT count(*) FROM walt_intents i JOIN walt_protection p ON p.entry_id=i.job_id "
             f"JOIN memory_spaces m ON m.id=i.space_id WHERE m.topic_id={topic} AND i.symbol='{symbol}' "
             "AND p.state<>'closed'", "0", 12)


def missing_receipt(port):
    topic = 939
    with worker(), worker("--fast"):
        with executor("confirm", "fixture_callback"):
            before = fixture_live(reset_orders=True)["executions"]
            send(port, 93900, "Подключи Wallet", topic)
            consent(93900, topic, "perps.trade")
            set_limits(port, topic)
            click(port, signal(port, 93901, topic), 93902, "↘️ Шорт AVAX", topic)
            ticket = reply_for(93902)
            fixture_live(lost_reply=True, ambiguous_fill=True)
            click(port, ticket, 93903, "↘️ Шорт AVAX — $1.00", topic)
            assert "неизвестен" in reply_for(93903)[1]["text"]
            state = ("SELECT i.state||'/'||COALESCE(i.order_id,'-') FROM walt_intents i "
                     f"WHERE i.preview_id={ticket[0]}")
            assert sql(state) == "unknown/-"
            send(port, 93904, "/forget", topic)
            press(port, 93904, 93905, "Очистить память", topic)
            assert sql(state) == "unknown/-"
            for number, command in ((93917, "Подключи Wallet"), (93918, "/walt readonly")):
                warning = send(port, number, command, topic)
                assert "остановит контроль" in warning and "/walt disconnect confirm" in warning, warning
                assert "/walt/consent" not in warning
            assert "1.32 USDT" in send(port, 93919, "/walt account", topic)

        with executor("readonly", "fixture_callback"):
            send(port, 93906, "/walt readonly", topic)
            consent(93906, topic, "perps.readonly")
            sql(f"UPDATE walt_intents SET checked_at=now()-interval '10 seconds' WHERE preview_id={ticket[0]}")
            wait_for(f"SELECT warned_unknown FROM walt_intents WHERE preview_id={ticket[0]}", "t", 10)
            assert sql("SELECT count(*) FROM outbox x JOIN jobs j ON j.id=x.job_id "
                       "JOIN updates u USING(bot_id,update_id) WHERE j.reason='walt_risk' AND u.topic_id=939 "
                       "AND x.payload->>'text' LIKE '%неизвестен%'") == "1"
            listing = send(port, 93907, "/walt reconcile", topic)
            assert listing.count("/walt bind") == 2 and "unrelated" in listing, listing
            assert sql(state) == "unknown/-"
            review, _ = reply_for(93907)
            first = f"/walt bind {review} 1"
            assert "Нет действующего выбора" in send(port, 93908, first, topic+1)
            fixture_live(hide_order=True)
            assert "устарела" in send(port, 93909, first, topic)
            assert sql(state) == "unknown/-"
            fixture_live(ambiguous_fill=True)
            listing = send(port, 93910, "/walt reconcile", topic)
            review, _ = reply_for(93910)
            assert "Нет действующего выбора" in send(port, 93911, first, topic)
            selected = f"/walt bind {review} 1"
            assert selected in listing and "исполнена" in send(port, 93912, selected, topic)
            outcome = sql(state)
            assert outcome.startswith("filled/") and "unrelated" not in outcome
            assert "Нет действующего выбора" in send(port, 93913, selected, topic)
            assert sql("SELECT count(*) FROM walt_intents i JOIN walt_protection g ON g.entry_id=i.job_id "
                       f"WHERE i.preview_id={ticket[0]} AND g.state='active'") == "1"
            assert fixture_live()["executions"] == before+1
            close_fixture(port, topic, 93914)
            send(port, 93915, "/forget", topic)
            press(port, 93915, 93916, "Очистить память", topic)
    print("Wallet MCP: lost receipt, explicit selection, stale or foreign choice, one submission ok", flush=True)


def readonly(port):
    topic = 937
    with worker(), worker("--fast"), executor("readonly", "fixture_callback"):
        before = fixture_live(reset_orders=True, reset_calls=True)["executions"]
        prompt = send(port, 93700, "/walt signal BTCUSDT", topic)
        assert "BTC-USDC" in prompt and "BTCUSDT-USDC" not in prompt
        assert "Только чтение" in send(port, 93701, "/walt signal", topic)
        press(port, 93701, 93702, "📊 Только чтение", topic)
        consent(93702, topic, "perps.readonly")
        fixture_live(delay_candles=True)
        first = signal(port, 93703, topic)
        fixture_live()
        phases = sql("SELECT payload->>'text' FROM outbox WHERE kind='local.sendMessageDraft' "
                     f"AND job_id={first[0]} AND payload->>'draft_id'=job_id::text AND delivery_after IS NULL "
                     f"AND payload->>'message_thread_id'='{topic}' ORDER BY id")
        assert phases.splitlines() == ["Получаю свечи из Wallet…", "Проверяю условия сигнала…"], phases
        assert sql(f"SELECT delivery_attempts FROM outbox WHERE job_id={first[0]} "
                   "AND payload->>'text'='Получаю свечи из Wallet…'") == "1"
        body = first[1]["caption"]
        assert "Только чтение" in body and "RSI" in body and "UTC" in body, body
        assert "↘️ Шорт AVAX · расчёт" in str(first[1]["reply_markup"])
        click(port, first, 93704, "⚡ Следующий сигнал", topic)
        second = chart(93704)
        assert "ETH-USDC" in second[1]["caption"]
        click(port, second, 93705, "⚡ Следующий сигнал", topic)
        wait_for("SELECT state FROM jobs WHERE update_id=93705", "succeeded", 15)
        scope = sql("SELECT memory_id FROM updates WHERE update_id=93703")
        assert sql(f"SELECT count(*)=count(DISTINCT (period_end_ms,snapshot#>>'{{instrument,contract}}')) "
                   f"FROM market_runs WHERE space_id={scope}") == "t"
        assert "1.32 USDT" in send(port, 93706, "/walt account", topic)
        assert "активных заявок" in send(port, 93707, "/walt orders", topic).lower()
        assert sql(f"SELECT count(*) FROM walt_intents WHERE space_id={scope}") == "0"
        after = fixture_live()
        assert before == after["executions"] and not after["orders"]
        assert not any(name.startswith(("perps_prepare", "perps_execute")) for name in after["calls"])
        send(port, 93708, "/forget", topic)
        press(port, 93708, 93709, "Очистить память", topic)
    print("Wallet MCP: read-only signals, contract clarification, candle history and no trading calls ok", flush=True)


def session_cases(port):
    topic = 934
    with TemporaryDirectory() as vault, patch.dict(ENV, ATLAS_FEED_TRANSPORT="fixture"), worker(), worker("--fast"):
        before = fixture_live(reset_orders=True, reset_calls=True)

        def overview(number):
            # The model fixture returns walt_connect for this public question.
            body = send(port, number, "можешь рассказать про linkusdt", topic)
            assert "Обзор Chainlink" in body and "https://link.example.org/" in body, body
            assert not any(word in body for word in ("Wallet", "perps.", "code_challenge", "1.32 USDT"))

        with patch.dict(ENV, ATLAS_WALT_VAULT=vault):
            with executor("confirm", "fixture_callback"):
                overview(93400)
                assert fixture_live()["registrations"] == before["registrations"]
                send(port, 93401, "Подключи Wallet", topic)
                consent(93401, topic, "perps.trade")
                stored = " FROM walt_grants g JOIN memory_spaces m ON m.id=g.space_id WHERE m.topic_id=934"
                assert sql("SELECT count(*)" + stored) == "1"
                assert sql("SELECT strpos(encode(g.sealed,'escape'),'fixture_')=0" + stored) == "t"
                version = sql("SELECT g.xmin" + stored)
                login = fixture_live(reset_calls=True)
                overview(93402)
                assert fixture_live()["registrations"] == login["registrations"]

            scope = sql("SELECT memory_id FROM updates WHERE update_id=93402")
            sql(f"DELETE FROM wallet_notifications WHERE space_id={scope}")
            # Only the public discovery GET may be retried. Both restarts
            # together still consume exactly two single-use refresh tokens.
            fixture_live(unavailable_discovery_once=True)
            for number in (93403, 93404):
                with executor("confirm", "fixture_callback"):
                    wait_for("SELECT s.mode||'/'||s.trading FROM walt_settings s JOIN memory_spaces m "
                             "ON s.space_id=m.id JOIN walt_executors e ON e.connected_space=m.id "
                             "WHERE m.topic_id=934", "readonly/false", 15)
                    wait_for(f"SELECT enabled AND NOT muted_by_owner FROM wallet_notifications WHERE space_id={scope}", "t")
                    assert "1.32 USDT" in send(port, number, "/walt account", topic)
                    updated = sql("SELECT g.xmin" + stored)
                    assert updated and updated != version
                    version = updated
                    if number == 93404:
                        assert "Только чтение" in signal(port, 93405, topic)[1]["caption"]
                        assert "отключено" in send(port, 93406, "/walt disconnect", topic)
                        assert sql("SELECT count(*)" + stored) == "0"
            after = fixture_live()
            assert after["discoveries"] == login["discoveries"]+3
            assert after["registrations"] == login["registrations"] and after["refreshes"] == login["refreshes"]+2
            assert after["revocations"] == login["revocations"]+2 and after["executions"] == before["executions"]
            assert not any(name.startswith(("perps_prepare", "perps_execute")) for name in after["calls"])
            with executor("confirm", "fixture_callback"):
                assert "подключить Wallet" in send(port, 93407, "/walt account", topic)
                assert fixture_live()["refreshes"] == after["refreshes"]
                send(port, 93410, "/walt readonly", topic)
                consent(93410, topic, "perps.readonly")
            with TemporaryDirectory() as other, patch.dict(ENV, ATLAS_WALT_VAULT=other), executor("readonly", "fixture_callback"):
                assert "подключить Wallet" in send(port, 93411, "/walt account", topic)
                assert fixture_live()["refreshes"] == after["refreshes"]

            def pulses(seconds):
                wait_for("SELECT count(*) FROM walt_executors e JOIN pg_stat_activity a "
                         "ON e.pid=a.pid AND e.started_at=a.backend_start "
                         f"WHERE e.checked_at>=e.started_at+interval '{seconds} seconds'", "1", seconds+5)

            # A continuing discovery outage must stop after the second GET.
            outage = fixture_live(unavailable_discovery=True)
            with executor("readonly", "fixture_callback"):
                pulses(9)
                stats = fixture_live()
                assert stats["discoveries"] == outage["discoveries"]+2
                assert stats["refreshes"] == outage["refreshes"]
                assert sql("SELECT connected_space IS NULL FROM walt_executors") == "t"
                assert sql("SELECT count(*)" + stored) == "1"

            # An ambiguous token POST must not trigger an automatic refresh.
            failed = fixture_live(unavailable_refresh_once=True)
            with executor("readonly", "fixture_callback"):
                pulses(6)
                stats = fixture_live()
                assert stats["refreshes"] == failed["refreshes"]+1
                assert stats["discoveries"] == failed["discoveries"]+1
                assert sql("SELECT connected_space IS NULL FROM walt_executors") == "t"
                assert sql("SELECT count(*)" + stored) == "1"

            # The retry is a timer, not a blocking sleep. Process disconnect
            # and a new authorization request before the original timer fires.
            interrupted = fixture_live(unavailable_discovery_once=True)
            with executor("readonly", "fixture_callback"):
                pulses(1)
                assert "отключено" in send(port, 93414, "/walt disconnect", topic)
                assert sql("SELECT count(*)" + stored) == "0"
                send(port, 93415, "/walt readonly", topic)
                pulses(6)
                consent(93415, topic, "perps.readonly")
                stats = fixture_live()
                assert stats["refreshes"] == interrupted["refreshes"]
                assert stats["discoveries"] == interrupted["discoveries"]+2
                assert stats["executions"] == before["executions"]

            with executor("readonly", "fixture_callback"):
                wait_for("SELECT count(*) FROM walt_executors e JOIN memory_spaces m "
                         "ON m.id=e.connected_space WHERE m.topic_id=934", "1")
                assert "1.32 USDT" in send(port, 93412, "/walt account", topic)
            fixture_live(revoked=True)
            with executor("readonly", "fixture_callback"):
                wait_for("SELECT count(*)" + stored, "0")
                assert "подключить Wallet" in send(port, 93413, "/walt account", topic)
                fixture_live()
            send(port, 93408, "/forget", topic)
            press(port, 93408, 93409, "Очистить память", topic)
    print("Wallet MCP: public question, isolated refresh rotation, read-only recovery, disconnect ok", flush=True)


def run(port):
    session_cases(port)
    login_cases(port)
    readonly(port)
    outlook_cases(port)
    native_wallet_cases(port)
    missing_receipt(port)
    topic = 873
    assert ENV.get("ATLAS_TEST_ASSISTANT") == "1"
    with worker(), worker("--fast"), executor("confirm", "fixture_callback"):
        before = fixture_live(reset_orders=True)["executions"]
        assert "подключить Wallet MCP" in send(port, 87300, "Дай сигнал", topic)
        press(port, 87300, 87301, "🔌 Подключить Wallet", topic)
        consent(87301, topic, "perps.trade")
        unrestricted = signal(port, 87390, topic)
        assert "отдельные лимиты" in unrestricted[1]["caption"]
        assert unrestricted[1]["caption"].count("AVAX-USDC") == 1
        assert "Присылай сильные сигналы" not in unrestricted[1]["caption"]
        fallback = sql(f"SELECT wallet_signal_text(c) FROM market_runs c WHERE job_id={unrestricted[0]}")
        assert all(fallback.count(label) == 1 for label in
                   ("AVAX-USDC", "стоп ", "цель ", "Wallet MCP", "UTC", "RSI", "Риск до стопа")), fallback
        assert "График недоступен" in fallback, fallback
        click(port, unrestricted, 87389, "↘️ Шорт AVAX · расчёт", topic)
        calculation = reply_for(87389)[1]["text"]
        assert "Предварительный расчёт карточки" in calculation, calculation
        assert "Какую сумму" not in calculation and "Ответь в течение" not in calculation
        assert "бюджет маржи" in calculation and "Заявка не создавалась" in calculation, calculation
        assert sql("SELECT count(*) FROM walt_previews p JOIN jobs j ON j.id=p.job_id WHERE j.update_id=87389") == "0"
        assert sql("SELECT count(*) FROM updates WHERE update_id=87389 AND event ?| ARRAY['text','market_outlook']") == "0"
        assert fixture_live()["executions"] == before
        set_limits(port, topic)
        initial = signal(port, 87302, topic)
        stages = sql(f"""SELECT payload#>>'{{rich_message,html}}' FROM outbox WHERE job_id={initial[0]}
            AND kind='local.sendRichMessageDraft' AND payload->>'draft_id'=job_id::text ORDER BY id""")
        assert "Проверяю условия сигнала в Wallet…" in stages, stages
        assert stages.endswith("Строю график и отмечаю уровни…</tg-thinking>"), stages
        click(port, initial, 87303, "↘️ Шорт AVAX", topic)
        first = reply_for(87303)
        body = first[1]["text"]
        assert "$1.32" in body and "минимум $1.00" in body and "1×" in body, body
        assert "Цель (TP)" in body and "Стоп (SL)" in body
        assert [len(row) for row in first[1]["reply_markup"]["inline_keyboard"]] == [5, 1, 1]
        for n, label, check in ((4, "+", "$1.01"), (5, "−", "$1.00"), (6, "Max", "$1.30"),
                                (7, "Min", "$1.00"), (8, "$1.00", "1×")):
            click(port, first, 87300+n, label, topic)
            first = reply_for(87300+n)
            assert check in first[1]["text"], first[1]["text"]
        assert fixture_live()["executions"] == before
        click(port, first, 87309, "⬅️ Назад", topic)
        again = chart(87309)
        click(port, again, 87310, "⚡ Следующий сигнал", topic)
        second = chart(87310)
        assert second[1]["caption"].count("ETH-USDC") == 1 and "EMA 12 выше EMA 26" in second[1]["caption"]
        click(port, second, 87311, "↗️ Лонг ETH", topic)
        order = reply_for(87311)
        assert "Лонг ETH" in order[1]["text"], order[1]["text"]
        click(port, order, 87312, "⬅️ Назад", topic)
        chart(87312)
        assert fixture_live()["executions"] == before
        print("Wallet MCP: connected, short / long from marks, adjustable ticket and back ok", flush=True)

        fixture_live(available="0.99")
        click(port, signal(port, 87313, topic), 87314, "↘️ Шорт AVAX", topic)
        assert "нужны минимум" in reply_for(87314)[1]["text"]
        fixture_live(flat=True)
        assert "Подходящих условий нет среди проверенных контрактов" in send(port, 87315, "Дай сигнал", topic)
        no_signal = send(port, 87388, "/walt signal AVAX", topic)
        assert "AVAX-USDC · нет сигнала" in no_signal and "EMA, RSI и ATR" in no_signal, no_signal
        fixture_live(gap=True)
        no_signal = send(port, 87387, "/walt signal AVAX", topic)
        assert "AVAX-USDC · нет сигнала" in no_signal and "свечей есть пропуск" in no_signal, no_signal
        fixture_live(missing="perps_candles")
        assert "Wallet MCP" in send(port, 87316, "Дай сигнал", topic)
        fixture_live()
        sql("UPDATE schedule_settings SET quiet_from=NULL, quiet_to=NULL")
        scope = sql("SELECT memory_id FROM updates WHERE update_id=87316")
        assert sql(f"SELECT enabled AND NOT muted_by_owner FROM wallet_notifications WHERE space_id={scope}") == "t"
        sql(f"UPDATE wallet_notifications SET next_at=now() WHERE space_id={scope}")
        notice = (" FROM wallet_notifications n JOIN jobs j ON n.pending=j.id "
                  f"WHERE n.space_id={scope}")
        wait_for("SELECT j.state" + notice, "succeeded", 15)
        first_scan = int(sql("SELECT j.update_id" + notice))
        assert first_scan < 0
        chart(first_scan)
        assert sql(f"SELECT count(*) FROM walt_intents WHERE space_id={scope}") == "0"
        assert fixture_live()["executions"] == before
        # The same close must stay silent even after the four-hour throttle expires.
        sql(f"UPDATE wallet_notifications SET next_at=now(),last_sent=now()-interval '5 hours' WHERE space_id={scope}")
        wait_for("SELECT j.reason" + notice, "wallet_silent")
        assert "выключены" in send(port, 87318, "Отключи сигналы", topic)
        assert sql(f"SELECT NOT enabled AND muted_by_owner FROM wallet_notifications WHERE space_id={scope}") == "t"
        print("Wallet MCP: missing tool, flat market, low balance, strong notification and deduplication ok", flush=True)

        fixture_live(bad_checks=True)
        click(port, signal(port, 87319, topic), 87320, "↘️ Шорт AVAX", topic)
        assert "не подтвердил" in reply_for(87320)[1]["text"]
        fixture_live(warning=True)
        click(port, signal(port, 87321, topic), 87322, "↘️ Шорт AVAX", topic)
        first = reply_for(87322)
        assert "Высокое кредитное плечо" in first[1]["text"]
        label = "↘️ Шорт AVAX — $1.00"
        changed = dict(price="25.01")
        fixture_live(**changed)
        click(port, first, 87323, label, topic)
        renewed = reply_for(87323)
        assert "Условия изменились" in renewed[1]["text"], renewed[1]["text"]
        assert fixture_live(**changed)["executions"] == before
        token = renewed[1]["reply_markup"]["inline_keyboard"][1][0]["callback_data"]
        assert post(port, callback(87324, token, renewed[0], topic=topic+1)) == 200
        assert sql("SELECT count(*) FROM updates WHERE update_id=87324") == "0"
        click(port, renewed, 87325, label, topic)
        report = reply_for(87325)[1]["text"]
        assert "исполнена" in report, report
        assert post(port, callback(87326, token, renewed[0], topic=topic)) == 200
        assert sql("SELECT count(*) FROM updates WHERE update_id=87326") == "0"
        assert sql("SELECT count(*) FROM walt_intents i JOIN walt_protection p ON p.entry_id=i.job_id "
                   f"WHERE i.preview_id={renewed[0]} AND NOT i.live AND i.order_id IS NOT NULL AND i.state='filled' "
                   "AND p.state='active' AND p.target<i.price AND p.stop>i.price") == "1"
        assert fixture_live(**changed)["executions"] == before+1
        assert sql("SELECT count(*) FROM outbox WHERE payload::text ~ 'fixture_(bearer|confirm|refresh)_'") == "0"
        close_fixture(port, topic, 87329)
        send(port, 87327, "/forget", topic=topic)
        press(port, 87327, 87328, "Очистить память", topic=topic)
        fixture(reset_orders=True)
        print("Wallet MCP: changed price, replay, foreign topic, single execution, protection and erasure ok", flush=True)

    with worker(), worker("--fast"), executor("confirm", "fixture_callback"):
        topic = 876
        previous = fixture_live(unavailable_discovery=True)["registrations"]
        error = send(port, 87622, "подключить wallet", topic)
        assert "получить ссылку" in error and "отозван" not in error and "/walt" not in error, error
        assert fixture_live()["registrations"] == previous
        before = fixture_live(reset_orders=True)["executions"]
        send(port, 87600, "подключить wallet", topic)
        consent(87600, topic, "perps.trade")
        set_limits(port, topic)
        assert "1.32 USDT" in send(port, 87601, "/walt account", topic)
        fixture_live(active_orders=True)
        active = send(port, 87612, "Покажи мои активные заявки", topic)
        assert "AVAX-USDC" in active and "ETH-USDC" in active and "1.25 USDT" in active, active
        filtered = send(port, 87613, "Получи активные заявки AVAX", topic)
        assert "AVAX-USDC" in filtered and "ETH-USDC" not in filtered, filtered
        fixture_live()
        assert "активных заявок" in send(port, 87614, "Покажи мои активные заявки", topic).lower()
        limits = dict(price="40.00", min_size="0.100", step_size="0.001", min_notional=None,
                      min_margin=None, max_leverage=20, maintenance_margin_rate="0.01")
        fixture_live(**limits, liquidation_price="40.01")
        click(port, signal(port, 87615, topic), 87616, "↘️ Шорт AVAX", topic)
        assert "не подтвердил" in reply_for(87616)[1]["text"]
        fixture_live(**limits, liquidation_price="41.98")
        click(port, signal(port, 87617, topic), 87618, "↘️ Шорт AVAX", topic)
        body = reply_for(87618)[1]["text"]
        assert "4×" in body and "минимум $0.20" in body and "41.98" in body, body
        click(port, reply_for(87618), 87619, "Min", topic)
        body = reply_for(87619)[1]["text"]
        assert "20×" in body and "$0.20" in body and "объём $4.00" in body, body
        click(port, reply_for(87619), 87620, "Max", topic)
        assert "4×" in reply_for(87620)[1]["text"]
        fixture_live(**limits, available="0.21")
        click(port, reply_for(87620), 87621, "Min", topic)
        assert "Подходящего плеча нет" in reply_for(87621)[1]["text"]
        fixture_live(min_notional="1.95")
        first = signal(port, 87602, topic, "Дай сигнал")
        click(port, first, 87603, "⚡ Следующий сигнал", topic)
        click(port, chart(87603), 87604, "↗️ Лонг ETH", topic)
        click(port, reply_for(87604), 87605, "$1.00", topic)
        order = reply_for(87605)
        assert fixture_live(min_notional="1.95")["executions"] == before
        click(port, order, 87606, "↗️ Лонг ETH — $1.00", topic)
        assert "исполнена" in reply_for(87606)[1]["text"]
        assert sql("SELECT count(*) FROM walt_intents i JOIN walt_protection p ON p.entry_id=i.job_id "
                   f"WHERE i.preview_id={order[0]} AND NOT i.live AND i.arguments->>'leverage'='2' "
                   "AND p.state='active' AND p.target>i.price AND p.stop<i.price") == "1"
        assert fixture_live()["executions"] == before+1
        assert "входы запрещены" in send(port, 87609, "Стоп торговля", topic)
        stop, _ = reply_for(87609)
        assert "запрет на торговлю" in send(port, 87610, "Дай сигнал", topic)
        assert "Запрет снят" in send(port, 87611, f"/walt resume {stop}", topic)
        close_fixture(port, topic, 87623, symbol="ETH-USDC")
        send(port, 87607, "/forget", topic=topic)
        press(port, 87607, 87608, "Очистить память", topic=topic)
        fixture(reset_orders=True)
        print("Wallet MCP: chat consent, agent balance and confirmed long with 2x leverage and TP/SL ok", flush=True)
