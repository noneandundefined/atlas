"""Owner conversation and scheduled monitoring against isolated HTTP and Telegram fixtures."""
import hashlib
import json
import os
import re
from unittest.mock import patch

from integration import BOT, CHAT, OWNER, ENV, GATEWAY, callback, gateway, message, post, reply_for, sql, wait_for, worker
from office_tests import media


def index_posts(port, bot):
    evidence = {
        "https://broad.example.org/close": "Индекс S&P 500 вырос на 1%.",
        "https://growth.example.net/close": "Индекс Nasdaq-100 снизился на 2%.",
    }

    def request(number, question, topic=995):
        event = message(number, text=question, message_thread_id=topic)
        assert post(port, event) == post(port, event) == 200
        wait_for(f"SELECT state FROM jobs WHERE update_id={number}", "succeeded", 25)
        job, view = reply_for(number)
        wait_for(f"SELECT state FROM external_operations WHERE job_id={job} AND operation='local.sendMessage'", "simulated")
        assert view["chat_id"] == OWNER and view["message_thread_id"] == topic
        assert not any(word in view["text"] for word in ("S-ryhmä", "Suomen", "shopping.example", "school.example",
                                                       "фрагменты для сверки", "Общий рейтинг", "на 8%"))
        return job, view

    def check_post(number, question, title, *, conflict=False):
        job, view = request(number, question, 996 if conflict else 995)
        assert "Черновик" in view["text"] and "В редакцию" in str(view["reply_markup"])
        body = sql(f"SELECT body FROM dialogue_posts WHERE job_id={job} AND version_root IS NULL AND NOT has_image")
        assert body in view["text"] and body.startswith("**" + title)
        if "среднесрок" in question:
            assert "среднесрочном горизонте" in body and "недостаточно данных" in body
        assert "S&P 500" in body and "Nasdaq-100" in body and "Если" in body
        assert body.count("\n\n") >= 2 and len(re.findall("[а-яё]", body)) >= 150
        assert sql(f"SELECT event->>'assistant_action'='draft' AND event ? 'compose' "
                   f"FROM updates WHERE update_id={number}") == "t"
        sources = json.loads(sql(f"SELECT COALESCE(event->'web_sources','[]') FROM updates WHERE update_id={number}"))
        if conflict:
            assert "без свежих данных" in view["text"].lower() and "без свежих данных" not in body.lower()
            assert not sources and "https://" not in view["text"] and "%" not in body
        else:
            assert "Источники" in body and "без свежих данных" not in view["text"].lower()
            assert len(sources) == 2 and {row["url"] for row in sources} == set(evidence)
            assert set(re.findall(r"https://[^)\s]+", view["text"])) == set(evidence)
            for row in sources:
                claim = evidence[row["url"]]
                assert claim in body and claim in row["fragments"]

    request(96023, "/channel connect")
    origin = dict(type="channel", message_id=71, date=1600000000, chat=dict(type="channel", id=-1004321123433))
    for number, body in [(96024, "Привязка"), (96025, "Только оформление\n\nНравится рубрика?")]:
        assert post(port, message(number, forward_origin=origin, message_thread_id=995, text=body)) == 200
        wait_for(f"SELECT state FROM jobs WHERE update_id={number}", "succeeded")
    assert sql("SELECT count(*) FROM channel_examples WHERE space_id="
               "(SELECT memory_id FROM updates WHERE update_id=96023)") == "1"

    check_post(96018, "сделай пост где будет аналитика по таким активам как sp500 и nasdaq100",
               "Один день, разные результаты")
    assert sql("SELECT event ? 'example_binding' FROM updates WHERE update_id=96018") == "t"
    _, explanation = request(96019, "че это")
    assert "Это черновик сравнения" in explanation["text"] and "https://" not in explanation["text"]
    check_post(96020, "да переделай в нормальный пост в тг канал", "Почему широкий рынок")
    _, other = request(96021, "Подготовь пост о решении ЦБ со ссылкой")
    assert "решение о ставке" in other["text"] and "https://official.example.org/" in other["text"]
    assert "Nasdaq" not in other["text"] and "S&P" not in other["text"]
    check_post(96022, "сделай аналитический пост по S&P 500 и Nasdaq-100 без свежих котировок",
               "S&P 500 и Nasdaq-100", conflict=True)

    # These requests have no router fixture. The explicit two-index draft
    # must reach the evidence writer even with a connected channel archive.
    short = "пост в тг нужно про nasdaq100 и sp500 какие ожидания от этих двух активов"
    detailed = (short + " - куда пойдет цена почему ты так решил какие патерны может есть "
                "какие ожидания на среднесрок и так далее")
    for number, request_text in (
        (96035, short),
        (96036, detailed),
        (96037, "Надо пост в Телеграм про Насдак–100 и СиПи 500. Что ждать на среднесрок?"),
    ):
        check_post(number, request_text, "Один день, разные результаты")
        assert sql(f"""SELECT r.topic='S&P 500 Nasdaq-100' AND r.fresh AND u.event ? 'example_binding'
                       FROM post_research r JOIN jobs j ON j.id=r.job_id JOIN updates u USING(bot_id,update_id)
                       WHERE j.update_id={number}""") == "t"

    # Exercise scope and retention boundaries, including a pre-upgrade turn
    # that kept sources but had no stored search topic.
    sql("""BEGIN;
        DO $$
        DECLARE
            src updates;
            jid bigint;
            first_job bigint := (SELECT id FROM jobs WHERE update_id=96018);
        BEGIN
            SELECT * INTO STRICT src FROM updates WHERE update_id=96020;
            SELECT id INTO STRICT jid FROM jobs WHERE update_id=96020;
            ASSERT post_search_plan(src,jid) @> '{"query":"S&P 500 Nasdaq-100","fresh":true}';
            FOR pos IN 1..length('переделай') LOOP
                src.event := jsonb_build_object('text','да '||overlay('переделай' placing '' from pos for 1)||
                                                ' в нормальный пост в тг канал');
                ASSERT post_search_plan(src,jid) @> '{"query":"S&P 500 Nasdaq-100","fresh":true}';
            END LOOP;
            src.event := '{"text":"переделай"}';
            ASSERT post_search_plan(src,jid) @> '{"query":"S&P 500 Nasdaq-100","fresh":true}';
            src.event := '{"text":"переделай пост про другие компании"}';
            ASSERT NOT post_search_plan(src,jid) ? 'query';
            src.event := '{"text":"переделай пост"}';
            src.memory_generation := src.memory_generation+1;
            ASSERT NOT post_search_plan(src,jid) ? 'query';
            src.memory_generation := src.memory_generation-1;
            src.topic_id := src.topic_id+1;
            ASSERT NOT post_search_plan(src,jid) ? 'query';
            src.topic_id := src.topic_id-1;
            src.received_at := src.received_at + interval '25 hours';
            ASSERT NOT post_search_plan(src,jid) ? 'query';
            src.received_at := src.received_at - interval '25 hours';
            DELETE FROM post_research WHERE job_id=first_job;
            ASSERT post_search_plan(src,jid)->>'query'='S&P 500 Nasdaq-100';
            UPDATE memory_turns SET expires_at=now() WHERE job_id=first_job;
            ASSERT NOT post_search_plan(src,jid) ? 'query';
            src.event := src.event||'{"text":"не делай пост по SP500 и Nasdaq100"}';
            ASSERT post_search_plan(src,jid) IS NULL;
            src.event := '{"text":"пост в тг не нужно про nasdaq100 и sp500"}';
            ASSERT post_search_plan(src,jid) IS NULL;
            src.event := '{"text":"нужно пост про Nasdaq100 и SP500 без интернета"}';
            ASSERT post_search_plan(src,jid) IS NULL;
            src.event := '{"text":"нужно узнать, куда пойдет цена Nasdaq100 и SP500"}';
            ASSERT post_search_plan(src,jid) IS NULL;
            src.event := '{"text":"Пост в ТГ о Наздак 100 и Эс-энд-пи 500"}';
            ASSERT post_search_plan(src,jid) @> '{"action":"web_search","mode":"post","query":"S&P 500 Nasdaq-100","fresh":true}';
            ASSERT NOT index_comparison('SP5000 и NDX') AND NOT index_comparison('СиПи 500 и Насдак 100.5');
            src.event := src.event||'{"text":"сделай пост про SP500 и Nasdaq100","reply_to":123}';
            ASSERT post_search_plan(src,jid) IS NULL;
            DELETE FROM memory_turns WHERE job_id=jid;
            ASSERT NOT EXISTS (SELECT FROM post_research r WHERE r.job_id=jid);
        END $$;
        ROLLBACK;""")

    jobs = (f"SELECT id FROM jobs WHERE bot_id={bot} AND "
            "(update_id BETWEEN 96018 AND 96022 OR update_id BETWEEN 96035 AND 96037)")
    assert sql(f"SELECT count(*) FROM external_operations WHERE job_id IN ({jobs})") == "8"
    assert sql(f"SELECT count(*) FROM walt_requests WHERE job_id IN ({jobs})") == "0"
    assert sql(f"SELECT count(*) FROM post_versions WHERE id IN ({jobs})") == "0"
    assert sql(f"SELECT count(*) FROM channel_deliveries WHERE job_id IN ({jobs}) OR version_id IN ({jobs})") == "0"
    print("Index posts: grounded draft, revision after a follow-up, unrelated topic and conflicting reports ok", flush=True)


