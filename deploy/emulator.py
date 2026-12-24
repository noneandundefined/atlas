"""Deterministic HTTP fixtures. The container has no route to the Internet."""
import itertools
import json
import office_fixture
import channel_fixture
import market_fixture
import walt_fixture
import os
import re
from email.parser import BytesParser
from email.policy import default
import signal
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def project_review(text):
    """Stateless test model. Only the server marks which evidence is new."""
    context = json.loads(text)
    if context["review_version"] != 1 or not isinstance(context["allow_question"], bool):
        raise ValueError("review format")

    facts = context["facts"]
    goal = next((fact["label"] for fact in facts if fact["id"] == "goal"), "")
    if "REVIEW_SKIP" in goal:
        return {"kind": "skip"}
    if "REVIEW_BAD" in goal:
        return {"kind": "question", "evidence": "unknown", "question": "Как проверить результат?"}

    # Keep one representative change per source, in the order sent by the worker.
    changes = {}
    for fact in facts:
        if fact["fresh"] is True:
            changes.setdefault(fact["id"].partition(":")[0], fact)

    def excerpt(fact):
        plain = re.sub(r"[^\w %,—-]", " ", fact["label"])
        return " ".join(plain.split())[:110].strip()

    proposals = {
        "feedback": ("Собрать прототип по отзыву", "Проверим, решает ли изменение проблему читателя.",
                     "Есть пример до и после изменения и способ сравнить оба варианта."),
        "answer": ("Подготовить пробный вариант с учётом ответа", "Проверим выбранный подход на малом примере.",
                   "Готов один пример и список проверок по твоему уточнению."),
        "work": ("Проверить следующий шаг по задаче", "Выявим, что мешает сдать результат.",
                 "Указаны недостающие данные и проверяемое условие завершения."),
        "experiment": ("Проверить воспроизводимость опыта", "Отделим эффект изменения от случайного результата.",
                       "Условия повторного теста совпадают, отличия записаны."),
        "post": ("Проверить материал", "Снизим риск ошибки в публикации.",
                 "Для каждого числа указан источник или отмечено отсутствие данных."),
        "lesson": ("Проверить урок на примере", "Найдём непонятные шаги.",
                   "К упражнению есть решение и объяснение типичной ошибки."),
        "failures": ("Разобрать причины ошибок", "Снизим риск повторного сбоя.",
                     "Есть воспроизводимый пример ошибки и проверка исправления."),
        "usage": ("Оценить частое действие", "Поймём, стоит ли его автоматизировать.",
                  "Измерены время одного выполнения и частота повторов."),
        "measure": ("Подготовить проверку результата", "Уточним, как измерять прогресс.",
                    "Есть исходный замер и способ сравнения с целью."),
        "plan": ("Разбить пункт плана на шаги", "Можно будет отдельно проверить первый результат.",
                 "Первый шаг описан вместе со способом его проверки."),
    }
    if "work" in changes and context["allow_question"] and "В работе" in changes["work"]["label"]:
        fact = changes["work"]
        title = excerpt({"label": fact["label"].partition(" · ")[0]})
        return {"kind": "question", "evidence": fact["id"],
                "question": f"Что мешает завершить задачу «{title}» — не хватает данных или нужно проверить результат?"}
    for key, (title, benefit, done) in proposals.items():
        if key in changes:
            fact = changes[key]
            return {"kind": "task", "evidence": fact["id"], "title": f"{title} «{excerpt(fact)}»",
                    "benefit": benefit, "done": done, "minutes": 30}
    if "goal" in changes and context["allow_question"]:
        return {"kind": "question", "evidence": "goal",
                "question": f"На каком примере сначала проверим цель «{excerpt(changes['goal'])}» и для кого он нужен?"}
    if "goal" in changes:
        return {"kind": "task", "evidence": "goal", "title": f"Подготовить пример для цели «{excerpt(changes['goal'])}»",
                "benefit": "Проверим на одном примере, что нужно для первого результата.",
                "done": "Есть пример и способ сопоставить его с целью.", "minutes": 25}
    return {"kind": "skip"}


