import http.client
import json
import os
import signal
import socket
import subprocess
import sys
import time
from contextlib import contextmanager


def request(port, path, body=None, headers=None):
    client = http.client.HTTPConnection("127.0.0.1", port, timeout=4)
    try:
        client.request("GET" if body is None else "POST", path, body, headers or {})
        response = client.getresponse()
        return response.status, response.read()
    finally:
        client.close()


@contextmanager
def gateway(binary, env, stop=signal.SIGTERM, start=subprocess.Popen):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]

    process = start(
        [binary], env={**env, "ATLAS_PORT": str(port), "ATLAS_BIND": "127.0.0.1"},
        stderr=subprocess.PIPE, text=True,
    )
    try:
        deadline = time.monotonic() + 8
        while True:
            try:
                status, raw = request(port, "/health/live")
                assert status == 200 and json.loads(raw)["version"]
                break
            except ConnectionRefusedError:
                if process.poll() is not None or time.monotonic() >= deadline:
                    raise
                time.sleep(0.03)
        yield port
    finally:
        process.send_signal(stop)
        try:
            _, logs = process.communicate(timeout=8)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
            raise
        if "ThreadSanitizer: unexpected memory mapping" in logs:
            raise RuntimeError("ThreadSanitizer: unexpected memory mapping before gateway startup")
        assert process.returncode == 0, process.returncode
        assert "test_fixture_secret" not in logs
        assert [json.loads(line)["event"] for line in logs.splitlines()][-1] == "stopped"


def check_gateway(binary, start=subprocess.Popen):
    defaults = {"PATH": os.environ["PATH"], "TELEGRAM_BOT_ID": "99",
                "TELEGRAM_WEBHOOK_SECRET": "test_fixture_secret"}
    with gateway(binary, defaults, signal.SIGINT, start) as port:
        status, body = request(port, "/health/ready")
        assert status == 503 and json.loads(body)["reason"] == "invalid_owner_id"

    with gateway(binary, {**defaults, "OWNER_TELEGRAM_ID": "4200000000"}, start=start) as port:
        status, body = request(port, "/health/ready")
        assert status == 503 and json.loads(body)["reason"] == "storage"
        assert request(port, "/")[0] == 404
    print("smoke: live, ready, disabled, SIGINT, SIGTERM ok")


if __name__ == "__main__":
    check_gateway(sys.argv[1])
