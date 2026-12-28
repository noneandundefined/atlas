import sys
import unittest
from datetime import datetime
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from market_calendar import BEA_CALENDAR_URL, BLS_CALENDAR_URL, bea_calendar, bls_calendar


def epoch(at):
    return int(datetime.fromisoformat(at.replace("Z", "+00:00")).timestamp())


def event(uid, summary, start, parameter="", *extras):
    return "\r\n".join(("BEGIN:VEVENT", "UID:" + uid, "SUMMARY:" + summary,
                        "DTSTART" + parameter + ":" + start, *extras, "END:VEVENT"))


def calendar(*events):
    return "\r\n".join(("BEGIN:VCALENDAR", "VERSION:2.0", *events, "END:VCALENDAR", ""))


NOW = epoch("2026-07-14T12:00:00Z")
UNRELATED = event("holiday", "Independence Day", "20260703", ";VALUE=DATE")
PAST_BLS = event("old", "Employment Situation for June 2026", "20260702T083000", ";TZID=America/New_York")
FUTURE_BLS = event("ppi", "Producer Price Index for July 2026", "20260812T083000", ";TZID=America/New_York")
NEAR_BLS = event("cpi", "Consumer Price Index for June 2026", "20260714T083000", ";TZID=America/New_York")
PAST_BEA = event("gdp-1", r"Gross Domestic Product\, 1st Quarter 2026", "20260625T123000Z")
FUTURE_BEA = event("gdp-2", r"Gross Domestic Product\, 2nd Quarter 2026", "20260730T123000Z")
NEAR_BEA = event("pce", "Personal Income and Outlays\\, June\r\n  2026", "20260714T123000Z", ";VALUE=DATE-TIME")


class MarketCalendarTest(unittest.TestCase):
    def test_bls_summaries_and_eastern_daylight_time(self):
        result = bls_calendar(calendar(FUTURE_BLS, UNRELATED, NEAR_BLS, PAST_BLS), NOW)
        self.assertEqual(result["source"], BLS_CALENDAR_URL)
        self.assertEqual(result["status"], "near")
        self.assertTrue(result["coverage"]["complete"])
        self.assertEqual(result["coverage"]["events"], ["cpi", "eci", "empsit", "jolts", "ppi"])
        self.assertEqual(result["window"], dict(begin="2026-07-14T10:00:00Z", end="2026-07-15T12:00:00Z"))
        item = result["events"][0]
        self.assertIn("CPI", item["name"])
        self.assertEqual(item["starts_at"], "2026-07-14T12:30:00Z")
        self.assertEqual(item["url"], "https://www.bls.gov/schedule/news_release/cpi.htm")

    def test_bea_utc_and_folded_subject(self):
        result = bea_calendar(calendar(PAST_BEA, NEAR_BEA, FUTURE_BEA), NOW)
        self.assertEqual(result["source"], BEA_CALENDAR_URL)
        self.assertEqual(result["status"], "near")
        self.assertEqual(result["coverage"]["events"], ["gdp", "pce"])
        self.assertIn("PCE", result["events"][0]["name"])
        self.assertEqual(result["events"][0]["starts_at"], "2026-07-14T12:30:00Z")
        self.assertEqual(result["events"][0]["url"], "https://www.bea.gov/news/schedule")
        self.assertEqual(bea_calendar(calendar(PAST_BEA, FUTURE_BEA), NOW)["status"], "clear")

    def test_partial_coverage_and_no_events_are_unknown(self):
        for raw in ("", "<html>Access Denied</html>", calendar(UNRELATED), calendar(PAST_BLS),
                    calendar(FUTURE_BLS), calendar(NEAR_BLS)[:-15], "A" * 300000):
            with self.subTest(fixture=raw[:64]):
                self.assertEqual(bls_calendar(raw, NOW)["status"], "unknown")
        result = bls_calendar(calendar(NEAR_BLS), NOW)
        self.assertEqual(result["status"], "near")
        self.assertFalse(result["coverage"]["complete"])

    def test_conflicting_unverifiable_and_cancelled_events(self):
        for candidate in (
                NEAR_BLS.replace("America/New_York", "Mars/Olympus"),
                NEAR_BLS.replace("20260714T083000", "20260714"),
                NEAR_BLS.replace("END:VEVENT", "RRULE:FREQ=DAILY\r\nEND:VEVENT"),
                NEAR_BLS.replace("20260714T083000", "20260308T023000"),
                NEAR_BLS.replace("20260714T083000", "20261101T013000"),
                NEAR_BLS + "\r\n" + NEAR_BLS.replace("20260714T083000", "20260714T093000")):
            self.assertEqual(bls_calendar(calendar(PAST_BLS, candidate, FUTURE_BLS), NOW)["status"], "unknown")
        cancelled = NEAR_BLS.replace("END:VEVENT", "STATUS:CANCELLED\r\nEND:VEVENT")
        self.assertEqual(bls_calendar(calendar(PAST_BLS, cancelled, FUTURE_BLS), NOW)["status"], "clear")
        tentative = NEAR_BLS.replace("END:VEVENT", "STATUS:TENTATIVE\r\nEND:VEVENT")
        self.assertTrue(bls_calendar(calendar(PAST_BLS, tentative, FUTURE_BLS), NOW)["events"][0]["tentative"])

    def test_recent_release_and_winter_time(self):
        winter = "2026-01-09T15:00:00Z"
        expired = winter.replace("15:00", "15:31")
        event_ = event("nfp", "The Employment Situation", "20260109T083000", ";TZID=Eastern Standard Time")
        self.assertEqual(bls_calendar(calendar(event_), epoch(winter))["events"][0]["starts_at"],
                         "2026-01-09T13:30:00Z")
        self.assertEqual(bls_calendar(calendar(event_), epoch(winter))["status"], "near")
        self.assertEqual(bls_calendar(calendar(event_), epoch(expired))["status"], "unknown")


if __name__ == "__main__":
    unittest.main()
