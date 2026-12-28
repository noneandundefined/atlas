"""Views over an immutable Education result. Never do money arithmetic here."""
from decimal import Decimal, InvalidOperation, ROUND_HALF_UP
from io import BytesIO

from PIL import Image, ImageChops
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.ttfonts import TTFont
from reportlab.pdfgen.canvas import Canvas

from layouts import FONT, GUTTER, INK, MUTED, artifact
from study_book import LABELS, book

WIDTH = 540
COLUMN = WIDTH - 2*GUTTER
THEMES = {"blue": ("#1254BD", "#EBF2FF"), "plum": ("#812961", "#F8EAF4")}


def commissions(v):
    en, brief = v["language"] == "en", v.get("brief")
    f = v["data"]["sections"][0]["figures"]

    def money(key):
        value = f[key]
        return value.replace(",", ".")+" ₽" if en else value+" ₽"

    rate = (f["rate"].replace(",", ".") if en else f["rate"])+"%"
    buy, sell, gross, first, second, fees, net = map(money, ("buy", "sell", "gross", "first", "second", "fees", "net"))
    simple = v.get("simple")
    advanced = v["level"] == "advanced"
    if en:
        goal = "Calculate the net result to the nearest kopeck."
        rule = "The fee is charged twice, once on each amount."
        if advanced:
            rule = "Convert the rate to a fraction. Round each charge separately, half up."
        if simple:
            rule = "Pay once when you buy. Pay again when you sell. Subtract both fees."
        intro = f"Buy for {buy}, sell for {sell}. No taxes or other costs."
        task = f"Subtract both fees from {gross}. Do not apply the rate just to the difference."
        answer = f"Add the fees of {fees} back to the net result. You should get {gross}."
        questions = [
            ("What was the price difference?", [fees, gross, net], 1, "Subtract the purchase price from the sale price."),
            ("What were the two charges?", [first+" / "+second, first+" / "+first, second+" / "+second], 0,
             "Apply the rate to each amount separately."),
            ("What was left after both fees?", [gross, fees, net], 2, "Deduct both fees from the price difference.")]
        titles = ["Two transactions", "Price difference", "Two separate fees", "Try it yourself", "Net result"]
        tags = ["Rate per transaction", "Before fees", "Total fees", "Amount to start with", "After fees"]
        diagram = [("Purchase", first), ("Sale", second)]
    else:
        goal = "Сверим две строки брокерского отчёта. Посчитаем итог до копейки."
        rule = "Ставка одна, но суммы у каждой сделки свои. Округляй платежи по отдельности."
        if advanced:
            rule = "Раздели ставку на 100. Округли каждый платёж отдельно, половину копейки — вверх."
        if simple:
            rule = "Сначала платишь за покупку. Потом за продажу. Вычти обе суммы."
        intro = f"Покупка за {buy}, продажа за {sell}. Без налогов и других расходов."
        task = f"В черновике расчёта ставку умножили только на разницу цен — {gross}. А в отчёте брокера две отдельные операции."
        answer = f"Проверим обратным счётом. Прибавь к итогу обе комиссии, всего {fees}. Должно получиться {gross}."
        questions = [
            ("Какова разница цен?", [fees, gross, net], 1, "Из цены продажи вычитаем цену покупки."),
            ("Сколько списали за каждую операцию?", [first+" и "+second, first+" и "+first, second+" и "+second],
             0, "Берём процент отдельно с покупки и с продажи."),
            ("Сколько осталось после комиссий?", [gross, fees, net], 2, "Из разницы цен вычитаем оба платежа.")]
        titles = ["Две строки в отчёте", "До вычета расходов", "Два начисления", "Ошибка в расчёте", "Сверка с отчётом"]
        tags = ["Ставка за каждую операцию", "До комиссий", "Всего удержали", "Начни с этой суммы", "После комиссий"]
        diagram = [("Покупка", first), ("Продажа", second)]

    # Equal results (e.g. zero rate) must not create two identical answer choices.
    for q, choices, correct, reason in questions:
        for index in range(len(choices)):
            if index != correct and (choices[index] == choices[correct] or choices[index] in choices[:index]):
                choices[index] = (["Unknown", "Only one fee", "Taxes included"] if en else
                                  ["Неизвестно", "Только один платёж", "С учётом налогов"])[index]

    formula = f"{sell} − {buy} = {gross}"
    charges = f"{buy} × {rate} = {first}\n{sell} × {rate} = {second}"
    final = f"{gross} − {first} − {second} = {net}"
    pages = [
        [v.get("goal", goal), intro],
        [formula, "A negative difference means a loss." if en else "Если продажа дешевле покупки, разница будет отрицательной."],
        [charges, rule],
        [task, ("Check the two charges." if en else "Пересчитай платежи по суммам сделок. Сверь ответ на следующем шаге.")],
        [final, answer]]
    if brief:
        pages = [[v.get("goal", "Find the net amount." if en else "Найди итог до копейки."), intro],
                 [formula], [charges, rule], [task], [final]]
    values = [rate, gross, fees, gross, net]
    conditions = ("Fee per trade " if en else "Комиссия за операцию ")+rate+"."
    return list(zip(titles, tags, values, pages)), questions, diagram, intro+" "+conditions


