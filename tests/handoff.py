"""Two owner journeys in an empty, isolated Compose project. Synthetic data only."""
import io
import itertools
import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess

from PIL import Image, ImageDraw, ImageFont
from reportlab.pdfgen.canvas import Canvas

from attachments import upload
from channel import clock, state
from integration import (BIN, BOT, ENV, GATEWAY, OWNER, callback, filter_checks, gateway,
                         message, post, sql, wait_for, worker)
from lessons import SAMPLE
from office_tests import control
from planning import identifier, scheduled, tick

OUT = Path("/out")
IDS = itertools.count(100)
TOPIC = 51
REQUEST = ("Возьми мой PDF и скриншот. Сделай короткий урок о том, как комиссии влияют на результат. "
           "Собери пять карточек и мини-тест. Покажи черновик, поставь задачу на доску и после моего "
           "одобрения запланируй публикацию на завтра в 18:00. В воскресенье включи результат в отчёт.")


def result(number):
    wait_for(f"SELECT state FROM jobs WHERE update_id={number}", "succeeded", 22)
    query = (" FROM jobs j JOIN external_operations e ON e.job_id=j.id JOIN outbox o "
             "ON o.job_id=j.id AND e.operation=o.kind "
             f"WHERE j.update_id={number} AND o.kind IN ('local.sendMessage','local.sendPhoto','local.sendDocument')")
    wait_for("SELECT e.state"+query, "sent", 12)
    return json.loads(sql("SELECT jsonb_build_array(j.id,e.external_id::bigint,o.payload)"+query))


def send(port, text, topic=TOPIC):
    number = next(IDS)
    assert post(port, message(number, text=text, message_thread_id=topic)) == 200
    return result(number)


def say(port, text, topic=TOPIC):
    return send(port, text, topic)[2]["text"]


def click(port, item, label, stale=False, wrong=False, topic=TOPIC):
    job, msg, body = item
    assert msg != job
    token = next(b["callback_data"] for row in body["reply_markup"]["inline_keyboard"]
                 for b in row if b["text"] == label)
    number = next(IDS)
    event = callback(number, token, job if wrong else msg, topic=topic)
    assert post(port, event) == 200
    if stale or wrong:
        assert sql(f"SELECT count(*) FROM updates WHERE update_id={number}") == "0"
        return
    return result(number)


def file(port, name, data, photo=False):
    upload(name, data)
    number = next(IDS)
    event = message(number, message_thread_id=TOPIC)
    del event["message"]["text"]
    part = {"file_id": name, "file_size": len(data)}
    if photo:
        event["message"]["photo"] = [dict(part, width=800, height=240)]
    else:
        event["message"]["document"] = part
    assert post(port, event) == 200
    return result(number)[0]


def save(item, filename):
    data = bytes.fromhex(sql(f"SELECT encode(content,'hex') FROM materials WHERE job_id={item[0]}"))
    if filename.endswith(".png"):
        Image.open(io.BytesIO(data)).verify()
    else:
        assert data.startswith(b"%PDF-")
    (OUT/filename).write_bytes(data)
    if filename.endswith(".pdf"):
        return subprocess.check_output(["pdftotext", "-layout", "-", "-"], input=data).decode()


def source_files(port):
    data = io.BytesIO()
    canvas = Canvas(data, invariant=1)
    canvas.drawString(40, 740, "BUY 12000 SELL 12200")
    canvas.save()
    doc = file(port, "example_pdf", data.getvalue())
    assert "скриншот" in say(port, "/study files")
    image = Image.new("RGB", (800, 240), "white")
    font = ImageFont.truetype("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", 100)
    ImageDraw.Draw(image).text((140, 40), "0.1%", font=font, fill="black")
    data = io.BytesIO()
    image.save(data, "PNG")
    shot = file(port, "example_png", data.getvalue(), photo=True)
    assert "Пришли" in say(port, "/study files", topic=52)
    return [doc, shot]


