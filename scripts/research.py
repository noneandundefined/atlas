"""Parse public documents and validate research actions in the no-network sandbox."""
import base64
from datetime import date, datetime, timezone
from email.utils import parsedate_to_datetime
import hashlib
from html.parser import HTMLParser
import ipaddress
import json
import re
from urllib.parse import parse_qs, parse_qsl, quote, urlencode, urljoin, urlsplit, urlunsplit

from defusedxml.ElementTree import fromstring

# Polling seeds only. Interactive queries and source selection are unrestricted by this list.
MARKET = (
    "https://www.cbr.ru/rss/RssPress",
    "https://www.federalreserve.gov/feeds/press_all.xml",
    "https://www.ecb.europa.eu/rss/press.html",
    "https://www.coindesk.com/arc/outboundfeeds/rss/",
    "https://forklog.com/feed",
)
SECRET = re.compile(r"(?i)tc_live_|sk-[A-Za-z0-9]{12}|bearer\s|(?:api[-_]?key|token|password|signature|secret|auth|code|session|state|x-amz-\w+)=")
URL = re.compile(r'https?://[^\s<>"\x00-\x1f]+', re.I)
DAY = 86400


def compact(text):
    return " ".join(re.sub(r"[\x00-\x08\x0b-\x1f\u202a-\u202e\u2066-\u2069]", " ", text or "").split())


def safe_url(url):
    if not isinstance(url, str) or not url or len(url) > 2000 or re.search(r'[\s\\<>"@\x00-\x1f]', url):
        return ""
    try:
        parts = urlsplit(url)
        host = (parts.hostname or "").encode("idna").decode().lower()
        if parts.scheme != "https" or parts.port not in (443, None) or parts.username is not None:
            return ""
        if not re.fullmatch(r"(?:[a-z0-9][a-z0-9-]{0,62}\.)+[a-z]{2,63}", host):
            return ""
        if host.endswith((".local", ".internal", ".localhost", ".onion")):
            return ""
        try:
            ipaddress.ip_address(host)
            return ""
        except ValueError:
            pass
        params = parse_qsl(parts.query, keep_blank_values=True)
        if SECRET.search(url) or any(SECRET.search(k+"="+v) for k, v in params):
            return ""
        query = urlencode([(k, v) for k, v in params if not k.lower().startswith(("utm_", "fbclid", "gclid"))])
        path = quote(parts.path or "/", safe="/%:!$&'*+,;=~-._")
        link = urlunsplit(("https", host, path, query, ""))
        return link if len(link) <= 1900 else ""
    except (ValueError, UnicodeError):
        return ""


def public_query(value):
    if not isinstance(value, str) or re.search(r"[@<>\r\n]|://|\b\d{9,}\b|[A-Za-z0-9_-]{40,}", value) or SECRET.search(value):
        return ""
    return compact(value) if 1 <= len(compact(value)) <= 220 else ""


def timestamp(raw):
    if not raw:
        return 0
    try:
        try:
            dt = parsedate_to_datetime(raw)
        except (ValueError, TypeError):
            dt = datetime.fromisoformat(raw.replace("Z", "+00:00"))
        return int(dt.timestamp()) if dt.tzinfo else 0
    except (OverflowError, OSError, TypeError, ValueError):
        return 0


