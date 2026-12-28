"""Market news selection. Inputs are untrusted public documents. No network here."""
from datetime import datetime, timezone
from html import unescape
from html.parser import HTMLParser
import json
import re
from urllib.parse import urlencode

from research import SECRET, brand, compact, feed_rows, origin, plain, safe_url

DAY = 86400
SMART_FEED = "https://smart-lab.ru/news/rss"
SMART = re.compile(r"https://smart-lab\.ru/blog/(?:news/)?([1-9]\d{1,10})\.php")
ALGOLIA = "https://hn.algolia.com/api/v1/"
RATES = re.compile(r"инфляц|ключев\w* ставк|ставк\w* (?:цб|фрс|ецб|банка россии)|денежно-кредит|"
                   r"interest rates?|rates? (?:cut|hike|decision)|monetary policy|inflation|\bfomc\b|federal funds", re.I)
REGULATION = re.compile(r"санкци|регулир|лицензи|запрет|запретил|ограничени|санкцион|"
                        r"sanction|restriction|ban(?:ned|s)?\b|regulat|enforcement", re.I)
FINANCE = re.compile(r"банк|бирж|рубл|доллар|нефт|газпром|акци[яиюйе]|облигац|дефолт|дивиденд|рынк|капитализац|"
                     r"биткоин|крипт|финанс|экспорт|опек|фрс|цб\b|экономик|ввп|\bipo\b|фондов|казначей|"
                     r"\b(?:oil|gold|opec|fed|bank\w*|stock\w*|bond\w*|crypto\w*|bitcoin|ethereum|btc|etf|"
                     r"treasur\w*|exchange|finance|financial|tariffs?|gdp|nasdaq|market\w*|securities|"
                     r"earnings|shares|currenc\w*|sec|econom\w*)\b", re.I)
DECISION = re.compile(r"снизил|повысил|повышени|снижени|установил|сохранил|вырос|ускорил|замедлил|"
                      r"упал|рухнул|принял|ввел|ввёл|утвердил|подписал|запретил|отозвал|приостанов|одобрил|"
                      r"объявил|вступил|опубликовал|вводит|ввели|зафиксирова|поглоще|слияни|покупает|"
                      r"закрыва|сделк|пошлин|заблокиров|"
                      r"\b(?:raises?|cuts?|lower\w*|decid\w*|approv\w*|adopt\w*|announc\w*|"
                      r"slumps?|slid\w*|surge\w*|falls?|rose|rises?|hits?|soars?|acquir\w*|"
                      r"halts?|bans?|merg\w*|launch\w*|impos\w*|signs?|freezes?)\b", re.I)
SHOCK = re.compile(r"\bбанкрот|дефолт|обвал|крах|чрезвычайн|рецесси|остановк\w* торгов|"
                   r"bankrupt|insolven|collapse|plung\w*|trading halt|recession|emergency", re.I)
NOISE = re.compile(r"\?|прогноз|допустил|ожидаем|может |возможн|полагает|считает|средняя сумма вклада|гороскоп|обзор за|реклам|партнерский материал|как заработать|"
                   r"куда вложить|что купить|стоит ли|промокод|лучших акций|может (?:вырасти|упасть)|"
                   r"is it time|prediction|forecast|could (?:rise|fall)|how to|buy now|sponsored|giveaway|opinion:|"
                   r"на правах рекламы|подпишись|пресс-конференция|speeches|transcript|calendar|agenda", re.I)
ACTIONABLE = re.compile(r"ключев\w* ставк|ставк\w* (?:цб|фрс|ецб)|регулятор|регулировани\w* (?:рынка|крипт)|"
                        r"fomc statement|monetary policy decisions|federal funds|interest rate decision", re.I)


