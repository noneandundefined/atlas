"""Execution assumptions, evidence history and paper events via the private webhook."""
from decimal import Decimal
import json
from unittest.mock import patch

from channel import state
from integration import ENV, callback, message, post, reply_for, sql, wait_for, worker
from office_tests import media
from planning import identifier, press, scheduled, send, tick

TOPIC = 82


def assistant_market(port):
    def say(number, text):
        return send(port, number, text, topic=84)

    assistant = dict(ATLAS_TEST_ASSISTANT="1", TELEGRAM_TRANSPORT="local")
    with patch.dict(ENV, **assistant, ATLAS_MARKET_TRANSPORT="fixture", ENABLE_MARKET_DEMO="false"), worker():
        say(2055, "/timezone UTC")
        assert "Назови инструмент" in say(2040, "/backtest ETHUSDT 1h")

    with patch.dict(ENV, **assistant, ATLAS_MARKET_TRANSPORT="fixture", ENABLE_MARKET_DEMO="true"), worker(), worker("--fast"):
        assert "Назови инструмент" in say(2041, "/signal demo")
        assert post(port, message(2042, text="/signal ETHUSDT 1h", message_thread_id=84)) == 200
        card = media(2042)[1]
        assert "ДЕМО" in card["caption"] and "Подготовить заявку" not in str(card)
        assert "серия убытков" in say(2043, "/backtest LOSSUSDT 1h")
        watch = identifier(say(2044, "/watch UPUSDT 1h"))
        assert "Внесено 1000" in say(2045, "/paper fund 1000")
        paper = identifier(say(2046, "/paper start ETHUSDT 1h 100"))

    with patch.dict(ENV, **assistant, ATLAS_MARKET_TRANSPORT="wallet"), worker():
        assert "Назови инструмент" in say(2047, "/paper start ETHUSDT 1h 100")
        assert "остановлено" in say(2048, f"/paper stop {paper}")
        assert "отключено" in say(2049, f"/unwatch {watch}")

    # Check direct routing without requesting a single remote quote.
    with patch.dict(ENV, **assistant, ATLAS_MARKET_TRANSPORT="direct", ENABLE_MARKET_DEMO="false"), worker(), worker("--fast"):
        assert "Binance Spot" in say(2050, "/status")
        assert "Пример" in say(2051, "/market ETHUSDT 3d")
        assert "Назови инструмент" in say(2052, "/signal demo")
        say(2053, "/forget")
        press(port, 2053, 2054, "Очистить память", topic=84)
    print("simulation: private assistant, explicit spot, virtual paper and watch, stop after opt-out ok", flush=True)