def index_prices(port, bot):
    examples = [
        (96026, "что там с nasdaq100 как он", ("Nasdaq-100",), ("S&P 500",)),
        (96027, "расскажи про nasdaq100 и sp500 что по ценам куда пойдет примерно цена на какие данные ты упирался",
         ("Nasdaq-100", "S&P 500"), ()),
    ]
    for number, question, expected, absent in examples:
        event = message(number, text=question, message_thread_id=995)
        assert post(port, event) == post(port, event) == 200
        job, reply = reply_for(number)
        body = reply["text"]
        assert "Закрытие" in body and "Диапазон последних 20 закрытий" in body
        assert all(name in body for name in expected) and not any(name in body for name in absent)
        assert "S-Pankki" not in body and "Найденные материалы" not in body
        assert sql(f"SELECT count(*) FROM model_usage WHERE job_id={job}") == "0"
        assert sql(f"SELECT count(*) FROM walt_requests WHERE job_id={job}") == "0"
        assert sql(f"SELECT count(*) FROM dialogue_posts WHERE job_id={job}") == "0"
    latest = message(96034, text="Что по цене Nasdaq100? Покажи последнее закрытие с датой.", message_thread_id=995)
    assert post(port, latest) == 200
    _, reply = reply_for(96034)
    assert "Nasdaq-100" in reply["text"] and "Закрытие" in reply["text"]
    assert "Диапазон" not in reply["text"] and "fred.stlouisfed.org/series/NASDAQ100" in reply["text"]
    assert sql("""SELECT index_price_topic('что там по SPX6900') IS NULL
                    AND index_price_topic('сделай пост про цену SP500') IS NULL
                    AND index_price_topic('купи Nasdaq100 по какой цене') IS NULL
                    AND index_price_topic('как он, NDX?') = 'Nasdaq-100'""") == "t"
    print("Index closes: both owner messages use dated official series and repeat without model or Wallet", flush=True)


