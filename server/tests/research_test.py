"""Deterministic tests for the document reader and the evidence gate. No network."""
import base64
from datetime import datetime, timezone
from html import escape
import json
from pathlib import Path
import sys
import unittest
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import research as web

NOW = 1770000000


def response(kind, data, url="https://example.org/", **metadata):
    return dict(kind=kind, url=url, data=base64.b64encode(data.encode()).decode(), **metadata)


def watch():
    state = web.start(dict(now=NOW, start={}, watch=dict(seen=[], recent=[])))
    state.update(pending=[], candidate=1, phase="verify")
    for idx, (host, title) in enumerate((
            ("official.org", "A central bank announces a policy change"),
            ("paper.net", "Bonds rise on the policy news"),
            ("journal.com", "How the surprise decision affects banks")), 1):
        state["items"].append(dict(id=idx, publisher=host, title=title, url="https://"+host+"/", key=host,
                                   published=NOW-30, via="feed", batch=host, body="Public evidence", read=False))
    return web.ask(state)


def results(kind="bing_news", mode="answer", count=1):
    state = web.start(dict(now=NOW, start=dict(action="web_search", query="public event", fresh=True, mode=mode)))
    state["pending"] = []
    entries = "".join(
        f"<item><title>Статья {i}</title><link>https://press.example.org/{i}</link>"
        "<pubDate>Mon, 02 Feb 2026 02:15:00 GMT</pubDate></item>" for i in range(1, count+1))
    web.collect(state, [response(kind, "<rss><channel>"+entries+"</channel></rss>")])
    return web.ask(state)


def finish(state, **kwargs):
    decision = dict(action="finish", text="Событие и реакция", sources=[1, 2, 3], reaction=2,
                    reaction_quote="Bonds rise on the policy news", event="central bank decision")
    decision.update(kwargs)
    return web.decide(state, decision)["result"]


def bulletin(statement, background=True):
    state = watch()
    state.update(background=background, page=0)
    state["items"][0]["body"] = statement
    return web.ask(state)


SP = "Индекс S&P 500 вырос на 1%."
NDX = "Индекс Nasdaq-100 снизился на 2%."
INDEX_POST = "**Что объединяет S&P 500 и Nasdaq-100**\n\n"
SCENARIO = (INDEX_POST + "Если спрос охватит другие отрасли, широкий рынок может оказаться устойчивее.\n\n"
            "При концентрации спроса на технологиях картина может измениться.")


def index_packet(*titles, mode="post", fresh=True):
    task = dict(action="web_search", mode=mode, query="S&P", fresh=fresh)
    state = web.research(dict(now=NOW, start=task, question="Подготовь пост про sp500 и nasdaq100"))
    state["pending"] = []
    entries = "".join(
        f"<item><title>{escape(title)}</title><link>https://paper{i}.example.org/</link>"
        "<pubDate>Mon, 02 Feb 2026 02:15:00 GMT</pubDate></item>" for i, title in enumerate(titles))
    data = response("bing_news" if fresh else "bing", "<rss><channel>"+entries+"</channel></rss>")
    return web.research(dict(state=state, responses=[data]))


def post_result(state, text, ids, **extra):
    return web.research(dict(state=state, decision=dict(action="finish", text=text, sources=ids, **extra)))


