"""Collect public market events and discussions without credentials or caller URLs."""
from concurrent.futures import ThreadPoolExecutor
import ipaddress
import json
from pathlib import Path
import signal
import socket
import sys
import time
from urllib.parse import urlsplit

import pycurl
from defusedxml.ElementTree import fromstring

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from feeds import OFFICIAL_NEWS, parse  # noqa: E402
from news_discovery import candidate, discussion_url, endpoints, group_rows, reaction, search_rows, select  # noqa: E402
from research import timestamp  # noqa: E402


def open_socket(_purpose, address):
    family, kind, protocol, target = address
    if family != socket.AF_INET or not ipaddress.ip_address(target[0]).is_global:
        return -1
    return socket.socket(family, kind, protocol)


def fetch(url, timeout=5):
    data = bytearray()

    def write(chunk):
        if len(data) + len(chunk) > 1024 * 1024:
            return 0
        data.extend(chunk)
        return len(chunk)

    client = pycurl.Curl()
    try:
        client.setopt(pycurl.URL, url)
        client.setopt(pycurl.USERAGENT, "Atlas Investing RSS reader/1.0")
        client.setopt(pycurl.PROXY, "")
        client.setopt(pycurl.FOLLOWLOCATION, False)
        client.setopt(pycurl.IPRESOLVE, pycurl.IPRESOLVE_V4)
        client.setopt(pycurl.OPENSOCKETFUNCTION, open_socket)
        client.setopt(pycurl.CONNECTTIMEOUT, 3)
        client.setopt(pycurl.NOSIGNAL, True)
        client.setopt(pycurl.TIMEOUT_MS, int(timeout * 1000))
        client.setopt(pycurl.WRITEFUNCTION, write)
        client.perform()
        if client.getinfo(pycurl.RESPONSE_CODE) != 200:
            raise ValueError()
        return bytes(data)
    finally:
        client.close()


def extract(url, xml):
    root = fromstring(xml, forbid_dtd=True)
    images = {}
    for item in root.findall("./channel/item")[:40]:
        for tag in ("enclosure", "{http://search.yahoo.com/mrss/}thumbnail"):
            image = item.find(tag)
            if image is None:
                continue
            path = image.get("url", "")
            parsed = urlsplit(path)
            if (parsed.scheme == "https" and parsed.netloc == urlsplit(url).netloc
                    and not parsed.query and not parsed.fragment and len(path) <= 512
                    and parsed.path.lower().endswith((".jpg", ".jpeg", ".png", ".webp"))):
                images[item.findtext("link")] = path

    feed = {"kind": "rss", "id": url, "address": url, "data": xml}
    for item in parse([feed])["collection"]["items"]:
        yield {**item, "image_url": images.get(item["url"])}


def collect(now, reader=fetch):
    # The scheduler also sends approved drafts. Keep a single wall-time budget
    # for all searches, including partial failures and discussion reads.
    deadline = time.monotonic() + 22

    def request(url):
        remaining = deadline - time.monotonic()
        if remaining < .25:
            return None
        try:
            return reader(url, min(5, remaining))
        except (ValueError, OSError, pycurl.error):
            return None

    searches = [("official", address) for address in OFFICIAL_NEWS] + list(endpoints(now))
    rows = []
    healthy = False
    with ThreadPoolExecutor(max_workers=5) as pool:
        for (kind, address), raw in zip(searches, pool.map(request, [url for _, url in searches])):
            if not raw:
                continue
            try:
                if kind == "official":
                    for record in extract(address, raw):
                        item = candidate(record["url"], record["title"], record["fact"],
                                         timestamp(record["published"]), now, official=True,
                                         image_url=record["image_url"])
                        if item:
                            rows.append(item)
                else:
                    rows.extend(search_rows(kind, raw, now))
                healthy = True
            except (ValueError, TypeError, KeyError, AttributeError, IndexError, SyntaxError, RecursionError):
                continue

        groups = group_rows(rows)
        # Revisit a bounded sample. Only the two known discussion endpoints
        # are fetched. Never follow a link supplied by an article or comment.
        discussions = {}
        for row in sorted(rows, key=lambda x: (not x["major"], -x["published"])):
            url = discussion_url(row)
            if url:
                discussions[url] = row
            if len(discussions) == 10:
                break
        replies = {}
        for url, raw in zip(discussions, pool.map(request, discussions)):
            if not raw:
                continue
            try:
                replies[url] = reaction(discussions[url], raw)
            except (ValueError, TypeError, KeyError, AttributeError, RecursionError):
                continue
    return list(select(groups, replies)) if healthy else None


if __name__ == "__main__":
    signal.alarm(30)
    json.dump(collect(int(time.time())), sys.stdout, ensure_ascii=False)
