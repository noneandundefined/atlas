"""Use only the disposable PostgreSQL and HTTP emulators of tests/compose.yaml."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from urllib.request import build_opener, ProxyHandler
import uuid


def emulator(path, body=None):
    opener = build_opener(ProxyHandler({}))
    data = json.dumps(body).encode() if body is not None else None
    with opener.open("http://emulator:8090/fixtures/studio-" + path, data=data, timeout=5) as reply:
        return json.load(reply)


def compile_client(binary):
    flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "libpq", "jansson", "openssl", "libcurl"],
                                    text=True).split()
    sources = ["tests/studio_transport.c", "src/storage/video.c", "src/storage/db.c", "src/core/config.c",
               "src/integrations/http.c", "src/integrations/bot_api.c", "src/integrations/channel.c",
               "src/integrations/buttons.c", "src/integrations/markdown.c", "src/providers/local.c",
               "src/providers/policy.c", "src/providers/protocol.c", "src/providers/adapter.c",
               "src/providers/budget.c", "src/providers/tooken.c", "src/storage/seal.c", "src/integrations/mcp_access.c"]
    subprocess.run(["cc", "-std=c17", "-D_POSIX_C_SOURCE=200809L", "-Wall", "-Wextra", "-Wpedantic", "-Werror",
                    "-Iinclude", "-Isrc", "-ffunction-sections", "-Wl,--gc-sections", "-o", binary,
                    *sources, *flags], check=True)


def exercise(binary, media):
    subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=540x960:r=30",
                    "-t", "1", "-c:v", "libx264", "-preset", "ultrafast", "-movflags", "+faststart", media],
                   check=True)
    subprocess.run(["ffmpeg", "-v", "error", "-xerror", "-i", media, "-f", "null", "-"], check=True)
    digest = hashlib.sha256(media.read_bytes()).hexdigest()
    spec = dict(artifact=media.parent.name, version=1, sha256=digest, bytes=media.stat().st_size,
                width=540, height=960, duration=1)
    assert spec["bytes"] > 65536
    env = dict(os.environ, TELEGRAM_TRANSPORT="fixture", CHANNEL_ID="-10011223344", PUBLISH_MODE="approval",
               EXTERNAL_WRITES="true", ATLAS_TEST_ASSISTANT="0")

    def send(**params):
        body = dict(send_format="video", caption="Учебная *проверка*", studio={**spec, **params})
        return subprocess.check_output([binary], input=json.dumps(body), env=env, text=True).strip()

    def receipts():
        return [r for r in emulator("receipts") if r["chat_id"] == -10011223344 and r["sha256"] == digest]

    before = len(receipts())
    assert send().isdigit() and receipts()[-1]["multipart"]
    assert send().isdigit() and not receipts()[-1]["multipart"]
    emulator("behavior", {"next": "expired"})
    assert send().isdigit() and receipts()[-1]["multipart"]
    assert send(version=2).isdigit() and receipts()[-1]["multipart"]
    assert len(receipts()) == before + 4
    for code in (401, 403, 429):
        emulator("behavior", {"next": code})
        assert send().startswith("0 telegram_rejected ")
    assert send(artifact="../escape") == "0 not_sent invalid_artifact"
    assert send(bytes=45_000_001) == "0 not_sent invalid_artifact"
    assert send(sha256="0" * 64) == "0 not_sent invalid_artifact"
    env["ATLAS_STUDIO_TELEGRAM_BYTES"] = "512"
    assert send() == "0 not_sent invalid_artifact"
    del env["ATLAS_STUDIO_TELEGRAM_BYTES"]
    emulator("behavior", {"next": "disconnect"})
    assert send().startswith("0 unconfirmed ")
    assert len(receipts()) == before + 5

    link = media.parent.with_name(str(uuid.uuid4()))
    link.symlink_to(media.parent)
    try:
        assert send(artifact=link.name) == "0 not_sent invalid_artifact"
    finally:
        link.unlink()
    link.hardlink_to(media)
    try:
        assert send() == "0 not_sent invalid_artifact"
    finally:
        link.unlink()
    with media.open("r+b") as output:
        output.seek(-8, 2)
        output.write(b"tampered")
    assert send() == "0 not_sent invalid_artifact"
    assert len(receipts()) == before + 5


def main():
    if any(os.getenv(key) != value for key, value in (("PGDATABASE", "atlas_test"), ("PGUSER", "atlas_test"),
                                                      ("PGHOST", "db"))):
        raise RuntimeError("Only tests/compose.yaml is supported")
    subprocess.run(["psql", "-Xq", "-v", "ON_ERROR_STOP=1", "-f", "tests/studio_transport.sql"], check=True)
    with TemporaryDirectory() as work:
        binary = Path(work) / "channel"
        compile_client(binary)
        folder = Path("/studio") / str(uuid.uuid4())
        folder.mkdir(mode=0o700)
        media = folder / "video.mp4"
        try:
            exercise(binary, media)
        finally:
            media.unlink(missing_ok=True)
            folder.rmdir()
    print("Studio transport: H.264 multipart, cache, revocation, rejection and ambiguous delivery OK")


if __name__ == "__main__":
    main()
