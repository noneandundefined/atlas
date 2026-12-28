"""Private photo questions go straight to the isolated vision fixture."""
from contextlib import contextmanager
from io import BytesIO
import json
from urllib.request import urlopen

from PIL import Image, ImageDraw

from attachments import scan, upload
from integration import BOT, ENV, OWNER, message, post, reply_for, sql, worker
from office_tests import media
from planning import press, send

TOPIC = 6097
QUESTION = "куда пойдет цена твои предположения"


@contextmanager
def vision_route():
    # The standard wizard creates this fixture profile. The longer suite
    # restores it for cover images after testing the provider lifecycle.
    scope = f"bot_id={BOT} AND owner_id={OWNER}"
    previous = sql(f"SELECT profile_id FROM provider_routes WHERE {scope} AND task='analytics'")
    profile = sql(f"""SELECT id FROM provider_profiles WHERE {scope} AND enabled
                   AND settings->>'model'='demo-openai' AND settings->>'protocol'='responses'
                   AND settings#>>'{{capabilities,vision}}'='true' ORDER BY created_at DESC LIMIT 1""")
    assert profile

    def assign(identifier):
        sql(f"""INSERT INTO provider_routes VALUES({BOT},{OWNER},'analytics','{identifier}')
                ON CONFLICT (bot_id,owner_id,task) DO UPDATE SET profile_id=excluded.profile_id""")

    assign(profile)
    try:
        yield
    finally:
        if previous:
            assign(previous)
        else:
            sql(f"DELETE FROM provider_routes WHERE {scope} AND task='analytics'")


def attachment_calls():
    with urlopen("http://emulator:8090/fixtures/attachment-calls", timeout=4) as response:
        return json.load(response)


