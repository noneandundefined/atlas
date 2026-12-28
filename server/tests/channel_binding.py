"""One-time channel setup from a real webhook envelope, no Telegram credentials."""
from channel import state
from integration import ENV, OWNER, callback, message, post, reply_for, sql, wait_for, worker
from office_tests import media
from planning import identifier, press, scheduled, send, tick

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
        daily_edition(port)
        manual_text_edition(port)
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


def daily_edition(port):
    topic, channel = TOPIC + 2, -1009876543212
    before = len(state())

    def ask(number, command):
        return send(port, number, command, topic)

    def choose(number, source, label):
        job, view = source
        token = next(b["callback_data"] for row in view["reply_markup"]["inline_keyboard"]
                     for b in row if b["text"] == label)
        event = callback(number, token, job, topic)
        assert post(port, event) == post(port, event) == 200

    with worker(), worker("--fast"):
        assert "Перешли" in ask(97670, "/channel connect")
        origin = dict(type="channel", message_id=11, date=1600000000, chat=dict(type="channel", id=channel))
        assert post(port, message(97671, forward_origin=origin, message_thread_id=topic)) == 200
        assert "Канал подключён" in reply_for(97671)[1]["text"]
        source = identifier(ask(97672, "/editor source https://news.example.org/api"))
        assert "разрешён" in ask(97673, f"/feed {source} api С атрибуцией")
        assert "с подтверждением" in ask(97674, "/channel approval")
        slot = sql("SELECT to_char((publication_clock()+interval '10 minutes') AT TIME ZONE zone,'HH24:MI') "
                   "FROM schedule_settings")
        assert slot in ask(97675, "/channel time " + slot)
        scope = "(SELECT memory_id FROM updates WHERE update_id=97675)"
        sql("INSERT INTO channel_style_references(space_id,job_id,style) "
            f"SELECT {scope},id,'{{\"heading\":\"market\",\"paragraphs\":\"separate\",\"emphasis\":\"selective\","
            "\"sources\":\"footer\",\"cover\":\"illustration\"}' FROM jobs WHERE update_id=97671")
        schedule = int(sql(f"SELECT schedule_id FROM channel_policies WHERE space_id={scope}"))
        next_time = sql(f"SELECT next_at FROM schedules WHERE id={schedule}")
        sql("CREATE OR REPLACE FUNCTION publication_clock() RETURNS timestamptz LANGUAGE sql STABLE "
            f"AS $$ SELECT '{next_time}'::timestamptz $$")
        tick(next_time)
        tick(next_time)
        assert sql(f"SELECT count(*) FROM schedule_runs WHERE schedule_id={schedule}") == "1"
        notification = reply_for(scheduled(schedule))
        job, payload = notification
        assert payload["chat_id"] == OWNER and payload["message_thread_id"] == topic
        assert all(value in payload["text"] for value in ("Рыночный черновик", "Важное на рынке", " UTC",
                                                          "https://news.example.org/event/"))
        assert "Одобрить" not in str(payload)
        assert len(state()) == before
        assert sql(f"SELECT origin||'|'||state||'|'||theme FROM post_versions WHERE id={job}") == "daily|draft|illustration"
        assert sql(f"SELECT count(*) FROM model_usage WHERE job_id={job}") == "0"
        choose(97676, notification, "В редакцию")
        preview = media(97676)
        assert "Одобрить" in str(preview[1]["reply_markup"])
        assert "**Важное на рынке**" in preview[1]["caption"] and len(state()) == before
        assert post(port, message(97679, text="/post cover cover", message_thread_id=topic)) == 200
        preview = media(97679)
        revised = preview[0]
        assert "👍 Чаще так" in str(preview[1]["reply_markup"])
        assert sql(f"SELECT (desk_trial(v)).job_id FROM post_versions v WHERE id={revised}") == str(job)
        assert sql(f"SELECT post_preview(v,true)::text LIKE '%Одобрить%' FROM "
                   f"(SELECT jsonb_populate_record(p,jsonb_build_object('release_at',"
                   f"publication_clock()-interval '16 minutes')) v FROM post_versions p WHERE p.id={revised}) s") == "f"
        assert sql(f"SELECT version,body=(SELECT body FROM post_versions WHERE id={job}),send_format "
                   f"FROM post_versions WHERE id={revised}") == "2|t|caption"
        assert sql(f"SELECT state FROM post_versions WHERE id={job}") == "replaced"
        choose(97677, preview, "Одобрить")
        assert "подтверждена" in reply_for(97677)[1]["text"]
        assert len(state()) == before+1 and state()[-1]["chat"]["id"] == channel
        outgoing = state()[-1]
        assert outgoing["caption"].startswith("Демо · Важное на рынке\n\n")
        assert "**" not in outgoing["caption"]
        assert outgoing["caption_entities"][0] == dict(type="bold", offset=len("Демо · "),
                                                        length=len("Важное на рынке"))
        assert sql(f"SELECT public_payload->>'format' FROM post_versions WHERE id={revised}") == "caption"
        assert sql(f"SELECT sum(likes) FROM ranked_voices({scope})") == "1"
        assert sql(f"SELECT automatic FROM post_decisions WHERE version_id={revised}") == "f"
        assert sql(f"SELECT count(*) FROM channel_deliveries WHERE version_id={revised} AND state='sent'") == "1"
        # Exercise default-source admission without switching the fixture
        # transport or letting a worker see the simulated live binding.
        commands = f"""
            BEGIN;
            UPDATE channel_bindings SET direct=true WHERE space_id={scope};
            DELETE FROM editorial_materials WHERE space_id={scope} AND kind='source';
            SELECT seed_editorial_source(c,{job},publication_clock()) FROM channel_policies c WHERE space_id={scope};
            SELECT content FROM editorial_materials WHERE space_id={scope} AND kind='source';
            DELETE FROM editorial_materials WHERE space_id={scope} AND kind='source';
            SELECT seed_editorial_source(c,{job},publication_clock()) FROM channel_policies c WHERE space_id={scope};
            ROLLBACK;
        """
        assert sql(commands).splitlines() == ["t", "https://www.federalreserve.gov/feeds/press_monetary.xml", "f"]
        assert "Канал отключён" in ask(97678, "/channel disconnect")
    print("Daily editorial: scheduled deduplication, source and style, exact review, manual approval and receipt ok",
          flush=True)


