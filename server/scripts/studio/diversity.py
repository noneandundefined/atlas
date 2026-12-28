"""Offline evaluation on real CPU scene sketches, with separate threshold calibration."""

from collections import Counter
from functools import lru_cache
import json
from pathlib import Path
import time

from PIL import Image, ImageOps

from .catalog import digest
from .catalog_facts import ROOT
from .catalog_motion import SIMILARITY_THRESHOLD, WIDTH, distance, grayscale, samples
from .planner import compile_plan, demo
from .scenes import draw

DEST = Path("build/studio/acceptance")
SEEDS = (3741, 9807, 348)
CASES = json.loads((ROOT / "examples/studio/pairs.json").read_text())
BAD = ("{", "X", '{"v":1,"pick":"A","fact":"someone_else"}',
       '{"v":1,"pick":"A","hook":"Заработай миллион!"}', "X" * 170,
       '{"v":1,"pick":"A","command":"sendVideo"}', None, "no_budget", "timeout")


def _alternate_amounts(brief):
    data = brief["inputs"]
    if "gain_minor" in data:
        data.update(gain_minor=12000, loss_minor=36000)
    if "prices" in data:
        data["prices"] = [x * 2 for x in data["prices"]]
    if "heights" in data:
        data["heights"] = [x * 2 for x in data["heights"]]
    if "fee_minor" in data:
        data.update(fee_minor=5000)
    if "steps" in data:
        data.update(target_minor=90000000)
    if "answer" in data:
        data["original"][0] += 500
        data["rows"][0] += 500
    if "rows" in data and "answer" not in data:
        data["rows"][0]["amount_minor"] += 500


@lru_cache(maxsize=64)
def _clip(name, variant):
    brief = {**demo(name), "seed": CASES["seed"]}
    if variant in ("numbers", "palette_and_caption"):
        _alternate_amounts(brief)
    if variant in ("pullback", "track"):
        brief.update(opening=1 if variant == "pullback" else 2)
    frames = samples(compile_plan(brief), 1.035 if variant == "tempo" else 1)
    if variant == "palette_and_caption":
        # Captions are removed before comparison. Permute colour channels before grayscale.
        frames = [Image.merge("RGB", (im.getchannel("B"), im.getchannel("G"), im.getchannel("R")))
                  for im in frames]
    elif variant == "camera":
        frames = [im.crop((2, 4, WIDTH - 2, im.height - 4)).resize(im.size) for im in frames]
    elif variant == "mirror":
        frames = [ImageOps.mirror(im) for im in frames]
    return grayscale(frames)


def _pairs(group):
    cases = CASES[group]
    results = []
    for name in cases:
        ref = _clip(name, "native")
        for variant in CASES["near_copies"]:
            value = distance(ref, _clip(name, variant))
            results.append(dict(left=name, right=name, transformation=variant, copy=True, distance=value))
        others = [x for x in cases if x != name]
        for i, variant in enumerate(CASES["different"]):
            other = others[i % len(others)]
            value = distance(ref, _clip(other, variant))
            results.append(dict(left=name, right=other, transformation=variant, copy=False, distance=value))
    return results


def _measure(pairs, threshold):
    matrix = Counter()
    disputed = []
    for row in pairs:
        predicted = row["distance"] <= threshold
        matrix[("true" if predicted == row["copy"] else "false") + ("_copy" if predicted else "_different")] += 1
        if predicted != row["copy"]:
            disputed.append(row)
    return {"found_copies": matrix["true_copy"], "missed_copies": matrix["false_different"],
            "false_blocks": matrix["false_copy"], "accepted_different": matrix["true_different"],
            "disputed": disputed}


def _calibrate(pairs):
    distances = sorted({row["distance"] for row in pairs})
    candidates = [(a + b) / 2 for a, b in zip(distances, distances[1:])]

    def error(value):
        metrics = _measure(pairs, value)
        return metrics["false_blocks"] + metrics["missed_copies"]

    return min(candidates, key=error)


def _run(brief, index, mode):
    answer = BAD[index % len(BAD)] if mode == "invalid" else "A"
    replies = iter(["Z", "A"] if mode == "invalid" and index % 11 == 0 else [answer, answer])
    sizes = []

    def fixture(prompt):
        reply = next(replies)
        sizes.append({"input_bytes": len(prompt.encode()),
                      "output_bytes": len(reply.encode()) if reply else 0})
        if reply == "timeout":
            raise TimeoutError
        return reply

    model = None if mode == "local" else fixture
    budget = 0 if answer == "no_budget" else 2
    if mode == "letter" and len(compile_plan(brief)["concepts"]) > 1:
        replies = iter(["ABC"[index % 3]])
    started = time.monotonic()
    plan = compile_plan({**brief, "auto": True}, model=model, budget=budget)
    duration = (time.monotonic() - started) * 1000
    return plan, {"mode": mode, "calls": sizes, "decision": plan["choice"]["mode"],
                  "mechanic": plan["mechanic"], "elapsed_ms": round(duration, 3)}


