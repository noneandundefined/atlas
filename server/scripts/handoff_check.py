"""Reproducible, offline owner journeys on a new tmpfs database."""
from pathlib import Path
import os
import subprocess
import uuid


def check(release=False, output=Path("artifacts/handoff")):
    project = "atlas-handoff-"+uuid.uuid4().hex[:12]
    command = ["docker", "compose", "--env-file", "/dev/null", "-p", project, "-f", "tests/compose.yaml"]
    env = dict(os.environ, ATLAS_TEST_TAG="release" if release else "local", COMPOSE_PROFILES="")
    output = output.resolve()
    output.mkdir(parents=True, exist_ok=True)

    def run(*args):
        subprocess.run([*command, *args], env=env, check=True)

    if not release:
        run("build", "emulator", "check")
    for suite in ("resume", "handoff", "notion_handoff"):
        # Each journey needs a fresh tmpfs database and fresh recipient counters.
        try:
            run("up", "-d", "--wait", "--no-build", "db", "emulator")
            run("run", "--rm", "-T", "--no-deps", "-v", str(output)+":/out", "check", "sh", "-ec",
                f"make -s migrate >/dev/null && python3 -u tests/{suite}.py")
        finally:
            run("down")
    print(f"handoff: ok · {output / 'README.md'}", flush=True)


if __name__ == "__main__":
    check()