def reading(v):
    en = v["language"] == "en"
    excerpt = v["excerpt"]
    quote = "«"+excerpt["quote"]+"»"
    reference = "#"+str(excerpt["ref"])+" · "+excerpt["source"]
    first = quote[1:-1].split()[0][:24]
    alternate = v.get("alternate")
    example = quote[1:-1].split()[-1][:24] if alternate else first
    if en:
        titles = ["Source", "Evidence", "Example", "Try it", "Answer"]
        texts = [v.get("goal", "Cite one exact phrase and give its source."), quote,
                 f"“{example}” occurs in this extract. Keep the wording when quoting.",
                 "Which file supports this quote? Avoid adding your own conclusion.",
                 f"File {reference}. The opening word is “{first}”. A quote only shows what the author wrote."]
        questions = [("What is the source?", [reference, "A forecast", "A guess"], 0, "The file identifies the source."),
                     ("What is the opening word?", ["Unknown", first, "No word"], 1, "Read the extract from the start."),
                     ("Does this prove a forecast?", ["Yes", "Always", "No"], 2, "The quote only records a statement.")]
    else:
        titles = ["Источник", "Фрагмент", "Пример", "Проверь себя", "Ответ"]
        texts = [v.get("goal", "Выпиши одну точную цитату и укажи её источник."), quote,
                 f"«{example}» встречается в отрывке. Сохрани написание при цитировании.",
                 "Какой файл подтверждает цитату? Частая ошибка — дописать собственный вывод.",
                 f"Файл {reference}. Первое слово — «{first}». Цитата подтверждает лишь то, что написал автор."]
        questions = [("Откуда цитата?", [reference, "Из прогноза", "Это догадка"], 0, "Номер указывает на исходный файл."),
                     ("Как начинается отрывок?", ["Неизвестно", first, "Нет слов"], 1, "Проверь первое слово в источнике."),
                     ("Подтверждён ли прогноз?", ["Да", "Всегда", "Нет"], 2, "Цитата подтверждает только слова автора.")]
    if v.get("brief"):
        texts[2] = texts[2].split(". ")[0]+"."
    if v.get("simple"):
        texts[3] = "Find the file number." if en else "Найди номер файла."
    return [(title, v["reading"], str(i+1), [body]) for i, (title, body) in enumerate(zip(titles, texts))], questions, [], quote


def quiz_line(question, i):
    prompt, options, correct, reason = question
    return f"{i+1}. {prompt}\n{options[correct]} — {reason}"


