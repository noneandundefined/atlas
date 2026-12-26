"""Two owner journeys in an empty, isolated Compose project. Synthetic data only."""
import io
import itertools
import json
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from pathlib import Path
import subprocess

from PIL import Image, ImageDraw, ImageFont
from reportlab.pdfgen.canvas import Canvas

from attachments import scan, speech, upload
from channel import clock, state
from integration import (BIN, BOT, CHAT, ENV, GATEWAY, OWNER, callback, check_home, filter_checks, gateway,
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
NOTION = ("Атлас, возьми этот PDF и скриншот. Сделай для новичков урок о комиссиях, пять карточек и мини-тест. "
          "Подготовь из этого пост в моём стиле и нарисуй обложку. Создай задачу в Notion. После моего "
          "одобрения опубликуй пост завтра в 18:00. В воскресенье включи результат в отчёт.")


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


def pdf_text(data):
    return subprocess.check_output(["pdftotext", "-layout", "-", "-"], input=data).decode()


def material(item):
    return bytes.fromhex(sql(f"SELECT encode(content,'hex') FROM materials WHERE job_id={item[0]}"))


def save(item, filename):
    data = material(item)
    if filename.endswith(".png"):
        Image.open(io.BytesIO(data)).verify()
    else:
        assert data.startswith(b"%PDF-")
    (OUT/filename).write_bytes(data)
    if filename.endswith(".pdf"):
        return pdf_text(data)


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
    assert "ждёт одобрения" in item[2]["caption"] and "github.com/atlas/demo/issues/1" in item[2]["caption"], item[2]["caption"]
    assert "Отчёт —" in item[2]["caption"]
    (OUT/"dialogue.md").write_text("# Один выпуск на тестовых данных\n\n"
        "**Владелец** прикрепил PDF с покупкой и продажей, затем скриншот ставки.\n\n"
        f"**Владелец**<br>\n{REQUEST}\n\n**Atlas**<br>\n{item[2]['caption']}\n")
    assert sql(f"SELECT count(*) FROM post_versions WHERE root_id={first} AND state='draft'") == "1"
    assert sql(f"SELECT count(*) FROM jobs WHERE update_id={number}") == "1"
    assert sql("SELECT count(*) BETWEEN 1 AND 3 AND count(DISTINCT payload->>'draft_id')=1 "
               "AND bool_and(payload->>'can_stop'='true') FROM outbox "
               f"WHERE job_id={first} AND kind='local.sendRichMessageDraft'") == "t"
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


def report_schedule(port):
    # Use the actual next Sunday slot in the owner's time zone as the anchor.
    weekly = identifier(say(port, "Каждое воскресенье в 22:00 присылай отчёт за неделю"))
    sunday = sql(f"SELECT next_at FROM schedules WHERE id={weekly} AND extract(isodow FROM next_at AT TIME ZONE zone)=7")
    assert sunday
    sql(f"CREATE TABLE editorial_time AS SELECT '{sunday}'::timestamptz-interval '51 hours' AS instant; "
        "CREATE OR REPLACE FUNCTION publication_clock() RETURNS timestamptz LANGUAGE sql STABLE "
        "AS $$ SELECT instant FROM editorial_time $$")
    date = sql("SELECT (instant AT TIME ZONE 'Asia/Yekaterinburg')::date+1 FROM editorial_time")
    return weekly, sunday, date


def edition(port):
    assert "сохранён" in say(port, "Мой часовой пояс — Екатеринбург")
    assert "approval" in say(port, "Публикуй только после моего одобрения")
    assert "ручное" in say(port, "/channel auto")
    weekly, sunday, date = report_schedule(port)
    start = int(sql('SELECT max(id)+1 FROM jobs'))
    first, draft = lesson(port)
    assert sql(f"SELECT link FROM work_items WHERE job_id={first} AND remote_id IS NOT NULL") == "https://github.com/atlas/demo/issues/1"
    assert sql(f"SELECT count(*) FROM post_versions WHERE root_id={first}") == "1"
    assert "уже создана" in say(port, f"/retry_board {first}")
    old = send(port, "Покажи черновик")
    approved = click(port, old, "Одобрить")
    previous = identifier(approved[2]["text"])
    body = sql(f"SELECT body FROM post_versions WHERE id={first}")
    edit = send(port, "/post edit "+body.split(". ", 1)[1].replace(". ", ".\n"))
    assert sql(f"SELECT state FROM post_versions WHERE id={first}") == "replaced"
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
    assert tick(clock(sunday)) == 1
    weekly_result = result(scheduled(weekly))
    assert "Недельный" in weekly_result[2]["caption"]
    report = save(click(port, weekly_result, "PDF"), "week.pdf")
    assert "Публикации — 1" in report and "Урок о комиссиях" in report
    assert "участников 321" in report and "Материалы" in report
    assert "github.com/atlas/demo/issues/1" in report and "t.me/c/" in report
    summary = say(port, "Что уже сделано?")
    assert "Отчёт #" in summary and "github.com" in summary and "t.me/c/" in summary
    assert "нет урока" in say(port, "Что уже сделано?", topic=52)
    assert control()["issues"] == 1 and len(state()) == 1
    assert sql("SELECT count(*) FROM model_usage WHERE job_id>="+str(start)) == "0"
    (OUT/"post.txt").write_text(sent[0]["caption"]+"\n")
    (OUT/"progress.txt").write_text(summary+"\n")
    with (OUT/"dialogue.md").open("a") as log:
        log.write("\n**Владелец** просмотрел [карточки и тест](lesson.pdf), открыл черновик и нажал «Одобрить».\n\n"
                  f"**Atlas**<br>\n{approved[2]['text']}\n\n**Владелец** сократил текст и одобрил новую версию.\n\n"
                  f"**Atlas**<br>\n{receipt[2]['text']}\n\n[Пост в тестовом канале](post.txt)\n\n"
                  f"**Atlas**<br>\n{weekly_result[2]['caption']}\n\n[Недельный отчёт](week.pdf)\n\n"
                  f"**Владелец**<br>\nЧто уже сделано?\n\n**Atlas**<br>\n{summary}\n")
    print("handoff: revoked old approval, released once at 18:00, Sunday report ok", flush=True)
    return first, draft, first, edit[0], date, weekly_result[0]

def setup(port):
    filter_checks(port)
    assert sql("SELECT count(*) FROM outbox") == sql("SELECT count(*) FROM model_usage") == "0"
    menu = send(port, "/start")
    click(port, menu, "OpenAI", wrong=True)
    for label in ("OpenAI", "Выбрать ключ", "Демонстрационный ключ", "demo-openai", "Проверить и подключить"):
        menu = click(port, menu, label)
    assert "локальный эмулятор" in menu[2]["text"]
    assert "только черновики" in say(port, "/channel approval")
    assert "запрещена" in say(port, "/channel auto")
    assert not state()
    number = next(IDS)
    ordinary = message(number, text="/start")
    del ordinary["message"]["message_thread_id"]
    assert post(port, ordinary) == 200
    plain = result(number)[2]
    assert "message_thread_id" not in plain and "Atlas" in plain["text"]
    check_home(plain)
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
    menu = click(port, denied, "Проверить снова")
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
    drawing = send(port, "Нарисуй скомканную купюру с глазами на синем фоне")
    assert "Оригинал" in str(drawing[2]) and "Ещё вариант" in str(drawing[2]), drawing[2]
    edited = send(port, "Сделай фон графитовым")
    assert "Изменить" in str(edited[2])
    original = click(port, edited, "Оригинал")
    assert sql(f"SELECT count(DISTINCT content) FROM materials WHERE job_id IN ({drawing[0]},{edited[0]})") == "2"
    assert sql(f"SELECT count(DISTINCT content) FROM materials WHERE job_id IN ({edited[0]},{original[0]})") == "1"
    for item in (drawing, edited):
        assert sql(f"SELECT count(DISTINCT payload->>'draft_id') FROM outbox WHERE job_id={item[0]} "
                   "AND kind='local.sendRichMessageDraft' AND payload->>'can_stop'='true'") == "1"
        assert sql("SELECT u.task_profiles#>>'{images,model}' FROM jobs j JOIN updates u USING(bot_id,update_id) "
                   f"WHERE j.id={item[0]}") == "demo-openai"
    chat = send(port, "Привет")
    assert "Привет!" in chat[2]["text"]
    assert sql("SELECT p.profile->>'model' FROM jobs j JOIN updates u USING(bot_id,update_id) "
               "JOIN profile_versions p ON p.bot_id=u.bot_id AND p.owner_id=u.owner_id "
               f"AND p.revision=u.profile_revision JOIN model_usage m ON m.job_id=j.id WHERE j.id={chat[0]}") == "my/chat-v1"
    home = send(port, "/start")
    check_home(home[2])
    services = click(port, home, "🔌 Интеграции")[2]
    assert "🔌 Интеграции" in services["text"] and "Wallet MCP" in services["text"]
    assert "Добавить MCP-сервер" in str(services["reply_markup"])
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
    assert sql(f"SELECT count(DISTINCT payload->>'draft_id') FROM outbox WHERE job_id={signal[0]} "
               "AND kind='local.sendRichMessageDraft' AND payload->>'can_stop'='true'") == "1"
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


def project_analysis(port, restart_workers):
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
    assert "локальную задачу" in ask("/services")
    assert "добавит" in ask("/sync ideas on")
    accepted = click(port, task, "В план", topic=topic)[2]["text"]
    assert "Добавил задачу" in accepted and "github.com/atlas/demo/issues/" in accepted, accepted
    proposal = identifier(card)
    restart_workers()
    existing = ask(f"В план #{proposal}")
    assert "уже создана" in existing and accepted[accepted.index("https://"):].split()[0] in existing
    assert sql(f"SELECT count(*) FROM work_items WHERE idea_id={proposal} AND remote_id IS NOT NULL") == "1"
    assert "выключена" in ask("/sync ideas off")
    assert tick(now) == 0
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
    assert (len(state()), control()["issues"]) == (before[0], before[1]+1)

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
    week = send(port, "/report week", topic)
    assert sql(f"SELECT data->'details' @> jsonb_build_array(w.task_key||' · '||w.link) FROM report_snapshots s "
               f"JOIN work_items w USING(space_id) WHERE s.job_id={week[0]} AND w.idea_id={proposal}") == "t"
    assert "очищена" in click(port, send(port, "/forget", topic), "Очистить память", topic=topic)[2]["text"]
    assert sql("SELECT count(*) FROM review_history") == "0"
    assert sql("SELECT count(*) FROM ideas WHERE kind='review'") == "0"
    assert (len(state()), control()["issues"]) == (before[0], before[1]+2)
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

Сценарии прошли через вебхук в изолированной сети Docker. Файлы, учётные записи, котировки и ответы сервисов синтетические. Даты публикации и отчёта заданы тестовыми часами. В [журнале](history.json) указано фактическое время UTC.

[Диалог с владельцем](dialogue.md) · [Поручение с Notion в режиме auto](notion.md) · [Облигации](bonds.pdf) · [Языковые модели](models.pdf)

## Урок о комиссиях

| Шаг | Что подтверждено |
| --- | --- |
| Задание #{first} | Два файла в одной теме, один обновляемый статус. Повтор события не создал второе задание |
| Карточки {cards} | После комиссий осталось 175,80 ₽. [Пять страниц](lesson.pdf) и [мини-тест](quiz.md) с тремя правильными ответами |
| [Черновик #{draft}](draft.png) | На тестовой доске появилась одна задача. Ссылка сохранена в [сводке](progress.txt) |
| Версия #{old} | Одобрена. После редактирования старая кнопка отклонена, старое расписание выключено |
| [Новая версия #{updated}](approved.png) | Повторно одобрена. [Текст выпуска](post.txt) совпал с одобренным. До 18:00 сообщений не было |
| Канал | Одна квитанция за {date} в 18:00 по Екатеринбургу. Повторный запуск планировщика ничего не добавил |
| [Отчёт #{week}](week.pdf) | В воскресенье в 22:00 отражены публикация и задача со ссылками |

## Собственный шлюз

Для нового адреса подходящих ключей сначала не было. Выбран локальный ключ по имени. Ошибка проверки сохранила прежнюю модель. Задание #{connection} подключило `my/chat-v1` по ручному ID. Ответ #{chat} прошёл через эту версию, профиль обложек `demo-openai` полностью совпал с исходным. Повторный /start вернул меню.

## Диалог без команд

После фразы «Пиши сам» ежедневная рассылка идей отключена. Два планировщика выдали один вопрос о цели. Ответ через Telegram сохранил цель только в этой теме. Затем бот прислал идею и позднее уточнил критерий готовности. Повторный ответ не изменил цель. В тихие часы бот промолчал. Об ошибке задания пришло одно уведомление. После «Не пиши первым» новых предложений не было.

После сохранения цели планировщик доставил идею к 09:00 без нового входящего сообщения. Нажатие «Отложить» сработало. Фраза «Дай сигнал по эфиру» вернула [тестовый график](signal.png) и [подпись](signal.txt) без заданной длительности сделки.

## Анализ проекта по событиям

В [примере диалога](review.txt) локальная модель задала вопрос по цели и предложила задачу по ответу. Владелец сохранил её в план и отклонил другую идею. Отзыв и эксперимент учитывались после включения сбора. При отсутствии полезного предложения бот промолчал. Ответ с несуществующим основанием отклонён. Память тестового проекта очищена.

## Границы доступа

Чужой первый вход, кнопка с номером задания вместо номера сообщения и устаревшее одобрение не создали событий. В соседней теме и у новой модели сводка пуста. Для урока о комиссиях файлы разобраны локально. В ручном режиме в тестовый канал попала только утверждённая карточка с подписью. Ссылки доски и канала в сводке принадлежат фикстурам.

Отдельно проверены явная передача фото и аудио эмулятору модели, повтор записи в Notion после перезапуска, повтор «В план» после перезапуска исполнителей и автоматический выпуск из ленты. После потери квитанции повторной отправки не было. Следующий выпуск прошёл после ручной сверки. Реальные публикации и торговля не выполнялись.
"""
    (OUT/"README.md").write_text(report)


def model_content(port):
    topic = 93
    for task in ("Уроки", "Посты", "Аналитика", "Речь"):
        menu = send(port, "/providers", topic)
        for label in ("Мои подключения", "1. OpenAI · demo-openai", "Назначить по умолчанию", task):
            menu = click(port, menu, label, topic=topic)
    sample = io.BytesIO()
    scan().save(sample, "PNG")
    for kind, blob, caption, expected in (("photo", sample.getvalue(), "/vision Что на фото?", "Надпись ATLAS"),
                                          ("voice", speech("раз два три"), "/transcribe", "Тестовая расшифровка")):
        upload(kind, blob)
        number = next(IDS)
        part = dict(file_id=kind, file_size=len(blob))
        update = message(number, message_thread_id=topic, caption=caption,
                         **{kind: [part] if kind == "photo" else part})
        del update["message"]["text"]
        assert post(port, update) == post(port, update) == 200
        item = result(number)
        assert expected in item[2]["text"], item[2]
        assert sql(f"SELECT count(*) FROM model_usage WHERE job_id={item[0]}") == "1"
    for i in range(2):
        number = next(IDS)
        if not i:
            album = number
        part = dict(file_id="photo", file_size=len(sample.getvalue()))
        update = message(number, message_thread_id=topic, media_group_id="photos", photo=[part])
        del update["message"]["text"]
        if i:
            update["message"]["caption"] = "/vision Сопоставь снимки"
        assert post(port, update) == 200
    assert "Оба снимка" in result(album)[2]["text"]
    table = "period,cost\nJan,100\nFeb,200\n".encode()
    upload("analysis", table)
    number = next(IDS)
    update = message(number, message_thread_id=topic, caption="/analyze Какую строку смотреть за февраль?",
                     document=dict(file_id="analysis", file_size=len(table)))
    del update["message"]["text"]
    assert post(port, update) == 200
    analyzed = result(number)[2]["text"]
    assert "Пояснение ИИ" in analyzed and "Feb" in analyzed and "200" in analyzed, analyzed
    print("handoff: isolated vision, album, cited document analysis and transcription ok", flush=True)

    number = next(IDS)
    assert post(port, message(number, text="/draw Медленная обложка", message_thread_id=topic)) == 200
    wait_for(f"SELECT count(*) FROM jobs WHERE update_id={number} AND draft_id IS NOT NULL", "1")
    draft = int(sql(f"SELECT draft_id FROM jobs WHERE update_id={number}"))
    assert post(port, {"update_id": next(IDS), "stopped_message_generation":
                       {"chat": CHAT, "message_thread_id": topic, "draft_id": draft}}) == 200
    wait_for(f"SELECT state FROM jobs WHERE update_id={number}", "cancelled")
    assert "Провайдеры" in str(send(port, "/start", topic)[2])
    assert sql(f"SELECT count(*) FROM materials m JOIN jobs j ON m.job_id=j.id WHERE update_id={number}") == "0"
    assert sql("SELECT count(*) FROM outbox o JOIN jobs j ON j.id=o.job_id WHERE "
               f"j.update_id={number} AND o.kind IN ('local.sendPhoto','local.sendMessage')") == "0"
    say(port, "/learn format cards", topic)
    for title, name, key in (("Облигации для начинающих", "bonds.pdf", "эмитент"),
                             ("Как работают языковые модели", "models.pdf", "следующий токен")):
        item = send(port, "/study "+title, topic)
        assert "1 / 5" in item[2].get("caption", ""), item[2]
        pdf = click(port, item, "Экспортировать", topic=topic)
        pages = save(pdf, name)
        assert pages.count("\f") == 5 and pages.count("?") == 3 and key in pages, pages
        quiz = click(port, pdf, "Пройти тест", topic=topic)
        assert key in quiz[2]["text"] and "Верно" in click(port, quiz, "A", topic=topic)[2]["text"]
    def sections():
        return json.loads(sql("SELECT content#>'{data,sections}' FROM lesson_views l "
                              f"JOIN memory_spaces m ON m.id=l.space_id WHERE m.topic_id={topic}"))
    before = sections()
    send(port, "Замени третий пример", topic)
    after = sections()
    assert [i for i in range(5) if before[i] != after[i]] == [2]
    assert after[2]["body"] == after[2]["quiz"]["reason"] and "Другой пример" in after[2]["body"]
    send(port, "Для новичка", topic)
    assert "простую идею" in sections()[0]["body"]
    send(port, "Короче", topic)
    assert sections()[0]["body"] == "Запомни главное."
    assert "не прошли проверку" in say(port, "/study ошибочный ответ", topic)
    clock("2031-01-03 04:00+00")
    say(port, "/timezone Asia/Yekaterinburg", topic)
    say(port, "/channel approval", topic)
    lesson = send(port, "/study Облигации для начинающих", topic)
    theory = click(port, lesson, "В редакцию", topic=topic)
    assert "эмитент" in theory[2]["caption"] and "Одобрить" not in str(theory), theory[2]
    assert "отменён" in say(port, "/post cancel", topic)
    for source in ("api", "rss"):
        feed = identifier(say(port, "/editor source https://news.example.org/"+source, topic))
        assert "разрешён" in say(port, f"/feed {feed} {source} С атрибуцией", topic)
    for option in ("example Пример редакции", "style Короткие фразы", "length 450"):
        say(port, "/editor "+option, topic)
    draft = send(port, "/post new", topic)
    assert "Что изменилось?" in draft[2].get("caption", "") and "Одобрить" in str(draft), draft[2]
    assert "уже использованы" in say(port, "/post new", topic)
    drawing = send(port, "/draw Обложка с монетами", topic)
    version = click(port, drawing, "В пост", topic=topic)
    assert sql("SELECT generated_from FROM post_versions "
               f"WHERE id={version[0]} AND root_id={draft[0]} AND state='draft'") == str(drawing[0])
    assert "обложка изменена" in say(port, "/post compare", topic)
    brief = send(port, "Сделай пост короче", topic)
    assert sql(f"SELECT count(*) FROM post_versions v JOIN post_versions p ON p.id={version[0]} "
               f"WHERE v.id={brief[0]} AND p.state='replaced' AND v.note IS NULL AND v.image=p.image "
               "AND length(v.body)<length(p.body) AND p.body LIKE '%Я бы отделил%'") == "1"
    clock("2031-01-04 04:00+00")
    say(port, "/editor style С ошибкой", topic)
    invalid = send(port, "/post new", topic)
    assert "не подтверждены" in invalid[2].get("caption", "") and "Одобрить" not in str(invalid), invalid[2]
    print("handoff: lessons and posts routed, two topics, mismatched quiz and invented number rejected", flush=True)


def automatic():
    ENV.update(EXTERNAL_WRITES="true", PUBLISH_MODE="auto")
    topic = 91
    before = len(state())
    sql("UPDATE schedules SET enabled=false WHERE enabled")
    clock("2031-02-02 03:00+00")
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        assert "сохранён" in say(port, "/timezone Asia/Yekaterinburg", topic)
        feed = identifier(say(port, "/editor source https://news.example.org/api", topic))
        assert "разрешён" in say(port, f"/feed {feed} api С атрибуцией", topic)
        assert "09:00" in say(port, "/channel time 09:00", topic)
        mode = say(port, "/channel auto", topic)
        assert all(word in mode for word in ("auto", "Asia/Yekaterinburg", "news.example.org", "Рубрики", "Лимит"))
        schedule = int(sql("SELECT id FROM schedules WHERE purpose='edition' AND enabled"))
        assert tick(clock("2031-02-02 03:59+00")) == 0
        due = clock("2031-02-02 04:00+00")
        assert tick(due) == 1 and tick(due) == 0
        receipt = result(scheduled(schedule))
        assert "https://t.me/c/" in receipt[2]["text"], receipt[2]
        assert len(state()) == before+1
        assert "пауза" in say(port, "/channel pause", topic)
        tick(clock("2031-02-03 04:00+00"))
        assert len(state()) == before+1
        assert "активен" in say(port, "/channel resume", topic)
        state(lost=True)
        due = clock("2031-02-04 04:00+00")
        assert tick(due) == 1
        lost = result(scheduled(schedule))
        assert "неизвестен" in lost[2]["text"]
        assert len(state()) == before+2
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        assert tick(due) == 0 and len(state()) == before+2
        message_id = state()[-1]["message_id"]
        confirmed = say(port, f"/post verify {lost[0]} {message_id}", topic)
        assert "вручную" in confirmed and "Квитанции Telegram нет" in confirmed
        assert sql(f"SELECT confirmed_by IS NOT NULL FROM channel_deliveries WHERE version_id={lost[0]}") == "t"
        assert tick(clock("2031-02-05 04:00+00")) == 1
        assert "https://t.me/c/" in result(scheduled(schedule))[2]["text"]
        assert len(state()) == before+3
    print("handoff: A06 A07 explicit auto, pause, duplicate tick, lost receipt, restart and reconciliation ok", flush=True)


def assign_content_models(port):
    for task in ("Посты", "Обложки"):
        menu = send(port, "/providers")
        for label in ("Мои подключения", "1. OpenAI · demo-openai", "Назначить по умолчанию", task):
            menu = click(port, menu, label)


def partial(port):
    say(port, "/service notion off")
    missing = send(port, NOTION)
    assert "назначь модель для обложек" in missing[2]["caption"], missing[2]
    assert sql(f"SELECT count(*) FROM post_versions WHERE root_id={missing[0]}") == "0"
    assert sql(f"SELECT count(*) FROM model_usage WHERE job_id={missing[0]}") == "0"
    assign_content_models(port)
    item = send(port, NOTION)
    assert "ждёт одобрения" in item[2]["caption"] and "/retry_board" in item[2]["caption"], item[2]
    assert sql(f"SELECT count(*) FROM work_items WHERE job_id={item[0]}") == "0"
    assert sql(f"SELECT count(*) FROM post_versions WHERE id={item[0]} AND note IS NULL "
               "AND body LIKE 'Что изменилось?%175,80%' AND octet_length(image)>8") == "1"
    assert sql(f"SELECT count(*) FROM model_usage WHERE job_id={item[0]} AND input_tokens>0") == "1"
    say(port, "/service notion on")
    return item[0]


def main():
    ENV.update(TELEGRAM_TRANSPORT="fixture", EXTERNAL_WRITES="false", PUBLISH_MODE="draft", TRADING_MODE="off")
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        setup(port)
    ENV.update(EXTERNAL_WRITES="true", PUBLISH_MODE="approval")
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        summary = edition(port)
        work = partial(port)
    with gateway(GATEWAY, ENV) as port, ExitStack() as workers:
        def restart_workers():
            workers.close()
            workers.enter_context(worker())
            workers.enter_context(worker("--fast"))

        restart_workers()
        assert "notion.so/" in say(port, f"/retry_board {work}")
        assert "уже создана" in say(port, f"/retry_board {work}")
        assert sql(f"SELECT count(*) FROM post_versions WHERE root_id={work} AND state='draft'") == "1"
        assert sql(f"SELECT count(*) FROM work_items WHERE job_id={work} AND remote_id IS NOT NULL") == "1"
        print("handoff: A10 restart and retry only Notion, draft retained", flush=True)
        jobs = own_gateway(port)
        conversation(port)
        event_initiative(port)
        project_analysis(port, restart_workers)
        model_content(port)
    automatic()
    evidence(summary, jobs)


if __name__ == "__main__":
    main()
