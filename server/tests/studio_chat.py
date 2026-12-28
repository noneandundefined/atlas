"""Studio from a real webhook to a playable MP4 in the disposable Telegram emulator."""
import itertools
import json
import os
from pathlib import Path
import subprocess
import time

import handoff
from attachments import speech, upload
from handoff import TOPIC, click, result, send
from integration import BIN, BOT, ENV, GATEWAY, OWNER, gateway, message, post, sql, wait_for, worker
from studio_transport import emulator


def player(jid, version=None, *, expect_buttons=True):
    wait_for(f"SELECT state FROM studio_renders WHERE version_id={version or jid}", "ready", 220)
    wait_for(f"SELECT state FROM external_operations WHERE job_id={jid} AND operation='local.sendVideo'", "sent", 30)
    query = ("SELECT jsonb_build_array(e.job_id,e.external_id::bigint,o.payload) FROM external_operations e "
             f"JOIN outbox o ON o.job_id=e.job_id AND o.kind=e.operation WHERE e.job_id={jid} AND e.operation='local.sendVideo'")
    item = json.loads(sql(query))
    spec = item[2]["studio"]
    path = Path("/studio") / spec["artifact"] / "video.mp4"
    assert path.is_file() and path.stat().st_size == spec["bytes"]
    subprocess.run(["ffmpeg","-v","error","-xerror","-i",path,"-f","null","-"], check=True)
    assert any(r["sha256"] == spec["sha256"] and (r["buttons"] or not expect_buttons)
               and not r["channel"] for r in emulator("receipts"))
    return item, path


def connect(port):
    for update in (message(91, text="/studio", **{"from":{"id":OWNER+1}}),
                   message(92, text="/studio", chat={"type":"group","id":-1234})):
        assert post(port, update) == 200
    assert sql("SELECT count(*) FROM updates WHERE update_id IN (91,92)") == "0"
    menu = send(port, "/start")
    for label in ("OpenAI", "Выбрать ключ", "Демонстрационный ключ", "demo-openai", "Проверить и подключить"):
        menu = click(port, menu, label)
    assert "Atlas Studio" in str(send(port, "/start")[2])
    handoff.state(admin=True, offline=False, conflict=False, changed=False, lost=False)
    assert "Перешли" in send(port, "/channel connect")[2]["text"]
    number = next(handoff.IDS)
    origin = dict(type="channel", message_id=9, date=1600000000, chat=dict(type="channel", id=-1009876543210))
    assert post(port, message(number, forward_origin=origin, message_thread_id=TOPIC, text="ignored")) == 200
    assert "Канал подключён" in result(number)[2]["text"]
    assert "с подтверждением" in send(port, "/channel approval")[2]["text"]


def soundtrack(port, card):
    raw = speech("Проверка своей звуковой дорожки.")
    upload("studio-test", raw)
    for topic in (TOPIC+1, TOPIC):
        number = next(handoff.IDS)
        payload = message(number, caption="/studio audio", message_thread_id=topic,
                          document={"file_id":"studio-test", "file_name":"demo.ogg", "file_size": len(raw)},
                          reply_to_message={"message_id":card[1], "from":{"id":BOT,"is_bot":True}})
        del payload["message"]["text"]
        assert post(port, payload) == 200
        job, _, answer = result(number)
        if topic != TOPIC:
            assert "Ответь на полное видео" in answer["text"]
            continue
        assert "твоей записью" in answer["text"], answer["text"][:150]
        assert sql(f"SELECT count(*) FROM outbox WHERE job_id={job} AND payload ? 'studio_pcm'") == "0"
        edited, _ = player(job)
        assert edited[2]["studio"]["sha256"] != card[2]["studio"]["sha256"]
        assert sql(f"SELECT result#>>'{{manifest,reused_video}}' FROM studio_versions WHERE id={job}") == "true"
        assert sql(f"SELECT count(*) FROM studio_tracks a JOIN studio_versions v ON a.project_id=v.project_id "
                   f"WHERE v.id={job} AND a.digest=v.result#>>'{{manifest,owner_sha256}}'") == "1"
        assert "твоя запись" in click(port, edited, "В редакцию")[2]["text"]
        print("studio: owner audio, private parser, bound reply, reused picture and rights notice OK")
        return job


