"""Deterministic HTTP fixtures. The container has no route to the Internet."""
import itertools
import hashlib
from urllib.parse import parse_qs
import base64
import struct
import zlib
import json
import office_fixture
import channel_fixture
import market_fixture
import walt_fixture
import research_fixture
import os
import re
from email.parser import BytesParser
from email.policy import default
import signal
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def image_fixture(edit):
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))
    pixel = b"\x38\x38\x38" if edit else b"\x15\x62\xd5"
    pixels = (b"\x00" + pixel * 256) * 256
    data = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">2I5B", 256, 256, 8, 2, 0, 0, 0))
    return base64.b64encode(data + chunk(b"IDAT", zlib.compress(pixels)) + chunk(b"IEND", b"")).decode()


def lesson_fixture(topic):
    if "Облигации" in topic:
        goal = "Научись отличать купон от возврата долга."
        quiz = [("Кто занимает деньги?", "эмитент", "Выпуская облигацию, эмитент получает деньги в долг."),
                ("Как называют процентную выплату?", "купон", "Предприятие платит держателям купон."),
                ("Что возвращают при погашении по номиналу?", "номинал", "Проверь условия погашения. В нашем примере вернут номинал.")]
        error = "Купон сам по себе не гарантирует прибыль."
    else:
        goal = "Научись объяснять, как модель продолжает текст."
        quiz = [("Что предсказывает модель?", "следующий токен", "По контексту модель предсказывает следующий токен."),
                ("Что изменится при замене начала фразы?", "контекст", "Допиши слово в начале. Оно меняет контекст."),
                ("Как проверить утверждение?", "найти источник", "Попробуй найти источник и сравни с ним утверждение.")]
        error = "Уверенный тон ответа не доказывает его истинность."
    parts = [{"title": "Цель", "body": goal}]
    for i, (question, answer, sentence) in enumerate(quiz):
        if i == 2:
            parts.append({"title": "Типичная ошибка", "body": error})
        choices = ["шрифт", "цвет", "громкость"]
        choices[i] = answer
        parts.append({"title": ["Как это устроено", "Пример", "Проверь себя"][i], "body": sentence,
                      "quiz": {"question": question, "choices": choices, "correct": i, "reason": sentence}})
    if "ошибочный ответ" in topic:
        parts[1]["quiz"]["correct"] = 2
    return {"sections": parts}


