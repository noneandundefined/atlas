"""Start only the private profile's internal services, never contact Telegram."""
from pathlib import Path
from unittest.mock import patch
import json
import os
import secrets
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, "scripts")
import telegram_setup as tg

BOT = "OWNER_TELEGRAM_ID=555\nTELEGRAM_BOT_TOKEN=123:fixture_only\n"
MODEL = ("ATLAS_CHAT_PROVIDER=Tooken Club\nATLAS_CHAT_MODEL=fixture\nATLAS_CHAT_API_KEY='synthetic$#key' # literal\n"
         "ATLAS_INPUT_MICROUSD_PER_1000=1\nATLAS_OUTPUT_MICROUSD_PER_1000=2\nATLAS_TURN_MICROUSD=100\n")


def rejected(text, field):
    tg.ENV_FILE.write_text(text)
    with patch.object(tg, "run") as docker:
        try:
            tg.setup()
        except SystemExit as error:
            assert field in str(error) and "fixture_only" not in str(error) and "synthetic" not in str(error)
        else:
            raise AssertionError(field)
        docker.assert_not_called()


def notion_profile():
    source = "ee5695f1-d287-4be2-b704-89c075bb09dd"
    vault = tg.ENV_FILE.parent/"notion"
    notion = BOT+f"ATLAS_TELEGRAM_NOTION_SOURCE={source}\nATLAS_TELEGRAM_NOTION_VAULT={vault}\n"
    rejected(BOT+"ATLAS_TELEGRAM_NOTION_WRITES=yes", "ATLAS_TELEGRAM_NOTION_WRITES")
    rejected(BOT+"ATLAS_TELEGRAM_NOTION_WRITES=true", "ATLAS_TELEGRAM_NOTION_SOURCE")
    rejected(notion.replace(source, "https://example.test/"), "ATLAS_TELEGRAM_NOTION_SOURCE")
    rejected(notion.replace(str(vault), "relative"), "ATLAS_TELEGRAM_NOTION_VAULT")
    rejected(notion, "ATLAS_TELEGRAM_NOTION_VAULT")
    vault.mkdir(mode=0o700)
    with patch.object(tg, "WORKER_UID", os.geteuid()+1):
        rejected(notion, "ATLAS_TELEGRAM_NOTION_VAULT")
    # The validation test runs without root and never opens a credential.
    with patch.object(tg, "WORKER_UID", os.geteuid()):
        vault.chmod(0o755)
        rejected(notion, "ATLAS_TELEGRAM_NOTION_VAULT")
        vault.chmod(0o700)
        # A vault in a client-side sibling of server/ is still inside the repository.
        with patch.object(tg, "REPOSITORY", vault.parent):
            rejected(notion, "ATLAS_TELEGRAM_NOTION_VAULT")
        link = vault.with_name("link")
        link.symlink_to(vault)
        rejected(notion.replace(str(vault), str(link)), "ATLAS_TELEGRAM_NOTION_VAULT")
        tg.ENV_FILE.write_text(notion+"ATLAS_BOARD_WRITES=true\nATLAS_CONNECTOR_VAULT=/tmp/ignored\n")
        readonly, _, _, catalog = tg.profile()
        assert readonly["ATLAS_TELEGRAM_NOTION_WRITES"] == "false"
        assert "ATLAS_TELEGRAM_NOTION_SOURCE" not in readonly
        assert readonly["ATLAS_CONNECTOR_VAULT"] == str(vault)
        assert set(catalog["office"]) == {"notion"} and catalog["office"]["notion"]["source"] == source
        tg.ENV_FILE.write_text(notion+"ATLAS_TELEGRAM_NOTION_WRITES=true\n")
        writable, _, _, catalog = tg.profile()
        assert writable["ATLAS_TELEGRAM_NOTION_WRITES"] == "true"
        assert writable["ATLAS_TELEGRAM_NOTION_SOURCE"] == source
        tg.ENV_FILE.write_text(notion.replace(source, "d"+source[1:]))
        assert tg.profile()[0]["ATLAS_PROVIDER_CONFIG_DIR"] != writable["ATLAS_PROVIDER_CONFIG_DIR"]
        return readonly, writable