class ResearchTest(unittest.TestCase):
    def test_calendar_brief_uses_only_events_in_its_window(self):
        def doc(events):
            output = ["BEGIN:VCALENDAR", "VERSION:2.0"]
            for uid, (hours, title) in enumerate(events):
                stamp = datetime.fromtimestamp(NOW + 3600*hours, timezone.utc).strftime("%Y%m%dT%H%M%SZ")
                output.extend(("BEGIN:VEVENT", f"UID:fixture-{uid}", f"SUMMARY:{title}",
                               f"DTSTART:{stamp}", "END:VEVENT"))
            return "\r\n".join(output + ["END:VCALENDAR"])

        recent = "The Employment Situation"
        approaching = "Gross Domestic Product"
        far = "Personal Income and Outlays"
        bls = response("bls_calendar", doc([(-48, "Consumer Price Index"), (-1, recent),
                                           (36, "Producer Price Index")]), web.BLS_CALENDAR_URL)
        bea = response("bea_calendar", doc([(-48, approaching), (5, approaching), (36, far)]), web.BEA_CALENDAR_URL)
        full = web.macro_calendar_finish(dict(now=NOW), [bls, bea])["result"]
        self.assertEqual(full["status"], "near")
        self.assertTrue(full["upcoming"])
        self.assertIn("Employment Situation", full["text"])
        self.assertIn("должен был выйти", full["text"])
        self.assertIn("ВВП США", full["text"])
        self.assertNotIn("Доходы и расходы населения", full["text"])
        self.assertNotIn("Индекс цен производителей", full["text"])

        short = web.macro_calendar_finish(dict(now=NOW, concise=True), [bls, bea])["result"]
        self.assertEqual(short["text"].count("•"), 1)
        self.assertIn("ВВП США", short["text"])
        self.assertNotIn("Employment Situation", short["text"])
        partial = web.macro_calendar_finish(dict(now=NOW), [bls])["result"]
        self.assertEqual(partial["status"], "near")
        self.assertFalse(partial["upcoming"])
        self.assertIn("нет данных", partial["text"])

        empty = web.macro_calendar_finish(dict(now=NOW), [])["result"]
        self.assertEqual(empty["status"], "unknown")
        self.assertNotIn("•", empty["text"])

    def test_brief_news_limits_its_summary_and_handles_failure(self):
        def packet(size, concise=True):
            state = results(count=size)
            state.update(brief_news=True, concise=concise, market_context=True)
            return state

        text = "Вышло публичное обновление сети."
        result = web.decide(packet(1), dict(action="finish", text=text, sources=[1]))["result"]
        self.assertIn(text, result["intent"]["text"])
        self.assertEqual(len(result["sources"]), 1)

        for bad_text, ids in ((text*8, [1]), (text, [1, 2]), ("Цена выросла на 97%.", [1]), (text, [99])):
            result = web.decide(packet(2), dict(action="finish", text=bad_text, sources=ids))["result"]
            self.assertIn("проверить свежую новость", result["intent"]["text"])
            self.assertNotIn("97%", result["intent"]["text"])
            self.assertNotIn("https:", result["intent"]["text"])
            self.assertNotIn("Статья", result["intent"]["text"])

        full = web.decide(packet(2, False), dict(action="finish", text=text*8, sources=[1, 2]))["result"]
        self.assertIn(text*8, full["intent"]["text"])
        self.assertEqual(len(full["sources"]), 2)

    def test_index_closes(self):
        state = web.start(dict(now=NOW, start=dict(action="index_closes", query="S&P 500 Nasdaq-100")))
        requests = {parse_qs(urlsplit(task["url"]).query)["id"][0]: task["url"] for task in state["pending"]}
        self.assertEqual(set(requests), {"SP500", "NASDAQ100"})
        self.assertTrue(all(parse_qs(urlsplit(url).query)["coed"] == ["2026-02-02"] for url in requests.values()))
        csv = ("observation_date,SP500,NASDAQ100\n2026-02-02,7004.20,28000.50\n"
               "2026-01-30,6990.25,\n2026-01-29,6980.20,27900.30\n"
               "2026-01-28,6980.20,27900.30\n2026-01-27,6980.20,27900.30\n"
               "2026-01-26,6980.20,27900.30\n2026-01-23,6980.20,27900.30\n"
               "2026-02-03,99999,99999\n2026-01-29,88888,27900.30\n2025-01-01,99999,99999\n")
        feeds = [response("index_closes", csv, url) for url in requests.values()]
        result = web.research(dict(state=state, responses=feeds))
        body = result["result"]["intent"]["text"]
        self.assertIn("7\u00a0004,20", body)
        self.assertIn("28\u00a0000,50", body)
        self.assertIn("Диапазон последних 6 закрытий", body)
        self.assertEqual(body.count("К закрытию"), 2)
        self.assertEqual(body.count("Выход за границу диапазона"), 1)
        self.assertIn("02.02.2026", body)
        self.assertNotIn("99\u00a0999", body)
        self.assertNotIn("88\u00a0888", body)
        compact = dict(state, close_only=True)
        body = web.research(dict(state=compact, responses=feeds))["result"]["intent"]["text"]
        self.assertIn("02.02.2026", body)
        self.assertIn("fred.stlouisfed.org/series/NASDAQ100", body)
        self.assertEqual(body.count("К закрытию"), 2)
        self.assertNotIn("Диапазон", body)
        self.assertNotIn("Уровни", body)
        result = web.research(dict(state=state, responses=[response("index_closes", csv)]))
        self.assertIn("Закрытие пока недоступно", result["result"]["intent"]["text"])
        result = web.research(dict(state=state, responses=[response("index_closes", csv, requests["SP500"])]))
        body = result["result"]["intent"]["text"]
        self.assertIn("7\u00a0004,20", body)
        self.assertIn("**Nasdaq-100**\nЗакрытие пока недоступно", body)

    def test_index_routing_for_general_research(self):
        state = web.start(dict(now=NOW, start=dict(action="web_search", query="S&P", fresh=True),
                               question="Новости Nasdaq100 и sp500"))
        self.assertEqual(state["public_query"], "Nasdaq-100 S&P 500")
        self.assertIn("q=Nasdaq-100", state["pending"][0]["url"])
        partial = web.partial(state, "unavailable")["result"]["intent"]["text"]
        self.assertIn("Nasdaq-100", partial)
        self.assertNotIn("Найденные материалы", partial)

    def test_index_queries(self):
        for spelling in ("s&p500", "SP 500", "S & P-500", "S&amp;P 500", "S%26P 500", "SPX", "^GSPC",
                         "СиПи 500", "СП-500", "эс-энд-пи 500"):
            self.assertEqual(web.indices(spelling), ["S&P 500"])
        for spelling in ("nasdaq100", "Nasdaq‑100", "NASDAQ 100", "Насдак–100", "Наздак 100", "Нэсдэк-100", "NDX"):
            self.assertEqual(web.indices(spelling), ["Nasdaq-100"])
        for other in ("SPX6900", "SP5000", "S&P Global", "Nasdaq Composite", "Nasdaq-1000"):
            self.assertFalse(web.indices(other))

        for fresh in (True, False):
            task = dict(action="web_search", query="S&P", mode="post", fresh=fresh)
            state = web.start(dict(now=NOW, start=task, question="приватное сообщение про sp500 и nasdaq100"))
            self.assertEqual(state["public_query"], "S&P 500 Nasdaq-100")
            self.assertEqual({row["kind"] for row in state["pending"]},
                             {"bing_news", "google"} if fresh else {"bing", "duck"})
            queries = set()
            for row in state["pending"]:
                params = parse_qs(urlsplit(row["url"]).query)
                query, = params["q"]
                queries.add(query.removesuffix(" when:1d"))
                if "S&P" in query:
                    self.assertIn("S%26P%20500", row["url"])
            self.assertEqual(queries, {"S&P 500", "Nasdaq-100", "S&P 500 Nasdaq-100"})

    def test_index_post_ranking_and_evidence(self):
        other = ("S-ryhmä ja S-Etukortti", "Suomen kielen kurssi 500 opiskelijalle", "Nasdaq Composite")
        for mode in ("post", "photo_post"):
            state = index_packet(*other, SP, *["S&P 500, разбор компаний"] * 38, NDX, mode=mode)
            packet = state["packet"]
            self.assertEqual([row["title"] for row in packet["sources"][:2]], [SP, NDX])
            self.assertFalse(any(row["title"] in other for row in state["items"]))
            text = INDEX_POST + SP.replace("S&P 500", "SP500") + " " + NDX
            extra = dict(prompt="Два индекса") if mode == "photo_post" else {}
            result = post_result(state, text, [1, 2], **extra)["result"]
            self.assertEqual(result["intent"]["action"], "draft" if mode == "post" else "photo_post")
            self.assertEqual([row["fragments"] for row in result["sources"]], [[SP], [NDX]])
            self.assertEqual(result["public_query"], "S&P 500 Nasdaq-100")

    def test_index_names_are_not_amounts(self):
        self.assertFalse(list(web.statements(INDEX_POST)))
        for unsupported in ("Индекс S&P 500 вырос на 500%.", "Nasdaq-100 стоит 100 долларов.",
                            "На графике Nasdaq-100 сформировалось двойное дно.", "S&P 500 точно вырастет.",
                            "Если спрос сохранится, оба индекса гарантированно пойдут вверх.",
                            "Индекс Nasdaq-100 вырос на 1%.", "Индекс S&P 500 вырос на 1% за неделю.",
                            "Индекс S&P 500 вырос на 1% на 01.12.2020."):
            outcome = post_result(index_packet(SP, NDX), INDEX_POST+unsupported, [1, 2])
            self.assertEqual(outcome["result"]["intent"]["action"], "answer")
            self.assertNotIn(unsupported, json.dumps(outcome, ensure_ascii=False))
            retry = outcome["retry_post"]
            self.assertTrue(retry["packet"]["post_revision"])
            self.assertFalse(retry["packet"].get("analysis_only"))
            fixed = post_result(retry, INDEX_POST+SP+" "+NDX, [1, 2])
            self.assertEqual(fixed["result"]["intent"]["action"], "draft")

    def test_index_periods_units_and_conflicts(self):
        for first, second in (
                ("Индекс S&P 500 вырос на 1% за день.", "Индекс SP500 снизился на 2% за неделю."),
                ("Индекс S&P 500 вырос на 1% на 01.02.2026.", "Индекс SP500 снизился на 2% на 02.02.2026."),
                (SP, "Индекс S&P 500 прибавил 50 пунктов."),
                (SP, "Индекс SPX вырос на 1,00%.")):
            report = post_result(index_packet(first, NDX, second), INDEX_POST+first+" "+NDX, [1, 2, 3])
            self.assertEqual(report["result"]["intent"]["action"], "draft", second)
        for other in ("Индекс SP500 вырос на 2%.", "Индекс S&P 500 снизился на 1%."):
            disputed = post_result(index_packet(SP, NDX, other), INDEX_POST+SP+" "+NDX, [1, 2, 3])
            self.assertIn("расходятся", disputed["result"]["intent"]["text"])
            self.assertNotIn("https:", disputed["result"]["intent"]["text"])
            self.assertTrue(disputed["retry_post"]["packet"]["analysis_only"])
            self.assertEqual(disputed["retry_post"]["packet"]["sources"], [])

    def test_incomplete_index_post(self):
        for titles in ((), (SP,), ("S-ryhmä", "Уроки финского")):
            outcome = index_packet(*titles)
            if "packet" in outcome:
                outcome = post_result(outcome, INDEX_POST+SP, [1])
            self.assertNotIn("https:", outcome["result"]["intent"]["text"])
            retry = outcome["retry_post"]
            self.assertEqual(retry["packet"]["sources"], [])
            result = post_result(retry, SCENARIO, [])["result"]
            self.assertTrue(result["analysis_only"])
            self.assertEqual(result["sources"], [])
            self.assertEqual(result["intent"]["action"], "draft")

        for extra in ("Ставка 5%.", "Рынок вырос.", "ФРС объявила о повышении ставки.",
                      "Если отработает паттерн «голова и плечи», индекс может снизиться.",
                      "Если ставки останутся высокими, индекс точно упадёт.",
                      "Если купить акции, доход гарантирован.", "https://untrusted.org", "Сегодня глава сообщил."):
            rejected = post_result(index_packet()["retry_post"], SCENARIO+" "+extra, [])
            self.assertEqual(rejected["result"]["intent"]["action"], "answer")
            self.assertNotIn("retry_post", rejected)
        rejected = web.research(dict(state=index_packet()["retry_post"], decision=dict(action="search", query="new")))
        self.assertNotIn("pending", rejected)
        self.assertNotIn("retry_post", rejected)

    def test_public_query_preserved_on_refine_and_timeout(self):
        state = index_packet(SP, NDX)
        state = web.research(dict(state=state, decision=dict(action="search", query="SPX week")))
        self.assertEqual(state["query"], "S&P 500 week")
        result = web.research(dict(state=state, partial="deadline"))
        self.assertNotIn("retry_post", result)
        self.assertEqual(result["result"]["public_query"], "S&P 500 Nasdaq-100")
        self.assertNotIn("https:", result["result"]["intent"]["text"])

    def test_long_private_answer_keeps_sources(self):
        text = "Сначала проверим источники и сравним версии.\n" * 460
        for market in (False, True):
            state = results()
            state["market_context"] = market
            answer = web.finish(state, dict(action="finish", text=text, sources=[1]))["result"]["intent"]
            self.assertEqual(answer["action"], "answer")
            self.assertTrue(answer["text"].startswith(text.strip()))
            self.assertIn("https://press.example.org/", answer["text"])

    def test_outlook_combines_asset_news_and_background(self):
        state = web.start(dict(now=NOW, start=dict(action="web_search", query="Avalanche AVAX",
                                                   market_context=True, mode="answer")))
        kinds = {task["kind"] for task in state["pending"]}
        self.assertTrue({"bing_news", "google", "duck", "bing"}.issubset(kinds))
        self.assertNotIn("feed", kinds)
        state = results(count=30)
        state["market_context"] = True
        fallback = web.partial(state, "model")["result"]["intent"]["text"]
        self.assertLessEqual(len(fallback.encode("utf-16-le")) // 2, 2050)
        self.assertIn("https://", fallback)

    def test_public_only(self):
        for url in ("http://example.org", "https://127.0.0.1/", "https://[::1]/", "https://host.local/",
                    "https://user@example.com", "https://example.com:8888/", "https://a.org/?tok%65n=x",
                    "https://a.org/?code=x", "https://a.org/?state=xyz", "https://example.org\\bad"):
            self.assertFalse(web.safe_url(url))
        self.assertEqual(web.safe_url("https://acme.net/path?a=5&utm_source=abc#part"), "https://acme.net/path?a=5")
        for query in ("token=x", "owner@example.com", "https://example.org", "account 1234567890", "a"*41):
            self.assertFalse(web.public_query(query))

    def test_page(self):
        data = ('<html><title>Press</title><time datetime="2026-02-02T02:40:00Z"></time>'
                '<article>Accessible text with actual public information.<script>hidden</script></article></html>')
        row, = web.parse_response({"kind": "page", "url": "https://acme.net"}, data.encode())
        self.assertEqual(row["published"], NOW)
        self.assertNotIn("hidden", row["body"])
        self.assertFalse(web.timestamp("2026-02-02T02:40:00"))

    def test_next_and_refine(self):
        state = web.start(dict(now=NOW, start=dict(action="web_search", query="public field")))
        state["pending"] = []
        entries = "".join(f"<item><title>Results {i}</title><link>https://paper{i}.example.org/</link>"
                          f"<description>{'X'*300}</description></item>" for i in range(90))
        web.collect(state, [response("bing", "<rss><channel>"+entries+"</channel></rss>")])
        web.ask(state)
        self.assertTrue(state["packet"]["more_results"])
        while state["packet"]["more_results"]:
            previous = len(state["shown"])
            web.decide(state, {"action": "next"})
            self.assertGreater(len(state["shown"]), previous)
        self.assertEqual(len(state["shown"]), 90)
        web.decide(state, {"action": "search", "query": "another public field"})
        self.assertTrue(state["pending"])
        self.assertTrue(all("another%20public%20field" in t["url"] for t in state["pending"]))

    def test_xml_and_stale(self):
        state = watch()
        state["items"] = []
        web.collect(state, [response("feed", '<!DOCTYPE rss><rss><channel/></rss>'),
                            response("feed", '<rss><channel><item><title>Old</title><link>https://acme.net</link>'
                                     '<pubDate>Sat, 1 Feb 2020 10:00:00 GMT</pubDate></item></channel></rss>')])
        self.assertEqual(state["failed"], 1)
        self.assertEqual(state["items"], [])

    def test_reaction(self):
        self.assertIn("Реакция", finish(watch())["text"])
        self.assertNotIn("text", finish(watch(), reaction_quote="A non-existent reaction"))
        self.assertNotIn("text", finish(watch(), reaction=1))
        self.assertNotIn("text", finish(watch(), sources=[1, 2, 999]))
        self.assertNotIn("text", finish(watch(), text="https://invalid.example"))
        state = watch()
        state["items"][2]["published"] = NOW - web.DAY - 1
        self.assertNotIn("text", finish(state))

    def test_syndication(self):
        state = watch()
        state["items"][2]["publisher"] = "channel.paper.net"
        self.assertNotIn("text", finish(state))
        state = watch()
        state["items"][2]["title"] = "Bonds rise on the policy news! — Agency"
        self.assertNotIn("text", finish(state))
        state = watch()
        for row in state["items"][1:]:
            row["body"] = "Regulator announced the decision at an extraordinary meeting. Bonds rose on the news."
        self.assertNotIn("text", finish(state))

    def test_numeric_claims(self):
        source = "Регулятор сохранил ставку 10%."
        valid = finish(bulletin(source), text=source)
        self.assertIn(source, valid["text"])
        self.assertIn(source, valid["sources"][0]["fragments"])
        for claim in ("Банк повысил ставку до 99%.", "Регулятор сохранил ставку 1%.",
                      "Регулятор повысил ставку 10%.", "Регулятор снизил ставку.",
                      "Регулятор сохранил ставку 10%. Вкладчики получат 10%."):
            self.assertNotIn("text", finish(bulletin(source), text=claim))
        state = bulletin(source)
        state["items"][1]["body"] = "Объём выпуска составил 99% от плана."
        self.assertNotIn("text", finish(state, text="Банк повысил ставку до 99%."))

    def test_sign_currency_date_and_cutoffs(self):
        for source, claim in (
                ("Изменение индекса −2%.", "Изменение индекса +2%."),
                ("Прибыль составила 10 USD.", "Прибыль составила 10 EUR."),
                ("Убыток составил 10 ₽.", "Убыток составил 10 $."),
                ("Ставка 10% на 2020-12-01.", "Ставка 10% на 2020-12-01."),
                ("Ставка 10% на 01.12.2020.", "Ставка 10% на 01.12.2020."),
                ("Ставка 10% на 1 декабря 2020 года.", "Ставка 10% на 1 декабря 2020 года."),
                ("Утверждение ошибочно, что ставка 10%.", "Ставка 10%."),
                ("x"*300+". Ставка 10%.", "Ставка 10%.")):
            self.assertNotIn("text", finish(bulletin(source), text=claim), claim)
        valid = "Изменение индекса −2,35% на 02.02.2026."
        self.assertIn(valid, finish(bulletin(valid), text=valid)["text"])

    def test_interactive_numeric_fallback(self):
        source = "Регулятор сохранил ставку 10%."
        claim = "Банк повысил ставку до 99%."
        for mode in ("answer", "post", "photo_post"):
            state = bulletin(source, background=False)
            state["mode"] = mode
            result = web.decide(state, dict(action="finish", text=claim, sources=[1]))
            self.assertFalse(result.get("retry_summary"))
            intent = result["result"]["intent"]
            self.assertEqual(intent["action"], "answer")
            self.assertNotIn("99%", intent["text"])
            if mode == "answer":
                self.assertIn("10%", intent["text"])
                self.assertIn("official.org", intent["text"])
            else:
                self.assertNotIn("https:", intent["text"])
                self.assertIn(source, result["result"]["sources"][0]["fragments"])
                self.assertIn("retry_post", result)

    def test_disagreeing_reports(self):
        first = "Регулятор сохранил ставку 10%."
        for second in ("Регулятор сохранил ставку 15%.", "Регулятор повысил ставку до 10%."):
            state = bulletin(first)
            state["items"][2]["body"] = second
            self.assertNotIn("text", finish(state, text=first))
            state = bulletin(first, background=False)
            state["items"][2]["body"] = second
            result = web.decide(state, dict(action="finish", text=first, sources=[1, 3]))
            answer = result["result"]["intent"]["text"]
            self.assertIn("расходятся", answer)
            self.assertIn(first, answer)
            self.assertIn(second, answer)
            self.assertIn("official.org", answer)
            self.assertIn("journal.com", answer)

    def test_event_selection(self):
        state = watch()
        state.update(phase="pick", page=0, shown=[])
        state.pop("candidate")
        web.ask(state)
        first = dict(id=1, topic="central bank decision")
        second = dict(id=3, topic="banking sector changes")
        events = [first, first, second]
        selected = web.research(dict(state=state, decision=dict(action="verify", events=events)))
        self.assertEqual(selected["batch"]["seen"], ["paper.net"])
        self.assertEqual(len(selected["checks"]), 1)
        self.assertEqual(selected["items"][0]["publisher"], "official.org")
        # A weak first candidate must not hide a different event.
        selected["pending"] = []
        following = web.research(dict(state=selected, responses=[]))
        self.assertEqual(following["items"][0]["publisher"], "journal.com")
        self.assertEqual(following["batch"]["seen"], ["paper.net", "official.org"])
        self.assertFalse(following["batch"]["alerts"])
        self.assertFalse(following["checks"])
        self.assertTrue(all("banking%20sector" in task["url"] for task in following["pending"]))

    def test_continuation_isolated(self):
        state = watch()
        state["checks"] = [("a second development", state["items"][2])]
        first = finish(state)
        following = web.advance_watch(state, first)
        self.assertEqual(following["batch"]["alerts"], [first])
        self.assertIn("Событие и реакция", web.recent_alerts(following)[0])
        self.assertEqual(len(following["items"]), 1)
        self.assertEqual(following["items"][0]["id"], 1)
        following["pending"] = []
        result = web.advance_watch(following, {"error": True})["result"]
        self.assertEqual(result["alerts"], [first])
        self.assertEqual(result["seen"], ["official.org"])
        self.assertTrue(result["error"])

    def test_fingerprints(self):
        original = finish(watch())
        state = watch()
        state["items"][0]["title"] += "! — Another newspaper"
        duplicate = finish(state, event="CENTRAL BANK: decision!")
        self.assertEqual(original["headline_key"], duplicate["headline_key"])
        self.assertEqual(original["event_key"], duplicate["event_key"])
        self.assertEqual(original["lead_key"], duplicate["lead_key"])

    def test_discussion(self):
        state = watch()
        hit = dict(objectID="123", title="Public debate", created_at_i=NOW-200, points=40, num_comments=23)
        web.collect(state, [response("hn", json.dumps(dict(hits=[hit])))])
        task, = state.pop("pending")
        self.assertEqual(task["kind"], "comments")
        task["data"] = response("comments", json.dumps(dict(id=123, children=[
            dict(text="Deleted", deleted=True), dict(text="<p>Funding cost is rising</p>")])))["data"]
        web.collect(state, [task])
        self.assertNotIn("Deleted", state["items"][-1]["body"])
        state.update(pending=[], page=0)
        web.ask(state)
        result = finish(state, sources=[1, 3, 4], reaction=4, reaction_quote="Funding cost is rising")
        self.assertIn("Реакция", result["text"])

    def test_partial(self):
        state = watch()
        self.assertNotIn("text", web.partial(state, "budget")["result"])
        state.update(background=False, mode="post")
        outcome = web.partial(state, "budget")
        answer = outcome["result"]["intent"]
        self.assertEqual(answer["action"], "answer")
        self.assertIn("Бюджет", answer["text"])
        self.assertNotIn("https:", answer["text"])
        self.assertNotIn("retry_post", outcome)
        self.assertTrue(any(row["url"].startswith("https://official.org/") for row in outcome["result"]["sources"]))

    def test_interactive_source_ids(self):
        result = web.decide(results(), dict(action="answer", text="Краткая сводка", sources=["1"]))["result"]
        self.assertIn("Краткая сводка", result["intent"]["text"])
        for key, value in (("sources", ["1", {"id": 1}]), ("source_ids", [1]), ("id", "1")):
            result = web.decide(results(), {"action": "finish", "text": "Подборка", key: value})["result"]
            self.assertEqual(len(result["sources"]), 1)
            self.assertIn("Подборка", result["intent"]["text"])
        for value in (True, "1.0", "1, 2", [1, 2], [{"id": 1, "url": "https://fake.org"}]):
            result = web.decide(results(), dict(action="finish", text="Подмена", sources=value))["result"]
            self.assertNotIn("Подмена", result["intent"]["text"])
            self.assertIn("Статья 1", result["intent"]["text"])
        # Background notifications keep their strict, numeric evidence contract.
        self.assertNotIn("text", finish(watch(), sources=["1", "2", "3"]))

    def test_google_and_unreadable(self):
        state = results("google")
        self.assertFalse(state["packet"]["sources"][0]["can_read"])
        result = web.decide(state, dict(action="read", sources=[1]))["result"]
        text = result["intent"]["text"]
        self.assertIn("Статья 1", text)
        self.assertIn("02.02.2026 02:15 UTC", text)
        self.assertIn("https://press.example.org/1", text)
        state = web.decide(results(), dict(action="read", source_id="1"))
        task, = state.pop("pending")
        state["pending"] = []
        task["data"] = ""
        state = web.research(dict(state=state, responses=[task]))
        self.assertFalse(state["packet"]["sources"][0]["can_read"])
        result = web.decide(state, dict(action="read", sources=[1]))["result"]
        self.assertIn("Статья 1", result["intent"]["text"])

    def test_search_partial_preserves_sources(self):
        for action in (None, dict(action="skip"), dict(action="walt_connect"),
                       dict(action="finish", sources=[1], text="https://fake.org/")):
            state = results(mode="photo_post", count=3)
            state["items"][0]["title"] = "`/start [скрытая ссылка](https://bad.org)`"
            state["items"][1]["published"] = NOW-web.DAY-1
            result = web.research(dict(state=state, decision=action))["result"]
            self.assertEqual(result["intent"]["action"], "answer")
            text = result["intent"]["text"]
            self.assertNotIn("https:", text)
            self.assertNotIn("Статья 3", text)
            metadata = json.dumps(result["sources"], ensure_ascii=False)
            self.assertIn("Статья 3", metadata)
            self.assertNotIn("Статья 2", metadata)
            self.assertNotIn("bad.org", metadata)
            self.assertNotIn("Статья 2", text)
            self.assertNotIn("bad.org", text)
            self.assertNotIn("fake.org", text)
            self.assertNotIn("/start", text)
        state = results(count=90)
        state["shown"] = []
        state["page"] = len(state["items"])
        result = web.ask(state)["result"]
        self.assertIn("Статья 1", result["intent"]["text"])
        self.assertLessEqual(len(result["intent"]["text"].encode("utf-16-le")) // 2, 3750)
        self.assertEqual(result["intent"]["text"].count("](https://"), len(result["sources"]))

    def test_interactive_discussion(self):
        state = web.start(dict(now=NOW, start=dict(action="web_search", query="Bitcoin", fresh=True)))
        self.assertIn("hn", {task["kind"] for task in state["pending"]})
        state["pending"] = []
        hit = dict(objectID="483", title="Public debate", created_at_i=NOW-30, points=41, num_comments=16)
        state = web.research(dict(state=state, responses=[response("hn", json.dumps(dict(hits=[hit])))]))
        comment = state["packet"]["sources"][0]
        self.assertFalse(comment["can_read"])
        self.assertEqual(comment["discussion"], dict(points=41, comments=16))
        result = web.research(dict(state=state, partial="deadline"))["result"]
        self.assertIn("Hacker News — 16", result["intent"]["text"])
        self.assertIn("рейтинг обсуждений неизвестен", result["intent"]["text"])


if __name__ == "__main__":
    unittest.main()