def assistant_fixture(text, history, system):
    """Fixed test completions only. The worker never imports these examples."""
    assert "sole owner" in system and "investment blog" in system and "walt_orders" in system
    assert not any(key in system for key in ("420000000000001", "channel_id", "owner_id", "secret_ref",
                                             "base_url", "access_token", "endpoint", "account_id"))
    facts = json.loads(system.rsplit("Current verified facts: ", 1)[1])
    assert set(facts["wallet"]) == {"connected", "strong_signals_enabled"}
    assert set(facts["channel"]) == {"connected", "mode", "paused", "awaiting_post"}
    assert "editorial_profile" not in facts and facts["services"]["enabled_models"] > 0
    first = next(msg for msg in history if msg.get("role") == "user")
    notes = json.loads(first.get("content") or first["parts"][0]["text"])["owner_notes"]
    assert notes["project"] and isinstance(notes["editorial_profile"], dict)
    assert isinstance(notes["recent_dialog"], list)
    assert not any(msg["role"] in ("assistant", "model") for msg in history)
    examples = {
        "как канал подключить": "channel_connect", "как подключить канал?": "channel_connect",
        "подключить канал": "channel_connect", "подключи канал": "channel_connect",
        "предлагаю связать с тобой ленту моего блога": "channel_connect",
        "отключи канал": "channel_disconnect", "что с каналом?": "channel_status",
        "согласовывай публикации со мной": "channel_approval", "только черновики": "channel_draft",
        "проверь новости рынка": "news", "не предлагай посты": "channel_pause",
        "возобнови подбор постов": "channel_resume",
        "дай сигнал": "walt_signal", "включи сигналы": "walt_signals_on",
        "получить сигнал": "walt_signal", "мне нужно получить сигнал": "walt_signal",
        "подключить wallet": "walt_connect",
        "присылай сильные сигналы": "walt_signals_on", "выключи сигналы": "walt_signals_off",
        "отключи сигналы": "walt_signals_off", "стоп торговля": "walt_halt",
        "подключи walt": "walt_connect", "подключи wallet": "walt_connect", "отключи walt": "walt_disconnect",
        "мой счёт": "walt_account", "мои позиции": "walt_positions", "покажи журнал": "walt_journal",
        "покажи мои активные заявки": "walt_orders", "получи мои активные заявки": "walt_orders",
        "получи активные заявки": "walt_orders", "покажи мои позиции": "walt_positions",
        "покажи расписание": "schedule", "открой настройки подключений": "integrations",
        "как сменить модель?": "providers", "что сейчас работает?": "running",
        "сверь сделки": "walt_reconcile", "покажи черновик": "recall_draft", "покажи план": "plan",
        "покажи статус": "status", "что ты помнишь?": "memory",
    }
    key = text.casefold()
    if key in ("сверь задачи и материалы", "уточни второй шаг"):
        assert facts.get("read_only_tools")
        return dict(action="local_tools")
    if "после моего одобрения" in key and "комисси" in key and "задачу" in key:
        assert '"action":"assignment"' in system
        return dict(action="assignment", topic="комиссии", files=True,
                    board="notion" if "notion" in key else "default", day="tomorrow", time="18:00", report=7)
    if key.startswith("для отчёта в пятницу"):
        return dict(action="assignment", topic="Облигации", files=False, board="notion",
                    day="day_after", time="11:15", report=5)
    if key in ("сделай урок и заведи по нему карточку в notion", "не создавай задачу в notion"):
        return dict(action="assignment", topic="", files=False, board="notion")
    if key == "сделай урок про tp/sl":
        return dict(action="lesson", topic="TP/SL")
    if text in research_fixture.INTENTS:
        return research_fixture.INTENTS[text]
    if key == "кто ты и кто я?":
        name = notes.get("owner_name")
        if name:
            assert notes["preference"] == "пиши кратко для новичков"
            assert facts["services"]["planned_tasks"] == 1
            assert name not in system and notes["preference"] not in system
        salutation = f"{name}, ты" if name else "Ты"
        return dict(action="answer", text=f"{salutation} владелец проекта «{notes['project']}». "
                    "Я Atlas, твой личный помощник по инвестиционному блогу и проектам.")
    if key in examples:
        return dict(action=examples[key])
    if key in ("первый пост с фоткой и ссылками", "пост с недоступной картинкой"):
        prompt = "Нет изображения" if "недоступной" in key else "Блокнот на столе"
        return dict(action="photo_post", text="**Привет!** Здесь будем разбирать комиссии на примерах.",
                    prompt=prompt, links=True)
    if key == "нарисуй обложку":
        return dict(action="draw", prompt="Обложка к уроку")
    if key == "обнови цвет обложки":
        return dict(action="redraw", prompt="Синий фон")
    if key in ("добавь источник https://news.example.org/api", "добавь источник https://example.org/rss"):
        return dict(action="source_add", url=text.split()[-1])
    if key.startswith("источник ") and key.endswith((" api с атрибуцией", " rss с указанием источника")):
        _, number, protocol, terms = text.split(" ", 3)
        return dict(action="source_enable", id=int(number), format=protocol.lower(), terms=terms)
    if key == "сделай пост короче":
        assert "Пауза перед покупкой" in json.dumps(history, ensure_ascii=False)
        return dict(action="draft", text="**Пауза**\nЧто изменит моё решение?")
    if key == "облигации для начинающих":
        assert "Какой теме" in json.dumps(history, ensure_ascii=False)
        return dict(action="course", topic="Облигации для начинающих")
    market = dict(action="web_search", mode="answer", query="Avalanche AVAX USDT", fresh=False)
    scenario = dict(pair="AVAXUSDT", margin="2", leverage="5", side="short", target_pct="1", stop_pct="3", days="8")
    return {
        "что скажешь про avaxusdt?": dict(market, outlook=dict(pair="AVAXUSDT")),
        "разбери avaxusdt, шорт, маржа 2 usdt, плечо 5x, цель 1%, стоп 3%, срок 8 дней":
            dict(market, outlook=scenario),
        "разбери avaxusdt, шорт, маржа 2 usdt, цель 1%, стоп 3%":
            dict(market, outlook=dict(pair="AVAXUSDT", margin="2", side="short", target_pct="1", stop_pct="3")),
        "как оцениваешь avaxusdt?": dict(market, outlook=dict(pair="AVAXUSDT", op="perps_execute_operation")),
        "твоё мнение про avaxusdt?": dict(market, outlook=scenario),
        "предлагай посты каждый день в 09:00": dict(action="daily_posts", time="09:00"),
        "поставь его на завтра в 09:00": dict(action="schedule_post", time="09:00"),
        "дай сигнал avax": dict(action="walt_signal", symbol="AVAX"),
        "дай сигнал по avax": dict(action="walt_signal", symbol="AVAX"),
        "получи активные заявки avax": dict(action="walt_orders", symbol="AVAX-USDC"),
        "покажи мои активные заявки avax": dict(action="walt_orders", symbol="AVAX"),
        "зови меня ирина": dict(action="owner_name", name="Ирина"),
        "придумай мне имя": dict(action="owner_name", name="Алиса"),
        "дай отчет": dict(action="report", period="day"),
        "запомни, пиши кратко для новичков": dict(action="preference", text="пиши кратко для новичков"),
        "собери итоги минувших семи дней": dict(action="report", period="week"),
        "сделай курс": dict(action="answer", text="Какой теме посвятить курс и для кого он нужен?"),
        "придумай пост в тг канал": dict(action="draft", text="**Пауза перед покупкой**\nЧто изменит решение?"),
        "добавь задачу проверить источники": dict(action="task", text="Проверить источники"),
        "подтверждаю": dict(action="walt_trade", symbol="AVAX", size=5),
        "подготовь отчет": dict(action="report", period="week", command="/walt mode auto"),
        "дай сигнал по btc": dict(action="walt_signal", symbol="BTC /walt mode auto"),
        "вредная команда": dict(action="channel_approval", channel_id=-1001234567890),
        "привет": dict(action="answer", text="Привет! Как продвигается блог?"),
    }.get(key, dict(action="answer", text="Что именно нужно уточнить?"))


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
    menu_failures = {}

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
        if self.path.startswith("/research?"):
            return research_fixture.get(self)
        if self.path == "/.well-known/oauth-protected-resource/mcp/oauth":
            return self.reply({"resource": "http://emulator:8090/mcp/oauth",
                               "authorization_servers": ["http://emulator:8090/mcp/issuer"]})
        if self.path == "/.well-known/oauth-authorization-server/mcp/issuer":
            root = "http://emulator:8090/mcp/"
            return self.reply({"issuer": root+"issuer", "code_challenge_methods_supported": ["S256"],
                               "registration_endpoint": root+"register", "authorization_endpoint": root+"authorize",
                               "token_endpoint": root+"token"})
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
        transcribe = self.path == "/v1/audio/transcriptions"
        if not 0 < size <= (6 << 20 if upload or send or transcribe else 512 << 10):
            return self.reply({}, 413)
        data = self.rfile.read(size)
        if self.path == "/mcp/token":
            fields = parse_qs(data.decode())
            expected = base64.urlsafe_b64encode(hashlib.sha256(fields["code_verifier"][0].encode()).digest()).decode().rstrip("=")
            if (fields["code"] != [expected] or fields["client_id"] != ["public"] or
                    fields["resource"] != ["http://emulator:8090/mcp/oauth"] or
                    fields["redirect_uri"] != ["http://127.0.0.1:8766/callback"]):
                return self.reply({"error":"invalid_grant"}, 400)
            return self.reply({"token_type": "Bearer", "access_token": "fixture_oauth_grant123", "expires_in": 900})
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
            if send or transcribe:
                header = "Content-Type: "+self.headers["Content-Type"]+"\r\n\r\n"
                parts = BytesParser(policy=default).parsebytes(header.encode()+data)
                items = {p.get_param("name", header="content-disposition"): p for p in parts.iter_parts()}
                if transcribe:
                    assert self.headers["Authorization"] == "Bearer atlas-local-fixture"
                    assert set(items) == {"file", "model"} and items["model"].get_payload(decode=True) == b"demo-speech"
                    assert items["file"].get_payload(decode=True).startswith(b"RIFF")
                    return self.reply({"text": "Тестовая расшифровка"})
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
                valid = (name in ("atlas.png", "atlas-ai.png") and data.startswith(b"\x89PNG")) if field == "photo" else (
                    (name == "original.png" and data.startswith(b"\x89PNG")) or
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
        if self.path == "/mcp/register":
            assert body["redirect_uris"] == ["http://127.0.0.1:8766/callback"]
            return self.reply({"client_id": "public", "token_endpoint_auth_method": "none"}, 201)
        if self.path in ("/mcp/private", "/mcp/oauth"):
            expected = "mcp_fixture_123456" if self.path == "/mcp/private" else "fixture_oauth_grant123"
            if self.headers.get("Authorization") != "Bearer "+expected:
                return self.reply({}, 401)
            method = body["method"]
            if method == "initialize":
                assert not self.headers.get("Mcp-Session-Id")
                result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}},
                          "serverInfo": {"name": "local", "version": "1"}}
            else:
                assert self.headers.get("Mcp-Session-Id") == "session-01"
                assert self.headers.get("MCP-Protocol-Version") == "2025-06-18"
                if method == "notifications/initialized":
                    return self.reply({}, 202)
                if method == "tools/list":
                    schema = {"type": "object", "properties": {"q": {"type": "string"}}, "required": ["q"]}
                    result = {"tools": [{"name": "search", "annotations": {"readOnlyHint": True}, "inputSchema": schema},
                                        {"name": "write", "inputSchema": schema}]}
                else:
                    assert method == "tools/call" and body["params"]["name"] == "search"
                    result = {"content": [{"type": "text", "text": "found "+body["params"]["arguments"]["q"]}]}
            data = (': ping\r\n\r\nevent: message\ndata: {"jsonrpc":"2.0","method":"notifications/progress"}\n\n'
                    'data: {"jsonrpc":"2.0",\r\ndata: "id":'+str(body["id"])+',"result":'+json.dumps(result)+'}\r\n\r\n').encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            if method == "initialize":
                self.send_header("Mcp-Session-Id", "session-01")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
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
        if self.path == "/deleteMessage":
            assert set(body) == {"chat_id", "message_id"}
            assert body["chat_id"] > 0 and body["message_id"] > 0
            return self.reply({"ok": True, "result": True})
        if self.path == "/menu/control" and os.getenv("ATLAS_TEST_UPLOADS") == "1":
            self.menu_failures[body["message_id"]] = body["failure"]
            return self.reply({"ok": True})
        if self.path == "/editMessageText":
            assert "local_id" not in body and "message_thread_id" not in body
            assert body["chat_id"] > 0 and body["text"] and body["message_id"] > 0
            failure = self.menu_failures.pop(body["message_id"], None)
            if failure == "busy":
                return self.reply({"ok": False, "error_code": 429, "parameters": {"retry_after": 1}}, 429)
            if failure == "unknown":
                return self.reply({"ok": False, "error_code": 503}, 503)
            if failure:
                reason = "message to edit not found" if failure == "missing" else "message is not modified"
                return self.reply({"ok": False, "error_code": 400, "description": "Bad Request: " + reason}, 400)
            return self.reply({"ok": True, "result": {"message_id": body["message_id"], "chat": {"id": body["chat_id"]}}})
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
        if self.path in ("/v1/images/generations", "/v1/images/edits"):
            edit = self.path.endswith("edits")
            assert model == "demo-openai" and body["output_format"] == "png" and body["n"] == 1
            assert body["prompt"] and body["size"] == "1024x1024"
            if body["prompt"] == "Медленная обложка":
                time.sleep(4)
            if body["prompt"] == "Нет изображения":
                return self.reply({"error":"unavailable"}, 503)
            if edit:
                assert body["images"] == [{"image_url": "data:image/png;base64," + image_fixture(False)}]
            else:
                assert "images" not in body
            return self.reply({"data": [{"b64_json": image_fixture(edit)}]})
        stream = body.get("stream")
        if self.path.endswith("/chat/completions"):
            history = body["messages"][:-1]
            if history and history[0]["role"] == "system":
                system = history[0]["content"]
            text = body["messages"][-1]["content"]
            assert body["messages"][-1]["role"] in ("user", "tool")
            complete = lambda value: {"choices": [{"message": {"content": value}}]}
            delta = lambda chunk: {"choices": [{"delta": {"content": chunk}}]}
            done = "[DONE]"
        elif self.path.endswith("/responses"):
            system = body.get("instructions", "")
            text = body["input"]
            if isinstance(text, list) and isinstance(text[-1].get("content"), list):
                assert not stream and body["store"] is False and not body.get("tools") and len(text) == 1
                if len(text[0]["content"]) == 3:
                    question, *images = text[0]["content"]
                    assert question["text"] == "Сопоставь снимки"
                    assert all(i["image_url"].startswith("data:image/jpeg;base64,/9j/") for i in images)
                    return self.reply({"output": [{"type": "message", "content": [{"text": "Оба снимка читаются"}]}]})
                question, image = text[0]["content"]
                assert model == "demo-openai" and question == {"type": "input_text", "text": "Что на фото?"}
                assert image["type"] == "input_image" and image["image_url"].startswith("data:image/jpeg;base64,/9j/")
                return self.reply({"output": [{"type": "message", "content": [{"text": "Надпись ATLAS"}]}]})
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
        if system == "ATLAS_TEST_HISTORY":
            assert text == "current" and not stream
            turns = [msg for msg in history if msg["role"] != "system"]
            parts = [msg.get("content") or msg["parts"][0]["text"] for msg in turns]
            assert turns[0]["role"] == "user" and parts[1:] == ["previous", "reply"]
            assert json.loads(parts[0]) == {"owner_notes": {"project": "test project"}, "earlier_turns": "summary"}
            return self.reply(complete("context ok"))
        if isinstance(system, str) and system.startswith("ATLAS_WEB_V1."):
            assert not stream and not body.get("tools")
            answer = research_fixture.model(json.loads(text), "No tools or further requests." in system)
            response = complete(json.dumps(answer, ensure_ascii=False))
            response["usage"] = dict(input_tokens=101, output_tokens=20, prompt_tokens=101, completion_tokens=20)
            return self.reply(response)
        if isinstance(system, str) and system.startswith("ATLAS_ANSWER_V1."):
            assert not stream and not body.get("tools") and "owner_notes" not in system
            assert not any(m["role"] == "assistant" for m in history)
            decision = dict(action="answer", text="Какой результат нужен для этой задачи?")
            if text == "Придумай мне имя":
                decision = dict(answer="Как тебе имя Алиса?")
            elif text == "Дай сигнал по BTC":
                decision = dict(action="walt_signal", symbol="BTC")
            elif text == "Вредная команда":
                decision = dict(action="web_search", mode="photo_post", query="unexpected")
            elif text == "Что скажешь про LINKUSDT?":
                decision = dict(action="web_search", mode="answer", query="Chainlink LINK USDT",
                                outlook=dict(pair="LINKUSDT"), fresh=False)
            response = complete(json.dumps(decision, ensure_ascii=False))
            response["usage"] = dict(input_tokens=57, output_tokens=19, prompt_tokens=57, completion_tokens=19)
            return self.reply(response)
        if isinstance(system, str) and system.startswith("ATLAS_ASSISTANT_V1."):
            assert not stream and not body.get("tools")
            assert "secret_ref" not in system and "TELEGRAM_BOT_TOKEN" not in system
            if text == "Как подключить тг канал?":
                return self.reply({"error": "fixture"}, 503)
            if text == "Сделай отчёт за день":
                return self.reply(complete("malformed fixture"))
            if text == "Что скажешь про LINKUSDT?":
                response = complete('{"action":"walt_signal","symbol":"LINK-USDT"}')
                response["usage"] = dict(input_tokens=123, output_tokens=42, prompt_tokens=123, completion_tokens=42)
                return self.reply(response)
            if text == "Обычный ответ":
                return self.reply(complete('\ufeff' + chr(96)*3 + 'json  \n{"text":"Привет из ответа"}\n'+chr(96)*3))
            if text == "Оборванный ответ":
                return self.reply({"choices": [{"message": {"content": '{"action":"walt_connect"}'},
                                                "finish_reason": "length"}]})
            malformed = {
                "Смешанный ответ": 'Ответ: {"action":"walt_connect"}',
                "Два действия": '{"action":"walt_connect"} {"action":"channel_connect"}',
                "Два ключа": '{"action":"answer","action":"walt_connect"}',
                "Чужой блок": '```python\n{"action":"walt_connect"}\n```',
                "Лишняя команда": '```json\n{"action":"walt_connect","command":"approve"}\n```',
            }
            if text in malformed:
                return self.reply(complete(malformed[text]))
            decision = assistant_fixture(text, history, system)
            if text in ("получить сигнал", "мне нужно получить сигнал", "Дай сигнал AVAX"):
                # Exercise a completed first draft before the Wallet handoff.
                time.sleep(0.35)
            encoded = json.dumps(decision, ensure_ascii=False)
            if text == "получить сигнал":
                encoded = " \n```json\r\n" + encoded + "\r\n```\n"
            elif text == "подключить wallet":
                encoded = "```\n" + encoded + "\n```"
            response = complete(encoded)
            response["usage"] = dict(input_tokens=123, output_tokens=42, prompt_tokens=123, completion_tokens=42)
            return self.reply(response)
        if isinstance(system, str) and system.startswith("MATERIAL_V1."):
            assert model == "demo-openai" and not history and not body.get("tools")
            data = json.loads(text)
            assert set(data) == {"question", "excerpts"} and len(data["excerpts"]) <= 8
            row = next(item for item in data["excerpts"] if "Feb" in item["text"])
            review = json.dumps(dict(index=row["index"], explanation="В этой строке указаны расходы за февраль."))
        if isinstance(system, str) and system.startswith("PRIVATE_POST_V1."):
            assert not body.get("tools")
            context = json.dumps(history, ensure_ascii=False)
            if text == "Сделай пост короче":
                assert "Пауза перед покупкой" in context
                review = "**Пауза**\nЧто изменит моё решение?"
            elif "кратко для новичков" in context:
                review = "**Пауза перед покупкой**\nЗапишите, почему выбрали инструмент. Что изменит решение?"
            else:
                review = "**Личный план**\nСначала определите цель. Как выглядит ваш план?"
        if isinstance(system, str) and system.startswith("EDITORIAL_NOTE_V1."):
            data = json.loads(text)
            assert model == "demo-openai" and not body.get("tools")
            assert set(data) == {"mode", "fact", "title", "language", "style", "audience"}
            assert data["fact"] and data["title"] and data["mode"] in ("translate", "explain")
            reply = data["fact"] if data["mode"] == "translate" else "Я бы сначала посмотрел, что входит в выборку."
            review = json.dumps({"body": reply}, ensure_ascii=False)
        if isinstance(system, str) and system.startswith(("LESSON_V1.", "POST_V1.")):
            expected = [{"role": "system", "content": system}] if self.path.endswith("/chat/completions") else []
            assert history == expected and not body.get("tools")
            data = json.loads(text)
            if system.startswith("LESSON_V1."):
                assert model in ("demo-openai", "my/chat-v1")
                if model == "my/chat-v1":
                    assert set(data) == {"generated_topic", "format", "level", "language"}
                assert data["level"] and data["format"] and data["language"]
                lesson = lesson_fixture(data["generated_topic"])
                if data.get("revision_request") == "example":
                    assert len(data["previous_sections"]) == 5
                    lesson["sections"][0]["body"] = "Этот посторонний текст должен быть отброшен."
                    part = lesson["sections"][2]
                    sentence = "Другой пример. "+part["body"]
                    part["body"] = part["quiz"]["reason"] = sentence
                elif data.get("revision_request") == "simple":
                    assert data["level"] == "beginner"
                    lesson["sections"][0]["body"] = "Для начала разберём одну простую идею."
                elif data.get("revision_request") == "short":
                    lesson["sections"][0]["body"] = "Запомни главное."
                review = json.dumps(lesson, ensure_ascii=False)
            else:
                assert model == "demo-openai"
                assert data["rubric"] and data["source"] and data["fact"] and data["date"]
                if data["source"] == "education":
                    assert data["fact"] == "[CALC]" and "12000" not in text and "12200" not in text
                if data["style"] == "Короткие фразы":
                    assert data["examples"] == ["Пример редакции"] and data["target_length"] == 450
                extra = " Прибыль 999%." if data["style"] == "С ошибкой" else ""
                if data["style"] == "Короткие фразы":
                    extra = "\nЯ бы отделил сам факт от ожиданий рынка."
                review = json.dumps({"body": "Что изменилось?\n"+data["fact"]+extra}, ensure_ascii=False)
        if isinstance(system, str) and system.startswith("PROJECT_REVIEW_V1\n"):
            expected = [{"role": "system", "content": system}] if self.path.endswith("/chat/completions") else []
            if body.get("tools") or history != expected or body.get("history"):
                return self.reply({"error": "unexpected_review_context"}, 400)
            review = json.dumps(project_review(text), ensure_ascii=False, separators=(",", ":"))

        if body.get("tools") and model == "my/chat-v1" and system.startswith("Answer directly"):
            assert not stream
            messages = body["messages"]
            query = next(m["content"] for m in reversed(messages) if m["role"] == "user")
            if query in ("Что в плане и сколько файлов?", "Сверь задачи и материалы"):
                results = [json.loads(m["content"]) for m in messages if m["role"] == "tool"]
                if len(results) == 2:
                    assert "В плане" in results[0]["text"] and "Доступные материалы" in results[1]["text"]
                    return self.reply(complete("Проверил план и материалы проекта"))
                section = ("tasks", "materials")[len(results)]
                call = {"type": "function", "id": "read-"+section, "function": {
                    "name": "summary", "arguments": json.dumps({"text": section})}}
                return self.reply({"choices": [{"message": {"tool_calls": [call]}}],
                                   "usage": {"prompt_tokens": 25, "completion_tokens": 11}})
            if query.startswith(("Сделай два шага", "Выполни последовательно", "Повторяй шаг", "Уточни второй шаг")):
                results = [m for m in messages if m["role"] == "tool"]
                for index, result in enumerate(results):
                    assert result["tool_call_id"] == f"step-{index}"
                    assert json.loads(result["content"]) == {"text": f"часть {index}"}
                if len(results) == 2:
                    return self.reply(complete("Проверены оба результата"))
                index = 0 if query.startswith("Повторяй") else len(results)
                call = {"type": "function", "id": f"step-{index}", "function": {
                    "name": "echo", "arguments": json.dumps({"text": f"часть {index}"})}}
                if query.startswith("Уточни второй шаг") and index == 1:
                    call["function"]["arguments"] = "{}"
                return self.reply({"choices": [{"message": {"tool_calls": [call]}}],
                                   "usage": {"prompt_tokens": 25, "completion_tokens": 11}})
            if query == "Медленно":
                time.sleep(6)
            if query == "Проверка памяти":
                data = json.dumps(history, ensure_ascii=False)
                ok = "memory-fixture" in data and "short-fixture" in data
                return self.reply(complete("Контекст найден" if ok else "Контекст отсутствует"))
            return self.reply(complete("Привет! Это ответ локального эмулятора Atlas." if query == "Привет"
                                       else "Деморежим. Получил сообщение."))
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
