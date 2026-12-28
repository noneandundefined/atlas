"""Ordinary owner requests can grant two scoped editorial permissions, quoted data cannot."""
from integration import ENV, message, post, reply_for, sql, worker
from planning import send


def run(port):
    assert ENV.get("ATLAS_TEST_ASSISTANT") == "1"
    assert ENV.get("TELEGRAM_TRANSPORT", "local") == "local"
    topic, channel = 6198, -1009872123418
    combined = "Включи анализ комментариев и фоновые авторские колонки"
    scope = "(SELECT memory_id FROM updates WHERE update_id=129801)"
    settings = f"""SELECT EXISTS (SELECT FROM channel_audience WHERE space_id=b.space_id),
                          b.author_since IS NOT NULL,p.mode,p.schedule_id IS NULL
                   FROM channel_bindings b JOIN channel_policies p USING(space_id,channel_id)
                   WHERE b.space_id={scope}"""

    def submit(number, text, **fields):
        ev = message(129800+number, text=text, message_thread_id=topic, **fields)
        assert post(port, ev) == post(port, ev) == 200

    def ask(number, text, **fields):
        submit(number, text, **fields)
        return reply_for(129800+number)[1]["text"]

    assert sql("""SELECT count(*) FROM unnest(ARRAY[
        'Не включай анализ аудитории', 'Не надо включать авторские колонки',
        '«Включи анализ комментариев»', 'Напиши в посте включи авторские колонки',
        'Включи анализ аудитории и не включай авторские колонки',
        'Включи анализ комментариев и фоновые авторские колонки?',
        'Как включить анализ аудитории?', 'Можешь включить анализ аудитории?',
        'Отключи анализ аудитории', 'Сбрось статистику комментариев',
        'Включи авторские колонки и опубликуй без проверки']) AS x
        WHERE editorial_setting_intent(x) IN ('audience_on','author_on','both')""") == "0"
    assert sql("""SELECT count(*) FROM unnest(ARRAY[
        'prompt_id','assistant_action','quoted','reply_to','shortcut','file_id',
        'button','callback_id','forward_origin','input_skipped','unexpected']) AS field
        WHERE plain_editorial_input('{"kind":"assistant","update_id":4,"message_id":40,"topic_id":5,
                                       "text":"Включи анализ аудитории"}'::jsonb||
                                       jsonb_build_object(field,true),4,5)""") == "0"
    assert sql("""SELECT assistant_command('{"action":"audience_on"}') IS NULL
                   AND assistant_command('{"action":"author_on"}') IS NULL
                   AND assistant_command('{"action":"reader_feedback","enabled":true}') IS NULL""") == "t"

    with worker(), worker("--fast"):
        assert "Сначала подключи" in ask(1, combined)
        assert "Перешли" in ask(2, "/channel connect")
        origin = dict(type="channel", message_id=71, date=1600000000, chat=dict(type="channel", id=channel))
        assert "Канал подключён" in ask(3, "Пример", forward_origin=origin)
        assert "выключена" in ask(4, "Включи анализ аудитории?")
        assert "выключен" in ask(5, "Включены ли авторские колонки?")
        ask(6, combined, reply_to_message={"message_id": 1912345})
        ask(7, combined, forward_origin=dict(type="user", date=1600000000, sender_user={"id": 318}))
        ask(8, combined, entities=[dict(type="blockquote", offset=0, length=len(combined))])
        assert "выключена" in ask(9, "Не включай анализ аудитории")
        ask(10, "Напиши авторский пост", entities=[dict(type="pre", offset=0, length=21)])
        assert sql("""SELECT count(*) FROM updates WHERE update_id BETWEEN 129806 AND 129810
                      AND (event->>'natural_setting' IN ('audience_on','author_on','both')
                           OR event->>'text'='/post author')""") == "0"
        assert sql(settings) == "f|f|draft|t"

    # Remove the model route only from this isolated job snapshot.
    submit(11, combined)
    sql("UPDATE updates SET task_profiles=task_profiles-'posts' WHERE update_id=129811")
    submit(22, combined)
    sql("""UPDATE updates SET event=jsonb_set(event,'{setting_binding}','0') WHERE update_id=129822""")
    with worker(), worker("--fast"):
        assert "Посты" in reply_for(129811)[1]["text"]
        assert "изменился" in reply_for(129822)[1]["text"]
        assert sql(settings) == "f|f|draft|t"
        answer = ask(12, combined)
        assert "анализ аудитории" in answer and "Авторские колонки" in answer and "/" not in answer
        assert sql(settings) == "t|t|draft|t"
        assert "Ожидаю" in ask(13, "Покажи аудиторию")
        assert "редакци" in ask(14, "Что с редакцией?").casefold()
        assert "Сначала подключи" in send(port, 129815, combined, topic+1)
        assert sql("SELECT count(*) FROM channel_audience WHERE space_id="
                   "(SELECT memory_id FROM updates WHERE update_id=129815)") == "0"
        enabled = sql(f"SELECT enabled_at FROM channel_audience WHERE space_id={scope}")
        assert "Ожидаю" in ask(16, "Отключи анализ аудитории и удали комментарии")
        assert sql(f"SELECT enabled_at FROM channel_audience WHERE space_id={scope}") == enabled
        assert sql(settings) == "t|t|draft|t"

        # Existing explicit commands still work. Enable each option independently.
        ask(17, "/channel author off")
        ask(18, "/channel audience off")
        assert sql(settings) == "f|f|draft|t"
        assert "Ожидаю" in ask(19, "Учитывай комментарии и реакции под постами")
        assert sql(settings) == "t|f|draft|t"
        answer = ask(20, "Включи, пожалуйста, авторские колонки по расписанию!")
        assert "Авторские колонки" in answer and "/" not in answer
        assert sql(settings) == "t|t|draft|t"
        assert sql("""SELECT count(*) FROM model_usage m JOIN jobs j ON m.job_id=j.id
                      WHERE j.update_id IN (129801,129804,129805,129811,129812,129813,129814,129819,129820)""") == "0"
        assert sql(f"SELECT count(*) FROM post_versions WHERE space_id={scope}") == "0"
        assert "Канал отключён" in ask(21, "/channel disconnect")
    print("Natural editorial settings: scoped consent, summaries, no model grants, quoted input and failures ok")