def lesson(port):
    inputs = source_files(port)
    number = next(IDS)
    event = message(number, text=REQUEST, message_thread_id=TOPIC)
    assert post(port, event) == post(port, event) == 200
    item = result(number)
    first = item[0]
    assert sql(f"SELECT count(*) FROM jobs WHERE update_id={number}") == "1"
    assert sql("SELECT count(*),count(DISTINCT payload->>'draft_id') FROM outbox "
               f"WHERE job_id={first} AND kind='local.sendMessageDraft'") == "2|1"
    assert json.loads(sql(f"SELECT content->'sources' FROM lesson_views WHERE job_id={first}")) == inputs
    for page in range(1, 6):
        if page > 1:
            item = click(port, item, "Дальше")
        assert f"{page} / 5" in item[2]["caption"]
        save(item, f"card-{page}.png")
    pdf = click(port, item, "Экспортировать")
    pages = save(pdf, "lesson.pdf")
    assert pages.count("\f") == 5 and pages.count("?") == 3 and "175,80 ₽" in pages
    test = click(port, pdf, "Пройти тест")
    checked = []
    for index, choice in enumerate("BAC"):
        answer = click(port, test, choice)
        assert "Верно" in answer[2]["text"]
        checked.extend([test[2]["text"], f"**Ответ {choice}**", answer[2]["text"]])
        if index < 2:
            test = click(port, answer, "Следующий вопрос")
    (OUT/"quiz.md").write_text("# Мини-тест\n\n"+"\n\n".join(checked)+"\n")
    draft = click(port, answer, "В редакцию")
    assert "175,80 ₽" in draft[2]["caption"]
    save(draft, "draft.png")
    assert "нужно одобрение" in say(port, "Что уже сделано?")
    print(f"handoff: sources {inputs}, one draft, lesson #{first}, quiz 3/3, draft #{draft[0]}", flush=True)
    return first, draft[0]


def edition(port):
    assert "сохранён" in say(port, "Мой часовой пояс — Екатеринбург")
    assert "approval" in say(port, "Публикуй только после моего одобрения")
    assert "ручное" in say(port, "/channel auto")
    # Use the actual next Sunday slot in the owner's time zone as the anchor.
    weekly = identifier(say(port, "Каждое воскресенье в 22:00 присылай отчёт за неделю"))
    sunday = sql(f"SELECT next_at FROM schedules WHERE id={weekly} AND extract(isodow FROM next_at AT TIME ZONE zone)=7")
    assert sunday
    sql(f"CREATE TABLE editorial_time AS SELECT '{sunday}'::timestamptz-interval '51 hours' AS instant; "
        "CREATE OR REPLACE FUNCTION publication_clock() RETURNS timestamptz LANGUAGE sql STABLE "
        "AS $$ SELECT instant FROM editorial_time $$")
    date = sql("SELECT (instant AT TIME ZONE 'Asia/Yekaterinburg')::date+1 FROM editorial_time")
    start = int(sql('SELECT max(id)+1 FROM jobs'))
    first, draft = lesson(port)
    task = say(port, f"/task fees | Урок о комиссиях | Проверить расчёт | Редакция | high | {date}")
    assert "github.com/atlas/demo/issues/1" in task
    assert "В работе" in say(port, "/move fees doing")
    old = send(port, "Запланируй публикацию на завтра в 18:00")
    approved = click(port, old, "Одобрить")
    previous = identifier(approved[2]["text"])
    body = sql(f"SELECT body FROM post_versions WHERE id={old[0]}")
    edit = send(port, "/post edit "+body.split(". ", 1)[1].replace(". ", ".\n"))
    assert sql(f"SELECT state FROM post_versions WHERE id={old[0]}") == "replaced"
    assert sql(f"SELECT enabled FROM schedules WHERE id={previous}") == "f"
    assert sql(f"SELECT state,note IS NULL FROM post_versions WHERE id={edit[0]}") == "draft|t", sql(f"SELECT note FROM post_versions WHERE id={edit[0]}")
    click(port, old, "Одобрить", stale=True)
    assert not state()
    save(edit, "approved.png")
    slot = identifier(click(port, edit, "Одобрить")[2]["text"])
    assert "одобрена" in say(port, "Что уже сделано?")
    assert sql("SELECT count(*) FROM post_decisions WHERE NOT automatic") == "2"
    assert sql(f"SELECT body FROM post_versions WHERE id={edit[0]}") != body
    assert tick(clock(date+" 17:59+05")) == 0 and not state()
    instant = clock(date+" 18:00+05")
    assert tick(instant) == 1 and tick(instant) == 0
    receipt = result(scheduled(slot))
    assert "доставка" in receipt[2]["text"]
    sent = state()
    assert len(sent) == 1 and "175,80 ₽" in sent[0]["caption"]
    assert "reply_markup" not in str(sent) and "example_pdf" not in str(sent) and "github.com" not in str(sent)
    assert sql(f"SELECT public_payload->>'text'=caption AND state='sent' FROM post_versions WHERE id={edit[0]}") == "t"
    assert sent[0]["caption"] == sql(f"SELECT caption FROM post_versions WHERE id={edit[0]}")
    assert "Готово" in say(port, "/move fees done")
    assert tick(clock(sunday)) == 1
    weekly_result = result(scheduled(weekly))
    assert "Недельный" in weekly_result[2]["caption"]
    report = save(click(port, weekly_result, "PDF"), "week.pdf")
    assert "Публикации — 1" in report and "Готово 1" in report and "Урок о комиссиях" in report
    summary = say(port, "Что уже сделано?")
    assert "Отчёт #" in summary and "github.com" in summary and "t.me/c/" in summary
    assert "нет урока" in say(port, "Что уже сделано?", topic=52)
    assert control()["issues"] == 1 and len(state()) == 1
    assert sql("SELECT count(*) FROM model_usage WHERE job_id>="+str(start)) == "0"
    (OUT/"post.txt").write_text(sent[0]["caption"]+"\n")
    (OUT/"progress.txt").write_text(summary+"\n")
    print("handoff: revoked old approval, released once at 18:00, Sunday report ok", flush=True)
    return first, draft, old[0], edit[0], date, weekly_result[0]

