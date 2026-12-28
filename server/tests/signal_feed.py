"""Telegram signal navigation with synthetic prices and a read-only Walt executor."""
from integration import callback, message, post, reply_for, sql, wait_for, worker
from office_tests import media
from planning import identifier, scheduled, send, tick
from walt import executor, fixture

TOPIC = 231


def run(port):
    def say(n, text, topic=TOPIC):
        return send(port, 88000+n, text, topic=topic)

    def card(n, text):
        update = message(88000+n, text=text, message_thread_id=TOPIC)
        assert post(port, update) == post(port, update) == 200
        return media(88000+n)

    def tap(n, item, button, topic=TOPIC):
        source, payload = item
        key = payload["reply_markup"]["inline_keyboard"][button][0]["callback_data"]
        event = callback(88000+n, key, source, topic=topic)
        assert post(port, event) == post(port, event) == 200

    def labels(item):
        return [row[0]["text"] for row in item[1]["reply_markup"]["inline_keyboard"]]

    def scan(task):
        assert tick(sql(f"SELECT next_at FROM schedules WHERE id={task}")) >= 1
        update = scheduled(task)
        wait_for(f"SELECT state FROM jobs WHERE update_id={update}", "succeeded", 20)
        return update

    with worker(), worker("--fast"):
        say(1, "Мой часовой пояс Москва")
        say(2, "/quiet off")
        assert "нечего" in say(3, "Обнови график")
        down = card(4, "Дай сигнал")
        assert labels(down) == ["↘️ Шорт ETH", "⚡ Следующий сигнал", "🔄 Обновить график"], labels(down)
        assert "за сутки" in down[1]["caption"] and "Синтетические" in down[1]["caption"]
        tap(5, down, 2, TOPIC+1)
        assert sql("SELECT count(*) FROM updates WHERE update_id=88005") == "0"
        tap(6, down, 2)
        refreshed = media(88006)
        assert labels(refreshed) == labels(down) and refreshed[0] != down[0]
        assert sql(f"SELECT source_job=job_id FROM market_runs WHERE job_id={refreshed[0]}") == "t"
        tap(7, refreshed, 0)
        text = reply_for(88007)[1]["text"]
        assert "Шорт ETH" in text and "подключи Walt" in text and "не создана" in text, text
        assert sql("SELECT count(*) FROM walt_requests WHERE job_id IN "
                   "(SELECT id FROM jobs WHERE update_id=88007)") == "0"

        with executor("readonly"):
            initial = fixture()["executions"]
            assert "успешно подключён" in say(8, "Подключи Wallet")
            wait_for("SELECT connected_space IS NOT NULL FROM walt_executors", "t")
            active = card(9, "Покажи сигнал дня по ETH")
            tap(10, active, 0)
            rate = reply_for(88010)[1]["text"]
            assert "ETH-USDC" in rate and "3000 USDC" in rate and "Заявка не создана" in rate, rate
            assert "120.25 USDT" not in rate and fixture()["executions"] == initial
            assert "отключено" in say(11, "/walt disconnect")

        task = identifier(say(12, "Следи за UP каждый час"))
        up = card(13, "Следующий сигнал")
        assert labels(up)[0] == "↗️ Лонг UP", labels(up)
        tap(14, up, 1)
        second = media(88014)
        assert labels(second) == labels(down)
        sql(f"UPDATE market_runs SET valid_until=now() WHERE job_id={second[0]}")
        tap(15, second, 0)
        assert "устарел" in reply_for(88015)[1]["text"]

        assert "Только сильные" in say(16, "Только сильные сигналы")
        assert "четыре часа" in say(17, "Присылай сигналы реже")
        assert "активных наблюдений нет" in say(18, "Мои сигналы", TOPIC+1).lower()
        media(scan(task))
        other = identifier(say(19, "Следи за DOWN каждые 15 минут"))
        silent = scan(other)
        assert sql(f"SELECT reason FROM jobs WHERE update_id={silent}") == "scan_silent"
        assert "Все сигналы" in say(20, "Присылай все сигналы")
        assert "наблюдений — 2" in say(21, "Отключи сигналы")
        assert sql(f"SELECT count(*) FROM schedules WHERE id IN ({task},{other}) AND enabled") == "0"
        assert sql("SELECT count(*) FROM model_usage m JOIN jobs j ON m.job_id=j.id "
                   "WHERE j.update_id BETWEEN 88001 AND 88021") == "0"
    print("signal feed: compact cards, fresh refresh, scoped next, filters, mute, Walt quote only and expiry ok", flush=True)