def manual_text_edition(port):
    topic, channel = TOPIC + 3, -1009876543213
    before = len(state())
    request = "Подготовь короткий текстовый пост для канала без фото"
    concealed = "private-fixture-description"

    def ask(number, command):
        return send(port, number, command, topic)

    def prepare(number, preview_number):
        assert "Зачем проверять риск" in ask(number, request)
        view = press(port, number, preview_number, "В редакцию", topic)
        assert "Текст без фото · канал проекта" in view and str(channel) not in view
        assert "Зачем проверять риск" in view
        return reply_for(preview_number)[0]

    def button(number, source, label):
        key, view = reply_for(source)
        token = next(b["callback_data"] for row in view["reply_markup"]["inline_keyboard"]
                     for b in row if b["text"] == label)
        return callback(number, token, key, topic)

    with worker(), worker("--fast"):
        assert "Перешли" in ask(97680, "/channel connect")
        origin = dict(type="channel", message_id=12, date=1600000000, chat=dict(type="channel", id=channel))
        assert post(port, message(97681, forward_origin=origin, message_thread_id=topic)) == 200
        assert "Канал подключён" in reply_for(97681)[1]["text"]
        assert "с подтверждением" in ask(97682, "/channel approval")
        edition = prepare(97683, 97684)
        assert len(state()) == before
        assert sql(f"SELECT send_format FROM post_versions WHERE id={edition}") == "article"
        assert "подтверждена" in press(port, 97684, 97685, "Одобрить", topic)
        outgoing = state()[-1]
        assert len(state()) == before+1 and outgoing["chat"]["id"] == channel
        assert outgoing["text"].startswith("Демо · Зачем проверять риск\n\n") and "caption" not in outgoing
        assert outgoing["entities"][0] == dict(type="bold", offset=len("Демо · "), length=len("Зачем проверять риск"))
        assert sql(f"SELECT operation FROM external_operations e JOIN channel_deliveries d USING(job_id) "
                   f"WHERE d.version_id={edition} AND e.operation LIKE 'channel.%'") == "channel.sendMessage"
        receipt_link = sql(f"SELECT link FROM channel_deliveries WHERE version_id={edition}")
        archive = ask(97704, "/archive Зачем проверять риск")
        assert archive.count(f"#{edition} ·") == 1
        assert "Доставлено в эмулятор" in archive and "вручную" in archive
        assert f"Зачем проверять риск · [Открыть пост]({receipt_link})" in archive
        assert all(value not in archive for value in ("**", "ID ", "manual", "sent", "Запиши условия пересмотра"))
        assert receipt_link not in send(port, 97705, "/archive Зачем проверять риск", topic+10)
        assert "ничего не найдено" in ask(97706, "/archive тема без совпадений")
        denied = prepare(97687, 97688)
        state(reject_message=True)
        failure = press(port, 97688, 97689, "Одобрить", topic)
        assert "Telegram отклонил" in failure and "400" in failure and concealed not in failure
        assert sql(f"SELECT d.state,d.failure_code,d.http_status,v.state,e.state "
                   f"FROM channel_deliveries d JOIN post_versions v ON v.id=d.version_id "
                   f"JOIN external_operations e USING(job_id) WHERE d.version_id={denied} "
                   "AND e.operation='channel.sendMessage'") == "rejected|telegram_rejected|400|blocked|failed"
        assert post(port, button(97690, 97688, "Одобрить")) == 200
        assert sql("SELECT count(*) FROM jobs WHERE update_id=97690") == "0"
        assert len(state()) == before+1

        assert "Текст без фото" in ask(97691, "/post edit **План перед решением**\n\n"
                                             "Сначала проверь условия, при которых пересмотришь план.")
        revised = reply_for(97691)[0]
        assert sql(f"SELECT (version=2 AND root_id=(SELECT root_id FROM post_versions WHERE id={denied})) "
                   f"FROM post_versions WHERE id={revised}") == "t"
        assert "подтверждена" in press(port, 97691, 97692, "Одобрить", topic)
        assert len(state()) == before+2 and "План перед решением" in state()[-1]["text"]

        uncertain = prepare(97693, 97694)
        state(uncertain_message=True)
        ambiguous = press(port, 97694, 97695, "Одобрить", topic)
        assert "Результат неизвестен" in ambiguous and concealed not in ambiguous
        assert sql(f"SELECT state,failure_code FROM channel_deliveries WHERE version_id={uncertain}") == "unknown|unconfirmed"
        blocked = prepare(97696, 97697)
        assert "несверенная" in press(port, 97697, 97698, "Одобрить", topic)
        assert sql(f"SELECT count(*) FROM channel_deliveries WHERE version_id={blocked}") == "0"
        assert len(state()) == before+2
        unknown = ask(97707, f"/archive #{uncertain}")
        assert "Отправка не сверена" in unknown and f"/post verify {uncertain} ID_СООБЩЕНИЯ" in unknown
        assert f"/post absent {uncertain}" in unknown and "Открыть пост" not in unknown
        assert "Заблокировано" in ask(97708, f"/archive #{blocked}")

        absence = f"/post absent {uncertain}"
        send(port, 97699, absence, topic+10)
        assert "Подтвердить отсутствие" not in str(reply_for(97699)[1])
        assert sql(f"SELECT state FROM channel_deliveries WHERE version_id={uncertain}") == "unknown"
        prompt = ask(97700, absence)
        assert f"Проверь выпуск #{uncertain}" in prompt and str(channel) not in prompt
        assert sql(f"SELECT state,confirmed_by IS NULL FROM channel_deliveries "
                   f"WHERE version_id={uncertain}") == "unknown|t"
        assert len(state()) == before+2
        press(port, 97700, 97701, "Подтвердить отсутствие", topic)
        verified = reply_for(97701)[0]
        outcome = (f"SELECT d.state,d.confirmed_by,e.state,e.external_id IS NULL,v.state "
                   f"FROM channel_deliveries d JOIN post_versions v ON v.id=d.version_id "
                   f"JOIN external_operations e USING(job_id) WHERE d.version_id={uncertain} "
                   "AND e.operation='channel.sendMessage'")
        assert sql(outcome) == f"absent|{verified}|unknown|t|blocked"
        assert post(port, button(97702, 97700, "Подтвердить отсутствие")) == 200
        assert sql("SELECT count(*) FROM jobs WHERE update_id=97702") == "0"
        assert sql(outcome) == f"absent|{verified}|unknown|t|blocked" and len(state()) == before+2
        reconciled = ask(97709, f"/archive #{uncertain}")
        assert "Отсутствие подтверждено" in reconciled and "Нужна сверка" not in reconciled
        assert "Открыть пост" not in reconciled and "Отправка не сверена" not in reconciled
        assert "Канал отключён" in ask(97703, "/channel disconnect")
    print("Manual editorial: explicit no-photo, text preview, manual approval and sendMessage entities ok", flush=True)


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
