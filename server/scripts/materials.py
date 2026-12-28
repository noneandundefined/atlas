"""One document job, limited to inherited pipes and deployment-owned resources."""
import base64
import csv
import ctypes as c
from decimal import Decimal
import io
import json
from pathlib import Path
import posixpath
import re
import subprocess
import sys
import textwrap
from zipfile import ZipFile

from defusedxml.ElementTree import fromstring
import soundfile as sf
from PIL import Image, ImageDraw, ImageFilter, ImageFont, ImageOps, ImageStat

sys.path.insert(0, str(Path(__file__).resolve().parent))
from media_sandbox import restrict
from feeds import parse as parse_feeds
from research import research
from comparisons import compare
import layouts
import lessons

FONT = "/usr/share/fonts/truetype/dejavu/DejaVuSans"
STYLE = json.loads(Path("deploy/materials.json").read_text())
Image.MAX_IMAGE_PIXELS = STYLE["max_pixels"]
LIMIT = "Материал превышает лимит размера, страниц или времени обработки."
BROKEN = "Файл повреждён или его формат не поддерживается."
LOCKED = "Документ защищён. Пришли копию без пароля."


class Problem(Exception):
    pass


def require(condition, reason=BROKEN):
    if not condition:
        raise Problem(reason)


def command(args, data):
    result = subprocess.run(args, input=data, capture_output=True, timeout=7, check=False)
    if b"password" in result.stderr.lower():
        raise Problem(LOCKED)
    require(result.returncode == 0)
    require(len(result.stdout) <= 16 << 20, LIMIT)
    return result.stdout


def image(data):
    src = Image.open(io.BytesIO(data), formats=("PNG", "JPEG", "WEBP"))
    require(src.width * src.height <= STYLE["max_pixels"] and not getattr(src, "is_animated", False), LIMIT)
    return ImageOps.exif_transpose(src).convert("RGB")


def ocr(src):
    src.thumbnail((2400, 2400))
    buffer = io.BytesIO()
    src.convert("L").save(buffer, "PNG")
    return command(["/usr/bin/tesseract", "stdin", "stdout", "-l", "rus+eng", "--psm", "6"],
                   buffer.getvalue()).decode().strip()


def pdf(data, record):
    info = command(["/usr/bin/pdfinfo", "-"], data)
    require(not re.search(rb"Encrypted:\s+yes", info), LOCKED)
    pages = int(re.search(rb"Pages:\s+(\d+)", info)[1])
    require(0 < pages <= STYLE["max_pages"], LIMIT)
    text = command(["/usr/bin/pdftotext", "-layout", "-", "-"], data).decode().split("\f")
    for number in range(1, pages + 1):
        content = text[number-1].strip() if number <= len(text) else ""
        source = f"стр. {number}"
        if not content:
            scan = command(["/usr/bin/pdftoppm", "-f", str(number), "-l", str(number), "-singlefile",
                            "-scale-to", "1800", "-png", "-"], data)
            content = ocr(image(scan))
            source += " · OCR"
        record(source, content)


def unpack(data):
    book = ZipFile(io.BytesIO(data))
    entries = book.infolist()
    require(len(entries) <= STYLE["max_entries"], LIMIT)
    require(len({item.filename for item in entries}) == len(entries))
    total = 0
    for item in entries:
        name = item.filename.lower()
        require(not item.flag_bits & 1, LOCKED)
        require(not name.startswith("/") and ".." not in name.split("/") and "\\" not in name)
        require(not name.endswith((".bin", ".exe", ".vba")) and "activex" not in name,
                "Макросы и активное содержимое не поддерживаются.")
        total += item.file_size
        require(total <= STYLE["max_unpacked"] and item.file_size <= max(65536, item.compress_size * 250), LIMIT)
    require(b"macroenabled" not in book.read("[Content_Types].xml").lower(), "Документ содержит макросы.")
    return book


def docx(book, record):
    document = fromstring(book.read("word/document.xml"))
    count = 0
    for number, p in enumerate(document.findall(".//{*}p"), 1):
        count += len(p.findall(".//{*}lastRenderedPageBreak"))
        count += sum(any(k.endswith("}type") and v == "page" for k, v in node.attrib.items())
                     for node in p.findall(".//{*}br"))
        require(count < STYLE["max_pages"] and number <= 3000, LIMIT)
        record(f"абз. {number}", "".join(t.text or "" for t in p.findall(".//{*}t")))


