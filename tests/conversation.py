"""Ordinary owner messages, no menu shortcuts or live side effects."""
from integration import message, post, reply_for, sql, worker
from office_tests import media
from planning import send


def channel_help(port, number, question, topic=206):
    update = message(number, text=question, message_thread_id=topic)
    assert post(port, update) == post(port, update) == 200
    jid, reply = reply_for(number)
    assert ".env" not in reply["text"] and "Перешли" in reply["text"]
    assert "reply_markup" not in reply
    assert sql(f"SELECT count(*) FROM outbox WHERE job_id={jid} AND kind LIKE 'local.send%'") == "1"
    for relation, key in (("model_usage", "job_id"), ("memory_turns", "job_id"), ("post_versions", "id")):
        assert sql(f"SELECT count(*) FROM {relation} WHERE {key}={jid}") == "0"


def channel_routes(port):
    assert sql("SELECT bool_and(chat_action(line) IS NOT DISTINCT FROM '/channel help') FROM (VALUES "
               "('как канал подключить'), ('Как подключить тг канал?'), ('как привязать мой канал к боту?'), "
               "('Атлас, как   свой Telegram-канал подключить?!'), ('КАНАЛ КАК ПОДКЛЮЧИТЬ?'), "
               "('Подскажи, как мне канал добавить, пожалуйста!')) t(line)") == "t"
    assert sql("SELECT bool_and(chat_action(line) IS DISTINCT FROM '/channel help') FROM (VALUES "
               "('Не подключай канал'), ('Обсудим, как канал подключить'), ('Подключи канал и опубликуй пост'), "
               "('Как подключить канал к другому сервису?'), ('Хочу подключить Wallet'), "
               "('Напиши пост о том, как канал подключить')) t(line)") == "t"
    assert sql("SELECT chat_action('Придумай пост о том, как подключить канал')") == "/compose"
    with worker(), worker("--fast"):
        channel_help(port, 84017, "как канал подключить")
        channel_help(port, 84018, "Подскажи, как свой тг-канал привязать к боту?")


def run(port):
    def say(number, text, topic=206):
        return send(port, number, text, topic=topic)

    def submit(number, text):
        update = message(number, text=text, message_thread_id=206)
        assert post(port, update) == post(port, update) == 200

    channel_routes(port)
    assert sql("SELECT count(chat_action(line)) FROM (VALUES ('Не делай курс'), ('Какой курс доллара?'), "
               "('Почему ты написал «дай отчёт»?'), ('Сделай обычный вывод'), ('Не публикуй пост'), "
               "('Предлагай посты каждый день в 25:00'), ('Подтверждаю'), ('Купи ETH')) t(line)") == "0"
    with worker(), worker("--fast"):
        assert "Напиши своими словами" in say(84000, "Что ты умеешь?")
        assert "Перешли" in say(84001, "Как подключить тг канал?")
        submit(84002, "дай отчет")
        assert "Дневной" in media(84002)[1]["caption"]
        assert sql("SELECT follows_report(bot_id,owner_id,206) AND NOT follows_report(bot_id,owner_id,207) "
                   "FROM updates WHERE update_id=84002") == "t"
        submit(84016, "А за неделю?")
        assert "Недельный" in media(84016)[1]["caption"]
        submit(84003, "Атлас, подготовь мне недельный отчёт, пожалуйста!")
        assert "Недельный" in media(84003)[1]["caption"]
        assert sql("SELECT count(*) FROM report_snapshots JOIN jobs ON jobs.id=job_id "
                   "WHERE update_id IN (84002,84003)") == "2"
        assert "На какую тему" in say(84004, "сделай курс")
        # An explicit command leaves the pending lesson question intact.
        channel_help(port, 84019, "/channel help")
        assert sql("SELECT follows_report(bot_id,owner_id,206) FROM updates WHERE update_id=84004") == "f"
        assert "Привет" in say(84005, "Привет", 207)

    with worker(), worker("--fast"):
        submit(84006, "Облигации для начинающих")
        course = reply_for(84006)[1]["text"]
        assert "Занятие 3" in course and "Черновик ИИ" in course, course
        assert sql("SELECT count(*) FROM prompts p JOIN jobs j ON j.id=p.resumed_by "
                   "WHERE j.update_id=84006 AND p.action='learn_topic'") == "1"
        assert "179,80 ₽" in say(84007, "Создай мини-курс по комиссиям для новичков")
        assert "На какую тему" in say(84008, "Сделай курс")
        assert "отменил" in say(84009, "Отмена")
        assert "обновлена" in say(84010, "Запомни, пиши кратко для новичков")
        assert "кратко для новичков" in say(84011, "Что ты помнишь?")
        submit(84012, "придумай пост в тг канал")
        draft = reply_for(84012)[1]["text"]
        assert "Черновик" in draft and "Пауза перед покупкой" in draft, draft
        assert "Что изменит моё решение?" in say(84013, "Сделай пост короче")
        assert "Личный план" in say(84014, "Придумай пост для канала", 207)
        channel_help(port, 84020, "как подключить канал")
        assert say(84015, "Покажи черновик") == reply_for(84013)[1]["text"]
        assert sql("SELECT count(*) FROM post_versions v JOIN jobs j ON j.id=v.id "
                   "WHERE update_id BETWEEN 84000 AND 84014") == "0"
        assert sql("SELECT count(*) FROM model_usage m JOIN jobs j ON j.id=m.job_id "
                   "WHERE update_id IN (84002,84003,84004,84007,84008,84009,84010,84011,84015)") == "0"
    print("personal dialog: real daily/weekly reports, course clarification, restart, personal draft and isolation ok",
          flush=True)
