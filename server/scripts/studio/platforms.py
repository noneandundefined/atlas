"""Publisher adapters for the trusted dispatcher. Never imported by the renderer.

The host provides a scoped grant and two durable callbacks, reserve(digest)
and authorized(digest). No credentials, upload URLs or API error bodies are
serialized into a package, receipt or log.
"""
from dataclasses import asdict, dataclass, field
from hashlib import sha256
from io import StringIO
import csv
import ipaddress
import json
import os
from pathlib import Path
import re
import socket
import time
from urllib.parse import urlencode, urlsplit


YT = "https://www.googleapis.com"
IG = "https://graph.facebook.com/v27.0"
RU = "https://rupload.facebook.com/ig-api-upload/v27.0"
TT = "https://open.tiktokapis.com/v2/post/publish"
SCOPES = {
    "youtube": {YT + "/auth/youtube.upload", YT + "/auth/youtube.readonly"},
    "instagram": {"instagram_basic", "instagram_content_publish", "pages_read_engagement"},
    "tiktok": {"video.upload"},
}
VISIBILITY = {"youtube": {"private", "unlisted", "public"}, "instagram": {"public"}, "tiktok": {"inbox"}}
ALLOWED_HOSTS = {"www.googleapis.com", "youtube.googleapis.com", "graph.facebook.com", "rupload.facebook.com",
                 "open.tiktokapis.com", "open-upload.tiktokapis.com"}
ID = re.compile(r"[A-Za-z0-9_~.-]{1,128}")
HEX = re.compile(r"[a-f0-9]{64}")


def canonical(value):
    return json.dumps(value, ensure_ascii=False, allow_nan=False, sort_keys=True, separators=(",", ":")).encode()


@dataclass(frozen=True)
class Package:
    platform: str
    title: str
    description: str
    visibility: str
    sha256: str
    version: int
    scope: str  # Hash of bot, owner, topic, project and profile revision.
    policy: str  # Hash of policy, verified sources, rights and cover.
    account: str
    release_at: int  # UTC epoch seconds, 0 for immediate.
    duration: int
    synthetic: bool
    made_for_kids: bool
    v: int = 1

    def __post_init__(self):
        if (self.v != 1 or self.visibility not in VISIBILITY.get(self.platform, ())
                or not ID.fullmatch(self.account) or self.account in (".", "..")
                or self.platform == "instagram" and not re.fullmatch(r"[1-9][0-9]{0,31}", self.account)
                or not all(HEX.fullmatch(x) for x in (self.sha256, self.scope, self.policy))
                or type(self.version) is not int or self.version < 1
                or type(self.release_at) is not int or self.release_at < 0
                or type(self.duration) is not int or not 3 <= self.duration <= 180
                or type(self.synthetic) is not bool or type(self.made_for_kids) is not bool
                or not self.title.strip() or len(self.title) > 100 or not self.description.strip()
                or len(self.description) > 2048 or len(self.description.encode()) > 5000
                or any(c in self.title + self.description for c in "<>\x00")
                or self.platform == "instagram" and (self.description.count("#") > 30 or "@" in self.description)):
            raise ValueError("invalid_package")

    @property
    def digest(self):
        return sha256(canonical(asdict(self))).hexdigest()

    def matches(self, media):
        return (type(media) is bytes and 32 <= len(media) <= 45_000_000 and media[4:8] == b"ftyp"
                and sha256(media).hexdigest() == self.sha256)

    def export(self, media, root):
        """Create a fresh local bundle under a trusted private export directory."""
        if not self.matches(media):
            raise ValueError("changed_media")
        dest = Path(root) / self.digest
        dest.mkdir(mode=0o700)
        (dest / "video.mp4").write_bytes(media)
        (dest / "caption.txt").write_text(self.description + "\n", encoding="utf-8")
        (dest / "title.txt").write_text(self.title + "\n", encoding="utf-8")
        return Receipt("exported", self.digest)


