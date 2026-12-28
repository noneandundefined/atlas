"""A single checked lesson feeds reading, the Word edition and the PDF edition."""

from decimal import Decimal
from hashlib import file_digest
import re

from course_print import editions
from course_readings import READINGS

BASE = "https://www.investor.gov/"
BASICS = BASE + "introduction-investing/investing-basics/"
GETTING_STARTED = BASE + "introduction-investing/getting-started/"
RISK = BASICS + "what-risk"
STOCKS = BASICS + "investment-products/stocks"
BONDS = BASICS + "investment-products/bonds-or-fixed-income-products"
FEES = GETTING_STARTED + "understanding-fees"
MIX = GETTING_STARTED + "asset-allocation"
INTEREST = BASE + "financial-tools-calculators/calculators/compound-interest-calculator"

# Each example compares two possible final balances from the same starting capital.
# Rates are scenarios, never current prices or a forecast.
FOUNDATIONS = [
    ("Цена и результат вложения", RISK,
     "Капитал — сумма, с которой начинается наблюдение. Разница между итоговой и начальной стоимостью "
     "показывает результат в деньгах. Доходность за период делит этот результат на начальную сумму. "
     "Её удобно применять к вложениям разного размера, если период одинаков и пополнений не было.",
     "Продажа превращает оценку по текущей цене в фактическую выручку. До продажи оценка меняется вместе с рынком. "
     "Если деньги понадобятся раньше намеченной даты, итог может сильно отличаться от расчёта на эту дату.",
     "Рост на 5 %", "Снижение на 5 %", 500, -500,
     "При одинаковой базе противоположные изменения на пять процентов дают одинаковую по модулю разницу. "
     "Это два независимых сценария. После роста база уже другая, и последующее падение на пять процентов не вернёт исходную сумму."),
    ("Доля в компании и дивиденды", STOCKS,
     "Акция даёт долю в компании. Дивидендом называют часть прибыли, которую компания распределяет между "
     "акционерами. Для полного результата позиции складывают стоимость акций в конце периода и все полученные выплаты.",
     "Компания может оставить прибыль на развитие. Даже после выплаты снижение цены способно превысить полученные "
     "дивиденды. В примере цена пакета снижается на три процента, а один из сценариев включает выплату в двести рублей.",
     "Только цена", "С дивидендами", -300, -100,
     "Дивиденды смягчили убыток, но стартовая стоимость не восстановилась. Если источник уже приводит полную "
     "доходность с учётом выплат, повторное прибавление дивидендов завысит итог."),
    ("Облигация и возврат долга", BONDS,
     "Облигация закрепляет условия займа. Эмитент занимает деньги, а номинал задаёт сумму погашения. "
     "Купон — предусмотренная условиями процентная выплата. В простом случае облигацию покупают по номиналу и держат до погашения.",
     "При продаже до погашения имеет значение рыночная цена. Рассмотрим один купон четыреста рублей. "
     "В первом сценарии эмитент вернул номинал. Во втором после такого же купона инвестор продал бумаги за девять тысяч триста рублей.",
     "Погашение", "Продажа раньше", 400, -300,
     "Купон одинаков, разница возникла из-за цены выхода. В обоих расчётах эмитент исполнил обязательства по купону. "
     "Отдельный риск — невозможность получить обещанную выплату или возвращаемый долг."),
    ("Комиссия за операцию", FEES,
     "Комиссия — плата за услугу посредника. Фиксированный тариф задаёт плату за операцию, процентный зависит от оборота. "
     "Платежи при покупке и при продаже учитывают раздельно, поскольку суммы сделок могут различаться.",
     "Пусть изменение рыночной стоимости даёт двести рублей до расходов. Брокер удерживает по пятнадцать рублей "
     "за вход и выход. Для сопоставления из итоговой выручки вычитаем обе суммы. Остальные расходы считаем нулевыми.",
     "До комиссии", "После комиссии", 200, 170,
     "Из двухсот рублей результата тридцать ушли на комиссии. Доля расходов в прибыли составила пятнадцать процентов. "
     "Знаменатель здесь — результат до расходов. Относительно всего стартового капитала доля будет гораздо меньше."),
    ("Как меняется база сложного процента", INTEREST,
     "Капитализация означает присоединение начисленной суммы к основной. В следующем периоде проценты начисляют "
     "уже на новую базу. При простом начислении база сохраняется постоянной, а выплаты учитываются отдельно.",
     "Возьмём два периода и условную ставку десять процентов за период. Сначала начисляется одна тысяча рублей. "
     "При капитализации во втором периоде расчёт ведётся уже от одиннадцати тысяч, поэтому второе начисление — тысяча сто.",
     "Без капитализации", "С капитализацией", 2000, 2100,
     "Дополнительные сто рублей возникли благодаря начислению на первую выплату. Пример предполагает возможность "
     "повторного размещения под ту же ставку. У рыночных инструментов будущие условия и цены заранее неизвестны."),
    ("Вклад каждой позиции в портфель", MIX,
     "Вес позиции — доля её начальной стоимости в общей сумме. Умножив вес на доходность позиции, получаем "
     "её вклад в доходность портфеля за период. Сумма вкладов даёт общий результат, если пополнений и выводов не было.",
     "Первая бумага выросла на восемь процентов, вторая снизилась на четыре. Сравним вложение только в первую "
     "с портфелем равных долей. Во втором случае прибыль четыреста рублей частично погасила убыток двести рублей.",
     "Первая бумага", "Равные доли", 800, 200,
     "Вклад первой бумаги в смешанный портфель составил четыре процентных пункта, второй — минус два. "
     "Разделение капитала между активами меняет зависимость от одного исхода, но не исключает общего снижения рынка."),
]
SOURCES = [RISK, STOCKS, BONDS, FEES, INTEREST, MIX]


