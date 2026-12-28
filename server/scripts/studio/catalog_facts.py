"""Checked synthetic datasets. Raw messages, names and untrusted text never enter the scene."""

from copy import deepcopy
from datetime import datetime, timedelta
from functools import lru_cache
from itertools import accumulate
import json
from pathlib import Path
import re

from .catalog import ACTIONS, LEDGER

ROOT = Path(__file__).resolve().parents[2]
MECHANICS = {"coins": "R01", "scales": "R02", "hands": "R03", "rewind": "R04",
             "audit": "R05", "receipt": "R06", "chart": "chart", "towers": "towers", "pipe": "pipe"}
REFERENCE = re.compile(r"[A-Za-z0-9:_-]{1,120}")
HASH = re.compile(r"[a-f0-9]{64}")
PROVENANCE = ("source_version", "observed_at", "checked_at")


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


@lru_cache(maxsize=1)
def _fixtures():
    return json.loads((ROOT / "examples/studio/briefs.json").read_text(encoding="utf-8"))


def demo(name):
    fixtures = _fixtures()
    require(name in fixtures, "Неизвестный учебный пример.")
    return {"v": 1, "seconds": 16, "seed": 3741, **deepcopy(fixtures[name])}


def integer(value, low=1, high=99999999):
    return type(value) is int and low <= value <= high


def array(values, low, high):
    return isinstance(values, list) and low <= len(values) <= high


def fields(obj, required, optional=()):
    require(isinstance(obj, dict) and set(required) <= obj.keys() <= set(required) | set(optional),
            "Неполный набор параметров или неизвестное поле.")


def normalize(brief):
    fields(brief, ("mechanic",), ("v", "seconds", "seed", "inputs", "topic", "scope", "source", "profile",
                                 "auto", "mascot", "history", "published", "feedback", "audio", "track",
                                 "opening", "locked", "owner_sha256", *PROVENANCE))
    name = brief["mechanic"]
    require(isinstance(name, str) and (name in ACTIONS or name == "explainer"), "Для этой задачи пока нет совместимой механики.")
    if name == "explainer":
        require("inputs" in brief, "Нужен сценарий.")
    normalized = {"v": 1, "seconds": 16, "seed": 3741, "audio": "music", "track": 0, "scope": "example",
                  "mascot": name == "receipt",
                  "source": "synthetic", "profile": "local", **brief}
    require(integer(normalized["v"], 1, 1), "Нужна версия задания 1.")
    require(integer(normalized["seconds"], 8, 30), "Укажите длительность от 8 до 30 секунд.")
    require(integer(normalized["seed"], 0, 2147483647), "Недопустимый seed.")
    require(normalized["audio"] in ("speech", "silent", "music") and integer(normalized["track"], 0, 2),
            "Неизвестная настройка звука.")
    if "owner_sha256" in brief:
        require(brief.get("audio") == "music" and isinstance(brief["owner_sha256"], str)
                and HASH.fullmatch(brief["owner_sha256"]), "Нужна проверенная звуковая дорожка владельца.")
    require(integer(brief.get("opening", 0), 0, 2), "Неизвестный вариант вступления.")
    require(brief.get("topic", "trading") in ("trading", "savings"), "Нет проверенных подписей для этой темы.")
    for key in ("auto", "mascot"):
        require(isinstance(brief.get(key, False), bool), "Ожидался логический параметр.")
    for key in ("scope", "source", "profile"):
        value = normalized[key]
        require(isinstance(value, str) and REFERENCE.fullmatch(value), "Нужен безопасный идентификатор источника.")
    require(integer(brief.get("source_version", 1), 1, 9223372036854775807), "Неизвестная версия источника.")
    dates = {}
    for key in ("observed_at", "checked_at"):
        if key in brief:
            value = brief[key]
            require(isinstance(value, str) and len(value) <= 35 and "T" in value, "Ожидается время UTC.")
            try:
                stamp = datetime.fromisoformat(value.replace("Z", "+00:00"))
            except ValueError:
                raise ValueError("Недопустимая дата.") from None
            require(stamp.utcoffset() == timedelta(0), "Ожидается время UTC.")
            dates[key] = stamp
    require(len(dates) < 2 or dates["observed_at"] <= dates["checked_at"],
            "Время проверки предшествует наблюдению.")
    for key in ("history", "published"):
        values = brief.get(key, [])
        require(array(values, 0, 30) and all(isinstance(v, str) and HASH.fullmatch(v) for v in values),
                "Повреждена история постановок.")
    feedback = brief.get("feedback", {})
    require(isinstance(feedback, dict) and len(feedback) <= 60 and all(
        isinstance(key, str) and HASH.fullmatch(key) and val in ("like_opening", "repeat", "boring", "too_much_text")
        for key, val in feedback.items()), "Повреждена история оценок.")
    locked = brief.get("locked", [])
    require(array(locked, 0, 4) and all(item in ("facts", "music", "mascot", "opening") for item in locked),
            "Неизвестное закрепление.")
    if "inputs" not in normalized:
        normalized["inputs"] = demo(MECHANICS[name])["inputs"]
    require(isinstance(normalized["inputs"], dict), "Нужны числовые параметры примера.")
    return normalized


