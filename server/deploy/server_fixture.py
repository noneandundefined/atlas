"""Offline Tooken Club and integration probes for the private Compose network."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from base64 import b64decode
from functools import lru_cache
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Lock
from uuid import uuid4
from zlib import crc32
import json
import subprocess
import time


VIDEO_MODELS = {
    "grok-imagine-video-1.5-lite-480p": ("480x854", range(1, 16)),
    "grok-imagine-video-480p": ("480x854", (3, 6)),
    "seedance-2-mini-480p": ("480x854", (4, 5)),
    "veo-3.1-lite-720p": ("720x1280", (4, 6, 8)),
    "happywan-720p": ("720x1280", (5, 10)),
    "muse-video-2.0-720p": ("720x1280", range(4, 16)),
}
videos = {}
video_lock = Lock()
render_lock = Lock()


@lru_cache(maxsize=8)
def sample_clip(seconds, tint):
    # A moving test pattern verifies the entire transport and montage. Never
    # pass model output or user-provided strings to the subprocess.
    with TemporaryDirectory(prefix="atlas-video-") as directory:
        target = Path(directory) / "sample.mp4"
        subprocess.run(
            ["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=360x640:rate=24",
             "-t", str(seconds), "-vf", f"hue=h={tint}", "-an", "-c:v", "libx264", "-threads", "1",
             "-preset", "ultrafast", "-crf", "29", "-pix_fmt", "yuv420p", "-movflags", "+faststart", str(target)],
            check=True, timeout=30, stderr=subprocess.DEVNULL,
        )
        return target.read_bytes()


def film_script(payload):
    beats = [
        ("Сколько стоит ждать?", "Лена отложила покупку камеры до распродажи.",
         "Вымышленная Лена в жёлтом пальто замирает у витрины с фотоаппаратом. Вечерний свет отражается в стекле, камера приближается к её глазам."),
        ("Входящий звонок", "Клиенту срочно нужен фотограф на выходные.",
         "Крупный план сверху. На столике в кафе вибрирует телефон. Лена в жёлтом пальто хватает его, в чашке дрожит отражение лампы."),
        ("Красная дата", "Скидку обещали только в следующий понедельник.",
         "Ракурс из-за плеча Лены. Она обводит понедельник в бумажном календаре красным карандашом, за окном уходит закатное солнце."),
        ("Ещё немного", "Лена попросила клиента подождать пару дней.",
         "Профиль Лены в жёлтом пальто в салоне трамвая. Она нерешительно говорит в телефон, на лице мелькают огни вечернего города."),
        ("Чужой объектив", "В субботу клиента снимал другой фотограф.",
         "Камера следует за Леной мимо открытой двери студии. В глубине фотограф поднимает объектив, белая вспышка на миг заливает весь кадр."),
        ("День скидок", "В понедельник камеру продали ей дешевле.",
         "Вид от лица Лены у прилавка. Продавец передаёт ей фотоаппарат, Лена осторожно крутит кольцо фокусировки. Холодный утренний свет."),
        ("Два чека", "Гонорар за съёмку превышал всю скидку.",
         "Низкий боковой ракурс вдоль стола. Лена раскладывает две стопки монет рядом с чеком, вторая стопка ощутимо выше. Тёплая лампа сбоку."),
        ("Цена ожидания", "Скидку Лена получила, а заказ потеряла.",
         "Лена в жёлтом пальто опускает новую камеру. Медленный отъезд от её лица открывает пустую студию, одинокий софтбокс гаснет."),
    ]
    durations = payload["durations"]
    if not isinstance(durations, list) or not 2 <= len(durations) <= len(beats):
        raise ValueError()
    # Preserve the hook and outcome even in the shortest two-shot version.
    priority = (0, 7, 1, 4, 3, 6, 5, 2)
    scenes = [dict(heading=beats[i][0], line=beats[i][1], prompt=beats[i][2])
              for i in sorted(priority[:len(durations)])]
    idea = payload["spec"].get("idea")
    if idea in ("fixture-outage", "fixture-ambiguous"):
        scenes[0]["prompt"] += " " + idea
    return json.dumps({"title": "Демо. Цена ожидания", "scenes": scenes}, ensure_ascii=False)


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def send(self, value, status=200):
        body = json.dumps(value, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def authorized(self):
        if self.headers.get("Authorization") == "Bearer atlas-fixture-only":
            return True
        self.send({"error": "unauthorized"}, 401)
        return False

    def stream_response(self, request, prompt):
        if not request.get("stream") or not request.get("stream_options", {}).get("include_usage"):
            return self.send({"error": "stream expected"}, 400)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.end_headers()

        def chunk(event):
            return b"data: " + json.dumps(event, ensure_ascii=False).encode() + b"\r\n\r\n"

        try:
            self.wfile.write(b": keep-alive\r\n\r\n" + chunk({"choices": [{"delta": {"role": "assistant"}}]}))
            first = chunk({"choices": [{"delta": {"content": "Демо. "}}]})
            split = first.index("Д".encode()) + 1
            self.wfile.write(first[:split])
            time.sleep(.025)
            self.wfile.write(first[split:])
            if prompt == "incomplete-fixture":
                return
            if prompt == "stream-fixture":
                time.sleep(2)
            tail = "Получено сообщение. Контекст: " + str(len(request["messages"]) - 2)
            if isinstance(prompt, str) and "ATLAS_FILE_CHECK_429" in prompt:
                tail = "Прочитан файл."
            elif isinstance(prompt, list):
                tail = "Прочитан файл." if "ATLAS_FILE_CHECK_429" in prompt[0]["text"] else "Файл получен."
                if len(prompt) > 1:
                    tail += " Получено изображений: " + str(len(prompt) - 1)
            self.wfile.write(chunk({"choices": [{"delta": {"content": tail}}]}))
            self.wfile.write(chunk({"choices": [{"delta": {}, "finish_reason": "stop"}]}))
            self.wfile.write(chunk({"choices": [], "usage": {"prompt_tokens": 23, "completion_tokens": 14}}))
            self.wfile.write(b"data: [DONE]\n\n")
        except (BrokenPipeError, ConnectionResetError):
            # The worker aborts its upstream connection on cancellation.
            pass

    def do_GET(self):
        if not self.authorized():
            return
        if self.path.startswith("/v1/videos/"):
            return self.video_result()
        if self.path == "/v1/models":
            models = (
                "deepseek-v4-pro", "qwen3.8-flash", "unverified-model",
                "gpt-image-2.5-sunburst", "grok-tts", "kokoro-82m", "veo-3.1-lite-720p",
                "seedance-2-mini-480p", "muse-video-2.0-720p", "gpt-6.2-astra",
            )
            self.send({"data": [{"id": name} for name in models]})
        elif self.path == "/youtube":
            self.send({"items": [{"id": "test-channel", "statistics": {"subscriberCount": "41", "viewCount": "501"}}]})
        elif self.path == "/threads/insights":
            self.send({"data": [{"name": "followers_count", "total_value": {"value": 21}}]})
        else:
            self.send({"id": "fixture-user", "login": "fixture-owner"})

    def create_video(self):
        try:
            length = int(self.headers["Content-Length"])
            if not 0 < length <= 65536 or self.headers.get_content_type() != "application/json":
                raise ValueError()
            body = json.loads(self.rfile.read(length))
            model, prompt, seconds = body["model"], body["prompt"], body["seconds"]
            size, allowed = VIDEO_MODELS[model]
            if (not isinstance(prompt, str) or not prompt.strip() or body["size"] != size
                    or seconds not in tuple(map(str, allowed))):
                raise ValueError()
        except (ValueError, KeyError, TypeError):
            return self.send({"error": "invalid video request"}, 400)
        if "fixture-outage" in prompt:
            return self.send({"error": "video rejected"}, 400)
        if "fixture-ambiguous" in prompt:
            return self.send({"error": "video outcome unavailable"}, 502)
        key = "video_" + uuid4().hex
        with video_lock:
            if len(videos) >= 256:
                del videos[next(iter(videos))]
            videos[key] = model, int(seconds), crc32(prompt.encode()) % 360
        return self.send({"id": key, "status": "queued", "model": model})

    def video_result(self):
        key, _, part = self.path.removeprefix("/v1/videos/").partition("/")
        with video_lock:
            job = videos.get(key)
        if not job or part not in ("", "content"):
            return self.send({"error": "unknown video"}, 404)
        model, seconds, tint = job
        if not part:
            return self.send({"id": key, "status": "completed", "model": model})
        try:
            with render_lock:
                body = sample_clip(seconds, tint)
        except (OSError, subprocess.SubprocessError):
            return self.send({"error": "fixture render failed"}, 503)
        self.send_response(200)
        self.send_header("Content-Type", "video/mp4")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def channel_lookup(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        channels = {
            -1001234567890: ("atlas_investing", "Atlas Investing"),
            -1000000000888: ("atlas_preview", "Редакция Atlas"),
            -1100000000000: (None, "Закрытый канал"),
            -1000000000001: (None, "Первый ID"),
            -1997852516352: (None, "Последний ID"),
            -1000000000889: ("atlas_group", "Группа"),
            -1000000000890: ("atlas_readonly", "Без права публикации"),
            -1000000000891: ("atlas_other_bot", "Другой бот"),
            -1000000000892: ("atlas_member", "Только участник"),
        }
        chat = body.get("chat_id")
        if self.path == "/botfixture/getChat":
            if chat == "@atlas_unavailable":
                return self.send({"ok": False}, 503)
            if isinstance(chat, str):
                chat = next((key for key, (name, _) in channels.items() if name and chat.lower() == "@" + name), None)
            if chat not in channels or set(body) != {"chat_id"}:
                return self.send({"ok": False}, 400)
            name, title = channels[chat]
            result = dict(id=chat, title=title, type="supergroup" if name == "atlas_group" else "channel")
            if name:
                result["username"] = name
        else:
            if chat not in channels or body != {"chat_id": chat, "user_id": 8200000002}:
                return self.send({"ok": False}, 400)
            name, _ = channels[chat]
            result = dict(user=dict(id=8200000003 if name == "atlas_other_bot" else 8200000002, is_bot=True),
                          status="member" if name == "atlas_member" else "administrator",
                          can_post_messages=name != "atlas_readonly")
        return self.send({"ok": True, "result": result})

    def do_POST(self):
        if self.path in ("/botfixture/getChat", "/botfixture/getChatMember"):
            return self.channel_lookup()
        if self.path == "/botfixture/sendMessage":
            data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            keyboard = data["reply_markup"]["inline_keyboard"]
            if (data["chat_id"] != "8100000001" or not data["text"] or len(keyboard) != 1
                    or len(keyboard[0]) != 1 or set(keyboard[0][0]) != {"text", "url"}
                    or not keyboard[0][0]["url"].startswith("https://t.me/atlas_demo_bot?startapp=")):
                return self.send({"ok": False}, 400)
            return self.send({"ok": True, "result": {"message_id": 91234}})
        if not self.authorized():
            return
        if self.path == "/v1/videos":
            return self.create_video()
        if self.path != "/v1/chat/completions":
            return self.send({"error": "unsupported"}, 404)
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        text = request["messages"][-1]["content"]
        if isinstance(text, list):
            if (len(text) < 2 or text[0].get("type") != "text" or not text[0].get("text")
                    or not request["messages"][0]["content"].startswith("Личный")):
                return self.send({"error": "missing text part"}, 400)
            for part in text[1:]:
                url = part.get("image_url", {}).get("url", "")
                if (part.get("type") != "image_url" or not url.startswith("data:image/jpeg;base64,")
                        or not b64decode(url.split(",", 1)[1], validate=True).startswith(b"\xff\xd8\xff")):
                    return self.send({"error": "invalid image part"}, 400)
            return self.stream_response(request, text)
        if text == "cancel-fixture":
            time.sleep(2)
        if text == "dependency-failure":
            return self.send({"error": "fixture outage"}, 503)
        if text.startswith("ATLAS_COURSE_V2"):
            text = json.dumps({
                "title": "Просадка и восстановление капитала",
                "meaning": """Просадка показывает снижение стоимости от предыдущего максимума. В прошлом уроке мы соединяли результаты отдельных позиций. Теперь нас интересует путь их общей стоимости от одной даты к другой. Даже если итог за год положительный, в течение года счёт мог заметно снижаться.

