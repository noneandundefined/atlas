"""Read selected scheduled releases from the official BLS and BEA calendars."""

from datetime import datetime, timedelta, timezone
import re
from zoneinfo import ZoneInfo


BLS_CALENDAR_URL = "https://www.bls.gov/schedule/news_release/bls.ics"
BEA_CALENDAR_URL = "https://www.bea.gov/news/schedule/ics/online-calendar-subscription.ics"
BLS_RELEASES = "https://www.bls.gov/schedule/news_release/"
BEA_RELEASES = "https://www.bea.gov/news/schedule"
BLS_EVENTS = (
    ("Consumer Price Index", "Индекс потребительских цен США (CPI)", "cpi"),
    ("Producer Price Index", "Индекс цен производителей США (PPI)", "ppi"),
    ("The Employment Situation", "Рынок труда США (Employment Situation)", "empsit"),
    ("Employment Situation", "Рынок труда США (Employment Situation)", "empsit"),
    ("Job Openings and Labor Turnover Survey", "Вакансии США (JOLTS)", "jolts"),
    ("Employment Cost Index", "Индекс затрат на рабочую силу США (ECI)", "eci"),
)
BEA_EVENTS = (
    ("Gross Domestic Product", "ВВП США (GDP)", "gdp"),
    ("Personal Income and Outlays", "Доходы и расходы населения США (включая PCE)", "pce"),
)
UTC = timezone.utc
EASTERN_ZONES = {"America/New_York", "US/Eastern", "Eastern Standard Time", "Eastern Time"}
PROPERTY = re.compile(r"([A-Z0-9-]+)((?:;[^:\r\n]*)?):(.*)", re.I)
IDENTIFIER = re.compile(r"[A-Z0-9-]+")
ICS_TIME = re.compile(r"\d{8}T\d{6}Z?")
EVENT_FIELDS = {"SUMMARY", "DTSTART", "UID", "STATUS", "RRULE", "RDATE", "RECURRENCE-ID"}


def event_time(value, parameters):
    if not ICS_TIME.fullmatch(value):
        raise ValueError("Scheduled release time is missing")

    moment = datetime.strptime(value.rstrip("Z"), "%Y%m%dT%H%M%S")
    tzid = ""
    for parameter in parameters.split(";")[1:]:
        name, sep, item = parameter.partition("=")
        if not sep or (name.upper() == "VALUE" and item.upper() != "DATE-TIME"):
            raise ValueError("Unsupported date parameter")
        if name.upper() == "TZID":
            if tzid:
                raise ValueError("Duplicate time zone")
            tzid = item.strip('"')

    if value.endswith("Z") or tzid == "UTC":
        if value.endswith("Z") and tzid not in ("", "UTC"):
            raise ValueError("Conflicting time zones")
        return moment.replace(tzinfo=UTC)
    if tzid and tzid not in EASTERN_ZONES:
        raise ValueError("Unknown time zone")

    # The agencies publish their release schedule in Eastern Time.
    eastern = ZoneInfo("America/New_York")
    local = moment.replace(tzinfo=eastern)
    utc = local.astimezone(UTC)
    if utc.astimezone(eastern).replace(tzinfo=None) != moment or local.utcoffset() != local.replace(fold=1).utcoffset():
        raise ValueError("Invalid or ambiguous local time")
    return utc


def selected_event(record, allowed):
    if "SUMMARY" not in record:
        raise ValueError("Missing summary")
    title = " ".join(record["SUMMARY"][0].replace(r"\,", ",").split()).casefold()
    selection = next(((name, key) for prefix, name, key in allowed if
                      re.match(re.escape(prefix.casefold()) + r"(?:$|[\s,(:])", title)), None)
    if not selection:
        return None

    uid = record.get("UID", ("", ""))[0]
    status = record.get("STATUS", ("CONFIRMED", ""))[0].upper()
    if (not uid or len(uid) > 256 or status not in {"CONFIRMED", "TENTATIVE", "CANCELLED"} or
            {"RRULE", "RDATE", "RECURRENCE-ID"}.intersection(record)):
        raise ValueError("Incomplete or recurring release")
    if status == "CANCELLED":
        return uid, None
    if "DTSTART" not in record:
        raise ValueError("Missing start")

    name, key = selection
    return uid, (event_time(*record["DTSTART"]), name, key, status == "TENTATIVE")