GEN_FIELDS = ("meaning", "mechanism", "interpretation", "case_study", "pitfall", "conclusion")


def continuation(value):
    if not isinstance(value, dict) or set(value) != set(GEN_FIELDS) | {"title", "source"}:
        raise ValueError("course_format")
    if type(value["source"]) is not int or value["source"] not in range(len(SOURCES)):
        raise ValueError("course_source")
    if not isinstance(value["title"], str) or not re.fullmatch(r"[А-Яа-яЁё -]{8,66}", value["title"]):
        raise ValueError("course_title")

    paragraphs = set()
    parts = []
    for key in GEN_FIELDS:
        line = value[key]
        if (not isinstance(line, str) or not 400 <= len(line.strip()) <= 1800
                or not re.fullmatch(r"[А-Яа-яЁё \n,.!?«»()—–:;-]+", line)
                or re.search(r"упражнен|задани|тест|(?:купи|прода)те|гарантирован|решит[еь]", line, re.I)):
            raise ValueError("course_section")
        blocks = [block.strip() for block in line.splitlines() if block.strip()]
        for block in blocks:
            normalized = " ".join(re.findall(r"[а-яё]+", block.casefold()))
            if len(normalized) < 60 or normalized in paragraphs:
                raise ValueError("course_repeat")
            paragraphs.add(normalized)
        parts.append("\n\n".join(blocks))
    if sum(map(len, parts)) < 3000:
        raise ValueError("short_course")
    return parts


def amount_text(value):
    return f"{value:,}".replace(",", " ").replace("-", "−")


def example(labels, changes):
    initial = Decimal(10000)
    chart = [dict(label="В начале", amount=str(initial), currency="RUB")]
    lines = ["Сравним два варианта с начальной суммой 10 000 руб. Налоги и расходы, "
             "кроме прямо указанных в условиях, в расчёт не входят. Итоговые суммы показаны на рисунке 1."]
    for label, change in zip(labels, changes, strict=True):
        amount = initial + change
        percent = (100 * change / initial).quantize(Decimal("0.01"))
        chart.append(dict(label=label, amount=str(amount), currency="RUB"))
        lines.append(f"{label}. Разница составляет {amount_text(amount)} − {amount_text(initial)} "
                     f"= {amount_text(change)} руб. Относительное изменение равно "
                     f"({amount_text(change)} / {amount_text(initial)}) × 100 = {amount_text(percent).replace('.', ',')} %.")
    return "\n\n".join(lines), chart


def compose(number, generated):
    fixed = 1 <= number <= len(FOUNDATIONS)
    if fixed:
        title, url, meaning, mechanism, label_a, label_b, a, b, interpretation = FOUNDATIONS[number-1]
        opening, context, detail, case_title, case, mistake_title, mistake, closing_title, ending = READINGS[number-1]
        meaning = context + "\n\n" + meaning
        mechanism += "\n\n" + detail
    else:
        meaning, mechanism, interpretation, case, mistake, ending = continuation(generated)
        title, url = generated["title"], SOURCES[generated["source"]]
        label_a, label_b, a, b = "Сценарий роста", "Сценарий снижения", 700, -400
        opening, case_title = "Основное понятие", "Разбор ситуации"
        mistake_title, closing_title = "Как проверить расчёт", "Выводы и границы метода"

    calculations, chart = example((label_a, label_b), (a, b))
    sections = [
        (opening, meaning), ("Механизм и условия расчёта", mechanism),
        ("Сравнение двух вариантов", calculations), ("Как читать результат", interpretation),
        (case_title, case), (mistake_title, mistake), (closing_title, ending),
    ]
    return dict(number=number, course=(number-1)//3+1, chapter=(number-1)%3+1,
                title=title, sources=[url], reviewed=fixed, chart=chart,
                sections=[dict(heading=k, text=v) for k, v in sections],
                body="\n\n".join(k+"\n"+v for k, v in sections))


def create(folder, ticket):
    spec = ticket["spec"]
    if "reprint" in spec:
        data = ticket["original"]
        day = data["day"]
        if spec.get("expand") is True:
            number = data["number"]
            if not 1 <= number <= len(FOUNDATIONS) or data["title"] != FOUNDATIONS[number-1][0]:
                raise ValueError("course_archive")
            data = compose(number, None)
    else:
        data = compose(spec["number"], ticket.get("generated"))
        day = spec["day"]
    if not data["sources"] or any(url not in SOURCES for url in data["sources"]):
        raise ValueError("course_source")
    editions(folder, data, day, [SOURCES.index(url) for url in data["sources"]])
    result = {} if "reprint" in spec else data
    if "reprint" in spec and spec.get("expand") is True:
        result["expanded"] = {key: data[key] for key in ("sections", "sources", "chart")}
    result.update(files={}, edition=2)
    for kind, file in (("pdf", "lesson.pdf"), ("docx", "lesson.docx"), ("png", "chart.png")):
        with (folder/file).open("rb") as stream:
            result["files"][kind] = file_digest(stream, "sha256").hexdigest()
    return result
