"""Local compatibility graph, semantic features and bounded search for Atlas Studio."""

from dataclasses import dataclass
from hashlib import sha256
from itertools import groupby
import json
from statistics import median


def digest(value):
    canonical = json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False)
    return sha256(canonical.encode()).hexdigest()


@dataclass(frozen=True)
class Action:
    accepts: tuple
    task: str
    prop: str
    motion: str
    proof: str
    camera: str
    final: str
    material: str
    shape: str
    resource_units: int
    hook: str
    reason: str
    engines: tuple = ("cpu",)


# Edges run from typed data through an action to an observable result.
ACTIONS = {
    "coins": Action(("doubling",), "choose", "coins", "multiply", "count", "dolly",
                    "stacks", "brass", "cylinder", 4,
                    "Стопки растут. Когда рубль догонит цель?",
                    "Количество монет меняется ровно при каждом удвоении."),
    "scales": Action(("ledger",), "compare", "weights", "drop", "torque", "front",
                     "balance", "metal", "disc", 2,
                     "Грузы падают на весы. Что перевесит?",
                     "У сумм одинаковые плечи, поэтому наклон показывает знак разницы."),
    "hands": Action(("ledger",), "explain", "notes", "transfer", "cash", "subjective",
                    "pocket", "paper", "rectangle", 3,
                    "Купюры переходят из рук в руки. Хватит ли денег?",
                    "Каждое получение и списание видно в движении денег."),
    "rewind": Action(("ledger",), "investigate", "ledger", "rewind", "replay", "overhead",
                     "statement", "paper", "strip", 1,
                     "Журнал идёт назад. Какая запись объясняет итог?",
                     "Остаток до операции можно сравнить с остатком после неё."),
    "audit": Action(("table",), "find", "rows", "scan", "checksum", "overhead",
                    "comparison", "paper", "table", 1,
                    "В таблице подмена. Заметит ли её модель?",
                    "Ответ зафиксирован до сравнения с исходными строками."),
    "receipt": Action(("transactions",), "find", "tape", "scroll", "match", "tracking",
                      "pair", "paper", "strip", 2,
                      "По ленте едут чеки. Какой платёж повторился?",
                      "Дубль определяет код операции. У разных покупок суммы могут совпасть."),
    "chart": Action(("series", "ledger"), "predict", "series", "trace", "unmask", "tracking",
                    "continuation", "glass", "polyline", 1,
                    "Линия замирает. Куда пойдёт следующий отрезок?",
                    "Скрытый участок появляется только после паузы на выбор."),
    "towers": Action(("comparison", "ledger"), "estimate", "columns", "fly", "height", "orbit",
                     "skyline", "glass", "cuboid", 3,
                     "Камера пролетает между башнями. Какая выше?",
                     "Высота всех башен рассчитана в одной шкале."),
    "pipe": Action(("flow",), "trace", "flow", "split", "conserve", "tracking",
                   "reservoirs", "glass", "tube", 2,
                   "Поток разделяется. Сколько уйдёт на комиссию?",
                   "Две ветви вместе дают полную сумму до удержаний."),
}
OPENINGS = ("native", "pullback", "track")
LEDGER = frozenset(name for name, action in ACTIONS.items() if "ledger" in action.accepts)


def compatible(domain, facts, topic, mascot):
    for name, action in ACTIONS.items():
        if domain not in action.accepts or (mascot and name not in ("pipe", "receipt")):
            continue
        if topic == "savings" and name != "scales":
            continue
        if domain == "ledger":
            if name in ("chart", "towers") and any(x % 100 for x in facts["entries"]):
                continue
            if name == "towers" and not facts["net_minor"]:
                continue
        yield name


def fingerprint(name, facts, opening, mascot):
    action = ACTIONS[name]
    if "entries" in facts:
        causes = [key for key, _ in groupby("in" if value > 0 else "out" for value in facts["entries"])]
    else:
        causes = [action.motion, action.proof]

    return digest([action.task, causes, action.camera, OPENINGS[opening], action.proof, action.final, mascot])


def rank(brief, facts, domain, hits_for):
    """At most 5 compatible mechanics × 3 camera openings. No monetary ranking."""
    # studio_queue supplies both lists in descending version order.
    history = brief.get("history", [])[:30]
    published = brief.get("published", [])[:30]
    feedback = brief.get("feedback", {})
    mascot = brief.get("mascot", False)
    seed = brief["seed"]
    proposals = []

    for name in compatible(domain, facts, brief.get("topic"), mascot):
        action = ACTIONS[name]
        hits, reveal = hits_for(name)
        gaps = [b - a for a, b in zip(hits, hits[1:])]
        common = median(gaps) if gaps else reveal
        rhythm = sum(min(g, common) / max(g, common) for g in gaps) / len(gaps) if gaps else 1
        readability = min(1.0, common / 15)
        clarity = min(1.0, (brief["seconds"] * 30 - reveal) / 90)
        if domain == "ledger" and name in ("chart", "towers"):
            # A second encoding (price or height) requires time to decode.
            clarity *= 0.8

        keys = [fingerprint(name, facts, i, mascot) for i in range(len(OPENINGS))]
        repeated = [i for previous in (published, history) for i, key in enumerate(previous) if key in keys]
        novelty = 1 - max((0.7 ** i for i in repeated), default=0.0)

        for opening, key in enumerate(keys):
            if "opening" in brief.get("locked", []) and brief.get("opening", 0) != opening:
                continue
            if key in published or key in history:
                continue
            if feedback.get(key) in ("repeat", "boring"):
                continue

            metrics = {"clarity": round(clarity, 4), "novelty": round(novelty, 4),
                       "readability": round(readability, 4), "rhythm": round(rhythm, 4),
                       "cost": round(1 / action.resource_units, 4)}
            score = (30 * clarity + 25 * novelty + 20 * readability
                     + 15 * rhythm + 10 / action.resource_units)
            if feedback.get(key) == "like_opening":
                score += 1
            if feedback.get(key) == "too_much_text" and name in ("rewind", "receipt", "audit"):
                score -= 5

            proposals.append({"v": 1, "mechanic": name, "opening": opening, "task": action.task,
                              "start": action.motion if not opening else OPENINGS[opening], "proof": action.proof,
                              "hook": action.hook, "reason": action.reason, "fingerprint": key,
                              "metrics": metrics, "score": round(min(100, score), 4)})

    def ranking(candidate):
        # Keep a canonical opening for an explicit request. Vary only real ties.
        return (-candidate["score"], int(candidate["opening"] != 0),
                digest([seed, candidate["fingerprint"]]))

    selected = []
    for item in sorted(proposals, key=ranking):
        if any(sum(old[k] == item[k] for k in ("start", "task", "proof")) >= 2 for old in selected):
            continue
        item["id"] = chr(ord("A") + len(selected))
        selected.append(item)
        if len(selected) == 5:
            break

    return selected
