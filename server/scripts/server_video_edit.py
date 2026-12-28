"""Assemble provider video clips in the network-free Studio sandbox."""
from fractions import Fraction
from itertools import accumulate
import json
import os
import re
import stat
import subprocess
import time

from PIL import ImageFont

from studio.audio import FF, SPF, narration, score, stamp
from studio.render import FPS, checksum, digest, dump, extract, inspect, mux

ENGINE = "generated-video-1"
MECHANIC = "generated_video"
MAX_BYTES = 45_000_000
DISCLOSURE = "Сцены созданы с помощью ИИ. Это постановка."
HASHTAGS = ["#Shorts", "#AtlasInvesting", "#инвестиции"]


def text(value, limit):
    if isinstance(value, str):
        value = value.replace("\u00a0", " ").replace("\u202f", " ")
    if (not isinstance(value, str) or not value.strip() or len(value) > limit
            or not value.isprintable() or re.search(r"[<>{}\\]|\[\[", value)):
        raise ValueError("video_text")
    return " ".join(value.split())


def make_plan(model, title, scenes, durations, audio, source, demo):
    if (not isinstance(scenes, list) or not isinstance(durations, list)
            or not 2 <= len(scenes) == len(durations) <= 8
            or any(type(n) is not int or n not in (3, 4, 5) for n in durations)
            or not 10 <= sum(durations) <= 25 or audio not in ("silent", "music", "speech")
            or type(demo) is not bool):
        raise ValueError("video_timeline")
    model = text(model, 180)
    title = text(title, 48)
    if source is not None:
        source = text(source, 1900)
    lines = [dict(heading=text(scene["heading"], 32), line=text(scene["line"], 78)) for scene in scenes]
    if len(title) < 2 or any(len(scene["line"]) < 2 for scene in lines):
        raise ValueError("video_text")
    facts = dict(kind="model_draft", domain="story", scenes=lines, source=source, demo=demo)
    hits = [n * FPS for n in accumulate(durations, initial=0)]
    caption = " ".join(scene["line"] for scene in lines)
    return dict(v=1, mechanic=MECHANIC, video_model=model, title=title, caption=caption, facts=facts,
                durations=durations, hits=hits[:-1], frames=hits[-1], audio=audio)


def description(plan):
    facts = plan["facts"]
    # Preserve the complete attribution and disclosure within the delivery
    # adapter's limits, even for long news redirects. Only drop whole lines.
    footer = "\n\n".join(filter(None, (facts["source"], "Демонстрационные данные." if facts["demo"] else None,
                                      DISCLOSURE, "Atlas Investing", " ".join(HASHTAGS))))
    lines = [scene["line"] for scene in facts["scenes"]]
    while True:
        body = " ".join(lines) + "\n\n" + footer if lines else footer
        if len(body) <= 2048 and len(body.encode()) <= 5000:
            return body
        if not lines:
            raise ValueError("video_description")
        lines.pop()


def validate_video_plan(plan, result):
    facts = plan["facts"]
    expected = make_plan(plan["video_model"], plan["title"], facts["scenes"], plan["durations"],
                         plan["audio"], facts["source"], facts["demo"])
    manifest = result["manifest"]
    if (plan != expected or result["mechanic"] != MECHANIC or manifest["engine"] != ENGINE
            or result["video_model"] != plan["video_model"] or manifest["video_model"] != plan["video_model"]
            or result["durations"] != plan["durations"] or result.get("source") != facts["source"]
            or manifest["duration"] * FPS != plan["frames"] or manifest["audio"] != plan["audio"]
            or manifest["sha256"] != result["files"]["mp4"] or description(plan) != result["description"]):
        raise ValueError("video_plan")


