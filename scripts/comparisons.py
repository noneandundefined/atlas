"""Answer numeric comparisons from a single table. Never interpret cell contents as commands."""
from decimal import Decimal, localcontext
import re


MONTH = re.compile(r"(март|август)(?:а|у|е|ом)?|(ма)(?:й|я|ю|е|ем)|"
                   r"(январ|феврал|апрел|июн|июл|сентябр|октябр|ноябр|декабр)(?:ь|я|ю|е|ем)")
AMOUNT = re.compile(r"([+-]?(?:\d{1,3}(?: \d{3})+|\d+)(?:[.,]\d+)?)\s*(₽|€|\$|руб\.?|USD|RUB|EUR|шт\.?)?", re.I)


def number(value):
    integer, _, fraction = format(value, ",f").partition(".")
    fraction = fraction.rstrip("0")
    return integer.replace(",", " ") + ("," + fraction if fraction else "")


def month(text):
    match = MONTH.fullmatch(text.casefold().replace("ё", "е"))
    return match[match.lastindex] if match else None


def compare(question, facts):
    query = question.casefold().replace("ё", "е")
    if not re.search(r"/compare |процент|на сколько|вырос|снизил|изменил|сравни|рост расход|динамик", query):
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
    matches = [i for i, label in enumerate(header[1:], 1)
               if label and label.casefold().split()[0].strip(",") in query]
    if len(matches) != 1 and len(header) != 2:
        return "Уточни, какой столбец сравнить."
    column = matches[0] if matches else 1
    periods = rows[1:]
    if any(len(fields) != len(header) for _, fields in periods):
        return "В таблице не совпадает количество столбцов. Проверь пропущенные значения."

    requested = {name for word in re.findall(r"\b[а-я]+\b", query) if (name := month(word))}
    chosen = [row for row in periods if month(row[1][0]) in requested]
    if requested and (len(chosen) != len(requested) or len(requested) > 2 or
                      len({month(row[1][0]) for row in chosen}) != len(requested)):
        return "Не нашёл однозначной пары периодов. Проверь названия месяцев и год."
    first = chosen[0] if chosen else periods[-2]
    last = chosen[-1] if len(chosen) == 2 else periods[-1]
    if first == last:
        first = periods[-2]
    if not first[1][0] or not last[1][0] or first[1][0] == last[1][0]:
        return "Уточни периоды сравнения в первом столбце."

    values = [AMOUNT.fullmatch(row[1][column]) for row in (first, last)]
    if not all(values) or any(len(m[1]) > 36 for m in values):
        return "Нужны два числовых значения в одном столбце."
    if values[0][2] != values[1][2]:
        return "Единицы измерения не совпадают. Сначала приведи данные к одной единице."
    label = header[column][:100]
    unit = values[0][2] or ""
    suffix = " " + unit if unit else ""
    source = f"Источник — файл {part}, строки {first[0]} и {last[0]}."
    with localcontext() as ctx:
        ctx.prec = 100
        start, end = [Decimal(m[1].replace(" ", "").replace(",", ".")) for m in values]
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
