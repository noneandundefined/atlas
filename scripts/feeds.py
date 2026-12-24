"""Parse public feed data in the same no-network sandbox as documents."""
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
import json
import re
from urllib.parse import urlsplit, urlunsplit

from defusedxml.ElementTree import fromstring


def clean(text, maximum):
    if not isinstance(text, str) or not text.strip() or len(text) > maximum or re.search(
            r"[<>\x00-\x08\x0b-\x1f\u202a-\u202e\u2066-\u2069]|https?://|@\w|t\.me/", text, re.I):
        raise ValueError()
    return " ".join(text.split())


def original(value):
    link = urlsplit(value)
    if (link.scheme != "https" or not re.fullmatch(r"(?:[a-zA-Z0-9-]+\.)+[a-zA-Z]{2,63}", link.netloc)
            or not re.fullmatch(r"[/a-zA-Z0-9._~-]{1,250}", link.path)
            or len(value) > 320 or ".." in link.path or link.query):
        raise ValueError()
    return urlunsplit(("https", link.netloc.lower(), link.path.rstrip("/") or "/", "", ""))


def items(feed):
    kind = feed["kind"]
    if kind == "rss":
        root = fromstring(feed["data"], forbid_dtd=True)
        for node in root.findall("./channel/item")[:40]:
            yield dict(title=node.findtext("title"), url=node.findtext("link"), fact=node.findtext("description"),
                       event=node.findtext("guid"), date=node.findtext("pubDate"))
    else:
        page = json.loads(feed["data"])
        for row in page["results" if kind == "search" else "items"][:40]:
            if isinstance(row, dict):
                yield dict(title=row.get("title"), url=row.get("url"), event=row.get("id"),
                           fact=row.get("content_text"), date=row.get("date_published"))


def record(feed, row):
    when = parsedate_to_datetime(row["date"]) if feed["kind"] == "rss" else datetime.fromisoformat(row["date"])
    if when.tzinfo is None:
        raise ValueError()
    url = original(row["url"])
    event = row["event"] or url
    if not isinstance(event, str) or len(event) > 320 or not event.isprintable():
        raise ValueError()
    title, fact = clean(row["title"], 88), clean(row["fact"], 440)
    return dict(feed=feed["id"], title=title, fact=fact, url=url, event=event,
                published=when.astimezone(timezone.utc).isoformat())


def parse(feeds):
    results, failed = [], []
    for feed in feeds:
        count = len(results)
        try:
            for row in items(feed):
                try:
                    results.append(record(feed, row))
                except (TypeError, ValueError, OverflowError, AttributeError):
                    continue
        except Exception:
            # One malformed document must not discard the other feeds.
            del results[count:]
        if count == len(results):
            failed.append(feed["id"])
    return {"text": "Источники проверены.", "collection": {"items": results, "failed": failed}}