def _ledger(data):
    fields(data, ("wins", "losses", "gain_minor", "loss_minor"), ("order",))
    require(integer(data["wins"], 1, 15) and integer(data["losses"], 1, 15)
            and data["wins"] + data["losses"] <= 16, "Нужны от 2 до 16 операций обоих знаков.")
    require(integer(data["gain_minor"], 1, 999999) and integer(data["loss_minor"], 1, 999999),
            "Суммы должны быть целыми положительными значениями в копейках.")
    wins, losses = data["wins"], data["losses"]
    order = data.get("order", ["win"] * wins + ["loss"] * losses)
    require(array(order, wins + losses, wins + losses) and order.count("win") == wins
            and order.count("loss") == losses, "Порядок не совпадает с количеством получений и списаний.")
    entries = [data["gain_minor"] if event == "win" else -data["loss_minor"] for event in order]
    balances = list(accumulate(entries, initial=0))
    positive = wins * data["gain_minor"]
    negative = -losses * data["loss_minor"]
    require(balances[-1] == positive + negative, "Расходится сумма журнала.")
    return {"entries": entries, "balances": balances, "positive_minor": positive, "negative_minor": negative,
            "net_minor": balances[-1]}


def _doubling(data):
    fields(data, ("steps", "target_minor"))
    require(integer(data["steps"], 1, 20) and integer(data["target_minor"], 1, 999999999),
            "Допустимо от одного до двадцати удвоений и положительная цель в копейках.")
    counts = [1 << step for step in range(data["steps"] + 1)]
    return {"counts": counts, "advantage_minor": 100 * counts[-1] - data["target_minor"]}


def _table(data):
    fields(data, ("rows", "original", "answer"))
    require(all(array(data[k], 5, 5) and all(integer(v, 1, 999999) for v in data[k])
                for k in ("rows", "original")) and integer(data["answer"], 1, 5),
            "Нужны две таблицы по пять сумм и номер ответа от 1 до 5.")
    changed = [n for n, (a, b) in enumerate(zip(data["rows"], data["original"]), 1) if a != b]
    require(len(changed) == 1, "Ожидается ровно одна изменённая строка.")
    return {"changed": changed[0], "matched": changed[0] == data["answer"],
            "total_minor": sum(data["rows"]), "expected_minor": sum(data["original"])}


def _transactions(data):
    fields(data, ("rows",))
    rows = data["rows"]
    require(array(rows, 6, 6), "Нужны шесть обезличенных операций.")
    seen = {}
    pairs = []
    for n, row in enumerate(rows, 1):
        fields(row, ("id", "amount_minor"))
        key = row["id"]
        require(isinstance(key, str) and re.fullmatch(r"P[1-9][0-9]?", key) and integer(row["amount_minor"], 1, 999999),
                "Для чека нужен локальный код вида P1 и положительная сумма.")
        if key in seen:
            require(rows[seen[key] - 1]["amount_minor"] == row["amount_minor"],
                    "Один код операции связан с разными суммами.")
            pairs.append([seen[key], n])
        seen[key] = n
    require(len(pairs) == 1, "Нужна одна пара записей одной операции. Одинаковых сумм недостаточно.")
    return {"duplicate": pairs[0]}


def _series(data):
    fields(data, ("prices", "cut"))
    prices = data["prices"]
    require(array(prices, 3, 30) and all(integer(x) for x in prices) and integer(data["cut"], 2, len(prices) - 1),
            "Укажите ряд положительных значений и границу скрытого участка.")
    return {"change": prices[-1] - prices[data["cut"] - 1]}