def schedule_video(port, version):
    def received():
        return sum(bool(r["channel"]) for r in emulator("receipts"))

    before = received()
    query = f"SELECT state FROM studio_releases WHERE version_id={version}"
    command = f"/studio at {version} "
    for spoof in ("/studio deliver", "/studio approve_at", "/studio approve"):
        assert "кнопкой" in send(port, spoof)[2]["text"]
    for invalid in ("tomorrow", "2021-01-01 09:00", "2030-02-31 00:00"):
        assert "Запланировать" not in str(send(port, command+invalid)[2])

    tomorrow = sql("SELECT to_char((now() AT TIME ZONE 'UTC')::date + 1,'YYYY-MM-DD')")
    sql("UPDATE schedule_settings SET quiet_from='21:00', quiet_to='07:00'")
    assert "Запланировать" not in str(send(port, command+tomorrow+" 22:00")[2])
    sql("UPDATE schedule_settings SET quiet_from=NULL, quiet_to=NULL")

    later = tomorrow+" 14:30"
    preview = send(port, command+later)
    assert later in preview[2]["text"] and "UTC" in preview[2]["text"]
    assert "Запланировано" in click(port, preview, "Запланировать")[2]["text"]
    click(port, preview, "Запланировать", stale=True)
    assert sql(query) == "scheduled" and later in send(port, "/studio archive")[2]["text"]
    check = (" FROM studio_releases d JOIN jobs j ON j.id=d.approved_by "
             f"JOIN updates u USING(bot_id,update_id) WHERE d.version_id={version}")
    assert sql("SELECT studio_due(d,u,d.due_at) AND NOT studio_due(d,u,d.due_at-interval '1 second') "
               "AND NOT studio_due(d,u,d.due_at+interval '5 minutes')"+check) == "t"
    sql("UPDATE schedule_settings SET zone='Asia/Yekaterinburg'")
    assert sql("SELECT studio_due(d,u,d.due_at)"+check) == "f"
    sql("UPDATE schedule_settings SET zone='UTC'")
    assert sql(query) == "revoked" and sql("SELECT j.state"+check) == "cancelled"
    preview = send(port, command+later)
    assert "Запланировано" in click(port, preview, "Запланировать")[2]["text"]
    send(port, f"/studio cancel {version}")
    assert sql(query) == "revoked" and received() == before
    assert sql("SELECT j.state"+check) == "cancelled"
    print("studio: private schedule, explicit consent, quiet hours, replay and revocation OK")

    # Use the database clock and let the normal worker cross the minute boundary.
    due = sql("SELECT to_char((now() AT TIME ZONE 'UTC')+interval '75 seconds','YYYY-MM-DD HH24:MI')")
    preview = send(port, command+due)
    assert "Запланировано" in click(port, preview, "Запланировать")[2]["text"]
    assert sql(query) == "scheduled" and received() == before
    send(port, "/studio")
    wait_for(query, "published", 95)
    assert sql(f"SELECT sent_at>=due_at AND approved_by<>consent_by FROM studio_releases WHERE version_id={version}") == "t"
    assert received() == before+1
    print("studio: scheduled delivery on time, once, after a menu change OK")


def explain(port):
    before = len([r for r in emulator("receipts") if r["channel"]])
    assert "длительность" in send(port, "Сделай шортс на 31сек про акции")[2]["text"]
    assert "О чём" in send(port, "Сделай шортс на 16 сек")[2]["text"]
    question = "сделай шортс на 16сек с что такое инвестции и как на них зарабатывать"
    number = next(handoff.IDS)
    event = message(number, text=question, message_thread_id=TOPIC)
    assert post(port, event) == post(port, event) == 200
    job, _, reply = result(number)
    assert "Собираю ролик на 16 с" in reply["text"], reply["text"][:150]
    card, path = player(job)
    assert sql(f"SELECT count(*) FROM model_usage WHERE job_id={job}") == "0"
    plan = json.loads((path.parent / "plan.json").read_text())
    assert plan["mechanic"] == "explainer" and plan["frames"] == 480
    assert plan["hits"] == [0,120,240,360] and plan["audio"] == "speech"
    assert [s["visual"] for s in plan["facts"]["scenes"]] == ["invest","company","dividend","risk"]
    speech = (path.parent / "speech.txt").read_text()
    assert "дивиденды" in speech and "продать" in speech and "потерять" in speech
    assert "investor.gov" in click(port, card, "Источники")[2]["text"]
    print("studio: one request with typo, playable 16 second investment lesson, voice and sources OK")

    job, _, reply = send(port, "Сгенерируй шортс на 12 сек про то, почему небо голубое")
    assert "Сценарий написала модель" in reply["text"], reply["text"][:150]
    card, path = player(job)
    assert sql(f"SELECT count(*) FROM model_usage WHERE job_id={job} AND output_tokens>0") == "1"
    assert sql(f"SELECT result#>>'{{usage,model_calls}}' FROM studio_versions WHERE id={job}") == "1"
    assert card[2]["studio"]["duration"] == 12
    assert "небо голубое" in card[2]["caption"]
    assert "черновик ИИ" in card[2]["caption"]
    assert "рассеивает" in (path.parent / "speech.txt").read_text()
    assert "без предупреждений" in click(port, card, "В редакцию")[2]["text"]
    bad, _, failure = send(port, "Сделай видео на 15 сек о свойствах графена")
    assert "Не удалось получить сценарий" in failure["text"]
    assert sql(f"SELECT count(*) FROM studio_versions WHERE id={bad}") == "0"
    assert len([r for r in emulator("receipts") if r["channel"]]) == before
    print("studio: free topic via model, guarded draft, unavailable provider and zero channel writes OK")