def setup(port):
    filter_checks(port)
    assert sql("SELECT count(*) FROM outbox") == sql("SELECT count(*) FROM model_usage") == "0"
    menu = send(port, "/start")
    click(port, menu, "OpenAI", wrong=True)
    for label in ("OpenAI", "Выбрать ключ", "Демонстрационный ключ", "demo-openai", "Проверить и подключить"):
        menu = click(port, menu, label)
    assert "локальный эмулятор" in menu[2]["text"]
    assert "только черновики" in say(port, "/channel approval")
    assert not state()
    print("handoff: outsider ignored, private profile blocks approval, different Telegram IDs ok", flush=True)



def own_gateway(port):
    def route(task):
        return sql(f"SELECT provider_for_task({BOT},{OWNER},'{task}')")

    menu = send(port, "Хочу подключить свой шлюз")
    for label in ("Мои подключения", "1. OpenAI · demo-openai", "Назначить по умолчанию", "Обложки"):
        menu = click(port, menu, label)
    cover = route("images")
    assert json.loads(cover)["model"] == "demo-openai"
    original = route("chat")
    click(port, send(port, "/providers"), "Другой провайдер")
    click(port, send(port, "имя Новый шлюз"), "chat_completions")
    address = "https://gateway.example.org/team/v1"
    denied = click(port, send(port, "адрес "+address), "Выбрать ключ")
    assert "Ключей нет" in denied[2]["text"]
    subprocess.run(["python3", "scripts/key.py", address, "Локальный", "--demo",
                    "--directory", "/tmp/atlas-vault"], check=True)
    menu = click(port, denied, "Обновить список")
    menu = click(port, menu, "Локальный")
    click(port, menu, "Ввести ID вручную")
    failed = click(port, send(port, "модель bad-key"), "Проверить и подключить")
    assert "Неверный" in failed[2]["text"] and original == route("chat")
    menu = click(port, failed, "Исправить")
    menu = click(port, menu, "Локальный")
    click(port, menu, "Ввести ID вручную")
    connected = click(port, send(port, "модель my/chat-v1"), "Проверить и подключить")
    assert "Подключён" in connected[2]["text"]
    assert route("images") == cover and json.loads(route("chat"))["model"] == "my/chat-v1"
    chat = send(port, "Привет")
    assert "Привет!" in chat[2]["text"]
    assert sql("SELECT p.profile->>'model' FROM jobs j JOIN updates u USING(bot_id,update_id) "
               "JOIN profile_versions p ON p.bot_id=u.bot_id AND p.owner_id=u.owner_id "
               f"AND p.revision=u.profile_revision JOIN model_usage m ON m.job_id=j.id WHERE j.id={chat[0]}") == "my/chat-v1"
    assert "Меню Atlas" in say(port, "/start")
    assert "нет урока" in say(port, "Что уже сделано?")
    assert sql("SELECT count(*) FROM outbox WHERE payload::text LIKE '%atlas-local-fixture%'") == "0"
    assert sql(f"SELECT count(*) FROM updates WHERE owner_id<>{OWNER}") == "0"
    assert sql("SELECT count(*) FROM external_operations WHERE state IN ('unknown','failed')") == "0"
    assert len(state()) == 1 and control()["issues"] == 1
    print("handoff: custom gateway, failed probe, chat changed, images unchanged, /start menu ok", flush=True)
    return connected[0], chat[0]