@dataclass(frozen=True)
class Grant:
    platform: str
    account: str
    scope: str
    permissions: frozenset
    expires_at: int
    token: str = field(repr=False)
    resumable_upload: bool = False  # Professional account with Facebook Login for Business.
    drafts_allowed: bool = False  # TikTok app with an approved inbox integration.


@dataclass(frozen=True)
class Receipt:
    state: str
    package: str
    external_id: str = ""
    reason: str = ""
    retry_after: int = 0


class Failure(Exception):
    def __init__(self, reason, retry_after=0):
        super().__init__(reason)
        self.reason = reason
        self.retry_after = retry_after


def validate_url(url):
    parts = urlsplit(url)
    if (parts.scheme != "https" or parts.netloc not in ALLOWED_HOSTS or parts.fragment
            or "\\" in url or any(not 33 <= ord(c) <= 126 for c in url) or len(url) > 4096):
        raise Failure("invalid_endpoint")
    return parts


def https(method, url, headers, body):
    """Bounded libcurl request with fixed origins and no proxy, redirects or logs."""
    if method != "GET" and (os.getenv("EXTERNAL_WRITES") != "true" or
                            os.getenv("PUBLISH_MODE") not in {"approval", "auto"}):
        raise Failure("policy")
    try:
        import pycurl
    except ImportError:
        raise Failure("client_unavailable") from None
    validate_url(url)
    output = bytearray()
    received = {}

    def write(chunk):
        if len(output) + len(chunk) > 256 * 1024:
            return 0
        output.extend(chunk)
        return len(chunk)

    def open_socket(_purpose, address):
        family, kind, protocol, target = address
        if family != socket.AF_INET or not ipaddress.ip_address(target[0]).is_global:
            return -1
        return socket.socket(family, kind, protocol)

    def header(line):
        name, _, value = line.partition(b":")
        if name.lower() in (b"range", b"location", b"retry-after"):
            try:
                received[name.decode().lower()] = value.strip().decode("ascii")
            except UnicodeError:
                return 0
        return len(line)

    client = pycurl.Curl()
    try:
        client.setopt(pycurl.URL, url)
        client.setopt(pycurl.PROXY, "")
        client.setopt(pycurl.FOLLOWLOCATION, False)
        client.setopt(pycurl.IPRESOLVE, pycurl.IPRESOLVE_V4)
        client.setopt(pycurl.OPENSOCKETFUNCTION, open_socket)
        client.setopt(pycurl.CONNECTTIMEOUT, 5)
        client.setopt(pycurl.TIMEOUT, 90)
        client.setopt(pycurl.HTTPHEADER, [k + ": " + v for k, v in headers.items()])
        client.setopt(pycurl.WRITEFUNCTION, write)
        client.setopt(pycurl.HEADERFUNCTION, header)
        if method != "GET":
            client.setopt(pycurl.POSTFIELDS, body)
        client.setopt(pycurl.CUSTOMREQUEST, method)
        client.perform()
        return client.getinfo(pycurl.RESPONSE_CODE), received, bytes(output)
    except (pycurl.error, ValueError, UnicodeError):
        raise Failure("transport") from None
    finally:
        client.close()


def identifier(value):
    if not isinstance(value, str) or not ID.fullmatch(value) or value in (".", ".."):
        raise Failure("invalid_receipt")
    return value