def run(port):
    connect(port)
    menu = send(port, "/studio")
    assert len(menu[2]["reply_markup"]["inline_keyboard"]) == 8
    click(port, menu, "Создать", stale=True, topic=TOPIC+1)
    assert "учебный" in click(port, menu, "Создать")[2]["text"]
    click(port, menu, "Создать", stale=True)
    assert "-20000" in send(port, "/preview studio 7 10000 3 30000")[2]["text"]
    assert "Нет данных" in send(port, "/studio metrics")[2]["text"]
    assert "UTC" in send(port, "/timezone UTC")[2]["text"]
    schedule = send(port, "Каждый будний день к 09:00 предлагай ролик")
    assert "Включено" in click(port, schedule, "Включить")[2]["text"]
    assert sql("SELECT count(*) FROM studio_settings WHERE scheduled") == "1"
    click(port, send(port, "/studio schedule"), "Выключить")
    idea = send(port, "Накидай пять идей на сегодня")[0]
    wait_for(f"SELECT state FROM studio_renders WHERE version_id={idea}", "ready", 25)
    assert sql(f"SELECT jsonb_array_length(result#>'{{plan,concepts}}') FROM studio_versions WHERE id={idea}") == "5"
    assert sql(f"SELECT count(*) FROM external_operations WHERE job_id={idea} AND operation='local.sendVideo'") == "0"
    print("studio: SDK arithmetic, empty metrics, schedule opt-in, five local ideas OK")
    print("studio: owner, active profile, channel, menu and stale callback OK")
    assert "Какие числа" in send(port, "/studio ledger 16 15 1 4")[2]["text"]
    job = send(port, "Сделай шортс на 16 секунд про 20 удвоений рубля")[0]
    wait_for(f"SELECT state FROM studio_renders WHERE version_id={job}", "rendering", 30)
    start = time.monotonic()
    send(port, "/status")
    assert time.monotonic() - start < 6
    send(port, "/cancel")
    wait_for(f"SELECT state FROM studio_renders WHERE version_id={job}", "cancelled")
    print("studio: /status and /cancel during render OK")
    number = next(handoff.IDS)
    request = message(number, text="/studio scales", message_thread_id=TOPIC)
    assert post(port, request) == post(port, request) == 200
    jid = result(number)[0]
    assert sql(f"SELECT count(*) FROM studio_versions WHERE id={jid}") == "1"
    wait_for(f"SELECT state FROM studio_renders WHERE version_id={jid}", "rendering", 30)
    previous = sql(f"SELECT artifact FROM studio_renders WHERE version_id={jid}")
    sql(f"UPDATE studio_renders SET lease_until=now()-interval '1 second' WHERE version_id={jid}")
    wait_for(f"SELECT attempt FROM studio_renders WHERE version_id={jid}", "2", 30)
    assert sql(f"SELECT studio_pulse({ENV['TELEGRAM_BOT_ID']},{OWNER},'{previous}',NULL)") == "f"
    card, path = player(jid)
    assert sql(f"SELECT result#>>'{{plan,facts,net_minor}}' FROM studio_versions WHERE id={jid}") == "-20000"
    print("studio: duplicate update, lease loss, recovery and playable MP4 OK")
    preview = click(port, card, "В редакцию")
    assert "Эмулятор" in preview[2]["text"], preview[2]["text"]
    before = len([r for r in emulator("receipts") if r["channel"]])
    send(port, "/actions channel off", TOPIC+1)
    send(port, "/actions channel on", TOPIC+1)
    assert "остановлена" in click(port, preview, "Одобрить")[2]["text"]
    assert sql(f"SELECT state FROM studio_releases WHERE version_id={jid}") == "revoked"
    assert len([r for r in emulator("receipts") if r["channel"]]) == before
    print("studio: global pause invalidates pending approval even after resume OK")
    reopened = send(port, f"/studio show {jid}")
    card, _ = player(reopened[0], jid)
    preview = click(port, card, "В редакцию")
    receipt = click(port, preview, "Одобрить")
    assert "подтвердил" in receipt[2]["text"], receipt[2]["text"]
    click(port, preview, "Одобрить", stale=True)
    assert len([r for r in emulator("receipts") if r["channel"]]) == before+1
    assert sql(f"SELECT state FROM studio_releases WHERE version_id={jid}") == "published"
    print("studio: exact package, one approved channel delivery and receipt OK")
    assert "Просмотры — 17" in send(port, f"/studio metrics {jid} 17")[2]["text"]
    history = send(port, "/studio archive")
    replay = click(port, history, f"Открыть №{jid}")
    replay_card, _ = player(replay[0], jid)
    assert replay_card[2]["studio"] == card[2]["studio"]
    assert not [r for r in emulator("receipts") if not r["channel"]][-1]["multipart"]
    print("studio: archived playback by file_id and manual metrics OK")
    changed = send(port, "Замени музыку")[0]
    second, altered = player(changed)
    assert sql(f"SELECT result#>>'{{manifest,reused_video}}' FROM studio_versions WHERE id={changed}") == "true"
    preview = click(port, second, "В редакцию")
    with altered.open("r+b") as output:
        output.write(b"altered")
    assert "отклонена" in click(port, preview, "Одобрить")[2]["text"]
    third, _ = player(send(port, "Верни предыдущий")[0])
    decision = click(port, third, "В редакцию")
    emulator("behavior", {"next":"disconnect"})
    assert "неизвестен" in click(port, decision, "Одобрить")[2]["text"]
    click(port, decision, "Одобрить", stale=True)
    assert len([r for r in emulator("receipts") if r["channel"]]) == before+2
    print("studio: music cache, altered file rejected, undo, uncertain delivery blocked OK")
    manual = send(port, f"/studio verify {third[0]} 12345")
    assert "Сверка записана" in click(port, manual, "Подтвердить сообщение")[2]["text"]
    assert sql(f"SELECT external_id FROM studio_releases WHERE version_id={third[0]} AND reconciled_by IS NOT NULL") == "12345"
    assert len([r for r in emulator("receipts") if r["channel"]]) == before+2
    print("studio: manual verification without any retry OK")
    assert "четыре целых" in send(port, "/studio correct 2 30000 19 1")[2]["text"]
    corrected = send(port, "Исправь суммы 5 12000 2 18000")[0]
    wait_for(f"SELECT state FROM studio_renders WHERE version_id={corrected}", "rendering", 30)
    assert sql(f"SELECT parent FROM studio_versions WHERE id={corrected}") == str(third[0])
    sibling = send(port, "/studio coins")[0]
    assert "История" in send(port, "Что с роликом?")[2]["text"]
    assert "остановлены" in send(port, f"/studio cancel {sibling}")[2]["text"]
    new_card, _ = player(corrected, expect_buttons=False)
    assert sql(f"SELECT result#>>'{{plan,facts,net_minor}}' FROM studio_versions WHERE id={corrected}") == "24000"
    assert sql(f"SELECT state FROM studio_renders WHERE version_id={sibling}") == "cancelled"
    print("studio: corrected facts preserved the original, concurrent job cancelled by ID OK")
    edited = soundtrack(port, new_card)
    plans = send(port, f"/studio show {idea}")
    assert "вступлений" in click(port, plans, "Пробы начала")[2]["text"]
    samples = (f" FROM studio_versions v JOIN studio_renders r ON r.version_id=v.id WHERE v.parent={idea} "
               "AND r.mode='sample' AND r.state='ready' AND v.result#>>'{manifest,frames}'='60' "
               "AND v.result#>>'{manifest,audio}'='silent'")
    wait_for("SELECT count(*)"+samples, "3", 90)
    assert sql("SELECT count(DISTINCT v.result#>>'{plan,mechanic}')"+samples) == "3"
    assert len([r for r in emulator("receipts") if r["channel"]]) == before+2
    print("studio: three distinct private two-second openings OK")
    schedule_video(port, edited)
    explain(port)
    old = send(port, "/studio")
    send(port, "/disable studio")
    click(port, old, "Создать", stale=True)
    assert "отключена" in send(port, "/studio")[2]["text"]
    print("studio: revocation OK")


if __name__ == "__main__":
    assert os.environ["PGDATABASE"] == "atlas_test" and os.environ["PGHOST"] == "db"
    handoff.IDS = itertools.count(9870000)
    ENV.update(TELEGRAM_TRANSPORT="fixture", ATLAS_TEST_ASSISTANT="1", ATLAS_STUDIO="true",
               ATLAS_CHANNEL_BINDING="true", EXTERNAL_WRITES="true", PUBLISH_MODE="approval", TRADING_MODE="off")
    with gateway(GATEWAY, ENV) as address, worker(), worker("--fast"):
        with subprocess.Popen([os.path.join(BIN, "worker"), "--studio"], env=ENV, user=65532, group=65532, extra_groups=[]) as dispatch:
            try:
                run(address)
            finally:
                dispatch.terminate()
                assert dispatch.wait(timeout=6) == 0
