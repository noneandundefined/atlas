"""Private polling with a loopback-only Walt callback. Provision secrets offline."""
import argparse
import json
import os
from pathlib import Path
import re
import secrets
import stat
import subprocess
import sys
import tempfile
import uuid

REPOSITORY = Path(__file__).resolve().parents[2]
HOME = Path.home()/".config"/"atlas-telegram"
ENV_FILE = Path(".env")
WORKER_UID = 65532
LIMITS = {
    "ATLAS_STUDIO_TELEGRAM_BYTES": 50000000, "ATLAS_STUDIO_UPLOAD_MS": 120000,
    "JOB_LEASE_SECONDS": 3600, "JOB_MAX_ATTEMPTS": 100, "BUTTON_TTL_SECONDS": 86400,
    "JOB_QUEUE_LIMIT": 1000000, "CONNECT_TIMEOUT_MS": 120000, "REQUEST_TIMEOUT_MS": 120000,
    "ATLAS_MODEL_TIMEOUT_MS": 900000, "ATLAS_IMAGE_TIMEOUT_MS": 900000,
    "ATLAS_TURN_TOKENS": 9999999999,
}
MODEL_FIELDS = {"ATLAS_CHAT_PROVIDER", "ATLAS_CHAT_MODEL", "ATLAS_CHAT_API_KEY",
                "ATLAS_INPUT_MICROUSD_PER_1000", "ATLAS_OUTPUT_MICROUSD_PER_1000"}
FIELDS = set(LIMITS) | MODEL_FIELDS | {
    "ATLAS_STUDIO",
    "ATLAS_TELEGRAM_NOTION_SOURCE", "ATLAS_TELEGRAM_NOTION_VAULT", "ATLAS_TELEGRAM_NOTION_WRITES",
    "OWNER_TELEGRAM_ID", "TELEGRAM_BOT_ID", "TELEGRAM_BOT_TOKEN", "TELEGRAM_WEBHOOK_SECRET",
    "ATLAS_TURN_MICROUSD", "ATLAS_TELEGRAM_PUBLISH_MODE", "ATLAS_TELEGRAM_MARKET", "ATLAS_TELEGRAM_TOOL_MODEL",
}
CMD = ["docker", "compose", "--env-file", "/dev/null", "-p", "atlas-telegram",
       "-f", "compose.legacy.yaml", "-f", "deploy/profiles/telegram.yaml"]


def run(settings, *args, **kwargs):
    env = {k: v for k, v in os.environ.items()
           if k not in FIELDS and not k.startswith(("ATLAS_", "TELEGRAM_", "COMPOSE_", "TRADING_",
                                                   "CHANNEL_ID", "EXTERNAL_WRITES", "PUBLISH_", "WALT_"))}
    env.update(settings)
    office = ["-f", "deploy/office.compose.yaml"] if settings.get("ATLAS_CONNECTOR_VAULT") else []
    studio = ["-f", "deploy/studio.compose.yaml"] if settings.get("ATLAS_STUDIO") == "true" else []
    return subprocess.run([*CMD, *office, *studio, *args], env=env, check=True, **kwargs)