def investment_briefs(port, bot):
    examples = [
        (96028, "Стоит ли сейчас торговать BTC? Коротко, с условиями для входа и событиями, которые могут повлиять.",
         ("BTCUSDT", "Binance Spot", "закрыт", "Employment Situation", "публичное обновление")),
        (96029, "/brief NVDA", ("NVDA", "нет подтверждённого ряда", "календарь", "публичное обновление")),
        (96030, "/brief OFFLINEUSDT", ("OFFLINEUSDT", "подтверждённые свечи")),
        (96031, "/brief", ("Назови один актив", "NVDA")),
    ]
    for number, question, expected in examples:
        event = message(number, text=question, message_thread_id=998)
        assert post(port, event) == post(port, event) == 200
        job, reply = reply_for(number)
        body = reply["text"].lower()
        missing = [fragment for fragment in expected if fragment.lower() not in body]
        assert not missing, (number, missing, body)
        assert "авиации" not in body and reply["chat_id"] == OWNER
        assert sql(f"SELECT count(*) FROM walt_requests WHERE job_id={job}") == "0"
        assert sql(f"SELECT count(*) FROM walt_previews WHERE job_id={job}") == "0"
        assert sql(f"SELECT count(*) FROM channel_deliveries WHERE job_id={job}") == "0"
        if number == 96028:
            assert body.count("](https://www.bls.gov/schedule/news_release/empsit.htm)") == 1
            assert "индекс цен производителей сша (ppi) ·" not in body
            buttons = reply["reply_markup"]["inline_keyboard"]
            token, = [button["callback_data"] for row in buttons for button in row
                      if button["text"] == "🔄 Обновить бриф"]
            wrong_topic = callback(96032, token, job, 999)
            assert post(port, wrong_topic) == 200
            assert sql("SELECT count(*) FROM updates WHERE update_id=96032") == "0"
            refresh = callback(96033, token, job, 998)
            assert post(port, refresh) == post(port, refresh) == 200
            new_job, refreshed = reply_for(96033)
            assert new_job != job and "**BTCUSDT · " in refreshed["text"]
            assert "обновить бриф" in str(refreshed["reply_markup"]).lower()
            assert sql(f"SELECT count(*) FROM walt_requests WHERE job_id={new_job}") == "0"
    assert sql("""SELECT investment_brief_topic('стоит ли сейчас торговать UNI-USDC')->'benchmark_only'='true'
        AND investment_brief_topic('опубликуй пост про BTC стоит ли сейчас торговать') IS NULL
        AND investment_brief_topic('купить ли сейчас BTC') IS NULL
        AND investment_brief_topic('/brief SP500 Nasdaq100')->>'kind' = 'index'""") == "t"
    print("Investment brief: classified owner request, price, macro pause, relevant sources, help and no orders", flush=True)


