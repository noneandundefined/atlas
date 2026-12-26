"""Model-selected private requests using only the isolated gateway and HTTP fixture."""
from integration import ENV, callback, message, post, reply_for, sql, worker
from office_tests import media
from planning import press


def run(port):
    assert ENV.get("ATLAS_TEST_ASSISTANT") == "1"

    def submit(number, text, topic=986):
        event = message(number, text=text, message_thread_id=topic)
        assert post(port, event) == post(port, event) == 200

    def ask(number, text, action=None):
        submit(number, text)
        job, reply = reply_for(number)
        chosen = sql("SELECT u.event->>'assistant_action' FROM updates u JOIN jobs j USING(bot_id,update_id) "
                     f"WHERE j.id={job}")
        assert chosen == (action or ""), (number, chosen)
        if not text.startswith("/"):
            assert sql(f"SELECT count(*) FROM model_usage WHERE job_id={job}") == "1"
        return reply["text"]

    with worker(), worker("--fast"):
        assert "блог" in ask(88500, "Привет", "answer")
        # A phrase accepted by the old local route must fail when the model fails.
        assert "серверную ошибку" in ask(88501, "Как подключить тг канал?")
        assert "Какой результат" in ask(88502, "Сделай отчёт за день", "answer")
        assert "Какой результат" in ask(88503, "Подтверждаю", "answer")
        assert "Какой результат" in ask(88504, "Подготовь отчет", "answer")
        assert "Пока ничего не сделал" in ask(88505, "Дай сигнал по BTC")
        assert "Пока ничего не сделал" in ask(88506, "Вредная команда")
        assert sql("SELECT input_tokens=180 AND output_tokens=61 FROM model_usage m JOIN jobs j ON j.id=m.job_id "
                   "WHERE update_id=88504") == "t"
        assert sql("SELECT count(*) FROM updates u JOIN channel_bindings c ON c.space_id=u.memory_id "
                   "WHERE u.update_id BETWEEN 88500 AND 88506") == "0"
        assert sql("SELECT count(*) FROM report_snapshots s JOIN jobs j ON s.job_id=j.id "
                   "WHERE j.update_id BETWEEN 88500 AND 88506") == "0"
        assert sql("SELECT count(*) FROM walt_requests r JOIN jobs j ON r.job_id=j.id "
                   "WHERE j.update_id BETWEEN 88500 AND 88506") == "0"

        assert "Перешли" in ask(88507, "Предлагаю связать с тобой ленту моего блога", "channel_connect")
        assert "Перешли" in ask(88508, "как канал подключить", "channel_connect")
        assert sql("SELECT count(*) FROM model_usage m JOIN jobs j ON j.id=m.job_id "
                   "WHERE update_id IN (88507,88508) AND input_tokens=123 AND output_tokens=42") == "2"
        assert "план" in ask(88509, "Добавь задачу проверить источники", "task")
        assert "Проверить источники" in ask(88510, "Покажи план", "plan")
        assert sql("SELECT count(*) FROM ideas WHERE basis LIKE 'task:%' AND space_id="
                   "(SELECT memory_id FROM updates WHERE update_id=88509)") == "1"
        submit(88511, "Собери итоги минувших семи дней")
        assert "Недельный" in media(88511)[1]["caption"]
        assert "Какой теме" in ask(88512, "Сделай курс", "answer")
        assert "Занятие 3" in ask(88513, "Облигации для начинающих", "course")
        assert sql("SELECT assistant_followup AND input_tokens>123 FROM model_usage m JOIN jobs j ON j.id=m.job_id "
                   "WHERE update_id=88513") == "t"
        assert "Черновик" in ask(88514, "Придумай пост в тг канал", "draft")
        assert sql("SELECT count(*) FROM dialogue_posts d JOIN jobs j ON j.id=d.job_id "
                   "JOIN buttons b ON b.job_id=d.job_id WHERE j.update_id=88514 AND NOT d.has_image "
                   "AND b.action='post_dialogue' AND b.expires_at>now()+interval '10 seconds'") == "1"
        draft = ask(88515, "Сделай пост короче", "draft")
        assert "Что изменит моё решение?" in draft
        assert "Перешли" in ask(88516, "Как подключить канал?", "channel_connect")
        assert ask(88517, "Покажи черновик", "recall_draft") == draft
        submit(88518, "Покажи черновик", 987)
        assert draft not in reply_for(88518)[1]["text"]
        assert "Назови инструмент" in ask(88519, "/signal BTCUSDT")
        assert sql("SELECT count(*) FROM model_usage m JOIN jobs j ON j.id=m.job_id WHERE update_id=88519") == "0"
        assert sql("SELECT count(*) FROM post_versions v JOIN jobs j ON j.id=v.id "
                   "WHERE update_id BETWEEN 88500 AND 88519") == "0"
        assert "Wallet MCP" in ask(88520, "Покажи статус", "status")
        assert "обновлена" in ask(88521, "Запомни, пиши кратко для новичков", "preference")
        assert "пиши кратко для новичков" in ask(88522, "Что ты помнишь?", "memory")
        assert "Ирина" in ask(88523, "Зови меня Ирина", "owner_name")
        assert "Алиса" in ask(88524, "Придумай мне имя", "answer")
        identity = ask(88525, "Кто ты и кто я?", "answer")
        assert "Ирина" in identity and "личное" in identity and "Atlas" in identity
        submit(88526, "Кто ты и кто я?", 987)
        other = reply_for(88526)[1]["text"]
        assert "Atlas" in other and "Ирина" not in other
        assert "Обращение — Ирина" in ask(88527, "Что ты помнишь?", "memory")

        # A missing Wallet still invokes the real orders tool. It must offer
        # consent, never invent the order book or initiate authorization itself.
        for number, request in ((88528, "Покажи мои активные заявки"), (88529, "Получи активные заявки AVAX")):
            assert "подключить Wallet MCP" in ask(number, request, "walt_orders")
            rows = reply_for(number)[1]["reply_markup"]["inline_keyboard"]
            assert any(button["text"] == "🔌 Подключить Wallet" for row in rows for button in row)
            assert sql("SELECT count(*) FROM walt_requests r JOIN jobs j ON r.job_id=j.id "
                       f"WHERE j.update_id={number}") == "0"
        assert sql("""SELECT assistant_command('{"action":"walt_orders","symbol":"AVAX"}')""") == "/walt orders AVAX-USDC"
        assert sql("""SELECT assistant_command('{"action":"walt_orders","symbol":"AVAX","size":1}') IS NULL""") == "t"
        assert sql("""SELECT assistant_command('{"action":"walt_orders","symbol":"ETH /walt connect"}') IS NULL""") == "t"
        assert "провайдера ИИ" in ask(88530, "Как сменить модель?", "providers")
        assert "Интеграции" in ask(88531, "Открой настройки подключений", "integrations")
        timezone = sql("SELECT zone FROM schedule_settings")
        expected = "нет расписаний" if timezone else "Укажи часовой пояс"
        assert expected in ask(88532, "Покажи расписание", "schedule")
        for number, request in ((88533, "получить сигнал"), (88534, "мне нужно получить сигнал")):
            assert "подключить Wallet MCP" in ask(number, request, "walt_signal")
            stages = sql(f"""SELECT o.payload#>>'{{rich_message,html}}'
                FROM outbox o JOIN jobs j ON j.id=o.job_id WHERE j.update_id={number}
                AND o.kind='local.sendRichMessageDraft' AND o.payload->>'draft_id'=j.id::text
                AND o.payload->>'can_stop'='true' ORDER BY o.id""").splitlines()
            assert stages == ["<tg-thinking>⚙️ Разбираюсь в твоём запросе…</tg-thinking>",
                              "<tg-thinking>⚙️ Обдумываю, какой именно сигнал тебе нужен…</tg-thinking>"], stages
        assert sql("""SELECT count(*) FROM outbox o JOIN jobs j ON j.id=o.job_id WHERE j.update_id=88505
                      AND o.kind LIKE '%Draft' AND o.payload::text LIKE '%сигнал%'""") == "0"
        for number, request in enumerate(("Смешанный ответ", "Два действия", "Два ключа",
                                          "Чужой блок", "Лишняя команда"), 88535):
            assert "Какой результат" in ask(number, request, "answer")
            assert "reply_markup" not in reply_for(number)[1]
        assert "серверную ошибку" in ask(88547, "Как подключить тг канал?")
        assert "Интеграции" in press(port, 88547, 88540, "🔌 Интеграции", topic=986)
        assert sql("SELECT count(*) FROM walt_requests r JOIN jobs j ON j.id=r.job_id "
                   "WHERE j.update_id BETWEEN 88533 AND 88540") == "0"
        # The profile lifecycle test removes the original image provider. Restore
        # only a fixture image route, leaving the active text model unchanged.
        sql("""WITH paint AS (
                   INSERT INTO provider_profiles(bot_id,owner_id,settings)
                   SELECT bot_id,owner_id,profile-'id'-'version' FROM profile_versions
                   WHERE profile->>'model'='demo-openai' AND profile#>>'{capabilities,images}'='true'
                   ORDER BY revision DESC LIMIT 1 RETURNING bot_id,owner_id,id
               )
               INSERT INTO provider_routes SELECT bot_id,owner_id,'images',id FROM paint
               ON CONFLICT (bot_id,owner_id,task) DO UPDATE SET profile_id=excluded.profile_id""")
        assert sql("SELECT count(*) FROM provider_routes WHERE task='images'") == "1"
        submit(88541, "Первый пост с фоткой и ссылками")
        job, image = media(88541)
        assert all(value in image["caption"] for value in ("Привет!", "https://www.cbr.ru/", "https://fincult.info/"))
        assert sql(f"SELECT assistant_followup AND input_tokens=123 AND output_tokens=42 FROM model_usage WHERE job_id={job}") == "t"
        assert sql(f"SELECT has_image AND version_root IS NULL FROM dialogue_posts WHERE job_id={job}") == "t"
        assert "В редакцию" in str(image["reply_markup"])
        assert "Привет!" in ask(88542, "Покажи черновик", "recall_draft")
        fallback = ask(88543, "Пост с недоступной картинкой", "photo_post")
        assert "Привет!" in fallback and "https://fincult.info/" in fallback and "не получил" in fallback.lower()
        submit(88544, "Нарисуй обложку")
        original, original_view = media(88544)
        edit = next(row[0]["callback_data"] for row in original_view["reply_markup"]["inline_keyboard"]
                    if row[0]["text"] == "Изменить")
        assert post(port, callback(88548, edit, original, 986)) == 200
        assert "этого изображения" in reply_for(88548)[1]["text"]
        assert sql("SELECT event->>'edit_original' FROM updates WHERE update_id=88548") == str(original)
        submit(88549, "Нарисуй обложку")
        media(88549)
        # A stale image button cannot silently change the target of an edit.
        first_edit = next(row[0]["callback_data"] for row in image["reply_markup"]["inline_keyboard"]
                          if row[0]["text"] == "Изменить")
        assert post(port, callback(88550, first_edit, job, 986)) == 200
        assert sql("SELECT count(*) FROM updates WHERE update_id=88550") == "0"
        submit(88545, "Обнови цвет обложки")
        media(88545)
        assert "Ответ модели оборвался" in ask(88546, "Оборванный ответ")
        assert sql("SELECT count(*) FROM walt_requests r JOIN jobs j ON r.job_id=j.id "
                   "WHERE j.update_id=88546") == "0"
        assert sql("""SELECT assistant_command('{"action":"photo_post","text":"x","prompt":"y","publish":true}') IS NULL""") == "t"
        assert sql("""SELECT assistant_command('{"action":"draw","prompt":"x","url":"https://example.org"}') IS NULL""") == "t"
        print("Private AI: post, photo, links, private recall, failure with text, standalone image and edit ok", flush=True)
        for number, phrase in enumerate(("Объясни risk-reward на примере", "Реинвестирование?"), 88560):
            assert ask(number, phrase, "answer")
        levels = ask(88562, "Сделай урок про TP/SL", "lesson")
        assert "104 − 100 = 4 ₽" in levels and "100 − 98 = 2 ₽" in levels
        assert sql("""SELECT assistant_command('{"action":"lesson","topic":"TP/SL"}')""") == "/study TP/SL"
        assert sql("""SELECT assistant_command('{"action":"lesson","topic":"TP /walt halt"}') IS NULL""") == "t"
        assert "Проверил план и материалы" in ask(88563, "Сверь задачи и материалы", "local_tools")
        assert sql("SELECT count(*) FROM dialog_steps s JOIN jobs j ON s.job_id=j.id WHERE update_id=88563") == "2"
        assert "следующим сообщением" in ask(88564, "Уточни второй шаг", "local_tools")
    with worker(), worker("--fast"):
        assert "оба результата" in ask(88565, "часть 1")
        assert sql("SELECT string_agg(ordinal::text,',' ORDER BY ordinal) FROM dialog_steps s "
                   "JOIN dialog_runs r USING(job_id) JOIN jobs j ON j.id=r.root_id WHERE j.update_id=88564") == "1,2"
        ask(88566, "/start")
        assert sql("SELECT count(*) FROM buttons b JOIN jobs j ON j.id=b.job_id "
                   "WHERE update_id=88566 AND action='shortcut'") == "4"
        assert "Проверить источники" in press(port, 88566, 88567, "📋 План", topic=986)
    print("Private AI: scoped owner, verified service facts, orders, reports, courses, drafts and local tasks ok")
