"""HTTP checks run exclusively in the isolated Compose project."""
from concurrent.futures import ThreadPoolExecutor
from base64 import b64encode
from io import BytesIO
from PIL import Image
from hashlib import sha256
from pathlib import Path
from subprocess import check_output
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import Request, urlopen
from uuid import uuid4
import hmac
import json
import os
import re
import sys
import time

import server_content
import server_market
import server_media
import server_oidc

OWNER = int(os.environ["OWNER_TELEGRAM_ID"])
BOT = Path("/run/atlas-bot/telegram").read_bytes()
TOKENS = {}


def sql(statement):
    assert os.environ["PGDATABASE"] == "atlas_server" and os.environ["PGHOST"] == "db"
    return check_output(["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-c", statement], text=True).strip()


def call(method, path, data=None, status=200, mini=True, *, bearer=None, raw=None):
    if method == "GET" and data:
        path += "?" + urlencode(data)
    if method == "POST" and raw is None:
        raw = json.dumps(data or {}).encode()
    headers = {"Content-Type": "application/json"}
    token = TOKENS.get(mini) if bearer is None else bearer
    if token:
        headers["Authorization"] = "Bearer " + token
    req = Request("http://api:8080/api/v1" + path, data=raw, method=method, headers=headers)
    try:
        response = urlopen(req, timeout=90)
    except HTTPError as exc:
        response = exc
    with response:
        payload = response.read()
        expected = status if isinstance(status, tuple) else (status,)
        if response.status not in expected:
            code = json.loads(payload).get("error") if payload.startswith(b"{") else None
            raise AssertionError((method, path, response.status, status, code))
        assert response.headers["Cache-Control"] == "no-store"
        if isinstance(status, tuple):
            return response.status, json.loads(payload)
        return json.loads(payload) if "application/json" in response.headers["Content-Type"] else payload


def login(mini, owner=OWNER, offset=0, status=200, tamper=False):
    fields = dict(auth_date=str(int(time.time()) + offset))
    user = dict(id=owner, first_name="Тест + 1", username="atlas_" + uuid4().hex[:8])
    if mini:
        fields.update(user=json.dumps(user, ensure_ascii=False), query_id=uuid4().hex, signature="fixture")
        key = hmac.digest(b"WebAppData", BOT, "sha256")
        path = "/auth/mini"
    else:
        fields.update(user)
        key = sha256(BOT).digest()
        path = "/auth/telegram"
    check = "\n".join(f"{k}={fields[k]}" for k in sorted(fields))
    fields["hash"] = hmac.new(key, check.encode(), sha256).hexdigest()
    if tamper:
        fields["auth_date"] = str(int(fields["auth_date"]) - 1)
    data = {"initData": urlencode(fields)} if mini else fields
    answer = call("POST", path, data, status=status, bearer="")
    if status == 200:
        assert answer["mini"] is mini
        call("POST", path, data, status=409, bearer="")
        TOKENS[mini] = answer["token"]
        if mini:
            call("POST", path, {"initData": data["initData"] + "&hash=" + fields["hash"]}, status=401)


def until(read, condition):
    deadline = time.monotonic() + 35
    while time.monotonic() < deadline:
        value = read()
        if condition(value):
            return value
        time.sleep(.25)
    raise AssertionError("worker deadline")


def identity():
    assert sql("SELECT demo FROM installation") == "t"
    assert sql("SELECT version FROM server_versions ORDER BY version").splitlines() == [str(i) for i in range(1, 12)]
    call("GET", "/profile", status=401, bearer="")
    for mini in (True, False):
        login(mini, owner=OWNER + 1, status=403)
        login(mini, offset=-1000, status=401)
        login(mini, offset=300, status=401)
        login(mini, tamper=True, status=401)
        login(mini)
        profile = call("GET", "/profile", mini=mini)
        assert profile["demo"] and profile["mini"] is mini and profile["id"] == str(OWNER)
    call("POST", "/auth/logout")
    call("GET", "/profile", status=401)
    login(True)
    digest = sha256(TOKENS[True].encode()).hexdigest()
    sql(f"UPDATE sessions SET expires_at=now()-interval '1 second' WHERE digest='{digest}'")
    call("GET", "/profile", status=401)
    login(True)
    print("Telegram signatures, 64-bit owner, replay, expiry, logout OK", flush=True)


