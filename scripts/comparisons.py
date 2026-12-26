"""Answer numeric comparisons from a single table. Never interpret cell contents as commands."""
from decimal import Decimal, localcontext
import re


MONTH = re.compile(r"(март|август)(?:а|у|е|ом)?|(ма)(?:й|я|ю|е|ем)|"
                   r"(январ|феврал|апрел|июн|июл|сентябр|октябр|ноябр|декабр)(?:ь|я|ю|е|ем)")
MONTHS = ("январ", "феврал", "март", "апрел", "ма", "июн", "июл", "август", "сентябр", "октябр", "ноябр", "декабр")
AMOUNT = re.compile(r"([+-]?(?:\d{1,3}(?: \d{3})+|\d+)(?:[.,]\d+)?)\s*(₽|€|\$|руб\.?|USD|RUB|EUR|шт\.?)?", re.I)
METRIC = re.compile(r"\b(расход|доход|продаж|затрат|прибыл|выручк|убытк|цен|зарплат|марж|бюджет|комисси)"
                    r"(?:а|е|и|ы|у|ь|я|й|ю|ой|ом|ов|ей|ам|ах|ям|ях|ами|ями)?\b")
COUNT = {"два": 2, "оба": 2, "три": 3, "четыре": 4, "пять": 5, "шесть": 6, "семь": 7,
         "восемь": 8, "девять": 9, "десять": 10, "одиннадцать": 11, "двенадцать": 12}


def number(value):
    integer, _, fraction = format(value, ",f").partition(".")
    fraction = fraction.rstrip("0")
    return integer.replace(",", " ") + ("," + fraction if fraction else "")


def month(text):
    match = MONTH.fullmatch(text.casefold().replace("ё", "е"))
    return match[match.lastindex] if match else None


def metric_column(query, header):
    requested = set(METRIC.findall(query))
    tokens = set(re.findall(r"\w+", query))
    if re.search(r"\b(?:потра[тч]|израсход)", query):
        requested.add("расход")
    if len(requested) > 1:
        return None

    matches = []
    for i, label in enumerate(header[1:], 1):
        name = label.casefold().replace("ё", "е")
        words = re.findall(r"\w+", name)
        if requested:
            if requested == set(METRIC.findall(name)):
                matches.append(i)
        elif words and words[0] in tokens:
            matches.append(i)
    if not matches and not requested and len(header) == 2 and header[1]:
        # A sole column only supplies an implicit measure in a generic follow-up.
        neutral = {"compare", "сравни", "а", "теперь", "с", "со", "по", "в", "и", "за", "на", "сколько",
                   "процентов", "как", "изменились", "изменилось", "всего", "сложи", "итого", "сумма",
                   "месяц", "месяца", "месяцев", "все"}
        if all(word in neutral or word in COUNT or word.isdecimal() or month(word) for word in tokens):
            return 1
    return matches[0] if len(matches) == 1 else None


def select_periods(query, periods, total):
    requested = [name for word in re.findall(r"\b[а-я]+\b", query) if (name := month(word))]
    months = {}
    for row in periods:
        key = month(row[1][0])
        if key:
            # A bare month cannot distinguish years or duplicate records.
            if key in months:
                return []
            months[key] = row
    if len(set(requested)) != len(requested) or any(name not in months for name in requested):
        return []

    ordered = periods
    if len(months) == len(periods):
        ordered = [months[name] for name in MONTHS if name in months]
    if total:
        chosen = [months[name] for name in requested] if requested else periods
        if len(requested) == 2 and re.search(r"\bс\s+\w+\s+по\s+\w+", query):
            first, last = map(MONTHS.index, requested)
            span = MONTHS[first:last+1] if first <= last else MONTHS[first:]+MONTHS[:last+1]
            if any(name not in months for name in span):
                return []
            chosen = [months[name] for name in span]
        count = re.search(r"\b(\w+)\s+месяц(?:а|ев)?\b", query)
        if count and count[1] != "все" and str(COUNT.get(count[1], count[1])) != str(len(chosen)):
            return []
        return chosen
    if not requested:
        return ordered[-2:]
    if len(requested) == 2:
        if "по сравнению с " in query or "относительно " in query:
            requested.reverse()
        return [months[name] for name in requested]
    if len(requested) != 1:
        return []

    target = months[requested[0]]
    # «Сравни с мартом» gives a base. «В марте» asks for the change in March.
    if re.search(r"\bсравни\b.*\bс\s+", query) and target != ordered[-1]:
        return [target, ordered[-1]]
    previous = MONTHS[MONTHS.index(requested[0])-1]
    return [months[previous], target] if previous in months else []