def conversation(port):
    assert "Напиши своими словами" in say(port, "Что ты умеешь?")
    assert "обновлена" in say(port, "Моя цель — Развивать инвестиционный блог")
    digest = identifier(say(port, "Каждое утро в 9 присылай идеи для проекта"))
    due = sql(f"SELECT next_at FROM schedules WHERE id={digest} AND local_time='09:00'")
    assert due and tick(due) >= 1
    idea = result(scheduled(digest))
    assert "Развивать инвестиционный блог" in idea[2]["text"]
    assert "Отложено" in click(port, idea, "Отложить")[2]["text"]
    signal = send(port, "Дай сигнал по эфиру")
    caption = signal[2]["caption"]
    assert "ETHUSDT" in caption and "Цель TP" in caption and "стоп SL" in caption
    assert all(term not in caption for term in ("1h", "горизонт", "15 минут", "Срок входа"))
    save(signal, "signal.png")
    (OUT/"signal.txt").write_text(caption+"\n")
    assert sql("SELECT count(chat_action(line)) FROM (VALUES ('Не публикуй пост завтра в 18:00'), "
               "('Купи ETH'), ('Одобряю'), ('Почему ты написал «дай сигнал»?'), "
               "('Каждый день в 25:00 присылай идеи')) samples(line)") == "0"
    assert len(state()) == 1 and control()["issues"] == 1
    print("handoff: morning idea without a new message, postpone, plain language and trading card ok", flush=True)


def event_initiative(port):
    # The previous timed digest belongs to the new chat profile.
    assert "по делу" in say(port, "Пиши сам")
    assert sql("SELECT count(*) FROM schedules WHERE enabled AND purpose='digest'") == "0"
    assert "Больше не буду" in say(port, "Не пиши первым")
    topic = 82

    def speak(text):
        return say(port, text, topic=topic)

    def advance(hours):
        return sql(f"SELECT now()+interval '{hours} hours'")

    def notice(kind):
        number = sql(f"SELECT min(update_id) FROM updates WHERE topic_id={topic} AND event->>'initiative_event'='{kind}'")
        assert number, kind
        return result(int(number))

    def reply(item, value):
        number = next(IDS)
        event = message(number, text=value, message_thread_id=topic,
                        reply_to_message={"message_id": item[1], "text": "never_copy_parent_text"})
        assert post(port, event) == post(port, event) == 200
        return result(number)[2]["text"]

    assert "по делу" in speak("Пиши сам, когда есть идеи или вопросы")
    assert "обновлены" in speak("/quiet 22:00 08:00")
    night = sql("SELECT date_trunc('day',now() AT TIME ZONE 'Asia/Yekaterinburg') "
                "AT TIME ZONE 'Asia/Yekaterinburg'+interval '23 hours'")
    assert tick(night) == 0
    assert "обновлены" in speak("/quiet off")
    now = advance(0)
    with ThreadPoolExecutor(max_workers=2) as pool:
        assert sum(pool.map(tick, [now, now])) == 1
    question = notice("goal")
    assert "Что сейчас важнее" in question[2]["text"]
    subprocess.run([Path(BIN)/"scheduler", "--once"], check=True, env=ENV)
    assert sql(f"SELECT count(*) FROM updates WHERE topic_id={topic} AND event ? 'initiative_event'") == "1"
    assert tick(advance(1)) == 0
    assert "нет открытого" in say(port, "Мой ответ — Другая тема")
    assert "Запомнил цель" in reply(question, "Собрать курс для начинающих")
    assert "нет открытого" in reply(question, "Заменить прошлую цель")
    assert tick(advance(1)) == 1
    idea = notice("idea")
    assert "Собрать курс" in idea[2]["text"]
    assert tick(advance(2)) == 0
    assert tick(advance(8)) == 1
    measurement = notice("measure")
    assert "Какой конкретный результат" in measurement[2]["text"]
    assert "критерий" in speak("Мой ответ — Пять проверенных уроков")
    assert "Пять проверенных" in speak("Что уже сделано?")
    assert "Пять проверенных" not in say(port, "Что уже сделано?")
    assert tick(advance(16)) == 0
    assert sql("SELECT count(*) FROM updates WHERE event::text LIKE '%never_copy_parent_text%'") == "0"
    assert sql("SELECT count(*) FROM model_usage m JOIN jobs j ON m.job_id=j.id JOIN updates u "
               f"USING(bot_id,update_id) WHERE topic_id={topic}") == "0"
    # Inject a terminal worker error with no reply in the same transaction.
    failed = sql(f"BEGIN; SELECT enqueue({BOT},{OWNER},jsonb_build_object('update_id',99001,"
                 f"'topic_id',{topic},'kind','text','text','test'),100); "
                 "UPDATE jobs SET state='failed',reason='fixture_failure' WHERE update_id=99001 RETURNING id; COMMIT;")
    assert tick(advance(16)) == 1
    assert "#"+failed.splitlines()[-1] in notice("failure")[2]["text"]
    assert tick(advance(16)) == 0
    assert "Больше не буду" in speak("Не пиши первым")
    assert "Пять проверенных" in speak("Что уже сделано?")
    assert "обновлена" in speak("Моя цель — Перепроверить расчёты")
    assert tick(advance(17)) == 0
    assert sql("SELECT count(*) FROM project_initiative WHERE enabled") == "0"
    assert len(state()) == 1 and control()["issues"] == 1
    print("handoff: event-driven initiative, two schedulers, replies, decisions, scope and off ok", flush=True)


