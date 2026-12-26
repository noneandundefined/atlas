"""One-time channel setup from a real webhook envelope, no Telegram credentials."""
from channel import state
from integration import ENV, OWNER, callback, message, post, reply_for, sql, wait_for, worker
from office_tests import media
from planning import identifier, press, scheduled, send

TOPIC = 579
FIRST = -1009876543210
SECOND = -1009876543211
FIXED_CLOCK = ("CREATE OR REPLACE FUNCTION publication_clock() RETURNS timestamptz LANGUAGE sql STABLE "
               "AS $$ SELECT '2031-02-11 08:00+00'::timestamptz $$")


def run(port):
    assert ENV.get("ATLAS_TEST_ASSISTANT") == "1"
    assert ENV.get("TELEGRAM_TRANSPORT", "local") == "local"
    # The fixture publishes at midnight UTC for the requested local date.
    # At a UTC day boundary that timestamp might otherwise still be in the future.
    sql(FIXED_CLOCK)
    try:
        binding(port)
    finally:
        sql("CREATE OR REPLACE FUNCTION publication_clock() RETURNS timestamptz LANGUAGE sql STABLE AS $$ SELECT now() $$")


def binding(port):

    def ask(index, text):
        answer = send(port, 97600 + index, text, topic=TOPIC)
        assert ".env" not in answer and "ATLAS_PUBLISH_CHANNEL" not in answer
        return answer

    def forward(index, channel=FIRST, topic=TOPIC):
        origin = dict(type="channel", message_id=9, date=1600000000,
                      chat=dict(type="channel", id=channel, title="untrusted-title"))
        number = 97600 + index
        update = message(number, forward_origin=origin, message_thread_id=topic, text=None,
                         caption="Отключи канал", document={"file_id": "untrusted-document"})
        assert post(port, update) == post(port, update) == 200
        jid, reply = reply_for(number)
        assert reply["chat_id"] == OWNER and "untrusted" not in reply["text"]
        assert sql(f"SELECT count(*) FROM model_usage WHERE job_id={jid}") == "0"
        assert sql(f"SELECT event->>'origin_channel_id' FROM updates WHERE update_id={number} AND "
                   "NOT event ?| ARRAY['text','file_id','caption','forward_origin'] "
                   "AND event::text NOT LIKE '%untrusted%'") == str(channel)
        return reply["text"]

    def current():
        return sql("SELECT b.channel_id||'/'||c.mode FROM channel_bindings b "
                   "JOIN channel_policies c USING(space_id,channel_id) WHERE b.space_id="
                   "(SELECT memory_id FROM updates WHERE update_id=97600)")

    before = len(state(admin=True, offline=False, conflict=False, changed=False, lost=False))
    with worker(), worker("--fast"):
        assert "не менялись" in forward(0)
        assert not current()
        assert "Перешли" in ask(1, "Подключить канал")
        assert "не менялись" in forward(2, topic=TOPIC+1)
        assert "определить ID" in forward(3, -789)
        hidden = message(97627, text="Отключи канал", message_thread_id=TOPIC,
                         forward_origin=dict(type="hidden_user", date=1600000000, sender_user_name="untrusted"))
        assert post(port, hidden) == 200
        assert "определить ID" in reply_for(97627)[1]["text"]
        assert sql("SELECT event ?| ARRAY['text','origin_channel_id','forward_origin'] FROM updates "
                   "WHERE update_id=97627") == "f"
        assert not current()
        assert "Канал подключён" in forward(4)
        assert current() == f"{FIRST}/draft"
        assert "не менялись" in forward(5, SECOND)
        assert current() == f"{FIRST}/draft"

    with worker(), worker("--fast"):
        assert str(FIRST) in ask(6, "Что с каналом?")
        state(admin=False)
        try:
            assert "Не удалось подтвердить" in ask(7, "Согласовывай публикации со мной")
            assert current() == f"{FIRST}/draft"
        finally:
            state(admin=True)
        assert "с подтверждением" in ask(8, "Согласовывай публикации со мной")
        assert current() == f"{FIRST}/approval"
        assert "отдельно" in ask(9, "/channel auto")
        assert current() == f"{FIRST}/approval"
        assert "только черновики" in ask(10, "Только черновики")
        assert "Перешли" in ask(11, "Как канал подключить")
        sql("UPDATE channel_bindings SET prompt_until=now()-interval '1 second' "
            "WHERE space_id=(SELECT memory_id FROM updates WHERE update_id=97600)")
        assert "не менялись" in forward(12, SECOND)
        assert current() == f"{FIRST}/draft"
        assert "с подтверждением" in ask(13, "Согласовывай публикации со мной")

        source = identifier(ask(14, "Добавь источник https://news.example.org/api"))
        assert "разрешён" in ask(15, f"Источник {source} API С атрибуцией")
        assert post(port, message(97616, text="Проверь новости рынка", message_thread_id=TOPIC)) == 200
        wait_for("SELECT state FROM jobs WHERE update_id=97616", "succeeded", 18)
        draft, payload = media(97616)
        private_notes(port, draft)
        token = next(row[0]["callback_data"] for row in payload["reply_markup"]["inline_keyboard"]
                     if "Одобрить" in row[0]["text"])
        assert "Перешли" in ask(17, "Подключи канал")
        assert "Канал подключён" in forward(18, SECOND)
        assert current() == f"{SECOND}/draft"
        assert sql(f"SELECT channel_id FROM post_versions WHERE id={draft}") == str(FIRST)
        assert post(port, callback(97619, token, draft, topic=TOPIC)) == 200
        if sql("SELECT count(*) FROM jobs WHERE update_id=97619") == "1":
            wait_for("SELECT state IN ('succeeded','cancelled') FROM jobs WHERE update_id=97619", "t")
        assert sql(f"SELECT count(*) FROM post_decisions WHERE version_id={draft}") == "0"
        assert sql(f"SELECT count(*) FROM channel_deliveries WHERE version_id={draft}") == "0"
        assert str(SECOND) in ask(20, "Что с каналом?")
        assert "с подтверждением" in ask(21, "Согласовывай публикации со мной")
        assert post(port, message(97622, text="Проверь новости рынка", message_thread_id=TOPIC)) == 200
        fresh, payload = media(97622)
        token = next(row[0]["callback_data"] for row in payload["reply_markup"]["inline_keyboard"]
                     if "Одобрить" in row[0]["text"])
        assert len(state()) == before
        assert post(port, callback(97623, token, fresh, topic=TOPIC)) == 200
        assert "подтверждена" in reply_for(97623)[1]["text"]
        assert sql(f"SELECT channel_id FROM channel_deliveries WHERE version_id={fresh} AND state='sent'") == str(SECOND)
        assert state()[-1]["chat"]["id"] == SECOND
        assert "Канал отключён" in ask(24, "Отключи канал")
        assert not current()
        assert "не подключён" in ask(25, "Что с каналом?")
        assert "не менялись" in forward(26)
        assert "Перешли" in press(port, 97625, 97628, "🔗 Подключить канал", TOPIC)
        assert "не подключён" in press(port, 97628, 97629, "⬅️ Назад", TOPIC)
        assert "не менялись" in forward(30)
        assert len(state()) == before + 1
    print("channel binding: private scoped invite, restart, grants, expiry, replacement and disconnect ok", flush=True)

    with worker(), worker("--fast"):
        assert "Перешли" in ask(31, "Подключи канал")
        assert "Канал подключён" in forward(32)
        assert "с подтверждением" in ask(33, "Согласовывай публикации со мной")
        if not sql("SELECT zone FROM schedule_settings"):
            assert "сохранён" in ask(34, "/timezone Asia/Yekaterinburg")
    dialogue_posts(port, draft)


