"""Private polling with a loopback-only Walt callback. Provision secrets offline."""
import argparse
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile

HOME = Path.home()/".config"/"atlas-telegram"
ENV_FILE = Path(".env")
LIMITS = {
    "JOB_LEASE_SECONDS": 3600, "JOB_MAX_ATTEMPTS": 100, "BUTTON_TTL_SECONDS": 86400,
    "JOB_QUEUE_LIMIT": 1000000, "CONNECT_TIMEOUT_MS": 120000, "REQUEST_TIMEOUT_MS": 120000,
    "ATLAS_TURN_TOKENS": 9999999999,
}
MODEL_FIELDS = {"ATLAS_CHAT_PROVIDER", "ATLAS_CHAT_MODEL", "ATLAS_CHAT_API_KEY",
                "ATLAS_INPUT_MICROUSD_PER_1000", "ATLAS_OUTPUT_MICROUSD_PER_1000"}
FIELDS = set(LIMITS) | MODEL_FIELDS | {
    "OWNER_TELEGRAM_ID", "TELEGRAM_BOT_ID", "TELEGRAM_BOT_TOKEN", "TELEGRAM_WEBHOOK_SECRET",
    "ATLAS_TURN_MICROUSD",
}
CMD = ["docker", "compose", "--env-file", "/dev/null", "-p", "atlas-telegram",
       "-f", "compose.yaml", "-f", "deploy/profiles/telegram.yaml"]


def run(settings, *args, **kwargs):
    env = {k: v for k, v in os.environ.items()
           if k not in FIELDS and not k.startswith(("ATLAS_", "TELEGRAM_", "COMPOSE_", "TRADING_",
                                                   "CHANNEL_ID", "EXTERNAL_WRITES", "PUBLISH_", "WALT_"))}
    env.update(settings)
    return subprocess.run([*CMD, *args], env=env, check=True, **kwargs)


def check(settings):
    output = run(settings, "config", "--format", "json", stdout=subprocess.PIPE)
    services = json.loads(output.stdout)["services"]
    executor = services.pop("trade-executor")
    assert set(services) == {"db", "migrate", "gateway", "worker", "fast", "scheduler", "poll"}
    assert not any(service.get("ports") for name, service in services.items() if name != "gateway")
    for service, number in ((executor, 8765), (services["gateway"], 8766)):
        port, = service["ports"]
        assert (port["host_ip"], str(port["published"]), port["target"]) == ("127.0.0.1", str(number), number)
    assert all(services[name]["environment"]["ATLAS_MCP_CALLBACK"] == "true" for name in ("worker", "gateway"))
    env = executor["environment"]
    assert env["TRADING_MODE"] == "confirm" and env["WALT_TRANSPORT"] == "direct"
    assert env["EXTERNAL_WRITES"] == "true"
    assert env["PUBLISH_MODE"] == "draft" and not executor.get("volumes")
    assert "emulator" not in executor.get("depends_on", {})
    for name in ("gateway", "worker", "fast", "scheduler", "poll"):
        service = services[name]
        env = service["environment"]
        publishing = name == "worker"
        assert env["TELEGRAM_TRANSPORT"] == env["ATLAS_FEED_TRANSPORT"] == "direct"
        assert env["TRADING_MODE"] == "off"
        assert (env.get("ATLAS_CHANNEL_BINDING") == "true") == publishing
        assert env.get("WALT_TRANSPORT") != "direct"
        assert env["PUBLISH_MODE"] == ("approval" if publishing else "draft")
        assert env["EXTERNAL_WRITES"] == ("true" if publishing else "false")
        assert env["CHANNEL_ID"] == ""
        assert env["ATLAS_BOARD_WRITES"] == env["ATLAS_CALENDAR_WRITES"] == "false"
        targets = {v["target"] for v in service.get("volumes", [])}
        assert ("/run/telegram" in targets) == (name in ("worker", "fast", "poll"))
        assert ("/run/atlas-credentials" in targets) == (name == "worker")
        assert ("/run/atlas-seal" in targets) == (name in ("gateway", "worker"))
        if name in ("worker", "fast"):
            assert env["ATLAS_PROVIDER_TRANSPORT"] == "direct" and env["ATLAS_MARKET_TRANSPORT"] == "wallet"
            assert not env.get("ATLAS_OFFICE_CONFIG")
        assert "emulator" not in service.get("depends_on", {})
    print("Личный Telegram · канал и Wallet MCP подключаются в чате. Каждая публикация и заявка требуют подтверждения.")


def management_settings():
    # Compose interpolates the whole file even for ps/down. Neither command needs credentials.
    return {"TELEGRAM_BOT_ID": "123456", "OWNER_TELEGRAM_ID": "98765", "TELEGRAM_WEBHOOK_SECRET": "fixture",
            "ATLAS_PROVIDER_CONFIG_DIR": str(HOME/"catalog")}


def verify():
    check(management_settings())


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
    if values.get("ATLAS_TURN_MICROUSD") == "0":
        settings["ATLAS_TURN_MICROUSD"] = "0"
    elif values.get("ATLAS_TURN_MICROUSD"):
        settings["ATLAS_TURN_MICROUSD"] = str(positive(values, "ATLAS_TURN_MICROUSD", 10**9))
    for name, maximum in LIMITS.items():
        if values.get(name):
            settings[name] = str(positive(values, name, maximum))
    return settings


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
    catalog = dict(providers=providers, office={}, prices=prices, policy=policy)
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
    catalog = HOME/"catalog"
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
        run(management_settings(), *([action, "--all"] if action == "ps" else [action]))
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
        sys.exit("Проверь доступность Docker в Linux и запусти команду из корня проекта.")