def xlsx(book, record):
    values = []
    if "xl/sharedStrings.xml" in book.namelist():
        strings = fromstring(book.read("xl/sharedStrings.xml"))
        values = ["".join(el.text or "" for el in s.findall(".//{*}t")) for s in strings]
    links = fromstring(book.read("xl/_rels/workbook.xml.rels"))
    paths = {r.attrib["Id"]: r.attrib["Target"] for r in links if r.get("TargetMode") != "External"}
    sheets = fromstring(book.read("xl/workbook.xml")).findall(".//{*}sheet")
    require(0 < len(sheets) <= STYLE["max_pages"], LIMIT)
    for sheet in sheets:
        rel = next(v for k, v in sheet.attrib.items() if k.endswith("}id"))
        path = posixpath.normpath(posixpath.join("xl", paths[rel])).lstrip("/")
        require(path.startswith("xl/worksheets/"))
        cells = fromstring(book.read(path)).findall(".//{*}c")
        for cell in cells:
            ref = cell.attrib["r"]
            require(re.fullmatch(r"[A-Z]{1,3}[1-9][0-9]{0,6}", ref))
            if cell.find("{*}f") is not None:
                value = "[формула не вычислялась]"
            elif cell.get("t") == "inlineStr":
                value = "".join(el.text or "" for el in cell.findall(".//{*}t"))
            else:
                value = cell.findtext("{*}v", "")
                if cell.get("t") == "s":
                    require(value.isdecimal())
                    value = values[int(value)]
            # Keep the OOXML lexical value, including trailing zeros and long IDs.
            record(f"{sheet.attrib['name']}!{ref}", value)


def voice_pcm(data, *, max_seconds=None):
    import numpy as np

    with sf.SoundFile(io.BytesIO(data)) as audio:
        require(audio.format in ("OGG", "WAV", "FLAC") and audio.channels in (1, 2))
        limit = STYLE["max_audio_seconds"] if max_seconds is None else min(max_seconds, STYLE["max_audio_seconds"])
        require(8000 <= audio.samplerate <= 96000 and 0 < audio.frames <= limit * audio.samplerate, LIMIT)
        samples = audio.read(dtype="float32", always_2d=True).mean(axis=1)
        require(len(samples) == audio.frames and np.isfinite(samples).all())
        if audio.samplerate != 16000:
            samples = np.interp(np.arange(0, len(samples), audio.samplerate/16000), np.arange(len(samples)), samples)
        return (np.clip(samples, -1, 1) * 32767).astype("<i2").tobytes()


def voice(data):
    pcm = voice_pcm(data)

    lib = c.CDLL("/opt/atlas-voice/libvosk.so")
    lib.vosk_set_log_level(-1)
    lib.vosk_model_new.restype = c.c_void_p
    model = c.c_void_p(lib.vosk_model_new(b"/opt/atlas-voice/vosk-model-small-ru-0.22"))
    require(model.value, "Локальная модель речи недоступна.")
    lib.vosk_recognizer_new.restype = c.c_void_p
    recognizer = c.c_void_p(lib.vosk_recognizer_new(model, c.c_float(16000)))
    require(recognizer.value)
    lib.vosk_recognizer_result.restype = c.c_char_p
    lib.vosk_recognizer_final_result.restype = c.c_char_p
    parts = []
    for start in range(0, len(pcm), 8000):
        chunk = pcm[start:start+8000]
        ready = lib.vosk_recognizer_accept_waveform(recognizer, chunk, len(chunk))
        require(ready >= 0)
        if ready:
            parts.append(json.loads(lib.vosk_recognizer_result(recognizer))["text"])
    parts.append(json.loads(lib.vosk_recognizer_final_result(recognizer))["text"])
    lib.vosk_recognizer_free(recognizer)
    lib.vosk_model_free(model)
    result = " ".join(parts).strip()
    require(result, "Речь не распознана. Попробуй запись без фонового шума.")
    return result