def run(port):
    assert ENV.get("ATLAS_TEST_ASSISTANT") == "1"
    assert ENV["PGHOST"] == "db" and ENV["PGDATABASE"] == "atlas_test"
    assert ENV.get("ATLAS_PROVIDER_TRANSPORT") != "direct" and ENV.get("TELEGRAM_TRANSPORT") != "direct"
    chart = Image.new("RGB", (1200, 640), "white")
    chart.paste(scan())
    draw = ImageDraw.Draw(chart)
    draw.line([(40, 590), (320, 420), (580, 510), (900, 245), (1160, 355)], fill="navy", width=4)
    raw = BytesIO()
    chart.save(raw, "PNG")
    upload("price_chart", raw.getvalue())
    small = BytesIO()
    Image.new("RGB", (480, 270), "navy").save(small, "PNG")
    upload("invalid_reference", small.getvalue())
    note = "Встреча состоится в пятницу в 16 часов.".encode()
    upload("meeting_note", note)

    photo = dict(file_id="price_chart", file_size=raw.tell(), width=chart.width, height=chart.height)
    document = dict(file_id="price_chart", file_size=raw.tell(), file_name="chart.png", mime_type="image/png")

    def attachment(number, **fields):
        event = message(number, message_thread_id=TOPIC, **fields)
        del event["message"]["text"]
        return event

    def inspect(events, expected):
        before = attachment_calls()
        for event in events:
            assert post(port, event) == post(port, event) == 200
        job, view = reply_for(events[0]["update_id"])
        assert view["chat_id"] == OWNER and view["message_thread_id"] == TOPIC
        assert expected in view["text"]
        assert not any(word in view["text"] for word in ("2026", "OCR", "Извлечено", "/vision"))
        assert not view.get("reply_markup", {}).get("inline_keyboard")
        assert sql(f"SELECT count(*) FROM buttons WHERE job_id={job}") == "0"
        assert sql(f"SELECT count(*) FROM model_usage WHERE job_id={job}") == "1"
        assert post(port, events[0]) == 200
        assert attachment_calls() == before + 1

    with vision_route(), worker(), worker("--fast"):
        start = attachment_calls()
        foreign = attachment(97900, photo=[photo], caption=QUESTION)
        foreign["message"]["from"] = {"id": OWNER+1, "is_bot": False}
        assert post(port, foreign) == 200
        assert sql(f"SELECT count(*) FROM updates WHERE bot_id={BOT} AND update_id=97900") == "0"
        assert attachment_calls() == start

        original = attachment(97901, photo=[photo], caption=QUESTION)
        inspect([original], "На графике виден откат")
        inspect([attachment(97902, document=document, caption=QUESTION)], "На графике виден откат")
        album = [attachment(97903, photo=[photo], media_group_id="charts"),
                 attachment(97904, photo=[photo], media_group_id="charts", caption="Сопоставь снимки")]
        inspect(album, "Оба снимка читаются")
        assert sql(f"SELECT reason FROM jobs WHERE bot_id={BOT} AND update_id=97904") == "album_joined"
        inspect([attachment(97905, photo=[photo])], "На графике после подъёма виден откат")
        text = dict(file_id="meeting_note", file_size=len(note), file_name="meeting.txt", mime_type="text/plain")
        inspect([attachment(97906, document=text, caption="Когда встреча?")], "на пятницу в 16 часов")
        # A Telegram document album can carry a chart PNG alongside a text file.
        mixed = [attachment(97907, document=document, media_group_id="meeting"),
                 attachment(97908, document=text, media_group_id="meeting", caption="Что на графике и когда встреча?")]
        inspect(mixed, "На графике откат, встреча в пятницу в 16 часов")
        assert sql(f"SELECT reason FROM jobs WHERE bot_id={BOT} AND update_id=97908") == "album_joined"

        style = dict(heading="market", paragraphs="separate", emphasis="selective",
                     sources="footer", cover="editorial_photo")
        requested = "вот в таком стиле должен быть пост"
        sample = attachment(97911, photo=[photo], caption=requested)
        assert post(port, sample) == post(port, sample) == 200
        job, view = reply_for(97911)
        assert "Оформление сохранено" in view["text"] and "market" not in view["text"]
        row = f"SELECT style FROM channel_style_references WHERE job_id={job}"
        assert json.loads(sql(row)) == style
        layout = f"SELECT channel_layout(space_id)->'reference' FROM channel_style_references WHERE job_id={job}"
        assert json.loads(sql(layout)) == style
        assert sql(f"SELECT count(*) FROM model_usage WHERE job_id={job}") == "1"
        invalid = attachment(97912, photo=[dict(photo, file_id="invalid_reference", file_size=small.tell(),
                                               width=480, height=270)], caption="Запомни этот стиль постов")
        assert post(port, invalid) == 200
        assert "Не удалось сохранить" in reply_for(97912)[1]["text"]
        assert json.loads(sql(row)) == style

        draft = "Напиши пост в канал о купонных выплатах"
        assert post(port, message(97913, text=draft, message_thread_id=TOPIC)) == 200
        job, view = reply_for(97913)
        body = sql(f"SELECT body FROM dialogue_posts WHERE job_id={job}")
        assert body.startswith("**Важное на рынке**\n\n**Купонные выплаты**") and len(body) > 1600
        assert "В редакцию" in str(view["reply_markup"]) and "Coinbase" not in body
        assert post(port, message(97914, text=draft, message_thread_id=TOPIC+1)) == 200
        assert "Важное на рынке" not in reply_for(97914)[1]["text"]
        assert post(port, message(97915, text="Напиши пост с фото в канал о купонных выплатах",
                                  message_thread_id=TOPIC)) == 200
        job, view = media(97915)
        assert view["caption"].startswith("**Важное на рынке**\n\nКак купоны")
        assert sql(f"SELECT has_image FROM dialogue_posts WHERE job_id={job}") == "t"

        send(port, 97909, "/forget", TOPIC)
        assert "очищена" in press(port, 97909, 97910, "Очистить память", TOPIC)
        assert post(port, original) == 200
        assert sql(f"SELECT count(*) FROM updates WHERE bot_id={BOT} AND update_id BETWEEN 97901 AND 97908 "
                   "AND event ?| ARRAY['text','file_id','file_name']") == "0"
        assert sql("SELECT count(*) FROM materials m JOIN jobs j ON j.id=m.job_id "
                   f"WHERE j.bot_id={BOT} AND j.update_id BETWEEN 97901 AND 97908") == "0"
        assert attachment_calls() == start + 8
        assert not sql(row)
    print("Attachments: 1200 px photo, PNG, photo and mixed albums, no caption, text, owner, replay and clear ok",
          flush=True)
