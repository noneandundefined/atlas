"""Private signal, replay, scanner and manual portfolio end-to-end."""
from pathlib import Path

from integration import CHAT, callback, check_home, message, post, reply_for, sql, wait_for, worker
from lessons import content
from office_tests import media
from planning import identifier, press, scheduled, send, tick

TOPIC = 80


def run(port, directory=None):
    def say(n, text):
        return send(port, 1900+n, text, topic=TOPIC)

    def signal(n, symbol):
        number = 1900+n
        text = "Дай сигнал по эфиру" if n == 10 else "/signal "+symbol+" 1h"
        event = message(number, text=text, message_thread_id=TOPIC)
        assert post(port, event) == post(port, event) == 200
        wait_for(f"SELECT state FROM jobs WHERE update_id={number}", "succeeded", 15)
        assert sql(f"SELECT count(*) FROM jobs WHERE update_id={number}") == "1"
        return media(number)

    def tap(n, item, label):
        job, payload = item
        key = next(row[0]["callback_data"] for row in payload["reply_markup"]["inline_keyboard"]
                   if row[0]["text"] == label)
        assert post(port, callback(1900+n, key, job, topic=TOPIC)) == 200
        return reply_for(1900+n)[1]["text"]

    def scan(task):
        due = sql(f"SELECT next_at FROM schedules WHERE id={task}")
        assert tick(due) >= 1
        number = scheduled(task)
        wait_for(f"SELECT state FROM jobs WHERE update_id={number}", "succeeded", 20)
        return number

    with worker(), worker("--fast"):
        say(0, "/timezone UTC")
        say(1, "/quiet off")
        say(55, "/start")
        check_home(reply_for(1955)[1])
        assert "Подходящих условий нет" in say(56, "Проверить рынок")
        flat = say(2, "Покажи сигнал по FLATUSDT")
        assert "Подходящих условий нет" in flat and "1h" not in flat
        for n, pair in enumerate(["HALT", "STALE", "SHORT", "GAP", "MISS"], 3):
            assert "Недостаточно данных" in say(n, "/signal "+pair+"USDT")
        assert "недоступен" in say(8, "/signal BADUSDT")
        assert "Примеры" in say(9, "/signal HACK/ABC 5m")
        assert post(port, message(1970, text="/signal SLOWUSDT", message_thread_id=TOPIC)) == 200
        wait_for("SELECT count(*) FROM jobs WHERE update_id=1970 AND draft_id IS NOT NULL", "1")
        draft = int(sql("SELECT draft_id FROM jobs WHERE update_id=1970"))
        assert post(port, {"update_id": 1971, "stopped_message_generation":
                           {"chat": CHAT, "message_thread_id": TOPIC, "draft_id": draft}}) == 200
        wait_for("SELECT state FROM jobs WHERE update_id=1970", "cancelled")
        down = signal(10, "ETHUSDT")
        assert sql("SELECT count(*) FROM outbox o JOIN jobs j ON j.id=o.job_id WHERE "
                   "j.update_id=1970 AND o.kind IN ('local.sendPhoto','local.sendMessage')") == "0"
        assert sql(f"SELECT count(DISTINCT payload->>'draft_id') FROM outbox WHERE job_id={down[0]} "
                   "AND kind LIKE '%Draft'") == "1"
        assert all(s in down[1]["caption"] for s in ("ШОРТ", "ДЕМО", "Цель TP", "стоп SL", "обнови сигнал"))
        assert not any(term in down[1]["caption"] for term in ("1h", "горизонт", "15 минут", "Срок входа"))
        assert "Подготовить заявку" not in str(down[1])
        if directory:
            (Path(directory)/"signal-eth.png").write_bytes(content(down))
        assert "Стандартное пояснение" in tap(11, down, "💡 Объяснить")
        assert "Историческая проверка" in press(port, 1911, 1912, "📊 Проверить на истории", topic=TOPIC)
        assert sql(f"SELECT count(*) FROM market_runs WHERE mode='backtest' AND source_job={down[0]} "
                   "AND jsonb_array_length(execution->'log')=60") == "1"
        paper = say(13, "/paper ETHUSDT")
        assert "виртуальное наблюдение" in paper and "Виртуальный вход" in paper
        report = say(14, "/backtest UPUSDT")
        assert "проверка — 260 свечей" in report and "Отдельная проверка — 130 свечей" in report
        assert sql("SELECT jsonb_array_length(snapshot->'candles'),jsonb_array_length(execution->'log') "
                   "FROM market_runs r JOIN jobs j ON j.id=r.job_id WHERE j.update_id=1914") == "300|260"
        assert sql("SELECT count(*) FROM market_runs r JOIN jobs j ON j.id=r.job_id "
                   "WHERE r.mode='paper' AND j.update_id=1913") == "1"
        assert sql("SELECT count(*) FROM spot_accounts") == "0"
        assert "виртуальный вход" in say(50, "/history paper")
        assert "итог в тиках" in say(51, "/history backtest")
        assert "Нет записей" in say(52, "/history real")
        assert post(port, message(1972, text="/report day", message_thread_id=TOPIC)) == 200
        snapshot = media(1972)
        assert "бэктестов" in snapshot[1]["caption"], snapshot[1]
        assert sql("SELECT count(*) FROM report_snapshots s, jsonb_array_elements_text(s.data->'details') line "
                   f"WHERE job_id={snapshot[0]} AND line LIKE 'Бэктест %демо%UPUSDT%тиков%'") == "1"
        assert "пропущен" in say(53, "/paper FLATUSDT")
        assert sql("SELECT bool_and(period_end_ms>period_start_ms AND decision->>'strategy'='trend' "
                   "AND decision->>'version'='1' AND execution_policy IS NOT NULL AND execution IS NOT NULL) "
                   "FROM market_runs WHERE mode IN ('paper','backtest')") == "t"
        assert sql("SELECT bool_and((execution->>'net_ticks')::bigint=COALESCE((SELECT "
                   "sum((step#>>'{execution,net_ticks}')::bigint) FROM jsonb_array_elements(execution->'log') step),0)) "
                   "FROM market_runs WHERE mode='backtest'") == "t"

        expired = signal(15, "UPUSDT")
        sql(f"UPDATE market_runs SET valid_until=now()-interval '1 second' WHERE job_id={expired[0]}")
        assert "устарела" in tap(16, expired, "🔔 Следить")
        assert "пуст" in say(17, "/watch")
        up = signal(18, "UPUSDT")
        if directory:
            (Path(directory)/"signal-up.png").write_bytes(content(up))
        assert "ЛОНГ" in up[1]["caption"]
        task = identifier(tap(19, up, "🔔 Следить"))
        assert "Уже есть" in say(20, "/watch UPUSDT 1h")
        assert "Binance Spot" in say(21, "/running")
        assert "пауза владельца" in press(port, 1921, 1957, "Пауза", topic=TOPIC)
        assert "Возобновлено" in press(port, 1957, 1958, "Возобновить", topic=TOPIC)
        first = media(scan(task))
        assert sql(f"SELECT a.decision=b.decision AND a.snapshot=b.snapshot FROM market_runs a,market_runs b "
                   f"WHERE a.job_id={up[0]} AND b.job_id={first[0]}") == "t"
        repeated = scan(task)
        assert sql("SELECT count(*) FROM outbox o JOIN jobs j ON j.id=o.job_id "
                   f"WHERE j.update_id={repeated} AND o.kind LIKE 'local.send%'") == "0"
        assert "отключено" in say(22, f"/unwatch {task}")
        assert "пуст" in say(23, "/watch")
        assert "положительным" in say(24, "/watch ETHUSDT 15m выше 0.001")
        condition = identifier(say(25, "/watch BTCUSDT 15m выше 95000"))
        assert "обновлены" in say(26, "/quiet 22:00 08:00")
        sql(f"UPDATE schedules SET next_at='2043-03-10 23:00+00' WHERE id={condition}")
        tick("2043-03-10 23:01+00")
        assert sql(f"SELECT count(*) FROM schedule_runs WHERE schedule_id={condition}") == "0"
        assert sql(f"SELECT resume_at='2043-03-11 08:00+00' FROM schedules WHERE id={condition}") == "t"
        say(27, "/quiet off")
        assert tick("2043-03-11 08:01+00") >= 1
        event = reply_for(scheduled(condition))[1]["text"]
        assert "Подходящих условий нет" in event and "Порог выше 95000" in event and "95608.46 USDT" in event
        assert "отключено" in say(28, f"/unwatch {condition}")
        under = identifier(say(59, "/watch ETHUSDT 4h ниже 3000"))
        not_hit = scan(under)
        assert sql(f"SELECT reason FROM jobs WHERE update_id={not_hit}") == "scan_silent"
        assert "отключено" in say(60, f"/unwatch {under}")

        outage = identifier(say(61, "/watch OUTAGEUSDT 1h выше 1"))
        failed = scan(outage)
        alert = reply_for(failed)[1]["text"]
        assert "OUTAGEUSDT" in alert and "недоступен" in alert and "Порог" not in alert
        silent = scan(outage)
        assert sql(f"SELECT reason FROM jobs WHERE update_id={silent}") == "scan_silent"
        assert sql("SELECT count(*) FROM jobs j WHERE "
                   f"j.update_id IN ({failed},{silent}) AND (EXISTS (SELECT FROM market_runs WHERE job_id=j.id) "
                   "OR EXISTS (SELECT FROM walt_intents WHERE job_id=j.id))") == "0"
        assert "отключено" in say(62, f"/unwatch {outage}")
        print("A09: watch outage, one notice, no synthetic substitution or order", flush=True)

        assert "Укажи свободный капитал" in say(30, "/size BTCUSDT 95000 94000 1")
        assert "свободные средства" in say(31, "/capital 1000")
        assert "шаг" in say(32, "/size BTCUSDT 95000.005 94000 1")
        assert "Количество 0.00815 BTC" in say(33, "/size BTCUSDT 95000 94000 1")
        assert "ниже минимума" in say(34, "/size BTCUSDT 95000 94000 0.00001")
        assert "Нет актуальных" in say(35, "/size MISSUSDT 100 90 1")
        assert "Только покупка" in say(36, "/size ETHUSDT 100 110 1")
        assert "Расчёт недоступен" in send(port, 1980, "/size BTCUSDT 95000 94000 1", topic=81)
        assert "Количество" in tap(38, signal(37, "UPUSDT"), "Рассчитать размер · 1%")
        assert "Проверь" in say(39, "/position BTCUSDT 1 90000 0")
        pos = identifier(say(40, "/position BTCUSDT 0.001 90000 0.10"))
        assert "909.9 USDT" in say(41, "/portfolio")
        assert f"#{pos}" in say(42, "/positions")
        assert "итог -1.2 USDT" in say(43, f"/close {pos} 89000 0.10")
        assert "Проверь номер" in say(44, f"/close {pos} 89000 0.10")
        assert "998.8 USDT" in say(45, "/portfolio")
        history = say(54, "/history real")
        assert "итог -1.2 USDT" in history and "виртуальный" not in history
        assert "записано" in say(46, "/journal Решение пропустить")
        assert "Решение пропустить" in say(47, "/history")
        assert "Решение пропустить" not in send(port, 1981, "/history", topic=81)
        assert sql("SELECT count(*) FROM model_usage m JOIN jobs j ON m.job_id=j.id "
                   "WHERE j.update_id BETWEEN 1900 AND 1981") == "0"
        space = sql(f"SELECT space_id FROM market_runs WHERE job_id={up[0]}")
        say(48, "/forget")
        press(port, 1948, 1949, "Очистить память", topic=TOPIC)
        for table in ("market_runs", "spot_journal", "spot_positions", "spot_accounts", "market_snapshots"):
            assert sql(f"SELECT count(*) FROM {table} WHERE space_id={space}") == "0"
        print("signals: E08, long, short, model, expired card, replay, paper, alert, quiet, costs, privacy ok", flush=True)
