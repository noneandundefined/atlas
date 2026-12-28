"""Passive channel intake and scoped style examples, on the local Bot API only."""
from io import BytesIO
import time

from PIL import Image

from attachments import upload
from channel import state
from integration import BOT, ENV, callback, message, post, reply_for, sql, worker
from office_tests import media
from planning import press, send
import report_sources


def run(port):
    topic, channel = 6091, -1004321123498
    assert ENV.get("ATLAS_TEST_ASSISTANT") == "1"
    scope = "(SELECT memory_id FROM updates WHERE update_id=97800)"
    count = f"SELECT count(*) FROM channel_examples WHERE space_id={scope}"

    def forward(n, text, origin=channel):
        source = dict(type="channel", message_id=71, date=1600000000, chat=dict(type="channel", id=origin))
        event = message(n, forward_origin=source, message_thread_id=topic, text=text)
        assert post(port, event) == post(port, event) == 200
        assert sql(f"SELECT event ?| ARRAY['text','channel_sample','file_id'] FROM updates WHERE update_id={n}") == "f"
        return reply_for(n)[1]["text"]

    def ask(n, text):
        return send(port, n, text, topic)

    with worker(), worker("--fast"):
        assert "Перешли" in ask(97800, "/channel connect")
        assert "Канал подключён" in forward(97801, "Только привязка")
        forward(97801, "Только привязка")
        assert "Публикаций — 0" in press(port, 97801, 97802, "📚 Память канала", topic)
        assert "памяти канала" in forward(97803, "Резерв\n\nКогда он нужен?")
        assert "памяти канала" in forward(97804, "Резерв\n\nКогда он нужен?")
        assert sql(count) == "1"
        assert "не менялись" in forward(97805, "Чужой текст", channel-1)
    stream = BytesIO()
    Image.new("RGB", (480, 270), (37, 73, 133)).save(stream, "PNG")
    upload("channel_palette", stream.getvalue())
    now = int(time.time())
    article = dict(chat=dict(type="channel", id=channel), message_id=72, date=now, caption="Старая подпись",
                   caption_entities=[dict(type="bold", offset=0, length=11)],
                   photo=[dict(width=480, height=270, file_id="channel_palette")])
    update = dict(update_id=97806, channel_post=article)
    edited = dict(update_id=97807, edited_channel_post=dict(article, edit_date=now+1,
                  caption="Ликвидность\n\nЧто определяет цену?"))
    for event in (update, edited, edited, update):
        assert post(port, event) == 200
    for n, change in enumerate((dict(caption="/forget"), dict(chat=dict(type="channel", id=channel-1)),
                                dict(caption="Bearer fixture"), dict(has_protected_content=True)), 97808):
        assert post(port, dict(update_id=n, channel_post=dict(article, message_id=n, **change))) == 200
    assert sql(count) == "2"
    assert sql("SELECT count(*) FROM updates WHERE update_id BETWEEN 97806 AND 97811") == "0"

    with worker(), worker("--fast"):
        report_sources.run(port, topic)
        assert "Публикаций — 2, с фото — 1" in ask(97812, "/channel memory")
        assert "лестницу" in ask(97813, "Найди свежие идеи для моего канала")
        assert sql(f"SELECT count(*) FROM channel_examples WHERE space_id={scope} AND visual LIKE '%#254985%'") == "1"
        assert "нет примеров" in send(port, 97814, "Разбери чужие публикации", topic + 1)
        parent = {"message_id": reply_for(97813)[0], "from": {"id": BOT, "is_bot": True}}
        assert post(port, message(97828, text="Сделай пост в канал об этом", message_thread_id=topic,
                                  reply_to_message=parent)) == 200
        assert "**Лестница облигаций**" in reply_for(97828)[1]["text"]
        assert post(port, message(97815, text="Пост с фото в стиле канала о купонах", message_thread_id=topic)) == 200
        job, image = media(97815)
        assert "Купоны" in image["caption"] and "\n\n" in image["caption"] and "Ликвидность" not in image["caption"]
        assert sql(f"SELECT has_image AND version_root IS NULL FROM dialogue_posts WHERE job_id={job}") == "t"
        assert "с подтверждением" in ask(97820, "/channel approval")
        long_text = ask(97816, "Большой пост в стиле канала о купонах")
        assert len(long_text) > 1600 and "Купоны" in long_text and "Резерв" not in long_text
        assert sql(f"SELECT count(*) FROM channel_deliveries WHERE channel_id={channel}") == "0"
        before = len(state())
        preview = press(port, 97816, 97821, "В редакцию", topic)
        assert "Текст без фото" in preview and "Купоны" in preview and len(preview) > 1600
        assert len(state()) == before
        assert "подтверждена" in press(port, 97821, 97822, "Одобрить", topic)
        article = state()[-1]
        assert "Купоны" in article["text"] and "**" not in article["text"] and len(article["text"]) > 1600
        assert article["entities"][0]["type"] == "bold"
        assert sql("SELECT e.state FROM external_operations e JOIN jobs j ON e.job_id=j.id "
                   "WHERE j.update_id=97822 AND operation='channel.sendMessage'") == "simulated"
        assert sql(count) == "3"
        assert post(port, message(97823, text="/post edit **Выплата купона**\n\nКак часто бывает?", message_thread_id=topic,
                                  reply_to_message={"message_id": job})) == 200
        scheduled_job, preview = media(97823)
        assert "Выплата купона" in preview["caption"]
        caption = "**Выплата купона**\n\nКак часто бывает?" + " Абзац." * 138
        assert post(port, message(97825, text="/post edit " + caption, message_thread_id=topic,
                                  reply_to_message={"message_id": scheduled_job})) == 200
        review_job, preview = media(97825)
        assert preview["caption"] == "Демо · " + caption and len(preview["caption"]) <= 1024
        rows = preview["reply_markup"]["inline_keyboard"]
        token = next(b["callback_data"] for row in rows for b in row if b["text"] == "Сверить канал и время")
        assert post(port, callback(97826, token, review_job, topic)) == 200
        details = reply_for(97826)[1]["text"]
        expected_time = sql("SELECT to_char(v.release_at AT TIME ZONE z.zone,'YYYY-MM-DD HH24:MI')||' '||z.zone "
                            "FROM post_versions v JOIN memory_spaces m ON m.id=v.space_id "
                            f"JOIN schedule_settings z USING(bot_id,owner_id) WHERE v.id={review_job}")
        assert expected_time and expected_time in details, expected_time
        assert caption in details and str(channel) in details
        assert len(state()) == before + 1
        assert "подтверждена" in press(port, 97826, 97827, "Одобрить", topic)
        assert len(state()) == before + 2
        assert state()[-1]["caption"] == "Демо · " + caption.replace("**", "")
        assert state()[-1]["caption_entities"][0]["type"] == "bold"
        for n in range(97830, 97839):
            photo = dict(chat=dict(type="channel", id=channel), message_id=n, date=now+5,
                         photo=[dict(width=480, height=270, file_id="channel_palette")])
            assert post(port, dict(update_id=n, channel_post=photo)) == 200
        archive = f"channel_examples_context({scope},'Найди идеи по каналу')"
        assert sql(f"SELECT {archive}->>'with_photos'") == "10"
        assert sql(f"SELECT jsonb_array_length({archive}->'examples')") == "4"
        assert "очищен" in ask(97817, "/channel memory clear")
        forward(97803, "Резерв\n\nКогда он нужен?")
        assert sql(count) == "0"
        assert "памяти канала" in forward(97818, "Резерв")
        assert sql(count) == "1"
        assert "Канал отключён" in ask(97819, "/channel disconnect")
        assert sql(count) == "0"
    print("Channel memory: passive intake, edit order, forwards, scope, thumbnail, styled article, single delivery, clear ok")