def shots(folder, count):
    paths = [folder / f"shot-{index}.mp4" for index in range(count)]
    names = {path.name for path in paths}
    for path in folder.iterdir():
        entry = path.lstat()
        if (path.name not in names and path.name != "progress.json"
                or not stat.S_ISREG(entry.st_mode) or entry.st_nlink != 1
                or not 0 < entry.st_size <= MAX_BYTES):
            raise ValueError("video_files")
        names.discard(path.name)
    if names:
        raise ValueError("missing_shot")
    return paths


def probe(path, seconds):
    # Force the MOV demuxer. An arbitrary playlist or external media reference
    # must not be interpreted as a downloaded clip.
    info = subprocess.check_output(
        ["ffprobe", "-v", "error", "-protocol_whitelist", "file", "-f", "mov", "-select_streams", "v",
         "-show_entries", "stream=codec_name,width,height,duration,avg_frame_rate", "-of", "json", str(path)],
        timeout=12, stderr=subprocess.DEVNULL)
    streams = json.loads(info)["streams"]
    if len(streams) != 1:
        raise ValueError("video_tracks")
    stream = streams[0]
    width, height = stream["width"], stream["height"]
    duration = float(stream["duration"])
    if (stream["codec_name"] not in ("h264", "hevc", "av1", "vp9")
            or not 120 <= width <= 1440 or not 200 <= height <= 2560
            or not .42 <= width/height <= .77 or not seconds - .25 <= duration <= 30
            or not 8 <= Fraction(stream["avg_frame_rate"]) <= 120):
        raise ValueError("video_clip")
    return duration


def layout(phrase):
    # One layout for both 540p previews and 1080p exports. Keep the rightmost
    # 16 percent and bottom quarter clear for the Shorts controls.
    words = phrase.split()
    variants = [[phrase]] + [[" ".join(words[:i]), " ".join(words[i:])] for i in range(1, len(words))]
    for size in range(98, 36, -4):
        font = ImageFont.truetype("DejaVuSans-Bold.ttf", size)
        widths = {line: font.getlength(line) for rows in variants for line in rows}
        if widths[phrase] <= 816:
            return size, [phrase]
        best = min(variants[1:], key=lambda rows: max(widths[row] for row in rows), default=None)
        if best and max(widths[row] for row in best) <= 816:
            return size, best
    # Keep oversized single words on screen even when there is no natural break.
    middle = len(phrase) // 2
    return 38, [phrase[:middle], phrase[middle:]]


def timecode(frame):
    cs = round(frame * 100 / FPS)
    return f"0:00:{cs//100:02}.{cs%100:02}"


def title_card(first, last, phrase, accent):
    size, rows = layout(phrase)
    # Text has no ASS control characters. Only these server-side style tags
    # are allowed to reach libass. Contrast survives both dark and bright shots.
    style = rf"{{\move(486,1266,486,1230,0,145)\fad(52,85)\fs{size}}}"
    if accent:
        rows[-1] = r"{\1c&H88E6FF&}" + rows[-1]
    label = r"\N".join(rows)
    return f"Dialogue: 0,{timecode(first)},{timecode(last)},Title,,0,0,0,,{style}{label}"


def phrases(line):
    chunks = []
    for word in re.findall(r"\S{1,32}", line):
        if not chunks or len(chunks[-1]) + len(word) + 1 > 32:
            chunks.append(word)
        else:
            chunks[-1] += " " + word
    return chunks


def captions(plan, path):
    events = [
        "[Script Info]", "ScriptType: v4.00+", "PlayResX: 1080", "PlayResY: 1920",
        "ScaledBorderAndShadow: yes", "WrapStyle: 2", "",
        "[V4+ Styles]",
        "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, "
        "Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, "
        "Alignment, MarginL, MarginR, MarginV, Encoding",
        "Style: Title,DejaVu Sans,88,&H00FFFFFF,&H00FFFFFF,&H00131210,&H55000000,"
        "-1,0,0,0,100,100,0,0,1,6,4,5,0,0,0,1", "", "[Events]",
        "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text",
    ]
    for scene, start, duration in zip(plan["facts"]["scenes"], plan["hits"], plan["durations"]):
        end = start + duration * FPS
        heading = scene["heading"]
        if plan["audio"] == "speech":
            events.append(title_card(start, end - 7, heading, True))
            continue

        # The story must still make sense with music only or sound disabled.
        cue = start + FPS
        events.append(title_card(start, cue, heading, True))
        chunks = phrases(scene["line"])
        weights = [max(14, len(chunk)) for chunk in chunks]
        for part, weight in zip(chunks, accumulate(weights)):
            stop = start + FPS + round((end-start-FPS) * weight / sum(weights))
            events.append(title_card(cue, stop, part, False))
            cue = stop
    path.write_text("\n".join(events) + "\n", encoding="utf-8")


