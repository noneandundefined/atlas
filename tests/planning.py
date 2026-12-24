"""Owner-only scheduling and initiative scenarios. All source data is synthetic."""
import re
from concurrent.futures import ThreadPoolExecutor

from integration import BOT, OWNER, callback, message, post, reply_for, sql, wait_for, worker


def send(port, number, text, topic=51):
    assert post(port, message(number, text=text, message_thread_id=topic)) == 200
    return reply_for(number)[1]["text"]


def press(port, source, number, label, topic=51):
    message_id, reply = reply_for(source)
    rows = reply["reply_markup"]["inline_keyboard"]
    token = next(row[0]["callback_data"] for row in rows if row[0]["text"] == label)
    assert post(port, callback(number, token, message_id, topic=topic)) == 200
    return reply_for(number)[1]["text"]


def identifier(response):
    match = re.search(r"#([0-9]+)", response)
    assert match
    return int(match[1])


def tick(instant):
    return int(sql(f"SELECT schedule_tick({BOT},{OWNER},'{instant}',100)"))


def scheduled(task):
    return int(sql("SELECT j.update_id FROM schedule_runs r JOIN jobs j ON j.id=r.job_id "
                   f"WHERE r.schedule_id={task} ORDER BY r.job_id DESC LIMIT 1"))


def notifications(port):
    with worker():
        assert "лимит" not in send(port, 800, "/alerts")
        assert "интервал" in send(port, 801, "/quiet 08:00 08:00")
        assert "обновлены" in send(port, 804, "/quiet 22:00 08:00")
        assert "обновлены" in send(port, 805, "/urgent risk on")
        tasks = [identifier(send(port, 810+i, "/remind 2099-04-04 23:30 "+name))
                 for i, name in enumerate(("ordinary", "high", "risk", "failure"))]
        for i, level in enumerate(("high", "risk", "failure"), 1):
            assert "обновлена" in send(port, 815+i, f"/priority {tasks[i]} {level}")
        assert "Проверь" in send(port, 819, f"/snooze {tasks[0]} 10", topic=50)
        sql("INSERT INTO schedules(bot_id,owner_id,topic_id,kind,zone,message,next_at) "
            f"SELECT {BOT},{OWNER},51,'once','UTC','extra '||n,'2099-04-04 23:30+00' "
            "FROM generate_series(1,14) n")
        assert tick("2099-04-04 23:30+00") == 1
        assert "Риск" in reply_for(scheduled(tasks[2]))[1]["text"]
        assert tick("2099-04-05 07:59+00") == 0
        with ThreadPoolExecutor(max_workers=2) as pool:
            assert sum(pool.map(tick, ["2099-04-05 08:00+00"]*2)) == 17
        assert "Сбой" in reply_for(scheduled(tasks[3]))[1]["text"]
        assert tick("2099-04-05 21:00+00") == 0
        assert tick("2099-04-06 08:00+00") == 0
        assert "Важное" in reply_for(scheduled(tasks[1]))[1]["text"]
        assert tick("2099-04-07 08:00+00") == 0
        assert "ordinary" in reply_for(scheduled(tasks[0]))[1]["text"]
        assert "обновлены" in send(port, 820, "/quiet off")
        task = identifier(send(port, 822, "/remind 2099-04-08 10:00 wait"))
        assert "отложен" in send(port, 823, f"/snooze {task} 30")
        assert tick("2099-04-08 10:00+00") == 0
        assert tick("2099-04-08 10:30+00") == 1
        assert "wait" in reply_for(scheduled(task))[1]["text"]
        assert "отложен" in send(port, 824, f"/snooze {task} 15")
        assert tick("2099-04-08 10:45+00") == 1
        assert "wait" in reply_for(scheduled(task))[1]["text"]
        print("notifications: quiet hours, 17 simultaneous deliveries, priority, urgent risk, snooze, concurrent reset ok", flush=True)


