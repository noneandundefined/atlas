"""Two-file assignment with a missing time zone, including a worker restart."""
from handoff import (ENV, GATEWAY, IDS, REQUEST, TOPIC, gateway, message, post, result,
                     say, send, setup, source_files, sql, worker)


def main():
    ENV.update(TELEGRAM_TRANSPORT="fixture", EXTERNAL_WRITES="false", PUBLISH_MODE="draft", TRADING_MODE="off")
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        setup(port)
    ENV.update(EXTERNAL_WRITES="true", PUBLISH_MODE="approval")
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        ids = source_files(port)
        assert "часовой пояс" in say(port, REQUEST)
        assert "Неизвестный" in say(port, "пояс Invalid/Zone")
        assert sql("SELECT count(*) FROM work_items") == "0"
    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        number = next(IDS)
        event = message(number, text="пояс Asia/Yekaterinburg", message_thread_id=TOPIC)
        assert post(port, event) == post(port, event) == 200
        job, _, payload = result(number)
        assert "18:00" in payload["caption"] and "github.com/" in payload["caption"], payload
        assert sql(f"SELECT count(*) FROM prompts WHERE resumed_by={job}") == "1"
        assert sql(f"SELECT count(*) FROM lesson_assignments WHERE job_id={job} "
                   f"AND zone='Asia/Yekaterinburg' AND lesson->'sources'='{ids}'::jsonb") == "1"
        assert "уже создана" in say(port, f"/retry_board {job}")
        assert sql("SELECT count(*) FROM work_items") == "1"
    print("Assignment: invalid time zone, restart, duplicate answer and one task ok")


if __name__ == "__main__":
    main()