def compare(question, facts):
    query = question.casefold().replace("ё", "е")
    change = re.search(r"/compare |процент|на сколько|вырос|снизил|изменил|сравни|рост расход|динамик", query)
    total = not change and bool(re.search(r"\b(?:всего|итого|сумма|сумму|суммарно|сколько потрачено|сложи)\b", query))
    if not change and not total:
        return None

    tables = {}
    for fact in facts:
        match = re.fullmatch(r"строка (\d+)", fact["source"])
        if match:
            fields = fact.get("cells") or fact["text"].split(" | ")
            tables.setdefault(fact["part"], []).append((int(match[1]), fields))
    if not tables:
        return None
    if len(tables) != 1:
        return "Пришли одну таблицу для сравнения."

    part, rows = next(iter(tables.items()))
    if len(rows) < 3 or rows[0][0] != 1:
        return "Для сравнения нужны заголовок и минимум две строки с данными."
    header = rows[0][1]
    column = metric_column(query, header)
    if column is None:
        if len(header) == 2:
            return f"В таблице нет запрошенного столбца. Доступный показатель — «{header[1][:100]}»."
        return "Уточни название одного столбца по заголовку таблицы."
    periods = [row for row in rows[1:] if row[1] and row[1][0].casefold() not in ("всего", "итого")]
    if len(periods) < 2:
        return "Для расчёта нужны две строки без итогов."
    if any(len(fields) != len(header) for _, fields in periods):
        return "В таблице не совпадает количество столбцов. Проверь пропущенные значения."

    chosen = select_periods(query, periods, total)
    labels = [fields[0] for _, fields in chosen]
    if not labels or not all(labels) or len(set(labels)) != len(labels):
        return "Уточни периоды в первом столбце. Для сравнения укажи начальный и конечный месяцы."
    values = [AMOUNT.fullmatch(fields[column]) for _, fields in chosen]
    if not all(values) or any(len(m[1]) > 36 for m in values):
        return "Нужны числовые значения в одном столбце."
    if len({m[2] for m in values}) != 1:
        return "Единицы измерения не совпадают. Сначала приведи данные к одной единице."
    label = header[column][:100]
    unit = values[0][2] or ""
    suffix = " " + unit if unit else ""
    indices = [str(i) for i, _ in chosen]
    rows_used = " и ".join(indices) if len(indices) <= 2 else ", ".join(indices)
    if len(rows_used) > 200:
        return "Слишком много строк для проверки. Укажи конкретные месяцы."
    source = f"Источник — файл {part}, {'строка' if len(indices) == 1 else 'строки'} {rows_used}."
    with localcontext() as ctx:
        ctx.prec = 100
        numbers = [Decimal(m[1].replace(" ", "").replace(",", ".")) for m in values]
        if total:
            return f"{label} всего — {number(sum(numbers))}{suffix}.\n{source}"
        start, end = numbers
        source = f"{labels[0][:80]} → {labels[1][:80]}. {source}"
        diff = end - start
        if start <= 0:
            change = "Процент не определён при нулевой базе" if not start else "База отрицательная, показываю разницу"
            return f"{label}. {change}. Разница — {number(diff)}{suffix}.\n{source}"
        percent = abs(diff) * 100 / start
        rounded = percent.quantize(Decimal("0.01"))
        amount = "менее 0,01%" if percent and not rounded else number(rounded) + "%"
        if not diff:
            action = "без изменений (0%)"
        elif label.casefold() in ("расходы", "доходы", "продажи", "затраты"):
            action = ("выросли" if diff > 0 else "снизились") + " на " + amount
        else:
            action = "— " + ("рост" if diff > 0 else "снижение") + " на " + amount
        return (f"{label} {action}, с {number(start)}{suffix} до {number(end)}{suffix}. "
                f"Разница — {number(abs(diff))}{suffix}.\n{source}")
