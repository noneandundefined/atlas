"""Exercise the desk through real Telegram updates, isolated SQL and the local Bot API."""
from channel import state
from channel_binding import FIXED_CLOCK
from integration import ENV, callback, message, post, reply_for, sql, wait_for, worker
from office_tests import media
from planning import identifier, press, scheduled, send, tick


def check_variants():
    # A shipment (поставка) must not be interpreted as a rate (ставка).
    assert sql("""
        WITH examples AS (
            SELECT title,marker,jsonb_populate_record(NULL::news_observations,
                jsonb_build_object('kind','api','title',title,'fact',title,'event_key','demo')) n
            FROM (VALUES ('Поставки нефти в порты','баррель'),('Ставка налога на доходы','удержаний'),
                ('Брокер меняет тариф','выписку'),('Паи биржевого фонда','фонды'),
                ('Купон облигации','календарь'),('Решение по дивидендам','выплату'),
                ('Акционерное общество опубликовало отчётность','выручка')) v(title,marker)
        )
        SELECT count(*),count(DISTINCT body),bool_and(strpos(body,title)>0 AND story_voice(body,n)=voice),
               bool_and(strpos(body,marker)>0) FILTER (WHERE voice='case')
        FROM examples CROSS JOIN LATERAL editorial_stories(n)
    """) == "49|49|t|t"
    assert sql("""
        SELECT count(DISTINCT dilemma) FROM generate_series(1,20) i CROSS JOIN LATERAL
        editorial_angles(jsonb_populate_record(NULL::news_observations,jsonb_build_object(
            'title','Решение ФРС','fact','Заседание завершено.','event_key',i)))
    """) == "2"


def check_monitors(scope):
    # No scheduler or Wallet account. Exercise the same completed rows the
    # monitors create, including withdrawal of consent and stale evidence.
    pick = """SELECT CASE WHEN body LIKE '%Wallet MCP%' THEN 'signal'
                       WHEN body LIKE '%маркер обзора%' THEN 'news' ELSE 'activity' END
                FROM (SELECT desk_backup(c,u,j.id,publication_clock(),'UTC','Тест')->>'text' AS body
                      FROM updates u JOIN jobs j USING(bot_id,update_id)
                      JOIN channel_policies c ON c.space_id=u.memory_id WHERE u.update_id=127018) x;"""
    results = sql(f"""
        BEGIN;
        INSERT INTO walt_settings(space_id,mode) VALUES({scope},'readonly')
            ON CONFLICT(space_id) DO UPDATE SET mode='readonly';
        INSERT INTO wallet_notifications(space_id,enabled) VALUES({scope},true)
            ON CONFLICT(space_id) DO UPDATE SET enabled=true,muted_by_owner=false;
        INSERT INTO market_runs(job_id,space_id,mode,source_job,snapshot,decision,shown,valid_until)
            SELECT id,{scope},'signal',id,jsonb_build_object('reason','ready',
                    'closed_ms',floor(extract(epoch FROM now())*1000)::bigint-2,
                    'instrument',jsonb_build_object('mode','fixture','venue','Wallet MCP · Walt',
                        'contract','BTC-USDC','price_type','mark')),
                    '{{"levels":{{"side":"long"}},"status":"candidate"}}',true,now()+interval '10 minutes'
            FROM jobs WHERE update_id=127017;
        {pick}
        UPDATE wallet_notifications SET enabled=false,muted_by_owner=true WHERE space_id={scope};
        SAVEPOINT disabled;
        {pick}
        ROLLBACK TO disabled;
        INSERT INTO market_news_watch(space_id,enabled) VALUES({scope},true)
            ON CONFLICT(space_id) DO UPDATE SET enabled=true;
        SELECT queue_market_news(u,j.id,jsonb_build_object('text','Учебная новость, маркер обзора для тестирования редакции.',
               'sources',jsonb_build_array('https://a.example','https://b.example','https://c.example')))
            FROM updates u JOIN jobs j USING(bot_id,update_id) WHERE u.update_id=127017;
        {pick}
        UPDATE updates SET event=event||jsonb_build_object('web_checked',now()-interval '7 hours')
            WHERE memory_id={scope} AND event ? 'scan_job';
        {pick}
        ROLLBACK;
    """)
    assert results.split() == ["signal", "activity", "news", "activity"], results


