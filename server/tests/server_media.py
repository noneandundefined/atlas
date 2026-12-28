"""Requires the fresh, network-isolated server test profile with external writes disabled."""
from hashlib import sha256
from io import BytesIO
import json
import subprocess
from time import monotonic, sleep
from urllib.parse import urlencode
from zipfile import ZipFile


LEGACY_BODY = """Определение
Капитал — сумма, с которой начинается наблюдение. Разница между итоговой и начальной стоимостью показывает результат в деньгах. Доходность за период делит этот результат на начальную сумму. Её удобно применять к вложениям разного размера, если период одинаков и пополнений не было.

Как это работает
Продажа превращает оценку по текущей цене в фактическую выручку. До продажи оценка меняется вместе с рынком. Если деньги понадобятся раньше намеченной даты, итог может сильно отличаться от расчёта на эту дату.

Расчёт двух сценариев
Учебные данные. Оба расчёта начинаются с 10 000 ₽. Налогов, пополнений и иных расходов в модели нет. Рост на 5 %. Разница 10500 − 10000 = 500 ₽. Доходность (500 / 10000) × 100 = 5,00 %. Снижение на 5 %. Разница 9500 − 10000 = -500 ₽. Доходность (-500 / 10000) × 100 = -5,00 %.

Что следует из примера
При одинаковой базе противоположные изменения на пять процентов дают одинаковую по модулю разницу. Это два независимых сценария. После роста база уже другая, и последующее падение на пять процентов не вернёт исходную сумму.

Границы расчёта
Это сравнение за один и тот же срок. В действительности на итог влияют доступная цена сделки, налоги и условия обслуживания. Сценарии не указывают вероятность исхода и не обещают доход."""


def wait_for(read, accept):
    deadline = monotonic() + 150
    while monotonic() < deadline:
        value = read()
        if accept(value):
            return value
        sleep(.4)
    raise AssertionError("media job timed out")


