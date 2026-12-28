"""Model catalog and PNG transport for the isolated browser test network."""
from base64 import b64encode
from http.server import ThreadingHTTPServer
from io import BytesIO
import json
from pathlib import Path
import sys
from PIL import Image, ImageDraw

sys.path.insert(0, "/atlas/deploy")
from server_fixture import Fixture

image_model = json.loads(Path("deploy/tooken-prices.json").read_text())["image"]["model"]
media_models = (
    image_model,
    "chirp-3-hd", "eleven-flash-v2.5", "grok-tts", "grok-voice", "grok-voice-tts-1.0", "kokoro-82m",
    "grok-imagine-video-1.5-lite-480p", "grok-imagine-video-480p", "happywan-720p",
    "muse-video-2.0-720p", "seedance-2-mini-480p", "veo-3.1-lite-720p",
)


class BrowserFixture(Fixture):
    def send(self, value, status=200):
        if self.path == "/v1/models" and status == 200:
            existing = {row["id"] for row in value["data"]}
            value["data"].extend({"id": model} for model in media_models if model not in existing)
        super().send(value, status)

    def do_POST(self):
        if self.path != "/v1/images/generations":
            return super().do_POST()
        if not self.authorized():
            return
        data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if data.get("model") != image_model or not data.get("prompt"):
            return self.send({"error": "model"}, 400)
        sample = Image.new("RGB", (384, 256), "#423f53")
        ImageDraw.Draw(sample).text((140, 124), "TEST FIXTURE")
        stream = BytesIO()
        sample.save(stream, format="PNG")
        self.send({"data": [{"b64_json": b64encode(stream.getvalue()).decode()}]})


ThreadingHTTPServer(("0.0.0.0", 8100), BrowserFixture).serve_forever()