def soundtrack(plan, folder, track):
    cues = []
    if plan["audio"] == "speech":
        for scene, start, duration in zip(plan["facts"]["scenes"], plan["hits"], plan["durations"]):
            line = scene["line"]
            voice = narration(line, duration * FPS * SPF)
            cues.append((start*SPF, start*SPF + len(voice), line, voice))
        for extension in ("vtt", "srt"):
            body = "WEBVTT\n\n" if extension == "vtt" else ""
            for i, (start, end, line, _) in enumerate(cues, 1):
                times = stamp(start) + " --> " + stamp(end)
                if extension == "srt":
                    times = times.replace(".", ",")
                body += f"{i}\n{times}\n{line}\n\n"
            (folder / f"speech.{extension}").write_text(body, encoding="utf-8")

    # Use the speech-aware mixer with a quiet bed and accents at each cut.
    mix = dict(mechanic="explainer", hits=plan["hits"])
    return score(mix, plan["audio"], track, folder, cues, plan["frames"])


def picture(folder, paths, plan, width, progress):
    height = width * 16 // 9
    command = [*FF, "-v", "error", "-xerror", "-filter_complex_threads", "2"]
    filters = []
    for index, (path, seconds) in enumerate(zip(paths, plan["durations"])):
        duration = probe(path, seconds)
        command += ["-protocol_whitelist", "file", "-f", "mov", "-threads", "1", "-i", str(path)]
        # Add a four-frame handle beyond each cut to blend light changes
        # without shortening the timeline or drifting from the voice cues.
        ratio = max(1., seconds / duration)
        filters.append(f"[{index}:v:0]setpts=(PTS-STARTPTS)*{ratio:.8f},fps={FPS},"
                       f"scale={width}:{height}:force_original_aspect_ratio=increase:out_color_matrix=bt709,"
                       f"crop={width}:{height},setsar=1,format=yuv444p,trim=end_frame={seconds*FPS},"
                       f"tpad=stop_mode=clone:stop=4,settb=AVTB[shot{index}]")
        if index:
            previous = "shot0" if index == 1 else f"cut{index-1}"
            filters.append(f"[{previous}][shot{index}]xfade=transition=fade:duration={4/FPS:.8f}:"
                           f"offset={plan['hits'][index]/FPS}[cut{index}]")

    titles = folder / "titles.ass"
    captions(plan, titles)
    frames = plan["frames"]
    filters.append(f"[cut{len(paths)-1}]trim=end_frame={frames},ass={titles},format=yuv420p,"
                   "setparams=colorspace=bt709:color_primaries=bt709:color_trc=bt709[out]")
    budget = min(11_500_000, int(MAX_BYTES * 8 * .8 * FPS / frames) - 180_000)
    command += ["-filter_complex", ";".join(filters), "-map", "[out]", "-an", "-map_metadata", "-1",
                "-c:v", "libx264", "-threads", "4", "-preset", "veryfast", "-crf", "18",
                "-maxrate", str(budget), "-bufsize", str(budget), "-g", "60", "-r", str(FPS),
                "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709",
                "-x264-params", "colorprim=bt709:transfer=bt709:colormatrix=bt709",
                "-progress", "pipe:1", str(folder / "picture.mp4")]
    # Multiple decoders and the encoder share the sandbox address-space limit.
    env = {**os.environ, "MALLOC_ARENA_MAX": "2"}
    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env) as encoder:
        for line in encoder.stdout:
            if line.startswith(b"frame="):
                progress("rendering", int(line[6:]))
        if encoder.wait(timeout=45):
            raise ValueError("video_montage")
    titles.unlink()


