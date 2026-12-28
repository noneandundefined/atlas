"""Private diagnostics must survive losing either worker, including delivery."""
import os
import subprocess

from integration import BIN, ENV, OWNER, message, post, reply_for, sql, wait_for, worker
from office_tests import media
from planning import send


def connected(service, online=True):
    wait_for("SELECT count(*) FROM worker_heartbeats h JOIN pg_stat_activity a "
             f"ON h.pid=a.pid AND h.started_at=a.backend_start WHERE service='{service}'",
             "1" if online else "0")


def report(port, number):
    event = message(number, text="/status")
    assert post(port, event) == post(port, event) == 200
    key, payload = reply_for(number)
    wait_for(f"SELECT state FROM external_operations WHERE job_id={key} AND operation='local.sendMessage'",
             "simulated", 12)
    text = payload["text"]
    assert payload["chat_id"] == OWNER and payload["message_thread_id"] == 5
    assert "Проверка" in text and "UTC" in text and "demo-openai" not in text
    assert "Котировки — демо" in text and "Защита TP/SL" in text
    assert sql(f"SELECT count(*) FROM outbox WHERE job_id={key} AND kind='local.sendMessage'") == "1"
    return text


def before_setup(port):
    for n, chat in enumerate([{"type": "group", "id": OWNER}, {"type": "private", "id": OWNER+1}]):
        assert post(port, message(2100+n, text="/status", chat=chat)) == 200
    assert post(port, message(2102, text="/status", **{"from": {"id": OWNER+1}})) == 200
    assert sql("SELECT count(*) FROM updates WHERE update_id BETWEEN 2100 AND 2102") == "0"
    with worker("--fast"):
        text = report(port, 2103)
        assert "Модель — нет данных" in text and "Планировщик — нет данных" in text
        assert sql("SELECT count(*) FROM model_usage") == "0"
    # The next test continues the same wizard with its original button.


def run(port):
    with subprocess.Popen([os.path.join(BIN, "scheduler")], env=ENV) as scheduler:
        try:
            connected("scheduler")
            with worker("--fast"):
                connected("fast")
                with worker():
                    connected("worker")
                    text = report(port, 2104)
                    assert all(label+" — работает" in text for label in ("Основной", "Быстрый", "Планировщик"))
                    assert "Модель — успешно" in text and "Доставка — успешно" in text
                    assert "остановлен" in send(port, 2111, "/market STALEUSDT")
                    assert "Рынок — нет свежих данных" in report(port, 2112)
                    assert "недоступен" in send(port, 2105, "/market OFFLINEUSDT")
                connected("worker", False)
                assert post(port, message(2106, text="/market BTCUSDT")) == 200
                failed = report(port, 2107)
                assert "Основной — остановлен" in failed and "В очереди 1 · выполняются 0" in failed
                assert "Рынок — сбой" in failed and "OFFLINEUSDT" not in failed
                sql("UPDATE connection_health SET checked_at=now()-interval '6 minutes' WHERE service='market'")
                assert "Рынок — нет свежих данных · был сбой" in report(port, 2108)
                with worker():
                    connected("worker")
                    media(2106)
                    restored = report(port, 2109)
                    assert "Основной — работает" in restored and "Рынок — успешно" in restored
                    assert "В очереди 0" in restored
        finally:
            scheduler.terminate()
            assert scheduler.wait(timeout=6) == 0

    with worker():
        connected("fast", False)
        connected("scheduler", False)
        alone = report(port, 2110)
        assert "Быстрый — остановлен" in alone and "Планировщик — остановлен" in alone
        assert sql("SELECT count(*) FROM model_usage m JOIN jobs j ON m.job_id=j.id "
                   "WHERE j.update_id BETWEEN 2100 AND 2110") == "0"
        print("status: private only, queue, lost worker, recovery, stale sample and fallback delivery ok", flush=True)