def review_stop(port):
    topic = 191
    dispatch = f"SELECT dispatch_initiative(m,now(),100) FROM memory_spaces m WHERE topic_id={topic}"
    latest = f"SELECT min(update_id) FROM updates WHERE topic_id={topic} AND event->>'initiative_event'='review'"
    with worker():
        assert "обновлена" in send(port, 930, "Моя цель — Протестировать урок", topic)
        assert "без расписания" in send(port, 931, "Анализируй проект", topic)
        assert sql(dispatch) == "t"
        assert "Протестировать урок" in reply_for(int(sql(latest)))[1]["text"]
        assert "Запомнил ответ" in send(port, 932, "Мой ответ — На примере комиссии", topic)

    # Hold a claimed job without an active worker. The stop message must take
    # effect at the webhook, before its own queued acknowledgement is processed.
    assert sql(dispatch) == "t"
    job = sql(f"SELECT id FROM jobs WHERE update_id=({latest})")
    assert sql(f"SELECT job_id FROM claim_job({BOT},{OWNER},false,30,2)") == job
    args = f"{BOT},{OWNER},{job},1"
    assert sql(f"SELECT jsonb_typeof(project_review_input({args})->'facts')") == "array"
    assert sql(f"SELECT project_review_input({BOT},{OWNER+1},{job},1)") == "{}"
    stop = message(933, text="Не пиши первым", message_thread_id=topic)
    assert post(port, stop) == post(port, stop) == 200
    assert sql(f"SELECT project_review_input({args})") == "{}"
    assert sql("SELECT finish_dialog("+args+",'{\"review\":{\"kind\":\"stale\"}}',200)") == "t"
    assert sql(f"SELECT reason FROM jobs WHERE id={job}") == "review_superseded"
    assert sql(f"SELECT count(*) FROM model_usage WHERE job_id={job}") == "0"
    assert sql(dispatch) == "f"
    with worker():
        assert "Больше не буду" in reply_for(933)[1]["text"]
    print("review: private model question, immediate revoke, duplicate stop and stale result ok", flush=True)


def ideas(port):
    with worker(), worker("--fast"):
        assert "выключен" in send(port, 830, "/feedback ignored")
        assert "обновлена" in send(port, 831, "Моя цель — Подготовить обзор")
        goal = identifier(send(port, 832, "/goalremind 08:00"))
        assert "в очередь" in send(port, 833, f"/run {goal}")
        assert "Цель — Подготовить обзор" in reply_for(scheduled(goal))[1]["text"]
        assert "отключено" in send(port, 834, f"/unschedule {goal}")
        assert "Основание" in send(port, 835, "Какие есть идеи для проекта?")
        assert "Отклонено" in press(port, 835, 836, "Отклонить")
    with worker(), worker("--fast"):
        assert "предложений нет" in send(port, 837, "/digest")
        assert "обновлена" in send(port, 838, "/goal Другой обзор")
        assert "Другой обзор" in send(port, 839, "/digest")
        assert "Отложено" in press(port, 839, 840, "Отложить")
        assert "предложений нет" in send(port, 841, "/digest")
        sql("UPDATE ideas SET available_at=now() WHERE state='later'")
        assert "Другой обзор" in send(port, 842, "/digest")
        assert "Добавлено" in press(port, 842, 843, "В план")
        assert "Другой обзор" in send(port, 844, "/plan")
        assert "пуст" in send(port, 845, "/plan", topic=50)
        assert "включён" in send(port, 846, "/insights on")
        assert "учтён" in send(port, 847, "/experiment Проверка варианта")
        assert "Эксперимент" in send(port, 848, "/digest")
        assert "изменить" in press(port, 848, 849, "Обсудить")
        assert "учтён" in send(port, 850, "/feedback Желательно короче")
        digest = identifier(send(port, 851, "Присылай мне идеи для проекта каждое утро в 9"))
        assert "в очередь" in send(port, 852, f"/run {digest}")
        job = scheduled(digest)
        assert "Желательно короче" in reply_for(job)[1]["text"]
        assert "Отклонено" in press(port, job, 853, "Отклонить")
        send(port, 854, "/feedback Желательно  короче")
        assert "предложений нет" in send(port, 855, "/digest")
        sql(f"UPDATE schedules SET next_at='2099-04-10 09:00+00' WHERE id={digest}")
        assert tick("2099-04-10 09:00+00") == 1
        assert "предложений нет" in reply_for(scheduled(digest))[1]["text"]
        assert "отключено" in send(port, 856, f"/unschedule {digest}")
        assert "ok" in send(port, 857, "/echo ok")
        send(port, 858, "Привет")
        send(port, 859, "/ask unavailable")
        stats = send(port, 860, "/stats")
        assert "модели — 2" in stats and "инструментов — 1" in stats
        assert "выключен" in send(port, 861, "/insights off")
        assert sql("SELECT count(*) FROM ideas WHERE kind IN ('feedback','experiment')") == "0"
        assert sql("SELECT count(*) FROM updates WHERE update_id IN (830,850,854) AND event ? 'text'") == "0"
        assert sql("SELECT count(*) FROM insight_settings") == "0"
        print("ideas: goals, decisions, restart, permission, counters, scheduled digest and erasure ok", flush=True)