def check(settings):
    output = run(settings, "config", "--format", "json", stdout=subprocess.PIPE)
    services = json.loads(output.stdout)["services"]
    executor = services.pop("trade-executor")
    if settings.get("ATLAS_STUDIO") == "true":
        studio = services.pop("studio")
        assert set(studio["networks"]) == {"default"} and studio["read_only"]
        assert {v["target"] for v in studio["volumes"]} == {"/studio"}
        assert "TELEGRAM_BOT_TOKEN_FILE" not in studio["environment"]
    assert set(services) == {"db", "migrate", "gateway", "worker", "fast", "scheduler", "poll"}
    assert not any(service.get("ports") for name, service in services.items() if name != "gateway")
    for service, number in ((executor, 8765), (services["gateway"], 8766)):
        port, = service["ports"]
        assert (port["host_ip"], str(port["published"]), port["target"]) == ("127.0.0.1", str(number), number)
    assert all(services[name]["environment"]["ATLAS_MCP_CALLBACK"] == "true" for name in ("worker", "gateway"))
    assert services["gateway"]["environment"]["ATLAS_TELEGRAM_NOTION_SOURCE"] == settings.get("ATLAS_TELEGRAM_NOTION_SOURCE", "")
    env = executor["environment"]
    assert env["TRADING_MODE"] == "confirm" and env["WALT_TRANSPORT"] == "direct"
    assert env["EXTERNAL_WRITES"] == "true"
    assert env["PUBLISH_MODE"] == "draft" and env["ATLAS_WALT_VAULT"] == "/vault"
    key_volume, = executor["volumes"]
    assert (key_volume["type"], key_volume["source"], key_volume["target"]) == ("volume", "walt_private", "/vault")
    assert all(v.get("source") != "walt_private" for service in services.values() for v in service.get("volumes", []))
    assert "emulator" not in executor.get("depends_on", {})
    for name in ("gateway", "worker", "fast", "scheduler", "poll"):
        service = services[name]
        env = service["environment"]
        publishing = name == "worker"
        assert env["TELEGRAM_TRANSPORT"] == env["ATLAS_FEED_TRANSPORT"] == "direct"
        assert env["TRADING_MODE"] == "off"
        assert (env.get("ATLAS_CHANNEL_BINDING") == "true") == publishing
        assert env.get("WALT_TRANSPORT") != "direct"
        ceiling = settings.get("ATLAS_TELEGRAM_PUBLISH_MODE", "approval")
        assert env["PUBLISH_MODE"] == (ceiling if publishing else "draft")
        assert env["EXTERNAL_WRITES"] == ("true" if publishing else "false")
        assert env["CHANNEL_ID"] == ""
        vault = settings.get("ATLAS_CONNECTOR_VAULT") if publishing else None
        assert env["ATLAS_CALENDAR_WRITES"] == "false"
        assert env["ATLAS_BOARD_WRITES"] == (settings["ATLAS_TELEGRAM_NOTION_WRITES"] if vault else "false")
        assert env.get("ATLAS_OFFICE_CONFIG") == ("/etc/atlas/office.json" if publishing else None)
        assert env.get("ATLAS_CONNECTOR_VAULT") == ("/run/atlas-office" if vault else None)
        mounts = [v for v in service.get("volumes", []) if v["target"] == "/run/atlas-office"]
        if vault:
            mount, = mounts
            assert mount["type"] == "bind" and mount["source"] == vault and mount["read_only"]
        else:
            assert not mounts
        targets = {v["target"] for v in service.get("volumes", [])}
        assert ("/run/telegram" in targets) == (name in ("worker", "fast", "poll"))
        assert ("/run/atlas-credentials" in targets) == (name == "worker")
        assert ("/run/atlas-seal" in targets) == (name in ("gateway", "worker"))
        if name in ("worker", "fast"):
            assert env["ATLAS_PROVIDER_TRANSPORT"] == "direct" and env["ENABLE_MARKET_DEMO"] == "false"
            assert env["ATLAS_MARKET_TRANSPORT"] == settings.get("ATLAS_TELEGRAM_MARKET", "wallet")
            assert env["ATLAS_TELEGRAM_TOOL_MODEL"] == settings.get("ATLAS_TELEGRAM_TOOL_MODEL", "")
            assert env["ATLAS_TURN_TOKENS"] == settings.get("ATLAS_TURN_TOKENS", "")
            assert env["ATLAS_MODEL_TIMEOUT_MS"] == settings.get("ATLAS_MODEL_TIMEOUT_MS", "300000")
            assert env["ATLAS_IMAGE_TIMEOUT_MS"] == settings.get("ATLAS_IMAGE_TIMEOUT_MS", "420000")
            assert env["REQUEST_TIMEOUT_MS"] == settings.get("REQUEST_TIMEOUT_MS", "40000")
        else:
            assert not {"ATLAS_MODEL_TIMEOUT_MS", "ATLAS_IMAGE_TIMEOUT_MS"} & env.keys()
        assert "emulator" not in service.get("depends_on", {})
    print("Личный Telegram · подключи канал в чате. Для автоматических выпусков нужно отдельное согласие. "
          "Каждая заявка требует подтверждения.")


def management_settings():
    # Compose interpolates the whole file even for ps/down. Neither command needs credentials.
    return {"TELEGRAM_BOT_ID": "123456", "OWNER_TELEGRAM_ID": "98765", "TELEGRAM_WEBHOOK_SECRET": "fixture",
            "ATLAS_PROVIDER_CONFIG_DIR": str(HOME/"catalog")}


def verify():
    check(management_settings())
    check({**management_settings(), "ATLAS_STUDIO": "true"})


def write_json(path, data, mode=0o600):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as handle:
        os.fchmod(handle.fileno(), mode)
        handle.write((json.dumps(data, ensure_ascii=False, indent=2)+"\n").encode())
    os.replace(handle.name, path)