def channel_checks(settings):
    endpoint = "/settings/channel/check"
    expected = {"title": "Редакция Atlas", "channel_id": "-1000000000888", "username": "atlas_preview"}
    for channel in ("@ATLAS_PREVIEW", "t.me/atlas_preview", "https://t.me/atlas_preview/8?single",
                    "https://t.me/s/atlas_preview/8", "t.me/atlas_preview/7/8/", "-1000000000888"):
        assert call("POST", endpoint, {"channel": channel}) == expected

    for internal in (1, 100000000000, 997852516352):
        private = call("POST", endpoint, {"channel": f"https://t.me/c/{internal}/10/28?single"})
        assert private["channel_id"] == str(-1000000000000 - internal) and private["username"] is None

    for invalid in ("", "t.me/+invite", "t.me/joinchat/invite", "t.me/c/0/1", "t.me/c/997852516353/1",
                    "t.me/c/12", "t.me/c/12/0", "t.me/atlas_preview//12", "t.me/atlas_preview/not-a-post",
                    "https://t.me.evil.test/atlas_preview", "https://t.me@evil.test/atlas_preview",
                    "-100888", "-1997852516353", "-1000000000000", "@atlas_preview/1", 123):
        call("POST", endpoint, {"channel": invalid}, 400)
    for target, code in (("@atlas_group", "channel_required"), ("@atlas_readonly", "channel_forbidden"),
                         ("@atlas_other_bot", "channel_forbidden"), ("@atlas_member", "channel_forbidden"),
                         ("@atlas_missing", "channel_inaccessible")):
        assert call("POST", endpoint, {"channel": target}, 422)["error"] == code
    call("POST", endpoint, {"channel": "@atlas_unavailable"}, 502)

    # A renamed channel, lost permissions or a newer selection in another tab must not be overwritten.
    change = dict(channel="@atlas_preview", channel_id=expected["channel_id"], previous_channel_id=settings["channel_id"])
    call("POST", "/settings/update", dict(change, channel_id=settings["channel_id"]), 409)
    call("POST", "/settings/update", dict(change, previous_channel_id=None), 409)
    call("POST", "/settings/update", dict(change, channel="@atlas_readonly", channel_id="-1000000000890"), 422)
    call("POST", "/settings/update", {"channel_id": "-1000000000890"}, 422)
    call("POST", "/settings/update", dict(change, publishing=True), 400)
    assert call("GET", "/settings") == settings
    print("Telegram channel links, private IDs, posting rights and stale bindings OK", flush=True)