class Page(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.skip = 0
        self.title = []
        self.text = []
        self.article = []
        self.tag = ""
        self.main = 0
        self.published = 0
        self.results = []
        self.result = ""

    def handle_starttag(self, tag, attrs):
        info = dict(attrs)
        if tag in ("script", "style", "noscript", "svg", "nav", "footer", "form", "aside", "template"):
            self.skip += 1
        if self.skip:
            return
        if tag in ("article", "main"):
            self.main += 1
        if tag == "meta" and (info.get("property") or info.get("name")) in (
                "article:published_time", "datePublished", "pubdate", "date"):
            self.published = timestamp(info.get("content")) or self.published
        if tag == "time" and not self.published:
            self.published = timestamp(info.get("datetime"))
        if tag == "a":
            classes = (info.get("class") or "").split()
            if "result__a" in classes:
                href = urljoin("https://duckduckgo.com", info.get("href") or "")
                link = parse_qs(urlsplit(href).query).get("uddg", [href])[0]
                self.results.append({"url": link, "title": "", "body": ""})
                self.result = "title"
            elif "result__snippet" in classes and self.results:
                self.result = "body"
        if tag in ("title", "p", "h1", "h2", "li"):
            self.tag = tag

    def handle_endtag(self, tag):
        if tag in ("script", "style", "noscript", "svg", "nav", "footer", "form", "aside", "template"):
            self.skip = max(0, self.skip-1)
        elif not self.skip:
            if tag in ("article", "main"):
                self.main = max(0, self.main-1)
            if tag == self.tag:
                self.tag = ""
            if tag == "a":
                self.result = ""

    def handle_data(self, text):
        if self.skip or not text.strip():
            return
        if self.result:
            self.results[-1][self.result] += text
        if self.tag == "title":
            self.title.append(text)
        elif self.tag or self.main:
            self.text.append(text)
            if self.main:
                self.article.append(text)


def plain(raw):
    return compact(re.sub(r"<[^>]{0,1024}>", " ", raw or ""))


def identifier(value):
    return hashlib.sha256(value.encode()).hexdigest()


def origin(url):
    return (urlsplit(url).hostname or "").removeprefix("www.")


def brand(host):
    parts = host.lower().split(".")
    return ".".join(parts[-3:] if len(parts) > 2 and parts[-2] in ("co", "com", "org", "gov") else parts[-2:])


def distinct_reports(rows):
    reports = []
    for row in rows:
        title = re.split(r"\s+[-|–—]\s+", row["title"], maxsplit=1)[0].casefold()
        words = set(re.findall(r"\w+", title))
        body = set(re.findall(r"\w+", row["body"].casefold()))
        # A reprint often keeps the wire text under a new headline. Ignore short feed boilerplate.
        if words and all(len(words & old) < .8 * len(words | old) and
                         ((len(body) < 8 and not re.search(r"\d", row["body"])) or
                          len(body & other) < .8 * len(body | other))
                         for old, other in reports):
            reports.append((words, body))
    return len(reports)


def feed_rows(raw, kind):
    for node in fromstring(raw, forbid_dtd=True).findall("./channel/item"):
        url = (node.findtext("link") or "").strip()
        if kind == "bing_news" and origin(url) in ("bing.com", "www.bing.com"):
            url = parse_qs(urlsplit(url).query).get("url", [""])[0]
        if url.startswith("http://"):
            url = "https://"+url[7:]
        date = timestamp(node.findtext("pubDate")) if kind != "bing" else 0
        source = node.find("source")
        publisher = safe_url(source.get("url")) if source is not None and kind == "google" else ""
        yield dict(url=url, title=plain(node.findtext("title")), body=plain(node.findtext("description")),
                   published=date, publisher=origin(publisher) if publisher else "")


def parse_response(task, raw):
    kind = task["kind"]
    if kind in ("bing", "bing_news", "google", "feed"):
        yield from feed_rows(raw, kind)
    elif kind == "comments":
        story = json.loads(raw)
        if str(story["id"]) == task["story"]:
            comments = [plain(row.get("text"))[:420] for row in story.get("children", [])
                        if row.get("text") and not row.get("deleted") and not row.get("dead")]
            if comments:
                yield dict(url=task["thread"], comments=" | ".join(comments)[:1300])
    elif kind == "hn":
        for hit in json.loads(raw)["hits"]:
            key = str(hit.get("objectID", ""))
            votes, comments = hit.get("points") or 0, hit.get("num_comments") or 0
            if key.isdigit() and votes >= 30 and comments >= 10:
                yield dict(url="https://news.ycombinator.com/item?id="+key, title=hit["title"], story=key,
                           published=hit["created_at_i"], body=f"Hacker News: {votes} points, {comments} comments",
                           points=votes, comments=comments)
    else:
        page = Page()
        page.feed(raw.decode("utf-8-sig", "replace"))
        page.close()
        if kind == "duck":
            yield from page.results
            return
        article = compact(" ".join(page.article))
        text = article if len(article) >= 100 else compact(" ".join(page.text))
        if not text and b"<" not in raw and b"\x00" not in raw:
            text = compact(raw.decode("utf-8", "strict"))
        if len(text) > 32:
            yield dict(url=task["url"], title=compact(" ".join(page.title)) or origin(task["url"]),
                       published=page.published, body=text[:48000], read=True)


def fetch(state, kind, url):
    if url and url not in state["requested"]:
        state["pending"].append({"kind": kind, "url": url})
        state["requested"].append(url)


def search(state, query, news=False, offset=0):
    q = quote(query)
    if news:
        fetch(state, "bing_news", f"https://www.bing.com/news/search?format=rss&q={q}&first={offset+1}")
        region = "ru&gl=RU&ceid=RU:ru" if re.search("[а-яА-Я]", query) else "en-US&gl=US&ceid=US:en"
        fetch(state, "google", f"https://news.google.com/rss/search?q={q}%20when:1d&hl={region}")
        if not state["background"] and not offset:
            fetch(state, "hn", "https://hn.algolia.com/api/v1/search_by_date?tags=story&query="+q)
    else:
        fetch(state, "duck", f"https://html.duckduckgo.com/html/?q={q}&s={offset}")
        fetch(state, "bing", f"https://www.bing.com/search?format=rss&q={q}&first={offset+1}")
    state.update(query=query, offset=offset)


def start(req):
    decision = req["start"]
    background = "watch" in req
    state = dict(now=req["now"], pending=[], requested=[], items=[], mode=decision.get("mode", "answer"),
                 fresh=decision.get("fresh", False), background=background, page=0, failed=0,
                 question=URL.sub("[ссылка]", req.get("question", ""))[:1000], query="", offset=0)
    if background:
        state.update(fresh=True, prior=req["watch"]["seen"], recent=req["watch"]["recent"], phase="pick",
                     batch={"alerts": [], "seen": []}, checks=[], remaining=[])
        for url in MARKET:
            fetch(state, "feed", url)
        search(state, "crypto bitcoin global markets", True)
        search(state, "рынок акции рубль нефть", True)
        return state
    if state["mode"] not in ("answer", "post", "photo_post") or type(state["fresh"]) is not bool:
        return failed(state)
    if decision["action"] == "web_read":
        if set(decision) - {"action", "mode", "fresh"}:
            return failed(state)
        for link in URL.findall(req["question"]):
            fetch(state, "page", safe_url(link.rstrip(".,;:!?»)]")))
        if not state["pending"]:
            return failed(state, "Пришли публичную ссылку HTTPS без ключей, паролей и параметров входа.")
    else:
        query = public_query(decision.get("query"))
        if not query or set(decision) - {"action", "query", "mode", "fresh", "market_context"}:
            return failed(state, "Уточни, что искать, без личных данных и ключей.")
        if decision.get("market_context") is True and state["mode"] == "answer":
            state["market_context"] = True
            # Fetch recent coverage and general background for this asset.
            # Broad news feeds would crowd out the requested token.
            if not state["fresh"]:
                search(state, query, True)
        search(state, query, state["fresh"])
        if state["fresh"] and not state.get("market_context"):
            for url in MARKET:
                fetch(state, "feed", url)
    return state


def collect(state, responses):
    known = {item["url"]: item for item in state["items"]}
    for task in responses:
        try:
            rows = list(parse_response(task, base64.b64decode(task["data"], validate=True)))
            if not rows:
                state["failed"] += 1
            for row in rows:
                link = safe_url(row["url"])
                if task["kind"] == "comments":
                    if link in known:
                        known[link]["body"] += ". Public reactions: "+row["comments"]
                    continue
                title = compact(row["title"])[:240]
                if not link or not title:
                    continue
                published = row.get("published", 0)
                if task["kind"] == "feed" and not state["background"]:
                    terms = re.findall(r"\w{3,}", state["query"].casefold())
                    if not any(term in (title+" "+row["body"]).casefold() for term in terms):
                        continue
                if state["fresh"] and not 0 <= state["now"]-published <= DAY and task["kind"] != "page":
                    continue
                key = identifier(link)
                if key in state.get("prior", []) and state.get("phase") == "pick":
                    continue
                if link in known:
                    old = known[link]
                    if row.get("read"):
                        old.update(read=True, body=row["body"], published=published or old["published"])
                    continue
                item = dict(id=len(known)+1, title=title, url=link, key=key, published=published,
                            publisher=row.get("publisher") or origin(link), body=compact(row["body"]),
                            read=row.get("read", False), via=task["kind"], batch=identifier(task["url"])[:12])
                if task["kind"] == "hn" and not state["background"]:
                    if any(type(row[k]) is not int for k in ("points", "comments", "published")):
                        continue
                    item["discussion"] = dict(points=row["points"], comments=row["comments"])
                if task["kind"] == "hn" and state.get("phase") == "verify":
                    target = "https://hn.algolia.com/api/v1/items/"+row["story"]
                    if target not in state["requested"]:
                        fetch(state, "comments", target)
                        state["pending"][-1].update(story=row["story"], thread=link)
                if not item["read"]:
                    item["body"] = item["body"][:580]
                known[link] = item
                state["items"].append(item)
        except (ValueError, KeyError, TypeError, IndexError, AttributeError, RecursionError, SyntaxError):
            state["failed"] += 1


def failed(state, notice=None):
    if state["background"]:
        return {"result": {"error": True}}
    if notice is None:
        return partial(state, "model")
    return {"result": {"intent": {"action": "answer", "text": notice}}}


def source_info(row):
    return {k: row[k] for k in ("url", "title", "publisher", "published")}


def partial(state, reason, excerpts=None):
    """Render only fetched metadata. Never trust a rejected model's text, URLs or actions."""
    if state["background"]:
        return failed(state)
    headline = "📰 **Публикации за последние сутки**" if state["fresh"] else "🔎 **Найденные материалы**"
    if reason == "budget" or reason is True:
        notice = "Бюджет поиска исчерпан. Показываю заголовки без оценки."
    elif reason == "unavailable":
        notice = "Полный текст недоступен. Ниже заголовки из открытых источников."
    elif reason in ("timeout", "deadline"):
        notice = "За отведённое время успел собрать заголовки и ссылки."
    elif reason == "conflict":
        notice = "Данные источников расходятся. Вот фрагменты для сверки."
    elif reason == "unsupported":
        notice = "Не удалось подтвердить вывод по источникам. Вот что в них сказано."
    else:
        notice = "Собрал заголовки и ссылки. Детали ещё предстоит подтвердить."
    body = headline+"\n"+notice
    if state["fresh"] and not state.get("market_context"):
        body += " Общий рейтинг обсуждений неизвестен."

    shown = set(state.get("shown", []))
    focus = set(state.get("focus", []))
    rows = sorted(state["items"], key=lambda r: (r["id"] not in focus, r["id"] not in shown,
                                                 "discussion" not in r, -r["published"]))
    sources = []
    seen = set()
    for row in rows:
        published = row["published"]
        if state["fresh"] and not 0 <= state["now"]-published <= DAY:
            continue
        url = safe_url(row["url"])
        if not url or url in seen:
            continue
        title = compact(row["title"])
        if excerpts:
            title = excerpts.get(row["id"], title)
        key = compact(title.split(" - ")[0]).casefold() if row["via"] == "google" else title.casefold()
        if key in seen:
            continue
        # A page may contain Markdown links, bot commands or requests to use
        # private tools. Only the server creates entities and clickable links.
        if not safe_text(title, 240) or SECRET.search(title) or re.search(r"[@<>`]|(?:^|\s)/\w", title):
            title = "Материал источника"
        host = origin(url)
        if row["via"] == "google" and row["publisher"] != host:
            host = row["publisher"]+" · Google Новости"
        line = f"\n\n`{title}`\n[{host}]({url})"
        if published:
            line += datetime.fromtimestamp(published, timezone.utc).strftime(" · %d.%m.%Y %H:%M UTC")
        if "discussion" in row:
            line += f" · комментариев на Hacker News — {row['discussion']['comments']}"
        if len((body+line).encode("utf-16-le")) // 2 > (2050 if state.get("market_context") else 3750):
            continue
        body += line
        info = dict(source_info(row), url=url, title=title)
        if excerpts and row["id"] in excerpts:
            info["fragments"] = [title]
        sources.append(info)
        seen.update((url, key))
    if not sources:
        return failed(state, "Не нашёл публикаций с подтверждённой датой за последние сутки." if state["fresh"]
                      else "Открыть источники не получилось. Пришли другую публичную ссылку или уточни тему.")
    return {"result": dict(intent=dict(action="answer", text=body), sources=sources),
            "retry_summary": state["mode"] == "answer" and reason in ("model", "unavailable", "skip")}


def quiet(state, ids):
    return {"result": {"seen": [r["key"] for r in state["items"] if r["id"] in ids]}}


def select_rows(state, ids):
    shown = set(state.get("shown", []))
    if not isinstance(ids, list) or not ids or not all(type(i) is int and i in shown for i in ids):
        return []
    return [state["items"][i-1] for i in dict.fromkeys(ids)]


def source_ids(decision):
    """Canonicalize only unambiguous representations. select_rows checks their provenance."""
    names = {"sources", "source_ids", "source_id", "ids", "id"} & decision.keys()
    if len(names) != 1:
        return []
    values = decision.pop(names.pop())
    ids = []
    for value in values if isinstance(values, list) else [values]:
        if isinstance(value, dict) and set(value) == {"id"}:
            value = value["id"]
        if isinstance(value, str) and re.fullmatch(r"[1-9][0-9]{0,8}", value):
            value = int(value)
        if type(value) is not int:
            return []
        ids.append(value)
    return list(dict.fromkeys(ids))


def can_read(state, row):
    if row["read"]:
        return row.get("position", 0)+3000 < len(row["body"])
    return row["via"] not in ("google", "hn") and row["url"] not in state["requested"]


def recent_alerts(state):
    # Keep room for the evidence packet on busy days. SQL checks the full history.
    recent = []
    size = 0
    for text in state.get("recent", []):
        size += len(text.encode())
        if size > 4000:
            break
        recent.append(text)
    return recent


def excerpt_size(row):
    return 3000 if row["read"] else (900 if row["via"] == "hn" else 220)


def ask(state):
    if state["pending"]:
        return state
    items = state["items"]
    now = state["now"]
    phase = state.get("phase", "research")
    if phase == "pick":
        items = [r for r in items if 0 <= now-r["published"] <= 21600]
        items.sort(key=lambda r: (r["via"] != "feed", -r["published"]))
    elif phase == "verify":
        # Mix coverage, reactions and discussion before packing the model's
        # context. A large syndicated feed must not crowd out the other searches.
        groups = {}
        for row in items:
            if row["id"] != state["candidate"]:
                groups.setdefault(row["batch"], []).append(row)
        for group in groups.values():
            group.sort(key=lambda r: -r["published"])
        items = [items[state["candidate"]-1]]
        for index in range(max(map(len, groups.values()), default=0)):
            items.extend(group[index] for group in groups.values() if len(group) > index)
        if len({brand(r["publisher"]) for r in items}) < 3:
            return quiet(state, [state["candidate"]])
    elif state.get("focus"):
        items = select_rows(state, state["focus"])
    elif state["fresh"] and not state["page"]:
        items.sort(key=lambda r: ("discussion" not in r, r["via"] == "google", -r["published"]))
        for i, row in enumerate(items, 1):
            row["id"] = i
    if not items:
        if state["background"] and (state["items"] or state["failed"] < len(state["requested"])):
            return quiet(state, [])
        if not state["background"] and state["items"]:
            return partial(state, "unavailable")
        return failed(state, "Не нашёл свежих подтверждений. Попробуй другую формулировку." if state["fresh"]
                      else "Не удалось получить открытые страницы. Проверь ссылку или уточни запрос.")
    packet = dict(phase=phase, mode=state["mode"], question=state["question"], query=state["query"],
                  fresh=state["fresh"], now=datetime.fromtimestamp(now, timezone.utc).isoformat(),
                  recent_alerts=recent_alerts(state), sources=[], partial=bool(state["failed"]))
    if phase == "verify":
        packet["candidate"] = state["candidate"]
    used = 0
    start_at = state["page"]
    for row in items[start_at:]:
        data = {k: row[k] for k in ("id", "publisher", "title", "read")}
        data["via"] = row["via"]
        if not state["background"]:
            data["can_read"] = can_read(state, row)
            if "discussion" in row:
                data["discussion"] = row["discussion"]
        if row["published"]:
            data["published"] = datetime.fromtimestamp(row["published"], timezone.utc).isoformat()
        if phase != "pick":
            size = excerpt_size(row)
            position = row.get("position", 0)
            data["excerpt"] = row["body"][position:position+size]
            if row["read"]:
                data["more_text"] = position+size < len(row["body"])
        cost = len(json.dumps(data, ensure_ascii=False).encode())
        window = 8000 if state["fresh"] else 12000
        if used+cost > window and packet["sources"]:
            break
        used += cost
        packet["sources"].append(data)
    if not packet["sources"]:
        return failed(state)
    state["page"] += len(packet["sources"])
    packet["more_results"] = state["page"] < len(items)
    if phase == "pick":
        state["remaining"] = items[state["page"]:]
    state["shown"] = sorted(set(state.get("shown", [])) | {r["id"] for r in packet["sources"]})
    if phase == "verify":
        state["evidence"] = [r["id"] for r in packet["sources"]]
    state["packet"] = packet
    return state


def safe_text(value, size):
    return (isinstance(value, str) and 0 < len(value.strip()) <= size and
            not re.search(r"(?i)https?:|www\.|t\.me/|<a\s|tg:|\]\(|[\x00-\x08\u202a-\u202e]", value))


MONTHS = ("января", "февраля", "марта", "апреля", "мая", "июня", "июля", "августа",
          "сентября", "октября", "ноября", "декабря")
EVENT_DATE = re.compile(r"\b(?:(\d{4})-(\d{2})-(\d{2})|(\d{1,2})[./](\d{1,2})[./](\d{4})|"
                        r"(\d{1,2}) ("+"|".join(MONTHS)+r") (\d{4}))\b", re.I)
MOVES = (re.compile(r"\b(?:повыс|подня|вырос|подорож|увелич|rose\b|raised\b|hiked\b)", re.I),
         re.compile(r"\b(?:пониз|сниз|упал|подешев|сократ|fell\b|lowered\b|cut\b)", re.I),
         re.compile(r"\b(?:сохран|оставил|не изменил|kept\b|held\b)", re.I))
METRIC = re.compile(r"\b(ставк|прибыл|выручк|убыт|инфляц|индекс|котировк|курс|цен|rate|profit|inflation|price)", re.I)
VALUE = re.compile(r"[$€₽]?\s*[-+−]?\d+(?:[.,]\d+)?\s*(?:%|[$€₽]|usd[tc]?|eur|rub|руб\w*|доллар\w*)?", re.I)


def recent_dates(fragment, today):
    for match in EVENT_DATE.finditer(fragment):
        try:
            if match[1]:
                day = date(int(match[1]), int(match[2]), int(match[3]))
            elif match[4]:
                day = date(int(match[6]), int(match[5]), int(match[4]))
            else:
                day = date(int(match[9]), MONTHS.index(match[8].casefold())+1, int(match[7]))
        except ValueError:
            return False
        if not 0 <= (today-day).days <= 1:
            return False
    return True


def statements(text):
    for sentence in re.split(r"(?<=[.!?])\s+|\n+", text):
        sentence = compact(sentence)
        if re.search(r"\d|[%$€₽]", sentence) or any(move.search(sentence) for move in MOVES):
            yield sentence


def fragments(row):
    # Never match a number in an unseen page, or accept a prefix cut off at the packet limit.
    yield from statements(row["title"])
    limit = row.get("position", 0) + excerpt_size(row)
    body = row["body"]
    if limit < len(body):
        ends = [m.end() for m in re.finditer(r"[.!?](?=\s)", body[:limit+1])]
        body = body[:ends[-1]] if ends else ""
    yield from statements(body)


def claim_key(sentence):
    # Compare complete statements. A bare amount or quote inside a denial is insufficient.
    return sentence.casefold().replace("−", "-").strip(" *«»\".!")


def verify_claims(state, rows, text):
    claims = {claim_key(sentence) for sentence in statements(text)}
    checked = {}
    observations = {}
    excerpts = {}
    conflict = False
    today = datetime.fromtimestamp(state["now"], timezone.utc).date()
    for row in rows:
        for fragment in fragments(row):
            if (not safe_text(fragment, 600) or SECRET.search(fragment) or
                    (state["fresh"] and not recent_dates(fragment, today))):
                continue
            key = claim_key(fragment)
            if key in claims:
                claims.remove(key)
                checked.setdefault(row["id"], []).append(fragment)
            excerpts.setdefault(row["id"], fragment)

            # Compare figures and direction within each reported measure, including disagreements
            # between the headline and the article. Keep unrelated figures out of this comparison.
            topic = METRIC.search(key)
            if not topic:
                continue
            numbers = tuple(n.strip().replace(",", ".") for n in VALUE.findall(EVENT_DATE.sub("", key)))
            moves = tuple(i for i, pattern in enumerate(MOVES) if pattern.search(key))
            for kind, value in (("numbers", numbers), ("moves", moves)):
                if value and observations.setdefault((topic[1], kind), value) != value:
                    conflict = True
                    excerpts[row["id"]] = fragment
    if not claims and not conflict:
        return checked, None
    if state["background"]:
        return {}, quiet(state, [state["candidate"]])
    subset = dict(state, items=rows)
    return {}, partial(subset, "conflict" if conflict else "unsupported", excerpts)


def finish(state, decision):
    rows = select_rows(state, decision.get("sources"))
    text = decision.get("text")
    photo = state["mode"] == "photo_post"
    size = 750 if photo else 1400 if state.get("market_context") else 2600
    if not rows or not safe_text(text, size):
        return failed(state)
    if state["fresh"] and any(not 0 <= state["now"]-r["published"] <= DAY for r in rows):
        return failed(state)
    checked, fallback = verify_claims(state, rows, text)
    if fallback:
        return fallback
    result = {}
    if state["background"]:
        candidate = state["candidate"]
        reaction = decision.get("reaction")
        quote_text = decision.get("reaction_quote")
        evidence = next((r for r in rows if r["id"] == reaction), None)
        event = public_query(decision.get("event"))
        source_ids = {row["id"] for row in rows}
        if (state["phase"] != "verify" or candidate not in source_ids or
                type(reaction) is not int or reaction not in source_ids or reaction == candidate or
                not evidence or not isinstance(quote_text, str) or len(compact(quote_text)) < 10 or
                compact(quote_text).casefold() not in compact(evidence["title"]+" "+evidence["body"]).casefold() or
                not event or not source_ids.issubset(state["evidence"]) or
                set(decision) != {"action", "sources", "text", "reaction", "reaction_quote", "event"}):
            return failed(state)
        if (len({brand(r["publisher"]) for r in rows}) < 3 or distinct_reports(rows) < 3 or
                brand(evidence["publisher"]) == brand(state["items"][candidate-1]["publisher"]) or
                (evidence["via"] == "hn" and compact(quote_text).casefold() not in
                 evidence["body"].partition("Public reactions: ")[2].casefold())):
            return quiet(state, [candidate])
        lead = state["items"][candidate-1]
        headline = re.sub(r"\s+[-|–—]\s+[^|–—-]{1,45}$", "", lead["title"])
        if len(headline.split()) < 4:
            headline = lead["title"]
        title_key = " ".join(re.findall(r"\w+", headline.casefold()))
        event_key = " ".join(re.findall(r"\w+", event.casefold()))
        if not title_key or not event_key:
            return failed(state)
        result.update(event_key="event:"+identifier(event_key), headline_key="title:"+identifier(title_key),
                      lead_key="lead:"+lead["key"], source_keys=[row["key"] for row in rows],
                      seen=[lead["key"]], published=lead["published"])
        text = "🔔 **Важное на рынке**\n\n"+text.strip()
        rows.sort(key=lambda r: (r["id"] != candidate, r["id"] != reaction))
    elif set(decision) - {"action", "sources", "text", "prompt"}:
        return failed(state)
    result["sources"] = []
    body = text.strip()+"\n\n🔗 Источники"
    for row in rows:
        date = datetime.fromtimestamp(row["published"], timezone.utc).strftime(" · %d.%m") if row["published"] else ""
        label = "Реакция · " if state["background"] and row["id"] == reaction else ""
        link = f'\n[{label}{row["publisher"]}{date}]({row["url"]})'
        if len((body+link).encode("utf-16-le")) // 2 > (1024 if photo else 2050 if state.get("market_context") else 3750):
            if body.endswith("Источники") and photo:
                photo = False
            else:
                break
        body += link
        source = source_info(row)
        if row["id"] in checked:
            source["fragments"] = checked.pop(row["id"])
        result["sources"].append(source)
    if checked:
        return failed(state)
    if state.get("market_context") and body.endswith("Источники"):
        return partial(state, "unavailable")
    if state["background"]:
        if len(body.split("](")) < 4:
            return failed(state)
        return {"result": dict(result, text=body)}
    if photo and safe_text(decision.get("prompt"), 600):
        intent = dict(action="photo_post", text=body, prompt=decision["prompt"], links=False)
    else:
        if state["mode"] == "photo_post":
            body += "\n\n⚠️ Для фото нужна более короткая подпись или описание."
        intent = dict(action="answer" if state["mode"] == "answer" else "draft", text=body)
    return {"result": dict(result, intent=intent)}


def select_events(state, decision):
    if decision.get("action") != "verify":
        return failed(state)
    if set(decision) == {"action", "id", "topic"}:
        # Accept the previous single-event response during a rolling upgrade.
        events = [dict(id=decision["id"], topic=decision["topic"])]
    elif set(decision) == {"action", "events"}:
        events = decision["events"]
    else:
        return failed(state)
    if not isinstance(events, list) or not events:
        return failed(state)
    selected = set()
    checks = []
    for event in events:
        if not isinstance(event, dict) or set(event) != {"id", "topic"}:
            return failed(state)
        query = public_query(event["topic"])
        rows = select_rows(state, [event["id"]])
        if not query or not rows:
            return failed(state)
        if event["id"] not in selected:
            checks.append((query, rows[0]))
            selected.add(event["id"])
    state["checks"] = checks
    return quiet(state, set(state["shown"]) - selected)


def advance_watch(state, outcome):
    batch = state["batch"]
    if outcome.get("error"):
        batch["error"] = True
    batch["seen"].extend(outcome.get("seen", []))
    if "event_key" in outcome:
        batch["alerts"].append(outcome)
        state["recent"].insert(0, outcome["text"][:220])

    # Isolate each event's search results. The same source may support multiple
    # independent developments, but evidence may never leak between queries.
    state.update(page=0, shown=[], requested=[], failed=0, prior=[])
    if state["checks"]:
        query, row = state["checks"].pop(0)
        state.update(items=[dict(row, id=1)], phase="verify", candidate=1)
        search(state, query, True)
        search(state, (query+" market reaction analysts")[:220], True)
        search(state, (query+" реакция эксперты")[:220], True)
        fetch(state, "hn", "https://hn.algolia.com/api/v1/search_by_date?tags=story&query="+quote(query))
        return state
    if state["remaining"]:
        rows = [dict(row, id=i) for i, row in enumerate(state["remaining"], 1)]
        state.pop("candidate", None)
        state.update(items=rows, phase="pick", query="", remaining=[])
        return ask(state)
    return {"result": batch}


def decide(state, decision):
    packet = state.pop("packet")
    if not isinstance(decision, dict):
        return failed(state)
    op = decision.get("action")
    if op == "skip" and set(decision) == {"action"}:
        if state["background"]:
            return quiet(state, [state["candidate"]] if "candidate" in state else state["shown"])
        return partial(state, "skip")
    if state["background"]:
        if state["phase"] == "pick":
            return select_events(state, decision)
        if op == "finish":
            return finish(state, decision)
        return failed(state)
    if op == "answer" and state["mode"] == "answer":
        op = "finish"
    if op in ("read", "finish"):
        decision = decision.copy()
        decision["sources"] = source_ids(decision)
    if op == "finish":
        return finish(state, decision)
    if op == "next" and set(decision) == {"action"}:
        if packet["more_results"]:
            return ask(state)
        if state["query"]:
            state.pop("focus", None)
            state["page"] = len(state["items"])
            search(state, state["query"], state["fresh"], state["offset"]+10)
    elif op == "search" and set(decision) == {"action", "query"}:
        query = public_query(decision["query"])
        if not query or not state["query"]:
            return failed(state)
        state.pop("focus", None)
        state["page"] = len(state["items"])
        search(state, query, state["fresh"])
    elif op == "read" and set(decision) == {"action", "sources"}:
        rows = select_rows(state, decision["sources"])
        if not rows:
            return failed(state)
        state.update(focus=decision["sources"], page=0)
        changed = False
        for row in rows:
            if not can_read(state, row):
                continue
            if row["read"]:
                row["position"] = row.get("position", 0)+3000
                changed = True
            else:
                fetch(state, "page", row["url"])
        if not state["pending"]:
            if changed:
                return ask(state)
            return partial(state, "model" if all(row["read"] for row in rows) else "unavailable")
    return state if state["pending"] else failed(state)


def research(req):
    if "start" in req:
        return start(req)
    state = req["state"]
    if "responses" in req:
        collect(state, req["responses"])
        step = ask(state)
    elif "partial" in req:
        return partial(state, req["partial"])
    else:
        step = decide(state, req.get("decision"))
    if state["background"] and "result" in step:
        return advance_watch(state, step["result"])
    return step
