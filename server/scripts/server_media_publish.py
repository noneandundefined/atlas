"""Trusted delivery adapter. Credentials arrive only over a private socket."""
from hashlib import sha256
import json
from pathlib import Path
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from studio.platforms import Failure, Grant, Package, Publisher, SCOPES, canonical
from studio.planner import validate_plan
from studio.render import checksum, inspect
from studio.runner import artifact


def verify(ticket):
    folder = artifact(ticket["artifact"])
    result = ticket["data"]
    manifest = result["manifest"]
    path = folder / "video.mp4"
    plan_file = folder / "plan.json"
    if (path.is_symlink() or plan_file.is_symlink() or path.stat().st_size != manifest["bytes"]
            or not 1 <= manifest["bytes"] <= 45_000_000 or manifest["width"] != 1080
            or checksum(plan_file) != manifest["plan_sha256"] or checksum(path) != manifest["sha256"]
            or not result["quality"]["ok"]):
        raise ValueError("integrity")
    plan = json.loads(plan_file.read_bytes())
    generated = plan.get("mechanic") == "generated_video"
    if generated:
        from server_video_edit import validate_video_plan
        if ticket["auto"]:
            raise ValueError("manual_approval_required")
        validate_video_plan(plan, result)
    else:
        validate_plan(plan)
    if (plan["facts"] != result["facts"] or plan["title"] != result["title"]
            or (not generated and plan["caption"] not in result["description"]) or plan["frames"] != manifest["frames"]
            or ticket["auto"] and plan["facts"]["kind"] != "simulation"):
        raise ValueError("facts")
    checks, _ = inspect(path, plan["frames"], 1080, plan["audio"] != "silent", 45_000_000)
    if not all(checks.values()):
        raise ValueError("decode")
    return path.read_bytes()


def authorized(_digest):
    # The dispatcher rechecks the owner grant before each network request.
    sys.stdout.buffer.write(b"?")
    sys.stdout.flush()
    return sys.stdin.buffer.read(1) == b"+"


def upload(ticket, token):
    result = ticket["data"]
    scope = sha256(canonical([ticket["revision"], ticket["destination"], ticket["id"]])).hexdigest()
    package = Package("youtube", result["title"], result["description"], "public", result["manifest"]["sha256"],
                      1, scope, sha256(canonical(result)).hexdigest(), ticket["destination"], 0,
                      result["manifest"]["duration"], True, False)
    media = verify(ticket)
    # This is the dispatcher's short lease, never an assertion about actual OAuth expiry.
    grant = Grant("youtube", package.account, scope, frozenset(SCOPES["youtube"]), int(time.time())+600, token)
    publisher = Publisher(package, grant, authorized, authorized)
    receipt = publisher.publish(media)
    # Upload completion and public processing are independent. Repeat only the
    # safe lookup, retaining the remote ID even when a later check fails.
    for delay in (4, 12, 25):
        if receipt.state != "unknown" or receipt.reason != "check_processing" or not receipt.external_id:
            break
        time.sleep(delay)
        try:
            receipt = publisher.reconcile()
        except (Failure, ValueError, TypeError, KeyError, IndexError):
            break
    return dict(state=receipt.state, reason=receipt.reason, external_id=receipt.external_id,
                digest=receipt.package)


if __name__ == "__main__":
    try:
        job = json.loads(sys.stdin.buffer.readline(65537))
        secret = sys.stdin.buffer.readline(8193).decode("ascii").rstrip("\n")
        receipt = upload(job, secret)
        print(json.dumps(receipt), flush=True)
    except Exception:
        sys.exit(1)
