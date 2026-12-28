"""Private Walt requests over the production worker/executor boundary, fixtures only."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import http.client
import json
import os
import signal
import subprocess
import time
from urllib.parse import parse_qsl, urlencode, urlsplit
from urllib.request import urlopen

from integration import BIN, BOT, ENV, OWNER, callback, message, post, reply_for, sql, wait_for, worker
from planning import identifier, press, send
from smoke import request

TOPIC = 93
POLICY = "policy BTC-USDC 3 10 40 200 2 20 30 50"
PREVIEW = "preview BTC-USDC long 10 2 100000 105000 98000"


def fixture(**flags):
    with urlopen("http://emulator:8090/walt/test", json.dumps(flags).encode(), timeout=4) as response:
        return json.load(response)


@contextmanager
def executor(mode, transport="fixture"):
    assert transport in ("fixture", "fixture_callback")
    env = dict(ENV, TRADING_MODE=mode, WALT_TRANSPORT=transport, REQUEST_TIMEOUT_MS="1500")
    if transport == "fixture_callback" and mode in ("confirm", "auto"):
        env["EXTERNAL_WRITES"] = "true"
    env.pop("TELEGRAM_WEBHOOK_SECRET", None)
    with subprocess.Popen([os.path.join(BIN, "trade-executor")], env=env) as process:
        try:
            wait_for("SELECT ceiling FROM walt_executors e JOIN pg_stat_activity a "
                     "ON e.pid=a.pid AND e.started_at=a.backend_start", mode)
            yield process
        finally:
            if process.returncode != -9:
                process.terminate()
                assert process.wait(timeout=8) == 0


def receipt(path):
    client = http.client.HTTPConnection("127.0.0.1", 8765, timeout=4)
    try:
        client.request("GET", path)
        response = client.getresponse()
        assert response.status == 303, response.status
        location = response.getheader("Location")
        assert location.startswith("/wallet-result?ticket=")
        assert response.getheader("Cache-Control") == "no-store"
        assert response.getheader("Referrer-Policy") == "no-referrer"
        body = response.read().decode()
        for key, value in parse_qsl(urlsplit(path).query):
            assert value not in location and value not in body
        return location
    finally:
        client.close()


def check_receipt(location, expected):
    status, page = request(8765, location)
    assert status == 200 and page.decode() == expected
    assert "fixture_bearer" not in expected and "fixture_refresh" not in expected


def oauth_callback(port):
    topic = 850

    def consent(intro):
        assert "perps.readonly" in intro and "/walt account" not in intro and "успешно" not in intro
        url = urlsplit(intro.splitlines()[-1])
        assert (url.scheme, url.netloc, url.path) == ("http", "emulator:8090", "/walt/consent")
        query = dict(parse_qsl(url.query))
        assert query["scope"] == "perps.readonly"
        with urlopen("http://emulator:8090/walt/consent", json.dumps(query).encode(), timeout=4) as response:
            return "/callback?" + urlencode(json.load(response))

    def notice(number):
        return (" FROM updates u JOIN jobs j USING(bot_id,update_id) JOIN outbox x ON x.job_id=j.id "
                "JOIN external_operations e ON e.job_id=j.id AND e.operation=x.kind "
                "WHERE x.kind='local.sendMessage' AND u.event->>'login_job'="
                f"(SELECT id::text FROM jobs WHERE update_id={number})")

    def delivered(number, success=True, thread=topic):
        wait_for("SELECT e.state" + notice(number), "simulated")
        expected = "walt_connected" if success else "walt_login_failed"
        assert sql("SELECT u.event->>'kind'" + notice(number)) == expected
        assert sql("SELECT walt_connection_current(u)" + notice(number)) == "t"
        payload = json.loads(sql("SELECT x.payload" + notice(number)))
        assert payload["chat_id"] == OWNER and payload.get("message_thread_id") == thread
        assert ("Walt успешно подключён" in payload["text"]) == success
        assert "Эмулятор" in payload["text"]
        assert sql("SELECT count(*)" + notice(number)) == "1"
        return payload["text"]

    with worker(), worker("--fast"), executor("readonly", "fixture_callback"):
        fixture()
        direct = sql("SELECT walt_login_message(true,false)")
        assert "Walt успешно подключён" in direct and "только для чтения" in direct
        assert "демо" not in direct.lower() and "эмулятор" not in direct.lower()
        path = consent(send(port, 85001, "/walt connect", topic=topic))
        assert request(8765, path.replace("state=", "state=x"))[0] == 400
        assert request(8765, path + "&iss=wrong")[0] == 400
        assert "Жду подтверждения" in send(port, 85002, "/walt account", topic=topic)
        assert sql("SELECT count(*)" + notice(85001)) == "0"
        before = fixture().get("exchanges", 0)
        with ThreadPoolExecutor(max_workers=4) as pool:
            results = list(pool.map(receipt, [path] * 5))
        assert len(set(results)) == 1
        check_receipt(results[0], delivered(85001))
        assert receipt(path) == results[0] and fixture()["exchanges"] == before + 1
        assert request(8765, results[0] + "invalid")[0] == 400
        assert "120.25 USDT" in send(port, 85003, "/walt account", topic=topic)
        assert "другой области" in send(port, 85004, "/walt account", topic=topic+1)
        assert "отключено локально" in send(port, 85005, "/walt disconnect", topic=topic)
        assert request(8765, results[0])[0] == 400
        assert request(8765, path)[0] == 400
        assert sql("SELECT walt_connection_current(u)" + notice(85001)) == "f"

        send(port, 85006, "/mcp", topic=topic)
        path = consent(press(port, 85006, 85007, "🔌 Подключить Wallet", topic=topic))
        assert request(8765, results[0])[0] == 400
        receipt(path)
        delivered(85007)
        assert sql("SELECT count(*)" + notice(85001)) == "1"

        fixture(wrong_scope=True)
        path = consent(send(port, 85008, "/walt connect", topic=topic))
        location = receipt(path)
        failure = delivered(85008, False)
        assert "права" in failure
        check_receipt(location, failure)
        assert sql("SELECT connected_space IS NULL FROM walt_executors") == "t"
        fixture()
        old = consent(send(port, 85009, "/walt connect", topic=topic))
        path = consent(send(port, 85010, "/walt connect", topic=topic))
        assert request(8765, old)[0] == 400
        state = dict(parse_qsl(urlsplit(path).query))["state"]
        assert request(8765, path + "&error=access_denied")[0] == 400
        denied = receipt("/callback?" + urlencode({"state": state, "error": "access_denied"}))
        failure = delivered(85010, False)
        assert "не выдал разрешение" in failure
        check_receipt(denied, failure)
        assert sql("SELECT count(*)" + notice(85009)) == "0"

        path = consent(send(port, 85011, "/walt connect", topic=topic))
        sql("UPDATE walt_settings SET login_until=now() WHERE login_job=(SELECT id FROM jobs WHERE update_id=85011)")
        location = receipt(path)
        wait_for("SELECT count(*) FROM walt_executors WHERE checked_at>(SELECT login_until FROM walt_settings "
                 "WHERE login_job=(SELECT id FROM jobs WHERE update_id=85011))+interval '1 second'", "1")
        assert sql("SELECT count(*)" + notice(85011)) == "0"
        assert "Не удалось подтвердить" in request(8765, location)[1].decode()
        assert "Нет активного" in send(port, 85012, "/walt account", topic=topic)

        path = consent(send(port, 85013, "/walt connect", topic=topic))
        send(port, 85014, "/forget", topic=topic)
        press(port, 85014, 85015, "Очистить память", topic=topic)
        wait_for("SELECT count(*) FROM walt_executors WHERE checked_at>(SELECT received_at FROM updates "
                 "WHERE update_id=85015)+interval '1 second'", "1")
        assert request(8765, path)[0] == 400
        assert sql("SELECT count(*)" + notice(85013)) == "0"

        plain = message(85016, text="Подключи Walt")
        del plain["message"]["message_thread_id"]
        assert post(port, plain) == 200
        path = consent(reply_for(85016)[1]["text"])
        receipt(path)
        delivered(85016, thread=None)
        assert sql("SELECT count(*) FROM outbox WHERE payload::text ~ 'fixture_(bearer|confirm|refresh)_'") == "0"
        print("walt: asynchronous OAuth from chat and integrations, one owner notice, scope, denial and expiry ok", flush=True)


def run(port):
    oauth_callback(port)

    def say(i, text):
        return send(port, 2200+i, "/walt "+text, topic=TOPIC)

    def decide(i, n, label="Подтвердить демо"):
        return press(port, 2200+i, 2200+n, label, topic=TOPIC)

    def trigger(wid):
        sql(f"UPDATE walt_watches SET next_at=now() WHERE id={wid}")
        wait_for(f"SELECT pending IS NOT NULL FROM walt_watches WHERE id={wid}", "t", 10)
        num = sql(f"SELECT update_id FROM jobs WHERE id=(SELECT pending FROM walt_watches WHERE id={wid})")
        return reply_for(num)[1]["text"]

    with worker(), worker("--fast"):
        before = fixture()["registrations"]
        assert post(port, message(2200, text="/walt connect", chat={"id": OWNER+1, "type":"private"})) == 200
        assert sql("SELECT count(*) FROM updates WHERE update_id=2200") == "0"
        with executor("off"):
            assert "TRADING_MODE=off" in say(1, "connect")
            assert fixture()["registrations"] == before
        with executor("paper"):
            assert "/paper account" in say(2, "connect")
            assert fixture()["registrations"] == before

        with executor("readonly"):
            fixture(bad_state=True)
            assert "отозван" in say(3, "connect")
            fixture(wrong_scope=True)
            assert "отозван" in say(4, "connect")
            fixture(short=True)
            intro = say(5, "connect")
            assert all(x in intro for x in ("Walt успешно подключён", "120.25 USDT", "perps.readonly", "100000", "99991", "99500.1", "ДЕМО"))
            assert "980001" not in intro and fixture()["refreshes"] >= 1
            assert "другой области" in send(port, 2281, "/walt account", topic=94)
            fixture(lost_session=True)
            assert "ETH-USDC" in say(6, "contracts")
            assert "2990" in say(7, "positions")
            assert "partially_filled" in say(8, "orders BTC-USDC")
            assert "-3.75" in say(9, "results")
            assert "perps.trade" in say(10, "connect trade")
            assert "perps.trade" in say(11, PREVIEW)
            assert "perps_prepare_order_place" not in fixture()["calls"]
            fixture(empty=True)
            assert "Доступно 0 USDT" in say(12, "account")
            fixture(main_only=True)
            assert "Нет свежих" in say(13, "account")
            fixture(stale=True)
            assert "Нет свежих" in say(14, "price BTC-USDC")
            fixture(missing="perps_latest_rate")
            assert "схема" in say(15, "price BTC-USDC")
            fixture()
            watch = identifier(say(16, "watch BTC-USDC above 102000 60"))
            fixture(price="102100")
            reached = trigger(watch)
            assert "достиг уровня 102000" in reached and "100000, сейчас 102100" in reached
            assert "Заявка не создавалась" in reached
            fixture()
            expired = identifier(say(17, "watch ETH-USDC below 2400 1"))
            sql(f"UPDATE walt_watches SET expires_at=now()-interval '1 second',next_at=now() WHERE id={expired}")
            wait_for(f"SELECT state FROM walt_watches WHERE id={expired}", "expired")
            assert "срок истёк" in say(18, "watches")
            fixture(region=True)
            assert "регионе" in say(19, "account")
            fixture()
            assert "Нет активного" in say(20, "account")
            say(21, "connect")
            fixture(revoked=True)
            assert "отозван" in say(22, "positions")
            fixture()
            say(23, "connect")
            assert "отключено локально" in say(24, "disconnect")
            assert fixture()["revocations"] > 0
            assert "Нет активного" in say(25, "account")
        print("walt: off, paper, OAuth PKCE, refresh, scope, guide, isolation, expiry, region and revocation ok", flush=True)

        with executor("auto"):
            assert "perps.readonly" in say(26, "connect")
            assert "нужны" in say(27, "connect trade")
            assert "Нужны" in say(28, "policy BTC-USDC 3 10")
            assert "v1" in say(29, POLICY)
            assert "демо" in say(30, "connect trade")
            assert "Сначала" in say(31, "mode auto")
            assert "требуется" in say(32, "mode confirm").lower()
            assert "недоступно" in say(33, "mode auto")
            assert "запрещён" in say(34, PREVIEW.replace("10 2", "10 6"))
            fixture(price="102000")
            assert "запрещён" in say(35, PREVIEW)
            fixture(busy=True)
            assert "запрещён" in say(36, PREVIEW)
            fixture(app=True)
            assert "waiting_approval" in say(57, PREVIEW)
            assert sql("SELECT state FROM walt_previews WHERE job_id=(SELECT id FROM jobs WHERE update_id=2257)") == "waiting_approval"
            fixture(expired=True)
            assert "истёк" in say(37, PREVIEW)
            fixture()
            view = say(38, PREVIEW)
            assert all(x in view for x in ("предпросмотр", "Цель 105000", "стоп 98000", "риск до стопа 0.4198 USDT", "комиссий 0.0198 ·", "UTC"))
            key, payload = reply_for(2238)
            token = payload["reply_markup"]["inline_keyboard"][0][0]["callback_data"]
            assert post(port, callback(2239, token, key, topic=TOPIC+1)) == 200
            assert sql("SELECT count(*) FROM updates WHERE update_id=2239") == "0"
            outcome = decide(38, 40)
            assert "исполнена" in outcome, outcome
            assert fixture(reset_orders=True)["executions"] == 1
            assert post(port, callback(2241, token, key, topic=TOPIC)) == 200
            assert sql("SELECT count(*) FROM updates WHERE update_id=2241") == "0"
            assert sql(f"SELECT state FROM walt_previews WHERE job_id={key}") == "submitted"
            rid = identifier(say(42, PREVIEW))
            sql(f"UPDATE walt_previews SET expires_at=now() WHERE job_id={rid}")
            assert "устарел" in decide(42, 43)
            say(44, PREVIEW)
            assert "v2" in say(45, POLICY)
            assert "устарел" in decide(44, 46)
            assert "подтверждение" in say(47, "mode confirm")
            say(48, PREVIEW)
            assert "отклонён" in decide(48, 49, "Отклонить")
            assert fixture()["executions"] == 1
            assert sql("SELECT count(*) FROM outbox WHERE payload::text ~ 'fixture_(bearer|confirm|refresh)_'") == "0"
            assert sql("SELECT count(*) FROM walt_previews WHERE projection::text LIKE '%confirmationToken%'") == "0"
            assert "Виртуальный режим" in say(58, "mode paper")
            assert "Нет активного" in say(59, "account")
            assert "отключено" in say(50, "mode off")
        with executor("readonly"):
            assert "Нет активного" in say(51, "account")
            say(52, "connect")
            say(53, "watch BTC-USDC above 105000 60")
            send(port, 2254, "/forget", topic=TOPIC)
            press(port, 2254, 2255, "Очистить память", topic=TOPIC)
            assert sql("SELECT count(*) FROM walt_watches") == "0"
            assert sql("SELECT count(*) FROM walt_previews") == "0"
            assert "Нет активного" in say(56, "account")
            assert sql("SELECT count(*) FROM walt_requests") == "0"
        print("walt: policy, stale prices, conflict, private one-shot preview, rejection, cleanup and confirmed execution ok", flush=True)
    recovery(port)
    execution(port)
    protection(port)
    delayed(port)


def recovery(port):
    def say(n, text):
        return send(port, 3100+n, "/walt "+text, topic=TOPIC)

    with worker(), worker("--fast"):
        with executor("confirm"):
            fixture()
            say(1, "connect")
            say(2, POLICY)
            say(3, "connect trade")
            say(4, "mode confirm")
            sid = identifier(say(5, "watch BTC-USDC above 102000 60"))
            pid = identifier(say(6, PREVIEW))
            assert sql(f"SELECT state FROM walt_previews WHERE job_id={pid}") == "waiting_approval"
            assert sql(f"SELECT walt_start({BOT},{OWNER})") == "f"

        with executor("confirm"):
            assert sql(f"SELECT state FROM walt_previews WHERE job_id={pid}") == "expired"
            assert sql(f"SELECT state FROM walt_watches WHERE id={sid}") == "cancelled"
            assert "Нет активного" in say(7, "account")
            assert "perps.trade" in say(8, PREVIEW)
            assert "perps.readonly" in say(9, "connect")
            assert "демо" in say(10, "connect trade")
            say(11, "mode confirm")
            limits = [
                "BTC-USDC 2 0.1 40 200 2 20 30 50",  # risk at stop
                "BTC-USDC 2 10 4 200 2 20 30 50",    # loss today including the new risk
                "BTC-USDC 2 10 40 49 2 20 30 50",    # current + proposed exposure
                "BTC-USDC 2 10 40 200 1 20 30 50",   # number of open positions
                "BTC-USDC 2 10 40 200 2 111 30 50",  # free balance
                "ETH-USDC 2 10 40 200 2 20 30 50",   # allowed instrument
            ]
            for n, policy in enumerate(limits):
                i = 12+n*3
                say(i, "policy "+policy)
                say(i+1, "mode confirm")
                assert "запрещён" in say(i+2, PREVIEW)
            assert fixture()["executions"] == 1
            print("walt: single executor, invalidation on restart and independent risk limits ok", flush=True)


def execution(port):
    def say(n, text=PREVIEW):
        return send(port, 3200+n, "/walt "+text, topic=TOPIC)

    def choose(n, label="Подтвердить демо"):
        return press(port, 3200+n, 3201+n, label, topic=TOPIC)

    def raw(n, target):
        key, payload = reply_for(3200+n)
        return callback(3200+target, payload["reply_markup"]["inline_keyboard"][0][0]["callback_data"],
                        key, topic=TOPIC)

    def connect(n):
        assert "perps.readonly" in say(n, "connect")
        say(n+1, POLICY)
        assert "демо" in say(n+2, "connect trade")
        assert "подтверждение" in say(n+3, "mode confirm")

    with worker(), worker("--fast"):
        count = fixture(reset_orders=True)["executions"]
        with executor("auto") as process:
            connect(1)
            assert "недоступно" in say(5, "mode auto")
            fixture(app=True)
            assert "waiting_approval" in say(6)
            assert "waiting_approval" in choose(6, "Проверить в Walt")
            fixture(app_status="declined")
            assert "отклонено" in choose(7, "Проверить в Walt")
            fixture(app=True)
            say(9)
            fixture(app_status="confirmed")
            assert "Подтверди эту версию" in choose(9, "Проверить в Walt")
            assert fixture()["executions"] == count
            assert "отклонён" in choose(10, "Отклонить")
            fixture(app=True, missing="perps_get_trading_intent")
            say(12)
            assert "схема" in choose(12, "Проверить в Walt")
            fixture(mismatch=True)
            assert "не подтвердил" in say(14)
            fixture()
            say(15)
            fixture(price="100100")
            revised = choose(15)
            assert "устарел" in revised and "входа 100100" in revised
            assert fixture()["executions"] == count
            assert "отклонён" in choose(16, "Отклонить")

            say(18)
            fixture(price="102000")
            assert "запрещён" in choose(18)
            fixture()
            say(20)
            fixture(missing="perps_execute_operation")
            assert "схема" in choose(20)
            fixture()
            say(22)
            fixture(busy=True)
            assert "запрещён" in choose(22)
            fixture()
            say(24)
            sql("UPDATE walt_settings SET policy=policy-'reserve' WHERE trading")
            assert "запрещён" in choose(24)
            say(26, POLICY)
            say(27, "mode confirm")
            say(28)
            fixture(revoked=True)
            assert "отозван" in choose(28)
            assert fixture()["executions"] == count
            print("walt: in-app status, no implicit approval, changed price, scope, missing limit and tool ok", flush=True)

            connect(30)
            say(59)
            wrong = message(3275, text="/walt halt", message_thread_id=TOPIC,
                            chat={"id": OWNER+1, "type": "private"})
            assert post(port, wrong) == 200
            assert sql("SELECT count(*) FROM walt_halts") == "0"
            stop = message(3261, text="/walt halt", message_thread_id=TOPIC+1)
            assert post(port, stop) == 200
            stop_id, notice = reply_for(3261)
            assert "во всех темах" in notice["text"]
            assert "устарел" in choose(59)
            assert "запрещены" in say(62, "mode confirm")
            assert "номер" in say(63, "resume 0")
            assert f"resume {stop_id}" in send(port, 3264, "/status", topic=TOPIC)
            assert "снят" in say(65, f"resume {stop_id}")
            assert "perps.trade" in say(66)
            assert post(port, stop) == 200
            assert "подтверждение" in say(67, "mode confirm")
            assert fixture()["executions"] == count
            pid = identifier(say(34))
            sql(f"UPDATE walt_previews SET expires_at=now()-interval '1 second' WHERE job_id={pid}")
            renewed = choose(34)
            assert "устарел" in renewed and identifier(renewed) != pid
            assert fixture(outcome="failed")["executions"] == count
            assert "отказ" in choose(35)
            count += 1
            assert fixture()["executions"] == count

            say(37)
            fixture(outcome="partially_filled", delay_reply=True)
            partial = choose(37)
            assert all(x in partial for x in ("частично исполнена", "0.0001", "100000", "0.005", "-0.001"))
            count += 1
            assert fixture()["executions"] == count
            assert "частично исполнена" in say(39, "journal")
            assert "запрещён" in say(40)
            assert "остаются" in say(68, "halt")
            assert "0.0001" in say(69, "positions")
            halt_id, _ = reply_for(3268)
            assert "снят" in say(70, f"resume {halt_id}")
            assert "подтверждение" in say(71, "mode confirm")
            fixture(reset_orders=True)
            say(41)
            fixture(outcome="pending")
            assert "заявка принята" in choose(41)
            count += 1
            fixture(settle=True)
            wait_for("SELECT i.state||'/'||g.state FROM walt_intents i "
                     "JOIN walt_protection g ON g.entry_id=i.job_id JOIN jobs j ON j.id=i.job_id "
                     "WHERE j.update_id=3242", "filled/active", 12)
            assert "исполнена" in say(43, "journal")
            assert fixture(reset_orders=True)["executions"] == count

            say(44)
            fixture(hide_position=True, lost_reply=True)
            assert "неизвестен" in choose(44)
            assert "запрещён" in say(46)
            fixture(hide_order=True)
            assert "неизвестен" in say(47, "reconcile")
            fixture()
            assert "исполнена" in say(48, "reconcile")
            count += 1
            assert fixture(reset_orders=True)["executions"] == count
            print("walt: renewed preview, refused, partial, accepted, missing order or position and lost response ok", flush=True)

            # Hold the executor before claim so cancellation cannot race the fixture.
            say(76)
            process.send_signal(signal.SIGSTOP)
            try:
                assert post(port, raw(76, 77)) == 200
                wait_for("SELECT reason FROM jobs WHERE update_id=3277", "walt_review")
                assert post(port, message(3278, text="/cancel", message_thread_id=TOPIC)) == 200
                wait_for("SELECT state FROM jobs WHERE update_id=3277", "cancelled")
            finally:
                process.send_signal(signal.SIGCONT)
            assert sql("SELECT count(*) FROM walt_requests WHERE job_id="
                       "(SELECT id FROM jobs WHERE update_id=3277)") == "0"
            assert fixture()["executions"] == count

            # Two proposals for one contract. Only the current menu can authorize.
            with ThreadPoolExecutor(max_workers=2) as pool:
                previews = list(pool.map(say, [49, 50]))
            current = int(sql("SELECT job_id FROM walt_previews WHERE state='waiting_approval'"))
            selected = 49 if identifier(previews[0]) == current else 50
            assert post(port, raw(99-selected, 51)) == 200
            assert sql("SELECT count(*) FROM updates WHERE update_id=3251") == "0"
            event = raw(selected, 52)
            other = raw(selected, 53)
            other["callback_query"]["from"] = {"id": OWNER+1, "is_bot": False, "first_name": "Guest"}
            assert post(port, other) == 200
            assert sql("SELECT count(*) FROM updates WHERE update_id=3253") == "0"
            fixture(delay_reply=True)
            assert post(port, event) == 200
            for _ in range(100):
                with urlopen("http://emulator:8090/walt/test", timeout=4) as response:
                    if json.load(response)["orders"] == 1:
                        break
                time.sleep(0.05)
            else:
                raise AssertionError("emulator did not receive the operation")
            assert sql(f"SELECT state FROM walt_intents WHERE preview_id={current}") == "unknown"
            process.kill()
            assert process.wait(timeout=5) == -9

        with executor("readonly"):
            count += 1
            assert fixture()["executions"] == count
            assert post(port, event) == 200
            sql("UPDATE jobs SET lease_until=now()-interval '2 seconds' WHERE update_id=3252 AND state='running'")
            wait_for("SELECT state FROM jobs WHERE update_id=3252", "succeeded", 15)
            assert "неизвестен" in reply_for(3252)[1]["text"]
            assert "perps.readonly" in say(54, "connect")
            wait_for(f"SELECT state FROM walt_intents WHERE preview_id={current}", "filled", 12)
            assert "исполнена" in say(55, "journal")
            assert "Нет заявок" in say(56, "reconcile")
            assert fixture(reset_orders=True)["executions"] == count
            say(79, "positions")
            assert sql("SELECT count(*) FROM external_operations WHERE operation='fixture.walt.execute' "
                       "AND state IN ('unknown','accepted')") == "0"
            for table in ("updates", "outbox", "walt_previews", "buttons", "walt_intents", "external_operations"):
                assert sql(f"SELECT count(*) FROM {table} t WHERE to_jsonb(t)::text LIKE '%fixture_confirm_%'") == "0"
            send(port, 3257, "/forget", topic=TOPIC)
            press(port, 3257, 3258, "Очистить память", topic=TOPIC)
            assert sql("SELECT count(*) FROM walt_intents") == "0"
            print("walt: cancelled before claim, concurrent proposals, crash after send, replay, read-only recovery, single execution ok", flush=True)


def protection(port):
    def say(n, text):
        return send(port, 3400+n, "/walt "+text, topic=TOPIC)

    def choose(n, label="Подтвердить демо"):
        return press(port, 3400+n, 3401+n, label, topic=TOPIC)

    alerts = ("SELECT count(*) FROM outbox o JOIN jobs j ON j.id=o.job_id "
              "WHERE j.reason='walt_risk' AND o.kind='local.sendMessage' AND o.payload->>'text' LIKE '%защита BTC%'")
    state = "SELECT state FROM walt_protection ORDER BY entry_id DESC LIMIT 1"
    protect = "protect BTC-USDC 104000 98500"
    with worker(), worker("--fast"):
        count = fixture(reset_orders=True)["executions"]
        with executor("confirm"):
            say(1, "connect")
            say(2, POLICY)
            say(3, "connect trade")
            say(4, "mode confirm")
            assert "запрещено" in say(5, protect)
            assert "предпросмотр" in say(6, PREVIEW)
            fixture(outcome="partially_filled")
            assert "частично исполнена" in choose(6)
            count += 1
            assert sql(state) == "active"
            view = say(8, "positions")
            assert all(x in view for x in ("TP 105000", "SL 98000", "0.0001", "до ", " UTC"))
            assert sql(alerts) == "0"

            # E10: no owner request or model generation is needed to spot the loss.
            fixture(missing_leg="stop_loss")
            wait_for(alerts, "1", 10)
            assert sql(state) == "unsafe"
            notice = json.loads(sql("SELECT payload FROM outbox o JOIN jobs j ON j.id=o.job_id "
                                    "WHERE j.reason='walt_risk' AND o.kind='local.sendMessage' "
                                    "AND o.payload->>'text' LIKE '%защита BTC%'"))
            assert notice["chat_id"] == OWNER and notice["message_thread_id"] == TOPIC
            assert all(s in notice["text"] for s in ("SL — отсутствует", "запрещены", "/walt protect BTC-USDC"))
            assert "Проверь защиту" in say(9, PREVIEW)
            assert "SL отсутствует" in say(10, "positions")
            assert sql(alerts) == "1"
            fixture(missing_leg="stop_loss", missing="perps_prepare_auto_close_set")
            assert "схема" in say(11, protect)
            fixture(missing_leg="stop_loss")
            assert "запрещено" in say(12, "protect BTC-USDC 101000 105000")
            assert "запрещено" in say(13, "protect BTC-USDC 104000 98500.01")
            preview = say(14, protect)
            assert all(x in preview for x in ("изменение защиты", "0.0001", "104000", "98500"))
            assert "отклонён" in choose(14, "Отклонить")
            assert fixture(missing_leg="stop_loss")["executions"] == count
            say(16, protect)
            fixture(missing_leg="stop_loss", lost_reply=True)
            result = choose(16)
            assert "защита подтверждена" in result, result
            count += 1
            assert sql(state) == "active"
            stats = fixture()
            assert stats["executions"] == count and stats["orders"] == 1
            assert "perps_prepare_auto_close_set" in stats["calls"]
            assert "SL 98500" in say(18, "positions")
            assert "защита подтверждена" in say(19, "journal")
            for n, (flag, leg, expected) in enumerate((
                    ("cancelled_leg", "take_profit", "отменён"),
                    ("expired_leg", "stop_loss", "срок истёк"),
                    ("undersized_leg", "stop_loss", "объём не совпадает"),
                    ("changed_leg", "take_profit", "уровень изменён"))):
                fixture(**{flag: leg})
                say(20+n, "positions")
                assert expected in sql("SELECT problem FROM walt_protection WHERE state='unsafe'")
            assert sql(alerts) == "2"
            fixture()
            say(24, "positions")
            assert sql(state) == "active"
            fixture(missing_protection=True)
            say(25, "positions")
            assert sql(state) == "unsafe"

        with executor("readonly"):
            say(26, "connect")
            assert "perps.trade" in say(27, protect)
            assert sql(alerts) == "3"
            assert fixture(reset_orders=True)["executions"] == count
            say(28, "positions")
            assert sql(state) == "closed"
            send(port, 3429, "/forget", topic=TOPIC)
            press(port, 3429, 3430, "Очистить память", topic=TOPIC)
            assert sql("SELECT count(*) FROM walt_protection") == "0"
            print("walt: E10 protection, scoped urgent notice, expiry, cancellation, volume, repair and read-only restart ok",
                  flush=True)


def delayed(port):
    topic = 938

    def say(n, text):
        return send(port, 93800+n, "/walt "+text, topic=topic)

    def erase(n):
        assert "контроль защиты" in send(port, 93800+n, "/forget", topic=topic)
        press(port, 93800+n, 93801+n, "Очистить память", topic=topic)

    state = ("SELECT i.state||'/'||COALESCE(g.state,'-') FROM walt_intents i "
             "LEFT JOIN walt_protection g ON g.entry_id=i.job_id JOIN jobs j ON i.job_id=j.id "
             "WHERE j.update_id=93806")
    notices = ("SELECT count(*) FROM outbox o JOIN jobs j ON o.job_id=j.id JOIN updates u USING(bot_id,update_id) "
               "WHERE u.topic_id=938 AND j.reason='walt_risk' AND o.kind='local.sendMessage' ")
    with worker(), worker("--fast"):
        before = fixture(reset_orders=True)["executions"]
        with executor("confirm"):
            say(1, "connect")
            say(2, POLICY)
            say(3, "connect trade")
            say(4, "mode confirm")
            say(5, PREVIEW)
            fixture(outcome="pending")
            assert "заявка принята" in press(port, 93805, 93806, "Подтвердить демо", topic=topic)
            assert sql(state) == "accepted/-"
            assert "/walt disconnect confirm" in say(18, "mode readonly")
            assert "Текущее подключение сохранено" in say(19, "connect")
            erase(7)
            assert sql(state) == "accepted/-"
            # Commit another generation change during an executor heartbeat.
            # A stale snapshot used to disconnect the running monitor here.
            sql(f"""DO $$
                DECLARE
                    scope bigint;
                    monitor_pid integer;
                    deadline timestamptz := clock_timestamp()+interval '5 seconds';
                BEGIN
                    SELECT connected_space,pid INTO STRICT scope,monitor_pid FROM walt_executors
                        WHERE bot_id={BOT} AND owner_id={OWNER} AND connected_space IS NOT NULL;
                    UPDATE memory_spaces SET generation=generation+1 WHERE id=scope;
                    PERFORM 1 FROM walt_executors WHERE pid=monitor_pid FOR UPDATE;
                    WHILE NOT pg_backend_pid()=ANY(pg_blocking_pids(monitor_pid)) LOOP
                        IF clock_timestamp()>deadline THEN
                            RAISE EXCEPTION 'monitor did not enter the heartbeat';
                        END IF;
                        PERFORM pg_sleep(0.02);
                    END LOOP;
                END $$""")
            fixture(settle="partial", missing_leg="stop_loss")
            wait_for(state, "partially_filled/unsafe", 12)
            wait_for(notices+"AND o.payload->>'text' LIKE '%SL — отсутствует%'", "1")
            assert sql(f"SELECT walt_blocked({BOT},{OWNER})") == "t"
            say(16, "account")
            assert "Нужны лимиты" in say(17, "mode confirm")
            assert "остановит контроль" in say(9, "disconnect")
            erase(10)
            assert sql(state) == "partially_filled/unsafe"

        with executor("readonly"):
            wait_for(notices+"AND o.payload->>'text' LIKE '%сверка приостановлена%'", "1")
            assert sql(f"SELECT walt_blocked({BOT},{OWNER})") == "t"
            fixture(settle=True)
            assert "perps.readonly" in say(12, "connect")
            wait_for(state, "filled/active", 12)
            assert sql(f"SELECT walt_blocked({BOT},{OWNER})") == "f"
            assert fixture(reset_orders=True)["executions"] == before+1
            say(13, "positions")
            assert sql(state) == "filled/closed"
            erase(14)
            assert sql(state) == ""
    print("walt: delayed partial fill, missing SL after chat reset, restart, final fill and one execution ok", flush=True)
