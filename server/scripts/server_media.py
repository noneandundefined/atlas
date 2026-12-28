"""Private, network-free CPU renderer. The ticket contains no credentials."""
import json
from pathlib import Path
from random import Random
import shutil
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from studio.runner import STORE, artifact, restrict

TOPICS = ["coins", "scales", "shares", "pipe", "chart", "receipt", "bonds",
          "hands", "towers", "audit", "investments", "rewind"]


def simulation(topic, seed):
    """Vary the timing and order of events, not just their labels or colours."""
    rng = Random(f"atlas-v1-{topic}-{seed}")
    if topic in ("scales", "hands", "rewind"):
        order = ["win", "loss"] + [rng.choice(("win", "loss")) for _ in range(rng.randint(3, 10))]
        rng.shuffle(order)
        return dict(wins=order.count("win"), losses=order.count("loss"), order=order,
                    gain_minor=rng.randint(1, 5)*5000, loss_minor=rng.randint(1, 6)*5000)
    if topic == "chart":
        prices = [100]
        for _ in range(rng.randint(8, 16)):
            prices.append(prices[-1] + rng.choice((-5, -2, 1, 3, 6)))
        return dict(prices=prices, cut=rng.randrange(4, len(prices)-1))
    if topic == "towers":
        return dict(heights=rng.sample(range(30, 147), 3), labels=["A", "B", "C"])
    if topic == "receipt":
        rows = [dict(id="P"+str(i+1), amount_minor=rng.randint(1, 95)*100) for i in range(5)]
        rows.insert(rng.randint(3, 5), rows[rng.randrange(3)].copy())
        return dict(rows=rows)
    if topic == "audit":
        original = [rng.randint(2, 60)*1000 for _ in range(5)]
        rows = original.copy()
        rows[rng.randrange(5)] += 500
        return dict(rows=rows, original=original, answer=rng.randint(1, 5))
    if topic == "pipe":
        return dict(total_minor=rng.randint(10, 25)*10000, fee_minor=rng.randint(1, 30)*100)
    return dict(steps=rng.randint(10, 20), target_minor=rng.choice((1000000, 10000000, 100000000)))


def choose(ticket):
    from studio.planner import compile_plan
    spec = ticket["spec"]
    history = ticket["history"]
    start = (ticket["id"]-1) % len(TOPICS)
    topics = (TOPICS[start:] + TOPICS[:start] if spec["kind"] == "atlas"
              else [spec["kind"]])
    fallback = None
    for topic in topics:
        if ticket.get("auto") and topic in ("shares", "bonds", "investments"):
            continue
        for index in range(3):
            opening = (ticket["id"] + index) % 3
            brief = dict(seconds=spec.get("seconds", 16), seed=ticket["id"] % (2**31),
                         audio=spec.get("audio", "music"), opening=opening,
                         history=history, track=ticket["id"] % 3, scope="owner")
            if topic in ("news", "idea", "shares", "bonds", "investments"):
                content = ticket["generated"] if topic in ("news", "idea") else {"subject": topic}
                brief.update(mechanic="explainer", inputs=content,
                             source="news_"+str(spec["news_id"]) if topic == "news" else topic)
            else:
                brief.update(mechanic=topic, auto=spec["kind"] == "atlas")
                if spec["kind"] == "atlas":
                    brief["locked"] = ["opening"]
                    brief["inputs"] = simulation(topic, ticket["id"] + len(TOPICS)*index)
                elif "inputs" in spec:
                    brief["inputs"] = spec["inputs"]
            try:
                plan = compile_plan(brief)
            except ValueError:
                if spec["kind"] == "atlas":
                    continue
                raise
            if plan["fingerprint"] not in history:
                # The planner scores one candidate per visual proof. Avoid consecutive
                # copies of the same proof even when the sequence of gains differs.
                if spec["kind"] == "atlas" and plan["mechanic"] in ticket.get("recent", []):
                    fallback = fallback or brief
                    for concept in plan["concepts"]:
                        if concept["mechanic"] not in ticket["recent"] and concept["fingerprint"] not in history:
                            return dict(brief, auto=False, mechanic=concept["mechanic"], opening=concept["opening"])
                    continue
                return brief
    if fallback:
        return fallback
    raise ValueError("repeated_story")


def studio(folder, ticket):
    from studio.render import checksum, dump, render

    def progress(stage, frame):
        row = folder / "next.json"
        dump(row, dict(stage=stage, frame=frame))
        row.replace(folder / "progress.json")

    brief = choose(ticket)
    result = render(brief, folder, width=ticket["width"], progress=progress)
    plan = result.pop("plan")
    facts = plan["facts"]
    source = facts.get("reference") or ticket["spec"].get("source")
    note = "Учебная симуляция." if facts["kind"] == "simulation" else "Образовательный материал."
    if facts["kind"] == "model_draft":
        note = "Черновик ИИ. Сведения требуют проверки."
    if ticket["spec"].get("demo"):
        note = "Демонстрационные данные. " + note
    hashtags = ["#Shorts", "#AtlasInvesting", "#инвестиции"]
    description = "\n\n".join(filter(None, (note, plan["caption"], source,
                                           "Telegram — Atlas Investing", " ".join(hashtags))))
    (folder/"caption.txt").write_text(plan["title"]+"\n\n"+description+"\n")
    files = {"mp4": "video.mp4", "jpg": "cover.jpg", "txt": "caption.txt"}
    if brief["audio"] == "speech":
        files.update(srt="speech.srt", vtt="speech.vtt")
    hashes = {kind: checksum(folder / filename) for kind, filename in files.items()}
    return dict(result, title=plan["title"], topic=facts["domain"], description=description,
                hashtags=hashtags, fingerprint=plan["fingerprint"], mechanic=plan["mechanic"],
                opening=plan["opening"], facts=facts, concepts=plan["concepts"],
                source=source, files=hashes)


def run(ticket):
    folder = artifact(ticket["artifact"])
    if shutil.disk_usage(STORE).free < (512 << 20):
        raise OSError("space")
    if ticket["kind"] == "course":
        import server_media_course

    video = "video_model" in ticket or "video_model" in ticket.get("spec", {})
    if video:
        # The worker staged the generated clips under this private artifact UUID.
        if (ticket["kind"] != "studio" or not ticket.get("video_model")
                or folder.is_symlink() or not folder.is_dir()):
            raise ValueError("video_directory")
        import server_video_edit
    else:
        folder.mkdir(mode=0o700)
    restrict(folder, None)
    if ticket["kind"] == "course":
        result = server_media_course.create(folder, ticket)
    elif video:
        result = server_video_edit.edit(folder, ticket)
    else:
        result = studio(folder, ticket)
    (folder/"result.json").write_text(json.dumps(result, ensure_ascii=False, allow_nan=False))


if __name__ == "__main__":
    try:
        run(json.loads(sys.stdin.buffer.read(65537)))
    except Exception as error:
        print("media generation failed", type(error).__name__, file=sys.stderr)
        sys.exit(3 if isinstance(error, OSError) else 2 if isinstance(error, ValueError) else 1)