def project_analysis(port):
    topic = 83
    before = len(state()), control()["issues"]
    now = sql("SELECT now()")
    goal = "Научить новичков считать расходы на сделку"
    decision = "Взять пример из двух покупок для начинающих"

    def ask(text, thread=topic):
        return say(port, text, topic=thread)

    def answer(item, text, thread=topic):
        number = next(IDS)
        event = message(number, text=text, message_thread_id=thread,
                        reply_to_message={"message_id": item[1], "text": "never_send_quoted_text"})
        assert post(port, event) == post(port, event) == 200
        return result(number)[2]["text"]

    def review(silent=False):
        with ThreadPoolExecutor(max_workers=2) as pool:
            assert sum(pool.map(tick, [now, now])) == 1
        number = int(sql(f"SELECT min(update_id) FROM updates WHERE topic_id={topic} "
                         "AND event->>'initiative_event'='review'"))
        wait_for(f"SELECT state FROM jobs WHERE update_id={number}", "succeeded", 15)
        assert sql("SELECT count(*) FROM model_usage m JOIN jobs j ON m.job_id=j.id "
                   f"WHERE j.update_id={number} AND input_tokens>0 AND output_tokens>0") == "1"
        assert tick(now) == 0
        if silent:
            assert sql("SELECT count(*) FROM outbox o JOIN jobs j ON o.job_id=j.id "
                       f"WHERE j.update_id={number} AND o.kind LIKE 'local.%'") == "0"
            return None
        return result(number)

    assert "обновлена" in ask("Моя цель — "+goal)
    assert tick(now) == 0
    assert "без расписания" in ask("Анализируй проект и предлагай задачи")
    question = review()
    assert goal in question[2]["text"] and "?" in question[2]["text"]
    assert "нет открытого" in answer(question, "Не тот проект", topic+1)
    assert "Запомнил ответ" in answer(question, decision)
    assert "нет открытого" in answer(question, "Повтор")
    task = review()
    card = task[2]["text"]
    assert decision in card and "Оценка ИИ" in card and "Критерий готовности" in card
    assert "Добавил задачу" in click(port, task, "В план", topic=topic)[2]["text"]
    assert decision in ask("Покажи план") and decision in ask("Что уже сделано?")
    assert decision not in ask("Покажи план", topic+1)
    assert "без расписания" in ask("Анализируй проект")
    assert tick(now) == 0
    assert "выключен" in ask("Отзыв — Сбор не включён")
    assert tick(now) == 0
    assert "Буду учитывать" in ask("Учитывай отзывы и эксперименты")
    feedback = "Отзыв — Читателям нужен пример расчёта комиссии"
    assert "Учту" in ask(feedback)
    update = review()
    assert "Читателям нужен" in update[2]["text"]
    assert "включая задачи" in ask("Не учитывай отзывы")
    assert decision in ask("Покажи план")
    assert "Отклонено" in click(port, update, "Отклонить", topic=topic)[2]["text"]
    ask(feedback)
    assert tick(now) == 0
    assert "Учту" in ask("Итог эксперимента — Читатели прошли тест после урока")
    experiment = review()
    assert "Читатели прошли тест" in experiment[2]["text"]
    assert "Что изменить" in click(port, experiment, "Обсудить", topic=topic)[2]["text"]
    assert "Запомнил ответ" in ask("Мой ответ — Сравнить два варианта теста")
    revised = review()
    assert "Сравнить два" in revised[2]["text"]
    number = identifier(revised[2]["text"])
    assert "Сравнить два" in ask("Покажи предложения")
    assert "Добавил задачу" in ask(f"В план #{number}")
    assert "уже обработано" in ask(f"В план #{number}")
    assert tick(now) == 0
    assert (len(state()), control()["issues"]) == before

    # One explicit owner write to the board fixture. Subsequent observations
    # arrive without any new owner message and never create more board items.
    task = ask("/task draft | Проверить пример | PrivateField77 | Готово | high | 2099-01-30")
    assert "github.com/atlas/demo/issues/" in task
    assert "Проверить пример" in review()[2]["text"]
    now = sql("SELECT now()+interval '8 hours'")
    sql("UPDATE work_items SET stage='doing',checked_at=now() WHERE task_key='draft'")
    followup = review()
    assert "Что мешает" in followup[2]["text"] and "В работе" in followup[2]["text"]
    cursor = "SELECT revision FROM project_initiative p JOIN memory_spaces m ON p.space_id=m.id WHERE topic_id=83"
    previous = sql(cursor)
    sql("UPDATE work_items SET stage='doing',checked_at=now() WHERE task_key='draft'")
    assert previous == sql(cursor) and tick(now) == 0
    assert "пропущен" in ask("Пропусти вопрос")
    assert "нет открытого" in answer(followup, "Поздний ответ")
    assert tick(now) == 0
    assert sql("SELECT count(*) FROM project_initiative p JOIN memory_spaces m ON m.id=p.space_id "
               "WHERE m.topic_id=83 AND review_context(m,p,now())::text ~ 'PrivateField77|github.com|never_send_quoted_text'") == "0"
    lesson_card = send(port, SAMPLE, topic=topic)
    lesson_task = review()
    assert "Урок" in lesson_task[2]["text"] and "reply_markup" not in lesson_task[2]
    previous = sql(cursor)
    second = click(port, lesson_card, "Дальше", topic=topic)
    assert "2 / 5" in second[2]["caption"]
    assert previous == sql(cursor) and tick(now) == 0
    assert "обновлена" in ask("Моя цель — REVIEW_SKIP")
    review(silent=True)
    assert "обновлена" in ask("Моя цель — REVIEW_BAD")
    warning = review()
    assert "Не удалось получить" in warning[2]["text"]
    assert sql(f"SELECT count(*) FROM updates WHERE topic_id={topic} AND event->>'initiative_event'='review' "
               "AND (event ? 'facts' OR event ? 'history' OR event ? 'text')") == "0"
    assert sql("SELECT count(*) FROM updates WHERE event::text LIKE '%never_send_quoted_text%'") == "0"
    assert "Больше не буду" in ask("Не пиши первым")
    ask("Моя цель — Другой пример")
    assert tick(now) == 0
    assert "очищена" in click(port, send(port, "/forget", topic), "Очистить память", topic=topic)[2]["text"]
    assert sql("SELECT count(*) FROM review_history") == "0"
    assert sql("SELECT count(*) FROM ideas WHERE kind='review'") == "0"
    assert (len(state()), control()["issues"]) == (before[0], before[1]+1)
    sample = [question[2]["text"], decision, card, update[2]["text"], followup[2]["text"]]
    (OUT/"review.txt").write_text("\n\n".join(sample)+"\n")
    print("handoff: project analysis, linked answer, task, feedback, experiment, skip, invalid evidence and erase ok", flush=True)