def run(call, sql):
    def get(path, **args):
        return call("GET", path + ("?" + urlencode(args) if args else ""))

    def post(path, status=200, **args):
        return call("POST", path, args, status=status)

    def view(job):
        return get("/studio/item", id=job)

    def finished(job):
        return wait_for(lambda: view(job), lambda v: v["state"] not in ("queued", "rendering"))

    assert sql("SELECT demo FROM installation") == "t"
    for task in ("studio", "course"):
        post("/ai/assign", task=task, model="deepseek-v4-pro")
    post("/courses/settings", 400, enabled="true")
    post("/courses/settings", enabled=True)
    library = wait_for(lambda: get("/courses"), lambda v: v["items"] or (v["latest"] or {}).get("state") == "failed")
    assert library["items"] and library["items"][0]["id"] == 1
    lesson = get("/courses/item", id=1)
    assert lesson["previous_id"] is None and lesson["next_id"] is None
    assert lesson["metadata"]["chapter"] == 1 and lesson["sources"]
    assert len(lesson["metadata"]["sections"]) >= 7 and "тест" not in lesson["body"].lower()
    assert len(lesson["body"]) > 4000 and lesson["metadata"]["edition"] == 2
    assert [row["amount"] for row in lesson["metadata"]["chart"]] == ["10000", "10500", "9500"]

    for fmt in ("pdf", "docx", "png"):
        data = get("/courses/file", id=1, format=fmt)
        assert sha256(data).hexdigest() == lesson["metadata"]["files"][fmt]
        if fmt == "pdf":
            assert data.startswith(b"%PDF-")
        if fmt == "docx":
            with ZipFile(BytesIO(data)) as book:
                word = book.read("word/document.xml").decode()
                assert lesson["title"] in word and "Рисунок 1" in word and "дата обращения" in word
                assert all(row["heading"] in word for row in lesson["metadata"]["sections"])
                assert "Times New Roman" in book.read("word/styles.xml").decode()
                assert "PAGE" in book.read("word/footer1.xml").decode() and "w:titlePg" in word
                assert all(value in word for value in ('w:w="11906"', 'w:h="16838"', 'w:left="1701"', 'w:right="850"'))
                assert any(name.startswith("word/media/") for name in book.namelist())
    for day in range(1, 7):
        sql(f"SELECT media_schedule('UTC', now()+interval '{day} days')")
        sql(f"SELECT media_schedule('UTC', now()+interval '{day} days')")
        library = wait_for(lambda: get("/courses"), lambda v: len(v["items"]) == day+1
                           or (v["latest"] or {}).get("state") == "failed")
        assert len(library["items"]) == day+1, library.get("latest")
    continuation = get("/courses/item", id=7)
    assert continuation["previous_id"] == 6 and continuation["next_id"] is None
    middle = get("/courses/item", id=4)
    assert middle["previous_id"] == 3 and middle["next_id"] == 5
    assert continuation["metadata"]["course"] == 3 and not continuation["metadata"]["reviewed"]
    assert len(continuation["body"]) >= 3500
    assert all(len(get("/courses/item", id=i)["body"]) > 4000 for i in range(2, 7))
    assert sql("SELECT count(DISTINCT title) FROM courses") == "7"
    post("/courses/settings", enabled=False)
    sql("UPDATE courses SET id=9 WHERE id=7")
    try:
        assert get("/courses/item", id=6)["next_id"] == 9
        assert get("/courses/item", id=9)["previous_id"] == 6
    finally:
        sql("UPDATE courses SET id=7 WHERE id=9")
    sql("SELECT media_schedule('UTC', now()+interval '8 days')")
    assert sql("SELECT count(*) FROM media_jobs WHERE kind='course'") == "7"
    assert sql("SELECT count(*) FROM media_jobs WHERE kind='course' AND auto_release") == "0"

    # A legacy, model-written lesson can be typeset again with the daily job paused.
    post("/courses/reprint", 400, id="7")
    post("/courses/reprint", 409, id=7)
    call("GET", "/courses/file?id=7&format=pdf&edition=2", status=404)
    call("GET", "/courses/file?id=7&format=pdf&edition=3", status=400)
    usage = sql("SELECT count(*) FROM ai_usage WHERE task='course'")
    sql("UPDATE courses SET metadata=metadata-'edition' WHERE id=7")
    post("/courses/reprint", id=7)
    post("/courses/reprint", id=7)
    upgraded = wait_for(lambda: get("/courses/item", id=7), lambda v: v["reprint"] in ("failed", "ready"))
    assert upgraded["reprint"] == "ready" and upgraded["body"] == continuation["body"]
    assert upgraded["expanded"] is None
    assert sql("SELECT count(*) FROM ai_usage WHERE task='course'") == usage
    assert sql("SELECT count(*) FROM media_jobs WHERE spec ? 'reprint'") == "1"
    assert sql("SELECT count(*) FROM courses") == "7"
    for fmt in ("pdf", "docx", "png"):
        assert sha256(get("/courses/file", id=7, format=fmt)).hexdigest() == continuation["metadata"]["files"][fmt]
        assert get("/courses/file", id=7, format=fmt, edition=2)

    sections = [dict(heading=heading, text=text) for heading, text in
                (block.split("\n", 1) for block in LEGACY_BODY.split("\n\n"))]
    sql(f"UPDATE courses SET body=$archive${LEGACY_BODY}$archive$, "
        f"metadata=jsonb_set(metadata-'edition','{{sections}}',$archive${json.dumps(sections)}$archive$) WHERE id=1")
    assert get("/courses/item", id=1)["expandable"]
    sql("UPDATE courses SET body=body||' ' WHERE id=1")
    assert not get("/courses/item", id=1)["expandable"]
    sql("UPDATE courses SET body=rtrim(body) WHERE id=1")
    post("/courses/reprint", id=1)
    expanded = wait_for(lambda: get("/courses/item", id=1), lambda v: v["reprint"] in ("failed", "ready"))
    assert expanded["reprint"] == "ready" and expanded["body"] == LEGACY_BODY
    assert expanded["expanded"]["sections"] == lesson["metadata"]["sections"]
    assert expanded["expanded"]["chart"] == lesson["metadata"]["chart"]
    assert expanded["expanded"]["sources"] == lesson["sources"]
    with ZipFile(BytesIO(get("/courses/file", id=1, format="docx", edition=2))) as book:
        assert "Перевод внутри периода" in book.read("word/document.xml").decode()
    assert sql("SELECT count(*) FROM ai_usage WHERE task='course'") == usage
    assert sha256(get("/courses/file", id=1, format="pdf")).hexdigest() == lesson["metadata"]["files"]["pdf"]

    settings = dict(daily=0, youtube="UC"+"a"*22, auto_release=True)
    post("/studio/settings", 400, **dict(settings, daily=13))
    post("/studio/settings", 400, **dict(settings, youtube=""))
    post("/studio/settings", **settings)
    post("/studio/create", 400, key="invalid1", kind="course")
    post("/studio/create", 400, key="invalid2", kind="coins", seconds=31)
    pending = post("/studio/create", 202, key="cancel_01", kind="atlas")["id"]
    post("/studio/cancel", id=pending)
    assert view(pending)["state"] == "cancelled"

    spec = dict(key="atlas_preview_01", kind="atlas", audio="silent", seconds=12)
    job = post("/studio/create", 202, **spec)["id"]
    assert post("/studio/create", 202, **spec)["id"] == job
    post("/studio/create", 409, **dict(spec, seconds=17))
    review = finished(job)
    assert review["state"] == "review", review.get("issue")
    result = review["result"]
    assert result["quality"]["ok"] and result["manifest"]["frames"] == 360
    assert result["facts"]["kind"] == "simulation" and review["auto_release"]
    video = get("/studio/file", id=job, format="mp4")
    assert video[4:8] == b"ftyp" and sha256(video).hexdigest() == result["manifest"]["sha256"]
    assert b"Atlas Investing" in get("/studio/file", id=job, format="txt")
    assert get("/studio/file", id=job, format="jpg").startswith(b"\xff\xd8")
    call("GET", f"/studio/file?id={job}&format=unlisted", status=400)
    call("GET", "/courses/file?id=1&format=mp4", status=404)
    post("/studio/approve", 409, id=job, sha256="0"*64)

    sql(f"UPDATE media_jobs SET ready_at=now()-interval '47 hours' WHERE id={job} OR kind='course'")
    assert not sql("SELECT media_reserve()")
    sql(f"UPDATE media_jobs SET ready_at=now()-interval '48 hours' WHERE id={job} OR kind='course'")
    delivered = wait_for(lambda: view(job), lambda v: v["state"] == "export_only")
    assert not delivered["receipt"]
    assert sql("SELECT DISTINCT state FROM media_jobs WHERE kind='course'") == "ready"
    assert sql("SELECT count(*) FROM media_jobs WHERE state='published'") == "0"
    assert sql("SELECT count(*) FROM media_jobs WHERE request_key='user:atlas_preview_01'") == "1"
    post("/studio/settings", daily=0, youtube="", auto_release=False)

    manual = post("/studio/create", 202, key="private_01", kind="idea", idea="Почему лимон кислый?",
                  seconds=16, audio="silent")["id"]
    data = finished(manual)
    assert data["state"] == "review", data.get("issue")
    assert data["result"]["mechanic"] != result["mechanic"] and not data["auto_release"]
    proof = data["result"]["manifest"]["sha256"]
    post("/studio/approve", id=manual, sha256=proof)
    post("/studio/approve", 409, id=manual, sha256=proof)
    wait_for(lambda: view(manual), lambda v: v["state"] == "export_only")

    model = "muse-video-2.0-720p"
    film = dict(key="film_story_01", kind="idea", idea="Как скидка обошлась дороже покупки",
                style="story", audio="silent", seconds=12, video_model=model)
    post("/ai/assign", task="video", model=model)
    try:
        stale = post("/studio/create", 409, **dict(film, key="film_stale_01", video_model="veo-3.1-lite-720p"))
        assert stale["error"] == "video_model_changed"
        invalid = post("/studio/create", 400, **dict(film, key="film_invalid_01", seconds=31))
        assert invalid["error"] == "invalid_story"
        invalid = post("/studio/create", 400, **dict(film, key="film_invalid_01", seconds=15))
        assert invalid["error"] == "invalid_story"
        assert sql("SELECT count(*) FROM media_jobs WHERE request_key IN "
                   "('user:film_stale_01','user:film_invalid_01')") == "0"
        story = post("/studio/create", 202, **film)["id"]
        assert post("/studio/create", 202, **film)["id"] == story
        review = finished(story)
        assert review["state"] == "review", review.get("issue")
        assert not review["auto_release"] and not review["receipt"]
        assert review["result"]["video_model"] == model
        assert sql(f"SELECT sum(seconds) FROM studio_shots WHERE job={story} AND remote_id IS NOT NULL") == "12"
        # A recovered lease must reuse an existing provider id. When the creation
        # outcome was lost, it must stop without reserving or submitting again.
        recovery = sql(f"""BEGIN;
            UPDATE media_jobs SET state='rendering',artifact=gen_random_uuid(),
                lease_until=now()+interval '2 minutes' WHERE id={story};
            SELECT studio_begin(artifact,0,4,500000)->>'remote' =
                (SELECT remote_id FROM studio_shots WHERE job={story} AND shot=0)
                FROM media_jobs WHERE id={story};
            UPDATE studio_shots SET remote_id=NULL WHERE job={story} AND shot=0;
            SELECT studio_begin(artifact,0,4,500000)->>'error' FROM media_jobs WHERE id={story};
            DELETE FROM assignments WHERE task='video';
            SELECT studio_begin(artifact,1,4,500000)->>'error' FROM media_jobs WHERE id={story};
            ROLLBACK;""")
        assert recovery.splitlines() == ['t', 'video_unknown', 'video_model_changed']
        assert sql(f"SELECT count(*) FROM studio_shots WHERE job={story}") == "3"
        video = get("/studio/file", id=story, format="mp4")
        assert video[4:8] == b"ftyp" and sha256(video).hexdigest() == review["result"]["manifest"]["sha256"]
        probe = subprocess.run(
            ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
             "stream=width,height,duration", "-of", "json", "pipe:0"],
            input=video, capture_output=True, check=True, timeout=20,
        )
        stream = json.loads(probe.stdout)["streams"][0]
        assert stream["height"] > stream["width"] and abs(float(stream["duration"]) - 12) < .1

        for marker, reason in (("fixture-outage", "video_provider_error"),
                               ("fixture-ambiguous", "video_unknown")):
            request = dict(film, key=marker, idea=marker)
            job = post("/studio/create", 202, **request)["id"]
            rejected = finished(job)
            assert rejected["state"] == "failed" and rejected["issue"] == reason, rejected.get("issue")
            assert not rejected["receipt"] and not rejected["result"]
            assert post("/studio/create", 202, **request)["id"] == job
            assert sql(f"SELECT count(*) FROM studio_shots WHERE job={job}") == "1"
    finally:
        post("/ai/assign", task="video", model=None)
    print("media: DOCX, PDF, local and provider MP4s, video errors, review, 48 h, courses and idempotency OK")