def validation():
    rejected("OWNER_TELEGRAM_ID=555\n", "TELEGRAM_BOT_TOKEN")
    rejected(BOT.replace("123:", ""), "TELEGRAM_BOT_TOKEN")
    rejected(BOT.replace("555", "0"), "OWNER_TELEGRAM_ID")
    rejected(BOT.replace("555", "123"), "OWNER_TELEGRAM_ID")
    rejected(BOT+"TELEGRAM_BOT_ID=999", "TELEGRAM_BOT_ID")
    rejected(BOT+"TELEGRAM_WEBHOOK_SECRET=invalid!", "TELEGRAM_WEBHOOK_SECRET")
    rejected(BOT+"export TELEGRAM_BOT_TOKEN=synthetic", "повторяется")
    rejected(BOT+"JOB_LEASE_SECONDS=3601", "JOB_LEASE_SECONDS")
    for field in ("ATLAS_MODEL_TIMEOUT_MS", "ATLAS_IMAGE_TIMEOUT_MS"):
        for invalid in ("0", "900001", "5min"):
            rejected(BOT+f"{field}={invalid}", field)
    rejected(BOT+"REQUEST_TIMEOUT_MS=300000", "REQUEST_TIMEOUT_MS")
    rejected(BOT+"ATLAS_TURN_TOKENS=0", "ATLAS_TURN_TOKENS")
    tg.ENV_FILE.write_text(BOT+"ATLAS_TURN_TOKENS=32768\n")
    assert tg.profile()[0]["ATLAS_TURN_TOKENS"] == "32768"
    tg.ENV_FILE.write_text(BOT+"ATLAS_MODEL_TIMEOUT_MS=1\nATLAS_IMAGE_TIMEOUT_MS=900000\n")
    settings = tg.profile()[0]
    assert settings["ATLAS_MODEL_TIMEOUT_MS"] == "1" and settings["ATLAS_IMAGE_TIMEOUT_MS"] == "900000"
    rejected(BOT+"ATLAS_TELEGRAM_PUBLISH_MODE=live", "ATLAS_TELEGRAM_PUBLISH_MODE")
    rejected(BOT+"ATLAS_TELEGRAM_MARKET=fixture", "ATLAS_TELEGRAM_MARKET")
    rejected(BOT+"ATLAS_TELEGRAM_TOOL_MODEL=unknown", "ATLAS_TELEGRAM_TOOL_MODEL")
    tg.ENV_FILE.write_text(BOT+"ATLAS_TELEGRAM_TOOL_MODEL=deepseek-v4.1-flash-1214\n")
    assert tg.profile()[0]["ATLAS_TELEGRAM_TOOL_MODEL"] == "deepseek-v4.1-flash-1214"
    tg.ENV_FILE.write_text(BOT+"ATLAS_TELEGRAM_MARKET=direct\n")
    assert tg.profile()[0]["ATLAS_TELEGRAM_MARKET"] == "direct"
    tg.ENV_FILE.write_text(BOT+"ATLAS_TELEGRAM_PUBLISH_MODE=auto\n")
    assert tg.profile()[0]["ATLAS_TELEGRAM_PUBLISH_MODE"] == "auto"
    for provider in ("openai", "deepseek", "gemini"):
        rejected(BOT+MODEL.replace("Tooken Club", provider), "ATLAS_CHAT_PROVIDER")
    rejected(BOT+MODEL.replace("=100", "=0"), "ATLAS_TURN_MICROUSD")
    rejected(BOT+MODEL.replace("=1\n", "=-1\n"), "ATLAS_INPUT_MICROUSD_PER_1000")
    rejected(BOT+MODEL.replace("=fixture", "=tc_live_synthetic"), "ATLAS_CHAT_MODEL")
    tg.ENV_FILE.write_text(BOT+"CHANNEL_ID=-1001234567890\nTRADING_MODE=auto\nEXTERNAL_WRITES=true\n"
                           "WALT_TRANSPORT=fixture\nATLAS_BOARD_WRITES=true\nATLAS_CALENDAR_WRITES=true\n"
                           "ATLAS_OFFICE_CONFIG=/etc/ignored\nATLAS_CONNECTOR_VAULT=/tmp/ignored\n")
    settings, _, _, catalog = tg.profile()
    assert settings["ATLAS_TELEGRAM_MARKET"] == "wallet"
    assert not {"EXTERNAL_WRITES", "CHANNEL_ID", "TRADING_MODE", "WALT_TRANSPORT",
                "ATLAS_BOARD_WRITES", "ATLAS_CALENDAR_WRITES", "ATLAS_OFFICE_CONFIG",
                "ATLAS_CONNECTOR_VAULT", "ATLAS_TELEGRAM_NOTION_WRITES"} & settings.keys()
    assert catalog["office"] == {}
    assert not tg.HOME.exists()

    template = Path(".env.example").read_text()
    tg.ENV_FILE.write_text(template.replace("OWNER_TELEGRAM_ID=", "OWNER_TELEGRAM_ID=555")
                           .replace("TELEGRAM_BOT_TOKEN=", "TELEGRAM_BOT_TOKEN=123:fixture_only"))
    settings, credentials, _, catalog = tg.profile()
    assert settings["TELEGRAM_BOT_ID"] == "123" and settings["TELEGRAM_WEBHOOK_SECRET"]
    assert settings["ATLAS_MODEL_TIMEOUT_MS"] == "300000" and settings["ATLAS_IMAGE_TIMEOUT_MS"] == "420000"
    assert settings["ATLAS_TELEGRAM_MARKET"] == "wallet"
    assert not credentials["key"] and settings["ATLAS_TURN_MICROUSD"] == "10000"
    assert [row for row in catalog["prices"] if row["model"] == "deepseek-v4.1-flash-1214"] == [
        dict(base_url="https://tooken.club/v1", model="deepseek-v4.1-flash-1214",
             input_microusd_per_1000=26, output_microusd_per_1000=26, estimated=True)]
    tg.ENV_FILE.write_text(BOT+"ATLAS_TURN_MICROUSD=0\n")
    assert tg.profile()[0]["ATLAS_TURN_MICROUSD"] == "0"
    assert [p["name"] for p in catalog["providers"]] == ["Tooken Club"]
    assert "max_tokens" not in catalog["providers"][0] and "ATLAS_TURN_TOKENS" not in settings
    assert catalog["providers"][0]["image_model"] == catalog["prices"][-1]["model"] == "gpt-image-2.5-sunburst"
    assert 0 < catalog["prices"][-1]["image_microusd"] < 10000
    for provider in ("tooken", "Tooken Club"):
        tg.ENV_FILE.write_text(BOT+MODEL.replace("Tooken Club", provider))
        settings, credentials, _, catalog = tg.profile()
        assert credentials["key"] == "synthetic$#key" and settings["ATLAS_TURN_MICROUSD"] == "100"
        assert credentials["base"] == catalog["prices"][0]["base_url"]
    tg.ENV_FILE.write_text(BOT+MODEL.replace("Tooken Club", "tooken").replace("'synthetic$#key'", ""))
    settings, credentials, _, catalog = tg.profile()
    assert not credentials["key"] and not credentials["base"]
    assert settings["ATLAS_TURN_MICROUSD"] == "100"
    assert catalog["prices"][0]["base_url"] == "https://tooken.club/v1"
    with patch.dict(os.environ, {"TELEGRAM_BOT_TOKEN": "fixture_only", "ATLAS_CHAT_API_KEY": "synthetic",
                                 "WALT_TRANSPORT": "direct", "ATLAS_TELEGRAM_NOTION_WRITES": "true",
                                 "ATLAS_CONNECTOR_VAULT": "/tmp/ignored", "ATLAS_BOARD_WRITES": "true",
                                 "TRADING_MODE": "auto", "EXTERNAL_WRITES": "true",
                                 "JOB_MAX_ATTEMPTS": "999", "COMPOSE_PROFILES": "offline"}):
        with patch.object(subprocess, "run") as execute:
            tg.run(settings, "ps")
            env = execute.call_args.kwargs["env"]
            command = execute.call_args.args[0]
            assert command[command.index("-f")+1] == "compose.legacy.yaml"
            assert not {"TELEGRAM_BOT_TOKEN", "ATLAS_CHAT_API_KEY", "JOB_MAX_ATTEMPTS", "COMPOSE_PROFILES"} & env.keys()
            assert not {"TRADING_MODE", "EXTERNAL_WRITES", "WALT_TRANSPORT"} & env.keys()
            assert not {"ATLAS_TELEGRAM_NOTION_WRITES", "ATLAS_BOARD_WRITES", "ATLAS_CONNECTOR_VAULT"} & env.keys()
            assert "deploy/office.compose.yaml" not in execute.call_args.args[0]
    tg.ENV_FILE.unlink()
    with patch.object(tg, "run") as docker:
        for action in ("ps", "down"):
            with patch.object(sys, "argv", ["telegram_setup.py", action]):
                tg.main()
            assert docker.call_args.args[1] == action
    print("Private profile: .env validation and offline management ok")