def run(port):
    def say(n, text):
        return send(port, 2000+n, text, topic=TOPIC)

    def publish(n):
        assert post(port, message(2000+n, text="/post stats LOSSUSDT 1h", message_thread_id=TOPIC)) == 200
        return media(2000+n)

    def approve(n, item):
        key, payload = item
        token = next(b[0]["callback_data"] for b in payload["reply_markup"]["inline_keyboard"]
                     if b[0]["text"] == "Одобрить")
        assert post(port, callback(2000+n, token, key, topic=TOPIC)) == 200
        return reply_for(2000+n)[1]["text"]

    def advance(sid):
        due = sql(f"SELECT next_at FROM schedules WHERE id={sid}")
        assert tick(due) >= 1
        number = scheduled(sid)
        wait_for(f"SELECT state FROM jobs WHERE update_id={number}", "succeeded", 20)
        return number

    with worker(), worker("--fast"):
        say(0, "/timezone UTC")
        say(1, "/quiet off")
        assert "Задержка" in say(2, "/backtest ETHUSDT 1h 6 hold")
        result = say(3, "/backtest LOSSUSDT 1h")
        assert all(t in result for t in ("серия убытков", "Повтори проверку", "Удержание", "Просадка"))
        versions = say(4, "/results LOSSUSDT 1h")
        assert "Итог после затрат -" in versions and "Версия 1" in versions
        rid = identifier(versions)
        assert "по времени" in say(5, f"/trades {rid}")
        assert "недоступна" in send(port, 2081, f"/trades {rid}", topic=83)
        row = json.loads(sql(f"SELECT execution FROM market_runs WHERE job_id={rid}"))
        closed = [item["execution"] for item in row["log"] if (item["execution"] or {}).get("closed")]
        assert len(row["log"]) == 60 and len(closed) == row["closed"] > 3
        assert all(f["net_ticks"] == -246 and f["gross_parts"] == 0 and f["cost_parts"] == 2460000
                   and f["opened"] < f["closed"] and not f["remaining"] for f in closed)
        assert row["net_ticks"] == -246*len(closed) == -row["metrics"]["drawdown"]
        assert row["metrics"]["loss_streak"] == len(closed)
        say(6, "/backtest LOSSUSDT 1h")
        assert "Версия 1" in say(7, "/results LOSSUSDT 1h")
        before = len(state(admin=True, offline=False, conflict=False, changed=False, lost=False))
        say(8, "/channel approval")
        old = publish(9)
        assert "убыточных" in old[1]["caption"] and "Итог после затрат -" in old[1]["caption"]
        # Change the evidence after preview without advancing the current menu.
        sql(f"UPDATE market_runs SET execution=jsonb_set(execution,'{{net_ticks}}','123'::jsonb) WHERE job_id={rid}")
        assert "устарело" in approve(10, old)
        assert len(state()) == before
        sql(f"UPDATE market_runs SET execution=jsonb_set(execution,'{{net_ticks}}','{row['net_ticks']}'::jsonb) WHERE job_id={rid}")
        assert "Без позиции" in say(11, "/backtest LOSSUSDT 1h 2 cash")
        changed = say(12, "/results LOSSUSDT 1h")
        assert "Версия 2" in changed and "v1 ·" in changed and "ранее -" in changed
        assert "вручную" in say(13, "/capital 7321").lower()
        say(14, "/journal PRIVATE_ONLY")
        new = publish(15)
        assert "доставка" in approve(16, new)
        messages = state()
        assert len(messages) == before + 1 and "Версия 2" in messages[-1]["caption"]
        assert all(x not in str(messages[-1]) for x in ("7321 USDT", "PRIVATE_ONLY", "reply_markup", "/backtest"))
        assert "проверенный" in say(17, "/post stats LOSSUSDT 1h 1")
        assert "Нет проверенной" in send(port, 2082, "/results LOSSUSDT 1h", topic=83)

        assert "виртуальные средства" in say(18, "/paper start ETHUSDT 1h 100")
        assert "Внесено 1000" in say(19, "/paper fund 1000")
        assert "не запущен" in say(20, "/paper start MISSUSDT 1h 100")
        sid = identifier(say(21, "/paper start ETHUSDT 1h 100"))
        assert "дубликаты" in say(22, "/paper start ETHUSDT 1h 100")
        assert "виртуальный шорт" in reply_for(advance(sid))[1]["text"]
        assert "шорт" in say(23, "/paper account")
        assert "/paper stop" in say(24, f"/unschedule {sid}")
    # Reconnect both workers. The persisted position must still close once.
    with worker(), worker("--fast"):
        loss = reply_for(advance(sid))[1]["text"]
        assert "стоп" in loss and "Убыток" in loss
        assert "закрытие" in say(25, "/paper events")
        assert "остановлено" in say(26, f"/paper stop {sid}")
        rows = sql(f"SELECT quantity,price,fees,available,coalesce(net,0) FROM paper_events WHERE schedule_id={sid} "
                   "ORDER BY job_id").splitlines()
        assert len(rows) == 2
        qty, entry, cost, available, _ = map(Decimal, rows[0].split("|"))
        out, end, fee, cash, net = map(Decimal, rows[1].split("|"))
        assert out == qty and available == 1000-entry*qty-cost
        assert net == (entry-end)*qty-cost-fee < 0 and cash == 1000+net
        assert "7321" in say(27, "/portfolio")
        assert "не открыт" in send(port, 2083, "/paper account", topic=83)
        sid = identifier(say(28, "/paper start UPUSDT 1h 900"))
        say(32, f"/running {sid}")
        assert "пауза владельца" in press(port, 2032, 2033, "Пауза", topic=TOPIC)
        assert "Возобновлено" in press(port, 2033, 2034, "Возобновить", topic=TOPIC)
        assert "виртуальный лонг" in reply_for(advance(sid))[1]["text"]
        say(35, f"/running {sid}")
        assert "/paper stop" in press(port, 2035, 2036, "Пауза", topic=TOPIC)
        # One top-of-book offer of 0.74, then bids limited to 0.52. Quiet
        # hours mute the first partial exit but must never delay settlement.
        assert sql(f"SELECT quantity=0.74 FROM paper_streams WHERE schedule_id={sid}") == "t"
        quiet = sql("SELECT to_char((now() AT TIME ZONE 'UTC')-interval '1 hour','HH24:MI')||' '||"
                    "to_char((now() AT TIME ZONE 'UTC')+interval '1 hour','HH24:MI')")
        say(37, "/quiet "+quiet)
        assert "Новые входы отключены" in say(29, f"/paper stop {sid}")
        partial = advance(sid)
        assert sql(f"SELECT reason FROM jobs WHERE update_id={partial}") == "paper_silent"
        assert sql(f"SELECT quantity=0.22 FROM paper_streams WHERE schedule_id={sid}") == "t"
        assert "частичный выход" in say(38, "/paper events")
        say(39, "/quiet off")
        assert "остановка владельцем" in reply_for(advance(sid))[1]["text"]
        assert sql(f"SELECT enabled FROM schedules WHERE id={sid}") == "f"
        assert sql("SELECT count(*) FROM external_operations e JOIN jobs j ON j.id=e.job_id JOIN updates u "
                   "USING(bot_id,update_id) WHERE u.event->>'kind'='paper' AND e.operation NOT LIKE 'local.%'") == "0"
        scope = sql(f"SELECT space_id FROM schedules WHERE id={sid}")
        assert sql(f"SELECT available=deposits+realized FROM paper_wallets WHERE space_id={scope}") == "t"
        say(30, "/forget")
        press(port, 2030, 2031, "Очистить память", topic=TOPIC)
        for table in ("paper_wallets", "paper_streams", "strategy_reports", "market_runs"):
            assert sql(f"SELECT count(*) FROM {table} WHERE space_id={scope}") == "0"
        print("simulation: all trades, losses, revisions, rejection, approved post, paper, restart and isolation ok", flush=True)
    assistant_market(port)
