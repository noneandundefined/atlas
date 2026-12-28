"""Anonymous channel activities. Only the local Bot API receives a poll."""
from channel import state
from integration import BOT, ENV, OWNER, callback, message, post, reply_for, sql, worker
from planning import press, send


def run(port):
    assert ENV.get("ATLAS_TEST_ASSISTANT") == "1"
    assert ENV.get("TELEGRAM_TRANSPORT", "local") == "local"
    topic, channel = 6098, -1004321123401
    before = len(state(admin=True, lost=False, reject_message=False))
    scope = "(SELECT memory_id FROM updates WHERE update_id=126001)"

    def ask(n, text):
        return send(port, 126000+n, text, topic)

    def choose(n, out, action="Одобрить"):
        return press(port, 126000+n, 126000+out, action, topic)

    def tally(n, poll_id, votes, closed=False):
        options = [dict(text="/forget", voter_count=v) for v in votes]
        event = dict(update_id=126000+n, poll=dict(id=poll_id, is_anonymous=True, is_closed=closed,
                     options=options, total_voter_count=sum(votes), question="/channel disconnect"))
        assert post(port, event) == post(port, event) == 200

    with worker(), worker("--fast"):
        assert "Перешли" in ask(1, "/channel connect")
        source = dict(type="channel", message_id=71, date=1600000000, chat=dict(type="channel", id=channel))
        assert post(port, message(126002, forward_origin=source, message_thread_id=topic, text="Пост")) == 200
        assert "Канал подключён" in reply_for(126002)[1]["text"]
        draft = ask(3, "/post quiz комиссии")
        assert "Викторина" in draft and "Верный ответ — 11 ₽" in draft
        assert "Одобрить" not in str(reply_for(126003))
        assert "отменён" in choose(3, 4, "Отменить")
        assert "не нашёл" in ask(5, "/post quiz НЕИЗВЕСТНАЯ ТЕМА").lower()
        assert len(state()) == before

        assert "с подтверждением" in ask(6, "/channel approval")
        assert "выключен" in ask(7, "/post results")
        ask(8, "/channel audience on")
        draft = ask(9, "/post poll")
        assert "Опрос" in draft and "Облигации" in draft and "Верный ответ" not in draft
        assert "подтверждена" in choose(9, 10)
        assert len(state()) == before+1
        sent = state()[-1]
        poll = sent["poll"]
        assert sent["chat"]["id"] == channel and poll["type"] == "regular" and poll["is_anonymous"] is True
        assert poll["question"].startswith("Демо · ") and poll["question"] in draft
        assert "correct_option_ids" not in poll and "explanation" not in poll
        assert "пока не прислал" in ask(11, "/post results")
        tally(12, "unknown", [0, 5, 0, 0])
        tally(13, poll["id"], [0, 5])
        tally(15, poll["id"], [7, 1, 0, 0])
        tally(14, poll["id"], [0, 4, 0, 0])
        assert sql("SELECT count(*) FROM updates WHERE update_id BETWEEN 126012 AND 126015") == "0"
        assert "Облигации — 7" in ask(16, "/post results")
        assert sql(f"SELECT topic,votes FROM poll_topics({scope}) LIMIT 1") == "Облигации|7"
        assert sql(f"SELECT topic FROM audience_topics({scope}) LIMIT 1") == "Облигации"
        assert "голосов 7" in ask(17, "/channel audience")

        quiz = ask(18, "/post activity")
        assert "Викторина" in quiz and "Верный ответ — 300 ₽" in quiz
        job, preview = reply_for(126018)
        token = preview["reply_markup"]["inline_keyboard"][0][0]["callback_data"]
        assert "подтверждена" in choose(18, 19)
        assert post(port, callback(126019, token, job, topic)) == 200
        assert len(state()) == before+2
        sent = state()[-1]["poll"]
        correct, = sent["correct_option_ids"]
        assert sent["type"] == "quiz" and sent["options"][correct]["text"] == "300 ₽"
        assert sent["explanation"] in quiz and sent["question"] in quiz
        assert sql(f"SELECT e.operation,e.state FROM channel_deliveries d JOIN external_operations e USING(job_id) "
                   f"WHERE d.version_id={job} AND e.operation LIKE 'channel.%'") == "channel.sendPoll|simulated"
        assert "Открыть пост" in ask(20, f"/archive #{job}")
        tally(33, sent["id"], [3, 1, 2], True)
        tally(34, sent["id"], [0, 6, 0])
        assert "Верных ответов — 1 из 6" in ask(35, "/post results")
        followup = ask(36, "/post activity")
        assert "верных ответов 1 из 6" in followup and "Облигации. В каком месте" in followup
        assert "верных ответов" not in sql(f"SELECT public_payload FROM post_versions WHERE id={reply_for(126036)[0]}")
        assert "отменён" in choose(36, 37, "Отменить")
        assert "облигаций" in ask(21, "/post quiz облигации")
        assert "Верный ответ — 360 ₽" in reply_for(126021)[1]["text"]
        state(admin=False)
        try:
            assert "прав администратора" in choose(21, 22)
        finally:
            state(admin=True)
        assert len(state()) == before+2
        assert "Опрос" in ask(23, "/post poll риски")
        state(reject_message=True)
        assert "отклонил" in choose(23, 24)
        assert len(state()) == before+2
        assert sql("SELECT e.state FROM external_operations e JOIN jobs j ON e.job_id=j.id "
                   "WHERE j.update_id=126024 AND operation='channel.sendPoll'") == "failed"
        ask(25, "/channel audience off")
        tally(26, poll["id"], [8, 1, 1, 0], True)
        assert sql(f"SELECT count(*) FROM poll_totals WHERE space_id={scope}") == "0"
        assert "выключен" in ask(27, "/post results")
        assert "Опрос" in ask(28, "/post poll")
        state(lost=True)
        assert "неизвестен" in choose(28, 29)
        assert "Викторина" in ask(30, "/post quiz риски")
        assert "несверенная отправка" in choose(30, 31)
        assert len(state()) == before+3
        lost = reply_for(126028)[0]
        assert "подтверждена владельцем" in ask(32, f"/post verify {lost} {state()[-1]['message_id']}")
        assert len(state()) == before+3
        assert sql(f"SELECT count(*) FROM poll_totals WHERE space_id={scope}") == "0"
        assert "Опрос" in ask(38, "/post activity")
        previous, buttons = reply_for(126038)
        old = buttons["reply_markup"]["inline_keyboard"][0][0]["callback_data"]
        assert "Опрос" in ask(39, "/post poll валюта")
        assert post(port, callback(126040, old, previous, topic)) == 200
        assert sql("SELECT count(*) FROM updates WHERE update_id=126040") == "0"
        latest = reply_for(126039)[0]
        try:
            sql(f"UPDATE post_versions SET public_payload=jsonb_set(public_payload,'{{poll,is_anonymous}}','false') WHERE id={latest}")
            assert "устарело" in choose(39, 41)
        finally:
            sql(f"UPDATE post_versions SET public_payload=project_post(post_versions) WHERE id={latest}")
        assert "отменён" in ask(42, "/post cancel")
        assert "только черновики" in ask(43, "/channel draft")
        settings = f"FROM schedule_settings WHERE bot_id={BOT} AND owner_id={OWNER}"
        if not sql(f"SELECT zone {settings}"):
            ask(48, "/timezone UTC")
        slot = sql("SELECT to_char((publication_clock()+interval '2 hours') AT TIME ZONE zone,'YYYY-MM-DD HH24:MI') "
                   + settings)
        first = ask(44, "/post quiz акции")
        planned = ask(49, f"/post at {slot}")
        assert slot in planned and "v2" in planned
        assert "с подтверждением" in ask(45, "/channel approval")
        second = ask(46, "/post")
        assert slot in second and "v3" in second and first.split("\n\n")[1] == second.split("\n\n")[1]
        assert sql(f"SELECT v.release_at=prior.release_at AND v.release_at>publication_clock() "
                   f"FROM post_versions v JOIN post_versions prior USING(root_id) "
                   f"WHERE v.id={reply_for(126046)[0]} AND prior.id={reply_for(126049)[0]}") == "t"
        assert "отменён" in choose(46, 47, "Отменить")
        assert len(state()) == before+3
    print("Activities: native polls, verified answers, audience feedback, consent, rejection and recovery ok", flush=True)
