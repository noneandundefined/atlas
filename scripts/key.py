"""Install, rotate or revoke a server-side key. Never accept credentials in argv."""
import argparse
import fcntl
import json
import os
import pathlib
import re
import tempfile
import uuid
from urllib.parse import urlsplit


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("address")
    parser.add_argument("label")
    parser.add_argument("--directory", default="local-secrets")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--credential", help="Name of a service credential mounted for the worker")
    mode.add_argument("--demo", action="store_true")
    mode.add_argument("--revoke", action="store_true")
    args = parser.parse_args()
    base = args.address.rstrip("/")
    parts = urlsplit(base)
    if (parts.scheme != "https" or not parts.hostname or parts.username is not None
            or parts.query or parts.fragment or not re.fullmatch(r"https://[a-z0-9.-]+(?::[0-9]+)?(?:/[a-zA-Z0-9._/-]*)?", base)
            or not re.fullmatch(r"[\w .-]{1,48}", args.label)):
        parser.error("Use an HTTPS destination and a short public label")

    directory = pathlib.Path(args.directory)
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    if directory.is_symlink() or directory.stat().st_mode & 0o077 or directory.stat().st_uid != os.geteuid():
        parser.error("The server key directory must be private (0700)")

    if args.credential and not re.fullmatch(r"[a-zA-Z0-9_-]{1,64}", args.credential):
        parser.error("Use a service credential name, never a path or a key")

    # Lock a stable inode across replacement, including the read of the previous version.
    target = directory / "keys.json"
    with (directory / ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if target.is_symlink():
            parser.error("Expected a regular key file")
        entries = json.loads(target.read_text()) if target.exists() else []
        kept = [item for item in entries if (item["base_url"], item["label"]) != (base, args.label)]
        if args.revoke:
            if len(kept) == len(entries):
                parser.error("Key not found for this destination")
        else:
            kept.append(dict(label=args.label, base_url=base, secret_ref=str(uuid.uuid4()),
                             credential=args.credential, demo=args.demo))

        payload = json.dumps(kept).encode()
        if len(payload) > 1024 * 1024:
            parser.error("Key file size limit exceeded")
        with tempfile.NamedTemporaryFile(dir=directory, delete=False) as fp:
            fp.write(payload)
            fp.flush()
            os.fsync(fp.fileno())
        os.replace(fp.name, target)


if __name__ == "__main__":
    main()