def _sketches():
    names = json.loads((ROOT / "examples/studio/briefs.json").read_text())
    sheet = Image.new("RGB", (WIDTH * 3, WIDTH * 16 // 9 * len(names)))
    sketch_cache = {}
    runs = []
    index = 0
    for y, name in enumerate(names):
        for x, seed in enumerate(SEEDS):
            brief = {**demo(name), "seed": seed}
            explicit = compile_plan(brief)
            sheet.paste(draw(explicit, explicit["reveal"] + 8, WIDTH, text=False), (x * WIDTH, y * WIDTH * 16 // 9))
            for mode in ("local", "letter", "repeat", "invalid"):
                plan, report = _run(brief, index, mode)
                key = digest([plan["graph"], plan["seed"], plan["facts"]])
                if key not in sketch_cache:
                    clip = grayscale(samples(plan))
                    sketch_cache[key] = digest(clip.round().tolist())
                if plan["facts"]["inputs"] != brief["inputs"]:
                    raise ValueError("Подменены исходные данные.")
                runs.append(dict(report, name=name, seed=seed, fingerprint=plan["fingerprint"], sketch=sketch_cache[key]))
            index += 1
    sheet.save(DEST / "sketches.png")
    return runs


def _invalid():
    blocked = []
    for name in ("R02", "R05", "R06", "pipe"):
        brief = demo(name)
        if name == "R02":
            brief["inputs"]["net_minor"] = 9000
        elif name == "R05":
            brief["inputs"]["rows"] = brief["inputs"]["original"]
        elif name == "R06":
            brief["inputs"]["rows"][4]["id"] = "P6"
        else:
            brief["inputs"]["fee_minor"] = -1
        try:
            compile_plan(brief)
        except ValueError as exc:
            blocked.append({"case": name, "reason": str(exc)})
    return blocked


def main():
    DEST.mkdir(parents=True, exist_ok=True)
    if set(CASES["calibration"]) & set(CASES["validation"]):
        raise ValueError("Наборы проверки и настройки пересекаются.")
    pairs = _pairs("calibration")
    threshold = SIMILARITY_THRESHOLD
    held_out = _pairs("validation")
    metrics = _measure(held_out, threshold)
    runs = _sketches()
    blocks = _invalid()
    baseline = {**demo("R02"), "auto": True}
    plans = [compile_plan(baseline, model=lambda _: letter, budget=1) for letter in ("A", "C")]
    change = distance(*(grayscale(samples(p)) for p in plans))
    distinct = len({row["mechanic"] for row in runs})
    # Compute repetition across independent topics, excluding reruns of one seed under other modes.
    defaults = [row for row in runs if row["mode"] == "local" and row["seed"] == SEEDS[0]]
    repetition = 1 - len({row["fingerprint"] for row in defaults}) / len(defaults)
    report = {"v": 1, "threshold": threshold, "calibration_optimum": _calibrate(pairs),
              "calibration": _measure(pairs, threshold), "validation": metrics,
              "calibration_pairs": pairs, "validation_pairs": held_out, "runs": runs, "briefs": len(defaults),
              "seeds": SEEDS, "modes": dict(Counter(row["decision"] for row in runs)), "blocked": blocks,
              "model_calls": 0, "tokens": 0, "microusd": 0, "live": "на живой модели не проверено",
              "distinct_mechanics": distinct, "repeat_share": repetition, "a_to_c_distance": change,
              "a_to_c_mechanics": [p["mechanic"] for p in plans]}
    (DEST / "diversity.json").write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
    print(f"{len(runs)} plans, {len(blocks)} blocked, {distinct} mechanics, "
          f"{metrics['found_copies']} copies found, {metrics['false_blocks']} false blocks.")
    if (len(runs) != 144 or len(blocks) != 4 or metrics["found_copies"] < 18
            or metrics["false_blocks"] > 2 or change <= threshold):
        raise SystemExit("Studio diversity acceptance failed. See diversity.json.")


if __name__ == "__main__":
    main()