def read_environment():
    try:
        lines = ENV_FILE.read_text(encoding="utf-8-sig").splitlines()
    except (OSError, UnicodeError):
        sys.exit("Не удалось прочитать .env в UTF-8. Для первого запуска скопируй .env.example в .env.")

    # Only literal, single-line values. Never source the file or expand shell variables in secrets.
    values = {}
    for number, line in enumerate(lines, 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        match = re.fullmatch(r"(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=(.*)", line)
        if not match:
            sys.exit(f"Проверь запись в .env на строке {number}. Ожидается ИМЯ=значение.")
        name, raw = match.groups()
        if name not in FIELDS:
            continue
        if name in values:
            sys.exit(f"Поле {name} повторяется в .env. Оставь одну строку.")
        value = raw.strip()
        if value.startswith(("'", '"')):
            quoted = re.fullmatch(r"""(['"])(.*?)\1\s*(?:#.*)?""", value)
            if not quoted:
                sys.exit(f"Проверь кавычки в поле {name} в .env.")
            value = quoted.group(2)
        else:
            value = re.split(r"\s+#", raw, maxsplit=1)[0].strip()
        values[name] = value
    return values


def positive(values, name, maximum):
    value = values.get(name, "")
    if not re.fullmatch(r"[1-9][0-9]{0,18}", value) or int(value) > maximum:
        sys.exit(f"Укажи {name} в .env целым числом от 1 до {maximum}.")
    return int(value)


def private_settings(values):
    owner = str(positive(values, "OWNER_TELEGRAM_ID", 2**63-1))
    token = values.get("TELEGRAM_BOT_TOKEN", "")
    match = re.fullmatch(r"([1-9][0-9]{0,18}):[a-zA-Z0-9_-]{10,220}", token)
    if not match or int(match[1]) > 2**63-1:
        sys.exit("Вставь токен бота от BotFather в TELEGRAM_BOT_TOKEN в .env.")
    bot = match[1]
    if values.get("TELEGRAM_BOT_ID") and values["TELEGRAM_BOT_ID"] != bot:
        sys.exit("TELEGRAM_BOT_ID в .env должен совпадать с числом до двоеточия в токене или быть пустым.")
    if owner == bot:
        sys.exit("В OWNER_TELEGRAM_ID в .env укажи ID своего личного аккаунта. Сейчас указан ID бота.")

    webhook = values.get("TELEGRAM_WEBHOOK_SECRET") or secrets.token_urlsafe(32)
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,256}", webhook):
        sys.exit("Проверь TELEGRAM_WEBHOOK_SECRET в .env или оставь поле пустым.")
    settings = dict(OWNER_TELEGRAM_ID=owner, TELEGRAM_BOT_ID=bot, TELEGRAM_WEBHOOK_SECRET=webhook,
                    ATLAS_PROVIDER_CONFIG_DIR=str(HOME/"catalog"), ATLAS_TURN_MICROUSD="10000")
    ceiling = values.get("ATLAS_TELEGRAM_PUBLISH_MODE", "approval")
    if ceiling not in ("approval", "auto"):
        sys.exit("Укажи approval или auto в ATLAS_TELEGRAM_PUBLISH_MODE.")
    settings["ATLAS_TELEGRAM_PUBLISH_MODE"] = ceiling
    settings["ATLAS_STUDIO"] = values.get("ATLAS_STUDIO", "false")
    if settings["ATLAS_STUDIO"] not in ("true", "false"):
        sys.exit("ATLAS_STUDIO принимает true или false.")
    market = values.get("ATLAS_TELEGRAM_MARKET", "wallet")
    if market not in ("wallet", "direct"):
        sys.exit("Укажи wallet или direct в ATLAS_TELEGRAM_MARKET.")
    settings["ATLAS_TELEGRAM_MARKET"] = market
    if values.get("ATLAS_TURN_MICROUSD") == "0":
        settings["ATLAS_TURN_MICROUSD"] = "0"
    elif values.get("ATLAS_TURN_MICROUSD"):
        settings["ATLAS_TURN_MICROUSD"] = str(positive(values, "ATLAS_TURN_MICROUSD", 10**9))
    for name, maximum in LIMITS.items():
        if values.get(name):
            settings[name] = str(positive(values, name, maximum))
    return settings