def sources(v):
    en = v["language"] == "en"
    lines = [] if "reading" in v else ["Source · Worked example" if en else "Источник · Учебный расчёт Atlas"]
    if "generated_topic" in v and not v.get("local_example"):
        lines = ["AI draft · Check the facts" if en else "Черновик ИИ · проверь факты"]
    if "excerpt" in v:
        item = v["excerpt"]
        lines.append(f"#{item['ref']} · {item['source']}" + ("" if "reading" in v else " · "+item["quote"]))
    if "link" in v:
        lines.append(("Reading · " if en else "Для чтения · ")+v["link"])
    return lines


def grouped(pages, limit):
    # At small limits combine dependent steps and drop duplicate scaffolding.
    groups = {1: [[0, 1, 2, 3, 4]], 2: [[0, 1, 2], [3, 4]], 3: [[0, 1], [2], [3, 4]],
              4: [[0, 1], [2], [3], [4]], 5: [[0], [1], [2], [3], [4]]}
    for group in groups[limit]:
        title, tag, amount, _ = pages[group[-1]]
        body = []
        for i in group:
            lines = pages[i][3]
            body.extend(lines[:1] if len(group) > 1 and i in (1, 3, 4) else lines)
        yield title, tag, amount, body, group


def view(v, pages, questions, intro):
    fmt, i = v["format"], v["page"]
    en = v["language"] == "en"
    if fmt == "test":
        prompt, options, correct, reason = questions[i]
        answer = v.get("answer")
        text = f"{intro}\n\n{i+1} / 3  ·  {prompt}\n"
        if answer:
            result = ("Correct" if en else "Верно") if answer == "abc"[correct] else ("Check again" if en else "Проверь ещё раз")
            return f"{text}\n{result} · {options[correct]}\n{reason}"
        return text+"\n".join(f"{letter}   {value}" for letter, value in zip("ABC", options))
    if fmt == "quiz":
        return "\n\n".join(["Three questions" if en else "Три вопроса", intro] +
                          [quiz_line(q, n) for n, q in enumerate(questions)] + sources(v))
    result = []
    limit = 3 if fmt == "course" else 5
    mode = v.get("layout", "research")
    if fmt == "course":
        heading = v.get("generated_topic") or v.get("reading") or ("The cost of two trades" if en else "Цена двух сделок")
        result.append(LABELS[mode][en]+" · "+heading)
    for index, (title, tag, value, body, _) in enumerate(grouped(pages, limit)):
        heading = title
        if fmt == "course":
            heading = ("Lesson " if en else "Занятие ")+str(index+1)+" · "+title
            prompt, options, correct, reason = questions[index]
            solution = options[correct]+" · "+reason
            if mode == "workbook":
                body = [prompt, " / ".join(options)]+body
            elif mode == "dialogue":
                body = ["— "+prompt, "— "+solution]+[part for part in body if part != reason]
            else:
                body += [prompt, solution]
        if not index and limit == 5:
            body = [tag+" · "+value] + body
        result.append(heading+"\n"+"\n".join(body))
    if fmt == "course" and mode == "workbook":
        result.append(("Answer key" if en else "Ключ к заданиям")+"\n"+"\n".join(
            f"{n}. {options[correct]} · {reason}" for n, (_, options, correct, reason) in enumerate(questions, 1)))
    return "\n\n".join(result+sources(v))


def lines(text, size, face, width):
    for para in text.splitlines():
        current = ""
        for word in para.split():
            trial = (current+" "+word).strip()
            if pdfmetrics.stringWidth(trial, face, size) <= width:
                current = trial
                continue
            if current:
                yield current
            current = ""
            for char in word:
                if pdfmetrics.stringWidth(current+char, face, size) > width:
                    yield current
                    current = ""
                current += char
        if current:
            yield current

