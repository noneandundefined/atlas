"""Check the real PDF raster and deliberately break the template invariants."""
import base64
from io import BytesIO
import subprocess
import sys

from PIL import Image

sys.path.insert(0, "scripts")
from lessons import Page, render
from materials import command


def rejected(function, *args):
    try:
        function(*args)
    except ValueError:
        return
    raise AssertionError("invalid layout accepted")


figures = dict(buy="10000,00", sell="10200,00", rate="0,10", first="10,00", second="10,20",
               gross="200,00", fees="20,20", net="179,80")
lesson = dict(format="pdf", style="blue", language="ru", level="advanced", page=0, limit=5,
              data={"sections": [{"title": "Sample", "body": "Example", "figures": figures}]})
for number in range(1, 6):
    lesson.update(limit=number, language="en" if number % 2 == 0 else "ru")
    pdf = base64.b64decode(render(lesson, command)["material"]["data"])
    text = subprocess.check_output(["pdftotext", "-", "-"], input=pdf).decode()
    assert text.count("\f") == number and text.count("?") == 3
    assert "179,80" in text.replace(".", ",")
figures["net"] = "190,00"
assert "material" not in render(lesson, command)

page = Page("blue")
page.label("Title", 20, 40, 50, "#111111")
rejected(page.label, "Body", 20, 45, 50, "#111111")
rejected(page.label, "Clipped", 20, 499, 80, "#111111")
rejected(page.compose, ("Heading", "Note", "0", [], [1]), 0, 1, lesson, [], [])
page.height = 200
buf = BytesIO()
Image.new("RGB", (1080, 400), "white").save(buf, "PNG")
rejected(page.verify, buf.getvalue())
print("layouts: validated 1–5 pages, incorrect total, clipping, overlap, orphan heading and blank page")