class Publisher:
    """One approved package per instance. The host owns the durable release state."""

    def __init__(self, package, grant, reserve, authorized, *, transport=https, clock=time.time, sleep=time.sleep):
        self.package = package
        self.grant = grant
        self.reserve = reserve
        self.authorized = authorized
        self.transport = transport
        self.clock = clock
        self.sleep = sleep
        self.external_id = ""
        self.dispatched = False

    def capability(self):
        p, grant = self.package, self.grant
        if not grant or (grant.platform, grant.account, grant.scope) != (p.platform, p.account, p.scope):
            return "disconnected"
        if grant.expires_at <= self.clock() or not re.fullmatch(r"[!-~]{1,8192}", grant.token):
            return "expired"
        if not SCOPES[p.platform] <= grant.permissions:
            return "permissions"
        if p.platform == "instagram" and not grant.resumable_upload:
            return "export_only"
        if p.platform == "tiktok" and not grant.drafts_allowed:
            return "export_only"
        return "available"

    def check(self, write):
        state = self.capability()
        if state != "available":
            raise Failure(state)
        if not self.authorized(self.package.digest):
            raise Failure("revoked")
        if write and (self.clock() < self.package.release_at or
                      self.transport is https and (os.getenv("EXTERNAL_WRITES") != "true" or
                                                  os.getenv("PUBLISH_MODE") not in {"approval", "auto"})):
            raise Failure("policy")

    def call(self, method, url, data=None, *, extra=None, token="Bearer", accept=(200,), read=False):
        write = method != "GET" and not read
        self.check(write)
        validate_url(url)
        headers = dict(extra or {})
        if token:
            headers["Authorization"] = token + " " + self.grant.token
        if isinstance(data, dict):
            headers["Content-Type"] = "application/json; charset=UTF-8"
            data = canonical(data)
        if write:
            self.dispatched = True
        code, response, raw = self.transport(method, url, headers, data or b"")
        if code not in accept:
            retry = response.get("retry-after", "")
            delay = min(int(retry), 86400) if re.fullmatch(r"[0-9]{1,8}", retry) else 0
            reason = {401: "expired", 403: "permissions", 429: "rate_limit"}.get(code)
            raise Failure(reason or ("transport" if code >= 500 else "api_rejected"), delay)
        body = json.loads(raw) if raw else {}
        if not isinstance(body, dict):
            raise Failure("invalid_receipt")
        error = body.get("error")
        if error and (not isinstance(error, dict) or error.get("code") != "ok"):
            raise Failure("api_rejected")
        return body, response, code

    def result(self, state, reason="", delay=0):
        return Receipt(state, self.package.digest, self.external_id, reason, delay)

    def publish(self, media):
        if not self.package.matches(media):
            return self.result("revoked", "changed_media")
        try:
            self.check(True)
            if self.dispatched or not self.reserve(self.package.digest):
                return self.result("revoked", "already_reserved")
            return {"youtube": self.youtube, "instagram": self.instagram, "tiktok": self.tiktok}[self.package.platform](media)
        except Failure as err:
            if self.dispatched and (self.external_id or err.reason in {"invalid_receipt", "transport"}):
                return self.result("unknown", err.reason, err.retry_after)
            if err.reason in {"disconnected", "export_only"}:
                return self.result("needs_manual_finish", err.reason)
            if err.reason in {"revoked", "policy"}:
                return self.result("revoked", err.reason)
            return self.result("failed", err.reason, err.retry_after)
        except (ValueError, KeyError, TypeError, IndexError, AttributeError, RecursionError):
            return self.result("unknown" if self.dispatched else "failed", "invalid_receipt")

    def youtube(self, media):
        p = self.package
        channels, _, _ = self.call("GET", YT + "/youtube/v3/channels?part=id&mine=true")
        if [item["id"] for item in channels["items"]] != [p.account]:
            raise Failure("wrong_account")
        metadata = dict(snippet=dict(title=p.title, description=p.description),
                        status=dict(privacyStatus=p.visibility, containsSyntheticMedia=p.synthetic,
                                    selfDeclaredMadeForKids=p.made_for_kids))
        total = len(media)
        _, response, _ = self.call(
            "POST", YT + "/upload/youtube/v3/videos?uploadType=resumable&part=snippet,status&notifySubscribers=false",
            metadata, extra={"X-Upload-Content-Length": str(total), "X-Upload-Content-Type": "video/mp4"})
        session = response["location"]
        parts = validate_url(session)
        if parts.netloc not in {"www.googleapis.com", "youtube.googleapis.com"} or parts.path != "/upload/youtube/v3/videos":
            raise Failure("invalid_endpoint")
        offset = 0
        interruptions = 0
        while offset < total:
            last = min(offset + 8 * 1024 * 1024, total) - 1
            probed = False
            try:
                result, headers, status = self.call(
                    "PUT", session, media[offset:last + 1], accept=(200, 201, 308),
                    extra={"Content-Type": "video/mp4", "Content-Range": f"bytes {offset}-{last}/{total}"})
            except Failure as err:
                if err.reason != "transport" or interruptions >= 2:
                    raise
                interruptions += 1
                self.sleep(2 ** interruptions)
                probed = True
                result, headers, status = self.call("PUT", session, accept=(200, 201, 308),
                                                    extra={"Content-Range": f"bytes */{total}"})
            if status != 308:
                self.external_id = identifier(result["id"])
                return self.reconcile()
            match = re.fullmatch(r"bytes=0-([0-9]+)", headers.get("range", ""))
            next_offset = int(match[1]) + 1 if match else 0
            if probed and offset == next_offset and (match or "range" not in headers):
                continue
            if not offset < next_offset <= last + 1:
                raise Failure("invalid_receipt")
            offset = next_offset
        return self.result("unknown", "missing_id")

    def instagram(self, media):
        base = IG + "/" + self.package.account
        # IG User and content_publishing_limit both require an IG professional
        # account. The Facebook Login variant does not expose account_type.
        account, _, _ = self.call("GET", base + "?fields=id,username")
        if account["id"] != self.package.account or not account["username"]:
            raise Failure("wrong_account")
        limits, _, _ = self.call("GET", base + "/content_publishing_limit?fields=quota_usage,rate_limit_settings")
        quota = limits["data"][0]
        maximum = quota.get("rate_limit_settings", quota.get("config", {})).get("quota_total", 50)
        if not 0 <= quota["quota_usage"] < min(100, maximum):
            raise Failure("rate_limit")
        form = {"Content-Type": "application/x-www-form-urlencoded"}
        request = urlencode(dict(media_type="REELS", upload_type="resumable", caption=self.package.description,
                                 share_to_feed="false")).encode()
        result, _, _ = self.call("POST", base + "/media", request, extra=form)
        container = identifier(result["id"])
        upload, _, _ = self.call("POST", RU + "/" + container, media, token="OAuth",
                                  extra={"offset": "0", "file_size": str(len(media)), "Content-Type": "video/mp4"})
        if upload.get("success") is not True:
            raise Failure("invalid_receipt")
        for attempt in range(5):
            if attempt:
                self.sleep(60)
            info, _, _ = self.call("GET", IG + "/" + container + "?fields=status_code")
            if info["status_code"] == "FINISHED":
                break
            if info["status_code"] != "IN_PROGRESS":
                raise Failure("container_not_ready")
        else:
            return self.result("failed", "container_timeout")
        result, _, _ = self.call("POST", base + "/media_publish", urlencode({"creation_id": container}).encode(),
                                 extra=form)
        self.external_id = identifier(result["id"])
        return self.reconcile()

    def tiktok(self, media):
        size = len(media)
        source = dict(source="FILE_UPLOAD", video_size=size, chunk_size=size, total_chunk_count=1)
        reply, _, _ = self.call("POST", TT + "/inbox/video/init/", {"source_info": source})
        self.external_id = identifier(reply["data"]["publish_id"])
        upload = reply["data"]["upload_url"]
        parts = validate_url(upload)
        if parts.netloc != "open-upload.tiktokapis.com" or parts.path != "/video/":
            raise Failure("invalid_endpoint")
        self.call("PUT", upload, media, token=None, accept=(201,),
                  extra={"Content-Type": "video/mp4", "Content-Range": f"bytes 0-{size - 1}/{size}"})
        return self.reconcile()

    def reconcile(self):
        p = self.package
        ref = identifier(self.external_id)
        if p.platform == "youtube":
            info, _, _ = self.call("GET", YT + "/youtube/v3/videos?part=snippet,status,processingDetails&id=" + ref)
            row = info["items"][0]
            if (row["id"] == ref and row["snippet"]["channelId"] == p.account
                    and row["status"]["privacyStatus"] == p.visibility
                    and row["processingDetails"]["processingStatus"] == "succeeded"
                    and row["status"]["uploadStatus"] == "processed"):
                return self.result("published" if p.visibility == "public" else "needs_manual_finish", p.visibility)
        elif p.platform == "instagram":
            info, _, _ = self.call("GET", IG + "/" + ref + "?fields=id,owner,media_product_type")
            if info["id"] == ref and info["owner"]["id"] == p.account and info["media_product_type"] == "REELS":
                return self.result("published")
        else:
            info, _, _ = self.call("POST", TT + "/status/fetch/", {"publish_id": ref}, read=True)
            if info["data"]["status"] == "SEND_TO_USER_INBOX":
                return self.result("needs_manual_finish", "inbox")
        return self.result("unknown", "check_processing")

    def metrics(self):
        """Only available metrics are returned. Absence is not a zero count."""
        ref = identifier(self.external_id)
        self.check(False)
        if self.package.platform == "youtube":
            body, _, _ = self.call("GET", YT + "/youtube/v3/videos?part=snippet,statistics&id=" + ref)
            for item in body.get("items", []):
                if item["id"] == ref and item["snippet"]["channelId"] == self.package.account:
                    value = item["statistics"].get("viewCount")
                    if isinstance(value, str) and re.fullmatch("[0-9]{1,19}", value):
                        return {"views": int(value)}
        if self.package.platform == "instagram" and "instagram_manage_insights" in self.grant.permissions:
            if self.reconcile().state != "published":
                return {}
            body, _, _ = self.call("GET", IG + "/" + ref + "/insights?metric=views,saved")
            return {item["name"]: item["values"][0]["value"] for item in body.get("data", [])
                    if item.get("name") in {"views", "saved"} and item.get("values")
                    and type(item["values"][0].get("value")) is int and item["values"][0]["value"] >= 0}
        return {}