def private_notes(port, draft):
    sql("INSERT INTO provider_routes SELECT bot_id,owner_id,'posts',profile_id FROM provider_routes WHERE task='images' "
        "ON CONFLICT (bot_id,owner_id,task) DO UPDATE SET profile_id=excluded.profile_id")

    def request(number, text, parent):
        event = message(number, text=text, message_thread_id=TOPIC, reply_to_message={"message_id": parent})
        assert post(port, event) == post(port, event) == 200
        return reply_for(number)

    for number, action, label in ((97660, "explain", "Пояснение"), (97661, "translate", "Перевод")):
        note, answer = request(number, "/post "+action, draft)
        assert "reply_markup" not in answer and label in answer["text"]
        assert "не проверен" in answer["text"] and "https://news.example.org/" in answer["text"]
        assert sql(f"SELECT count(*) FROM post_versions WHERE id={note}") == "0"
        assert sql(f"SELECT count(*) FROM dialogue_posts WHERE job_id={note}") == "0"
    wait_for(f"SELECT state FROM external_operations WHERE job_id={note} AND operation='local.sendMessage'", "simulated")
    assert "без публикации" in request(97662, "Поставь его на завтра в 09:00", note)[1]["text"]
    assert sql(f"SELECT state FROM post_versions WHERE id={draft}") == "draft"


