"""Local, measured PDF editions of one validated Education result."""
from decimal import Decimal
from io import BytesIO
from math import sin
import re

from PIL import Image
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.ttfonts import TTFont
from reportlab.pdfgen.canvas import Canvas

from layouts import FONT, artifact

WIDTH, HEIGHT, MARGIN = 595, 842, 44
SPAN = WIDTH - 2 * MARGIN
PAPER, SAND, MUTED = "#FAF7EE", "#EDE9DB", "#59625F"
THEMES = {"blue": ("#132D41", "#916120", "#E6BB72", "#5C8687"),
          "plum": ("#382438", "#854031", "#F1B282", "#98655D")}
LABELS = {
    "research": ("Разбор", "Case study"),
    "workbook": ("Практикум", "Workbook"),
    "dialogue": ("Вопросы и ответы", "Questions and answers"),
}


def skyline(canvas, top, height, theme, layout):
    """Original vector cover. The bridge and buildings are decorative, never price data."""
    ink, _, sun, water = theme
    c = canvas
    c.saveState()
    c.translate(0, HEIGHT-top)
    c.scale(1, -height/320)

    def rect(x, y, w, h, color):
        c.setFillColor(color)
        c.rect(x, y, w, h, stroke=0, fill=1)

    def path(points, color, weight=None):
        p = c.beginPath()
        p.moveTo(*points[0])
        for point in points[1:]:
            p.lineTo(*point)
        if weight:
            c.setStrokeColor(color)
            c.setLineWidth(weight)
        else:
            p.close()
            c.setFillColor(color)
        c.drawPath(p, stroke=bool(weight), fill=not weight)

    rect(0, 0, WIDTH, 320, "#E4D9BD")
    if layout == "dialogue":
        c.translate(WIDTH, 0)
        c.scale(-1, 1)
    sun_x = 242 if layout == "workbook" else 411
    c.setFillColor(sun)
    c.circle(sun_x, 87, 47, stroke=0, fill=1)
    for i in range(34):
        x = i * 139 % 530
        y = 12 + i * 43 % 147
        rect(x, y, 15 + i*11 % 48, 0.6, PAPER)
    for phase, base, color in [(3, 134, "#BDBDA4"), (8, 151, "#899F96"), (5, 174, water)]:
        ridge = [(x, base+18*sin(x/68+phase)+7*sin(x/29+phase)+2*sin(x/7)) for x in range(0, 596, 5)]
        path(ridge+[(595, 218), (0, 218)], color)
    for i in range(85):
        x = i*7
        h = (i*37 % 26)+6
        rect(x, 218-h, 6, h, "#466366")
    rect(0, 218, WIDTH, 102, water)
    for i in range(230):
        x, y = i*89 % WIDTH, 219 + i*41 % 101
        reflection = abs(x-sun_x) < (y-218)*0.45+5
        rect(x, y, min(WIDTH-x, 5+i*19 % 29), 1.1 if reflection else .7,
             sun if reflection else ("#AAB5A4" if i % 2 else "#335462"))
    for x, w, h in [(0, 79, 159), (66, 34, 120), (118, 21, 101), (182, 26, 48),
                    (399, 20, 42), (448, 37, 59), (520, 51, 96), (563, 32, 127),
                    (90, 35, 155), (130, 43, 82), (16, 51, 184)]:
        rect(x, 221-h, w, h, ink)
        rect(x, 221-h, w*.26, h, "#375362")
        if h > 135:
            rect(x+w*.16, 209-h, w*.68, 12, ink)
            rect(x+w*.46, 194-h, 2, 20, ink)
        for j in range(6, h-4, 7):
            rect(x+2, 221-h+j, w*.26-3, 1.4, "#77948C")
            for k in range(int(w*.3), w-3, 6):
                rect(x+k, 221-h+j, 3, 2, sun if (j*3+k) % 17 == 0 else "#41616C")
    if layout != "workbook":
        for a, b in [(20, 226), (226, 493), (493, 760)]:
            cable = []
            for x in range(a, min(b, WIDTH)+1):
                y = 94+330*(x-a)*(b-x)/(b-a)**2
                cable.append((x, y))
                if (x-a) % 8 == 0:
                    rect(x, y, .9, 198-y, ink)
            path(cable, ink, 2)
        for x in (226, 493):
            rect(x-6, 90, 12, 144, ink)
            rect(x-4, 94, 2, 102, water)
            rect(x-12, 222, 24, 13, ink)
        rect(0, 197, WIDTH, 8, ink)
        rect(0, 197, WIDTH, 1.2, sun)
    path([(0, 212), (142, 223), (196, 241), (321, 282), (374, 320), (0, 320)], ink)
    for i in range(16):
        path([(0, 221+i*6), (98, 231+i*5), (168+i*10, 248+i*4.5)], water, .8)
    path([(375, 268), (432, 268), (419, 276), (381, 276)], ink)
    path([(404, 216), (404, 264), (378, 264)], PAPER)
    path([(408, 228), (408, 264), (427, 264)], sun)
    c.restoreState()