def private_routes(compose):
    def sql(statement):
        return compose("exec", "-T", "db", "psql", "-XAtq", "-v", "ON_ERROR_STOP=1",
                       "-U", "atlas", "-d", "atlas", "-c", statement,
                       stdout=subprocess.PIPE, text=True).stdout.strip()

    # This database is isolated and discarded at test exit. Keep every
    # response local even if a future Compose change adds a network.
    sql("""ALTER TABLE outbox ALTER COLUMN delivery_after DROP DEFAULT;
           INSERT INTO owners VALUES(123,555,555);
           INSERT INTO provider_profiles(bot_id,owner_id,settings) VALUES(123,555,
              '{"name":"Local","model":"offline","protocol":"chat_completions",
                "base_url":"https://example.org","secret_ref":"unused"}');
           INSERT INTO provider_routes SELECT bot_id,owner_id,'chat',id FROM provider_profiles;
           SELECT sync_chat_profile(123,555)""")

    def ask(number, command):
        event = {"message": {"chat": {"id": 555, "type": "private"}, "from": {"id": 555, "is_bot": False},
                             "message_id": number, "text": command}}
        return update(number, event)

    def update(number, event):
        event["update_id"] = number
        compose("exec", "-T", "gateway", "curl", "-fsS", "-o", "/dev/null",
                "-H", "X-Telegram-Bot-Api-Secret-Token: offline", "-H", "Content-Type: application/json",
                "--data-binary", json.dumps(event), "http://localhost:8080/telegram/webhook")
        for _ in range(25):
            payload = sql("SELECT o.payload FROM jobs j JOIN outbox o ON j.id=o.job_id "
                          f"WHERE j.bot_id=123 AND j.update_id={number} AND o.kind='local.sendMessage'")
            if payload:
                assert not any(term in payload.lower() for term in
                               ("демо", "эмулятор", "синтети", "binance", ".env", "atlas_walt_mode", "atlas_publish_channel"))
                return json.loads(payload)
            time.sleep(0.1)
        raise AssertionError(f"Missing private reply #{number}")

    assert "Wallet MCP" in ask(1, "/status")["text"]
    assert "Назови инструмент" in ask(2, "/signal demo")["text"]
    home = ask(3, "/walt")
    assert "Wallet MCP" in home["text"] and "Подключить Wallet" in str(home["reply_markup"])
    assert "Настроить торговлю" not in str(home["reply_markup"])

    # Simulate one action issued before the upgrade with a matching receipt.
    sql("UPDATE external_operations SET state='sent',external_id='99' WHERE operation='local.sendMessage' "
        "AND job_id=(SELECT id FROM jobs WHERE update_id=3)")
    token = sql("UPDATE buttons SET action='sample_next' WHERE job_id=(SELECT id FROM jobs WHERE update_id=3) "
                "AND selection->>'op'='connect' RETURNING token")
    stale = update(4, {"callback_query": {"from": {"id": 555, "is_bot": False}, "id": "4", "data": token,
                                          "message": {"chat": {"id": 555, "type": "private"}, "message_id": 99}}})
    assert "Назови инструмент" in stale["text"] and "reply_markup" not in stale

    for n, op in enumerate(("mode paper", "mode confirm", "mode auto", "connect trade",
                            "preview", "protect", "policy BTC-USDC 3 10 40 200 2 20 30 50"), 5):
        blocked = ask(n, "/walt "+op)
        assert "Открой свежий сигнал" in blocked["text"]
    for n, op in enumerate(("/signal BTCUSDT", "/market ETHUSDT", "/watch BTCUSDT"), 12):
        assert "Назови инструмент" in ask(n, op)["text"]
    assert "Перешли" in ask(15, "/channel help")["text"]
    assert sql("SELECT count(*) FROM channel_bindings WHERE direct AND prompt_job IS NOT NULL AND channel_id IS NULL") == "1"
    assert "подключить Wallet MCP" in ask(16, "/walt signal")["text"]
    assert "подключить Wallet MCP" in ask(17, "/walt account")["text"]
    assert "Доска — notion" in ask(18, "/board notion")["text"]
    services = ask(19, "/services")["text"]
    assert "Прямой адаптер" in services and "Запись на доску недоступна" in services
    assert sql("SELECT count(*) FROM model_usage") == "0"
    assert sql("SELECT count(*) FROM walt_settings WHERE trading OR mode<>'off' OR policy IS NOT NULL") == "0"
    assert sql("SELECT count(*) FROM walt_requests") == "0"
    assert sql("SELECT count(*) FROM materials") == "0"
    assert "новые входы запрещены" in ask(20, "/walt halt")["text"]
    stop = int(sql("SELECT job_id FROM walt_halts WHERE bot_id=123 AND owner_id=555"))
    assert "Запрет снят" in ask(21, f"/walt resume {stop}")["text"]
    assert sql("SELECT count(*) FROM outbox WHERE delivery_attempts<>0") == "0"
    print("Private Telegram: Wallet and channel setup, old market entry points blocked, local halt ok")