def evidence(summary, gateway_jobs):
    first, draft, old, updated, date, week = summary
    connection, chat = gateway_jobs
    history = sql("SELECT jsonb_agg(to_jsonb(a) ORDER BY id) FROM "
                  "(SELECT id,job_id,state,reason,at FROM audit) a")
    history = json.loads(history)
    assert history and all(any(a["job_id"] == j and a["state"] == "succeeded" for a in history)
                           for j in (first, draft, old, updated, week, connection, chat))
    (OUT/"history.json").write_text(json.dumps(history, ensure_ascii=False, indent=2)+"\n")
    cards = " · ".join(f"[{i}](card-{i}.png)" for i in range(1, 6))
    report = f"""# Передача Atlas

Оба сценария прошли через вебхук в изолированной сети Docker. Файлы, учётные записи, котировки и ответы сервисов синтетические. Даты публикации и отчёта заданы тестовыми часами. В [журнале](history.json) указано фактическое время UTC.

## Урок о комиссиях

| Шаг | Что подтверждено |
| --- | --- |
| Задание #{first} | Два файла в одной теме, две стадии в одном черновике. Повтор события не создал второе задание |
| Карточки {cards} | После комиссий осталось 175,80 ₽. [Пять страниц](lesson.pdf) и [мини-тест](quiz.md) с тремя правильными ответами |
| [Черновик #{draft}](draft.png) | На тестовой доске появилась одна задача. Ссылка сохранена в [сводке](progress.txt) |
| Версия #{old} | Одобрена. После редактирования старая кнопка отклонена, старое расписание выключено |
| [Новая версия #{updated}](approved.png) | Повторно одобрена. [Текст выпуска](post.txt) совпал с одобренным. До 18:00 сообщений не было |
| Канал | Одна квитанция за {date} в 18:00 по Екатеринбургу. Повторный запуск планировщика ничего не добавил |
| [Отчёт #{week}](week.pdf) | В воскресенье в 22:00 отражены одна публикация и одна завершённая задача |

## Собственный шлюз

Для нового адреса подходящих ключей сначала не было. Выбран локальный ключ по имени. Ошибка проверки сохранила прежнюю модель. Задание #{connection} подключило `my/chat-v1` по ручному ID. Ответ #{chat} прошёл через эту версию, профиль обложек `demo-openai` полностью совпал с исходным. Повторный /start вернул меню.

## Диалог без команд

После фразы «Пиши сам» ежедневная рассылка идей отключена. Два планировщика выдали один вопрос о цели. Ответ через Telegram сохранил цель только в этой теме. Затем бот прислал идею и позднее уточнил критерий готовности. Повторный ответ не изменил цель. В тихие часы бот промолчал. Об ошибке задания пришло одно уведомление. После «Не пиши первым» новых предложений не было.

После сохранения цели планировщик доставил идею к 09:00 без нового входящего сообщения. Нажатие «Отложить» сработало. Фраза «Дай сигнал по эфиру» вернула [тестовый график](signal.png) и [подпись](signal.txt) без заданной длительности сделки.

## Анализ проекта по событиям

В [примере диалога](review.txt) локальная модель задала вопрос по цели и предложила задачу по ответу. Владелец сохранил её в план и отклонил другую идею. Отзыв и эксперимент учитывались после включения сбора. При отсутствии полезного предложения бот промолчал. Ответ с несуществующим основанием отклонён. Память тестового проекта очищена.

## Границы доступа

Чужой первый вход, кнопка с номером задания вместо номера сообщения и устаревшее одобрение не создали событий. В соседней теме и у новой модели сводка пуста. Модель не вызывалась для обработки файлов. В канал попала только утверждённая карточка с подписью. Ссылки доски и канала в сводке принадлежат фикстурам. Реальные публикации и торговля не выполнялись.
"""
    (OUT/"README.md").write_text(report)


def main():
    ENV.update(TELEGRAM_TRANSPORT="fixture", EXTERNAL_WRITES="false", PUBLISH_MODE="draft", TRADING_MODE="off")
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        setup(port)
    ENV.update(EXTERNAL_WRITES="true", PUBLISH_MODE="approval")
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        summary = edition(port)
        jobs = own_gateway(port)
        conversation(port)
        event_initiative(port)
        project_analysis(port)
        evidence(summary, jobs)


if __name__ == "__main__":
    main()
