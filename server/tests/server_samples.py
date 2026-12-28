"""Export artifacts from the same authenticated HTTP interface available to the owner."""
from hashlib import sha256
import json
from pathlib import Path
from uuid import uuid4

from server import call, login, sql
from server_media import wait_for


def store(name, data, digest):
    if sha256(data).hexdigest() != digest:
        raise AssertionError("Unexpected artifact")
    target = Path("/samples") / name
    with target.open("xb") as file:
        file.write(data)


def export():
    assert sql("SELECT demo FROM installation") == "t"
    login(True)
    call("POST", "/courses/settings", {"enabled": True})
    library = wait_for(lambda: call("GET", "/courses"), lambda page: page["items"])
    lesson_id = library["items"][0]["id"]
    lesson = call("GET", "/courses/item", {"id": lesson_id})
    for fmt in ("pdf", "docx"):
        data = call("GET", "/courses/file", {"id": lesson_id, "format": fmt})
        store("atlas-lesson." + fmt, data, lesson["metadata"]["files"][fmt])
    call("POST", "/courses/settings", {"enabled": False})

    request = dict(key=uuid4().hex, kind="atlas", seconds=12, audio="music")
    job = call("POST", "/studio/create", request, status=202)
    item = wait_for(lambda: call("GET", "/studio/item", {"id": job["id"]}),
                    lambda obj: obj["state"] not in ("queued", "rendering"))
    assert item["state"] == "review"
    result = item["result"]
    assert result["manifest"]["width"] == 1080 and result["quality"]["ok"]
    for fmt in ("mp4", "jpg", "txt"):
        data = call("GET", "/studio/file", {"id": job["id"], "format": fmt})
        store("atlas-short." + fmt, data, result["files"][fmt])
    report = dict(state=item["state"], demo=True, quality=result["quality"], files=result["files"],
                  manifest=result["manifest"], course=lesson["metadata"]["files"])
    with Path("/samples/verification.json").open("x") as output:
        json.dump(report, output, ensure_ascii=False, indent=2)
    print("Downloaded Full HD preview, cover, metadata, PDF and DOCX. Hashes match.")


if __name__ == "__main__":
    export()
