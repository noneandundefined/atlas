"""Synthetic boards, scheduled snapshots and exports via real Telegram updates."""
import io
import json
import subprocess
from urllib.request import urlopen
from zipfile import ZipFile

from integration import callback, message, post, sql, wait_for, worker
from planning import identifier, scheduled, send, tick


def control(**fields):
    with urlopen("http://emulator:8090/office/test", json.dumps(fields).encode(), timeout=3) as r:
        return json.load(r)


def media(number, kind="Photo"):
    wait_for("SELECT e.state FROM external_operations e JOIN jobs j ON e.job_id=j.id "
             f"WHERE update_id={number} AND e.operation='local.send{kind}'", "simulated", 20)
    return json.loads(sql("SELECT jsonb_build_array(j.id,o.payload) FROM outbox o JOIN jobs j ON j.id=o.job_id "
                          f"WHERE update_id={number} AND o.kind='local.send{kind}'"))


def submit(port, number, command):
    assert post(port, message(number, text=command, message_thread_id=51)) == 200
    return media(number)


def export(port, source, number, fmt):
    original, payload = source
    token = next(r[0]["callback_data"] for r in payload["reply_markup"]["inline_keyboard"] if r[0]["text"] == fmt)
    assert post(port, callback(number, token, original, topic=51)) == 200
    job, sent = media(number, "Document")
    assert sent["caption"] == payload["caption"]
    data = bytes.fromhex(sql(f"SELECT encode(content,'hex') FROM materials WHERE job_id={job}"))
    if fmt == "PDF":
        content = subprocess.check_output(["pdftotext", "-", "-"], input=data).decode()
    else:
        with ZipFile(io.BytesIO(data)) as book:
            content = book.read("xl/sharedStrings.xml").decode()
    period = sent["caption"].splitlines()[1]
    assert "Демо" in content and sent["caption"].startswith("Демо · ")
    assert period in content and "Готово 1" in content and "1.234567 USD" in content
    return job, sent


def run(port):
    command = "/task release | lost-response | Проверить | Тесты | high | 2030-01-03"
    with worker():
        assert "github" in send(port, 1000, "/services")
        assert "название" in send(port, 1001, command.replace("01-03", "02-31"))
        assert "неизвестен" in send(port, 1002, command)
        assert control()["issues"] == 1
        assert sql("SELECT state FROM external_operations WHERE operation='github.create'") == "unknown"
        assert "0 из 0" in send(port, 1050, "/sync")
        assert control()["projects"] == 0
    with worker(), worker("--fast"):
        assert "github.com/atlas/demo/issues/1" in send(port, 1003, command)
        assert "Уже зарегистрировано" in send(port, 1004, command)
        assert sql("SELECT state FROM external_operations WHERE operation='github.create'") == "simulated"
        assert "уже занят" in send(port, 1005, command.replace("high", "low"))
        assert "Запланировано" in send(port, 1006, "/move release planned")
        assert "Проверь" in send(port, 1007, "/move release doing", topic=52)
        assert "В работе" in send(port, 1008, "/move release doing")
        assert "notion" in send(port, 1009, "/board notion")
        assert "notion.so/" in send(port, 1010, command.replace("release", "draft"))
        assert "В работе" in send(port, 1011, "/move draft doing")
        assert "trello" in send(port, 1012, "/board trello")
        assert "trello.com/c/" in send(port, 1013, command.replace("release", "design"))
        assert "Запланировано" in send(port, 1014, "/move design planned")
        assert "3 из 3" in send(port, 1015, "/sync")
        event = "/event meet | Ревью | 2030-01-30T12:00:00Z | 2030-01-30T13:00:00Z"
        assert "calendar/event" in send(port, 1016, event)
        assert "Уже зарегистрировано" in send(port, 1017, event)
        assert "123456789012345678.01" in send(port, 1018, "/sheet A1:B2")
        assert "drive.google.com" in send(port, 1019, "/drive demo")
        assert "figma.com/design/demo" in submit(port, 1020, "/figma demo")[1]["caption"]
        assert "Примеры" in send(port, 1021, "/drive ../private")
        assert "выключен" in send(port, 1022, "/service drive off")
        assert "Нет данных" in send(port, 1023, "/drive demo")
        assert "выключен" in send(port, 1024, "/service trello off")
        assert "выключен" in send(port, 1025, command.replace("release", "another"))
        assert control(item="item1", stage="DONE") == dict(issues=1, projects=1, pages=1, cards=1, events=1)
        sql("INSERT INTO model_usage(job_id,attempt,cost_microusd,estimated) "
            "SELECT id,1,1234567,false FROM jobs WHERE update_id=1015")
        report = submit(port, 1026, "/report week")
        snapshot = json.loads(sql(f"SELECT data FROM report_snapshots WHERE job_id={report[0]}"))
        assert snapshot["counts"] == [0, 1, 1, 1]
        assert snapshot["metrics"]["demo"] and snapshot["metrics"]["board_demo"]
        assert report[1]["caption"] == "\n".join(snapshot["lines"])
        assert "сверить trello" in report[1]["caption"] and "нет данных" in report[1]["caption"]
        control(item="item1", stage="PLAN")
        pdf = export(port, report, 1027, "PDF")
        export(port, pdf, 1028, "XLSX")
        assert "Готово 0" in submit(port, 1029, "/report day")[1]["caption"]
        assert "сохранён" in send(port, 1030, "/timezone Asia/Yekaterinburg")
        weekly = identifier(send(port, 1031, "/reports weekly 7 22:00"))
        daily = identifier(send(port, 1032, "/reports daily 19:00"))
        assert "еженедельно" in send(port, 1033, "/schedule")
        for slot, title in ((daily, "Дневной"), (weekly, "Недельный")):
            when = sql(f"SELECT next_at FROM schedules WHERE id={slot}")
            assert tick(when) >= 1
            caption = media(scheduled(slot))[1]["caption"]
            assert title in caption and "Asia/Yekaterinburg" in caption
            if slot == weekly:
                assert sql(f"SELECT extract(isodow FROM next_at AT TIME ZONE zone)=7 "
                           f"AND next_at-'{when}'::timestamptz=interval '7 days' FROM schedules WHERE id={slot}") == "t"
            assert "отключено" in send(port, 1040+(slot == weekly), f"/unschedule {slot}")
        print("office: lost response, restart, four stages, 7 adapters, partial reports, PDF/XLSX and schedules ok", flush=True)
