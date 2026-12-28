#!/bin/sh
# Exercise the private configuration with disposable credentials and no egress.
set -eu
cd "$(dirname "$0")/.."
project=atlas-private-test-$(python3 -c 'import secrets; print(secrets.token_hex(7))')
scratch=$(mktemp -d)
export ATLAS_BOT_TOKEN_FILE="$scratch/telegram"
export OWNER_TELEGRAM_ID=8100000001 TELEGRAM_BOT_ID=8200000002 TELEGRAM_BOT_NAME=atlas_demo_bot
export ATLAS_DB_PASSWORD="$project" ATLAS_NEWS_DIRECT=false ATLAS_NOTIFICATIONS=false
export EXTERNAL_WRITES=false PUBLISH_MODE=draft TRADING_MODE=off CHANNEL_ID=
unset COMPOSE_PROFILES
unset ATLAS_TELEGRAM_CODE_LOGIN
printf '%s' "$TELEGRAM_BOT_ID:private-test-not-a-credential" > "$ATLAS_BOT_TOKEN_FILE"
chmod 444 "$ATLAS_BOT_TOKEN_FILE"
cat > "$scratch/isolated.yaml" <<'YAML'
services:
  api:
    ports: !reset []
  trade-executor:
    ports: !reset []
networks:
  outbound:
    internal: true
YAML
dc() {
    docker compose --env-file /dev/null -p "$project" -f compose.yaml -f private.yaml -f "$scratch/isolated.yaml" "$@"
}
finish() {
    dc down --volumes --remove-orphans
    rm -f "$scratch/isolated.yaml" "$ATLAS_BOT_TOKEN_FILE"
    rmdir "$scratch"
}
trap finish EXIT
dc up --no-build --pull never --wait --wait-timeout 60
dc exec -T api python3 -B - <<'PY'
import hmac
import json
import os
import time
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import Request, urlopen

def request(path, data=None, token=None):
    body = json.dumps(data).encode() if data is not None else None
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    req = Request("http://127.0.0.1:8080/api/v1/" + path, body, headers)
    with urlopen(req, timeout=5) as response:
        return json.load(response)

challenge = request("auth/challenge", {})
assert challenge["client_id"] == os.environ["TELEGRAM_BOT_ID"]
assert challenge["expires_in"] == 300 and len(challenge["nonce"]) == 64
for path in ("auth/code/request", "auth/code/verify"):
    try:
        request(path, {})
    except HTTPError as exc:
        assert exc.code == 404 and json.load(exc)["error"] == "unknown_action"
    else:
        raise AssertionError("Private profile enabled code login by default")

user = {"id": int(os.environ["OWNER_TELEGRAM_ID"]), "first_name": "Test"}
fields = {"auth_date": str(int(time.time())), "query_id": "private", "user": json.dumps(user)}
key = hmac.digest(b"WebAppData", Path("/run/secrets/telegram").read_bytes(), "sha256")
digest = "\n".join(f"{k}={v}" for k, v in sorted(fields.items()))
fields["hash"] = hmac.new(key, digest.encode(), "sha256").hexdigest()
token = request("auth/mini", {"initData": urlencode(fields)})["token"]
assert request("profile", token=token)["demo"] is False
for attempt in range(20):
    if set(request("status", token=token)["workers"]) == {"media", "worker", "scheduler", "trade-executor"}:
        break
    time.sleep(1)
else:
    raise AssertionError("private workers unavailable")

try:
    request("walt/connect", {"trade": True}, token)
except HTTPError as exc:
    assert exc.code == 403 and json.load(exc)["error"] == "trading_disabled"
else:
    raise AssertionError("private instance allowed trading")
print("Private profile, OIDC challenge, code login disabled, signed login, four workers, trading disabled OK")
settings = request("settings", token=token)
assert not any(settings.values())
saved = request("settings/update", {"publishing": True, "trading": True}, token)
assert saved["publishing"] and saved["trading"] and not saved["automatic"] and saved["channel_id"] is None
assert request("settings", token=token) == saved
for path, fields, status in (
    ("settings/update", {"channel_id": "-100333"}, 400),
    ("settings/channel/check", {"channel": "https://t.me/+invite"}, 400),
    ("settings/update", {"margin_limit": "100", "loss_limit": "10"}, 400),
    ("automations/create", {"key":"no-automatic", "output":"post","category":"rates","auto_publish":True}, 409),
    ("studio/settings", {"daily":0, "youtube":"UC"+"x"*22, "auto_release":True}, 409),
    ("settings/update", {"automatic": True}, 400),
):
    try:
        request(path, fields, token)
    except HTTPError as exc:
        assert exc.code == status
    else:
        raise AssertionError(path)
request("settings/update", {"publishing": False, "trading": False}, token)
assert request("settings/update", {"channel_id": None, "previous_channel_id": None}, token)["channel_id"] is None
print("Private preferences, manual limits rejected, automatic publishing blocked OK")
PY
if dc run --no-deps --rm -e OWNER_TELEGRAM_ID=8100000002 init; then
    echo "Installation accepted a different owner" >&2
    exit 1
fi
echo "Installation refused owner change OK"
