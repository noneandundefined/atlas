"""Only run on the isolated API stack with the HTTP receiver fixture."""
import base64
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
import time
from uuid import uuid4


def until(read, predicate, timeout=50):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = read()
        if predicate(value):
            return value
        time.sleep(0.35)
    raise AssertionError("content worker deadline")


def check_feed_pages(call, sql):
    tag = "pagination" + uuid4().hex
    # Equal timestamps, a withdrawn item and a low-impact headline.
    sql(f"""INSERT INTO news(title,summary,url,category,published_at,important,demo,withdrawn,publisher)
        SELECT 'Событие '||i,'Тест ленты {tag}','https://fixture.invalid/{tag}/'||i,
               CASE WHEN i=1 THEN 'rates' ELSE 'markets' END,
               now()-interval '3 days', i<>4,true,i=3,'example.org' FROM generate_series(1,13) i""")
    first = call("GET", "/news", dict(q=tag))
    assert len(first["items"]) == 8 and first["next_before"] == first["items"][-1]["id"]
    assert [a["title"] for a in first["items"]] == [f"Событие {i}" for i in range(13,5,-1)]
    cursor = first["next_before"]
    sql(f"""INSERT INTO news(title,summary,url,category,published_at,important,demo)
        VALUES('Позднее поступление','{tag}','https://fixture.invalid/{tag}/14','markets',
               now()-interval '2 days',true,true)""")
    rest = call("GET", "/news", dict(q=tag, before=cursor, limit=3))
    assert [a["title"] for a in rest["items"]] == ["Событие 5","Событие 2","Событие 1"]
    assert rest["next_before"] is None
    rates = call("GET", "/news", dict(category="rates", q="Тест ленты "+tag))
    assert [a["title"] for a in rates["items"]] == ["Событие 1"]
    assert call("GET", "/news", dict(q="%"+tag))["items"] == []
    for bad in ({"limit": 0}, {"limit": 31}, {"limit": "1.5"}, {"before": "0"},
                {"before": "999999999"}, {"category": "invalid"}, {"q": "я"*121}):
        call("GET", "/news", bad, 400)
    sql(f"DELETE FROM news WHERE url LIKE 'https://fixture.invalid/{tag}/%'")
    print("Filtered keyset pages, equal timestamps, new arrivals, search and invalid cursors OK", flush=True)