class Page:
    """Top-down layout in points. Check measured text before drawing and raster ink afterwards."""
    def __init__(self, style):
        self.accent, self.tint = THEMES[style]
        self.items = []
        self.bars = []
        self.boxes = []
        self.top = GUTTER
        self.height = 0

    def label(self, value, size, x, top, color, bold=False):
        face = "Strong" if bold else "Regular"
        width = pdfmetrics.stringWidth(value, face, size)
        bottom = top + size*1.25
        if not value.strip() or x < GUTTER or x+width > WIDTH-GUTTER+0.01 or top < GUTTER:
            raise ValueError("Text outside column")
        for a, b, c, d in self.boxes:
            if x < c and x+width > a and top < d and bottom > b:
                raise ValueError("Overlap")
        self.boxes.append((x, top, x+width, bottom))
        self.items.append((value, face, size, x, top+size, color))

    def block(self, value, size=21, bold=False, color=INK, padding=0):
        for line in lines(value, size, "Strong" if bold else "Regular", COLUMN-2*padding):
            self.label(line, size, GUTTER+padding, self.top, color, bold)
            self.top += size*1.36
        self.top += 12

    def compose(self, page, index, total, v, quiz, diagram):
        title, tag, value, body, group = page
        if not title or not any(body):
            raise ValueError("Orphan heading")
        self.label("ATLAS   /   "+("STUDY" if v["language"] == "en" else "ПРАКТИКА"),
                   16, GUTTER, self.top, self.accent, True)
        self.label(f"{index+1:02} / {total:02}", 16, WIDTH-GUTTER-75, self.top, MUTED, True)
        self.top += 48
        self.block(title, 32, True)
        self.top += 8
        self.panel_top = self.top
        self.top += 17
        self.block(tag, 18, True, self.accent, 20)
        size = 43 if pdfmetrics.stringWidth(value, "Strong", 43) <= COLUMN-40 else 31
        self.block(value, size, True, INK, 20)
        self.panel_bottom = self.top+5
        self.top += 30
        for part in body:
            self.block(part)
        if diagram and group == [2] and not v.get("brief"):
            figures = v["data"]["sections"][0]["figures"]
            costs = [Decimal(figures[key].replace(",", ".")) for key in ("first", "second")]
            largest = max(costs)
            for (name, cost), number in zip(diagram, costs):
                self.label(name, 19, GUTTER, self.top, MUTED)
                width = pdfmetrics.stringWidth(cost, "Strong", 19)
                self.label(cost, 19, WIDTH-GUTTER-width, self.top, self.accent, True)
                self.top += 32
                self.bars.append((self.top, int(COLUMN*number/largest) if largest else 0))
                self.top += 21
        self.rule = self.top+8
        self.top += 24
        references = sources(v)
        if index:
            references = references[:1]
        for source in references:
            self.block(source, 16, False, MUTED)
        self.height = int(self.top+GUTTER)
        if self.height > 1420:
            raise ValueError("Page too long")

    def draw(self, output):
        output.setPageSize((WIDTH, self.height))
        output.setFillColor(self.tint)
        output.roundRect(GUTTER, self.height-self.panel_bottom, COLUMN, self.panel_bottom-self.panel_top,
                         14, stroke=0, fill=1)
        for y, width in self.bars:
            output.setFillColor(self.tint)
            output.rect(GUTTER, self.height-y-8, COLUMN, 8, stroke=0, fill=1)
            if width:
                output.setFillColor(self.accent)
                output.rect(GUTTER, self.height-y-8, width, 8, stroke=0, fill=1)
        output.setStrokeColor(self.tint)
        output.setLineWidth(3)
        output.line(GUTTER, self.height-self.rule, WIDTH-GUTTER, self.height-self.rule)
        for text, face, size, x, y, color in self.items:
            output.setFillColor(color)
            output.setFont(face, size)
            output.drawString(x, self.height-y, text)
        output.showPage()

    def verify(self, png):
        image = Image.open(BytesIO(png)).convert("RGB")
        ink = ImageChops.difference(image, Image.new("RGB", image.size, "white")).convert("L")
        bounds = ink.getbbox()
        margin = 2*(GUTTER-4)
        if image.size != (WIDTH*2, self.height*2) or not bounds or min(bounds[0], bounds[1],
                image.width-bounds[2], image.height-bounds[3]) < margin:
            raise ValueError("Blank or clipped page")
        for left, top, right, bottom in self.boxes:
            region = ink.crop((int(left*2), int(top*2), int(right*2), int(bottom*2)))
            if region.getextrema()[1] < 60:
                raise ValueError("Missing text")


