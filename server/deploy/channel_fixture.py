"""Isolated test channel and synthetic, date-addressable news."""
from datetime import datetime, timezone
from email.parser import BytesParser
from email.policy import default
from email.utils import format_datetime
from hashlib import sha256
import json
import os
import threading
from urllib.parse import urlsplit, parse_qs

lock = threading.Lock()
messages = []
flags = dict(admin=True, lost=False, offline=False, conflict=False, changed=False,
             reject_message=False, uncertain_message=False)
PRIVATE_FAILURE_DESCRIPTION = "private-fixture-description"
subjects = ["Планирование", "Аналитика", "Методика", "Технологии", "Результаты", "Обучение", "Итоги"]
actions = ["составил календарь", "открыл каталог", "обновил правила", "выпустил инструмент",
           "опубликовал обзор", "провёл занятие", "подвёл итоги"]


def source(server):
    path = urlsplit(server.path)
    day = parse_qs(path.query)["day"][0]
    when = datetime.fromisoformat(day).replace(tzinfo=timezone.utc)
    if flags["offline"] or path.path.endswith("/broken"):
        return server.reply({}, 503)
    n = when.weekday()
    topic = subjects[n]
    fact = f"Учебный проект {actions[n]}. В выборке {n+11} записей."
    if flags["changed"] or (flags["conflict"] and path.path.endswith("rss")):
        fact = fact.replace(str(n+11), "999")
    url = "https://news.example.org/event/"+day
    if path.path.endswith("/rss"):
        raw = (f"<rss version='2.0'><channel><item><title>{topic}</title><guid>{day}</guid>"
               f"<description>{fact}</description><pubDate>{format_datetime(when)}</pubDate>"
               f"<link>{url}</link></item></channel></rss>").encode()
        server.send_response(200)
        server.send_header("Content-Type", "application/rss+xml")
        server.send_header("Content-Length", str(len(raw)))
        server.end_headers()
        server.wfile.write(raw)
        return
    row = dict(id=day, title=topic, content_text=fact, url=url, date_published=when.isoformat())
    if path.path.endswith("/search"):
        if not parse_qs(path.query).get("q"):
            return server.reply({}, 400)
        return server.reply({"results": [row]})
    if path.path.endswith("/extra"):
        row.update(id="extra-"+day, title="Проверка данных", url=url+"-extra",
                   content_text="Открыта дополнительная лаборатория контроля качества.")
    if path.path.endswith("/similar"):
        row.update(id="similar-"+day, url=url+"-similar", title="Другой заголовок",
                   content_text=f"В выборке {n+11} записей. Учебный проект {actions[n]}.")
    return server.reply({"items": [row]})


def poll(server, body):
    assert server.headers.get_content_type() == "application/json"
    assert type(body["chat_id"]) is int and body["chat_id"] < 0
    fields = {"chat_id", "question", "options", "type", "is_anonymous"}
    assert body["is_anonymous"] is True and body["type"] in ("quiz", "regular")
    assert 1 <= len(body["question"]) <= 300 and 2 <= len(body["options"]) <= 12
    assert all(set(o) == {"text"} and 1 <= len(o["text"]) <= 100 for o in body["options"])
    assert len({o["text"] for o in body["options"]}) == len(body["options"])
    if body["type"] == "quiz":
        fields.update(("correct_option_ids", "explanation"))
        index, = body["correct_option_ids"]
        assert type(index) is int and 0 <= index < len(body["options"])
        assert 1 <= len(body["explanation"]) <= 200 and body["explanation"].count("\n") <= 2
    assert set(body) == fields
    if not flags["admin"] or flags["reject_message"]:
        flags["reject_message"] = False
        return server.reply({"ok": False, "error_code": 400, "description": PRIVATE_FAILURE_DESCRIPTION}, 400)

    number = 100+len(messages)
    options = [dict(o, voter_count=0, persistent_id=str(i)) for i, o in enumerate(body["options"])]
    result = dict(body, id=f"opaque-{number}", options=options, total_voter_count=0, is_closed=False,
                  allows_multiple_answers=False)
    message = dict(chat={"id": result.pop("chat_id")}, message_id=number, poll=result)
    messages.append(message)
    if flags["lost"]:
        flags["lost"] = False
        return server.reply({}, 504)
    return server.reply({"ok": True, "result": message})


def handle(server, body):
    with lock:
        if server.path == "/channel/control" and os.getenv("ATLAS_TEST_UPLOADS") == "1":
            for key, value in body.items():
                if key in flags and isinstance(value, bool):
                    flags[key] = value
            return server.reply({"messages": messages})
        if server.path == "/channel/getChatMemberCount":
            assert body["chat_id"] < 0
            return server.reply({"ok": True, "result": 321})
        if server.path == "/channel/getChatMember":
            return server.reply({"ok": True, "result": {"status": "administrator", "user": {"id": body["user_id"]},
                                                         "can_post_messages": flags["admin"]}})
        if server.path == "/channel/sendPoll":
            return poll(server, body)
        if server.path == "/channel/sendMessage":
            assert server.headers.get_content_type() == "application/json"
            assert type(body["chat_id"]) is int and body["chat_id"] < 0
            preview = body["link_preview_options"]
            assert set(preview) == {"is_disabled"} and preview["is_disabled"] is True
            assert set(body) <= {"chat_id", "text", "entities", "link_preview_options"}
            if not flags["admin"] or not 1 <= len(body["text"]) <= 4096:
                return server.reply({"ok": False}, 400)
            for flag, code in (("reject_message", 400), ("uncertain_message", 403)):
                if flags[flag]:
                    flags[flag] = False
                    return server.reply({"ok": False, "error_code": code, "description": PRIVATE_FAILURE_DESCRIPTION}, 400)
            message = dict(chat={"id": body["chat_id"]}, message_id=100+len(messages),
                           text=body["text"], entities=body.get("entities", []))
            messages.append(message)
            if flags["lost"]:
                flags["lost"] = False
                return server.reply({}, 504)
            return server.reply({"ok": True, "result": message})
        if server.path == "/channel/verify":
            if "question" in body:
                # The worker compares the immutable question and all options with this receipt.
                body = dict(chat={"id": body["chat_id"]}, message_id=body["message_id"])
            match = next((m for m in messages if all(m.get(k) == v for k, v in body.items())), None)
            return server.reply({"ok": bool(match), "result": match})
        return server.reply({}, 404)


def photo(server, data):
    header = "Content-Type: "+server.headers["Content-Type"]+"\r\n\r\n"
    parsed = BytesParser(policy=default).parsebytes(header.encode()+data)
    fields = {p.get_param("name", header="content-disposition"): p.get_payload(decode=True) for p in parsed.iter_parts()}
    if set(fields)-{"caption_entities"} != {"caption", "chat_id", "photo"} or not fields["photo"].startswith(b"\x89PNG"):
        return server.reply({}, 400)
    with lock:
        if not flags["admin"]:
            return server.reply({"ok": False}, 403)
        channel = int(fields["chat_id"])
        caption = fields["caption"].decode()
        if channel >= 0 or len(caption) > 1024:
            return server.reply({}, 400)
        message = dict(chat={"id": channel}, message_id=100+len(messages),
                       caption=caption, caption_hash=sha256(caption.encode()).hexdigest(), media=sha256(fields["photo"]).hexdigest())
        if "caption_entities" in fields:
            message["caption_entities"] = json.loads(fields["caption_entities"])
        messages.append(message)
        if flags["lost"]:
            flags["lost"] = False
            return server.reply({}, 504)
        server.reply({"ok": True, "result": message})