def run(call, sql):
    def post(path, **data):
        return call("POST", "/posts/" + path, data)

    def draft(**data):
        return post("create", key=uuid4().hex, **data)

    def ref(item):
        return {"id": item["id"], "version": item["version"]}

    def preview(item):
        return call("GET", "/posts/preview?id=" + str(item["id"]))

    def status(item, state):
        return until(lambda: preview(item), lambda row: row["status"] == state)

    news = until(lambda: call("GET", "/news"), lambda row: row["items"])
    assert news["demo"] and news["updated_at"]
    article = call("GET", "/news/item?id=" + str(news["items"][0]["id"]))
    assert article["demo"] and article["important"] and article["category"] == "rates"
    assert call("GET", "/news")["cached"]
    check_feed_pages(call, sql)
    call("POST", "/news/refresh", {})
    call("POST", "/ai/assign", {"task": "news", "model": "qwen3.8-flash"})
    suggestion = post("generate", mode="news", source_id=article["id"])
    assert sql("SELECT model FROM ai_usage WHERE task='news' ORDER BY id DESC LIMIT 1") == "qwen3.8-flash"
    assert suggestion["text"] and suggestion["links"] == [article["url"]]
    assert suggestion["source_id"] == article["id"]
    assert {e["type"] for e in suggestion["entities"]} == {"bold", "italic", "underline", "blockquote"}
    assert "<b>" not in suggestion["text"] and "ATLAS_INPUT" not in suggestion["text"]
    invalid = call("POST", "/posts/generate", dict(mode="news", source_id=article["id"],
                                                  idea="fixture:invalid-format"), status=502)
    assert invalid["error"] == "post_format_unavailable"
    brief = sql("""INSERT INTO news(title,summary,url,category,published_at,important,demo)
                   VALUES('Headline without a story','Headline without a story','https://fixture.invalid/headline',
                   'markets',now(),true,true) RETURNING id""")
    short = call("POST", "/posts/generate", dict(mode="news", source_id=int(brief)), status=502)
    assert short["error"] == "post_incomplete"
    sql(f"DELETE FROM news WHERE id={int(brief)}")
    for entities in ([dict(type="bold", offset=1, length=1)],  # An emoji spans two UTF-16 units.
                     [dict(type="text_link", offset=0, length=2, url="https://invalid.invalid")],
                     [dict(type="italic", offset=2, length=10000)], None):
        invalid = call("POST", "/posts/create", dict(key=uuid4().hex, text="📌 Пример", entities=entities), status=400)
        assert invalid["error"] == "invalid_entities"

    rich = {key: suggestion[key] for key in ("text", "entities", "links", "source", "source_id")}
    editions = []
    for attachment in (False, True):
        sample = draft(**rich, channels=["telegram"] if attachment else ["telegram", "threads"])
        if attachment:
            sample = post("file", **ref(sample))
        else:
            assert "<b>" not in sample["threads"] and sample["threads"].endswith(article["url"])
        assert sample["entities"] == rich["entities"]
        sample = post("review", **ref(sample))
        assert preview(sample)["entities"] == rich["entities"] and not sample["auto_publish"]
        assert sample["telegram"] == rich["text"] + "\n\nЧитать источник"
        assert sample["link_titles"] == ["Читать источник"] and sample["links"] == [article["url"]]
        post("approve", **ref(sample))
        editions.append(sample)
    for sample in editions:
        assert all(d["status"] == "published" for d in status(sample, "published")["deliveries"])

    urls = ["https://example.org/report?first=1&last=2", "https://example.org/market"]
    labels = ["📊 Полный отчёт", "Показатели рынка"]
    linked_text = "📌 Подборка материалов"
    for bad in (None, {}, [None, "Новость"], ["Текст"], ["", "Другой"], ["abc\nxyz", "Другой"],
                ["я"*81, "Другой"], ["https://example.org", "Другой"]):
        error = call("POST", "/posts/create", dict(key=uuid4().hex, text=linked_text, links=urls,
                     link_titles=bad), status=409)
        assert error["error"] == "invalid_link_titles"
    named = draft(text=linked_text, links=urls, channels=["telegram", "threads"])
    assert named["telegram"] == linked_text + "\n\nИсточник 1\nИсточник 2"
    post("review", **ref(named))
    changed = post("edit", **ref(named), link_titles=labels)
    assert changed["version"] == named["version"] + 1 and changed["status"] == "draft"
    assert changed["telegram"] == linked_text + "\n\n" + "\n".join(labels)
    assert changed["threads"] == linked_text + "\n\n" + "\n".join(urls)
    assert preview(changed)["link_titles"] == labels
    call("POST", "/posts/approve", ref(named), status=409)
    call("POST", "/posts/edit", dict(ref(changed), link_titles=[]), status=409)
    post("review", **ref(changed))
    post("approve", **ref(changed))
    assert status(changed, "published")["link_titles"] == labels

    long_url = "https://example.org/" + "q"*550
    compact = draft(text="я"*4060, links=[long_url])
    assert post("review", **ref(compact))["telegram"].endswith("Читать источник")
    post("cancel", **ref(compact))

    initial = dict(key=uuid4().hex, text="Текст", entities=[dict(type="bold", offset=0, length=5)])
    example = post("create", **initial)
    unstyled = post("edit", **ref(example), text="Обновление")
    assert unstyled["entities"] == [] and post("create", **initial)["entities"] == []
    call("POST", "/posts/edit", dict(ref(unstyled), entities=initial["entities"]), status=400)
    styled = post("edit", **ref(unstyled), text=unstyled["text"], entities=initial["entities"])
    assert post("edit", **ref(styled), links=[])["entities"] == initial["entities"]
    call("POST", "/posts/edit", dict(ref(unstyled), text="Текст", entities=[]), status=409)
    assert preview(styled)["entities"] == initial["entities"]
    print("Telegram entities, plain Threads, UTF-16 validation and document captions OK", flush=True)
    assert sql("select count(*) from news where url like 'https://fixture.invalid/rates/%'") == "1"
    call("POST", "/posts/create", {"key": "bad"}, status=400)
    call("POST", "/posts/create", {"key": uuid4().hex, "source": "news", "source_id": 98888888}, status=409)
    call("POST", "/posts/create", {"key": uuid4().hex, "links": ["http://localhost/"]}, status=409)
    call("POST", "/posts/create", {"key": uuid4().hex, "channels": ["telegram", "telegram"]}, status=409)

    req = dict(key=uuid4().hex, text="Моя версия", links=["https://fixture.invalid/source"],
               channels=["telegram", "threads"])
    with ThreadPoolExecutor(4) as worker:
        copies = list(worker.map(lambda _: post("create", **req), range(4)))
    assert len({copy["id"] for copy in copies}) == 1
    item = copies[0]
    assert item["status"] == "draft" and post("create", **req)["id"] == item["id"]
    call("POST", "/posts/create", {**req, "text": "изменение"}, status=409)
    call("POST", "/posts/image", ref(item), status=409)
    call("POST", "/posts/review", dict(ref(item), auto_publish=True), status=409)
    assert preview(item)["version"] == 1

    with_file = post("file", **ref(item))
    attachment = call("GET", f"/posts/download?id={item['id']}")
    assert base64.b64decode(attachment["base64"], validate=True).decode().endswith(req["links"][0] + "\n")
    call("POST", "/posts/review", ref(with_file), status=409)
    edited = post("remove", **ref(with_file))
    call("GET", f"/posts/download?id={item['id']}", status=404)
    post("review", **ref(edited))
    call("POST", "/posts/schedule", dict(ref(edited), due_at="2000-01-01T00:00:00Z"), status=409)
    tomorrow = (datetime.now(timezone.utc) + timedelta(days=1)).strftime("%Y-%m-%dT%H:%M:%SZ")
    post("schedule", **ref(edited), due_at=tomorrow)
    current = post("edit", **ref(edited), text="Новая версия " * 85)
    assert current["status"] == "draft" and current["links"] == req["links"] and not current["due_at"]
    assert current["threads"].endswith(req["links"][0]) and len(current["threads"].encode()) <= 500
    call("POST", "/posts/approve", ref(edited), status=409)
    post("review", **ref(current))
    post("approve", **ref(current))
    call("POST", "/posts/approve", ref(current), status=409)
    published = status(current, "published")
    assert len(published["deliveries"]) == 2
    assert {row["channel"]: row["attempts"] for row in published["deliveries"]} == {"telegram": 1, "threads": 2}
    assert all(row["status"] == "published" and row["remote_id"] for row in published["deliveries"])

    custom = post("file", **ref(draft(text="Пример вложения")), format="brief")
    assert custom["file_name"] == "atlas-investing-brief.txt" and custom["text"] == "Пример вложения"
    closed = []
    for case, state in ((custom, "published"), (draft(text="fixture:timeout-after-send"), "unknown"),
                        (draft(text="fixture:forbidden"), "failed")):
        post("review", **ref(case))
        post("approve", **ref(case))
        closed.append((case, state))
    for case, state in closed:
        assert status(case, state)["deliveries"][0]["attempts"] == 1
        call("POST", "/posts/approve", ref(case), status=409)

    interrupted = draft(text="Между отправкой и получением ответа")
    sql(f"""BEGIN;
        UPDATE posts SET status='sending' WHERE id={interrupted['id']};
        INSERT INTO post_deliveries(post_id,channel,version,status,attempts,next_at)
        VALUES({interrupted['id']},'telegram',1,'sending',1,now()-interval '1 minute');
        COMMIT;""")
    assert status(interrupted, "unknown")["error"] == "interrupted"

    linked = dict(source="news", source_id=article["id"])
    manual = draft(**linked)
    annotated = draft(**linked, link_titles=["Разбор события"])
    blocked = call("POST", "/posts/review", dict(ref(annotated), auto_publish=True), status=409)
    assert blocked["error"] == "manual_review_required"
    assert manual["links"] == [article["url"]] and manual["snapshot"]["summary"] == article["summary"]
    styled = draft(**linked, text=manual["text"], entities=[dict(type="bold", offset=0, length=4)])
    blocked = call("POST", "/posts/review", dict(ref(styled), auto_publish=True), status=409)
    assert blocked["error"] == "manual_review_required"
    manual = post("edit", **ref(manual), text="Непроверенный тезис")
    call("POST", "/posts/review", dict(ref(manual), auto_publish=True), status=409)
    waiting = post("review", **ref(draft(**linked)), auto_publish=True)
    assert datetime.fromisoformat(waiting["due_at"]) - datetime.fromisoformat(waiting["ready_at"]) == timedelta(hours=48)
    post("cancel", **ref(waiting))
    assert preview(waiting)["status"] == "cancelled"

    automatic = post("review", **ref(draft(**linked)), auto_publish=True)
    assert not preview(automatic)["deliveries"]
    sql(f"UPDATE posts SET ready_at=now()-interval '48 hours',due_at=now() WHERE id={automatic['id']}")
    assert status(automatic, "published")["checked_at"]
    assert not preview(waiting)["deliveries"]

    for task in ("post", "studio"):
        call("POST", "/ai/assign", {"task": task, "model": "deepseek-v4-pro"})

    def create_rule(output="post", **fields):
        body = dict(key=uuid4().hex, category="regulation", output=output, enabled=True)
        body.update(fields)
        return call("POST", "/automations/create", body)

    prompted = dict(key=uuid4().hex, category="regulation", output="post", enabled=True,
                    prompt="Объясни регламент.\nНачни с вопроса.")
    for invalid in (None, 42, [], {}, "я"*2001):
        error = call("POST", "/automations/create", dict(prompted, prompt=invalid), status=400)
        assert error["error"] == "invalid_rule_prompt"
    assert len(create_rule(enabled=False, prompt="я"*2000)["prompt"]) == 2000
    error = call("POST", "/automations/create", dict(prompted, auto_publish=True), status=409)
    assert error["error"] == "manual_review_required"
    custom_post = call("POST", "/automations/create", prompted)
    assert call("POST", "/automations/create", prompted) == custom_post
    error = call("POST", "/automations/create", dict(prompted, prompt="Другой вопрос"), status=409)
    assert error["error"] == "key_conflict"
    video_rule = create_rule("video", prompt="Покажи этапы проверки.")
    outage = create_rule(prompt="dependency-failure")
    rule = create_rule()
    assert rule["prompt"] == ""
    analyses = int(sql("SELECT count(*) FROM ai_usage WHERE task='news'"))
    unique = uuid4().hex
    ingest = f"""SELECT content_ingest(jsonb_build_array(jsonb_build_object(
        'title','Демо. Регулирование {unique}', 'fact','Текст сообщения по проверке автоматизации.',
        'url','https://fixture.invalid/{unique}', 'published',now())),true)"""
    assert sql(ingest) == "1"
    assert sql(f"""SELECT content_ingest(jsonb_agg(jsonb_build_object('title',title,'fact',summary,
                   'url',url,'published',published_at)),true) FROM news WHERE url='https://fixture.invalid/{unique}'""") == "0"
    assert sql(f"SELECT count(*) FROM automation_runs WHERE rule={rule['id']}") == "1"
    def completed(target):
        def find():
            return next((r for r in call("GET", "/automations")["runs"] if r["rule"] == target["id"]), None)
        return until(find, lambda r: r and r["attempts"] > 0 and r["status"] != "running")

    run_row = completed(rule)
    assert run_row["status"] == "review" and run_row["analysis"] and run_row["output_id"]
    standard = preview({"id": run_row["output_id"]})
    assert "Комментарий редактору" in run_row["analysis"] and "Комментарий редактору" not in standard["text"]
    assert {e["type"] for e in standard["entities"]} == {"bold", "italic", "underline", "blockquote"}
    named = completed(custom_post)
    assert named["status"] == "review" and not named["analysis"]
    result = preview({"id": named["output_id"]})
    assert result["text"] == "Демо. Что изменит регламент?\n\nСверяем сообщение с первоисточником."
    assert [e["type"] for e in result["entities"]] == ["bold", "italic"]
    assert result["text"] != result["snapshot"]["text"] and result["source_id"] == run_row["article"]
    assert result["links"] == [f"https://fixture.invalid/{unique}"]
    assert result["status"] == "review" and not result["auto_publish"] and not result["due_at"]
    failed = completed(outage)
    assert failed["error"] == "generation_unavailable" and not failed["output_id"] and failed["status"] == "queued"
    video = completed(video_rule)
    assert video["status"] in ("rendering", "review") and video["output_id"]
    assert int(sql("SELECT count(*) FROM ai_usage WHERE task='news'")) == analyses + 1
    saved = {r["id"]: r for r in call("GET", "/automations")["rules"]}
    assert saved[custom_post["id"]]["prompt"] == prompted["prompt"]
    for current in (rule, custom_post, video_rule, outage):
        paused = call("POST", "/automations/toggle", {"id": current["id"], "enabled": False})
        assert not paused["enabled"] and paused["prompt"] == current["prompt"]

    job = video["output_id"]
    rendered = until(lambda: call("GET", f"/studio/item?id={job}"),
                     lambda item: item["state"] not in ("queued", "rendering"), timeout=150)
    assert rendered["state"] == "review" and not rendered["auto_release"], rendered.get("issue")
    assert rendered["spec"]["prompt"] == video_rule["prompt"]
    assert rendered["result"]["title"] == "Как проверить новость"
    assert rendered["result"]["source"] == result["links"][0]
    assert video_rule["prompt"] not in rendered["result"]["description"]
    assert call("GET", f"/studio/file?id={job}&format=mp4")[4:8] == b"ftyp"
    assert completed(video_rule)["status"] == "review"

    corrected = post("review", **ref(draft(source="news", source_id=run_row["article"])), auto_publish=True)
    sql(f"""BEGIN;
        UPDATE news SET withdrawn=true WHERE id={run_row['article']};
        UPDATE posts SET ready_at=now()-interval '48 hours',due_at=now() WHERE id={corrected['id']};
        COMMIT;""")
    blocked = status(corrected, "draft")
    assert blocked["error"] == "revalidation_failed" and not blocked["deliveries"]

    # A course preview may never inherit the 48-hour workflow.
    course_id = sql("SELECT id FROM courses WHERE status='ready' ORDER BY id LIMIT 1")
    assert course_id, "Run the course tests before the publishing tests"
    course = draft(source="course", source_id=int(course_id))
    course = post("file", **ref(course), format="pdf")
    file = call("GET", f"/posts/download?id={course['id']}")
    assert base64.b64decode(file["base64"], validate=True).startswith(b"%PDF")
    call("POST", "/posts/review", dict(ref(course), auto_publish=True), status=409)
    post("review", **ref(course))
    call("POST", "/posts/schedule", dict(ref(course), due_at=tomorrow), status=409)
    sql(f"UPDATE posts SET ready_at=now()-interval '49 hours' WHERE id={course['id']}")
    assert not preview(course)["due_at"] and not preview(course)["deliveries"]
    post("approve", **ref(course))
    assert status(course, "published")["deliveries"][0]["channel"] == "telegram"

    scheduled = post("review", **ref(draft(text="Before moving", channels=["telegram"])))
    post("schedule", **ref(scheduled), due_at=tomorrow)
    original = call("GET", "/settings")
    target = "https://t.me/atlas_preview/8"
    checked = call("POST", "/settings/channel/check", {"channel": target})
    assert checked["channel_id"] == "-1000000000888" and call("GET", "/settings") == original
    moved = call("POST", "/settings/update", {"channel_id": checked["channel_id"], "channel": target,
                                             "previous_channel_id": original["channel_id"]})
    assert not moved["automatic"] and moved["publishing"]
    after = preview(scheduled)
    assert after["status"] == "draft" and not after["due_at"] and not after["channel_id"]
    assert after["version"] > scheduled["version"] and not after["deliveries"]
    call("POST", "/posts/approve", ref(scheduled), status=409)
    call("POST", "/settings/update", {"channel_id": original["channel_id"]})
    print("Moving to a new channel invalidates the old review and schedule OK", flush=True)
