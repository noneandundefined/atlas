"""Deterministic compiler. No network, credentials, subprocesses or parsing of user commands."""

from copy import deepcopy

from .catalog import ACTIONS, OPENINGS, compatible, digest, fingerprint, rank
from .catalog_facts import PROVENANCE, calculate, demo, describe, normalize, projected, require

FPS = 30
SAMPLES = 48000 // FPS
OPERATIONS = {
    "coins": ("counts", "advantage_minor"),
    "scales": ("entries", "net_minor"),
    "hands": ("entries", "net_minor"),
    "rewind": ("entries", "net_minor"),
    "audit": ("rows", "changed"),
    "receipt": ("rows", "duplicate"),
    "chart": ("prices", "cut"),
    "towers": ("heights", "heights"),
    "pipe": ("total_minor", "net_minor"),
}


def _spread(n, start, end):
    return [end] if n == 1 else [start + (end - start) * i // (n - 1) for i in range(n)]


def _timing(name, facts, seconds):
    def frame(canonical):
        return (canonical * seconds + 8) // 16

    if name == "coins":
        n = facts["steps"]
        hits = _spread(n - 1, frame(20), frame(304)) + [frame(361)]
    elif name in ("scales", "hands", "rewind"):
        start = 70 if name == "rewind" else 24
        hits = _spread(len(facts["entries"]) - 1, frame(start), frame(282)) + [frame(365)]
    elif name in ("receipt", "audit"):
        hits = _spread(len(facts["rows"]), frame(22), frame(250))
        return hits, frame(350)
    elif name == "chart":
        cut = facts["cut"]
        count = len(facts["prices"]) - cut
        hits = _spread(cut, frame(8), frame(241)) + _spread(count, frame(327), frame(376))
        return hits, hits[cut]
    elif name == "towers":
        hits = [frame(76), frame(200), frame(340)]
    else:
        hits = _spread(10, frame(40), frame(360))
    return hits, hits[-1]


def _prepare(raw):
    brief = normalize(raw)
    facts = calculate(brief)

    def timing(name):
        return _timing(name, projected(facts, name), brief["seconds"])

    candidates = rank(brief, facts, facts["domain"], timing)
    if brief.get("auto") and candidates:
        from .catalog_motion import review

        def build(name, opening):
            hits, reveal = timing(name)
            return {"mechanic": name, "opening": opening, "frames": brief["seconds"] * FPS,
                    "seed": brief["seed"], "facts": projected(facts, name), "mascot": brief["mascot"],
                    "hits": hits, "reveal": reveal, "topic": brief.get("topic", "trading")}

        candidates = review(brief, facts, candidates, build)
    return brief, facts, candidates


def concepts(brief):
    if isinstance(brief, dict) and brief.get("mechanic") == "explainer":
        return compile_plan(brief)["concepts"]
    return _prepare(brief)[2]


def _scene(plan):
    name = plan["mechanic"]
    component = ACTIONS[name]
    prop = component.prop
    source, result = OPERATIONS[name]
    frames = plan["frames"]
    hits = plan["hits"]
    reveal = plan["reveal"]
    facts = plan["facts"]
    trail = []
    events = []
    previous = 0

    for index, frame in enumerate(hits, 1):
        start = max(previous, frame - 13) if name == "coins" else previous
        action = {"id": f"move{index}", "op": component.motion, "start": start, "end": frame,
                  "target": prop, "fact": source, "index": index - 1, "track": "action"}
        if index > 1:
            action["after"] = f"settle{index - 1}"

        commit = {"id": f"settle{index}", "op": "commit", "target": prop, "frame": frame,
                  "after": action["id"], "track": "action", "fact": source}
        if name == "coins":
            action["factor"] = 2
            commit.update(op="commit_count", count=facts[source][index])
        if name in ("scales", "hands", "rewind"):
            commit["balance_minor"] = facts["balances"][index]

        impact = {"id": f"impact{index}", "op": "play", "frame": frame, "sample": frame * SAMPLES,
                  "track": "effects", "after": commit["id"], "asset": component.material}
        events.extend((action, commit, impact))
        trail.append({"id": action["id"], "target": prop, "trigger": start, "complete": frame,
                      "cause": source, "effect": commit["id"], "cancellable": True})
        previous = frame

    reveal_at = sum(hit <= reveal for hit in hits)
    events.append({"id": "answer", "op": "reveal", "track": "text", "start": reveal,
                   "end": frames * 443 // 480 if name == "coins" else frames,
                   "after": f"settle{reveal_at}", "fact": result})
    # Python's stable sort preserves commit, sound, reveal ordering at an equal frame.
    events.sort(key=lambda event: event.get("frame", event.get("start")))

    objects = [{"id": prop, "parent": "world", "geometry": component.shape, "material": component.material,
                "motion": component.motion, "anchor": "center", "visible": [0, frames]}]
    if name == "scales":
        objects[0].update(mass_minor=list(map(abs, facts["entries"])), arms=[1, 1])
    if plan["mascot"]:
        objects.append({"id": "witness", "parent": "world", "geometry": "folded_note", "material": "paper",
                        "motion": "react", "anchor": "eyes", "visible": [0, frames]})

    graph = {"v": 1, "objects": objects, "actions": trail, "camera": component.camera,
             "opening": OPENINGS[plan["opening"]], "light": "studio", "result": component.proof}
    timeline = {"v": 1, "fps": FPS, "frame_count": frames, "seed": plan["seed"], "events": events,
                "tracks": ["action", "camera", "light", "text", "speech", "music", "effects"]}
    return graph, timeline


def validate_plan(plan):
    if plan["mechanic"] == "explainer":
        from .explain import validate_explainer
        return validate_explainer(plan)
    frames = plan["frames"]
    known = {}
    busy = {}
    timeline = plan["timeline"]
    targets = {obj["id"] for obj in plan["graph"]["objects"]}
    require(8 * FPS <= frames <= 30 * FPS and timeline["frame_count"] == frames
            and timeline["fps"] == FPS and len(timeline["events"]) <= 100, "Превышен лимит сцены.")
    for event in timeline["events"]:
        start = event.get("frame", event.get("start"))
        end = event.get("end", start)
        require(0 <= start <= end <= frames and start < frames and event["id"] not in known,
                "Выход за границы сцены или повтор события.")
        if "after" in event:
            require(known.get(event["after"], frames + 1) <= start, "Нарушена зависимость событий.")
        if "fact" in event:
            require(event["fact"] in plan["facts"], "Неизвестный факт.")
        if "target" in event:
            target = event["target"]
            require(target in targets and busy.get(target, 0) <= start, "Конфликт управления объектом.")
            busy[target] = end
        known[event["id"]] = end

    name, facts = plan["mechanic"], plan["facts"]
    request = {"mechanic": name, "inputs": facts["inputs"], "scope": facts["scope"],
               "source": facts["source"], "topic": plan["topic"],
               **{k: facts[k] for k in PROVENANCE if k in facts}}
    checked = projected(calculate(normalize(request)), name)
    require(digest(checked) == digest(facts), "Суммы или исходные данные изменились.")
    require(_timing(name, facts, frames // FPS) == (plan["hits"], plan["reveal"]), "События сдвинулись.")
    require(describe(facts, plan["topic"]) == (plan["title"], plan["caption"]), "Подпись расходится с фактами.")
    require(_scene(plan) == (plan["graph"], timeline), "Изменилась сцена.")


def compile_plan(brief, *, model=None, budget=None, cache=None):
    if isinstance(brief, dict) and brief.get("mechanic") == "explainer":
        from .explain import compile_explainer
        return compile_explainer(brief)
    brief, facts, candidates = _prepare(deepcopy(brief))
    name = brief["mechanic"]
    opening = brief.get("opening", 0)
    mascot = brief.get("mascot", name == "receipt")
    decision = {"mode": "explicit", "calls": 0}
    if brief.get("auto"):
        require(candidates, "Среди совместимых вариантов остались только повторы. Уточните постановку.")
        from .catalog_choice import choose

        selected, decision = choose(brief, candidates, model, budget, cache)
        name = selected["mechanic"]
        opening = selected["opening"]
        mascot = selected.get("mascot", mascot)

    topic = brief.get("topic", "trading")
    valid = compatible(facts["domain"], facts, topic, mascot)
    require(name in valid, "Замысел несовместим с исходными данными или закреплёнными объектами.")
    facts = projected(facts, name)
    hits, reveal = _timing(name, facts, brief["seconds"])
    title, caption = describe(facts, topic)

    plan = {"v": 1, "mechanic": name, "frames": brief["seconds"] * FPS, "seed": brief["seed"],
            "facts": facts, "hits": hits, "reveal": reveal, "caption": caption, "title": title,
            "opening": opening, "mascot": mascot, "audio": brief["audio"], "track": brief["track"],
            "topic": topic, "concepts": candidates, "choice": decision,
            "fingerprint": fingerprint(name, facts, opening, mascot)}
    plan["graph"], plan["timeline"] = _scene(plan)
    validate_plan(plan)
    return plan