def owner():
    routes = []
    for source in Path("/contract").glob("*.c"):
        routes += re.findall(r'\{"(POST|GET)", "/api/v1([^"]+)"', source.read_text())
    assert len(routes) == len(set(routes)) >= 89
    disabled = {"/auth/code/request", "/auth/code/verify"}
    assert all(("POST", path) in routes for path in disabled)
    for method, path in routes:
        if path in disabled:
            assert call(method, path, status=404, bearer="")["error"] == "unknown_action"
        elif path not in ("/auth/challenge", "/auth/oidc", "/auth/telegram", "/auth/mini"):
            call(method, path, status=401, bearer="")
    print(len(routes), "routes, all protected operations rejected without a session OK", flush=True)

    settings = call("GET", "/settings")
    channel_checks(settings)
    assert settings["trading"] and settings["news"] and settings["notifications"]
    assert "margin_limit" not in settings and "loss_limit" not in settings
    for bad in ({}, {"news": 1}, {"news": True, "unknown": False}, {"notifications": "true"},
                {"automatic": True}, {"channel_id": "@public"}, {"channel_id": -100333},
                {"margin_limit": "15"}, {"margin_limit": 15, "loss_limit": "10"},
                {"margin_limit": "0", "loss_limit": "10"}, {"margin_limit": "3", "loss_limit": "0.000000001"}):
        call("POST", "/settings/update", bad, status=400)
    assert settings == call("GET", "/settings")
    until(lambda: call("GET", "/news"), lambda page: page["items"])
    call("POST", "/settings/update", {"news": False, "trading": False})
    paused = call("GET", "/news")
    assert paused["items"] and not paused["enabled"] and paused["next_at"] is None and not paused["error"]
    call("POST", "/news/refresh", {}, status=409)
    call("POST", "/walt/connect", {"trade": True}, status=403)
    call("POST", "/settings/update", {"trading": True})
    assert not call("GET", "/settings")["news"]
    assert call("POST", "/settings/update", {"news": True}) == settings
    assert call("GET", "/news")["enabled"]
    call("POST", "/settings/update", {"notifications": False})
    assert sql("INSERT INTO notifications(kind,summary,target) VALUES('paused','test','pause_1') RETURNING delivery") == "internal"
    call("POST", "/settings/update", {"notifications": True})
    assert sql("SELECT delivery FROM notifications WHERE target='pause_1'") == "internal"
    print("Owner preferences, paused feed, cached history, trading and forbidden fields OK", flush=True)

    change = dict(nickname="Атлас", avatar="https://example.test/avatar.jpg", description="Описание")
    call("POST", "/profile/update", change)
    assert all(call("GET", "/profile")[k] == v for k, v in change.items())
    call("POST", "/profile/update", {"avatar": "javascript:alert(0)"}, 400)
    call("POST", "/profile/update", raw=b'{"nickname":"a","nickname":"b"}', status=400)
    for kind in ("diary", "note"):
        data = dict(kind=kind, title="Запись", body="Тест", request_id=str(uuid4()))
        with ThreadPoolExecutor(5) as pool:
            entries = list(pool.map(lambda _: call("POST", "/notes/create", data), range(5)))
        assert len({n["id"] for n in entries}) == 1
        entry = call("GET", "/notes")[0]
        edit = dict(entry, body="Правка")
        assert call("POST", "/notes/update", edit)["version"] == 2
        call("POST", "/notes/delete", entry, 409)
        call("POST", "/notes/delete", dict(entry, version=2))
    assert not call("GET", "/notes")
    assert sql("SELECT count(*) FROM ai_usage") == "0"
    print("Profile, journal, concurrent requests, stale edits, no AI access OK", flush=True)


def model_choices(catalog):
    models = {item["model"]: item for item in catalog["models"]}
    assert models["unverified-model"]["capability"] == "unknown"
    assert models["gpt-6.2-astra"]["capability"] == "text"
    assert models["veo-3.1-lite-720p"]["display_name"] == "Veo 3.1 Lite"
    assert "chirp-3-hd" not in models
    choices = {"audio": "kokoro-82m", "image": "gpt-image-2.5-sunburst",
               "video": "seedance-2-mini-480p", "studio": "qwen3.8-flash"}
    for task, model in choices.items():
        kind = "text" if task == "studio" else task
        assert models[model]["capability"] == kind
        selection = dict(task=task, model=model)
        assert call("POST", "/ai/assign", selection) == selection
        for other in choices.values():
            if other != model:
                call("POST", "/ai/assign", dict(task=task, model=other), 422)
        assert sql(f"BEGIN; SELECT reserve_ai('{task}',1,500000)->>'model'; ROLLBACK") == model

    call("POST", "/ai/assign", dict(task="chat", model=choices["video"]), 422)
    call("POST", "/ai/assign", dict(task="unknown", model="qwen3.8-flash"), 422)
    call("POST", "/ai/assign", dict(task="audio"), 400)
    call("POST", "/ai/assign", dict(task="audio", model="chirp-3-hd"), 422)
    call("POST", "/ai/refresh", dict(key="should-not-be-sent"), 400)
    assert call("POST", "/ai/refresh")["assignments"] == choices
    call("POST", "/ai/connect", {"key": "rejected-credential"}, 502)
    assert call("GET", "/ai/models")["assignments"] == choices
    call("POST", "/ai/assign", dict(task="text", model=choices["audio"]), 422)
    applied = call("POST", "/ai/assign", dict(task="text", model="deepseek-v4-pro"))
    assert set(applied) == {"chat", "analysis", "signal", "news", "post", "course", "studio"}
    assert set(applied.values()) == {"deepseek-v4-pro"}
    choices.update(applied)
    assert call("GET", "/ai/models")["assignments"] == choices

    for task in ("audio", "video", "image"):
        reset = dict(task=task, model=None)
        assert call("POST", "/ai/assign", reset) == reset
        del choices[task]
        assert call("GET", "/ai/models")["assignments"] == choices
    print("Independent text, image, audio and video assignments, refresh, reset and capability checks OK", flush=True)