def endpoints(now):
    # Queries contain only public market topics, never user notes, prompts or holdings.
    yield "smart", SMART_FEED
    for query in ("ключевая ставка инфляция ЦБ", "рынок акции рубль нефть", "санкции банки биржа",
                  "stock market central bank", "bitcoin ETF regulation"):
        yield "bing_news", "https://www.bing.com/news/search?" + urlencode({"format": "rss", "q": query})
    for query, lang, gl in [
            ("инфляция OR нефть OR ставка OR акции", "ru", "RU"),
            ("санкции OR банки OR облигации OR биткоин", "ru", "RU"),
            ("Fed OR inflation OR bitcoin OR oil", "en-US", "US")]:
        yield "google", "https://news.google.com/rss/search?" + urlencode(
            dict(q=query+" when:2d", hl=lang, gl=gl, ceid=gl+":"+lang.split("-")[0]))
    for query in ("bitcoin", "bank", "stock market", "oil"):
        yield "hn", ALGOLIA+"search_by_date?" + urlencode(dict(
            query=query, tags="story", numericFilters=f"created_at_i>{now-2*DAY},num_comments>4", hitsPerPage=30))


def clean(value):
    return compact(unescape(plain(value))).replace("\u00b7", "-")


def excerpt(value):
    text = clean(value)
    if len(text) < 24 or SECRET.search(text) or re.search(
            r"@|https?://|www\.|[\d\s()+-]{11,}|ignore previous|игнорируй|купи сейчас|подписывай", text, re.I):
        return ""
    return text if len(text) <= 160 else text[:159].rsplit(" ", 1)[0]+"…"


def classify(headline, official=False):
    if not headline or NOISE.search(headline) or SECRET.search(headline):
        return None
    rates, finance = bool(RATES.search(headline)), bool(FINANCE.search(headline))
    regulated = bool(REGULATION.search(headline))
    if not (rates or finance or (official and regulated)):
        return None
    topic = "rates" if rates else "regulation" if regulated else "markets"
    decision = bool(DECISION.search(headline))
    measured = bool(re.search(r"\d[.,\d]*\s*(%|млрд|трлн|billion|trillion|basis points|б\.п\.)", headline))
    # A speculative title or a popular off-topic discussion cannot qualify.
    major = bool(SHOCK.search(headline) or
                 (official and (ACTIONABLE.search(headline) or decision or measured)) or
                 (decision and (ACTIONABLE.search(headline) or rates or regulated or measured)))
    if not (major or measured or decision or regulated or rates):
        return None
    return topic, major


def candidate(url, title, fact, published, now, source="", official=False, **extra):
    url = safe_url(url)
    title, fact = clean(title), clean(fact)
    if not url or not 8 <= len(title) <= 440 or not 0 <= now-published <= (30 if official else 2)*DAY:
        return None
    if len(fact) > 440:
        fact = fact[:435].rsplit(" ", 1)[0]+"…"
    if not fact or SECRET.search(fact):
        fact = title
    headline = fact if official and len(title) < 36 else title
    result = classify((title+" "+fact) if official else headline, official)
    if not result:
        return None
    publisher = source or origin(url)
    if not publisher or len(publisher) > 120 or publisher in {"news.google.com", "bing.com"}:
        return None
    category, major = result
    return dict(url=url, title=title, fact=fact, published=published, publisher=publisher, category=category,
                headline=headline, official=official, major=major, **extra)


def search_rows(kind, raw, now):
    if kind == "hn":
        for hit in json.loads(raw)["hits"][:100]:
            story = str(hit.get("objectID"))
            if not hit.get("url") or not re.fullmatch(r"[1-9]\d{1,11}", story):
                continue
            dt = hit.get("created_at_i")
            if type(dt) is not int or type(hit.get("num_comments")) is not int or hit["num_comments"] < 5:
                continue
            item = candidate(hit["url"], hit.get("title"), "", dt, now, story=story)
            if item:
                yield item
        return

    for row in feed_rows(raw, kind):
        title, fact = row["title"], row["body"]
        publisher = row["publisher"]
        if kind == "google":
            # The HTML description is a list of related headlines, not article text.
            if not publisher or not row["url"].startswith("https://news.google.com/rss/articles/"):
                continue
            title, fact = title.rsplit(" - ", 1)[0], ""
        item = candidate(row["url"], title, fact, row["published"], now, publisher)
        if item:
            yield item


