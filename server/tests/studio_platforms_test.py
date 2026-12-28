"""Contract tests at the network boundary. No real credentials or HTTPS calls."""
from dataclasses import replace
from hashlib import sha256
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs

from studio.platforms import (Failure, Grant, IG, Package, Publisher, RU, SCOPES, TT, YT,
                              https, import_metrics, pending_snapshots)


MEDIA = b"\0\0\0\x18ftypisom" + bytes(range(128))
HASH = sha256(MEDIA).hexdigest()


def fixture(name):
    p = Package(name, "Проверка", "Учебная симуляция", "inbox" if name == "tiktok" else "public",
                HASH, 1, "a" * 64, "b" * 64, "89765", 100, 16, True, False)
    grant = Grant(name, p.account, p.scope, frozenset(SCOPES[name]), 1000, "fake-grant", True, True)
    return p, grant


def ok(data=None, code=200, **headers):
    return code, headers, json.dumps(data or {}).encode()


class Fixture:
    def __init__(self, replies):
        self.replies = list(replies)
        self.calls = []
        self.reserved = set()
        self.waits = []
        self.allowed = True

    def transport(self, method, url, headers, data):
        assert "fake-grant" not in url
        self.calls.append((method, url, headers, data))
        return self.replies.pop(0)

    def reserve(self, digest):
        if digest in self.reserved:
            return False
        self.reserved.add(digest)
        return True

    def publisher(self, p, grant):
        return Publisher(p, grant, self.reserve, lambda digest: self.allowed and digest == p.digest,
                         transport=self.transport, clock=lambda: 400, sleep=self.waits.append)


