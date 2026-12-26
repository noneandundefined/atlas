"""Synthetic owner, isolated PostgreSQL and local Telegram transport only."""
import json
import os
from pathlib import Path
import subprocess
import sys

from integration import ENV, GATEWAY, OWNER, gateway, message, pick, post, reply_for, sql, worker

sys.path.insert(0, "scripts")
from telegram_setup import tooken_prices


def main():
    assert os.environ["PGDATABASE"] == "atlas_test" and os.environ["PGHOST"] == "db"
    prices = Path("/run/atlas-seal/prices.json")
    prices.write_text(json.dumps(tooken_prices()))
    ENV.update(TELEGRAM_TRANSPORT="local", ATLAS_TOOKEN_IMPORT="true",
               ATLAS_MODEL_PRICES=str(prices), ATLAS_TURN_MICROUSD="10000",
               ATLAS_PROVIDER_TRANSPORT="direct", ATLAS_PROVIDER_CATALOG="deploy/local-providers.json",
               ATLAS_KEY_FILE="/run/atlas-seal/no-server-file")
    key = "tc_live_local_fixture_not_a_key"
    master = Path("/run/atlas-seal/master")
    with master.open("xb") as handle:
        os.fchmod(handle.fileno(), 0o400)
        handle.write(os.urandom(32))

    def enter(port, n):
        assert post(port, message(n, text="/providers")) == 200
        markup = str(reply_for(n)[1]["reply_markup"])
        assert "Tooken Club" in markup and not any(s in markup for s in ("OpenAI","Gemini","DeepSeek","Другой провайдер"))
        pick(port, n, n+1, "Tooken Club")
        menu = reply_for(n+1)[1]
        if "Заменить ключ" in str(menu):
            pick(port, n+1, n+100, "Заменить ключ")
            menu = reply_for(n+100)[1]
        assert "через Telegram" in menu["text"]

    with gateway(GATEWAY, ENV) as port, worker(), worker("--fast"):
        enter(port, 81001)
        assert post(port, message(81003, text=key, **{"from": {"id": OWNER+1}})) == 200
        assert post(port, message(81004, text=key, message_thread_id=87)) == 200
        reply_for(81004)
        assert sql("SELECT count(*) FROM tooken_keys") == "0"
        assert post(port, message(81005, text="/cancel")) == 200
        assert "отменён" in reply_for(81005)[1]["text"]
        assert post(port, message(81006, text=key)) == 200
        reply_for(81006)
        assert sql("SELECT count(*) FROM tooken_keys") == "0"

        enter(port, 81007)
        assert post(port, message(81009, text="wrong-token")) == 200
        assert "не сохранён" in reply_for(81009)[1]["text"]
        assert sql("SELECT count(*) FROM tooken_keys") == "0"

        enter(port, 81010)
        assert post(port, message(81012, text=key)) == 200
        assert post(port, message(81012, text=key)) == 200
        reply = reply_for(81012)[1]
        assert "сохранён" in reply["text"] and "удали" in reply["text"].lower()
        assert "DeepSeek V4.1 Flash 1214" in str(reply["reply_markup"])
        assert "gpt-image" not in str(reply["reply_markup"])
        pick(port, 81012, 81200, "DeepSeek V4.1 Flash 1214")
        review = reply_for(81200)[1]
        assert "deepseek-v4.1-flash-1214" in review["text"] and "Проверить и подключить" in str(review)
        assert sql("SELECT count(*) FROM tooken_keys") == "1"
        assert sql("SELECT count(*) FROM updates WHERE update_id=81012") == "1"
        assert sql("SELECT count(*) FROM prompts WHERE action='tooken_input'") == "0"
        for table, field in (("updates", "event"), ("outbox", "payload"), ("buttons", "selection"),
                             ("prompts", "selection"), ("chat_profiles", "profile")):
            assert sql(f"SELECT count(*) FROM {table} WHERE strpos({field}::text,'local_fixture_not_a_key')>0") == "0"
        assert sql("SELECT count(*) FROM model_usage m JOIN jobs j ON m.job_id=j.id WHERE update_id>=81001 AND update_id<=81012") == "0"

    subprocess.run([sys.argv[1]], env=ENV, check=True)
    original = sql("SELECT md5(sealed) FROM tooken_keys")
    # Keep local menu IDs for the gateway. The worker now exercises deleteMessage
    # against the isolated Telegram fixture, including the exact payload shape.
    ENV.update(TELEGRAM_TRANSPORT="fixture")
    with gateway(GATEWAY, dict(ENV, TELEGRAM_TRANSPORT="local")) as port, worker(), worker("--fast"):
        enter(port, 81013)
        assert post(port, message(81015, text=key)) == 200
        notice = reply_for(81015)[1]["text"]
        assert "сохранён" in notice and "вручную" not in notice
        assert original != sql("SELECT md5(sealed) FROM tooken_keys")
        enter(port, 81016)
        sql("UPDATE prompts SET expires_at=now() WHERE action='tooken_input'")
        current = sql("SELECT md5(sealed) FROM tooken_keys")
        assert post(port, message(81018, text=key)) == 200
        reply_for(81018)
        assert current == sql("SELECT md5(sealed) FROM tooken_keys")
    subprocess.run([sys.argv[1]], env=ENV, check=True)
    sql("UPDATE tooken_keys SET sealed=set_byte(sealed,15,get_byte(sealed,15)#1)")
    subprocess.run([sys.argv[1], "tampered"], env=ENV, check=True)
    print("Tooken Club: owner prompt, cancel, deduplication, encrypted reload and integrity ok")


if __name__ == "__main__":
    main()