class Overflow(ValueError):
    """Retry the same content with tighter spacing."""


class Sheet:
    def __init__(self, lesson, density):
        self.en = lesson["language"] == "en"
        self.mode = lesson.get("layout", "research")
        self.theme = THEMES[lesson["style"]]
        self.ink, self.gold, self.bright, self.water = self.theme
        self.tight = density == 2
        self.unit = [17, 15, 13][density]
        self.gap = [20, 13, 8][density]
        self.y = MARGIN
        self.boxes = []
        self.text = []
        self.shapes = []
        self.landscape = 0
        self.rect(0, 0, WIDTH, HEIGHT, PAPER)

    def tr(self, ru, en):
        return en if self.en else ru

    def rect(self, x, y, w, h, color):
        self.shapes.append((x, HEIGHT-y-h, w, h, color))

    def line(self, text, x, y, size, face="Regular", color=None, right=False):
        width = pdfmetrics.stringWidth(text, face, size)
        if right:
            x -= width
        box = (x, y, x+width, y+1.23*size)
        if x < MARGIN-.01 or box[2] > WIDTH-MARGIN+.01 or y < 16 or box[3] > HEIGHT-16:
            raise Overflow("Text outside margins")
        if any(x < b[2] and box[2] > b[0] and y < b[3] and box[3] > b[1] for b in self.boxes):
            raise Overflow("Overlapping lines")
        self.boxes.append(box)
        self.text.append((x, HEIGHT-y-size, text, face, size, color or self.ink))

    def draw(self, canvas):
        for x, y, w, h, color in self.shapes:
            canvas.setFillColor(color)
            canvas.rect(x, y, w, h, stroke=0, fill=1)
        if self.landscape:
            skyline(canvas, 62, self.landscape, self.theme, self.mode)
        for x, y, text, face, size, color in self.text:
            canvas.setFont(face, size)
            canvas.setFillColor(color)
            canvas.drawString(x, y, text)
        canvas.showPage()

    def rows(self, text, size, face, width):
        if not text.strip():
            raise ValueError("Empty paragraph")
        for paragraph in text.splitlines():
            row = ""
            for word in re.findall(r"\S+(?: ₽[.,]?)?", paragraph):
                trial = (row+" "+word).strip()
                if pdfmetrics.stringWidth(trial, face, size) <= width:
                    row = trial
                    continue
                if row:
                    yield row
                row = ""
                for char in word:
                    if pdfmetrics.stringWidth(row+char, face, size) > width:
                        yield row
                        row = ""
                    row += char
            if row:
                yield row

    def paragraph(self, text, size=None, face="Book", color=None, inset=0):
        size = size or self.unit
        for row in self.rows(text, size, face, SPAN-2*inset):
            self.line(row, MARGIN+inset, self.y, size, face, color)
            self.y += 1.42*size
        self.y += self.gap

    def masthead(self, source, number, total):
        for i, h in enumerate([8, 13, 19]):
            self.rect(MARGIN+i*6, 43-h, 4, h, self.gold)
        self.line("A T L A S", MARGIN+28, 25, 16, "Strong")
        self.line(LABELS[self.mode][self.en].upper(), WIDTH-MARGIN, 27, 11, "Strong", self.gold, True)
        self.rect(MARGIN, 62, SPAN, .8, self.gold)
        self.rect(MARGIN, 782, SPAN, .8, self.gold)
        self.line(source, MARGIN, 795, 11, "Regular", MUTED)
        self.line(f"{number:02}   /   {total:02}", WIDTH-MARGIN, 795, 11, "Strong", right=True)
        self.y = 85

    def cover(self, title, page, rate):
        self.landscape = 225 if self.tight else 320
        self.y = 62+self.landscape
        self.rect(0, self.y, WIDTH, 782-self.y, self.ink)
        self.y += self.gap+9
        label = self.tr("УЧЕБНЫЙ КУРС", "STUDY GUIDE") if rate else page[0]
        self.paragraph(label, 12, "Strong", self.bright)
        self.paragraph(title, 24 if self.tight else 34, "Strong", PAPER)
        for paragraph in page[3]:
            self.paragraph(paragraph, self.unit+1, "Book", PAPER)
        if rate:
            self.paragraph(rate, self.unit-1, "Strong", self.bright)

    def callout(self, label, value):
        size = self.unit-1
        pad = self.gap
        rows = list(self.rows(value, size, "Regular", SPAN-2*pad))
        height = pad*2+21+len(rows)*size*1.42
        self.rect(MARGIN, self.y, SPAN, height, SAND)
        self.rect(MARGIN, self.y, 3, height, self.gold)
        self.y += pad
        self.line(label, MARGIN+pad, self.y, 11, "Strong", self.gold)
        self.y += 21
        self.paragraph(value, size, "Regular", inset=pad)
        self.y += pad

    def table(self, rows, header):
        size = self.unit-2
        for index, (label, amount) in enumerate([header]+rows):
            bg = self.ink if index == 0 else (SAND if index % 2 else PAPER)
            fg = PAPER if index == 0 else self.ink
            self.rect(MARGIN, self.y, SPAN, size*2.7, bg)
            self.line(label, MARGIN+14, self.y+size*.7, size, "Regular", fg)
            self.line(amount, WIDTH-MARGIN-14, self.y+size*.7, size, "Strong", fg, True)
            self.y += size*2.7
        self.rect(MARGIN, self.y, SPAN, .7, self.gold)
        self.y += self.gap

    def fees(self, figures):
        values = [Decimal(figures[k].replace(",", ".")) for k in ("first", "second")]
        largest = max(values)
        pad = 18
        self.rect(MARGIN, self.y, SPAN, 144, self.ink)
        self.y += 16
        for name, value in zip([self.tr("Покупка", "Buy"), self.tr("Продажа", "Sell")], values):
            self.line(name, MARGIN+pad, self.y, 15, "Strong", PAPER)
            amount = str(value) if self.en else str(value).replace(".", ",")
            self.line(amount+" ₽", WIDTH-MARGIN-pad, self.y, 15, "Strong", PAPER, True)
            self.y += 29
            self.rect(MARGIN+pad, self.y, SPAN-pad*2, 10, self.water)
            if largest:
                width = int((SPAN-pad*2)*value/largest)
                self.rect(MARGIN+pad, self.y, width, 10, self.bright)
            self.y += 32
        self.y += 6+self.gap

    def choices(self, options):
        size = self.unit-2
        for letter, option in zip("ABC", options):
            self.rect(MARGIN, self.y, 25, 25, self.ink)
            self.line(letter, MARGIN+7, self.y+4, 13, "Strong", PAPER)
            self.paragraph(option, size, "Regular", inset=36)
            self.rect(MARGIN, self.y-self.gap/2, SPAN, .5, self.gold)
        self.y += self.gap/2

    def question(self, quiz, answer=False):
        question, choices, correct, reason = quiz
        if answer:
            label = self.tr("ОТВЕТ", "ANSWER")
            value = choices[correct]+" · "+reason
            if not self.tight and self.mode != "dialogue":
                label += "   /   "+"ABC"[correct]
            self.callout(label, value)
        elif self.mode == "dialogue":
            self.callout(self.tr("ВОПРОС", "QUESTION"), question)
        else:
            self.paragraph(question, self.unit+1, "Strong")
            if not self.tight:
                self.choices(choices)

    def content(self, page, quiz, figures):
        title, tag, value, body, group = page
        if not title or not any(body):
            raise ValueError("Orphan heading")
        stage = group[-1]
        questions = [q for i, q in zip((1, 2, 4), quiz) if i in group]
        label = self.tr(["ЦЕЛЬ", "МЕХАНИКА", "НА ПРИМЕРЕ", "ЛОВУШКА", "САМОПРОВЕРКА"],
                        ["GOAL", "HOW IT WORKS", "EXAMPLE", "PITFALL", "SELF-CHECK"])[stage]
        self.paragraph(label, 12, "Strong", self.gold)
        self.paragraph(title, 22 if self.tight else 30, "Strong")
        first = self.mode != "research" and len(group) == 1
        if first:
            for q in questions:
                self.question(q)
            if self.mode == "workbook" and questions and not self.tight:
                self.line(self.tr("Мой ответ", "My answer"), MARGIN, self.y, 13, "Regular", MUTED)
                self.rect(MARGIN+92, self.y+16, SPAN-92, .6, self.gold)
                self.y += 21+self.gap
        if figures and len(group) == 1 and not self.tight:
            def cash(key):
                amount = figures[key]
                return (amount.replace(",", ".") if self.en else amount)+" ₽"

            head = (self.tr("Операция", "Trade"), self.tr("Сумма", "Amount"))
            if stage == 1:
                self.table([(self.tr("Покупка", "Purchase"), cash("buy")),
                            (self.tr("Продажа", "Sale"), cash("sell"))], head)
            elif stage == 2:
                self.fees(figures)
            elif stage == 4:
                self.table([(self.tr("До комиссий", "Before fees"), cash("gross")),
                            (self.tr("Удержали", "Fees"), cash("fees")),
                            (self.tr("Осталось", "Net"), cash("net"))],
                           (self.tr("Сверка", "Breakdown"), head[1]))
        for paragraph in body:
            self.paragraph(paragraph)
        if figures and (stage == 3 or (stage == 2 and self.mode != "workbook") or self.tight):
            self.callout(tag.upper(), value)
        elif figures and stage == 2:
            self.paragraph(tag+" · "+value, self.unit-1, "Strong", self.gold)
        if stage == 3 and not self.tight:
            self.paragraph(self.tr("Проверь ход решения", "Check your reasoning"), 18, "Strong")
            steps = (self.tr(["Найди разницу цен", "Вычти платёж за покупку", "Вычти платёж за продажу"],
                             ["Find the price difference", "Deduct the purchase fee", "Deduct the sale fee"])
                     if figures else self.tr(["Запиши исходное условие", "Отметь спорный шаг", "Предложи исправление"],
                                             ["Write down the premise", "Identify the flaw", "Propose a correction"]))
            for number, step in enumerate(steps, 1):
                self.line(str(number).zfill(2), MARGIN, self.y, 15, "Strong", self.gold)
                self.line(step, MARGIN+42, self.y, 16, "Regular")
                self.y += 58
                self.rect(MARGIN+42, self.y, SPAN-42, .65, self.gold)
                self.y += 14
        for q in questions:
            if not first:
                self.question(q)
            self.question(q, answer=True)

    def verify(self, png):
        image = Image.open(BytesIO(png)).convert("L")
        if image.size != (WIDTH*2, HEIGHT*2) or not self.boxes:
            raise ValueError("Blank or clipped book page")
        for box in self.boxes:
            region = image.crop(tuple(int(x*2) for x in box))
            low, high = region.getextrema()
            if high-low < 45:
                raise ValueError("Missing or unreadable text")


