"""Monochrome A4 handout made from the same immutable lesson as the reader."""

from datetime import date
from decimal import Decimal
import re
from xml.sax.saxutils import escape

from docx import Document
from docx.enum.text import WD_ALIGN_PARAGRAPH as Align
from docx.oxml import OxmlElement
from docx.oxml.ns import qn
from docx.opc.constants import RELATIONSHIP_TYPE
from docx.shared import Mm, Pt, RGBColor
from PIL import Image, ImageDraw, ImageFont
from reportlab.lib.enums import TA_CENTER, TA_JUSTIFY, TA_LEFT
from reportlab.lib.pagesizes import A4
from reportlab.lib.styles import ParagraphStyle
from reportlab.lib.units import mm
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.ttfonts import TTFont
from reportlab.platypus import (
    BaseDocTemplate, Frame, Image as Figure, KeepTogether, PageBreak, PageTemplate, Paragraph,
)

FONT = "/usr/share/fonts/truetype/dejavu/DejaVu"
SOURCE_TITLES = (
    "What is Risk?", "Stocks - FAQs", "Corporate Bonds", "Understanding Fees",
    "Asset Allocation and Diversification", "Compound Interest Calculator",
)
# Date the six bibliography entries were consulted, independent of the lesson date.
CHECKED = "28.12.2026"
LEFT, RIGHT, TOP, BOTTOM = 30, 15, 20, 20
WIDTH = 210 - LEFT - RIGHT
INDENT = 12.5
CAPTION = "Рисунок 1 — Стоимость вложения в рублях"


def illustration(data, path):
    image = Image.new("L", (1650, 420), 255)
    draw = ImageDraw.Draw(image)
    regular = ImageFont.truetype(FONT + "Serif.ttf", 39)
    bold = ImageFont.truetype(FONT + "Serif-Bold.ttf", 39)
    amounts = [Decimal(row["amount"]) for row in data]
    if len(amounts) != 3 or min(amounts) <= 0 or max(amounts) > 99999:
        raise ValueError("course_chart")
    for i, row in enumerate(data):
        y = 84 + 122 * i
        width = int(890 * amounts[i] / max(amounts))
        amount = f"{amounts[i]:,.0f}".replace(",", " ")
        draw.text((10, y), row["label"], fill=0, font=regular, anchor="lm")
        draw.rectangle((490, y-28, 490+width, y+28), fill=[230, 107, 181][i], outline=0, width=3)
        draw.text((1628, y), amount, fill=0, font=bold, anchor="rm")
    draw.line((490, 23, 490, 389), fill=0, width=3)
    image.save(path)


def word_template(title):
    doc = Document()
    doc.core_properties.author = "Atlas Investing"
    doc.core_properties.title = title
    doc.core_properties.language = "ru-RU"
    doc.core_properties.comments = ""
    page = doc.sections[0]
    page.page_width, page.page_height = Mm(210), Mm(297)
    page.left_margin, page.right_margin = Mm(LEFT), Mm(RIGHT)
    page.top_margin, page.bottom_margin = Mm(TOP), Mm(BOTTOM)
    page.footer_distance = Mm(10)
    page.different_first_page_header_footer = True
    for name in ("Normal", "Title", "Heading 1"):
        style = doc.styles[name]
        # Replace built-in theme fonts, colours and Title's bottom border.
        for child in ("w:pPr", "w:rPr"):
            node = style.element.find(qn(child))
            if node is not None:
                style.element.remove(node)
        style.font.name = "Times New Roman"
        style.font.size = Pt(14)
        style.font.color.rgb = RGBColor(0, 0, 0)
        style.font.bold = name != "Normal"
        fmt = style.paragraph_format
        fmt.line_spacing = 1.5
        fmt.space_after = Pt(0)
        fmt.space_before = Pt(0)
        fmt.widow_control = True
        if name == "Heading 1":
            outline = OxmlElement("w:outlineLvl")
            outline.set(qn("w:val"), "0")
            style.element.get_or_add_pPr().append(outline)

    footer = page.footer.paragraphs[0]
    footer.style = "Normal"
    footer.alignment = Align.CENTER
    field = OxmlElement("w:fldSimple")
    field.set(qn("w:instr"), "PAGE")
    footer._p.append(field)
    return doc


def folio(canvas, doc):
    if doc.page > 1:
        canvas.setFont("AtlasSerif", 12)
        canvas.drawCentredString((LEFT + WIDTH / 2) * mm, 10 * mm, str(doc.page))