def main():
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        tg.HOME = root/"private"
        tg.ENV_FILE = root/".env"
        readonly, writable = notion_profile()
        validation()
        if "--validation" in sys.argv:
            return
        # Exercise the entire Compose startup without starting telegram-poll or allowing egress.
        isolated = root/"test.yaml"
        release = "--release" in sys.argv
        image = "atlas-runtime:release" if release else "atlas-runtime:test-telegram"
        isolated.write_text("networks:\n  telegram_out:\n    internal: true\n  walt_egress:\n    internal: true\nservices:\n"+
                            "".join(f"  {name}:\n    image: {image}\n" for name in
                                    ("trade-executor", "gateway", "worker", "fast", "scheduler", "poll"))+
                            "    command: ['sh', '-ec', 'test -r /run/telegram/token && exec sleep 300']\n")
        tg.CMD[tg.CMD.index("atlas-telegram")] = "atlas-test-telegram-"+secrets.token_hex(5)
        tg.CMD.extend(["-f", str(isolated)])
        settings = tg.management_settings()
        tg.check(readonly)
        tg.check(writable)
        tg.check(dict(settings, ATLAS_TELEGRAM_MARKET="direct", ATLAS_MODEL_TIMEOUT_MS="320000",
                      ATLAS_IMAGE_TIMEOUT_MS="540000", REQUEST_TIMEOUT_MS="17000", ATLAS_TURN_TOKENS="32768"))
        real_run = tg.run

        def compose(*args, **kwargs):
            return real_run(settings, *args, **kwargs)

        def private_run(config, *args, **kwargs):
            assert "fixture_only" not in str((config, args))
            if args[0] == "up":
                assert args[1:] == ("--build", "-d", "--wait")
                settings.update(config)
                # The actual mapping was checked by setup. Never occupy the real callback port.
                for name in ("trade-executor", "gateway"):
                    section = f"  {name}:\n"
                    isolated.write_text(isolated.read_text().replace(section, section+"    ports: !reset []\n"))
                if release:
                    return compose("up", "--no-build", "-d", "--wait")
            return real_run(config, *args, **kwargs)

        try:
            text = ('export OWNER_TELEGRAM_ID = "555"\nTELEGRAM_BOT_TOKEN=123:fixture_only # private\n'
                    'TELEGRAM_BOT_ID=123\nTELEGRAM_WEBHOOK_SECRET=offline\nJOB_QUEUE_LIMIT=275\n'
                    'TELEGRAM_TRANSPORT=local\nTRADING_MODE=live\nEXTERNAL_WRITES=true\nCOMPOSE_PROFILES=offline')
            tg.ENV_FILE.write_bytes(text.replace("\n", "\r\n").encode("utf-8-sig"))
            tg.setup(check_only=True)
            assert not tg.HOME.exists()
            with patch.object(tg, "run", private_run), patch.object(sys, "argv", ["telegram_setup.py", "up"]):
                tg.main()
            assert settings["TELEGRAM_WEBHOOK_SECRET"] == "offline"
            compose("exec", "-T", "poll", "sh", "-ec",
                    "test -r /run/telegram/token && test ! -e /run/atlas-credentials/provider && "
                    'test ! -e /run/atlas-seal/master && test "$EXTERNAL_WRITES" = false && test -z "$CHANNEL_ID"')
            compose("exec", "-T", "worker", "sh", "-ec",
                    'test -r /run/telegram/token && test -r /etc/atlas/providers.json && test -r /run/atlas-seal/master && '
                    'test "$JOB_QUEUE_LIMIT" = 275 && test "$TELEGRAM_TRANSPORT" = direct && '
                    'test "$TRADING_MODE" = off && '
                    'test "$EXTERNAL_WRITES" = true && test "$PUBLISH_MODE" = approval && test -z "$CHANNEL_ID"')
            compose("exec", "-T", "fast", "sh", "-ec",
                    "test -r /run/telegram/token && test ! -e /run/atlas-credentials/provider && test ! -e /run/atlas-seal/master && "
                    'test "$TRADING_MODE" = off && test "$EXTERNAL_WRITES" = false')
            compose("exec", "-T", "gateway", "sh", "-ec",
                    "test ! -e /run/telegram/token && test -r /run/atlas-seal/master && curl -fsS http://localhost:8080/health/ready && "
                    'test "$(curl -s -o /dev/null -w "%{http_code}" http://localhost:8766/callback)" = 400')
            compose("exec", "-T", "trade-executor", "sh", "-ec",
                    'test ! -e /run/telegram/token && test ! -e /run/atlas-seal/master && test "$TRADING_MODE" = confirm && '
                    'test "$EXTERNAL_WRITES" = true && '
                    'test "$(curl -s -o /dev/null -w "%{http_code}" http://localhost:8765/callback)" = 400')
            private_routes(compose)
            compose("down")
            isolated.write_text(isolated.read_text().replace("    ports: !reset []\n", ""))
            rejected(BOT.replace("555", "556"), "ID")
            rejected(BOT.replace("123:", "124:"), "ID")
            tg.ENV_FILE.write_text(BOT+MODEL)
            settings = tg.setup()
            rejected(BOT+MODEL.replace("Tooken Club", "Gemini"), "ATLAS_CHAT_PROVIDER")
            tg.ENV_FILE.write_text((BOT+MODEL)
                                   .replace("fixture_only", "fixture_only_rotated")
                                   .replace("synthetic", "synthetic_rotated"))
            settings = tg.setup()
            # Inspect the channel grant without starting the application or the polling client.
            compose("run", "--rm", "--no-deps", "-T", "--entrypoint", "sh", "worker", "-ec",
                    "test -r /run/atlas-credentials/provider && test -r /vault/keys.json && "
                    'test "$EXTERNAL_WRITES" = true && test "$PUBLISH_MODE" = approval && '
                    'test -z "$CHANNEL_ID" && test "$ATLAS_CHANNEL_BINDING" = true && test "$TRADING_MODE" = off && '
                    'test "$ATLAS_BOARD_WRITES" = false && test "$ATLAS_CALENDAR_WRITES" = false && '
                    "grep -q rotated /run/atlas-credentials/provider && grep -q rotated /run/telegram/token")
            result = compose("config", "--format", "json", stdout=subprocess.PIPE)
            assert b"fixture_only" not in result.stdout and b"synthetic" not in result.stdout
            for path in tg.HOME.rglob("*.json"):
                assert not any(word in path.read_text() for word in ("fixture_only", "synthetic", "offline"))
            assert set(json.loads((tg.HOME/"settings.json").read_text())) == {
                "OWNER_TELEGRAM_ID", "TELEGRAM_BOT_ID", "PROVIDER_BASE"}
        finally:
            compose("down", "--volumes")
    print("Private profile: setup, readiness, isolation, credential mounts and rotation ok")


if __name__ == "__main__":
    main()
