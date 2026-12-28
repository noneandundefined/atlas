"""Bounded model choice. A caller supplies a pre-authorized adapter, never a URL or a key."""

from copy import deepcopy
import json
import re

from .catalog import digest, fingerprint
from .catalog_facts import calculate, fields, integer, require

MAX_INPUT = 1200
MAX_OUTPUT = 160
MAX_CALLS = 3
PROMPT_VERSION = 1


def _unique(items):
    result = {}
    for key, value in items:
        require(key not in result, "Повтор ключа.")
        result[key] = value
    return result


def _parse(reply):
    require(isinstance(reply, str) and len(reply) <= MAX_OUTPUT and len(reply.encode()) <= MAX_OUTPUT,
            "Нужен короткий ответ.")
    raw = reply.strip()
    if re.fullmatch("[A-E]", raw):
        return {"v": 1, "pick": raw}
    try:
        # Even the smallest JSON token occupies a byte. The byte ceiling bounds nesting.
        result = json.loads(raw, object_pairs_hook=_unique)
    except (ValueError, RecursionError):
        raise ValueError("Нужен один ID без пояснений.") from None
    fields(result, ("v", "pick"), ("hook", "tone", "edit"))
    require(integer(result["v"], 1, 1), "Неизвестная версия ответа.")
    return result


def parse_choice(reply, choices, brief):
    request = _parse(reply)
    selected = next((item for item in choices if item["id"] == request["pick"]), None)
    require(selected is not None, "Такого ID нет в списке.")
    selected = dict(selected)
    hooks = [selected["hook"]]
    if "wins" in brief["inputs"] and brief.get("topic") != "savings":
        hooks.append("Где исчезла прибыль?")
    require(request.get("hook", selected["hook"]) in hooks, "Непроверенный заголовок.")
    require(request.get("tone", "neutral") in ("neutral", "curious"), "Неизвестная интонация.")
    if "edit" in request:
        edit = request["edit"]
        fields(edit, (), ("opening", "mascot"))
        require(len(edit) == 1, "За ход разрешена одна правка.")
        field, value = next(iter(edit.items()))
        require(field not in brief.get("locked", []), "Этот элемент закреплён.")
        if field == "opening":
            require(integer(value, 0, 2), "Неизвестное движение камеры.")
        else:
            require(type(value) is bool and selected["mechanic"] == "pipe", "Нет места для персонажа.")
        selected[field] = value
        key = fingerprint(selected["mechanic"], calculate(brief), selected["opening"],
                          selected.get("mascot", brief.get("mascot", False)))
        require(key not in brief.get("published", []) and key not in brief.get("history", []),
                "После правки получится повтор.")
        selected["fingerprint"] = key
    selected["hook"] = request.get("hook", selected["hook"])
    return selected


def _prompt(choices):
    cards = "\n".join(f"{item['id']} — {item['hook']}" for item in choices)
    return f"Выбери одно действие для учебного ролика. Верни одну букву из списка.\n{cards}"


def choose(brief, choices, model=None, budget=None, cache=None):
    """The adapter independently reserves financial costs. Budget here is a count of approved calls."""
    audit = {"mode": "local", "calls": 0, "rejections": [], "pick": choices[0]["id"]}
    if model is None or not integer(budget, 1, MAX_CALLS):
        return choices[0], audit

    key = digest([PROMPT_VERSION, brief, choices])
    if cache is not None and key in cache:
        selected, saved = deepcopy(cache[key])
        return selected, {**saved, "calls": 0, "cached": True}

    message = _prompt(choices)
    for attempt in range(min(budget, 2)):
        if len(message.encode()) > MAX_INPUT:
            break
        audit["calls"] += 1
        try:
            reply = model(message)
        except (OSError, TimeoutError):
            audit.update(reserved=True)
            audit["rejections"].append("Неизвестная стоимость запроса.")
            break
        try:
            selected = parse_choice(reply, choices, brief)
        except (ValueError, UnicodeError) as error:
            reason = "Некорректная кодировка." if isinstance(error, UnicodeError) else str(error)
            audit["rejections"].append(reason)
            message = _prompt(choices) + "\n" + reason
            continue
        audit.update(mode="corrected" if attempt else "accepted", pick=selected["id"], hook=selected["hook"])
        if cache is not None:
            cache[key] = deepcopy((selected, audit))
        return selected, audit

    audit["mode"] = "fallback"
    return choices[0], audit
