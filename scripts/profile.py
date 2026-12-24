"""Run one isolated Atlas installation. No profile grants a trading capability."""
import argparse
import json
import os
import subprocess

PROFILES = {
    "demo": ["deploy/profiles/demo.yaml"],
    "personal": ["deploy/direct.compose.yaml", "deploy/profiles/personal.yaml"],
    "channel": ["deploy/direct.compose.yaml", "deploy/profiles/personal.yaml", "deploy/profiles/channel.yaml"],
}


def compose(profile):
    command = ["docker", "compose", "-p", "atlas-"+profile]
    if profile == "demo":
        command.extend(["--env-file", "/dev/null"])
    for filename in ["compose.yaml", *PROFILES[profile]]:
        command.extend(["-f", filename])
    return command


def verify():
    # Use only synthetic paths and reject inherited trading switches.
    env = dict(os.environ, COMPOSE_ENV_FILES="/dev/null", COMPOSE_PROFILES="", TRADING_MODE="live",
               WALT_TRANSPORT="direct", ATLAS_MARKET_TRANSPORT="direct", OWNER_TELEGRAM_ID="12345",
               TELEGRAM_BOT_ID="67890", TELEGRAM_WEBHOOK_SECRET="fixture", ATLAS_PUBLISH_CHANNEL="-100999888",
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
            assert settings["PUBLISH_MODE"] == ("approval" if channel else "draft")
            assert settings["EXTERNAL_WRITES"] == ("true" if channel else "false")
            assert settings["TELEGRAM_TRANSPORT"] == ("local" if demo else "direct")
            if channel:
                assert settings["CHANNEL_ID"] == env["ATLAS_PUBLISH_CHANNEL"]
            if name in ("worker", "fast"):
                assert settings["ATLAS_PROVIDER_TRANSPORT"] == ("fixture" if demo else "direct")
                assert ("model_out" in service["networks"]) == sender
            assert ("ATLAS_CREDENTIALS_DIR" in settings) == (not demo and name == "worker")
        print(f"profile: {profile} ok", flush=True)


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