def offline():
    """End-to-end test of the actual 1080p renderer plus a network-free upload receipt."""
    from pathlib import Path
    import sys
    from uuid import uuid4

    sys.path.insert(0, str(Path.cwd()/"scripts"))
    import server_media
    import server_media_publish as publish
    from studio.planner import compile_plan
    from studio.platforms import Publisher, YT
    from studio.runner import artifact
    from studio.scenes import draw

    history, recent = [], []
    for number in range(1, 63):
        task = dict(id=number, spec=dict(kind="atlas", seconds=12), history=history[:30],
                    recent=recent[:3], auto=True)
        plan = compile_plan(server_media.choose(task))
        assert plan["fingerprint"] not in task["history"]
        history.insert(0, plan["fingerprint"])
        recent.insert(0, plan["mechanic"])
        for frame in (0, 59, 90, 120, 199, 244, 300, 359):
            assert draw(plan, frame, 540, text=True).size == (540, 960)
    assert len(set(recent)) >= 8

    job = dict(id=9, spec=dict(kind="atlas", seconds=12, audio="music"), history=[], width=1080,
               kind="studio", artifact=str(uuid4()), auto=True)
    subprocess.run(["/usr/bin/python3", "-I", "-B", "scripts/server_media.py"],
                   input=json.dumps(job).encode(), check=True, timeout=600)
    directory = artifact(job["artifact"])
    result = json.loads((directory/"result.json").read_text())
    assert result["quality"]["ok"] and result["manifest"]["width"] == 1080
    session = YT + "/upload/youtube/v3/videos?id=demo"
    channel = "UC" + "a"*22
    video = dict(id="demo", snippet=dict(channelId=channel),
                 status=dict(privacyStatus="public", uploadStatus="processed"),
                 processingDetails=dict(processingStatus="succeeded"))

    class Fixture(Publisher):
        def __init__(self, *args):
            super().__init__(*args, transport=self.fake)

        def fake(self, method, url, headers, body):
            if method == "GET" and "channels?" in url:
                return 200, {}, json.dumps(dict(items=[dict(id=channel)])).encode()
            if method == "POST":
                return 200, dict(location=session), b"{}"
            if method == "PUT" and url == session:
                assert body[4:8] == b"ftyp"
                return 201, {}, b'{"id":"demo"}'
            if method == "GET" and "videos?" in url:
                return 200, {}, json.dumps(dict(items=[video])).encode()
            raise ValueError(url)

    publish.Publisher = Fixture
    publish.authorized = lambda _: True
    ticket = dict(job, destination=channel, revision=1, data=result)
    receipt = publish.upload(ticket, "local-fixture")
    assert receipt["state"] == "published" and receipt["external_id"] == "demo"
    (directory/"video.mp4").write_bytes(b"bad")
    try:
        publish.upload(ticket, "local-fixture")
        raise AssertionError("tamper undetected")
    except ValueError:
        pass
    print("62 plans, 496 sample frames, decoded 1080p audio/video, YouTube fixture and integrity OK")


if __name__ == "__main__":
    offline()
