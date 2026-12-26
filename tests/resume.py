"""Two-file assignment with a missing time zone, including a worker restart."""
from handoff import (ENV, GATEWAY, IDS, REQUEST, TOPIC, click, clock, gateway, identifier,
                     message, post, result, say, scheduled, send, setup, source_files, sql, state, tick, worker)


def bind_channel(port):
    assert "Перешли" in say(port, "/channel connect")
    number = next(IDS)
    origin = dict(type="channel", message_id=8, date=1600000000,
                  chat=dict(type="channel", id=-1009876543210, title="fixture"))
    assert post(port, message(number, text=None, forward_origin=origin, message_thread_id=TOPIC)) == 200
    assert "Канал подключён" in result(number)[2]["text"]
    assert "с подтверждением" in say(port, "/channel approval")


def main():
    ENV.update(TELEGRAM_TRANSPORT="fixture", EXTERNAL_WRITES="false", PUBLISH_MODE="draft", TRADING_MODE="off")
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        setup(port)
    ENV.update(ATLAS_TEST_ASSISTANT="1", ATLAS_CHANNEL_BINDING="true", EXTERNAL_WRITES="true", PUBLISH_MODE="approval")
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        bind_channel(port)
        ids = source_files(port)
        assert "часовой пояс" in say(port, REQUEST)
        assert sql("SELECT count(*) FROM updates WHERE event ? 'assistant_action' "
                   "AND event#>>'{assignment_plan,steps,1}'='draft'") == "1"
        assert "Неизвестный" in say(port, "пояс Invalid/Zone")
        assert sql("SELECT count(*) FROM work_items") == "0"
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        number = next(IDS)
        event = message(number, text="пояс Asia/Yekaterinburg", message_thread_id=TOPIC)
        assert post(port, event) == post(port, event) == 200
        item = result(number)
        job, _, payload = item
        assert "18:00" in payload["caption"] and "github.com/" in payload["caption"], payload
        assert sql(f"SELECT count(*) FROM prompts WHERE resumed_by={job}") == "1"
        assert sql(f"SELECT count(*) FROM lesson_assignments WHERE job_id={job} "
                   f"AND zone='Asia/Yekaterinburg' AND lesson->'sources'='{ids}'::jsonb") == "1"
        draft = click(port, item, "В редакцию")
        assert "18:00" in draft[2]["caption"]
        body = sql(f"SELECT body FROM post_versions WHERE id={job}")
        edit = send(port, "/post edit "+body.split(". ", 1)[1].replace(". ", ".\n"))
        assert sql(f"SELECT state FROM post_versions WHERE id={job}") == "replaced"
        click(port, draft, "Одобрить", stale=True)
        slot = identifier(click(port, edit, "Одобрить")[2]["text"])
        assert not state()
        assert "уже создана" in say(port, f"/retry_board {job}")
        assert sql("SELECT count(*) FROM work_items") == "1"
        assert "В работе" in say(port, f"/move lesson:{job} doing")
        assert "О чём" in say(port, "Сделай урок и заведи по нему карточку в Notion")
        topic = send(port, "Облигации")
        assert "notion.so/" in topic[2]["caption"]
        assert sql(f"SELECT count(*) FROM post_versions WHERE root_id={topic[0]}") == "0"
        assert "уже создана" in say(port, f"/retry_board {topic[0]}")
        assert sql("SELECT count(*) FROM work_items") == "2"
        say(port, "Не создавай задачу в Notion")
        assert sql("SELECT count(*) FROM work_items") == "2"
        say(port, "/actions board off")
        assert sql("SELECT NOT board FROM action_policies") == "t"
        other = send(port, "Для отчёта в пятницу подготовь пост на послезавтра в 11:15. "
                           "Создай задачу в Notion и сделай урок про облигации.")
        assert "11:15" in other[2]["caption"] and "отключена" in other[2]["caption"]
        assert sql(f"SELECT count(*) FROM post_versions WHERE root_id={other[0]} AND note IS NOT NULL") == "1"
        assert sql("SELECT count(*) FROM work_items") == "2"
        say(port, "/actions board on")
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        assert "notion.so/" in say(port, f"/retry_board {other[0]}")
        assert "уже создана" in say(port, f"/retry_board {other[0]}")
        assert sql("SELECT count(*) FROM work_items") == "3"
        assert sql("SELECT count(*) FROM post_versions") == "3"
        assert not state()
        sql("CREATE TABLE editorial_time AS SELECT next_at AS instant FROM schedules WHERE id="+str(slot)+
            "; CREATE OR REPLACE FUNCTION publication_clock() RETURNS timestamptz LANGUAGE sql STABLE "
            "AS $$ SELECT instant FROM editorial_time $$")
        due = sql("SELECT instant FROM editorial_time")
        assert tick(due) == 1 and tick(due) == 0
        assert "t.me/c/" in result(scheduled(slot))[2]["text"]
        assert len(state()) == 1 and state()[0]["caption"] == sql(f"SELECT caption FROM post_versions WHERE id={edit[0]}")
    print("Assignment: model routing, prompts, restart, board retry, one approved edit delivered", flush=True)
    automatic()


def automatic():
    ENV.update(PUBLISH_MODE="auto")
    clock("2031-02-01 03:00+00")
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        feed = identifier(say(port, "/editor source https://news.example.org/api"))
        assert "разрешён" in say(port, f"/feed {feed} api С атрибуцией")
        assert "09:00" in say(port, "/channel time 09:00")
        schedule = int(sql("SELECT id FROM schedules WHERE purpose='edition' AND enabled"))
    # A clock tick already queued at consent time is a draft, even if the
    # regular worker receives it after the confirmation.
    assert tick(clock("2031-02-01 04:00+00")) == 1
    pending = scheduled(schedule)
    sql(f"UPDATE jobs SET available_at=now()+interval '1 hour' WHERE update_id={pending}")
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        prompt = send(port, "/channel auto")
        assert "news.example.org" in prompt[2]["text"] and "-1009876543210" in prompt[2]["text"]
        assert sql("SELECT count(*) FROM channel_policies WHERE auto_grant IS NOT NULL") == "0"
        assert "включена" in click(port, prompt, "Включить автопубликацию")[2]["text"]
        click(port, prompt, "Включить автопубликацию", stale=True)
        sql(f"UPDATE jobs SET available_at=now() WHERE update_id={pending}")
        assert "Настройки изменились" in result(pending)[2]["text"] and len(state()) == 1
        due = clock("2031-02-02 04:00+00")
        assert tick(due) == 1 and tick(due) == 0
        assert "t.me/c/" in result(scheduled(schedule))[2]["text"]
        assert len(state()) == 2
        assert "пауза" in say(port, "/channel pause")
        tick(clock("2031-02-03 04:00+00"))
        assert len(state()) == 2
        assert "активен" in say(port, "/channel resume")
        state(lost=True)
        due = clock("2031-02-04 04:00+00")
        assert tick(due) == 1
        lost = result(scheduled(schedule))
        assert "неизвестен" in lost[2]["text"]
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        assert tick(due) == 0 and len(state()) == 3
        assert "несверенная" in say(port, "/channel auto")
        assert "вручную" in say(port, f"/post verify {lost[0]} {state()[-1]['message_id']}")
        assert "выключена" in say(port, "/channel time 10:00")
        assert sql("SELECT count(*) FROM channel_bindings WHERE auto_spec IS NOT NULL") == "0"
    print("Bound auto: explicit grant, pause, duplicate tick, lost receipt, restart and schedule change ok")


if __name__ == "__main__":
    main()