def run(port):
    assert ENV.get("ATLAS_TEST_ASSISTANT") == "1"
    assert ENV.get("TELEGRAM_TRANSPORT", "local") == "local"
    topic, channel = 6099, -1004321123402
    scope = "(SELECT memory_id FROM updates WHERE update_id=127001)"

    def ask(number, command):
        return send(port, 127000 + number, command, topic)

    def upcoming(schedule):
        instant = sql(f"SELECT next_at FROM schedules WHERE id={schedule}")
        sql("CREATE OR REPLACE FUNCTION publication_clock() RETURNS timestamptz LANGUAGE sql STABLE "
            f"AS $$ SELECT '{instant}'::timestamptz $$")
        tick(instant)
        tick(instant)
        return reply_for(scheduled(schedule))

    def invoke(view, number, label):
        job, payload = view
        token = next(b["callback_data"] for row in payload["reply_markup"]["inline_keyboard"]
                     for b in row if b["text"] == label)
        event = callback(127000 + number, token, job, topic)
        assert post(port, event) == post(port, event) == 200
        wait_for(f"SELECT state FROM jobs WHERE update_id={127000+number}", "succeeded", 18)

    sql(FIXED_CLOCK)
    try:
        check_variants()
        before = len(state(admin=True, offline=False, conflict=False, changed=False, lost=False))
        with worker(), worker("--fast"):
            assert "Перешли" in ask(1, "/channel connect")
            origin = dict(type="channel", message_id=71, date=1600000000, chat=dict(type="channel", id=channel))
            assert post(port, message(127002, forward_origin=origin, message_thread_id=topic, text="Пост")) == 200
            assert "Канал подключён" in reply_for(127002)[1]["text"]
            assert "Следующая подача" in press(port, 127002, 127003, "📰 Редакция", topic)
            assert "Опрос" in press(port, 127003, 127004, "🔎 Что выложить сегодня", topic)
            assert "отменён" in ask(5, "/post cancel")
            assert "Викторина" in ask(6, "Создай викторину для канала про комиссии")
            assert "отменён" in ask(7, "/post cancel")
            assert "Опрос" in ask(8, "Сделай опрос для канала")
            assert "отменён" in ask(9, "/post cancel")
            assert len(state()) == before
            assert "с подтверждением" in ask(10, "/channel approval")
            source = identifier(ask(11, "/editor source https://news.example.org/api"))
            assert "разрешён" in ask(12, f"/feed {source} api С атрибуцией")
            assert post(port, message(127013, text="Что выложить сегодня?", message_thread_id=topic)) == 200
            initial = media(127013)
            job = initial[0]
            assert "**" in initial[1]["caption"] and "\n> " in initial[1]["caption"]
            assert sql(f"SELECT voice FROM editorial_trials WHERE job_id={job}") == "case"
            assert sql(f"SELECT count(*) FROM post_versions WHERE space_id={scope} AND state='draft'") == "1"
            assert sql("SELECT count(*) FROM post_versions v JOIN news_observations n ON n.id=v.observation_id "
                       f"WHERE v.id={job} AND supported_text(replace(v.body,'12','999'),n)") == "0"
            invoke(initial, 14, "🔄 Другая подача")
            alternate = media(127014)
            revised = alternate[0]
            assert sql(f"SELECT state FROM post_versions WHERE id={job}") == "replaced"
            assert sql(f"SELECT preference FROM editorial_trials WHERE job_id={job}") == "-1"
            assert sql(f"SELECT p.body<>v.body AND p.observation_id=v.observation_id AND p.image=v.image "
                       f"FROM post_versions p,post_versions v WHERE p.id={job} AND v.id={revised}") == "t"
            invoke(alternate, 15, "👍 Чаще так")
            assert sql(f"SELECT preference FROM editorial_trials WHERE job_id={revised}") == "1"
            assert "👍 Учтено" in str(media(127015))
            assert len(state()) == before
            invoke(media(127015), 16, "Одобрить")
            assert "подтверждена" in reply_for(127016)[1]["text"]
            assert len(state()) == before+1
            public = state()[-1]
            assert "Чаще так" not in public["caption"] and "Для следующего" not in public["caption"]
            assert "https://news.example.org/event/" in public["caption"] and public["caption_entities"]
            assert "Последние пробы" in ask(17, "Открой редакцию")
            assert "уже использованы" in ask(18, "/post new")
            assert "предлагаю вопрос" in ask(19, "/post radar")
            state(offline=True)
            assert "Не все ленты ответили" in ask(20, "/post radar")
            check_monitors(scope)
            assert len(state()) == before+1
            assert "один запрос" in ask(25, "/channel author on")
            copy = ask(26, "/post radar")
            assert "Авторский черновик" in copy and "Вклад закончился" in copy, copy
            review = press(port, 127026, 127027, "В редакцию", topic)
            assert "Текст без фото" in review and "Вклад закончился" in review and "Одобрить" in str(reply_for(127027))
            assert "👎 Реже так" in str(reply_for(127027))
            assert "отменён" in ask(28, "/post cancel")
            assert "повторяет" in ask(29, "/post author")
            assert sql("SELECT t.issue,t.preference FROM editorial_trials t JOIN jobs j ON j.id=t.job_id "
                       "WHERE j.update_id=127029") == "opening|-1"
            assert sql("SELECT (column_request(c,u,j.id,NULL)#>>'{context,editorial_experiment,correction}') LIKE '%repeat%' "
                       "FROM updates u JOIN jobs j USING(bot_id,update_id) JOIN channel_policies c ON c.space_id=u.memory_id "
                       "WHERE u.update_id=127029") == "t"
            if not sql("SELECT zone FROM schedule_settings"):
                assert "сохранён" in ask(31, "/timezone UTC")
            assert "09:00" in ask(32, "/channel time 09:00")
            schedule = int(sql(f"SELECT schedule_id FROM channel_policies WHERE space_id={scope}"))
            first, poll = upcoming(schedule)
            assert "предлагаю вопрос" in poll["text"]
            assert sql(f"SELECT count(*) FROM model_usage WHERE job_id={first}") == "0"
            second, column = upcoming(schedule)
            assert "Авторский черновик" in column["text"] and "пекарню" in column["text"], column["text"]
            assert sql(f"SELECT count(*) FROM schedule_runs WHERE schedule_id={schedule}") == "2"
            assert sql(f"SELECT count(*) FROM model_usage WHERE job_id={second}") == "1"
            assert "выключены" in ask(30, "/channel author off")
            assert len(state()) == before+1
            assert "пауза" in ask(21, "/channel pause")
            assert "на паузе" in ask(22, "/post radar")
            assert "очищен" in ask(23, "/channel memory clear")
            assert sql(f"SELECT count(*) FROM editorial_trials WHERE space_id={scope}") == "0"
            assert "Канал отключён" in ask(24, "/channel disconnect")
    finally:
        state(offline=False)
        sql("CREATE OR REPLACE FUNCTION publication_clock() RETURNS timestamptz LANGUAGE sql STABLE AS $$ SELECT now() $$")
    print("Desk: topic selection, confirmed copy, experiment feedback, manual approval, fallback and reset ok", flush=True)