SNAPSHOTS = (24, 72, 168)
METRICS = {
    "views": "view_count", "completions": "completed_views", "mean_ms": "average_watch_milliseconds",
    "replays": "repeat_views", "saved": "save_count",
}


def import_metrics(table, *, platform, version, published_at, duration, now):
    """Validate one published release's snapshots without disclosing any free text."""
    if (platform not in {*SCOPES, "telegram"} or type(version) is not int or version <= 0
            or not 0 < published_at <= now or not 1 <= duration <= 180 or len(table) > 32768):
        raise ValueError("invalid_scope")
    reader = csv.DictReader(StringIO(table, newline=""), strict=True)
    if reader.fieldnames != ["platform", "version", "observed_utc", "sample_size", "metric", "value"]:
        raise ValueError("invalid_columns")
    seen = set()
    snapshots = []
    for row in reader:
        if (len(snapshots) >= 256 or None in row or (row["platform"], row["version"]) != (platform, str(version))
                or not all(re.fullmatch("[0-9]{1,14}", row[k] or "") for k in ("observed_utc", "sample_size", "value"))):
            raise ValueError("invalid_record")
        observed, sample, value = (int(row[k]) for k in ("observed_utc", "sample_size", "value"))
        name = row["metric"] or ""
        key = (observed, name)
        if not published_at <= observed <= now or key in seen:
            raise ValueError("invalid_snapshot")
        seen.add(key)
        retention = re.fullmatch("retention_([1-9][0-9]{0,2})s", name)
        if retention:
            if platform == "telegram" or int(retention[1]) > duration or value > 10000 or not sample:
                raise ValueError("invalid_retention")
            definition = "fraction_still_watching_basis_points"
        elif name not in METRICS or (name == "completions" and value > sample):
            raise ValueError("invalid_metric")
        else:
            definition = METRICS[name]
        snapshots.append(dict(platform=platform, version=version, observed_utc=observed, sample_size=sample,
                              metric=name, value=value, definition=definition, source="csv", small_sample=sample < 100))
    if not snapshots:
        raise ValueError("empty_table")
    return snapshots


def pending_snapshots(published_at, now, recorded_hours=()):
    return tuple(hours for hours in SNAPSHOTS if hours not in recorded_hours and now >= published_at + 3600 * hours)