def automations(port):
    with worker(), worker("--fast"):
        assert "/automate" in send(port, 870, "Добавь новую автоматизацию")
        assert "спецификация" in send(port, 871, "/automate probe 09:00 missing sample")
        assert "missing" in send(port, 872, "/plan")
        assert "спецификация" in send(port, 873, "/automate probe 09:00 remote sample")
        assert "/automate" in send(port, 874, "/automate bad 29:40 echo sample")
        draft = send(port, 875, "/automate am 09:00 lesson first")
        assert all(word in draft for word in ("Пробный запуск", "text.read", "09:00", "first", "Стоимость"))
        assert sql("SELECT count(*) FROM schedules WHERE purpose='automation'") == "0"
        assert "подключён" in press(port, 875, 876, "Отмена")
        send(port, 877, "/automate am 09:00 lesson first")
        task = identifier(press(port, 877, 878, "Подключить"))
        assert "в очередь" in send(port, 879, f"/run {task}")
        assert reply_for(scheduled(task))[1]["text"] == "first"
    with worker(), worker("--fast"):
        assert "lesson.preview" in send(port, 880, "/automations")
        assert "нет" in send(port, 881, "/automations", 50)
        send(port, 882, "/automate am 11:00 echo second")
        assert identifier(press(port, 882, 883, "Подключить")) == task
        sql(f"UPDATE schedules SET next_at='2099-05-01 11:00+00' WHERE id={task}")
        assert tick("2099-05-01 11:00+00") == 1
        assert reply_for(scheduled(task))[1]["text"] == "second"
        assert "Восстановлено" in send(port, 884, "/rollback am")
        assert "в очередь" in send(port, 885, f"/run {task}")
        assert reply_for(scheduled(task))[1]["text"] == "first"
        assert "отключил" in send(port, 886, "/rollback am")
        assert "нет" in send(port, 887, "/automations")
        assert sql("SELECT count(*) FROM automation_versions WHERE approved_at IS NOT NULL") == "2"
        send(port, 888, "/automate am 09:00 echo clear")
        enabled = identifier(press(port, 888, 889, "Подключить"))
        send(port, 890, "/forget")
        assert "очищена" in press(port, 890, 891, "Очистить память")
        assert sql(f"SELECT enabled FROM schedules WHERE id={enabled}") == "f"
        assert sql("SELECT count(*) FROM automation_versions") == "0"
        assert sql("SELECT count(*) FROM ideas") == "0"
        print("automations: missing tool spec, dry run, consent, execution, version switch and rollback ok", flush=True)


def connections(port):
    import json
    import shutil
    from pathlib import Path
    from tempfile import TemporaryDirectory
    from unittest.mock import patch
    from integration import ENV

    with worker():
        assert "remote · включено" in send(port, 900, "/mcp")
        tools = send(port, 901, "/mcp list remote")
        assert "remote.repeat" in tools and "hidden" not in tools
        assert "отключено" in send(port, 902, "/mcp off remote")
    with worker():
        assert "отключено" in send(port, 903, "/mcp list remote")
        assert "отключена" in send(port, 904, "/remote blocked")
        assert "такого" in send(port, 905, "/mcp on unknown")
        assert "включено" in send(port, 906, "/mcp on remote")
        assert send(port, 907, "/remote enabled") == "enabled"

    with TemporaryDirectory() as root:
        policy = json.loads(Path(ENV["ATLAS_MODULE_POLICY"]).read_text())
        config = Path(root) / "policy.json"
        modules = Path(root) / "modules"
        shutil.copytree(ENV["ATLAS_MODULE_ROOT"], modules)
        shutil.copytree(modules / "remote", modules / "second")
        manifest = modules / "second/manifest.json"
        manifest.write_text(manifest.read_text().replace("remote.repeat", "second.repeat")
                            .replace('"id": "remote"', '"id": "second"')
                            .replace('"name": "remote"', '"name": "second"'))
        policy["grants"]["second"] = ["mcp.repeat"]
        policy["mcp_servers"]["second"] = dict(policy["mcp_servers"]["remote"],
                                                endpoint="http://emulator:8090/mcp/second")
        config.write_text(json.dumps(policy))
        with patch.dict(ENV, ATLAS_MODULE_POLICY=str(config), ATLAS_MODULE_ROOT=str(modules)), worker():
            assert "отключено" in send(port, 913, "/mcp off second")
            assert "отключено" in send(port, 914, "/mcp list second")
            assert "remote.repeat" in send(port, 915, "/mcp list remote")
            assert "включено" in send(port, 916, "/mcp on second")
            assert send(port, 917, "/second separate") == "separate"
            assert "включён" in send(port, 918, "/insights on")
        for i, endpoint in enumerate(("legacy", "changed", "loop")):
            policy["mcp_servers"]["remote"]["endpoint"] = "http://emulator:8090/mcp/"+endpoint
            config.write_text(json.dumps(policy))
            with patch.dict(ENV, ATLAS_MODULE_POLICY=str(config)), worker():
                assert "Нет проверенных" in send(port, 910+i, "/mcp list remote")
                if endpoint == "changed":
                    assert "недоступен" in send(port, 919, "/remote ignored")
                    assert "ошибки — 1" in send(port, 920, "/stats")
                    assert "выключен" in send(port, 921, "/insights off")
    print("connections: pagination, permissions, off, restart, on, mismatched schema and version ok", flush=True)