def notion_settings(values, settings):
    source = values.get("ATLAS_TELEGRAM_NOTION_SOURCE", "")
    path = values.get("ATLAS_TELEGRAM_NOTION_VAULT", "")
    writes = values.get("ATLAS_TELEGRAM_NOTION_WRITES", "false")
    if writes not in ("true", "false"):
        sys.exit("Укажи true или false в ATLAS_TELEGRAM_NOTION_WRITES.")
    if not source and not path and writes == "false":
        return {}

    try:
        identifier = uuid.UUID(source)
        if not identifier.int or source.lower() not in (identifier.hex, str(identifier)):
            raise ValueError
    except ValueError:
        sys.exit("Укажи UUID источника данных в ATLAS_TELEGRAM_NOTION_SOURCE.")

    # Mount the directory so oauth.py can replace and revoke credentials atomically.
    # The worker checks the file, its owner, bot, connection, origin and expiry on every request.
    vault = Path(path)
    try:
        if (not vault.is_absolute() or ":" in path or vault.resolve(strict=True) != vault or
                vault == REPOSITORY or REPOSITORY in vault.parents):
            raise ValueError
        info = vault.stat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != WORKER_UID or stat.S_IMODE(info.st_mode) != 0o700:
            raise ValueError
    except (OSError, RuntimeError, ValueError):
        sys.exit(f"Проверь ATLAS_TELEGRAM_NOTION_VAULT. Нужен отдельный каталог вне проекта, UID {WORKER_UID}, режим 0700.")

    settings["ATLAS_CONNECTOR_VAULT"] = str(vault)
    settings["ATLAS_TELEGRAM_NOTION_WRITES"] = writes
    if writes == "true":
        settings["ATLAS_TELEGRAM_NOTION_SOURCE"] = str(identifier)
    # Never redirect a running worker when preparing another data source.
    settings["ATLAS_PROVIDER_CONFIG_DIR"] = str(HOME/("catalog-"+identifier.hex))
    template = json.loads(Path("deploy/office.json").read_text())["notion"]
    return {"notion": dict(template, source=str(identifier))}