def is_picture(kind, raw):
    return kind == "photo" or (kind == "document" and (
        raw.startswith((b"\x89PNG", b"\xff\xd8")) or (raw.startswith(b"RIFF") and raw[8:12] == b"WEBP")))


def read_part(kind, raw, number, facts, *, plain_text=False):
    def record(source, value):
        value = " ".join(value.split())
        if value:
            require(len(facts) < 2000 and len(value) <= 16384, LIMIT)
            require(len(source) <= 256 and "\x00" not in source + value)
            facts.append({"part": number, "source": source, "text": value})

    if kind == "voice":
        record("голос · распознано", voice(raw))
    elif is_picture(kind, raw):
        record("изображение · OCR", ocr(image(raw)) or "Текст на изображении не обнаружен.")
    elif raw.startswith(b"%PDF-"):
        pdf(raw, record)
    elif raw.startswith(b"PK\x03\x04"):
        with unpack(raw) as book:
            if "word/document.xml" in book.namelist():
                docx(book, record)
            else:
                xlsx(book, record)
    elif raw.startswith(b"\xd0\xcf\x11\xe0"):
        raise Problem("Зашифрованный или устаревший документ. Пришли открытую копию DOCX или XLSX.")
    else:
        text = raw.decode("utf-8-sig")
        require(not any(ord(ch) < 32 and ch not in "\t\r\n" for ch in text))
        try:
            dialect = csv.Sniffer().sniff(text[:4096], delimiters=",;\t")
        except csv.Error:
            require(plain_text)
            for row, line in enumerate(text.splitlines(), 1):
                record(f"текст · строка {row}", line)
            return
        for row, fields in enumerate(csv.reader(io.StringIO(text), dialect, strict=True), 1):
            require(len(fields) <= 256, LIMIT)
            count = len(facts)
            record(f"строка {row}", " | ".join(fields))
            if len(facts) > count:
                facts[-1]["cells"] = [" ".join(field.split()) for field in fields]