def run():
    assert os.environ["PGDATABASE"] == "atlas_test" and os.environ["PGHOST"] == "db"
    bot = BOT + 37
    ENV.update(TELEGRAM_BOT_ID=str(bot), TELEGRAM_TRANSPORT="local", ATLAS_TEST_ASSISTANT="1",
               ATLAS_FEED_TRANSPORT="fixture", EXTERNAL_WRITES="false", PUBLISH_MODE="draft", TRADING_MODE="off")
    sql(f"""INSERT INTO owners VALUES({bot},{OWNER},{OWNER});
           INSERT INTO provider_profiles(bot_id,owner_id,settings)
           SELECT {bot},{OWNER},profile-'id'-'version' FROM profile_versions
            WHERE profile->>'model'='demo-openai' AND profile#>>'{{capabilities,images}}'='true'
            ORDER BY revision DESC LIMIT 1;
           INSERT INTO provider_routes SELECT bot_id,owner_id,task,id FROM provider_profiles
             CROSS JOIN unnest(ARRAY['chat','images']) task WHERE bot_id={bot};
           SELECT sync_chat_profile({bot},{OWNER});""")

    def send(number, text, topic=994):
        event = message(number, text=text, message_thread_id=topic)
        assert post(port, event) == post(port, event) == 200
        wait_for(f"SELECT state FROM jobs WHERE update_id={number}", "succeeded", 25)

    def ask(number, text, topic=994):
        send(number, text, topic)
        return reply_for(number)[1]["text"]

    def check_status(number, topic):
        rows = json.loads(sql(f"""SELECT json_agg(json_build_array(j.id,o.kind,o.payload) ORDER BY o.id)
            FROM outbox o JOIN jobs j ON j.id=o.job_id WHERE j.bot_id={bot} AND j.update_id={number}
              AND o.kind IN ('local.sendMessageDraft','local.sendRichMessageDraft','local.sendMessage')"""))
        assert [kind for _, kind, _ in rows].count("local.sendMessage") == 1
        assert rows[-1][1] == "local.sendMessage"
        assert len(rows) >= 3
        initial = "⚙️ Запрашиваю ответ модели…"
        compare = "⚙️ Сопоставляю данные из источников…"
        allowed = {initial, compare}
        if topic == 77:
            allowed.add("⚙️ Читаю статью по ссылке…")
        else:
            allowed.update(("⚙️ Ищу материалы по твоему запросу…", "⚙️ Читаю найденные статьи…"))
        stages = []
        for index, (job_id, kind, body) in enumerate(rows[:-1]):
            assert job_id == rows[-1][0] == body["draft_id"]
            assert body["message_thread_id"] == topic and body["can_stop"] is True
            if topic == 77 and index:
                # The emulator rejects rich previews in this topic with HTTP 400.
                assert kind == "local.sendMessageDraft"
                stage = body["text"]
            else:
                assert kind == "local.sendRichMessageDraft"
                html = body["rich_message"]["html"]
                stage = html.removeprefix("<tg-thinking>").removesuffix("</tg-thinking>")
                assert html == f"<tg-thinking>{stage}</tg-thinking>", html
            assert stage in allowed, stage
            stages.append(stage)
        assert stages[0] == initial, stages
        if topic != 77:
            assert compare in stages[1:], stages

    def stages(number):
        labels = sql(f"""SELECT o.payload#>>'{{rich_message,html}}'
            FROM outbox o JOIN jobs j ON j.id=o.job_id WHERE j.bot_id={bot} AND j.update_id={number}
              AND o.kind='local.sendRichMessageDraft' AND o.payload->>'draft_id'=j.id::text
              AND o.payload->>'can_stop'='true' ORDER BY o.id""").splitlines()
        assert labels and all(re.fullmatch(r"<tg-thinking>⚙️ [^<>\r\n]+</tg-thinking>", row) for row in labels), labels
        return labels

    # Both models are silent for longer than the ordinary HTTP timeout and
    # the job lease. Neither a second delivery nor a lost heartbeat is allowed.
    slow = "Медленный ответ без фрагментов"
    with patch.dict(ENV, REQUEST_TIMEOUT_MS="800", ATLAS_MODEL_TIMEOUT_MS="9000", ATLAS_IMAGE_TIMEOUT_MS="9000",
                    JOB_LEASE_SECONDS="2"), gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        assert post(port, message(96201, text=slow, message_thread_id=994)) == 200
        wait_for("SELECT count(*) FROM jobs WHERE update_id=96201 AND draft_id IS NOT NULL", "1")
        pulse = f"SELECT checked_at FROM worker_heartbeats WHERE bot_id={bot} AND service='worker'"
        before = sql(pulse)
        wait_for(f"SELECT ({pulse}) > '{before}' AND state='running' AND attempt=1 FROM jobs WHERE update_id=96201", "t")
        assert reply_for(96201)[1]["text"] == "Полный ответ после ожидания"
        labels = stages(96201)
        assert any(re.search(r"Жду ответа модели… · [34] с", label) for label in labels), labels
        assert sql("SELECT input_tokens,output_tokens FROM model_usage JOIN jobs ON job_id=id WHERE update_id=96201") == "34|8"
        send(96202, "/draw Медленная обложка")
        media(96202)
        labels = stages(96202)
        assert any(re.search(r"Создаю изображение… · [34] с", label) for label in labels), labels
        assert "Проверяю изображение…" in labels[-1]
        assert post(port, message(96205, text=slow, message_thread_id=994)) == 200
        wait_for("SELECT count(*) FROM jobs WHERE update_id=96205 AND draft_id IS NOT NULL", "1")
        cancelled = int(sql("SELECT draft_id FROM jobs WHERE update_id=96205"))
        stop = dict(chat=CHAT, message_thread_id=994, draft_id=cancelled)
        assert post(port, dict(update_id=96206, stopped_message_generation=stop)) == 200
        wait_for("SELECT state FROM jobs WHERE update_id=96205", "cancelled")
        assert post(port, message(96207, text="Обычный ответ", message_thread_id=994)) == 200
        wait_for("SELECT state FROM jobs WHERE update_id=96207", "succeeded", 3)
        assert sql(f"SELECT count(*) FROM outbox WHERE job_id={cancelled} AND kind='local.sendMessage'") == "0"

    with patch.dict(ENV, ATLAS_MODEL_TIMEOUT_MS="350", ATLAS_IMAGE_TIMEOUT_MS="350"), \
            gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        assert "Время ожидания ответа модели истекло" in ask(96203, slow)
        assert "Истекло время ожидания изображения" in ask(96204, "/draw Медленная обложка")
        assert sql("SELECT count(*) FROM jobs WHERE update_id BETWEEN 96201 AND 96204 AND attempt=1") == "4"
        assert sql("SELECT count(*) FROM model_usage m JOIN jobs j ON j.id=m.job_id "
                   "WHERE j.update_id BETWEEN 96201 AND 96204") == "4"
        print("Model progress: separate deadlines, elapsed seconds, lease, heartbeat and usage ok", flush=True)

    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        text = ask(96001, "Исследуй кватернионы")
        assert "Вращение" in text and "https://math12.example.org/math" in text, text
        assert sql("SELECT jsonb_array_length(event->'web_sources') FROM updates WHERE update_id=96001") == "12"
        assert sql("SELECT input_tokens FROM model_usage JOIN jobs ON job_id=id WHERE update_id=96001") == "325"
        check_status(96001, 994)
        assert "paper.example.org/research" in ask(96002, "Разбери https://paper.example.org/research", 77)
        check_status(96002, 77)
        assert post(port, message(96015, text="Исследуй кватернионы", message_thread_id=994)) == 200
        wait_for("SELECT count(*) FROM jobs WHERE update_id=96015 AND draft_id IS NOT NULL", "1")
        draft = int(sql("SELECT draft_id FROM jobs WHERE update_id=96015"))
        stop = dict(chat=CHAT, message_thread_id=994, draft_id=draft)
        assert post(port, dict(update_id=96016, stopped_message_generation=stop)) == 200
        wait_for("SELECT state FROM jobs WHERE update_id=96015", "cancelled")
        print("Web progress: one draft ID, single-line stages, cancellation and HTTP 400 fallback ok", flush=True)
        assert "подтвердить" in ask(96003, "Разбери https://paper.example.org/attack")
        assert "публичную" in ask(96004, "Разбери https://127.0.0.1/")
        analysis = ask(96012, "Что скажешь про LINKUSDT?")
        assert "Обзор Chainlink" in analysis and "https://" in analysis
        assert "Wallet" not in analysis and "perps." not in analysis
        assert sql("SELECT count(*) FROM buttons b JOIN jobs j ON j.id=b.job_id "
                   "WHERE j.update_id=96012 AND b.action='mcp_walt'") == "0"
        assert sql("SELECT event ? 'market_outlook' FROM updates WHERE update_id=96012") == "f"
        assert sql("SELECT input_tokens=281 AND output_tokens=81 FROM model_usage JOIN jobs ON job_id=id "
                   "WHERE update_id=96012") == "t"
        assert "Привет из ответа" in ask(96013, "Обычный ответ")
        assert sql(f"SELECT count(*) FROM outbox WHERE job_id={draft} AND kind='local.sendMessage'") == "0"
        digest = ask(96014, "Найди самые обсуждаемые новости крипторынка")
        assert "Данных для рейтинга нет" in digest and "https://official.example.org/" in digest
        assert "Непроверенный рейтинг" not in digest
        assert sql("SELECT input_tokens=325 AND output_tokens=82 FROM model_usage JOIN jobs ON job_id=id "
                   "WHERE update_id=96014") == "t"
        assert sql(f"SELECT count(*) FROM walt_requests r JOIN jobs j ON j.id=r.job_id WHERE j.bot_id={bot}") == "0"
        send(96005, "Найди свежую новость и придумай пост с фото")
        photo = media(96005)[1]["caption"]
        assert any("Создаю обложку для поста…" in label for label in stages(96005))
        assert "Внеплановое" in photo and "https://official.example.org/" in photo and "cbr.ru" not in photo, photo
        draft = ask(96009, "Подготовь пост о решении ЦБ со ссылкой")
        assert "Черновик" in draft and "решение о ставке" in draft and "https://official.example.org/" in draft
        assert sql("SELECT event ? 'web_checked' AND event ? 'compose' FROM updates WHERE update_id=96009") == "t"
        print("Web: 12 articles, cited sources, metering, unsafe URL, injection, post with and without photo ok", flush=True)
        index_posts(port, bot)
        index_prices(port, bot)
        investment_briefs(port, bot)
        assert "выключен" in ask(96006, "Новости включены?")
        assert "30 минут" in ask(96007, "Включи важные новости")

    tick = f"SELECT schedule_tick({bot},{OWNER},now(),100)"
    scope = "(SELECT memory_id FROM updates WHERE update_id=96007)"
    outcome = f"SELECT outcome FROM market_news_watch WHERE space_id={scope}"

    def digest(slug):
        return hashlib.sha256(f"https://official.example.org/{slug}".encode()).hexdigest()

    # Reveal new stories and reprints on successive ticks.
    sql(f"""INSERT INTO news_seen(space_id,signature,expires_at) VALUES
            ({scope},'{digest("exchange")}',now()+interval '1 day'),
            ({scope},'{digest("reprint")}',now()+interval '1 day'),
            ({scope},'{digest("syndication")}',now()+interval '1 day')""")

    def rescan(expected, reveal=None):
        if reveal:
            sql(f"DELETE FROM news_seen WHERE space_id={scope} AND signature='{digest(reveal)}'")
        sql(f"UPDATE market_news_watch SET next_at=now(),outcome=NULL WHERE space_id={scope}")
        assert sql(tick) == "1"
        wait_for(outcome, expected, 25)

    def alerts(*stories, allowed=True):
        rows = json.loads(sql(f"""
            SELECT json_agg(json_build_array(j.id,o.payload->>'text',market_news_delivery_allowed(u)) ORDER BY j.id)
            FROM outbox o JOIN jobs j ON j.id=o.job_id JOIN updates u USING(bot_id,update_id)
            WHERE u.bot_id={bot} AND u.event->>'kind'='market_news_scan' AND o.kind='local.sendMessage'"""))
        assert rows and len(rows) == len(stories) == len({row[0] for row in rows}), rows
        assert all(row[2] is allowed for row in rows), rows
        for slug in stories:
            matches = [text for _, text, _ in rows if f"https://official.example.org/{slug})" in text]
            assert len(matches) == 1 and f"https://markets.example.net/{slug})" in matches[0], matches
            assert "Реакция" in matches[0]
        return [row[0] for row in rows]

    assert sql(tick) == "1"
    assert sql(tick) == "0"
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        wait_for(outcome, "sent", 25)
        first = alerts("decision", "oil")
        rescan("quiet")
        assert alerts("decision", "oil") == first
        rescan("sent", "exchange")
        all_jobs = alerts("decision", "oil", "exchange")
        assert all_jobs[:2] == first
        story = int(sql(f"""SELECT j.id FROM jobs j JOIN updates u USING(bot_id,update_id)
                            WHERE j.bot_id={bot} AND u.event->>'kind'='market_news_scan'
                            AND u.event->>'text' LIKE '%official.example.org/decision)%'"""))
        wait_for(f"SELECT state FROM external_operations WHERE job_id={story} AND operation='local.sendMessage'", "simulated")
        sql("UPDATE updates u SET received_at=now()-interval '1 day' FROM jobs j "
            f"WHERE j.id={story} AND (u.bot_id,u.update_id)=(j.bot_id,j.update_id)")
        parent = {"message_id": story, "from": {"id": bot, "is_bot": True}, "chat": CHAT, "text": "untrusted_quote"}
        event = message(96017, text="Сделай пост в канал об этом", message_thread_id=994, reply_to_message=parent)
        assert post(port, event) == post(port, event) == 200
        job, view = reply_for(96017)
        assert "вчерашнее решение о ставке" in view["text"] and "В редакцию" in str(view["reply_markup"])
        assert sql(f"SELECT version_root IS NULL FROM dialogue_posts WHERE job_id={job}") == "t"
        assert sql(f"SELECT count(*) FROM post_versions WHERE id={job}") == "0"
        rescan("quiet", "reprint")
        assert alerts("decision", "oil", "exchange") == all_jobs
        rescan("quiet", "syndication")
        assert alerts("decision", "oil", "exchange") == all_jobs
        assert sql(f"SELECT count(*) FROM news_seen WHERE space_id={scope} AND evidence IS NOT NULL") == "3"
        assert sql(f"""SELECT count(*) FROM outbox o JOIN jobs j ON j.id=o.job_id JOIN updates u USING(bot_id,update_id)
                       WHERE u.bot_id={bot} AND u.event->>'kind'='market_news_scan'
                         AND o.kind IN ('local.sendMessageDraft','local.sendRichMessageDraft')""") == "0"
        assert "выключен" in ask(96008, "Отключи новости")
        assert alerts("decision", "oil", "exchange", allowed=False) == all_jobs
        sql(f"UPDATE market_news_watch SET next_at=now() WHERE space_id={scope}")
        assert sql(tick) == "0"
        assert "30 минут" in ask(96010, "Включи важные новости")
        assert alerts("decision", "oil", "exchange", allowed=False) == all_jobs
        assert "выключен" in ask(96011, "Отключи новости")
        print("Market news: restart, multiple alerts per tick, consecutive ticks, reprint, delivery and stop ok", flush=True)


if __name__ == "__main__":
    run()