def parse_calendar(raw, allowed):
    if not isinstance(raw, str) or not 1 <= len(raw) <= 262144 or "\x00" in raw:
        raise ValueError("Invalid response size")
    raw = re.sub(r"\r?\n[ \t]", "", raw.removeprefix("\ufeff")).strip()
    lines = raw.splitlines()
    if not lines or lines[0].upper() != "BEGIN:VCALENDAR" or lines[-1].upper() != "END:VCALENDAR":
        raise ValueError("Invalid calendar envelope")

    components = ["VCALENDAR"]
    record = {}
    events = {}
    for line in lines[1:-1]:
        match = PROPERTY.fullmatch(line)
        if not match or len(line) > 8192:
            raise ValueError("Invalid content line")
        key, parameters, value = match.groups()
        key = key.upper()
        if key == "BEGIN":
            value = value.upper()
            if parameters or not IDENTIFIER.fullmatch(value) or value == "VCALENDAR" or len(components) >= 5:
                raise ValueError("Invalid calendar component")
            if value == "VEVENT" and len(components) != 1:
                raise ValueError("Nested event")
            components.append(value)
        elif key == "END":
            value = value.upper()
            if parameters or len(components) == 1 or components.pop() != value:
                raise ValueError("Unbalanced calendar component")
            if value == "VEVENT":
                selected = selected_event(record, allowed)
                record.clear()
                if selected:
                    uid, event = selected
                    if uid in events and events[uid] != event:
                        raise ValueError("Conflicting event revisions")
                    events[uid] = event
        elif components == ["VCALENDAR", "VEVENT"] and key in EVENT_FIELDS:
            if key in record:
                raise ValueError("Duplicate event field")
            record[key] = (value, parameters)
    if len(components) != 1:
        raise ValueError("Incomplete calendar")
    return sorted(set(event for event in events.values() if event is not None))


def iso(moment):
    return moment.isoformat(timespec="seconds").replace("+00:00", "Z")


def calendar_result(raw, now, agency, source, allowed):
    at = datetime.fromtimestamp(now, UTC)
    begin = at - timedelta(hours=2)
    end = at + timedelta(hours=24)
    coverage = dict(begin=None, end=None, complete=False, source=agency,
                    events=sorted(set(key for _, _, key in allowed)))
    result = dict(source=source, status="unknown", window=dict(begin=iso(begin), end=iso(end)),
                  coverage=coverage, events=[])
    try:
        releases = parse_calendar(raw, allowed)
    except (ValueError, KeyError, OverflowError):
        return result
    if not releases:
        return result

    earliest, latest = releases[0][0], releases[-1][0]
    covered = earliest <= begin and latest >= end
    coverage.update(begin=iso(earliest), end=iso(latest), complete=covered)
    events = [(moment, name, key, tentative) for moment, name, key, tentative in releases if begin <= moment]
    result["events"] = [dict(name=name, starts_at=iso(moment), url=BLS_RELEASES + key + ".htm" if agency == "BLS"
                             else BEA_RELEASES, tentative=tentative) for moment, name, key, tentative in events[:5]]
    if any(moment <= end for moment, *_ in events):
        result["status"] = "near"
    elif covered:
        result["status"] = "clear"
    return result


def bls_calendar(raw, now):
    """Return bounded BLS evidence for two hours past and 24 hours ahead."""
    return calendar_result(raw, now, "BLS", BLS_CALENDAR_URL, BLS_EVENTS)


def bea_calendar(raw, now):
    """Return bounded BEA evidence for two hours past and 24 hours ahead."""
    return calendar_result(raw, now, "BEA", BEA_CALENDAR_URL, BEA_EVENTS)
