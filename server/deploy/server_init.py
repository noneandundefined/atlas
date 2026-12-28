"""Initialize dedicated volumes once. Never import from the old installation."""
import os
import pathlib
import secrets


def create(path, data):
    try:
        with path.open("xb") as target:
            target.write(data)
            target.flush()
            os.fsync(target.fileno())
    except FileExistsError:
        pass
    if not path.is_file() or not path.stat().st_size:
        raise SystemExit("invalid secret volume")


os.umask(0o077)
create(pathlib.Path("/run/atlas-seal/master"), secrets.token_bytes(32))
if os.environ["ATLAS_ENV"] == "demo":
    bot = os.environ["TELEGRAM_BOT_ID"]
    create(pathlib.Path("/run/atlas-bot/telegram"), (bot + ":" + secrets.token_urlsafe(32)).encode())