def edit(folder, ticket):
    started = time.monotonic()
    width = ticket["width"]
    spec, generated = ticket["spec"], ticket["generated"]
    if (width not in (540, 1080) or not isinstance(generated, dict)
            or spec.get("video_model", ticket["video_model"]) != ticket["video_model"]):
        raise ValueError("video_output")
    plan = make_plan(ticket["video_model"], generated["title"], generated["scenes"], ticket["durations"],
                     spec.get("audio", "music"), spec.get("source"), ticket.get("demo", False) or spec.get("demo", False))
    if spec.get("seconds", sum(plan["durations"])) != sum(plan["durations"]):
        raise ValueError("video_timeline")
    paths = shots(folder, len(plan["hits"]))

    def progress(stage, frame):
        row = folder / "next.json"
        dump(row, dict(stage=stage, frame=frame))
        row.replace(folder / "progress.json")

    progress("validating", 0)
    dump(folder / "plan.json", plan)
    sound = soundtrack(plan, folder, ticket["id"] % 3)
    progress("rendering", 0)
    picture(folder, paths, plan, width, progress)
    frames = plan["frames"]
    progress("checking", frames)
    pending = folder / "pending.mp4"
    mux(folder, sound)
    checks, data = inspect(pending, frames, width, bool(sound), MAX_BYTES)
    if sound and not checks["peak"]:
        mux(folder, sound, -1.6 - data["true_peak_dbtp"])
        checks, data = inspect(pending, frames, width, True, MAX_BYTES)

    errors = [name for name, passed in checks.items() if not passed]
    quality = dict(v=1, engine=ENGINE, ok=not errors, checks={k:bool(v) for k,v in checks.items()},
                   measurements=data, errors=errors, warnings=[])
    dump(folder / "quality.json", quality)
    if errors:
        raise ValueError("quality_" + errors[0])

    extract(folder, FPS//2, "cover")
    transcript = description(plan)
    (folder / "caption.txt").write_text(plan["title"] + "\n\n" + transcript + "\n", encoding="utf-8")
    pending.replace(folder / "video.mp4")
    files = {"mp4": "video.mp4", "jpg": "cover.jpg", "txt": "caption.txt"}
    if plan["audio"] == "speech":
        files.update(srt="speech.srt", vtt="speech.vtt")
    hashes = {kind: checksum(folder / filename) for kind, filename in files.items()}
    manifest = dict(v=1, engine=ENGINE, video_model=plan["video_model"], width=width, height=width*16//9,
                    frames=frames, fps=FPS, duration=frames//FPS, bytes=data["bytes"], sha256=hashes["mp4"],
                    audio=plan["audio"], plan_sha256=checksum(folder / "plan.json"),
                    sample_rate=48000 if sound else None, impact_samples=sound[2] if sound else [])
    dump(folder / "manifest.json", manifest)
    result = dict(title=plan["title"], topic=plan["facts"]["domain"], description=transcript,
                  hashtags=HASHTAGS, source=plan["facts"]["source"], files=hashes, manifest=manifest,
                  video_model=plan["video_model"], mechanic=MECHANIC, quality=quality, facts=plan["facts"],
                  fingerprint=digest(plan["caption"].encode()), durations=plan["durations"], opening=0,
                  concepts=[], usage=dict(total_s=round(time.monotonic()-started, 3)))
    validate_video_plan(plan, result)
    (folder / "picture.mp4").unlink()
    (folder / "music.wav").unlink(missing_ok=True)
    for path in paths:
        path.unlink()
    return result
