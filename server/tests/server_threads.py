"""Run in the unnetworked builder. Exercise concurrent HTTP callbacks during a storage outage."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import subprocess
import time
from urllib.error import URLError, HTTPError
from urllib.request import urlopen
from tsan import start


def request(index):
    path = ("/health/live", "/health/ready", "/api/v1/profile")[index % 3]
    try:
        with urlopen("http://127.0.0.1:8080" + path, timeout=4) as response:
            return response.status == 200 and path == "/health/live"
    except HTTPError as exc:
        return exc.code == 503 and path != "/health/live"
    except URLError:
        return False


if __name__ == "__main__":
    assert Path("/.dockerenv").exists()
    root = Path("/run/atlas-bot")
    root.mkdir(exist_ok=True)
    with (root/"telegram").open("xb") as file:
        file.write(b"456:fixture_only_123456789")
    env = dict(PATH=os.environ["PATH"], PGHOST="127.0.0.1", ATLAS_ENV="demo",
               OWNER_TELEGRAM_ID="432", TELEGRAM_BOT_ID="456")
    with start(["build-tsan/atlas-server", "api"], env=env, stderr=subprocess.PIPE, text=True) as server:
        try:
            for _ in range(100):
                if request(0):
                    break
                time.sleep(.02)
            with ThreadPoolExecutor(max_workers=10) as pool:
                assert all(pool.map(request, range(120)))
        finally:
            server.terminate()
            output, error = server.communicate(timeout=10)
        assert not error and server.returncode == 0, error[:500]
    print("TSan server: 120 concurrent liveness, readiness and fail-closed requests OK")
