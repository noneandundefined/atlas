"""Closed local receiver. It never uses credentials or contacts an upstream."""
from email.parser import BytesParser
from email.policy import default
from http.server import BaseHTTPRequestHandler, HTTPServer
from itertools import count
import json
from urllib.parse import parse_qs

CHANNEL = -1001234567890
sequence = count(1001)
containers = set()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def send(self, value, code=200):
        body = json.dumps(value).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def telegram(self, data):
        if self.path == "/botfixture/sendMessage":
            fields = json.loads(data)
            text = fields["text"]
            entities = fields.get("entities", [])
            assert "caption_entities" not in fields
        elif self.path in ("/botfixture/sendDocument", "/botfixture/sendPhoto"):
            header = ("Content-Type: " + self.headers["content-type"] + "\r\n\r\n").encode()
            msg = BytesParser(policy=default).parsebytes(header + data)
            fields = {p.get_param("name", header="content-disposition"): p.get_payload(decode=True)
                      for p in msg.iter_parts()}
            assert fields["document" if self.path.endswith("Document") else "photo"]
            text = fields["caption"].decode()
            entities = json.loads(fields.get("caption_entities", b"[]"))
            assert "entities" not in fields
        else:
            raise ValueError()
        assert int(fields["chat_id"]) == CHANNEL and text and "parse_mode" not in fields
        encoded = text.encode("utf-16-le")
        links = [(encoded[2*e["offset"]:2*(e["offset"]+e["length"])].decode("utf-16-le"), e["url"])
                 for e in entities if e["type"] == "text_link"]
        if links and self.path.endswith("sendMessage"):
            assert fields["link_preview_options"] == {"is_disabled": True}
        if text.startswith("📌 Подборка материалов"):
            assert links == [("📊 Полный отчёт", "https://example.org/report?first=1&last=2"),
                             ("Показатели рынка", "https://example.org/market")]
            assert "https://" not in text
        if text.startswith("📌 Демо. Когда меняются условия?"):
            # Reject the delivery if the client lost styles, shifted an emoji or
            # included formatting controls in visible content.
            assert "<b>" not in text and "blockquote" not in text
            assert "https://" not in text and links
            assert links[0][1].startswith("https://fixture.invalid/rates/")
            if len(links) == 1:
                assert links[0][0] == "Читать источник"
            else:
                assert links[0][0] == "Источник 1" and links[1] == ("📈 Подробный разбор", "https://example.org/atlas")
            runs = [(e["type"], encoded[2*e["offset"]:2*(e["offset"]+e["length"])].decode("utf-16-le"))
                    for e in entities]
            assert ("bold", "📌 Демо. Когда меняются условия?") in runs
            assert ("bold", "правила действуют с сегодняшнего дня") in runs
            assert ("underline", "разные даты") in runs
            assert ("bold", "Участники.") in runs
            assert any(k == "italic" and v.startswith("Новость уже вышла.") for k, v in runs)
            assert any(k == "blockquote" and v.startswith("■ Срок.") and v.endswith("Кого оно касается.")
                       for k, v in runs)
        if text == "fixture:timeout-after-send":
            self.close_connection = True
            return
        if text == "fixture:forbidden":
            return self.send({"ok": False}, 403)
        self.send({"ok": True, "result": {"message_id": next(sequence), "chat": {"id": CHANNEL}}})

    def do_POST(self):
        try:
            size = int(self.headers["content-length"])
            assert 0 < size < 12 * 1024 * 1024
            data = self.rfile.read(size)
            if self.path.startswith("/botfixture/"):
                return self.telegram(data)
            assert self.headers["authorization"] == "Bearer fixture"
            fields = parse_qs(data.decode("ascii"), strict_parsing=True)
            if self.path == "/v1.0/me/threads":
                assert fields["media_type"] == ["TEXT"] and len(fields["text"][0].encode()) <= 500
                item = str(next(sequence))
                containers.add(item)
                return self.send({"id": item})
            if self.path == "/v1.0/me/threads_publish":
                containers.remove(fields["creation_id"][0])
                return self.send({"id": str(next(sequence))})
            raise ValueError()
        except (KeyError, ValueError, TypeError, AssertionError):
            self.send({"error": "invalid"}, 400)


if __name__ == "__main__":
    HTTPServer(("0.0.0.0", 8101), Handler).serve_forever()
