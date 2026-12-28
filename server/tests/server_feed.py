"""Replay public formats without network, credentials or real user content."""
from datetime import datetime, timezone
from email.utils import format_datetime
from html import escape
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path.cwd()/"deploy"))
from server_content_feed import collect
from news_discovery import ALGOLIA, SMART_FEED, candidate, classify, discussion_url, reaction

NOW = 1798500000
DATE = format_datetime(datetime.fromtimestamp(NOW-1800, timezone.utc))
SUBJECT = "ЦБ повысил ключевую ставку на 2 процентных пункта"
URL = "https://example.org/markets/rate"


def rss(link, title, source=""):
    return (f"<rss><channel><item><title>{escape(title)}</title><link>{escape(link)}</link>"
            f"<description>{escape(title)}</description><pubDate>{DATE}</pubDate>"
            f"{source}</item></channel></rss>").encode()


def source(url, timeout):
    assert 0 < timeout <= 5
    if url.startswith("https://news.google.com/"):
        return rss("https://news.google.com/rss/articles/item", SUBJECT+" - СМИ",
                   '<source url="https://another.org/">СМИ</source>')
    if url.startswith("https://www.bing.com/"):
        return rss("http://www.bing.com/news/apiclick.aspx?url="+URL, SUBJECT)
    if url == SMART_FEED:
        return rss("https://smart-lab.ru/blog/7755.php", SUBJECT)
    if url == "https://smart-lab.ru/blog/news/7755.php":
        return b'<div id="comment_content_id_45"><div class="text">Check the updated rate in the full report.</div></div>'
    if url.startswith(ALGOLIA+"search_by_date?"):
        return json.dumps({"hits":[dict(title=SUBJECT, objectID="42", url=URL, created_at_i=NOW-1,
                                         num_comments=6, points=30)]}).encode()
    if url == ALGOLIA+"items/42":
        return json.dumps(dict(id=42, type="story", url=URL, points=32, children=[
            dict(type="comment",text="<p>The report deserves careful reading.</p>"),
            dict(type="comment",text="A comment that was removed", deleted=True),
            dict(type="comment",text="Email feedback to test@example.com")])).encode()
    if url.startswith(("https://www.cbr.ru/", "https://www.ecb.europa.eu/", "https://www.federalreserve.gov/")):
        return b"not xml"
    raise AssertionError("Unexpected destination")


if __name__ == "__main__":
    assert collect(NOW, lambda *_: None) is None
    assert collect(NOW, lambda *_: b"<rss><channel /></rss>") == []
    assert not classify("Новый прогноз ставок на неделю")
    assert not classify("Buy now, oil prices could fall by 20%")
    assert not classify("Что будет с ценой акций?")
    assert not candidate(URL, SUBJECT, SUBJECT, NOW-3*86400, NOW)
    assert not candidate("https://127.0.0.1/feed", SUBJECT, SUBJECT, NOW, NOW)
    assert not discussion_url({"url": "https://smart-lab.ru.evil.org/blog/7755.php"})
    assert not reaction(dict(story="42",url=URL), b'{"type":"story","id":43}')
    rows = collect(NOW, source)
    assert len(rows) == 1
    article = rows[0]
    assert article["important"] and article["coverage"] == 3 and article["category"] == "rates"
    hn, smart = article["reactions"]
    assert hn["comments"] == 2 and hn["points"] == 32 and hn["excerpts"] == ["The report deserves careful reading."]
    assert smart["comments"] == 1 and smart["url"].endswith("7755.php#comments")
    assert "test@example.com" not in repr(rows) and "removed" not in repr(rows)
    print("Public news aggregation, deduplication, reactions, relevance and missing sources OK")
