"""Owner conversation and scheduled monitoring against isolated HTTP and Telegram fixtures."""
import hashlib
import json
import os

from integration import BOT, CHAT, OWNER, ENV, GATEWAY, gateway, message, post, reply_for, sql, wait_for, worker
from office_tests import media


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
        initial = "⚙️ Разбираюсь в твоём запросе…"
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
        assert "подключи Wallet MCP" in analysis
        connection = reply_for(96012)[1]["reply_markup"]["inline_keyboard"]
        assert [button["text"] for row in connection for button in row] == [
            "📊 Только чтение", "🔌 Подключить Wallet"]
        assert sql("SELECT string_agg(selection->>'op', ',' ORDER BY selection->>'op') "
                   "FROM buttons b JOIN jobs j ON j.id=b.job_id "
                   "WHERE j.update_id=96012 AND b.action='mcp_walt'") == "connect,readonly"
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
        assert "Внеплановое" in photo and "https://official.example.org/" in photo and "cbr.ru" not in photo, photo
        draft = ask(96009, "Подготовь пост о решении ЦБ со ссылкой")
        assert "Черновик" in draft and "решение о ставке" in draft and "https://official.example.org/" in draft
        assert sql("SELECT event ? 'web_checked' AND event ? 'compose' FROM updates WHERE update_id=96009") == "t"
        print("Web: 12 articles, cited sources, metering, unsafe URL, injection, post with and without photo ok", flush=True)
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
