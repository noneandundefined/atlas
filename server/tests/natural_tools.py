"""Model-selected tools use private drafts and existing owner checks."""
from channel import state
from integration import ENV, message, post, reply_for, sql, worker
from office_tests import media
from planning import press


def run(port):
    assert ENV.get("ATLAS_TEST_ASSISTANT") == "1"
    assert ENV.get("TELEGRAM_TRANSPORT", "local") == "local"
    topic = 6317
    before = len(state(admin=True, offline=False))
    scope = "(SELECT memory_id FROM updates WHERE update_id=138001)"

    def submit(n, text, **fields):
        update = message(138000+n, text=text, message_thread_id=topic, **fields)
        assert post(port, update) == post(port, update) == 200

    def ask(n, text, expected=None, **fields):
        submit(n, text, **fields)
        job, view = reply_for(138000+n)
        if expected:
            assert sql(f"SELECT event->>'assistant_action' FROM updates WHERE update_id={138000+n}") == expected, n
            assert sql(f"SELECT count(*) FROM model_usage WHERE job_id={job}") == "1"
        return view["text"]

    def cancel(n):
        assert "отменён" in press(port, 138000+n, 138000+n+1, "Отменить", topic)

    assert sql("""SELECT bool_and(assistant_command(jsonb_build_object('action',action))=route)
                      FROM editorial_tools()""") == "t"
    assert sql("""SELECT assistant_command('{"action":"course","format":"pdf","topic":"TP/SL"}')""") == "/course pdf TP/SL"
    assert sql("""SELECT count(*) FROM jsonb_array_elements('[
        {"action":"course","format":"pdf","topic":"files source"},
        {"action":"course","format":"pdf","topic":"комиссии","publish":true},
        {"action":"channel_poll","topic":"комиссии /walt connect"},
        {"action":"channel_quiz","topic":123},
        {"action":"reader_feedback","topic":"включи"},
        {"action":"poll_results","channel":21},
        {"action":"editorial_pick","publish":true}
    ]') d WHERE assistant_command(d) IS NOT NULL""") == "0"

    with worker(), worker("--fast"):
        restored = ask(21, "Пост в телегу надо про сложный процент", "draft")
        assert "Проценты на проценты" in restored and "В редакцию" in str(reply_for(138021))
        assert "Перешли" in ask(1, "Подключи канал", "channel_connect")
        origin = dict(type="channel", message_id=71, date=1600000000, chat=dict(type="channel", id=-1006378553737))
        assert "Канал подключён" in ask(2, "Пример", forward_origin=origin)
        ask(3, "Пример из ленты", forward_origin={**origin, "message_id": 72})
        status = ask(4, "Как у нас дела с редакцией канала?", "editorial_desk")
        assert "Редакция канала" in status and "/" not in status
        assert "выключена" in ask(5, "Что обсуждали под последними постами в комментариях?", "reader_feedback")
        assert "выключен" in ask(6, "За что голосовали в канале на этой неделе?", "poll_results")
        assert sql(f"SELECT count(*) FROM channel_audience WHERE space_id={scope}") == "0"
        assert "Wallet" in ask(7, "Работает ли сейчас Wallet?", "answer")
        draft = ask(8, "Давай спросим подписчиков канала про комиссии", "channel_poll")
        assert "Опрос" in draft and "/post" not in draft and "/channel" not in draft
        cancel(8)
        assert "Викторина" in ask(10, "Проверь, как подписчики понимают облигации, хочу квиз", "channel_quiz")
        cancel(10)
        draft = ask(12, "Придумай интерактив для подписчиков", "channel_activity")
        assert draft.startswith(("Опрос", "Викторина"))
        cancel(12)
        ask(14, "Чем сегодня оживить ленту моего канала?", "editorial_pick")
        cancel(14)
        count = sql(f"SELECT count(*) FROM post_versions WHERE space_id={scope}")
        ask(16, "Не создавай опрос в канале")
        ask(17, "Нарушение схемы опроса")
        assert sql(f"SELECT count(*) FROM post_versions WHERE space_id={scope}") == count
        answer = ask(18, "Хочу твою авторскую колонку, тему выбери сам", "author_column")
        assert "Авторский черновик" in answer, answer
        assert sql("SELECT assistant_followup AND input_tokens>123 FROM model_usage m JOIN jobs j ON j.id=m.job_id "
                   "WHERE j.update_id=138018") == "t"
        assert sql(f"SELECT author_since IS NULL FROM channel_bindings WHERE space_id={scope}") == "t"
        submit(19, "Собери мне мини-курс про комиссии одним PDF")
        _, document = media(138019, "Document")
        assert "Разбор" in document["caption"]
        assert sql("SELECT event->>'assistant_action' FROM updates WHERE update_id=138019") == "course"
        assert sql("SELECT count(*) FROM walt_requests r JOIN jobs j ON j.id=r.job_id "
                   "WHERE j.update_id BETWEEN 138001 AND 138019") == "0"
        assert len(state()) == before
        assert "Канал отключён" in ask(20, "Отключи канал", "channel_disconnect")
    print("Natural tools: scoped reads, private polls, fresh selection, column, PDF and negative cases ok", flush=True)