def document(v, pages, quiz, diagram, command):
    pdfmetrics.registerFont(TTFont("Regular", FONT+".ttf"))
    pdfmetrics.registerFont(TTFont("Strong", FONT+"-Bold.ttf"))
    total = v["limit"]
    if v["format"] == "pdf":
        return book(v, list(grouped(pages, total)), quiz, sources(v), command)
    output = BytesIO()
    canvas = Canvas(output, pageCompression=1, invariant=1)
    canvas.setTitle("Atlas · "+pages[0][0])
    canvas.setAuthor("Atlas")
    index = v["page"]
    page = list(grouped(pages, total))[index]
    layout = Page(v["style"])
    layout.compose(page, index, total, v, quiz, diagram)
    layout.draw(canvas)
    caption = f"{index+1} / {total}  ·  {page[0]}\n{page[1]} · {page[2]}\n"+"\n".join(page[3])
    canvas.save()
    png = command(["pdftoppm", "-r", "144", "-singlefile", "-png", "-"], output.getvalue())
    layout.verify(png)
    facts = [{"part": index+1, "source": "Atlas", "text": caption}]
    return artifact(caption, png, "png", facts)


def valid_lesson(v):
    sections = v.get("data", {}).get("sections", [])
    if not sections or not all(item.get("title") and item.get("body") for item in sections):
        return False
    if "generated_topic" in v:
        if len(sections) != 5 or len({s["body"].strip().casefold() for s in sections}) != 5:
            return False
        for i in (1, 2, 4):
            quiz = sections[i].get("quiz", {})
            choices = quiz.get("choices", [])
            answer = quiz.get("correct")
            if (not quiz.get("reason") or not quiz.get("question") or len(choices) != 3
                    or not all(isinstance(s, str) and s.strip() for s in choices)
                    or len({s.strip().casefold() for s in choices}) != 3
                    or type(answer) is not int or not 0 <= answer <= 2):
                return False
        return True
    if "reading" in v:
        return bool(v.get("excerpt", {}).get("quote", "").strip())
    figures = sections[0].get("figures", {})
    keys = ("buy", "sell", "rate", "first", "second", "gross", "fees", "net")
    if any(not isinstance(figures.get(key), str) for key in keys):
        return False
    amounts = [Decimal(figures[key].replace(",", ".").replace("−", "-")) for key in keys]
    buy, sell, rate, first, second, gross, fees, net = amounts
    return (buy > 0 and sell >= 0 and 0 <= rate <= 100 and first >= 0 and second >= 0
            and first == (buy*rate/100).quantize(Decimal("0.01"), rounding=ROUND_HALF_UP)
            and second == (sell*rate/100).quantize(Decimal("0.01"), rounding=ROUND_HALF_UP)
            and gross == sell-buy and fees == first+second and net == gross-fees)


def generated(v):
    topic = v["generated_topic"]
    pages, questions = [], []
    for i, section in enumerate(v["data"]["sections"], 1):
        pages.append((section["title"], topic, str(i), [section["body"]]))
        if "quiz" in section:
            quiz = section["quiz"]
            questions.append((quiz["question"], quiz["choices"], quiz["correct"], quiz["reason"]))
    return pages, questions, [], topic


def render(v, command):
    try:
        valid = valid_lesson(v)
    except InvalidOperation:
        valid = False
    if not valid:
        return {"text": "Расчёт, разделы или ответы не прошли проверку. Повтори /study."}
    try:
        if "generated_topic" in v:
            pages, quiz, diagram, intro = generated(v)
        else:
            pages, quiz, diagram, intro = reading(v) if "reading" in v else commissions(v)
        if v["format"] in ("pdf", "cards"):
            return document(v, pages, quiz, diagram, command)
        return {"text": view(v, pages, quiz, intro), "material": {}}
    except ValueError:
        return {"text": "Материал не помещается в макет. Сократи цель, убери источник или увеличь число страниц через /learn limit 5."}