def export(fmt, lines):
    buffer = io.BytesIO()
    if fmt == "pdf":
        from reportlab.pdfbase import pdfmetrics
        from reportlab.pdfbase.ttfonts import TTFont
        from reportlab.pdfgen.canvas import Canvas
        pdfmetrics.registerFont(TTFont("Body", FONT+".ttf"))
        canvas = Canvas(buffer, pagesize=(595, 842))
        canvas.setTitle(STYLE["title"])
        y = 0
        for line in lines:
            for segment in textwrap.wrap(line, width=69):
                if y < 58:
                    if y:
                        canvas.showPage()
                    require(canvas.getPageNumber() <= STYLE["max_pages"], LIMIT)
                    canvas.setFillColor(STYLE["ink"])
                    canvas.rect(0, 756, 595, 86, stroke=0, fill=1)
                    canvas.setFillColor(STYLE["accent"])
                    canvas.setFont("Body", 20)
                    canvas.drawString(44, 790, STYLE["title"])
                    canvas.setFillColor(STYLE["ink"])
                    canvas.setFont("Body", 11)
                    canvas.drawString(510, 28, str(canvas.getPageNumber()))
                    y = 714
                canvas.drawString(44, y, segment)
                y -= 18
            y -= 8
        canvas.save()
    elif fmt == "xlsx":
        import xlsxwriter
        with xlsxwriter.Workbook(buffer, {"in_memory": True, "strings_to_formulas": False,
                                          "strings_to_urls": False}) as book:
            sheet = book.add_worksheet("Материалы")
            header = book.add_format({"font_name": STYLE["font"], "bold": True, "bg_color": STYLE["ink"],
                                      "font_color": STYLE["accent"]})
            body = book.add_format({"font_name": STYLE["font"], "text_wrap": True, "valign": "top"})
            sheet.freeze_panes(1, 0)
            sheet.set_column(0, 0, 90)
            sheet.write_string(0, 0, STYLE["title"], header)
            for i, line in enumerate(lines, 1):
                require(sheet.write_string(i, 0, line, body) == 0, LIMIT)
                sheet.set_row(i, min(320, 18*(1+len(line)//80)))
    else:
        from docx import Document
        from docx.shared import RGBColor
        doc = Document()
        doc.styles["Normal"].font.name = STYLE["font"]
        doc.styles["Title"].font.name = STYLE["font"]
        doc.styles["Title"].font.color.rgb = RGBColor.from_string(STYLE["ink"][1:])
        doc.add_heading(STYLE["title"], 0)
        for line in lines:
            doc.add_paragraph(line)
        doc.save(buffer)
    return buffer.getvalue()


def font(size, bold=False):
    return ImageFont.truetype(FONT+("-Bold" if bold else "")+".ttf", size)


def illustration(mode, value, files):
    ink, accent, paper = STYLE["ink"], STYLE["accent"], STYLE["paper"]
    canvas = Image.new("RGB", (1200, 720), ink)
    draw = ImageDraw.Draw(canvas)
    if mode == "chart":
        tokens = value.split()
        require(2 <= len(tokens) <= 16 and all(re.fullmatch(r"-?\d{1,12}(\.\d{1,8})?", x) for x in tokens),
                "Пришли 2–16 значений через пробел, например /chart 10 14 12.")
        values = list(map(Decimal, tokens))
        lo, hi = min(values+[Decimal(0)]), max(values+[Decimal(0)])
        require(lo < hi, "Все значения равны нулю.")
        draw.text((64, 46), "Данные владельца", font=font(44, True), fill=paper)
        for i in range(5):
            n = lo + (hi-lo)*i/4
            y = 598 - 110*i
            draw.line((250, y, 1130, y), fill="#486078", width=2)
            draw.text((226, y), f"{n:.8g}", font=font(19), fill=paper, anchor="rm")
        points = [(250+round(880*i/(len(values)-1)), 598-round((v-lo)*440/(hi-lo))) for i, v in enumerate(values)]
        draw.line(points, fill=accent, width=5, joint="curve")
        for i, (x, y) in enumerate(points, 1):
            draw.ellipse((x-7, y-7, x+7, y+7), fill=accent)
            draw.text((x, 645), str(i), font=font(20), fill=paper, anchor="mm")
    else:
        require(value and len(value) <= 96, "Укажи подпись до 96 символов.")
        if mode == "edit":
            require(len(files) == 1, "Приложи фото и добавь подпись /edit Новый заголовок.")
            photo = image(base64.b64decode(files[0]["data"], validate=True))
            canvas.paste(ImageOps.fit(photo, (1200, 470)), (0, 0))
            area, start, width = (60, 490), 54, 1050
        else:
            for x, y, r, color in [(1030, 375, 370, "#1D4560"), (1010, 375, 293, "#22637A"),
                                    (990, 375, 215, accent), (955, 375, 140, ink)]:
                draw.ellipse((x-r, y-r, x+r, y+r), fill=color)
            if mode == "illustration":
                for i in range(9):
                    x = 895+(i % 3)*60
                    y = 313+(i // 3)*60
                    draw.rounded_rectangle((x, y, x+37, y+37), radius=9, fill=paper if i%2 else accent)
            draw.text((65, 65), "A T L A S", font=font(32, True), fill=accent)
            draw.line((66, 144, 186, 144), width=7, fill=accent)
            area, start, width = (64, 220), 78, 555
        for size in range(start, 18, -2):
            face = font(size, True)
            title = textwrap.fill(value, width=int(width/(size*.66)))
            box = draw.multiline_textbbox(area, title, font=face, spacing=12)
            if box[2]-area[0] <= width and box[3] < 680:
                draw.multiline_text(area, title, font=face, fill=paper, spacing=12)
                break
        else:
            raise Problem("Сократи заголовок.")
    buffer = io.BytesIO()
    canvas.save(buffer, "PNG")
    return buffer.getvalue()


def report_image(snapshot):
    lines, counts = snapshot["lines"], snapshot["counts"]
    metrics = snapshot.get("metrics", {})
    ink, accent, paper = STYLE["ink"], STYLE["accent"], STYLE["paper"]
    canvas = Image.new("RGB", (1200, 700), ink)
    draw = ImageDraw.Draw(canvas)

    def label(x, y, value, size, color=paper, bold=False, width=1072):
        while size > 14 and draw.textlength(value, font=font(size, bold)) > width:
            size -= 1
        draw.text((x, y), value, font=font(size, bold), fill=color)

    label(64, 36, lines[0], 38, bold=True)
    label(64, 96, lines[1], 25, accent)
    if metrics:
        label(64, 151, lines[4], 26)
        columns = [("Аудитория канала", "members"), ("Публикации за период", "publications"),
                   ("Открытые идеи", "open_ideas")]
        for i, (title, key) in enumerate(columns):
            x = 64 + i*368
            number = metrics[key]
            label(x, 208, title, 23, width=334)
            label(x, 242, "—" if number is None else str(number), 54, accent, True, 334)
        draw.line((64, 337, 1136, 337), fill="#456074", width=2)
    if metrics.get("boards", True):
        label(64, 365, "Задачи на досках" + (" · есть демо-данные" if metrics.get("board_demo") else ""),
              24, bold=True)
        for i, stage in enumerate(["Идеи", "Запланировано", "В работе", "Готово"]):
            y = 422 + i*48
            draw.text((64, y), stage, font=font(24), fill=paper)
            draw.rounded_rectangle((366, y+8, 996, y+24), 8, fill="#32435a")
            if counts[i]:
                width = max(4, round(630*counts[i]/max(counts)))
                draw.rounded_rectangle((366, y+8, 366+width, y+24), min(8, width//2), fill=accent)
            draw.text((1136, y), str(counts[i]), anchor="ra", font=font(24, True), fill=paper)
    else:
        for i, item in enumerate([lines[3], *lines[6].splitlines()[1:], lines[7]]):
            label(64, 374 + i*60, item, 26)
    label(64, 638, lines[-1], 21, accent)
    buffer = io.BytesIO()
    canvas.save(buffer, "PNG")
    return buffer.getvalue()


def render_report(snapshot, fmt):
    lines = snapshot["lines"]
    caption = "\n".join(lines)
    require(len(caption) <= 1024, LIMIT)
    if fmt == "png":
        payload = report_image(snapshot)
    else:
        require(fmt in ("pdf", "xlsx"))
        payload = export(fmt, [item for line in lines + snapshot["details"] for item in line.splitlines()])
    require(len(payload) <= 5 << 20, LIMIT)
    artifact = {"facts": [{"part": 1, "source": "Atlas", "text": line} for line in lines],
                "caption": caption, "kind": "photo" if fmt == "png" else "document",
                "name": "atlas."+fmt, "data": base64.b64encode(payload).decode("ascii")}
    return {"text": caption, "material": artifact}


def media_bytes(part):
    raw = base64.b64decode(part["data"], validate=True)
    require(0 < len(raw) <= 4 << 20, LIMIT)
    return raw


def vision_images(pictures, local_facts=None):
    require(1 <= len(pictures) <= 3, "Пришли до трёх изображений за раз. Вложения модели не отправлял.")
    allowance = (512 << 10) // len(pictures)
    images = []
    for raw in pictures:
        src = image(raw)
        if local_facts is not None:
            # /study files uses a locally recognized fee. Never put it in the model's question.
            try:
                text = " ".join(ocr(src.copy()).split())
                if text and len(text) <= 16384 and "\x00" not in text:
                    local_facts.append(dict(part=1, source="изображение · OCR", text=text))
            except Exception:
                # Local OCR is optional. Its failure must not discard a valid image.
                pass
        # Reduce quality before shrinking to keep chart labels readable. Drop EXIF and ICC.
        src.info.clear()
        for side, quality in ((1536, 90), (1536, 78), (1200, 76), (960, 72), (720, 68), (512, 64), (320, 64)):
            src.thumbnail((side, side), Image.Resampling.LANCZOS)
            buf = io.BytesIO()
            src.save(buf, "JPEG", quality=quality)
            if buf.tell() <= allowance:
                break
        require(buf.tell() <= allowance, LIMIT)
        images.append(base64.b64encode(buf.getvalue()).decode())
    return images


def prepare_media(request):
    if request["prepare"] == "vision":
        parts = request["files"]
        require(1 <= len(parts) <= 3, LIMIT)
        images = vision_images([media_bytes(part) for part in parts])
        return {"text": "Подготовлено", "material": {"images": images}}

    import wave
    part, = request["files"]
    raw = media_bytes(part)
    buf = io.BytesIO()
    with wave.open(buf, "wb") as target:
        target.setparams((1, 2, 16000, 0, "NONE", ""))
        target.writeframes(voice_pcm(raw))
    require(buf.tell() <= 4 << 20, LIMIT)
    return {"text": "Подготовлено", "material": {"input": base64.b64encode(buf.getvalue()).decode()}}


def cover_traits(src):
    """Describe layout and color locally without OCR or transmitting pixel data."""
    shape = ("горизонтальный" if src.width > 1.15 * src.height else
             "вертикальный" if src.height > 1.15 * src.width else "квадратный")
    small = src.resize((96, 96), Image.Resampling.BOX)
    colors = small.quantize(colors=5).convert("RGB").getcolors()
    palette = ", ".join("#%02X%02X%02X" % color for _, color in sorted(colors, reverse=True)[:3])
    gray = small.convert("L")
    stats = ImageStat.Stat(gray)
    light = "светлая" if stats.mean[0] >= 155 else "тёмная" if stats.mean[0] <= 100 else "средняя яркость"
    contrast = "высокий" if stats.stddev[0] > 65 else "низкий" if stats.stddev[0] < 35 else "умеренный"
    # Ignore the filter border. Detail density distinguishes empty space from
    # busy title blocks without interpreting the subject of the last post.
    edges = gray.filter(ImageFilter.FIND_EDGES).crop((3, 3, 93, 93))
    columns = [ImageStat.Stat(edges.crop((x, 0, x+30, 90))).mean[0] for x in (0, 30, 60)]
    rows = [ImageStat.Stat(edges.crop((0, y, 90, y+30))).mean[0] for y in (0, 30, 60)]
    focus = []
    for scores, labels in ((columns, ("слева", "по центру", "справа")), (rows, ("вверху", "посередине", "внизу"))):
        if max(scores) > 1.3 * (sum(scores) / 3):
            focus.append(labels[scores.index(max(scores))])
    location = " ".join(focus) or "равномерно по кадру"
    density = "минималистичная" if sum(rows) < 30 else "детализированная"
    return f"{shape} кадр, палитра {palette}, {light}, контраст {contrast}, {density} композиция, детали {location}"


def compact(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def fit_excerpt(fact, available):
    """Include the JSON envelope, escaping and comma in each excerpt's byte allowance."""
    excerpt = dict(part=fact["part"], source=fact["source"], text=fact["text"])
    size = len(compact(excerpt).encode()) + 1
    if size <= available:
        return excerpt, size

    room = available - len(compact(dict(excerpt, text="…")).encode()) - 1
    if room < 12:
        return None, 0
    snippet = fact["text"].encode()[:room].decode(errors="ignore")
    while snippet:
        excerpt["text"] = snippet + "…"
        size = len(compact(excerpt).encode()) + 1
        if size <= available:
            return excerpt, size
        snippet = snippet[:len(snippet)//2]
    return None, 0


def attachment_question(question, facts, image_parts):
    limit = 4000 if len(image_parts) == 3 else 10 << 10
    too_long = "Сократи вопрос или раздели вложения. Весь запрос не помещается, файлы модели не отправлял."
    if not facts:
        require(len(question.encode()) <= limit, too_long)
        return question

    # Keep instructions separate from quoted file data and locally computed results.
    payload = {"question": question, "excerpts": []}
    if image_parts:
        payload["image_parts"] = image_parts
    if answer := compare(question, facts):
        payload["comparison"] = answer

    groups = {}
    for fact in facts:
        groups.setdefault(fact["part"], []).append(fact)
    words = set(re.findall(r"\w{3,}", question.casefold()))

    def priority(fact):
        # Include the CSV header, then prefer rows matching the owner's question.
        matches = words.intersection(re.findall(r"\w{3,}", fact["text"].casefold()))
        return fact["source"] != "строка 1", -len(matches)

    remaining = limit - len(compact(payload).encode())
    for index, group in enumerate(groups.values()):
        # Reserve a share for each file, even if an earlier document fills its share.
        available = remaining // (len(groups) - index)
        selected = []
        for fact in sorted(group, key=priority):
            if available < 48:
                break
            excerpt, size = fit_excerpt(fact, available)
            if excerpt:
                selected.append(excerpt)
            available -= size
            remaining -= size
        require(selected, too_long)
        payload["excerpts"].extend(selected)
    result = compact(payload)
    require(len(result.encode()) <= limit, too_long)
    return result


def prepare_attachment(files):
    require(1 <= len(files) <= 10, "Пришли от одного до десяти вложений.")
    caption = "\n".join(part["caption"] for part in files if part.get("caption"))
    require("\x00" not in caption and len(caption) <= 1024,
            "Сократи подписи к вложениям до 1024 символов в сумме. Файлы модели не отправлял.")
    question = caption if caption.strip() else "Проанализируй вложения и кратко объясни главное."
    pictures, image_parts, facts = [], [], []
    total = 0
    for number, part in enumerate(files, 1):
        kind = part["kind"]
        require(kind in ("photo", "document", "voice"))
        raw = media_bytes(part)
        total += len(raw)
        require(total <= 8 << 20, LIMIT)
        if is_picture(kind, raw):
            pictures.append(raw)
            image_parts.append(number)
            continue
        count = len(facts)
        read_part(kind, raw, number, facts, plain_text=True)
        require(len(facts) > count, f"Во вложении {number} нет читаемых данных. Файлы модели не отправлял.")

    question = attachment_question(question, facts, image_parts)
    local_facts = facts if len(files) == 1 and not caption.strip() else None
    images = vision_images(pictures, local_facts) if pictures else []
    material = dict(question=question, images=images, facts=facts, caption=caption)
    require(len(json.dumps(material, ensure_ascii=False).encode()) < 7 << 20, LIMIT)
    return {"text": "OK", "material": material}


def failure(error):
    if isinstance(error, Problem):
        return {"text": str(error)}
    if isinstance(error, (MemoryError, subprocess.TimeoutExpired, Image.DecompressionBombError)):
        return {"text": LIMIT}
    return {"text": BROKEN}


def process(request):
    if request.get("prepare") == "studio_audio":
        part, = request["files"]
        require(part.get("kind") == "document" and part.get("caption") == "/studio audio")
        try:
            pcm = voice_pcm(media_bytes(part), max_seconds=30)
            require(0 < len(pcm) <= 960000 and len(pcm) % 2 == 0)
        except (Problem, RuntimeError, ValueError):
            return {"text": "Пришли исправный WAV, OGG или FLAC до 30 секунд и до 4 МиБ."}
        return {"studio_pcm": base64.b64encode(pcm).decode("ascii")}
    if request.get("prepare") == "attachment":
        try:
            return prepare_attachment(request["files"])
        except Exception as error:
            # Never return a partial album when one of the files fails to decode.
            return failure(error)
    if "channel_thumbnail" in request:
        src = image(base64.b64decode(request["channel_thumbnail"], validate=True))
        return {"text": "OK", "material": {"visual": cover_traits(src)}}
    if "prepare" in request:
        return prepare_media(request)
    if "decision" in request:
        return layouts.signal_card(request["market"], request["decision"], request["op"],
                                   request.get("explanation"), request.get("replay"))
    if "market" in request:
        try:
            return layouts.market_chart(request["market"])
        except ValueError:
            return {"text": "Подписи не помещаются на графике. Попробуй другую пару."}
    if "signal_demo" in request:
        return layouts.signal_demo(request["signal_demo"])
    if "lesson" in request:
        return lessons.render(request["lesson"], command)
    if "web" in request:
        return {"text": "OK", "material": research(request["web"])}
    if 'feeds' in request:
        return parse_feeds(request['feeds'])
    if "report" in request:
        return render_report(request["report"], request["format"])
    if "generated" in request:
        raw = base64.b64decode(request["generated"], validate=True)
        require(raw.startswith(b"\x89PNG\r\n\x1a\n") and len(raw) <= 4 << 20)
        image(raw)
        return {"text": "Изображение готово.", "material": {
            "facts": [], "caption": request["prompt"], "kind": "photo", "name": "atlas-ai.png",
            "data": request["generated"]}}
    if "preview" in request:
        src = image(base64.b64decode(request["preview"], validate=True))
        src.thumbnail((1200, 900))
        buffer = io.BytesIO()
        src.save(buffer, "PNG")
        return {"text": request["text"], "material": {
            "facts": [], "caption": request["text"], "kind": "photo", "name": "atlas.png",
            "data": base64.b64encode(buffer.getvalue()).decode("ascii")}}
    files = request.get("files", [])
    require(len(files) <= 10, LIMIT)
    captions = [f["caption"] for f in files if f.get("caption")]
    title = request.get("text", "") if not files else "\n".join(captions)
    verb, _, value = title.partition(" ")
    mode = verb[1:] if verb.startswith("/") else ""
    if mode == "compare":
        mode = ""
    facts = []
    artifact = {"facts": facts, "caption": title[:1024]}
    if mode in ("cover", "illustration", "edit", "chart"):
        payload = illustration(mode, value.strip(), files)
        artifact.update(kind="photo", name="atlas.png", data=base64.b64encode(payload).decode("ascii"))
        text = "График по заданным значениям." if mode == "chart" else "Изображение подготовлено локально."
    else:
        for i, part in enumerate(files, 1):
            read_part(part["kind"], media_bytes(part), i, facts)
        if not files and (not mode or not value.strip()):
            facts.extend(request.get("facts", []))
        lines = [f"{f['part']} · {f['source']} — {f['text']}" for f in facts]
        if mode in ("pdf", "docx", "xlsx"):
            if value.strip():
                lines = value.splitlines() + (lines if files else [])
            require(lines, "Добавь текст после команды или пришли файл для разбора.")
            payload = export(mode, lines)
            artifact.update(kind="document", name="atlas."+mode, data=base64.b64encode(payload).decode("ascii"))
            text = "Документ подготовлен локально."
        elif mode == "analyze" and files:
            require(lines and value.strip(), "Добавь вопрос после /analyze и прикрепи читаемый документ.")
            # Only the selected lines leave the sandbox. Never send the raw file.
            words = {word.lower() for word in re.findall(r"\w{3,}", value)}
            def score(index):
                return -sum(word in facts[index]["text"].lower() for word in words)
            selected = sorted(range(len(facts)), key=score)[:8]
            artifact["excerpts"] = [dict(index=i, text=facts[i]["text"][:360]) for i in selected]
            text = compare(value, facts) or "По материалу"
        elif not mode and (answer := compare(title, facts)):
            text = answer
        elif not mode and not files:
            return {"text": "В этом проекте нет подходящей таблицы. Пришли CSV и вопрос."}
        else:
            require(lines, "Не нашёл читаемых данных.")
            # Keep a reference for each member even when one document is long.
            limit = 3200 // max(1, len(files))
            highlights = [next((line for line in lines if line.startswith(f"{i} · ")), "")
                          for i in range(1, len(files)+1)]
            shown = set(highlights)
            previews = [line[:limit]+"…" if len(line) > limit else line for line in highlights if line]
            body = "\n".join(previews + [line for line in lines if line not in shown])
            text = (("Подпись — "+title[:500]+"\n") if title else "") + "Извлечено из материалов\n" + body[:3300]
            if any(f["source"] == "изображение · OCR" for f in facts):
                text += "\nЛокально распознал только текст. Изображение модели не отправлял."
    if "data" in artifact:
        require(len(payload) <= 5 << 20, LIMIT)
    require(len(json.dumps(artifact, ensure_ascii=False).encode()) < 7 << 20, LIMIT)
    return {"text": text, "material": artifact}


if __name__ == "__main__":
    try:
        restrict(voice=sys.argv[1:] == ['--voice'])
    except Exception:
        print(json.dumps({"text": "Изоляция обработчика недоступна. Разбор остановлен."}))
        sys.exit(0)
    try:
        response = process(json.load(sys.stdin))
    except Exception as error:
        response = failure(error)
    print(json.dumps(response, ensure_ascii=False))
