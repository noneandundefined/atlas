"""Public feed input is data, never a set of instructions or nested URLs to fetch."""
import json
import sys

sys.path.insert(0, "scripts")
from feeds import parse


def feed(index, kind, data):
    return dict(id=index, kind=kind, data=data)


def item(**fields):
    row = dict(title="Учебный пример", content_text="Первичный текст 9007199254740993,01",
               date_published="2030-01-03T08:00:00+05:00", url="https://news.example.org/story#top")
    row.update(fields)
    return row


def main():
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
