"""Telegram code login, only on the isolated test network after the other suites."""
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import re
import sys
from threading import Barrier
from urllib.request import urlopen


OWNER = "8100000001"
REQUEST = "/auth/code/request"
VERIFY = "/auth/code/verify"


class Telegram(BaseHTTPRequestHandler):
    """Single-threaded inbox. The test can take a delivery exactly once."""

    def log_message(self, *_):
        pass

    def reply(self, body, status=200):
        raw = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        self.reply({}, 200 if self.path == "/ready" else 404)

    def do_POST(self):
        if self.path == "/take":
            inbox, self.server.inbox = self.server.inbox, []
            return self.reply(inbox)
        if self.path in ("/reject", "/wrong-chat", "/wrong-type", "/no-receipt"):
            self.server.failure = self.path
            return self.reply({})
        if self.path != "/botfixture/sendMessage":
            return self.reply({}, 404)

        data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        codes = re.findall(r"(?<!\d)[0-9]{8}(?!\d)", data.get("text", ""))
        if data.get("chat_id") != OWNER or data.get("protect_content") is not True or len(codes) != 1:
            return self.reply({"ok": False}, 400)
        if data.get("reply_markup") != {"inline_keyboard": [[{"text": "Скопировать код",
                                                             "copy_text": {"text": codes[0]}}]]}:
            return self.reply({"ok": False}, 400)
        failure, self.server.failure = self.server.failure, None
        if failure == "/reject":
            return self.reply({"ok": False, "error_code": 403})
        chat = dict(id=int(OWNER), type="private")
        result = dict(message_id=123, chat=chat)
        if failure == "/wrong-chat":
            chat["id"] += 1
        elif failure == "/wrong-type":
            chat["type"] = "group"
        elif failure == "/no-receipt":
            result["message_id"] = 0
        else:
            self.server.inbox.append(codes[0])
        self.reply({"ok": True, "result": result})


def fixture(action="take"):
    with urlopen("http://fixture:8100/" + action, data=b"", timeout=5) as response:
        return json.load(response)


def run():
    from server import call, sql

    assert sql("SELECT owner_id FROM installation WHERE demo") == OWNER
    assert sql("SELECT count(*) FROM telegram_login_codes") == "0"
    initial_sessions = int(sql("SELECT count(*) FROM sessions"))

    def post(path, body=None, status=200):
        return call("POST", path, body, status=status, bearer="")

    def rejected(path, body, status, reason):
        response = post(path, body, status)
        assert response["error"] == reason and "token" not in response and "challenge" not in response

    def race(path, body, failure, reason):
        barrier = Barrier(5, timeout=10)

        def submit(_):
            barrier.wait()
            return post(path, body, (200, failure))

        with ThreadPoolExecutor(5) as pool:
            answers = list(pool.map(submit, range(5)))
        losers = [answer for status, answer in answers if status == failure]
        assert len(losers) == 4
        assert all(item.get("error") == reason and "token" not in item and "challenge" not in item for item in losers)
        winner, = (answer for status, answer in answers if status == 200)
        return winner

    def delivered(answer):
        assert set(answer) == {"challenge", "expires_in", "retry_after"}
        assert answer["expires_in"] == 300 and answer["retry_after"] == 60
        assert re.fullmatch("[0-9a-f]{64}", answer["challenge"])
        code, = fixture()
        stored = sql("SELECT challenge_hash, length(code_hash) FROM telegram_login_codes "
                     "ORDER BY id DESC LIMIT 1").split("|")
        assert stored[0] != answer["challenge"] and int(stored[1]) > len(code)
        return dict(challenge=answer["challenge"], code=code)

    def advance(seconds):
        # Move both timestamps together, preserving the lifetime of the test challenges.
        sql(f"UPDATE telegram_login_codes SET created_at=created_at-interval '{seconds} seconds', "
            f"expires_at=expires_at-interval '{seconds} seconds'")

    assert post("/auth/challenge") == {"method": "telegram_code"}
    assert not fixture()
    foreign = dict(id=int(OWNER) + 1)
    rejected(REQUEST, foreign, 400, "invalid_input")
    rejected(REQUEST, {"chat_id": OWNER}, 400, "invalid_input")
    assert not fixture()

    first = delivered(race(REQUEST, {}, 429, "code_rate_limit"))
    rejected(REQUEST, {}, 429, "code_rate_limit")
    assert not fixture()
    for bad in ("1234567", "123456789", "1234567x", "１２３４５６７８", 12345678, None):
        rejected(VERIFY, dict(first, code=bad), 400, "invalid_input")
    rejected(VERIFY, dict(first, **foreign), 400, "invalid_input")
    rejected(VERIFY, dict(first, challenge="x" * 64), 400, "invalid_input")
    other = ("0" if first["challenge"][0] != "0" else "1") + first["challenge"][1:]
    rejected(VERIFY, dict(first, challenge=other), 410, "code_expired")
    assert sql("SELECT attempts FROM telegram_login_codes") == "0"

    advance(61)
    second = delivered(post(REQUEST))
    assert first["challenge"] != second["challenge"]
    rejected(VERIFY, first, 410, "code_expired")
    # Two independent draws can occasionally give the same digits.
    wrong = str((int(second["code"]) + 1) % 100000000).zfill(8)
    previous = first["code"] if first["code"] != second["code"] else wrong
    rejected(VERIFY, dict(second, code=previous), 401, "invalid_login_code")
    for _ in range(4):
        rejected(VERIFY, dict(second, code=wrong), 401, "invalid_login_code")
    rejected(VERIFY, second, 410, "code_expired")

    advance(61)
    expired = delivered(post(REQUEST))
    advance(301)
    rejected(VERIFY, expired, 410, "code_expired")
    advance(901)
    for failure in ("reject", "wrong-chat", "wrong-type", "no-receipt"):
        fixture(failure)
        rejected(REQUEST, {}, 502, "code_delivery_failed")
        assert not fixture()
        rejected(REQUEST, {}, 429, "code_rate_limit")
        advance(61)
    assert int(sql("SELECT count(*) FROM sessions")) == initial_sessions

    # Four failed deliveries and two successful ones exhaust the 15-minute window.
    delivered(post(REQUEST))
    advance(61)
    valid = delivered(post(REQUEST))
    advance(61)
    rejected(REQUEST, {}, 429, "code_rate_limit")
    assert not fixture()
    session = race(VERIFY, valid, 410, "code_expired")
    assert session["mini"] is False
    profile = call("GET", "/profile", bearer=session["token"])
    assert profile["id"] == OWNER and profile["mini"] is False
    rejected(VERIFY, valid, 410, "code_expired")
    assert int(sql("SELECT count(*) FROM sessions")) == initial_sessions + 1
    advance(901)
    delivered(post(REQUEST))
    print("Telegram login codes: owner, rate limit, attempts, expiry, delivery checks and single use OK")


if __name__ == "__main__":
    if sys.argv[1:] == ["serve"]:
        with HTTPServer(("0.0.0.0", 8100), Telegram) as service:
            service.inbox = []
            service.failure = None
            service.serve_forever()
    else:
        run()
