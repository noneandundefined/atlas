"""Run the release binaries on loopback. Only retry recognized failures before main."""
from concurrent.futures import ThreadPoolExecutor
import os
import signal
import subprocess
import time
from urllib.error import HTTPError, URLError
from urllib.request import urlopen

from smoke import check_gateway


def start(command, **kwargs):
    env = dict(kwargs.pop("env", os.environ), TSAN_OPTIONS="halt_on_error=1")
    for attempt in range(1, 101):
        process = subprocess.Popen(command, env=env, stdout=subprocess.PIPE, **kwargs)
        marker = process.stdout.readline()
        if marker == "atlas-main\n":
            print(f"tsan: {command[0]} entered main on attempt {attempt}", flush=True)
            return process
        output, error = process.communicate(timeout=5)
        mapping = error.startswith("FATAL: ThreadSanitizer: unexpected memory mapping")
        pre_main = process.returncode == -signal.SIGSEGV and not error
        if marker or output or "WARNING: ThreadSanitizer" in error or not (mapping or pre_main):
            raise RuntimeError(f"TSan startup failed for {command[0]}: {error[:400]}")
    raise RuntimeError(f"TSan could not start {command[0]}")


def reject_callback(_):
    try:
        with urlopen("http://127.0.0.1:8765/callback?state=bad&code=dummy_code", timeout=3):
            return False
    except HTTPError as exc:
        return exc.code == 400
    except URLError:
        return False


def check_executor():
    env = dict(PATH=os.environ["PATH"], TELEGRAM_BOT_ID="123", OWNER_TELEGRAM_ID="432",
               PGHOST="127.0.0.1", WALT_TRANSPORT="direct", TRADING_MODE="readonly")
    with start(["build-tsan/trade-executor"], env=env, stderr=subprocess.PIPE, text=True) as process:
        try:
            for _ in range(100):
                if reject_callback(0):
                    break
                time.sleep(0.03)
            else:
                raise RuntimeError("OAuth loopback listener was not ready")
            with ThreadPoolExecutor(max_workers=5) as pool:
                assert all(pool.map(reject_callback, range(25)))
        finally:
            process.terminate()
            output, error = process.communicate(timeout=6)
        assert not error and process.returncode == 0 and "dummy_code" not in output
    print("tsan: 25 concurrent invalid OAuth callbacks rejected")


if __name__ == "__main__":
    for binary in ("unit", "market-test"):
        with start(["build-tsan/"+binary], stderr=subprocess.PIPE, text=True) as process:
            output, error = process.communicate(timeout=60)
            assert process.returncode == 0 and not error, error
            print(output.rstrip())
    check_gateway("build-tsan/gateway", start)
    check_executor()