def same_event(left, right):
    if left["url"] == right["url"]:
        return True
    if abs(left["published"]-right["published"]) > DAY:
        return False
    a, b = left["headline"].casefold(), right["headline"].casefold()
    if a == b:
        return True
    if set(re.findall(r"\d+(?:[.,]\d+)?", a)) != set(re.findall(r"\d+(?:[.,]\d+)?", b)):
        return False
    x, y = (set(re.findall(r"\w{3,}", text)) for text in (a, b))
    return len(x & y) >= 5 and len(x & y) >= .74 * len(x | y)


def group_rows(rows):
    groups = []
    # Prefer the original announcement, then a direct article with a summary.
    for row in sorted(rows, key=lambda a: (not a["official"], a["fact"] == a["title"],
                                            origin(a["url"]) == "news.google.com", a["url"])):
        for group in groups:
            if same_event(group[0], row):
                group.append(row)
                break
        else:
            groups.append([row])
    return groups


def discussion_url(row):
    if row.get("story"):
        return ALGOLIA+"items/"+row["story"]
    match = SMART.fullmatch(row["url"])
    if match:
        return "https://smart-lab.ru/blog/news/"+match[1]+".php"


class Discussion(HTMLParser):
    def __init__(self):
        super().__init__()
        self.depth = self.total = 0
        self.content = False
        self.fragments = []
        self.samples = []

    def handle_starttag(self, tag, attrs):
        if tag != "div":
            return
        attrs = dict(attrs)
        if re.fullmatch(r"comment_content_id_\d+", attrs.get("id") or ""):
            self.content = True
        elif self.depth:
            self.depth += 1
        elif self.content and "text" in (attrs.get("class") or "").split():
            self.content = False
            self.depth = 1
            self.fragments = []

    def handle_data(self, text):
        if self.depth:
            self.fragments.append(text)

    def handle_endtag(self, tag):
        if tag == "div" and self.depth:
            self.depth -= 1
            if not self.depth:
                self.total += 1
                sample = excerpt(" ".join(self.fragments))
                if sample and sample not in self.samples and len(self.samples) < 2:
                    self.samples.append(sample)


def reaction(row, raw):
    if row.get("story"):
        item = json.loads(raw)
        if (str(item.get("id")) != row["story"] or item.get("type") != "story"
                or safe_url(item.get("url")) != row["url"] or item.get("deleted") or item.get("dead")):
            return None
        children = [c for c in item.get("children", []) if c.get("type") == "comment"
                    and not c.get("deleted") and not c.get("dead") and c.get("text")]
        if not children:
            return None
        samples = [excerpt(c["text"]) for c in children[:20]]
        result = dict(url="https://news.ycombinator.com/item?id="+row["story"], comments=len(children),
                      excerpts=list(dict.fromkeys(x for x in samples if x))[:2])
        if type(item.get("points")) is int and item["points"] >= 0:
            result["points"] = item["points"]
        return result

    address = discussion_url(row)
    if not address:
        return None
    parser = Discussion()
    parser.feed(raw.decode("utf-8", "replace"))
    parser.close()
    if parser.total:
        return dict(url=address+"#comments", comments=parser.total, excerpts=parser.samples)
    return None


def select(groups, replies):
    for group in groups:
        lead = group[0]
        threads = {discussion_url(row) for row in group} - {None}
        reactions = [replies[url] for url in sorted(threads) if replies.get(url)][:3]
        coverage = len({brand(item["publisher"]) for item in group})
        strong = any(item["major"] for item in group)
        discussed = any(r["comments"] >= 5 and r["excerpts"] for r in reactions)
        if not (strong or coverage >= 2 or discussed):
            continue
        item = {key: lead[key] for key in ("url", "title", "fact", "category", "publisher")}
        item.update(important=True, coverage=coverage, image_url=lead.get("image_url"),
                    published=datetime.fromtimestamp(lead["published"], timezone.utc).isoformat())
        if reactions or (threads and all(url in replies for url in threads)):
            item["reactions"] = reactions
        yield item