def _comparison(data):
    fields(data, ("heights", "labels"))
    require(array(data["heights"], 3, 3) and all(integer(x, 1, 99999) for x in data["heights"])
            and array(data["labels"], 3, 3)
            and all(isinstance(x, str) and re.fullmatch("[A-Z]", x) for x in data["labels"])
            and len(set(data["labels"])) == 3, "Нужны три значения и три уникальных кода от A до Z.")
    return {"maximum": max(data["heights"])}


def _flow(data):
    fields(data, ("total_minor", "fee_minor"))
    require(integer(data["total_minor"]) and integer(data["fee_minor"], 1, data["total_minor"] - 1),
            "Комиссия должна быть положительной и меньше полной суммы.")
    return {"net_minor": data["total_minor"] - data["fee_minor"]}


CALCULATORS = {"ledger": _ledger, "doubling": _doubling, "series": _series, "comparison": _comparison,
               "flow": _flow, "transactions": _transactions, "table": _table}


def calculate(brief):
    name = brief["mechanic"]
    data = brief["inputs"]
    domain = "ledger" if name in LEDGER and "wins" in data else ACTIONS[name].accepts[0]
    derived = CALCULATORS[domain](data)
    assumptions = ["synthetic"]
    if domain == "ledger":
        assumptions.append("no_fees" if brief.get("topic") != "savings" else "no_other_costs")

    return {"v": 1, "kind": "simulation", "domain": domain, "scope": brief["scope"], "source": brief["source"],
            "currency": "RUB", "scale": 2, "assumptions": assumptions, "inputs": data, "derived": derived,
            **{k: brief[k] for k in PROVENANCE if k in brief}, **data, **derived}


def projected(facts, name):
    """Reuse the checked ledger and derive the camera's chart or tower dimensions."""
    if facts["domain"] != "ledger":
        return facts
    if name == "chart":
        view = {"prices": [value // 100 for value in facts["balances"]], "cut": len(facts["entries"])}
    elif name == "towers":
        view = {"heights": [abs(facts[k]) // 100 for k in ("positive_minor", "negative_minor", "net_minor")],
                "labels": ["Прибыль", "Убыток", "Итог"]}
    else:
        return facts
    return {**facts, **view, "derived": {**facts["derived"], **view}}


def money(minor):
    rubles, kopecks = divmod(abs(minor), 100)
    number = f"{rubles:,}".replace(",", " ")
    decimals = f",{kopecks:02d}" if kopecks else ""
    return ("−" if minor < 0 else "") + number + decimals + " ₽"


def describe(facts, topic):
    f = facts
    domain = f["domain"]
    if domain == "ledger":
        if topic == "savings":
            title = "Что больше, экономия или комиссии?"
            result = f"Экономия {money(f['positive_minor'])}, комиссии {money(-f['negative_minor'])}."
        else:
            title = "Каков итог всех сделок?"
            result = (f"Без комиссий. Получено {f['wins']} × {money(f['gain_minor'])}, "
                      f"потеряно {f['losses']} × {money(f['loss_minor'])}.")
        detail = f"{result} Итог {money(f['net_minor'])}."
    elif domain == "doubling":
        title = f"{money(f['target_minor'])} сразу или удвоения рубля?"
        detail = (f"Число удвоений — {f['steps']}. Получилось {money(100 * f['counts'][-1])}. "
                  f"Разница с целью {money(f['advantage_minor'])}.")
    elif domain == "series":
        title = "Куда продолжится линия?"
        detail = f"Открыли оставшуюся часть учебного ряда. Изменение в пунктах — {f['change']}."
    elif domain == "comparison":
        title = "Какая башня выше?"
        detail = f"На одной шкале наибольшая высота — {f['maximum']}."
    elif domain == "table":
        title = "Заметит ли модель подмену?"
        detail = (f"Симуляция. Ответ модели — строка {f['answer']}, изменена строка {f['changed']}. "
                  f"Исходная сумма {money(f['expected_minor'])}, новая {money(f['total_minor'])}.")
    elif domain == "transactions":
        title = "Куда ушли мелкие списания?"
        first, second = f["duplicate"]
        detail = f"В строках {first} и {second} повторяется одна операция {f['rows'][first - 1]['id']}."
    else:
        title = "Сколько забрала комиссия?"
        detail = f"Из {money(f['total_minor'])} удержали {money(f['fee_minor'])}. Осталось {money(f['net_minor'])}."
    return title, f"Учебный пример. {detail}"