def chat_stream():
    request_id = str(uuid4())
    query = dict(request_id=request_id, offset=0)
    call("GET", "/chat/stream", query, 401, bearer="")
    call("GET", "/chat/stream", query, 404)
    call("GET", "/chat/stream", dict(query, offset=-1), 400)
    call("POST", "/chat/send", dict(request_id=request_id, message="stream-fixture"))
    first = until(lambda: call("GET", "/chat/stream", query), lambda row: bool(row["delta"]))
    assert first == {"status": "running", "delta": "Демо. ", "offset": len("Демо. ")}
    assert call("GET", "/chat")[-1]["reply"] == first["delta"]
    query["offset"] = first["offset"]
    last = until(lambda: call("GET", "/chat/stream", query), lambda row: row["status"] == "succeeded")
    answer = first["delta"] + last["delta"]
    assert answer == call("GET", "/chat")[-1]["reply"] == "Демо. Получено сообщение. Контекст: 4"
    assert last["offset"] == len(answer)
    assert call("GET", "/chat/stream", dict(query, offset=len(answer)))["delta"] == ""

    for message, status, reply in (("incomplete-fixture", "failed", "Демо. "),
                                   ("buffered-fixture", "succeeded", "Демо. Ответ без потока.")):
        call("POST", "/chat/send", dict(request_id=str(uuid4()), message=message))
        result = until(lambda: call("GET", "/chat")[-1], lambda row: row["status"] in ("failed", "succeeded"))
        assert result["status"] == status and result["reply"] == reply

    pending = dict(request_id=str(uuid4()))
    call("POST", "/chat/send", dict(pending, message="stream-fixture"))
    until(lambda: call("GET", "/chat/stream", dict(pending, offset=0)), lambda row: row["delta"] == "Демо. ")
    stopped = call("POST", "/chat/cancel", pending)
    assert stopped["status"] == "cancelled" and stopped["reply"] == "Демо. "
    print("Chat SSE, UTF-8 fragments, interrupted and buffered responses, cancellation OK", flush=True)


def chat_attachments():
    def upload(name, data):
        return {"name": name, "base64": b64encode(data).decode()}

    marker = b"ATLAS_FILE_CHECK_429"
    png = BytesIO()
    Image.new("RGB", (10, 4), "blue").save(png, "PNG")
    doc = upload("Анализ.md", marker)
    picture = upload("graph.png", png.getvalue())
    body = dict(request_id=str(uuid4()), message="", attachments=[doc, picture])
    call("POST", "/chat/send", body, 401, bearer="")
    call("POST", "/chat/send", dict(body, attachments=[]), 400)
    for bad in (None, {}, [doc] * 5, [dict(doc, name="../a.txt")], [dict(doc, name="a.exe")],
                [dict(doc, base64="a!!!")], [dict(doc, url="https://fixture.invalid")]):
        assert call("POST", "/chat/send", dict(body, attachments=bad), 400)["error"] == "invalid_attachment"
    oversized = upload("large.txt", b"a" * (6 * 1024 * 1024 + 1))
    assert call("POST", "/chat/send", dict(body, attachments=[oversized]), 413)["error"] == "attachments_too_large"
    row = call("POST", "/chat/send", body)
    assert row["attachments"] == [dict(name=doc["name"], size=len(marker)), dict(name="graph.png", size=len(png.getvalue()))]
    assert "base64" not in str(row) and "attachment_digest" not in row
    done = until(lambda: call("GET", "/chat")[-1], lambda item: item["status"] in ("failed", "succeeded"))
    assert done["reply"] == "Демо. Прочитан файл. Получено изображений: 1", done["attachment_error"]
    assert "base64" not in str(done) and done["attachments"] == row["attachments"]
    assert call("POST", "/chat/send", body) == done
    call("POST", "/chat/send", dict(body, attachments=[doc]), 409)
    assert sql("SELECT count(*) FROM chat_uploads") == "0"
    call("POST", "/chat/send", dict(body, request_id=str(uuid4()), attachments=[doc]))
    plain = until(lambda: call("GET", "/chat")[-1], lambda item: item["status"] in ("failed", "succeeded"))
    assert plain["reply"] == "Демо. Прочитан файл."
    attempts = sql("SELECT count(*) FROM ai_usage WHERE task='chat'")
    for file, reason in [(upload("fake.pdf", marker), "attachment_unreadable"),
                         (upload("long.txt", b"A" * 250000), "attachment_text_too_long")]:
        call("POST", "/chat/send", dict(body, request_id=str(uuid4()), attachments=[file]))
        failed = until(lambda: call("GET", "/chat")[-1], lambda item: item["status"] == "failed")
        assert failed["attachment_error"] == reason, failed["attachment_error"]
        assert sql("SELECT count(*) FROM chat_uploads") == "0"
    assert attempts == sql("SELECT count(*) FROM ai_usage WHERE task='chat'")
    print("Chat file transport, image processing, validation, replay and cleanup OK", flush=True)