class Emulator(BaseHTTPRequestHandler):
    uploads = {}
    message_ids = itertools.count(800001)

    def log_message(self, *_):
        pass

    def reply(self, body, status=200):
        data = json.dumps(body).encode()
        self.send_response(status)
        if status == 429:
            self.send_header("Retry-After", "1")
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path.startswith("/walt/"):
            return walt_fixture.handle(self, None)
        if self.path.startswith("/market/api/v3/"):
            return market_fixture.handle(self)
        if self.path.startswith("/channel/feed/"):
            return channel_fixture.source(self)
        if self.path.startswith("/office/"):
            return office_fixture.handle(self, {})
        if self.path.startswith("/file/"):
            key = self.path[6:]
            if key not in self.uploads:
                return self.reply({"ok": False}, 404)
            if key == "slow":
                time.sleep(3)
            data = self.uploads[key]
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data)
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        self.reply({"ok": True})

    def do_POST(self):
        size = int(self.headers.get("Content-Length", 0))
        upload = os.getenv("ATLAS_TEST_UPLOADS") == "1" and re.fullmatch(r"/fixtures/([A-Za-z0-9_-]{1,64})", self.path)
        send = self.path in ("/sendPhoto", "/sendDocument", "/channel/sendPhoto")
        if not 0 < size <= (6 << 20 if upload or send else 512 << 10):
            return self.reply({}, 413)
        data = self.rfile.read(size)
        if self.path.startswith("/walt/"):
            return walt_fixture.handle(self, data)
        if self.path == "/multipart":
            return self.reply({"ok": b'filename="attachment.bin"' in data and b'payload_json' in data})
        try:
            if upload and len(self.uploads) < 32:
                self.uploads[upload[1]] = data
                return self.reply({"ok": True})
            if self.path == "/channel/sendPhoto":
                return channel_fixture.photo(self, data)
            if send:
                header = "Content-Type: "+self.headers["Content-Type"]+"\r\n\r\n"
                parts = BytesParser(policy=default).parsebytes(header.encode()+data)
                items = {p.get_param("name", header="content-disposition"): p for p in parts.iter_parts()}
                if "payload_json" in items:
                    body = json.loads(items["payload_json"].get_payload(decode=True))
                else:
                    body = {"caption": items["caption"].get_payload(decode=True).decode(),
                            "chat_id": int(items["chat_id"].get_payload(decode=True)),
                            "local_id": next(self.message_ids)}
                    if "reply_markup" in items:
                        json.loads(items["reply_markup"].get_payload(decode=True))
                field = "photo" if self.path == "/sendPhoto" else "document"
                part = items[field]
                data = part.get_payload(decode=True)
                name = part.get_filename()
                valid = (name == "atlas.png" and data.startswith(b"\x89PNG")) if field == "photo" else (
                    (name == "atlas.pdf" and data.startswith(b"%PDF-")) or
                    (name in ("atlas.docx", "atlas.xlsx") and data.startswith(b"PK\x03\x04")))
                if not valid or not body["caption"] or body["chat_id"] <= 0:
                    return self.reply({"ok": False}, 400)
                return self.reply({"ok": True, "result": {"message_id": body["local_id"]}})
            body = json.loads(data)
            self.handle_request(body)
        except (BrokenPipeError, ConnectionResetError):
            pass
        except (KeyError, ValueError, TypeError):
            self.reply({"ok": False}, 400)

    do_PATCH = do_PUT = do_POST

    def handle_request(self, body):
        if self.path.startswith("/channel/"):
            return channel_fixture.handle(self, body)
        if self.path.startswith("/office/"):
            return office_fixture.handle(self, body)
        if self.path == "/getFile":
            key = body["file_id"]
            if key not in self.uploads:
                return self.reply({"ok": False}, 404)
            return self.reply({"ok": True, "result": {"file_path": key, "file_size": len(self.uploads[key])}})
        if self.path in ("/mcp", "/mcp/legacy", "/mcp/changed", "/mcp/loop", "/mcp/second"):
            if self.headers.get("MCP-Protocol-Version") != "2025-11-25":
                return self.reply({}, 400)
            method = body["method"]
            if method == "notifications/initialized":
                return self.reply({}, 202)
            schema = {"type": "object", "properties": {"text": {"type": "string"}},
                      "required": ["text"], "additionalProperties": False}
            if method == "initialize":
                result = {"protocolVersion": "2025-11-25", "capabilities": {"tools": {}},
                          "serverInfo": {"name": "local", "version": "1"}}
                if self.path == "/mcp/legacy":
                    result["protocolVersion"] = "invalid"
            elif method == "tools/list":
                if not body["params"].get("cursor") or self.path == "/mcp/loop":
                    result = {"tools": [{"name": "hidden", "inputSchema": schema}], "nextCursor": "next"}
                elif body["params"]["cursor"] == "next":
                    output = {} if self.path == "/mcp/changed" else schema
                    result = {"tools": [{"name": "repeat", "inputSchema": schema, "outputSchema": output}]}
                else:
                    return self.reply({}, 400)
            elif method == "tools/call" and body["params"]["name"] == "repeat":
                result = {"structuredContent": body["params"]["arguments"], "content": [], "isError": False}
            else:
                return self.reply({}, 400)
            return self.reply({"jsonrpc": "2.0", "id": body["id"], "result": result})
        if self.path in ("/sendMessage", "/answerCallbackQuery"):
            if self.path == "/sendMessage":
                assert body["chat_id"] > 0 and body["text"]
            if "local_id" not in body:
                result = True if self.path == "/answerCallbackQuery" else {"message_id": next(self.message_ids)}
                return self.reply({"ok": True, "result": result})
            return self.reply({"ok": True, "result": {"message_id": body["local_id"]}})
        if self.path in ("/sendRichMessageDraft", "/sendMessageDraft"):
            if self.path == "/sendRichMessageDraft":
                if body.get("message_thread_id") == 77:
                    return self.reply({"ok": False}, 400)
                assert "<tg-thinking>" in body["rich_message"]["html"]
            assert body["draft_id"] and (body.get("can_stop") or body.get("text"))
            return self.reply({"ok": True, "result": True})

        if self.path.endswith("/messages"):
            assert self.headers["anthropic-version"] == "2023-06-01"
            key = self.headers["x-api-key"]
        elif "Content" in self.path:
            key = self.headers["x-goog-api-key"]
        else:
            key = self.headers.get("Authorization", "").removeprefix("Bearer ")
        if key != "atlas-local-fixture":
            return self.reply({"error": "unauthorized"}, 401)
        if self.path == "/models":
            if body["name"] not in ("OpenAI", "DeepSeek", "Gemini"):
                return self.reply({"error": "no_catalog"}, 404)
            return self.reply({"models": ["demo-" + body["name"].lower(), "demo-fast", "demo-long"]})

        history = []
        system = body.get("system", "")
        model = body.get("model")
        stream = body.get("stream")
        if self.path.endswith("/chat/completions"):
            history = body["messages"][:-1]
            if history and history[0]["role"] == "system":
                system = history[0]["content"]
            text = body["messages"][-1]["content"]
            assert body["messages"][-1]["role"] == "user"
            complete = lambda value: {"choices": [{"message": {"content": value}}]}
            delta = lambda chunk: {"choices": [{"delta": {"content": chunk}}]}
            done = "[DONE]"
        elif self.path.endswith("/responses"):
            system = body.get("instructions", "")
            text = body["input"]
            if isinstance(text, list):
                history = text[:-1]
                text = text[-1]["content"]
            assert body["store"] is False
            complete = lambda value: {"output": [{"type": "message", "content": [{"text": value}]}]}
            delta = lambda chunk: {"type": "response.output_text.delta", "delta": chunk}
            done = '{"type":"response.completed"}'
        elif self.path.endswith("/messages"):
            history = body["messages"][:-1]
            text = body["messages"][-1]["content"]
            assert body["max_tokens"] > 0
            complete = lambda value: {"content": [{"type": "text", "text": value}]}
            delta = lambda chunk: {"type": "content_block_delta", "delta": {"text": chunk}}
            done = '{"type":"message_stop"}'
        elif "/models/" in self.path:
            if "systemInstruction" in body:
                system = body["systemInstruction"]["parts"][0]["text"]
            history = body["contents"][:-1]
            text = body["contents"][-1]["parts"][0]["text"]
            model = self.path.split("/models/")[1].split(":")[0]
            stream = ":streamGenerateContent" in self.path
            delta = lambda chunk: {"candidates": [{"content": {"parts": [{"text": chunk}]}}]}
            complete = delta
            done = None
        elif self.path.endswith("/generate"):
            text = body.get("prompt", body.get("question"))
            complete = lambda value: {"answer": value, "alternate": value}
            delta = lambda chunk: {"delta": chunk}
            done = "[DONE]"
        else:
            return self.reply({"error": "no_route"}, 404)

        errors = {"bad-key": 401, "no-access": 403, "unknown": 404, "quota": 429,
                  "wrong-address": 400, "offline": 503}
        if model in errors:
            return self.reply({"error": "fixture"}, errors[model])
        if model == "malformed":
            return self.reply({"unexpected": True})

        review = None
        if isinstance(system, str) and system.startswith("PROJECT_REVIEW_V1\n"):
            expected = [{"role": "system", "content": system}] if self.path.endswith("/chat/completions") else []
            if body.get("tools") or history != expected or body.get("history"):
                return self.reply({"error": "unexpected_review_context"}, 400)
            review = json.dumps(project_review(text), ensure_ascii=False, separators=(",", ":"))

        if body.get("tools") and model == "my/chat-v1":
            assert not stream and len(history) == 1 and history[0]["role"] == "system"
            options = {tool["function"]["name"] for tool in body["tools"]}
            assert "remote" not in options and "echo" in options
            name = "remote" if text == "unavailable" else "echo"
            args = {} if text == "missing" else {"text": text}
            if text in ("typed", "invalid-type"):
                name = "lesson"
                assert name in options
                if text == "invalid-type":
                    args["count"] = "two"
            call = {"type": "function", "function": {"name": name, "arguments": json.dumps(args)}}
            return self.reply({"choices": [{"message": {"tool_calls": [call]}}],
                               "usage": {"prompt_tokens": 25, "completion_tokens": 11}})
        if not stream and text == "ping":
            assert "tools" not in body and not history
            reply = complete("pong")
            reply["atlas_tools"] = model == "my/chat-v1" and self.path.endswith("/chat/completions")
            if model != "whole-response":
                reply["atlas_streaming"] = model != "no-stream"
            return self.reply(reply)
        if stream and model == "no-stream":
            return self.reply({"error": "streaming_not_supported"}, 400)
        if not stream or model == "whole-response":
            return self.reply(complete(review or "Ответ целиком"))
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        answer = ("Привет! Это ответ локального эмулятора Atlas." if text == "Привет"
                  else "Деморежим. Получил сообщение и проверил локальный поток.")
        if review:
            answer = review
        elif text.startswith("Atlas signal v1."):
            answer = "costs"
        if text == "Проверка памяти":
            context = json.dumps(history, ensure_ascii=False)
            present = "memory-fixture" in context and "short-fixture" in context
            answer = "Контекст найден" if present else "Контекст отсутствует"
        chunks = [answer[:2], answer[2:10], answer[10:]]
        for index, chunk in enumerate(chunks):
            event = delta(chunk)
            if index == 2 and done is None:
                event["candidates"][0]["finishReason"] = "STOP"
            line = ("data: " + json.dumps(event, ensure_ascii=False) + "\r\n\r\n").encode()
            split = next((i + 1 for i, b in enumerate(line) if b >= 192), 1)
            if index == 0 and text == "Медленно":
                for _ in range(100):
                    time.sleep(0.08)
                    self.wfile.write(b": keepalive\n\n")
                    self.wfile.flush()
            self.wfile.write(line[:split])
            self.wfile.flush()
            time.sleep(0.18)
            self.wfile.write(line[split:] + (("data: " + done + "\n\n").encode() if index == 2 and done else b""))
            self.wfile.flush()


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: exit(0))
    ThreadingHTTPServer(("0.0.0.0", 8090), Emulator).serve_forever()
