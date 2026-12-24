"""Market adapter, OHLC normalization and chart via the Telegram simulator."""
import io
import json
from pathlib import Path
from PIL import Image

from integration import callback, message, post, sql, worker
from lessons import content
from office_tests import media
from planning import press, send

TOPIC = 79


def run(port, directory=None):
    def send_chart(n, command):
        event = message(1800+n, text=command, message_thread_id=TOPIC)
        assert post(port, event) == post(port, event) == 200
        return media(1800+n)

    def choose(n, item, label):
        rows = item[1]["reply_markup"]["inline_keyboard"]
        token = next(b[0]["callback_data"] for b in rows if b[0]["text"] == label)
        assert post(port, callback(1800+n, token, item[0], topic=TOPIC)) == 200
        return media(1800+n)

    def snapshot(n):
        return json.loads(sql("SELECT to_jsonb(m) FROM market_snapshots m JOIN jobs j ON m.job_id=j.id "
                              f"WHERE j.update_id={1800+n}"))

    with worker(), worker("--fast"):
        first = send_chart(0, "/market BTCUSDT 1h")
        assert "ДЕМО" in first[1]["caption"] and "шаг 0.01 USDT" in first[1]["caption"]
        assert Image.open(io.BytesIO(content(first))).size == (1200, 736)
        data = snapshot(0)
        assert data["reason"] == "ready" and data["incomplete"] == 1
        assert data["instrument"]["scale"] == 8 and data["instrument"]["step_units"] == 1000000
        assert data["metrics"]["funding"] is None and data["metrics"]["open_interest"] is None
        assert data["metrics"]["liquidity"]["spread_ticks"] == 3
        assert len(data["candles"]) == 100 and data["closed_ms"] < data["observed_ms"]
        assert data["candles"][0][5] == 0 and data["metrics"]["volume"]
        assert data["parameters"]["version"] == 1 and data["parameters"]["warmup"] == 40
        repeated = choose(1, first, "🔄 Обновить график")
        assert snapshot(1)["input_version"] == data["input_version"] and content(first) == content(repeated)
        fast = choose(2, repeated, "15 минут")
        assert snapshot(2)["parameters"]["width_ms"] == 900000
        assert snapshot(2)["input_version"] != data["input_version"]
        choose(3, fast, "4 часа")
        assert snapshot(3)["parameters"]["width_ms"] == 14400000
        assert "ETHUSDT" in send_chart(4, "/market ETHUSDT")[1]["caption"]
        assert "нет данных" in send_chart(5, "/market MISSUSDT")[1]["caption"]
        missing = snapshot(5)
        assert not missing["metrics"]["volume"] and missing["metrics"]["liquidity"] is None
        assert all(row[5] is None for row in missing["candles"])
        send_chart(6, "/market DUPUSDT")
        sorted_bars = snapshot(6)
        assert sorted_bars["duplicates"] == 1 and len(sorted_bars["candles"]) == 100
        assert sorted_bars["candles"] == sorted(sorted_bars["candles"])
        for n, (symbol, delta) in enumerate([("FLAT", "0.00%"), ("UP", "+"), ("DOWN", "−")], 7):
            assert delta in send_chart(n, f"/market {symbol}USDT")[1]["caption"]
        for n, (symbol, code) in enumerate([("SHORT", "warmup"), ("GAP", "gap"), ("STALE", "stale"),
                                             ("HALT", "session_closed")], 10):
            assert "остановлен" in send(port, 1800+n, f"/market {symbol}USDT", topic=TOPIC)
            assert snapshot(n)["reason"] == code
        for n, symbol in enumerate(["CONFLICT", "BAD", "OFFLINE"], 14):
            assert "недоступен" in send(port, 1800+n, f"/market {symbol}USDT", topic=TOPIC)
        for n, args in enumerate(["ETHUSDT 3d", "BTCUSDT?a=9", "ETHUSDT 1h extra"], 17):
            assert "Пример" in send(port, 1800+n, "/market "+args, topic=TOPIC)
        assert "Подходящих условий нет" in send(port, 1820, "Проверить рынок", topic=TOPIC)
        assert sql("SELECT count(*) FROM market_snapshots m JOIN jobs j ON j.id=m.job_id "
                   "WHERE j.update_id BETWEEN 1814 AND 1819") == "0"
        assert sql("SELECT count(*) FROM model_usage m JOIN jobs j ON j.id=m.job_id "
                   "WHERE j.update_id BETWEEN 1800 AND 1820") == "0"
        if directory:
            (Path(directory)/"market.png").write_bytes(content(first))
        send(port, 1821, "/forget", topic=TOPIC)
        press(port, 1821, 1822, "Очистить память", topic=TOPIC)
        assert sql(f"SELECT count(*) FROM market_snapshots WHERE job_id={first[0]}") == "0"
        print("market: closed candles, frames, order, duplicates, gaps, session, stale, unavailable and erasure ok", flush=True)
