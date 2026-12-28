"""Decode one chat turn in the offline media sandbox, using only stdin/stdout."""
from base64 import b64decode, b64encode
from io import BytesIO
import json
import os
from pathlib import Path
import posixpath
import re
import resource
import signal
import subprocess
import sys
import warnings
from zipfile import ZIP_DEFLATED, ZIP_STORED, ZipFile

from defusedxml.ElementTree import fromstring
from PIL import Image, ImageOps

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from media_sandbox import restrict

MAX_FILES = 4
MAX_BYTES = 6 << 20
MAX_TEXT = 48 << 10
MAX_PIXELS = 20_000_000
PICTURES = {"png": "PNG", "jpg": "JPEG", "jpeg": "JPEG", "webp": "WEBP"}
TEXT = set("txt md csv tsv json jsonl log py ts tsx js jsx html css sql yaml yml "
           "xml c h cpp hpp rs java go sh toml".split())


class TextTooLong(ValueError):
    pass


def require(condition):
    if not condition:
        raise ValueError()


def encode(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def picture(raw, fmt):
    with Image.open(BytesIO(raw), formats=[fmt]) as source:
        require(source.width * source.height <= MAX_PIXELS and not getattr(source, "is_animated", False))
        source.thumbnail((1600, 1600), Image.Resampling.LANCZOS)
        rgba = ImageOps.exif_transpose(source).convert("RGBA")

    # A fresh canvas discards metadata including camera location and comments.
    rgb = Image.new("RGB", rgba.size, "white")
    rgb.paste(rgba, mask=rgba.getchannel("A"))
    for quality in (90, 75, 58):
        target = BytesIO()
        rgb.save(target, "JPEG", quality=quality)
        if target.tell() <= MAX_BYTES // MAX_FILES:
            return "data:image/jpeg;base64," + b64encode(target.getvalue()).decode("ascii")
    raise ValueError()


def pdf(raw):
    require(raw.startswith(b"%PDF-") and b"%%EOF" in raw[-4096:])
    # The inherited file-size limit stops poppler before a large text layer
    # can exhaust memory. The anonymous files do not survive this process.
    with os.fdopen(os.memfd_create("text"), "w+b") as output, \
            os.fdopen(os.memfd_create("errors"), "w+b") as diagnostics:
        process = subprocess.run(
            ["/usr/bin/pdftotext", "-layout", "-enc", "UTF-8", "-", "-"],
            input=raw, stdout=output, stderr=diagnostics, timeout=6, check=False,
        )
        if output.tell() > MAX_TEXT:
            raise TextTooLong()
        require(process.returncode == 0)
        output.seek(0)
        pages = output.read().decode().removesuffix("\f").split("\f")
    require(any(page.strip() for page in pages))
    return "\n\n".join(page.strip() or "[Страница без текста]" for page in pages)


def xml(book, name):
    return fromstring(book.read(name), forbid_dtd=True)


def paragraphs(book):
    document = xml(book, "word/document.xml")
    require(document.tag.endswith("}document"))
    for paragraph in document.iterfind(".//{*}p"):
        line = []
        for node in paragraph.iter():
            if node.tag.endswith("}t"):
                line.append(node.text or "")
            elif node.tag.endswith("}tab"):
                line.append("\t")
            elif node.tag.endswith(("}br", "}cr")):
                line.append("\n")
        yield "".join(line)


def cells(book):
    strings = []
    if "xl/sharedStrings.xml" in book.namelist():
        table = xml(book, "xl/sharedStrings.xml")
        strings = ["".join(t.text or "" for t in s.iterfind(".//{*}t")) for s in table]
    relations = xml(book, "xl/_rels/workbook.xml.rels")
    paths = {r.attrib["Id"]: r.attrib["Target"] for r in relations if r.get("TargetMode") != "External"}
    workbook = xml(book, "xl/workbook.xml")
    for sheet in workbook.iterfind(".//{*}sheet"):
        relation = next(value for key, value in sheet.attrib.items() if key.endswith("}id"))
        path = posixpath.normpath(posixpath.join("xl", paths[relation])).lstrip("/")
        require(path.startswith("xl/worksheets/"))
        for cell in xml(book, path).iterfind(".//{*}c"):
            ref = cell.attrib["r"]
            require(re.fullmatch(r"[A-Z]{1,3}[1-9][0-9]{0,6}", ref))
            # Keep source digits intact. Do not execute formulas or trust cached results.
            if cell.find("{*}f") is not None:
                value = "=" + cell.findtext("{*}f") + " [формула без вычисления]"
            elif cell.get("t") == "inlineStr":
                value = "".join(t.text or "" for t in cell.iterfind(".//{*}t"))
            else:
                value = cell.findtext("{*}v", "")
                if cell.get("t") == "s":
                    require(value.isdecimal())
                    value = strings[int(value)]
            if value:
                yield f"{sheet.attrib['name']}!{ref} {value}"


def office(raw, ext):
    require(raw.startswith(b"PK\x03\x04"))
    with ZipFile(BytesIO(raw)) as book:
        entries = book.infolist()
        require(len(entries) <= 512 and len(set(book.namelist())) == len(entries))
        require(sum(entry.file_size for entry in entries) <= 24 << 20)
        for entry in entries:
            path = entry.filename.lower()
            require(not entry.flag_bits & 1 and entry.compress_type in (ZIP_DEFLATED, ZIP_STORED))
            require(not path.startswith("/") and "\\" not in path and ".." not in path.split("/"))
            require(not path.endswith((".bin", ".exe", ".vba")) and "activex" not in path)
            require(entry.file_size <= max(65536, entry.compress_size * 250))
        require(b"macroenabled" not in book.read("[Content_Types].xml").lower())
        lines = paragraphs(book) if ext == "docx" else cells(book)
        result = []
        size = 0
        for line in lines:
            size += len(line.encode()) + 1
            if size > MAX_TEXT:
                raise TextTooLong()
            result.append(line)
    return "\n".join(result)


def document(raw, ext):
    if ext == "pdf":
        text = pdf(raw)
    elif ext in ("docx", "xlsx"):
        text = office(raw, ext)
    else:
        require(ext in TEXT)
        text = raw.decode("utf-16" if raw.startswith((b"\xff\xfe", b"\xfe\xff")) else "utf-8-sig")
    if len(text) > MAX_TEXT:
        raise TextTooLong()
    require(text.strip() and all(ord(ch) >= 32 or ch in "\t\r\n" for ch in text))
    return text


def extract(files):
    require(isinstance(files, list) and 1 <= len(files) <= MAX_FILES)
    size = 0
    documents, images = [], []
    for file in files:
        name = file["name"]
        require(isinstance(name, str) and len(name.encode()) <= 255 and name.rfind(".") > 0)
        require(not re.search(r"[\x00-\x1f\x7f:/\\]", name))
        ext = name.rsplit(".", 1)[1].lower()
        raw = b64decode(file["base64"], validate=True)
        size += len(raw)
        require(raw and size <= MAX_BYTES)
        if ext in PICTURES:
            images.append(picture(raw, PICTURES[ext]))
            documents.append({"name": name, "image_index": len(images)})
        else:
            documents.append({"name": name, "text": document(raw, ext)})
    text = encode(documents)
    if len(text.encode()) > MAX_TEXT:
        raise TextTooLong()
    return {"text": text, "images": images}


def main():
    try:
        os.environ.clear()
        restrict()
        resource.setrlimit(resource.RLIMIT_AS, (384 << 20, 384 << 20))
        resource.setrlimit(resource.RLIMIT_FSIZE, (MAX_TEXT + 1, MAX_TEXT + 1))
        signal.alarm(17)
    except Exception:
        return {"error": "attachment_failed"}

    try:
        warnings.simplefilter("ignore")
        Image.MAX_IMAGE_PIXELS = MAX_PIXELS
        data = sys.stdin.buffer.read((9 << 20) + 1)
        require(len(data) <= 9 << 20)
        return extract(json.loads(data))
    except TextTooLong:
        return {"error": "attachment_text_too_long"}
    except (MemoryError, TimeoutError, subprocess.TimeoutExpired, FileNotFoundError):
        return {"error": "attachment_failed"}
    except Exception:
        return {"error": "attachment_unreadable"}


if __name__ == "__main__":
    sys.stdout.buffer.write(encode(main()).encode())
