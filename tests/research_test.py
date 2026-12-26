"""Deterministic tests for the document reader and the evidence gate. No network."""
import base64
import json
from pathlib import Path
import sys
import unittest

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


class ResearchTest(unittest.TestCase):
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
            self.assertIn("10%", intent["text"])
            self.assertIn("official.org", intent["text"])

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
        answer = web.partial(state, "budget")["result"]["intent"]
        self.assertEqual(answer["action"], "answer")
        self.assertIn("Бюджет", answer["text"])
        self.assertIn("https://official.org/", answer["text"])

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
            self.assertIn("Статья 3", text)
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
