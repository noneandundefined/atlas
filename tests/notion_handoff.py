"""A04. A personal assignment still needs approval in a channel with auto enabled."""
from handoff import (ENV, GATEWAY, IDS, NOTION, OUT, TOPIC, assign_content_models, click, clock,
                     gateway, identifier, material, message, pdf_text, post, report_schedule, result,
                     say, scheduled, send, setup, source_files, sql, state, tick, worker)
from resume import bind_channel


def check_notion_binding():
    # Freeze the initial destination across a question and a gateway restart.
    # Keep actual writes off and exercise the direct target check in SQL.
    initial = "ee5695f1-d287-4be2-b704-89c075bb09dd"
    changed = "de5695f1-d287-4be2-b704-89c075bb09dd"
    with gateway(GATEWAY, dict(ENV, ATLAS_TELEGRAM_NOTION_SOURCE=initial)) as port, worker(), worker("--fast"):
        say(port, "/actions board off")
        assert "О чём" in say(port, "Сделай урок и заведи по нему карточку в Notion")
    with gateway(GATEWAY, dict(ENV, ATLAS_TELEGRAM_NOTION_SOURCE=changed)) as port, worker(), worker("--fast"):
        task = send(port, "Облигации")[0]
        retry = send(port, f"/retry_board {task}")[0]
        assert sql(f"SELECT event#>>'{{assignment_plan,notion_source}}' FROM jobs JOIN updates USING(bot_id,update_id) "
                   f"WHERE id={task}") == initial
        for job in (task, retry):
            check = ("SELECT office_step(j.bot_id,u.owner_id,j.id,j.attempt,jsonb_build_object('op','prepare',"
                     "'targets',jsonb_build_object('notion','direct/notion/'||jsonb_build_object('source','SOURCE')::text)))"
                     f"->>'text' FROM jobs j JOIN updates u USING(bot_id,update_id) WHERE j.id={job}")
            assert "Источник Notion изменился" in sql(check.replace("SOURCE", changed))
            assert "Источник Notion изменился" not in sql(check.replace("SOURCE", initial))
        assert sql(f"SELECT count(*) FROM work_items WHERE job_id={task}") == "0"


def main():
    ENV.update(TELEGRAM_TRANSPORT="fixture", EXTERNAL_WRITES="false", PUBLISH_MODE="draft", TRADING_MODE="off")
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        setup(port)

    ENV.update(EXTERNAL_WRITES="true", PUBLISH_MODE="auto")
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        assign_content_models(port)
        assert "сохранён" in say(port, "/timezone Asia/Yekaterinburg")
        assert "notion" in say(port, "/board notion")
        weekly, sunday, date = report_schedule(port)

    ENV.update(ATLAS_TEST_ASSISTANT="1", ATLAS_CHANNEL_BINDING="true")
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        bind_channel(port)
        feed = identifier(say(port, "/editor source https://news.example.org/api"))
        assert "разрешён" in say(port, f"/feed {feed} api С атрибуцией")
        assert "09:00" in say(port, "/channel time 09:00")
        consent = send(port, "/channel auto")
        assert "включена" in click(port, consent, "Включить автопубликацию")[2]["text"]
        # Keep the unrelated news tick outside this simulated report window.
        sql(f"UPDATE schedules SET next_at='{sunday}'::timestamptz+interval '11 hours' WHERE purpose='edition'")
        ids = source_files(port)
        number = next(IDS)
        event = message(number, text=NOTION, message_thread_id=TOPIC)
        assert post(port, event) == post(port, event) == 200
        start = result(number)
        assert sql(f"SELECT count(*) FROM lesson_assignments WHERE job_id={start[0]} AND report_id={weekly} "
                   f"AND lesson->'sources'='{ids}'::jsonb AND board='notion'") == "1"
        assert sql(f"SELECT event#>>'{{assignment_plan,board}}' FROM updates WHERE update_id={number}") == "notion"
        caption = start[2]["caption"]
        assert "ждёт одобрения" in caption and "notion.so/" in caption and "22:00" in caption
        assert sql(f"SELECT count(*) FROM work_items WHERE job_id={start[0]} AND remote_id IS NOT NULL") == "1"
        assert sql(f"SELECT count(*) FROM post_versions WHERE root_id={start[0]} AND state='draft' AND note IS NULL "
                   "AND body LIKE 'Что изменилось?%175,80%' AND octet_length(image)>8") == "1"
        assert sql("SELECT count(*) FROM post_decisions") == "0" and not state()
        pages = click(port, start, "Экспортировать")
        pdf = pdf_text(material(pages))
        assert pdf.count("\f") == 5 and pdf.count("?") == 3 and "175,80" in pdf
        draft = click(port, pages, "В редакцию")
        assert "175,80" in draft[2]["caption"]
        approval = click(port, draft, "Одобрить")
        slot = identifier(approval[2]["text"])
        assert sql("SELECT count(*) FROM post_decisions WHERE NOT automatic") == "1" and not state()

    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        assert "уже создана" in say(port, f"/retry_board {start[0]}")
        assert tick(clock(date+" 17:59+05")) == 0 and not state()
        due = clock(date+" 18:00+05")
        assert tick(due) == 1 and tick(due) == 0
        receipt = result(scheduled(slot))[2]["text"]
        assert "t.me/c/" in receipt
        sent = state()
        assert len(sent) == 1 and "175,80" in sent[0]["caption"] and "notion.so" not in sent[0]["caption"]
        assert tick(clock(sunday)) == 1
        report = pdf_text(material(click(port, result(scheduled(weekly)), "PDF")))
        assert "Публикации — 1" in report and "notion.so/" in report and "t.me/c/" in report
        summary = say(port, "/progress")
        assert "Отчёт #" in summary and "notion.so/" in summary and "t.me/c/" in summary
        assert sql("SELECT count(*) FROM work_items") == "1"

    check_notion_binding()
    (OUT/"notion.md").write_text(
        "# Поручение с Notion при включённом автоматическом выпуске\n\n"
        "Изолированный прогон с эмуляторами. Все ссылки и данные тестовые.\n\n"
        f"**Владелец** прикрепил PDF и скриншот.\n\n{NOTION}\n\n**Atlas**\n\n{caption}\n\n"
        f"**Владелец** проверил пять карточек, открыл черновик и одобрил версию.\n\n{approval[2]['text']}\n\n"
        f"**Atlas** после перезапуска и наступления срока\n\n{receipt}\n\n"
        f"## Текст в канале\n\n{sent[0]['caption']}\n\n## Итоги в личном чате\n\n{summary}\n")
    print("handoff: A04 Notion, approval required in auto, restart, single delivery and weekly report ok", flush=True)


if __name__ == "__main__":
    main()