def ai():
    key = "atlas-fixture-only"
    call("POST", "/ai/refresh", {}, 409)
    call("POST", "/ai/connect", {"key": "rejected-credential"}, 502)
    catalog = call("POST", "/ai/connect", {"key": key})
    assert key not in json.dumps(catalog)
    model_choices(catalog)
    assert sql("SELECT position('atlas-fixture-only'::bytea in sealed) FROM credentials WHERE name='tooken'") == "0"
    call("POST", "/ai/assign", {"task": "image", "model": "deepseek-v4-pro"}, 422)
    call("POST", "/ai/assign", {"task": "chat", "model": "unverified-model"}, 422)
    for task in ("chat", "analysis", "post", "course", "studio", "signal", "news"):
        call("POST", "/ai/assign", {"task": task, "model": "deepseek-v4-pro"})
    for index, message in enumerate(("Привет", "Продолжай", "dependency-failure")):
        data = dict(request_id=str(uuid4()), message=message)
        row = call("POST", "/chat/send", data)
        assert call("POST", "/chat/send", data)["id"] == row["id"]
        last = until(lambda: call("GET", "/chat")[-1], lambda x: x["status"] in ("succeeded", "failed"))
        if index < 2:
            assert last["status"] == "succeeded" and last["reply"].endswith(str(index * 2))
        else:
            assert last["status"] == "failed"
    stats = call("GET", "/ai/expenses")[0]
    assert stats["attempts"] == 3 and stats["errors"] == 1 and stats["output_tokens"] == 28
    assert stats["estimated_rub"] is None
    chat_stream()
    chat_attachments()
    refreshed = call("POST", "/ai/refresh")
    assert next(row for row in refreshed["models"] if row["model"] == "deepseek-v4-pro")["verified"]
    # This fixture delays its reply. Even an in-flight answer must not undo cancellation.
    pending = dict(request_id=str(uuid4()), message="cancel-fixture",
                   attachments=[dict(name="cancel.txt", base64="MTIz")])
    call("POST", "/chat/send", pending)
    assert call("POST", "/chat/cancel", {"request_id": pending["request_id"]})["status"] == "cancelled"
    assert sql("SELECT count(*) FROM chat_uploads") == "0"
    assert sql("SELECT reserve_ai('chat',100,1)") == ""
    call("POST", "/integrations/connect", {"service": "github", "url": "http://127.0.0.1", "token": key}, 400)
    call("POST", "/integrations/connect", {"service": "mcp", "token": key}, 400)
    for name in ("github", "trello", "youtube", "threads"):
        result = call("POST", "/integrations/connect", dict(service=name, token=key))
        assert result[name]["available"] and key not in json.dumps(result)
        call("POST", "/integrations/check", {"service": name})
    call("POST", "/integrations/disconnect", {"service": "github"})
    assert not call("GET", "/integrations")["github"]
    metrics = call("POST", "/statistics/refresh")
    assert metrics["demo"] and metrics["subscriber_sum"] == 62 and metrics["latest"]["threads"]["views"] is None
    call("POST", "/statistics/refresh", {}, 429)
    print("Encrypted credentials, model capabilities, chat, expenses, allowlist, statistics OK", flush=True)


