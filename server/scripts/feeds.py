"""Parse public feed data in the same no-network sandbox as documents."""
from datetime import datetime, timezone
from decimal import Decimal
from email.utils import parsedate_to_datetime
from fractions import Fraction
from html.parser import HTMLParser
import json
import re
from urllib.parse import urlsplit, urlunsplit

from defusedxml.ElementTree import fromstring

FED_RSS = "https://www.federalreserve.gov/feeds/press_monetary.xml"
FED_RELEASE = re.compile(r"https://www\.federalreserve\.gov/newsevents/pressreleases/monetary(\d{8})[a-z]\.htm")
FED_TITLE = "Federal Reserve issues FOMC statement"
FED_ALL_RSS = "https://www.federalreserve.gov/feeds/press_all.xml"
ECB_RSS = "https://www.ecb.europa.eu/rss/press.xml"
CBR_RSS = "https://www.cbr.ru/rss/eventrss"
OFFICIAL_NEWS = {
    FED_ALL_RSS: ("ФРС США", re.compile(
        r"https://www\.federalreserve\.gov/newsevents/pressreleases/[a-z]+[0-9]{8}[a-z]\.htm")),
    ECB_RSS: ("Европейский центральный банк", re.compile(
        r"https://www\.ecb\.europa\.eu/(?:(?:press|pub)/[a-zA-Z0-9._~/-]+\.html"
        r"|press/key/date/[0-9]{4}/html/ecb\.sp[0-9]{6}(?:_[0-9]+)?~[a-f0-9]{10}\.en\.pdf)")),
    CBR_RSS: ("Банк России", re.compile(
        r"https://www\.cbr\.ru/press/event/\?id=[1-9][0-9]{0,9}")),
}
RATE = r"(\d{1,2}(?:\.\d{1,3}|-[1357]/[248])?)"
RATE_DECISION = re.compile(
    r"\bThe Committee decided to (raise|lower|maintain) the target range for the federal funds rate"
    r"(?: by (?:\d+(?:[./]\d+)?|a) percentage points?)? (?:at|to) "
    + RATE + r" to " + RATE + r" percent\b", re.I)


class ReleaseText(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.paragraphs = []
        self.paragraph = None

    def handle_starttag(self, tag, attrs):
        if tag == "p":
            self.paragraph = []

    def handle_data(self, data):
        if self.paragraph is not None:
            self.paragraph.append(data)

    def handle_endtag(self, tag):
        if tag == "p" and self.paragraph is not None:
            self.paragraphs.append("".join(self.paragraph))
            self.paragraph = None


def federal_release(feed):
    snapshot = datetime.fromisoformat(feed["snapshot_time"])
    releases = []
    for row in items(feed):
        if not isinstance(row["title"], str) or row["title"].strip() != FED_TITLE:
            continue
        prepared = record(feed, row)
        url = FED_RELEASE.fullmatch(prepared["url"])
        published = datetime.fromisoformat(prepared["published"])
        if url and url[1] == published.strftime("%Y%m%d") and 0 <= (snapshot - published).total_seconds() <= 86400:
            releases.append(prepared)
    if not releases:
        return None
    latest = max(releases, key=lambda row: row["published"])
    return {"id": latest["feed"], "address": latest["url"], "published": latest["published"]}


def rate_fraction(value):
    whole, sep, fraction = value.partition("-")
    return Fraction(whole) + (Fraction(fraction) if sep else 0)


def federal_fact(feed):
    address = feed["address"]
    published = datetime.fromisoformat(feed["published"])
    stamp = FED_RELEASE.fullmatch(address)
    if not stamp or stamp[1] != published.strftime("%Y%m%d") or published.tzinfo is None:
        raise ValueError()
    release = ReleaseText()
    release.feed(feed["data"])
    decisions = set()
    for p in release.paragraphs:
        line = " ".join(p.translate(str.maketrans("‑–−", "---")).split())
        decisions.update((move.casefold(), rate_fraction(low), rate_fraction(high))
                         for move, low, high in RATE_DECISION.findall(line))
    if len(decisions) != 1:
        raise ValueError()
    move, low, high = decisions.pop()
    if not 0 <= low < high <= 25:
        raise ValueError()
    verb = {"raise": "повысила", "lower": "снизила", "maintain": "сохранила"}[move]
    low, high = (format(Decimal(value.numerator) / Decimal(value.denominator), "f").replace(".", ",")
                 for value in (low, high))
    title = "Решение ФРС по ставке"
    limit = "на уровне" if move == "maintain" else "до"
    fact = f"ФРС {verb} целевой диапазон ставки по федеральным фондам {limit} {low}–{high}%."
    return dict(feed=feed["id"], title=title, fact=fact, url=address, event=address,
                published=published.isoformat())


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


def official_item(address, row):
    publisher, release = OFFICIAL_NEWS[address]
    url = row["url"]
    # The ECB also serves the same article with a doubled path separator.
    # Canonicalise just this origin before validating and deduplicating.
    if address == ECB_RSS and isinstance(url, str) and url.startswith("https://www.ecb.europa.eu//"):
        url = url.replace("https://www.ecb.europa.eu//", "https://www.ecb.europa.eu/", 1)
    if not isinstance(url, str) or not release.fullmatch(url):
        raise ValueError()
    # The Bank of Russia identifies each release by its sole numeric query
    # parameter. Removing it would collapse all events onto the same page.
    if address != CBR_RSS:
        url = original(url)

    headline = clean(row["title"], 440)
    description = row["fact"]
    if description and description.strip():
        description = clean(description, 440)
        if description != headline and len(headline) <= 88:
            return url, headline, description

    # An entire headline is valid evidence on these feeds. Never truncate a
    # number or append an explanation to stand in for a missing description.
    return url, publisher, headline


def record(feed, row):
    when = parsedate_to_datetime(row["date"]) if feed["kind"] == "rss" else datetime.fromisoformat(row["date"])
    if when.tzinfo is None:
        raise ValueError()
    if feed["kind"] == "rss" and feed.get("address") in OFFICIAL_NEWS:
        url, title, fact = official_item(feed["address"], row)
        event = url
    else:
        url = original(row["url"])
        event = row["event"] or url
        if not isinstance(event, str) or len(event) > 320 or not event.isprintable():
            raise ValueError()
        title, fact = clean(row["title"], 88), clean(row["fact"], 440)
    return dict(feed=feed["id"], title=title, fact=fact, url=url, event=event,
                published=when.astimezone(timezone.utc).isoformat())


def parse(feeds):
    results, failed = [], []
    statement = None
    general_fed = set()
    for feed in feeds:
        count = len(results)
        try:
            if feed.get("address") == FED_RSS:
                statement = federal_release(feed)
                continue
            if feed["kind"] == "fed_statement":
                results.append(federal_fact(feed))
                continue
            if feed["kind"] == "rss" and feed.get("address") == FED_ALL_RSS:
                general_fed.add(feed["id"])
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
    # The dedicated FOMC reader checks the actual decision on the same page.
    # Its rate range and the general headline are not conflicting reports.
    if statement is not None:
        results = [item for item in results if item["feed"] not in general_fed or item["url"] != statement["address"]]
    collection = {"items": results, "failed": failed}
    if statement is not None:
        collection["statement"] = statement
    return {"text": "Источники проверены.", "collection": collection}