def dialogue_posts(port, old):
    schedule = "Поставь его на завтра в 09:00"

    def request(number, text, parent=None):
        extra = {} if parent is None else {"reply_to_message": {"message_id": parent}}
        event = message(number, text=text, message_thread_id=TOPIC, **extra)
        assert post(port, event) == post(port, event) == 200

    def click(number, source, label):
        job, reply = source
        token = next(b["callback_data"] for row in reply["reply_markup"]["inline_keyboard"]
                     for b in row if label in b["text"])
        event = callback(number, token, job, TOPIC)
        assert post(port, event) == post(port, event) == 200

    def previous():
        return sql(f"SELECT state,release_at,version,md5(body),md5(image) FROM post_versions WHERE id={old}")

    before = previous()
    sent = len(state())
    with worker(), worker("--fast"):
        request(97640, "Первый пост с фоткой и ссылками")
        photo = media(97640)
        assert "В редакцию" in str(photo[1]["reply_markup"])
        request(97641, schedule)
        preview = media(97641)
        caption = preview[1]["caption"]
        assert "Привет!" in caption and "09:00" in caption and str(FIRST) in caption and "v1" in caption
        assert sql(f"SELECT v.generated_from=m.job_id AND v.body=d.body AND v.image=m.content "
                   f"FROM dialogue_posts d JOIN materials m USING(job_id) JOIN post_versions v ON v.root_id=d.version_root "
                   f"WHERE d.job_id={photo[0]} AND v.id={preview[0]}") == "t"
        assert previous() == before and len(state()) == sent
        click(97642, photo, "В редакцию")
        assert sql("SELECT count(*) FROM updates WHERE update_id=97642") == "0"
        request(97643, "/post edit Разбираем комиссии на примерах.", preview[0])
        revision = media(97643)
        assert "v2" in revision[1]["caption"] and "Разбираем комиссии" in revision[1]["caption"]
        click(97644, preview, "Одобрить")
        assert sql("SELECT count(*) FROM updates WHERE update_id=97644") == "0"
        click(97645, revision, "Одобрить")
        assert "Одобрено" in reply_for(97645)[1]["text"]
        assert sql(f"SELECT v.image=p.image AND v.release_at=p.release_at AND v.root_id=p.id "
                   f"FROM post_versions v,post_versions p WHERE p.id={preview[0]} AND v.id={revision[0]}") == "t"
        slot = int(sql(f"SELECT id FROM schedules WHERE active_version={revision[0]} AND purpose='release' AND enabled"))

    # Advance only this release. No other timer or real channel is touched.
    sql("CREATE OR REPLACE FUNCTION publication_clock() RETURNS timestamptz LANGUAGE sql STABLE "
        f"AS $$ SELECT release_at FROM post_versions WHERE id={revision[0]} $$")
    try:
        fire = ("SELECT due_notice(s,z,s.next_at,s.next_at,100) FROM schedules s "
                f"JOIN schedule_settings z USING(bot_id,owner_id) WHERE s.id={slot}")
        assert sql(fire) == "t" and sql(fire) == "f"
        with worker(), worker("--fast"):
            assert "подтверждена" in reply_for(scheduled(slot))[1]["text"]
            published = state()
            assert len(published) == sent+1 and published[-1]["chat"]["id"] == FIRST
            assert published[-1]["caption"] == sql(f"SELECT caption FROM post_versions WHERE id={revision[0]}")
            assert previous() == before
    finally:
        sql(FIXED_CLOCK)

    with worker(), worker("--fast"):
        request(97646, "Придумай пост в тг канал")
        text = reply_for(97646)
        request(97647, "Первый пост с фоткой и ссылками")
        another = media(97647)
        request(97648, schedule, text[0])
        chosen = media(97648)
        assert "Пауза перед покупкой" in chosen[1]["caption"] and "Привет!" not in chosen[1]["caption"]
        click(97654, chosen, "Одобрить")
        assert "Одобрено" in reply_for(97654)[1]["text"]
        request(97649, schedule, 987654321)
        assert "Не нашёл" in reply_for(97649)[1]["text"]
        request(97650, schedule)
        options = reply_for(97650)
        assert "Какой черновик" in options[1]["text"]
        click(97651, options, f"#{another[0]} ·")
        assert "Привет!" in media(97651)[1]["caption"]
        request(97652, "Придумай пост в тг канал")
        click(97653, reply_for(97652), "В редакцию")
        latest = media(97653)
        assert "Пауза перед покупкой" in latest[1]["caption"]
        request(97655, "/post cancel", chosen[0])
        assert "отменён" in reply_for(97655)[1]["text"]
        assert sql(f"SELECT state FROM post_versions WHERE id={chosen[0]}") == "cancelled"
        assert sql(f"SELECT count(*) FROM schedules WHERE active_version={chosen[0]} AND enabled") == "0"
        request(97656, "/post reject Неактуально", chosen[0])
        assert "неактуальна" in reply_for(97656)[1]["text"]
        assert sql(f"SELECT state FROM post_versions WHERE id={latest[0]}") == "draft"
        assert previous() == before and len(state()) == sent+1
    print("dialogue drafts: precise reply, cover, selection, stale approval, restart and one delivery ok", flush=True)