Два портфеля могут начать и закончить период с одинаковой суммой. Один постепенно растёт, а другой сначала падает и лишь затем восстанавливается. Если в середине периода понадобились деньги, разница в доступной сумме окажется существенной. История просадки помогает заметить её в отчёте.""",
                "mechanism": """Для каждой даты берут самое большое значение, которое уже встречалось к этой дате. Из него вычитают текущую оценку и делят разницу на тот же максимум. Если текущая сумма превысила прежнюю вершину, в журнале появляется новый максимум и текущая просадка становится нулевой.

Чтобы установить наиболее глубокое падение за период, достаточно сравнить такие отклонения на всех датах. Поздняя вершина не может служить точкой отсчёта для более ранней низкой оценки. В противном случае в расчёт попадёт падение, которого в действительности не было.""",
                "interpretation": """В приведённой паре сценариев известны только начало и конец каждого пути. Положительный итог совместим и с непрерывным ростом, и с временным снижением. В варианте с падением можно установить минимальную глубину просадки от стартовой суммы к дате окончания периода.

Если по дороге портфель успел подняться выше начальной отметки, отсчёт следует вести уже от этой более высокой оценки. Падение от неё до конечной точки окажется сильнее. Для точного ответа понадобятся промежуточные наблюдения, собранные с одинаковой частотой.""",
                "case_study": """Представим фонд, который после зимнего максимума весной потерял часть стоимости. Летом он вернулся к уровню начала года, а осенью достиг зимнего максимума. Отчёт с начала года уже летом показывал отсутствие убытка. Отчёт о просадке ещё несколько месяцев показывал отрицательное отклонение от вершины.