def editions(folder, data, day, references):
    title = data["title"]
    doc = word_template(title)
    chart = folder / "chart.png"
    illustration(data["chart"], chart)
    for suffix in ("", "-Bold"):
        pdfmetrics.registerFont(TTFont("AtlasSerif" + suffix, FONT + "Serif" + suffix + ".ttf"))
    pdf = BaseDocTemplate(str(folder/"lesson.pdf"), author="Atlas Investing", title=title,
                          pagesize=A4, leftMargin=LEFT*mm, rightMargin=RIGHT*mm,
                          topMargin=TOP*mm, bottomMargin=BOTTOM*mm)
    frame = Frame(pdf.leftMargin, pdf.bottomMargin, pdf.width, pdf.height,
                  leftPadding=0, rightPadding=0, topPadding=0, bottomPadding=0)
    pdf.addPageTemplates([PageTemplate("handout", frames=[frame], onPage=folio)])
    story = []

    def paragraph(text, *, style="Normal", size=14, align=TA_JUSTIFY, before=0, after=0,
                  indent=INDENT, keep=False, single=False, url=None):
        text = re.sub(r"(?<=\d) (?=\d{3}\b|%|руб)", " ", text)
        bold = style != "Normal"
        p = doc.add_paragraph(style=style)
        p.alignment = {TA_CENTER: Align.CENTER, TA_LEFT: Align.LEFT, TA_JUSTIFY: Align.JUSTIFY}[align]
        fmt = p.paragraph_format
        fmt.first_line_indent = Mm(indent)
        fmt.space_after = Pt(after)
        fmt.keep_with_next = keep
        if single:
            fmt.line_spacing = 1.0
        fmt.space_before = Pt(before)
        run = p.add_run(text)
        run.font.size = Pt(size)

        content = escape(text)
        if url:
            link = OxmlElement("w:hyperlink")
            link.set(qn("r:id"), p.part.relate_to(url, RELATIONSHIP_TYPE.HYPERLINK, is_external=True))
            link.append(run._r)
            p._p.append(link)
            content = f'<link href="{url}">{content}</link>'
        # DejaVu Serif is wider than Times New Roman. Keep the same margins in both editions.
        points = max(12, size - (1 if bold else 2))
        pdf_style = ParagraphStyle(
            "Atlas", fontName="AtlasSerif-Bold" if bold else "AtlasSerif", fontSize=points,
            leading=points if single else points*1.5, alignment=align, firstLineIndent=indent*mm,
            spaceBefore=before, spaceAfter=after, keepWithNext=keep, allowWidows=0, allowOrphans=0,
        )
        story.append(Paragraph(content, pdf_style))
        return p

    def centered(text, **kwargs):
        return paragraph(text, align=TA_CENTER, indent=0, **kwargs)

    centered("ATLAS INVESTING")
    centered("Учебные материалы по основам инвестирования", after=95)
    centered(title, style="Title", size=19, after=12)
    centered(f"Курс {data['course']}     Тема {data['chapter']}", after=82)
    centered("ПЛАН УРОКА", after=12)
    for i, section in enumerate(data["sections"], 1):
        paragraph(f"{i}   {section['heading']}", align=TA_LEFT)
    if not data["reviewed"]:
        centered("Материал подготовлен моделью и требует проверки по источнику", size=12, before=16)
    centered(date.fromisoformat(day).strftime("%d.%m.%Y"), before=95)
    story.append(PageBreak())
    doc.add_page_break()

    for i, section in enumerate(data["sections"], 1):
        paragraph(f"{i}   {section['heading']}", style="Heading 1", align=TA_LEFT, before=12, after=6, keep=True)
        for block in section["text"].splitlines():
            if block.strip():
                paragraph(block.strip())
        if i == 3:
            drawing = doc.add_paragraph()
            drawing.alignment = Align.CENTER
            drawing.paragraph_format.keep_with_next = True
            drawing.paragraph_format.line_spacing = 1.0
            drawing.add_run().add_picture(str(chart), width=Mm(WIDTH))
            centered(CAPTION, size=12, single=True, after=6)
            story.append(KeepTogether([
                Figure(str(chart), width=WIDTH*mm, height=42*mm),
                story.pop(),
            ]))

    centered("ИСТОЧНИКИ ДЛЯ ЧТЕНИЯ", style="Heading 1", before=18, after=6, keep=True)
    for i, ref in enumerate(references, 1):
        url = data["sources"][i-1]
        entry = f"{i}   {SOURCE_TITLES[ref]} // Investor.gov. URL: {url} (дата обращения: {CHECKED})."
        paragraph(entry, indent=0, align=TA_LEFT, size=12, url=url).paragraph_format.keep_together = True
        story.append(KeepTogether([story.pop()]))
    pdf.build(story)
    doc.save(str(folder/"lesson.docx"))