def book(v, pages, quiz, references, command):
    pdfmetrics.registerFont(TTFont("Book", FONT.removesuffix("Sans")+"Serif.ttf"))
    figures = v["data"]["sections"][0].get("figures")
    en = v["language"] == "en"
    title = v.get("generated_topic") or v.get("reading") or ("The cost of two trades" if en else "Цена двух сделок")
    if not title.strip() or not references:
        raise ValueError("Missing title or source")
    data = BytesIO()
    canvas = Canvas(data, pagesize=(WIDTH, HEIGHT), pageCompression=1, invariant=1)
    canvas.setTitle(title)
    canvas.setAuthor("Atlas")
    rendered, facts = [], []
    for index, page in enumerate(pages, 1):
        for density in range(3):
            try:
                sheet = Sheet(v, density)
                sheet.masthead(references[0], index, len(pages))
                if page[4] == [0]:
                    rate = page[1]+" · "+page[2] if figures else ""
                    sheet.cover(title, page, rate)
                else:
                    sheet.content(page, quiz, figures)
                if index == len(pages):
                    for reference in references[1:]:
                        sheet.paragraph(reference, 11, "Regular", MUTED)
                if sheet.y-sheet.gap > 766:
                    raise Overflow("Page too long")
                sheet.draw(canvas)
                rendered.append(sheet)
                facts.append({"part": index, "source": "Atlas", "text": "\n".join([page[0]]+page[3])})
                break
            except Overflow:
                if sheet.tight:
                    raise
    canvas.save()
    pdf = data.getvalue()
    for index, sheet in enumerate(rendered, 1):
        png = command(["pdftoppm", "-r", "144", "-f", str(index), "-l", str(index), "-singlefile", "-png", "-"], pdf)
        sheet.verify(png)
    mode = LABELS[v.get("layout", "research")][en]
    caption = ("Three questions with answers" if en else "Три вопроса с ответами")
    return artifact(f"{title} · PDF · {len(pages)}\n{mode} · {caption}", pdf, "pdf", facts)
