"""Synthetic files only. No owner media or live Telegram requests."""
import urllib.request
from zipfile import ZipFile

from PIL import Image, ImageDraw, ImageFont
from reportlab.pdfgen.canvas import Canvas
from reportlab.lib.utils import ImageReader
import xlsxwriter
from docx import Document
import soundfile as sf
import numpy as np
import subprocess, io


def speech(text):
    data = subprocess.check_output(["espeak-ng", "-v", "ru", "-s", "145", "--stdout", text])
    samples, rate = sf.read(io.BytesIO(data))
    pcm = np.interp(np.arange(0, len(samples), rate/48000), np.arange(len(samples)), samples)
    clip = io.BytesIO()
    sf.write(clip, pcm, 48000, format="OGG", subtype="OPUS")
    return clip.getvalue()


def scan():
    image = Image.new("RGB", (880, 230), "white")
    font = ImageFont.truetype("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", 75)
    ImageDraw.Draw(image).text((65, 60), "ATLAS 2026", font=font, fill="black")
    return image


def pdf(pages=2, protected=False, scanned=False):
    data = io.BytesIO()
    canvas = Canvas(data, encrypt="fixture" if protected else None)
    for i in range(pages):
        if scanned:
            canvas.drawImage(ImageReader(scan()), 30, 400, 530, 150)
        else:
            canvas.drawString(40, 740, f"Report {i+1}")
        canvas.showPage()
    canvas.save()
    return data.getvalue()


def workbook():
    stream = io.BytesIO()
    with xlsxwriter.Workbook(stream, {"in_memory": True}) as book:
        sheet = book.add_worksheet("Отчёт")
        sheet.write_number("C5", 1234567)
        sheet.write_formula("C6", "=1+1")
    out = io.BytesIO()
    with ZipFile(stream) as book, ZipFile(out, "w") as fixture:
        for name in book.namelist():
            data = book.read(name)
            if name == "xl/worksheets/sheet1.xml":
                data = data.replace(b">1234567<", b">123456789012345678.0900<")
            fixture.writestr(name, data)
    return out.getvalue()


def fixtures():
    document = io.BytesIO()
    doc = Document()
    doc.add_paragraph("Проверка кириллицы")
    doc.save(document)
    picture = io.BytesIO()
    scan().save(picture, "PNG")
    macro = io.BytesIO()
    with ZipFile(macro, "w") as book:
        book.writestr("word/vbaProject.bin", b"fixture")
    csv = b"date,sum\n2026,1.0000\n"
    def expenses(start, end):
        return f"Месяц,Расходы\nНоябрь,{start}\nДекабрь,{end}\n".encode()

    return dict(rise=expenses(1000, 1250), fall=expenses(1000, 900), zero=expenses(0, 900),
                spring="Месяц,Расходы\nМарт,100\nАпрель,110\nМай,150\n".encode(),
                report=pdf(), locked=pdf(1, True), scan=pdf(1, scanned=True), pages=pdf(21),
                excel=workbook(), doc=document.getvalue(), macro=macro.getvalue(), bad=b"%PDF-broken",
                picture=picture.getvalue(), columns=csv, slow=csv, voice=speech("раз два три четыре пять"))


def upload(name, data):
    with urllib.request.urlopen("http://emulator:8090/fixtures/"+name, data, timeout=4) as response:
        assert response.status == 200