def tooken_prices():
    # Public catalog prices in kopecks per million tokens. Convert to micro-USD
    # per thousand with integer arithmetic. These are estimates, never invoices.
    snapshot = json.loads(Path("deploy/tooken-prices.json").read_text())
    fx = snapshot["rub_per_usd_x10000"]
    result = []
    for model, kopecks in snapshot["kopecks_per_million"].items():
        rate = (kopecks * 100000 + fx - 1) // fx
        result.append(dict(base_url="https://tooken.club/v1", model=model, estimated=True,
                           input_microusd_per_1000=rate, output_microusd_per_1000=rate))
    image = snapshot["image"]
    # Local reservation for one PNG, not a provider invoice.
    amount = image["kopecks_per_million"] * image["estimated_tokens"] * 100
    result.append(dict(base_url="https://tooken.club/v1", model=image["model"], estimated=True,
                       image_microusd=(amount + fx - 1) // fx))
    return result


def profile():
    values = read_environment()
    settings = private_settings(values)
    catalog = json.loads(Path("deploy/local-providers.json").read_text())
    providers = [item for item in catalog if item["base_url"] == "https://tooken.club/v1"]
    if len(providers) != 1 or providers[0]["protocol"] != "chat_completions":
        sys.exit("Проверь каталог Tooken Club.")

    prices = tooken_prices()
    credentials = dict(token=values["TELEGRAM_BOT_TOKEN"], base="", key="")
    if any(values.get(name) for name in MODEL_FIELDS):
        choice = values.get("ATLAS_CHAT_PROVIDER", "tooken").lower()
        if choice == "tooken":
            choice = "tooken club"
        base = next((p["base_url"] for p in providers if p["name"].lower() == choice), None)
        if not base:
            sys.exit("Личный бот поддерживает только Tooken Club. Проверь ATLAS_CHAT_PROVIDER и соответствие ключа.")
        key = values.get("ATLAS_CHAT_API_KEY", "")
        chat_key = base == "https://tooken.club/v1" and not key
        if not chat_key and (not re.fullmatch(r"[!-~]{1,1024}", key) or
                             key in (credentials["token"], settings["TELEGRAM_WEBHOOK_SECRET"])):
            sys.exit("Проверь ATLAS_CHAT_API_KEY в .env. Нужен отдельный ключ провайдера.")
        model = values.get("ATLAS_CHAT_MODEL", "")
        if (not re.fullmatch(r"[A-Za-z0-9_.:/-]{1,120}", model) or model == providers[0]["image_model"]
                or model in (key, credentials["token"])
                or "tc_live_" in model):
            sys.exit("Укажи ID модели в ATLAS_CHAT_MODEL в .env.")
        pair = (base, model)
        known = any((p["base_url"], p["model"]) == pair for p in prices)
        if not known or values.get("ATLAS_INPUT_MICROUSD_PER_1000") or values.get("ATLAS_OUTPUT_MICROUSD_PER_1000"):
            prices = [p for p in prices if (p["base_url"], p["model"]) != pair]
            prices.insert(0, dict(base_url=base, model=model,
                                  input_microusd_per_1000=positive(values, "ATLAS_INPUT_MICROUSD_PER_1000", 10**9),
                                  output_microusd_per_1000=positive(values, "ATLAS_OUTPUT_MICROUSD_PER_1000", 10**9)))
            settings["ATLAS_TURN_MICROUSD"] = str(positive(values, "ATLAS_TURN_MICROUSD", 10**9))
        if not chat_key:
            credentials.update(base=base, key=key)

    tool_model = values.get("ATLAS_TELEGRAM_TOOL_MODEL", "")
    if tool_model:
        if not any(rate["model"] == tool_model and "input_microusd_per_1000" in rate for rate in prices):
            sys.exit("Укажи ID текстовой модели из каталога в ATLAS_TELEGRAM_TOOL_MODEL.")
        settings["ATLAS_TELEGRAM_TOOL_MODEL"] = tool_model

    identity = {name: settings[name] for name in ("OWNER_TELEGRAM_ID", "TELEGRAM_BOT_ID")}
    identity["PROVIDER_BASE"] = credentials["base"]
    path = HOME/"settings.json"
    if path.exists():
        # Old installations included runtime settings here. Only compare the original bindings.
        try:
            previous = json.loads(path.read_text())
        except (ValueError, OSError):
            sys.exit("Не удалось проверить сохранённую привязку личного бота.")
        if not isinstance(previous, dict) or any(previous.get(name) != identity[name]
                                                for name in ("TELEGRAM_BOT_ID", "OWNER_TELEGRAM_ID")):
            sys.exit("Для этого профиля нужны прежние ID бота и владельца.")
        if previous.get("PROVIDER_BASE") and previous["PROVIDER_BASE"] != credentials["base"]:
            sys.exit("Для этого профиля укажи прежнего провайдера в .env. См. docs/providers.md.")

    policy = json.loads(Path("examples/policy.json").read_text())
    policy["owner_permissions"] = ["text.read", "project.read"]
    catalog = dict(providers=providers, office=notion_settings(values, settings), prices=prices, policy=policy)
    return settings, credentials, identity, catalog


def setup(check_only=False):
    settings, credentials, identity, files = profile()
    check(settings)
    if check_only:
        print("Настройки .env и Compose проверены без подключения к Telegram и модели.")
        return settings

    HOME.mkdir(mode=0o700, parents=True, exist_ok=True)
    if HOME.is_symlink() or HOME.stat().st_uid != os.geteuid() or HOME.stat().st_mode & 0o077:
        sys.exit("Проверь владельца и режим 0700 каталога "+str(HOME))
    catalog = Path(settings["ATLAS_PROVIDER_CONFIG_DIR"])
    catalog.mkdir(exist_ok=True)
    if catalog.is_symlink() or catalog.stat().st_uid != os.geteuid():
        sys.exit("Проверь каталог настроек провайдера.")
    catalog.chmod(0o755)
    run(settings, "run", "--build", "--no-deps", "--rm", "-T", "provision",
        input=json.dumps(credentials).encode())
    for filename, value in files.items():
        write_json(catalog/(filename+".json"), value, 0o644)
    write_json(HOME/"settings.json", identity)
    return settings


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["setup", "up", "ps", "down", "check"])
    action = parser.parse_args().action
    if action in ("ps", "down"):
        run({**management_settings(), "ATLAS_STUDIO": "true"}, *([action, "--all"] if action == "ps" else [action]))
        return

    settings = setup(check_only=action == "check")
    if action == "up":
        run(settings, "up", "--build", "-d", "--wait")
        run(settings, "ps", "--all")
        print("В личном чате с ботом нажми «Старт». После подключения модели спроси «Что ты умеешь?». "
              "Walt и другие серверы доступны в разделе «🔌 Интеграции».")
    elif action == "setup":
        print("Профиль подготовлен. Для запуска выполни make telegram-up.")


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError:
        sys.exit("Команда Docker Compose завершилась с ошибкой. Проверь сообщения выше.")
    except FileNotFoundError:
        sys.exit("Проверь доступность Docker в Linux и запусти команду из каталога server/.")
