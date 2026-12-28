"""Run one isolated Atlas installation. No profile grants a trading capability."""
import argparse
import json
import os
import subprocess
import telegram_setup

PROFILES = {
    "demo": ["deploy/profiles/demo.yaml"],
    "personal": ["deploy/direct.compose.yaml", "deploy/profiles/personal.yaml"],
    "channel": ["deploy/direct.compose.yaml", "deploy/profiles/personal.yaml", "deploy/profiles/channel.yaml"],
}


def compose(profile):
    command = ["docker", "compose", "-p", "atlas-"+profile]
    if profile == "demo":
        command.extend(["--env-file", "/dev/null"])
    for filename in ["compose.legacy.yaml", *PROFILES[profile]]:
        command.extend(["-f", filename])
    return command


def verify():
    telegram_setup.verify()
    # Use only synthetic paths and reject inherited trading switches.
    env = dict(os.environ, COMPOSE_ENV_FILES="/dev/null", COMPOSE_PROFILES="", TRADING_MODE="live",
               WALT_TRANSPORT="direct", ATLAS_MARKET_TRANSPORT="direct", OWNER_TELEGRAM_ID="12345",
               TELEGRAM_BOT_ID="67890", TELEGRAM_WEBHOOK_SECRET="fixture",
               ATLAS_BOT_TOKEN_PATH="/tmp/fixture-token", ATLAS_CREDENTIALS_DIR="/tmp/fixture-creds",
               ATLAS_PROVIDER_CONFIG_DIR="/tmp/fixture-config")
    for profile in PROFILES:
        config = json.loads(subprocess.check_output([*compose(profile), "config", "--format", "json"], env=env))
        services = config["services"]
        channel = profile == "channel"
        demo = profile == "demo"
        assert config["volumes"]["data"]["name"] == f"atlas-{profile}_data"
        for name in ("gateway", "worker", "fast", "scheduler", "trade-executor"):
            service = services[name]
            settings = service["environment"]
            assert settings["TRADING_MODE"] == "off"
            sender = not demo and name in ("worker", "fast")
            assert bool(service.get("secrets")) == sender
            if name == "trade-executor":
                assert settings["WALT_TRANSPORT"] == "fixture" and settings["EXTERNAL_WRITES"] == "false"
                assert list(service["networks"]) == ["default"]
                continue
            assert settings["ATLAS_MARKET_TRANSPORT"] == "fixture"
            publisher = channel and name == "worker"
            assert settings["PUBLISH_MODE"] == ("approval" if publisher else "draft")
            assert settings["EXTERNAL_WRITES"] == ("true" if publisher else "false")
            assert settings["TELEGRAM_TRANSPORT"] == ("local" if demo else "direct")
            assert (settings.get("ATLAS_CHANNEL_BINDING") == "true") == publisher
            if publisher:
                assert not settings.get("CHANNEL_ID")
            if name in ("worker", "fast"):
                assert settings["ATLAS_PROVIDER_TRANSPORT"] == ("fixture" if demo else "direct")
                assert ("model_out" in service["networks"]) == sender
            assert ("ATLAS_CREDENTIALS_DIR" in settings) == (not demo and name == "worker")
        print(f"profile: {profile} ok", flush=True)
    env.update(ATLAS_PUBLISH_MODE="auto", ATLAS_PUBLISH_CHANNEL="-100999888",
               ATLAS_BOARD_WRITES="true", ATLAS_CALENDAR_WRITES="false",
               ATLAS_OFFICE_CONFIG="/etc/atlas/office.json")
    config = json.loads(subprocess.check_output([*compose("channel"), "config", "--format", "json"], env=env))
    for role in ("gateway", "worker", "fast", "scheduler"):
        assert config["services"][role]["environment"]["PUBLISH_MODE"] == ("approval" if role == "worker" else "draft")
    assert config["services"]["trade-executor"]["environment"]["TRADING_MODE"] == "off"
    office = config["services"]["worker"]["environment"]
    assert not office.get("CHANNEL_ID")
    assert office["ATLAS_OFFICE_CONFIG"] == "/etc/atlas/office.json"
    assert office["ATLAS_BOARD_WRITES"] == "true" and office["ATLAS_CALENDAR_WRITES"] == "false"
    env["ATLAS_CONNECTOR_VAULT"] = "/tmp/fixture-office"
    config = json.loads(subprocess.check_output([*compose("channel"), "-f", "deploy/office.compose.yaml",
        "-f", "deploy/market.compose.yaml", "config", "--format", "json"], env=env))
    for role, service in config["services"].items():
        settings = service.get("environment", {})
        assert ("ATLAS_CONNECTOR_VAULT" in settings) == (role == "worker")
        if role in ("worker", "fast"):
            assert settings["ATLAS_MARKET_TRANSPORT"] == "direct"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("profile", choices=[*PROFILES, "check"])
    parser.add_argument("action", choices=["up", "down", "ps", "config", "keys"], default="up", nargs="?")
    parser.add_argument("options", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.profile == "check":
        verify()
        return
    actions = {"up": ["up", "--build", "-d"], "down": ["down"], "ps": ["ps"],
               "config": ["config", "-q"], "keys": ["run", "--build", "--rm", "keys", *args.options]}
    subprocess.run([*compose(args.profile), *actions[args.action]], check=True)


if __name__ == "__main__":
    main()