def notification_inbox():
    endpoint = "/notifications/read-all"
    call("GET", "/notifications", {"summary": "bad"}, 400)
    for bad in ({}, {"id": 1}, {"through_id": 0}, {"through_id": -1}, {"through_id": True},
                {"through_id": "1"}, {"through_id": 1, "extra": False}):
        assert call("POST", endpoint, bad, 400)["error"] == "invalid_id"
    call("POST", endpoint, {"through_id": 999999999}, 404)

    # The latest 150 are already read. Older unread items still count for the bell.
    sql("""INSERT INTO notifications(kind,summary,target,delivery,read_at)
           SELECT 'inbox_test','Test','inbox_'||i,'internal',
                  CASE WHEN i>5 THEN now()-interval '1 day' END
           FROM generate_series(1,155) AS i ORDER BY i""")
    inbox = call("GET", "/notifications", {"summary": 1}, mini=False)
    assert len(inbox["items"]) == 150 and inbox["unread_count"] >= 5
    assert all(n["read_at"] for n in inbox["items"] if n["kind"] == "inbox_test")
    through = {"through_id": inbox["items"][0]["id"]}

    # A new item can arrive between rendering the dialog and clicking Read all.
    sql("INSERT INTO notifications(kind,summary,target,delivery) VALUES('inbox_test','New','later','internal')")
    assert call("POST", endpoint, through, mini=False)["updated"] == inbox["unread_count"]
    assert call("POST", endpoint, through) == {"updated": 0}
    assert sql("SELECT count(*) FROM notifications WHERE kind='inbox_test' AND read_at IS NULL") == "1"
    assert sql("SELECT read_at IS NULL FROM notifications WHERE kind='inbox_test' AND target='later'") == "t"
    assert sql("SELECT count(*) FROM notifications WHERE kind='inbox_test' AND read_at<now()-interval '1 hour'") == "150"
    assert sql("SELECT count(*) FROM notifications WHERE kind='inbox_test' AND delivery='internal'") == "156"
    latest = call("GET", "/notifications", {"summary": 1})
    assert latest["unread_count"] >= 1
    assert call("POST", endpoint, {"through_id": latest["items"][0]["id"]})["updated"] == latest["unread_count"]
    print("Bulk notification read, concurrent arrivals, pagination and delivery isolation OK", flush=True)


def final_checks():
    notes = call("GET", "/notifications")
    assert any(n["kind"] == "news" for n in notes)
    assert all(n["target"] for n in notes)
    assert call("POST", "/notifications/read", {"id": notes[0]["id"]})["read_at"]
    notification_inbox()
    assert {row["actor"] for row in call("GET", "/activity")} == {"atlas", "owner"}
    assert set(call("GET", "/status")["workers"]) == {"worker", "scheduler", "media", "trade-executor"}
    assert sql("SELECT count(*) FROM notifications WHERE delivery='sent'") == "0"
    assert sql("SELECT count(*) FROM chat WHERE status='cancelled' AND reply IS NULL") == "1"
    assert sql("SELECT count(*) FROM chat WHERE status='cancelled' AND reply='Демо. '") == "1"
    assert int(sql("SELECT count(*) FROM notifications WHERE delivery='demo' AND receipt=91234")) > 0
    disconnected = call("POST", "/ai/disconnect")
    assert not disconnected["connected"] and not disconnected["models"] and not disconnected["assignments"]
    call("POST", "/ai/refresh", {}, 409)
    print("Notifications, activity, four workers and disconnection OK", flush=True)


def recovery():
    until(lambda: sql("SELECT status FROM chat ORDER BY id DESC LIMIT 1"), lambda x: x == "unknown")
    assert sql("SELECT delivery FROM notifications WHERE target='recovery_1'") == "unknown"
    assert sql("SELECT count(*) FROM market_trades WHERE submitted_at IS NOT NULL") == "1"
    assert sql("SELECT count(*) FROM posts WHERE source='course' AND auto_publish") == "0"
    assert not call("GET", "/ai/models")["connected"]
    print("Worker restart, uncertain outcomes and retained data OK", flush=True)


if __name__ == "__main__":
    identity()
    suites = dict(oidc=lambda: server_oidc.run(call, sql), owner=owner, ai=ai, media=lambda: server_media.run(call, sql),
                  content=lambda: server_content.run(call, sql), market=lambda: server_market.run(call, sql),
                  final=final_checks)
    for name in sys.argv[1:] or suites:
        (recovery if name == "recovery" else suites[name])()
        print(name, "OK", flush=True)
