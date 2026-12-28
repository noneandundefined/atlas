"""Exercise the actual HTTP client against private, short-lived test listeners."""
import base64
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import ssl
import subprocess
import sys
import tempfile
import threading


class Service(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def send(self, value, code=200):
        data = json.dumps(value).encode()
        self.send_response(code)
        if code == 307:
            self.send_header("Location", "/blocked")
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path != "/team/v1/models" or self.headers.get("Authorization") != "Bearer test-only":
            return self.send({}, 403)
        self.send({"data": [{"id": "vendor/chat-7"}]})

    def do_POST(self):
        raw = self.rfile.read(int(self.headers["Content-Length"]))
        self.server.requests.append(self.path)
        if self.path == "/local/v1/audio/transcriptions":
            assert self.headers["Content-Type"].startswith("multipart/form-data")
            assert b'name="model"\r\n\r\nspeech-1' in raw and b'name="file"; filename="voice.wav"' in raw
            assert raw.count(b"RIFF") == 1 and not self.headers.get("Authorization")
            return self.send({"text": "ready"})
        body = json.loads(raw)
        if self.path in ("/local/v1/images/generations", "/local/v1/images/edits"):
            assert body["model"] == "paint-1" and body["n"] == 1 and body["output_format"] == "png"
            assert not self.headers.get("Authorization")
            if self.path.endswith("edits"):
                assert body["prompt"] == "edit" and body["images"] == [{"image_url": "data:image/png;base64,cG5n"}]
                return self.send({"data": [{"b64_json": "ZWRpdA=="}]})
            assert body["prompt"] == "draw" and "images" not in body
            return self.send({"data": [{"b64_json": "cG5n"}]})
        if self.path == "/local/v1/chat/completions" and not self.headers.get("Authorization"):
            return self.send({"choices": [{"message": {"content": "ready"}}]})
        if self.path == "/local/v1/responses":
            assert not self.headers.get("Authorization")
            answer = {"output": [{"type": "message", "content": [{"text": "ready"}]}]}
            if isinstance(body["input"], str):
                assert body["input"] in ("Reply with only pong", "one")
                return self.send(answer)
            assert not body["store"] and not body["stream"] and "tools" not in body
            assert body["instructions"] == "isolated" and body["max_output_tokens"] == 4096
            user, = body["input"]
            assert user["role"] == "user"
            question, *images = user["content"]
            assert question["type"] == "input_text"
            prompt = question["text"]
            sizes = []
            for item in images:
                prefix, data = item["image_url"].split(",", 1)
                assert item["type"] == "input_image" and prefix == "data:image/jpeg;base64"
                jpeg = base64.b64decode(data, validate=True)
                assert jpeg.startswith(b"\xff\xd8\xff") and jpeg.endswith(b"\xff\xd9")
                sizes.append(len(jpeg))
            if prompt in ("chart", "album"):
                assert sizes == ([512 << 10] if prompt == "chart" else [174762, 174763, 174763])
                assert 699050 < len(raw) < 1 << 20
                if prompt == "chart":
                    answer["status"] = "completed"
                    answer["usage"] = {"input_tokens": 1200, "output_tokens": 18}
                return self.send(answer)
            assert sizes == [16]
            if prompt == "partial":
                return self.send({"status": "incomplete", "output": [{"type": "message", "content": [{"text": "partial"}]}]})
            if prompt == "usage":
                answer["usage"] = {"input_tokens": 33000, "output_tokens": 18}
                return self.send(answer)
            return self.send({}, {"rejected": 422, "busy": 503}[prompt])
        if self.path == "/team/v1/chat/completions" and self.headers.get("Authorization") == "Bearer test-only":
            if "tools" in body:
                if body["messages"][0]["role"] != "system" or body["tools"][0]["function"]["name"] != "echo":
                    return self.send({}, 400)
                call = {"function": {"name": "echo", "arguments": '{"text":"demo"}'}}
                return self.send({"choices": [{"message": {"tool_calls": [call]}}],
                                  "usage": {"prompt_tokens": 15, "completion_tokens": 6}})
            if body["model"] == "redirect":
                return self.send({}, 307)
            return self.send({"choices": [{"message": {"content": "ready"}}]})
        if (self.path == "/json/ask" and self.headers.get("X-Atlas-Key") == "test-only" and
                self.headers.get("X-Team") == "demo" and "question" in body):
            if body["model"] == "bad":
                return self.send({"problem": "invalid", "result": "not a success"})
            return self.send({"result": "ready", "stats": {"in": 12, "out": 1}})
        if self.path == "/codec/generate" and "question" in body:
            return self.send({"answer": "ready"})
        self.send({}, 403)


def start(tls=None):
    service = ThreadingHTTPServer(("127.0.0.1", 0), Service)
    if tls:
        service.socket = tls.wrap_socket(service.socket, server_side=True)
    service.requests = []
    threading.Thread(target=service.serve_forever, daemon=True).start()
    return service


with tempfile.TemporaryDirectory() as root:
    directory = Path(root)
    crt = directory / "ca.pem"
    private = directory / "tls.pem"
    subprocess.run(["openssl", "req", "-x509", "-nodes", "-newkey", "rsa:2048", "-days", "1",
                    "-subj", "/CN=localhost", "-addext", "subjectAltName=IP:127.0.0.1",
                    "-keyout", private, "-out", crt], check=True, stderr=subprocess.DEVNULL)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(crt, private)
    tls, local = start(ctx), start()
    host = f"https://127.0.0.1:{tls.server_port}"
    http = f"http://127.0.0.1:{local.server_port}"
    catalog = [
        dict(name="Compatible", base_url=host + "/team/v1", local=True, protocol="chat_completions",
             auth="bearer", tools=True, stream=False),
        dict(name="Custom", base_url=host + "/json", local=True, protocol="json", auth="header",
             header="X-Atlas-Key", headers={"X-Team": "demo"}, method="ask", prompt_field="question",
             reply_field="result", error_field="problem", usage_field="stats", input_field="in",
             output_field="out", stream=False),
        dict(name="Local", base_url=http + "/local/v1", local=True, protocol="chat_completions",
             auth="none", stream=False, image_model="paint-1", speech_model="speech-1"),
        dict(name="Extension", base_url=http + "/codec", local=True, protocol="adapter",
             adapter="question", auth="none", stream=False),
        dict(name="Vision", base_url=http + "/local/v1", local=True, protocol="responses",
             auth="none", stream=True, vision=True, max_tokens=4096),
    ]
    config = directory / "profiles.json"
    config.write_text(json.dumps(catalog))
    credential = directory / "sample"
    credential.write_text("test-only\n")
    credential.chmod(0o400)
    for entry in catalog[:2]:
        subprocess.run(["python3", "scripts/key.py", entry["base_url"], "test", "--directory", root,
                        "--credential", "sample"], check=True)
    prices = directory / "prices.json"
    prices.write_text(json.dumps([dict(base_url="https://fixture.invalid/v1", model="metered",
                                       input_microusd_per_1000=100, output_microusd_per_1000=200)]))
    env = dict(os.environ, ATLAS_MODEL_PRICES=str(prices), ATLAS_PROVIDER_TRANSPORT="direct", ATLAS_PROVIDER_CATALOG=str(config),
               ATLAS_CREDENTIALS_DIR=root, ATLAS_KEY_FILE=str(directory / "keys.json"),
               ATLAS_PROVIDER_CA=str(crt), ATLAS_PROVIDER_ADAPTER=str(Path("build/codec.so").absolute()))
    subprocess.run([sys.argv[1]], env=env, check=True)
    assert "/blocked" not in tls.requests
    assert len(local.requests) == 15 and len(tls.requests) == 7, (local.requests, tls.requests)
    assert local.requests.count("/local/v1/responses") == 8
    assert local.requests.count("/local/v1/audio/transcriptions") == 1
    assert [path for path in local.requests if "/images/" in path] == [
        "/local/v1/images/generations", "/local/v1/images/edits"]
    assert "test-only" not in (directory / "keys.json").read_text()
    for entry in [dict(catalog[0], local=False, base_url="http://gateway.example.org/v1"),
                  dict(catalog[0], local=False, auth="none", base_url="https://gateway.example.org/v1"),
                  dict(catalog[1], header="Host"), dict(catalog[1], method="../bad"),
                  dict(catalog[1], headers={"X-Api-Key": "never-inline"}),
                  dict(catalog[1], headers={"X-Team": "a\r\nb"}), dict(catalog[1], script="bad")]:
        config.write_text(json.dumps([entry]))
        subprocess.run([sys.argv[1], "--invalid"], env=env, check=True)
    tls.shutdown()
    local.shutdown()
    print("direct: TLS, redirects, model list, headers, local, adapter, vision, usage and budgets ok")
