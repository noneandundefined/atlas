"""Owner-only recurring jobs, manual delivery and rescheduling in local time."""
from integration import callback, post, reply_for, sql, worker
from planning import identifier, press, scheduled, send

TOPIC = 75


def run(port):
    def say(n, value):
        return send(port, 1600+n, value, topic=TOPIC)

    def choose(n, label):
        return press(port, 1599+n, 1600+n, label, topic=TOPIC)

    with worker(), worker("--fast"):
        assert "Заданий нет" in say(0, "Что сейчас работает?")
        daily = identifier(say(1, "/daily 19:25 пробное"))
        overview = say(2, "Что сейчас работает?")
        assert all(word in overview for word in ("19:25", "Источник", "Модель чата", "без модели", "запусков ещё нет"))
        assert "недоступно" in send(port, 1650, f"/retime {daily} 10:00", topic=76)
        previous, payload = reply_for(1602)
        token = payload["reply_markup"]["inline_keyboard"][0][0]["callback_data"]
        assert post(port, callback(1651, token, previous, topic=76)) == 200
        assert sql("SELECT count(*) FROM updates WHERE update_id=1651") == "0"
        assert "в очередь" in choose(3, "Выполнить сейчас")
        assert "пробное" in reply_for(scheduled(daily))[1]["text"]
        assert post(port, callback(1652, token, previous, topic=TOPIC)) == 200
        assert sql(f"SELECT count(*) FROM schedule_runs WHERE schedule_id={daily}") == "1"
        assert "вручную · выполнено" in choose(4, "История")
        assert f"/retime {daily}" in choose(5, "Изменить")
        assert "Отправь команду" in say(6, f"/retime {daily} 25:00")
        assert "Новое время" in say(7, f"/retime {daily} 08:05")
        assert "пауза владельца" in choose(8, "Пауза")
        assert sql(f"SELECT NOT enabled AND owner_paused FROM schedules WHERE id={daily}") == "t"
        assert "не назначен" in say(9, "/running")
        assert "08:05" in choose(10, "Возобновить")
        assert sql(f"SELECT enabled AND NOT owner_paused AND next_at>now() FROM schedules WHERE id={daily}") == "t"
        market = identifier(say(11, "/onmarket close Сверка"))
        assert "источник рынка не подключён" in say(12, "/running")
        assert "по событию" in choose(13, f"Управление #{market}")
        assert "Событие изменено" in say(14, f"/retime {market} open")
        say(15, "/automate summary 09:00 echo hello")
        task = identifier(choose(16, "Подключить"))
        assert "echo.repeat" in say(17, f"/running {task}")
        assert "в очередь" in choose(18, "Выполнить сейчас")
        assert "hello" in reply_for(scheduled(task))[1]["text"]
        assert "отключено" in say(19, f"/unschedule {task}")
        assert "расписание отключено" in say(20, f"/running {task}")
        say(21, "/channel auto")
        say(22, "/channel time 08:00")
        edition = int(sql(f"SELECT id FROM schedules WHERE topic_id={TOPIC} AND purpose='edition' AND enabled"))
        assert "нет разрешённых источников" in say(23, f"/running {edition}")
        assert "ручной черновик" in choose(24, "Выполнить сейчас")
        number = scheduled(edition)
        assert "пропущен" in reply_for(number)[1]["text"]
        assert sql(f"SELECT event->>'text' FROM updates WHERE update_id={number}") == "/post new"
        assert sql("SELECT count(*) FROM model_usage m JOIN jobs j ON m.job_id=j.id "
                   "WHERE j.update_id BETWEEN 1600 AND 1652") == "0"
        for i, key in enumerate([daily, market, edition]):
            say(25+i, f"/unschedule {key}")
        print("running: scope, replay, history, manual job, pause, resume, retime and draft-only edition ok", flush=True)
