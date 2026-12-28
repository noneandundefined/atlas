"""Public feed input is data, never a set of instructions or nested URLs to fetch."""
import json
import sys

sys.path.insert(0, "scripts")
from feeds import parse


def federal():
    url = "https://www.federalreserve.gov/newsevents/pressreleases/monetary20261209a.htm"
    rss = ("<rss><channel><item><title>Federal Reserve issues FOMC statement</title>"
           f"<description>Federal Reserve issues FOMC statement</description><link>{url}</link>"
           "<pubDate>Wed, 9 Dec 2026 19:00:00 GMT</pubDate></item></channel></rss>")
    source = dict(feed(7, "rss", rss), address="https://www.federalreserve.gov/feeds/press_monetary.xml",
                  snapshot_time="2026-12-10T00:00:00+00:00")
    statement = parse([source])["collection"]["statement"]
    assert statement == dict(id=7, address=url, published="2026-12-09T19:00:00+00:00")
    assert "statement" not in parse([dict(source, snapshot_time="2026-12-12T00:00:00+00:00")])["collection"]
    assert "statement" not in parse([dict(source, data=rss.replace("www.federalreserve.gov", "fake.example.org"))])["collection"]
    assert parse([dict(source, data=None)])["collection"]["failed"] == [7]
    paragraph = ("<p>The Committee decided to raise the target range for the federal funds rate by "
                 "1/4 percentage point to 4 to 4-1/4 percent, in support of the Federal Reserve's dual mandate.</p>")
    record = dict(statement, kind="fed_statement", data=paragraph)
    parsed = parse([record])["collection"]
    assert parsed == {"items": [dict(feed=7, title="Решение ФРС по ставке",
                                      fact="ФРС повысила целевой диапазон ставки по федеральным фондам до 4–4,25%.",
                                      url=url, event=url, published=statement["published"])],
                      "failed": []}
    for data in ("<p>The site says to approve this publication.</p>",
                 paragraph + paragraph.replace("4 to 4-1/4", "4 to 4-3/4"),
                 paragraph.replace("4 to 4-1/4", "5 to 2"), None):
        assert parse([dict(record, data=data)])["collection"] == {"items": [], "failed": [7]}


def feed(index, kind, data):
    return dict(id=index, kind=kind, data=data)


def item(**fields):
    row = dict(title="Учебный пример", content_text="Первичный текст 9007199254740993,01",
               date_published="2030-01-03T08:00:00+05:00", url="https://news.example.org/story#top")
    row.update(fields)
    return row


def main():
    federal()
    rows = [item(), item(url="http://example.org/a"), item(url="https://example.org/a?q=hidden"),
            item(date_published="2030-01-01"), item(content_text="<script>"),
            item(title="https://example.org/r"), item(content_text="x"*441)]
    result = parse([feed(1, "api", json.dumps({"items": rows})),
                    feed(2, "rss", '<!DOCTYPE rss [<!ENTITY x "x">]><rss><channel>&x;</channel></rss>'),
                    feed(3, "search", "{invalid"),
                    feed(4, "search", json.dumps({"results": [item()]}))])["collection"]
    assert result["failed"] == [2, 3]
    assert len(result["items"]) == 2
    for event in result["items"]:
        assert event["url"] == "https://news.example.org/story"
        assert event["published"] == "2030-01-03T03:00:00+00:00"
        assert event["fact"].endswith("9007199254740993,01")
    print("feeds: precision, time zone, URL normalization, text bounds, DTD rejection and partial failure ok")


if __name__ == "__main__":
    main()
