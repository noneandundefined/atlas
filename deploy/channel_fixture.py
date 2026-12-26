"""Isolated test channel and synthetic, date-addressable news."""
from datetime import datetime, timezone
from email.parser import BytesParser
from email.policy import default
from email.utils import format_datetime
from hashlib import sha256
import os
import threading
from urllib.parse import urlsplit, parse_qs

lock = threading.Lock()
messages = []
flags = dict(admin=True, lost=False, offline=False, conflict=False, changed=False)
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
        if server.path == "/channel/verify":
            match = next((m for m in messages if all(m.get(k) == v for k, v in body.items())), None)
            return server.reply({"ok": bool(match), "result": match})
        return server.reply({}, 404)


def photo(server, data):
    header = "Content-Type: "+server.headers["Content-Type"]+"\r\n\r\n"
    parsed = BytesParser(policy=default).parsebytes(header.encode()+data)
    fields = {p.get_param("name", header="content-disposition"): p.get_payload(decode=True) for p in parsed.iter_parts()}
    if set(fields) != {"caption", "chat_id", "photo"} or not fields["photo"].startswith(b"\x89PNG"):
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
        messages.append(message)
        if flags["lost"]:
            flags["lost"] = False
            return server.reply({}, 504)
        server.reply({"ok": True, "result": message})
