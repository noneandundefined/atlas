"""Offline secret installation for the private Compose profile, via stdin only."""
import json
import os
import secrets
import stat
from pathlib import Path
import subprocess
import sys
import tempfile


def install(path, value):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as handle:
        os.fchmod(handle.fileno(), 0o400)
        handle.write(value.encode("ascii"))
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(handle.name, path)


def ensure_seal():
    # Never replace the master key on restart or when two setup processes race.
    path = Path("/run/atlas-seal/master")
    if not path.exists():
        with tempfile.NamedTemporaryFile(dir=path.parent) as handle:
            os.fchmod(handle.fileno(), 0o400)
            handle.write(secrets.token_bytes(32))
            handle.flush()
            os.fsync(handle.fileno())
            try:
                os.link(handle.name, path)
            except FileExistsError:
                pass
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_size != 32 or info.st_uid != os.geteuid() or info.st_mode & 0o077:
        sys.exit("Проверь закрытый том seal. Ключ шифрования не изменён.")


def main():
    data = json.load(sys.stdin)
    path = Path("/vault/keys.json")
    entries = json.loads(path.read_text()) if path.exists() else []
    if entries and (not data["key"] or len(entries) != 1 or entries[0]["base_url"] != data["base"]
                    or entries[0]["credential"] != "provider" or entries[0]["label"] != "Основной"):
        sys.exit("Привязка ключа отличается. Настройки не изменены.")
    ensure_seal()
    install(Path("/run/telegram/token"), data["token"])
    if data["key"]:
        install(Path("/run/atlas-credentials/provider"), data["key"])
        if entries:
            return
        subprocess.run(["python3", "-B", "/key.py", data["base"], "Основной",
                        "--directory", "/vault", "--credential", "provider"], check=True)


if __name__ == "__main__":
    main()