Наименьшая оценка пришлась на весну, но срок восстановления закончился только осенью. Временной интервал от вершины до нижней точки и время обратного движения описывают разные стороны наблюдаемого риска. Оба интервала важны при оценке доступности денег.""",
                "pitfall": """После снижения тот же процент роста даёт меньшую прибавку в деньгах. Для вычисления роста, необходимого для возвращения к вершине, разницу между максимумом и текущей суммой делят на текущую сумму. Знаменатель изменился, поэтому проценты снижения и восстановления различаются.

Есть и другая причина ложного восстановления. Пополнение увеличивает общую сумму даже при неизменных ценах. Если изучается поведение вложений, внешние переводы необходимо отделить от движения стоимости. Иначе на графике появится вершина, созданная переводом владельца.""",
                "conclusion": """В отчёте полезно привести дату максимума, дату наиболее низкой последующей оценки и первую дату возвращения к прежнему уровню. Если на дату завершения наблюдений восстановления ещё не было, его срок остаётся неизвестным. Конец отчётного периода сам по себе ничего не говорит о дате будущего возврата.

Для сравнения портфелей важны одинаковые дни оценки и единый способ учёта выплат. Ежемесячный ряд способен скрыть краткое снижение между двумя датами. Исторический максимум просадки не устанавливает предельную потерю в будущем.""",
                "source": 0
            }, ensure_ascii=False)
        elif text.startswith("ATLAS_CHANNEL_POST_V1"):
            prompt, _, payload = text.partition("\nATLAS_INPUT\n")
            rule = json.loads(payload)
            if rule.get("owner_prompt") == "dependency-failure":
                return self.send({"error": "fixture outage"}, 503)
            if not all(token in prompt for token in ("<b>", "<i>", "<u>", "<blockquote>", "■")):
                return self.send({"error": "missing post style"}, 400)
            if rule.get("owner_prompt") == "fixture:invalid-format":
                text = '<b>Не закрыт тег'
            elif rule.get("article") == "Headline without a story":
                text = "<b>Всего один заголовок</b>"
            elif (rule.get("owner_prompt") == "Объясни регламент.\nНачни с вопроса."
                  and rule.get("article", "").startswith("Демо. Регулирование ")):
                text = "<b>Демо. Что изменит регламент?</b>\n\n<i>Сверяем сообщение с первоисточником.</i>"
            else:
                text = ("<b>📌 Демо. Когда меняются условия?</b>\n\n"
                        "<i>Новость уже вышла. Значит ли это, что <b>правила действуют с сегодняшнего дня</b>?</i>\n\n"
                        "<b>Что проверить в документе?</b>\n\n"
                        "<blockquote>■ <b>Срок.</b> Когда правило вступает в силу.\n\n"
                        "■ <b>Участники.</b> Кого оно касается.</blockquote>\n\n"
                        "У публикации и самого правила могут быть <u>разные даты</u>.")
            if "три дефиса ---" in prompt:
                text = "Комментарий редактору. Сверить сроки.\n---\n" + text
        elif text.startswith("ATLAS_FILM_V1"):
            try:
                text = film_script(json.loads(text.partition("\n")[2]))
            except (ValueError, KeyError, TypeError, AttributeError):
                return self.send({"error": "invalid film request"}, 400)
        elif (text.startswith("ATLAS_SHORTS_V1")
              and json.loads(text.partition("\n")[2]).get("owner_prompt") == "Покажи этапы проверки."):
            text = json.dumps({"title": "Как проверить новость", "scenes": [
                {"visual": "idea", "heading": "Новость", "line": "С чего начать проверку новости?"},
                {"visual": "process", "heading": "Источник", "line": "Сначала находим сообщение регулятора."},
                {"visual": "time", "heading": "Сроки", "line": "Затем проверяем дату сообщения."},
                {"visual": "result", "heading": "Итог", "line": "Сравниваем пересказ с первоисточником."}
            ]}, ensure_ascii=False)
        elif text.startswith("ATLAS_SHORTS_V1"):
            text = json.dumps({"title": "Лимон и его вкус", "scenes": [
                {"visual": "idea", "heading": "Лимон", "line": "Почему лимон такой кислый?"},
                {"visual": "process", "heading": "Сок", "line": "В соке содержится лимонная кислота."},
                {"visual": "compare", "heading": "Сравнение", "line": "В спелом апельсине вкус обычно мягче."},
                {"visual": "result", "heading": "Вкус", "line": "Мы замечаем соотношение сахаров и кислот."}
            ]}, ensure_ascii=False)
        elif request["messages"][0]["content"].startswith("Личный"):
            if text != "buffered-fixture":
                return self.stream_response(request, text)
            text = "Демо. Ответ без потока."
        else:
            text = "Демо. Изменение условий может повлиять на спрос. Сверьте первоисточник и дату."
        self.send({"choices": [{"message": {"content": text}}],
                   "usage": {"prompt_tokens": 23, "completion_tokens": 14}})


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", 8100), Fixture).serve_forever()