class StudioPlatformsTest(unittest.TestCase):
    def test_youtube_resume_and_verify(self):
        p, grant = fixture("youtube")
        url = YT + "/upload/youtube/v3/videos?upload_id=test"
        row = dict(id="a12", snippet=dict(channelId=p.account), status=dict(privacyStatus="public", uploadStatus="processed"),
                   processingDetails=dict(processingStatus="succeeded"), statistics=dict(viewCount="71"))
        f = Fixture([ok(dict(items=[dict(id=p.account)])), ok(location=url), ok(code=503),
                     ok(code=308, range="bytes=0-63"), ok(dict(id="a12"), code=201),
                     ok(dict(items=[row])), ok(dict(items=[row]))])
        client = f.publisher(p, grant)
        receipt = client.publish(MEDIA)
        self.assertEqual((receipt.state, receipt.external_id), ("published", "a12"))
        self.assertEqual(client.metrics(), {"views": 71})
        self.assertEqual(f.calls[1][0], "POST")
        self.assertEqual(json.loads(f.calls[1][3])["status"], dict(privacyStatus="public",
                                                                  selfDeclaredMadeForKids=False, containsSyntheticMedia=True))
        self.assertEqual(f.calls[3][2]["Content-Range"], f"bytes */{len(MEDIA)}")
        self.assertEqual(f.calls[4][3], MEDIA[64:])
        self.assertEqual(f.waits, [2])
        self.assertEqual(f.publisher(p, grant).publish(MEDIA).reason, "already_reserved")
        self.assertEqual(len(f.calls), 7)
        self.assertNotIn(grant.token, repr(grant) + repr(receipt))

    def test_instagram_and_partial_delivery(self):
        p, grant = fixture("instagram")
        grant = replace(grant, permissions=grant.permissions | {"instagram_manage_insights"})
        media = dict(id="333", owner={"id": p.account}, media_product_type="REELS")
        f = Fixture([ok(dict(id=p.account, username="demo")), ok({"data": [{"quota_usage": 4}]}),
                     ok(dict(id="222")), ok(dict(success=True)), ok({"status_code": "IN_PROGRESS"}),
                     ok({"status_code": "FINISHED"}), ok(dict(id="333")), ok(media), ok(media), ok({"data": []})])
        client = f.publisher(p, grant)
        first = client.publish(MEDIA)
        self.assertEqual(first.state, "published")
        self.assertEqual(client.metrics(), {})
        self.assertEqual(f.calls[2][1], IG + "/" + p.account + "/media")
        self.assertEqual(parse_qs(f.calls[2][3].decode())["caption"], [p.description])
        self.assertEqual(f.calls[3][1], RU + "/222")
        self.assertEqual(f.calls[3][3], MEDIA)
        self.assertEqual(f.waits, [60])
        self.assertEqual(f.calls[6][1], IG + "/" + p.account + "/media_publish")
        disconnected, _ = fixture("tiktok")
        second = f.publisher(disconnected, None).publish(MEDIA)
        self.assertEqual((first.state, second.state), ("published", "needs_manual_finish"))
        self.assertEqual(len(f.calls), 10)

    def test_inbox_is_manual_only(self):
        p, grant = fixture("tiktok")
        inbox = dict(publish_id="v_inbox~123", upload_url="https://open-upload.tiktokapis.com/video/?upload_id=1")
        f = Fixture([ok(dict(data=inbox, error=dict(code="ok"))), (201, {}, b""),
                     ok(dict(data=dict(status="SEND_TO_USER_INBOX")))])
        self.assertEqual(f.publisher(p, replace(grant, drafts_allowed=False)).publish(MEDIA).reason, "export_only")
        receipt = f.publisher(p, grant).publish(MEDIA)
        self.assertEqual((receipt.state, receipt.reason), ("needs_manual_finish", "inbox"))
        self.assertEqual(f.calls[0][1], TT + "/inbox/video/init/")
        self.assertNotIn("Authorization", f.calls[1][2])
        self.assertEqual(f.calls[1][3], MEDIA)
        self.assertEqual(f.calls[2][1], TT + "/status/fetch/")

    def test_closed_on_untrusted_session_or_ambiguous_write(self):
        p, grant = fixture("youtube")
        for endpoint in ("https://attacker.invalid/upload/youtube/v3/videos",
                         "https://www.googleapis.com@attacker.invalid/upload/youtube/v3/videos",
                         "https://graph.facebook.com/upload/youtube/v3/videos"):
            f = Fixture([ok(dict(items=[dict(id=p.account)])), ok(location=endpoint)])
            self.assertEqual(f.publisher(p, grant).publish(MEDIA).reason, "invalid_endpoint")
            self.assertEqual(len(f.calls), 2)
        f = Fixture([ok(dict(items=[dict(id=p.account)])), ok(code=502)])
        self.assertEqual(f.publisher(p, grant).publish(MEDIA).state, "unknown")
        self.assertEqual(len(f.calls), 2)
        with patch.dict(os.environ, {"EXTERNAL_WRITES": "false"}), self.assertRaises(Failure):
            https("POST", YT, {}, b"")

    def test_scope_revocation_and_errors(self):
        p, grant = fixture("youtube")
        for code, reason in [(401, "expired"), (403, "permissions"), (429, "rate_limit")]:
            f = Fixture([ok(code=code, **{"retry-after": "15"})])
            receipt = f.publisher(p, grant).publish(MEDIA)
            self.assertEqual((receipt.state, receipt.reason, receipt.retry_after), ("failed", reason, 15))
        f = Fixture([])
        self.assertEqual(f.publisher(p, replace(grant, expires_at=400)).publish(MEDIA).reason, "expired")
        self.assertEqual(f.publisher(p, replace(grant, scope=HASH)).publish(MEDIA).reason, "disconnected")
        self.assertEqual(f.publisher(p, replace(grant, permissions=set())).publish(MEDIA).reason, "permissions")
        self.assertEqual(f.publisher(p, grant).publish(MEDIA + b"x").reason, "changed_media")
        self.assertEqual(f.publisher(replace(p, release_at=401), grant).publish(MEDIA).reason, "policy")
        f.allowed = False
        self.assertEqual(f.publisher(p, grant).publish(MEDIA).state, "revoked")
        self.assertEqual(f.calls, [])
        for key, value in (("policy", HASH), ("description", "Другой текст"), ("account", "123"), ("version", 2),
                           ("release_at", 130), ("visibility", "private"), ("synthetic", False)):
            self.assertNotEqual(p.digest, replace(p, **{key: value}).digest)

    def test_exports(self):
        with TemporaryDirectory() as root:
            for name in SCOPES:
                p, _ = fixture(name)
                self.assertEqual(p.export(MEDIA, root).state, "exported")
                self.assertEqual((Path(root) / p.digest / "video.mp4").read_bytes(), MEDIA)
                self.assertEqual((Path(root) / p.digest / "caption.txt").read_text().strip(), p.description)
                with self.assertRaises(ValueError):
                    p.export(MEDIA + b"bad", root)

    def test_metric_import(self):
        columns = "platform,version,observed_utc,sample_size,metric,value\n"
        options = dict(platform="youtube", version=3, duration=16, published_at=10, now=1000)
        row = "youtube,3,200,30,retention_15s,1260\n"
        self.assertTrue(import_metrics(columns + row, **options)[0]["small_sample"])
        for invalid in [row + row, row.replace("15s", "18s"), row.replace("1260", "12000"), row.replace("200", "1001"),
                        row.replace("1260", "=1+2"), row.replace(",3,", ",4,")]:
            with self.assertRaises(ValueError):
                import_metrics(columns + invalid, **options)
        with self.assertRaises(ValueError):
            import_metrics(columns + row.replace("youtube", "telegram"), **{**options, "platform": "telegram"})
        self.assertEqual(pending_snapshots(100, 100 + 72 * 3600, (24,)), (72,))


if __name__ == "__main__":
    unittest.main()
