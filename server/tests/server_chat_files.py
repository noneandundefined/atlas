"""Exercise the chat decoder with synthetic files in the server-runtime image."""
from base64 import b64decode, b64encode
from io import BytesIO
import json
from pathlib import Path
import subprocess
import sys
import unittest
from zipfile import ZIP_DEFLATED, ZipFile

from docx import Document
from PIL import Image, PngImagePlugin
from reportlab.pdfgen.canvas import Canvas
from xlsxwriter import Workbook

HELPER = Path(__file__).resolve().parents[1] / "deploy/server_chat_files.py"
if not HELPER.is_file() and Path(__file__).parent == Path("/checks"):
    HELPER = Path("/atlas/deploy/server_chat_files.py")


def attachment(name, raw):
    return {"name": name, "base64": b64encode(raw).decode()}


def photo(fmt):
    data = BytesIO()
    image = Image.new("RGBA", (1800, 900), (43, 74, 232, 220))
    metadata = PngImagePlugin.PngInfo()
    metadata.add_text("Comment", "test-camera-metadata")
    image.convert("RGB").save(data, format=fmt, pnginfo=metadata)
    return data.getvalue()


def pdf(value):
    data = BytesIO()
    doc = Canvas(data, pagesize=(600, 800))
    for line in value:
        doc.drawString(40, 750, line)
        doc.showPage()
    doc.save()
    return data.getvalue()


def docx():
    data = BytesIO()
    document = Document()
    document.add_paragraph("Ставка\t12 %")
    document.add_table(rows=1, cols=1).cell(0, 0).text = "Таблица"
    document.save(data)
    return data.getvalue()


def xlsx():
    data = BytesIO()
    with Workbook(data, {"in_memory": True}) as book:
        sheet = book.add_worksheet("Квартал")
        sheet.write_string("B1", "1234567890123456789")
        sheet.write_number("C2", 28)
        sheet.write_formula("C3", "=C2*2")
    return data.getvalue()


def archive(xml, name="word/document.xml"):
    data = BytesIO()
    with ZipFile(data, "w", compression=ZIP_DEFLATED) as book:
        book.writestr("[Content_Types].xml", "<Types/>")
        book.writestr(name, xml)
    return data.getvalue()


class ChatFiles(unittest.TestCase):
    def decode(self, files):
        run = subprocess.run(
            [sys.executable, "-I", "-B", str(HELPER)],
            input=json.dumps(files).encode(), capture_output=True, timeout=20, check=True,
        )
        self.assertFalse(run.stderr)
        self.assertLessEqual(len(run.stdout), 9 << 20)
        return json.loads(run.stdout)

    def reject(self, files, code="attachment_unreadable"):
        self.assertEqual(self.decode(files), {"error": code})

    def test_text_and_images(self):
        files = [attachment("имя.py", "if ok:\n    print('привет')".encode("utf-8-sig")),
                 attachment("скрин\u202f1.PNG", photo("PNG")), attachment("chart.jpg", photo("JPEG")),
                 attachment("one.webp", photo("WEBP"))]
        result = self.decode(files)
        data = json.loads(result["text"])
        self.assertEqual(data[0], {"name": "имя.py", "text": "if ok:\n    print('привет')"})
        self.assertEqual(len(result["images"]), 3)
        for index, image in enumerate(result["images"], 1):
            self.assertEqual(data[index], {"name": files[index]["name"], "image_index": index})
            self.assertTrue(image.startswith("data:image/jpeg;base64,"))
            raw = b64decode(image.split(",", 1)[1], validate=True)
            self.assertNotIn(b"test-camera-metadata", raw)
            with Image.open(BytesIO(raw)) as clean:
                self.assertEqual(clean.size, (1600, 800))
                clean.verify()

    def test_documents(self):
        files = [attachment("таблица.xlsx", xlsx()), attachment("отчёт.docx", docx()),
                 attachment("brief.pdf", pdf(["First page", "Second page"])),
                 attachment("данные.csv", "Тикер;Цена\nTEST;24,50".encode("utf-16"))]
        result = self.decode(files)
        self.assertEqual(result["images"], [])
        sheet, word, pages, csv = [item["text"] for item in json.loads(result["text"])]
        self.assertIn("Квартал!B1 1234567890123456789", sheet)
        self.assertIn("Квартал!C2 28", sheet)
        self.assertIn("Квартал!C3 =C2*2 [формула без вычисления]", sheet)
        self.assertEqual(word, "Ставка\t12 %\nТаблица")
        self.assertEqual(pages, "First page\n\nSecond page")
        self.assertEqual(csv, "Тикер;Цена\nTEST;24,50")

    def test_malformed_input(self):
        good = attachment("ok.md", b"sample")
        for files in ([], [good] * 5, [attachment("../file.txt", b"data")],
                      [{"name": "bad.txt", "base64": "bad!"}], [attachment("bad.txt", b"\x00")],
                      [attachment("fake.png", photo("JPEG"))], [attachment("fake.pdf", b"%PDF-")],
                      [attachment("broken.pdf", pdf(["First page"])[:-10])],
                      [attachment("empty.pdf", pdf([""]))], [attachment("fake.docx", b"text")],
                      [attachment("bad.docx", archive(b"<!DOCTYPE doc><doc/>"))],
                      [attachment("big.docx", archive(b"A" * (1 << 20)))],
                      [good, attachment("bad.exe", b"data")]):
            self.reject(files)

    def test_boundaries(self):
        self.reject([attachment("big.txt", b"A" * ((6 << 20) + 1))])
        first = attachment("one.txt", b"A" * (24 << 10))
        second = attachment("two.txt", b"B" * (24 << 10))
        self.reject([first, second], "attachment_text_too_long")
        self.reject([attachment("long.pdf", pdf(["X" * 64] * 800))], "attachment_text_too_long")
        self.assertEqual(len(json.loads(self.decode([first])["text"])[0]["text"]), 24 << 10)


if __name__ == "__main__":
    unittest.main()
