"""Offline RSS fixtures for the three official central-bank feeds."""
from html import escape
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import feeds


FED = "https://www.federalreserve.gov/newsevents/pressreleases/bcreg20261209a.htm"
ECB = "https://www.ecb.europa.eu/press/pr/date/2026/html/ecb.pr261209_1~a1b2c3.en.html"
CBR = "https://www.cbr.ru/press/event/?id=33086"
DATE = "Wed, 09 Dec 2026 22:00:00 +0300"


def item(url, title, description=None, date=DATE):
    detail = "" if description is None else f"<description>{escape(description)}</description>"
    return (f"<item><title>{escape(title)}</title><link>{escape(url)}</link>"
            f"<pubDate>{date}</pubDate>{detail}</item>")


def source(address, *entries, index=1):
    return dict(id=index, address=address, kind="rss", snapshot_time="2026-12-10T00:00:00+00:00",
                data="<rss><channel>" + "".join(entries) + "</channel></rss>")


def collect(*sources):
    return feeds.parse(sources)["collection"]


class OfficialFeedsTest(unittest.TestCase):
    def test_long_headlines_are_evidence_without_repetition_or_truncation(self):
        fed_title = ("Federal Reserve Board requests comments on a proposed rule regarding reporting "
                     "and disclosure requirements for banking organizations " + "A" * 142 + " 42.375%")
        ecb_title = "ECB publishes a report on developments in the European banking sector and financial stability"
        result = collect(source(feeds.FED_ALL_RSS, item(FED, fed_title, fed_title)),
                         source(feeds.ECB_RSS, item(ECB, ecb_title), index=2))
        self.assertEqual(result["failed"], [])
        self.assertEqual(len(result["items"]), 2)
        for row, url, title in zip(result["items"], [FED, ECB], [fed_title, ecb_title]):
            self.assertEqual(row["fact"], title)
            self.assertLessEqual(len(row["title"]), 88)
            self.assertEqual(row["url"], url)
            self.assertEqual(row["event"], url)
            self.assertEqual(row["published"], "2026-12-09T19:00:00+00:00")

    def test_ecb_alternate_path_keeps_the_same_article_identity(self):
        alt = ECB.replace(".eu/press/", ".eu//press/")
        result = collect(source(feeds.ECB_RSS, item(alt, "ECB report"),
                                item(alt.replace("//press/", "///press/"), "Extra slash"),
                                item(alt.replace("//press/", "//external.example/"), "Other path"),
                                item(alt + "?utm_source=test", "Tracking")))
        row, = result["items"]
        self.assertEqual((row["url"], row["event"]), (ECB, ECB))

    def test_ecb_speech_can_cite_a_pdf_using_only_the_rss_headline(self):
        speech = "https://www.ecb.europa.eu//press/key/date/2026/html/ecb.sp261221_1~0123456abc.en.pdf"
        result = collect(source(feeds.ECB_RSS, item(speech, "ECB speech"),
                                item(speech.replace("/key/", "/other/"), "Other PDF"),
                                item(speech + ".html.pdf", "Other file")))
        row, = result["items"]
        self.assertEqual(row["fact"], "ECB speech")
        self.assertEqual(row["url"], speech.replace(".eu//", ".eu/"))

    def test_cbr_event_query_is_the_identity(self):
        links = [CBR, CBR.replace("33086", "33112"), CBR.replace("33086", "33110")]
        result = collect(source(feeds.CBR_RSS, *(item(url, "Материал Банка России") for url in links)))
        self.assertEqual([row["url"] for row in result["items"]], links)
        self.assertEqual([row["event"] for row in result["items"]], links)
        self.assertEqual({row["fact"] for row in result["items"]}, {"Материал Банка России"})

    def test_original_short_title_and_separate_description(self):
        result = collect(source(feeds.ECB_RSS, item(ECB, "ECB report", "A separate statement.")))
        row, = result["items"]
        self.assertEqual((row["title"], row["fact"]), ("ECB report", "A separate statement."))

    def test_official_link_cannot_select_another_source(self):
        for address, url, wrong_path in (
            (feeds.FED_ALL_RSS, FED, ECB),
            (feeds.ECB_RSS, ECB, "https://www.ecb.europa.eu/press/../private/page.html"),
            (feeds.CBR_RSS, CBR, "https://www.cbr.ru/press/other/?id=33086"),
        ):
            for bad in (wrong_path, url.replace("https:", "http:"), url.replace("www.", "other."),
                        url.replace("www.", "attacker@www."), url + "#fragment", url + "?extra=1"):
                with self.subTest(address=address, bad=bad):
                    self.assertEqual(collect(source(address, item(bad, "Title", "Detail"))),
                                     {"items": [], "failed": [1]})
        for value in ("", "0", "33-086", "٣٣٠٨٦", "1&id=2", "1&token=secret", "1%26query", "12345678901"):
            self.assertFalse(collect(source(feeds.CBR_RSS, item(CBR.replace("33086", value), "Title")))["items"])

    def test_normal_feed_rules_and_text_checks_are_unchanged(self):
        for address in ("https://news.example.org/feed", feeds.FED_ALL_RSS + "?other=1",
                        feeds.ECB_RSS.replace("press.xml", "other.xml"), feeds.CBR_RSS + "/"):
            result = collect(source(address, item(FED, "x" * 89, "Fact"), item(ECB, "Headline only"),
                                    item(CBR, "Title", "Fact")))
            self.assertEqual(result, {"items": [], "failed": [1]})
        rows = [item(ECB, text) for text in ("", "x" * 441, "<script>", "https://elsewhere.example", "@channel")]
        rows += [item(ECB, "Title", "<b>forged</b>"), item(ECB, "Title", date="09 Dec 2026 19:00:00")]
        rows.append(item(ECB, "x" * 440))
        result = collect(source(feeds.ECB_RSS, *rows))
        self.assertEqual([row["fact"] for row in result["items"]], ["x" * 440])

    def test_same_fomc_release_uses_specialised_reader_once(self):
        url = "https://www.federalreserve.gov/newsevents/pressreleases/monetary20261209a.htm"
        release = item(url, feeds.FED_TITLE, feeds.FED_TITLE)
        press = source(feeds.FED_ALL_RSS, release, item(FED, "Other announcement"))
        rates = source(feeds.FED_RSS, release, index=2)
        self.assertEqual([row["url"] for row in collect(press)["items"]], [url, FED])
        for result in (collect(press, rates), collect(rates, press)):
            self.assertEqual(result["failed"], [])
            self.assertEqual(result["statement"]["address"], url)
            self.assertEqual([row["url"] for row in result["items"]], [FED])


if __name__ == "__main__":
    unittest.main()
