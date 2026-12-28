"""FFmpeg master, independent decode and release measurements. No network inputs."""
import hashlib
import json
import os
from pathlib import Path
import resource
import subprocess
import time

import numpy as np
from PIL import Image

from studio.audio import FF, measure, score, subtitle, validate_pcm, voices
from studio.planner import compile_plan
from studio.scenes import draw

ENGINE = "cpu-1.0"
FPS = 30


def dump(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, sort_keys=True, indent=2, allow_nan=False) + "\n")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def checksum(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def encode(folder, plan, frames, width, cues, progress, bitrate, drawings=True):
    height = width * 16 // 9
    command = [*FF, "-loglevel", "error", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{width}x{height}",
               "-r", "30", "-i", "-", "-vf", "scale=out_color_matrix=bt709:out_range=tv,format=yuv420p",
               "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709",
               "-c:v", "libx264", "-x264-params", "colorprim=bt709:transfer=bt709:colormatrix=bt709",
               "-threads", "4", "-preset", "veryfast", "-crf", "18",
               "-maxrate", str(bitrate), "-bufsize", str(bitrate), "-g", "60", "-y", str(folder / "picture.mp4")]
    points = {0, frames // 2, min(frames-1, plan["reveal"] + 30), frames - 1}
    expected = {}
    with subprocess.Popen(command, stdin=subprocess.PIPE) as encoder:
        for i in range(frames):
            picture = draw(plan, i, width, text=drawings)
            if picture.mode != "RGB" or picture.size != (width, height):
                raise ValueError("invalid_canvas")
            if plan["mechanic"] != "explainer":
                subtitle(i, picture, cues)
            encoder.stdin.write(picture.tobytes())
            if i in points:
                expected[i] = picture.convert("L").resize((90, 160))
            if i % 15 == 14 or i+1 == frames:
                progress("rendering", i+1)
        encoder.stdin.close()
        if encoder.wait(timeout=45):
            raise ValueError("encode_failed")
    return expected


def mux(folder, sound, correction=0):
    args = [*FF, "-loglevel", "error", "-y", "-i", str(folder / "picture.mp4")]
    if sound:
        path, gain, _ = sound
        args += ["-i", str(path), "-af", f"volume={gain+correction:.3f}dB", "-c:a", "aac", "-b:a", "160k", "-ar", "48000"]
    args += ["-c:v", "copy", "-movflags", "+faststart", "-map_metadata", "-1", str(folder / "pending.mp4")]
    subprocess.run(args, check=True, timeout=60)


def inspect(path, frames, width, audible, limit, expected=None):
    info = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-of", "json", "-show_streams",
                                               "-show_format", str(path)], timeout=15))
    streams = info["streams"]
    video = streams[0]
    with path.open("rb") as stream:
        header = stream.read(262144)
    checks = {
        "dimensions": (video["width"], video["height"]) == (width, width * 16 // 9),
        "clock": video["r_frame_rate"] == video["avg_frame_rate"] == "30/1" and int(video["nb_frames"]) == frames,
        "duration": abs(float(info["format"]["duration"]) - frames/30) < .04,
        "codec": video["codec_name"] == "h264" and video["pix_fmt"] == "yuv420p",
        "matrix": all(video.get(key) == "bt709" for key in ("color_space", "color_transfer", "color_primaries")),
        "faststart": 0 < header.find(b"moov") < header.find(b"mdat"),
        "size": 0 < path.stat().st_size <= limit,
        "tracks": len(streams) == 1 + int(audible),
    }
    measurements = {"bytes": path.stat().st_size, "frames": frames, "width": width}
    if audible:
        audio = streams[1]
        checks["audio"] = (audio["codec_name"] == "aac" and audio["sample_rate"] == "48000"
                           and abs(float(audio["duration"]) - frames/30) <= .04)
        loudness, peak = measure(path)
        measurements.update(lufs=loudness, true_peak_dbtp=peak)
        checks["peak"] = peak <= -1
        checks["level"] = -22 <= loudness <= -12
    # Decode both streams to completion. A short packet read or late decoder error blocks release.
    raw = subprocess.check_output([*FF, "-v", "error", "-xerror", "-threads", "3", "-i", str(path),
                                   "-map", "0:v:0", "-vf", "scale=90:160,format=gray", "-f", "rawvideo", "-",
                                   "-map", "0:a?", "-f", "null", "-"] if audible else
                                  [*FF, "-v", "error", "-xerror", "-threads", "3", "-i", str(path),
                                   "-vf", "scale=90:160,format=gray", "-f", "rawvideo", "-"], timeout=100)
    decoded = np.frombuffer(raw, dtype=np.uint8).reshape((frames, 160, 90))
    changes = np.abs(np.diff(decoded.astype(np.int16), axis=0)).mean(axis=(1, 2))
    measurements.update(max_flash=float(changes.max()), moving_frames=int((changes > .08).sum()))
    checks["movement"] = measurements["moving_frames"] > frames * .12
    checks["flashes"] = not (changes > 85).any()
    if expected:
        delta = max(float(np.abs(decoded[i].astype(np.int16) - np.asarray(ref)).mean()) for i, ref in expected.items())
        measurements["max_keyframe_error"] = round(delta, 3)
        checks["decoded_keys"] = delta < 12
    return checks, measurements


def extract(folder, frame, name):
    subprocess.run([*FF, "-v", "error", "-ss", f"{frame / FPS:.6f}", "-threads", "2",
                    "-i", str(folder / "pending.mp4"), "-frames:v", "1", "-q:v", "2", "-y",
                    str(folder / (name + ".jpg"))], timeout=30, check=True)


def reuse_picture(cache, previous, key, destination):
    # Only the dispatcher can pin the expected bytes. A sidecar in the volume is not proof.
    if not cache or not previous or previous.get("key") != key:
        return False
    source = cache / "video.mp4"
    try:
        if (source.is_symlink() or not source.is_file() or source.stat().st_size != previous["bytes"]
                or checksum(source) != previous["sha256"]):
            return False
        subprocess.run([*FF, "-v", "error", "-y", "-i", str(source), "-an", "-c:v", "copy",
                        str(destination)], check=True, timeout=30)
    except (OSError, subprocess.SubprocessError):
        return False
    return True


def render(brief, folder, *, width=1080, progress=lambda *_: None, clip=False, drawings=True,
           limit=45000000, cache=None, previous=None, owner_pcm=None):
    if not isinstance(brief, dict):
        raise ValueError("invalid_brief")
    if owner_pcm is not None or "owner_sha256" in brief:
        validate_pcm(owner_pcm)
        if brief.get("audio") != "music" or brief.get("owner_sha256") != digest(owner_pcm):
            raise ValueError("owner_pcm_mismatch")
    folder = Path(folder)
    folder.mkdir(parents=True, exist_ok=True)
    if folder.is_symlink() or width not in (540, 1080) or not 1 <= limit <= 50000000:
        raise ValueError("output_policy")
    try:
        return _render(brief, folder, width, progress, clip, drawings, limit, cache, previous, owner_pcm)
    finally:
        if owner_pcm is not None:
            (folder / "music.wav").unlink(missing_ok=True)
            (folder / "pending.mp4").unlink(missing_ok=True)


def _render(brief, folder, width, progress, clip, drawings, limit, cache, previous, owner_pcm):
    started = time.monotonic()
    progress("planning", 0)
    plan = compile_plan(brief)
    frames = 60 if clip else plan["frames"]
    if not 60 <= frames <= 900:
        raise ValueError("duration")
    progress("validating", 0)
    mode = "silent" if clip and owner_pcm is None else plan["audio"]
    if mode not in ("music", "silent", "speech"):
        raise ValueError("audio")
    for name in ("facts", "graph", "timeline"):
        dump(folder / (name + ".json"), plan[name])
    dump(folder / "plan.json", plan)
    dump(folder / "brief.json", brief)
    if mode != "speech":
        for extension in ("srt", "vtt", "txt"):
            (folder / ("speech." + extension)).unlink(missing_ok=True)
    cues = voices(plan, folder) if mode == "speech" else []
    sound = score(plan, mode, brief.get("track", 0), folder, cues, frames, owner_pcm=owner_pcm)
    ready = time.monotonic()
    progress("rendering", 0)
    picture_key = digest(json.dumps([ENGINE, width, frames, drawings, limit, plan["mechanic"], plan["seed"],
                        plan["facts"], plan["topic"], plan["hits"], plan["reveal"], plan.get("opening"), plan.get("mascot"),
                        [[a, b, line] for a, b, line, _ in cues]], sort_keys=True).encode())
    cached = reuse_picture(cache, previous, picture_key, folder / "picture.mp4")
    expected = None
    if not cached:
        budget = min(11500000, int(limit * 8 * .80 * FPS / frames) - 180000)
        if budget < 300000:
            raise ValueError("transport_size")
        expected = encode(folder, plan, frames, width, cues, progress, budget, drawings)
    encoded = time.monotonic()
    progress("checking", frames)
    temp = folder / "pending.mp4"
    mux(folder, sound)
    checks, data = inspect(temp, frames, width, bool(sound), limit, expected)
    fixes = []
    if sound and not checks["peak"]:
        correction = -1.6 - data["true_peak_dbtp"]
        mux(folder, sound, correction)
        fixes.append({"gain_db": correction})
        checks, data = inspect(temp, frames, width, True, limit, expected)
    errors = [name for name, result in checks.items() if not result]
    report = dict(v=1, engine=ENGINE, ok=not errors, checks={k:bool(v) for k,v in checks.items()},
                  thresholds={"max_bytes":limit,"peak_dbtp":-1,"lufs":[-22,-12],"key_mae":12},
                  measurements=data, errors=errors, warnings=[], corrections=fixes)
    dump(folder / "quality.json", report)
    if errors:
        raise ValueError("quality_" + errors[0])
    for name, frame in (("start", 0), ("middle", frames//2), ("result", min(frames-1, plan["reveal"]+30)),
                        ("cover", min(frames//5, max(0,plan["reveal"]-1)))):
        extract(folder, frame, name)
    sha = checksum(temp)
    manifest = dict(v=1, engine=ENGINE, width=width, height=width*16//9, frames=frames, fps=30,
                    duration=frames//30, bytes=temp.stat().st_size, sha256=sha, audio=mode,
                    plan_sha256=checksum(folder / "plan.json"), picture_key=picture_key, reused_video=cached,
                    impact_samples=sound[2] if sound else [], sample_rate=48000 if sound else None,
                    resource_versions={"pillow":Image.__version__, "numpy":np.__version__,
                     "ffmpeg":subprocess.check_output(["ffmpeg","-version"], text=True).splitlines()[0].split()[2]})
    if owner_pcm is not None:
        manifest["owner_sha256"] = brief["owner_sha256"]
    dump(folder / "manifest.json", manifest)
    dump(folder / "package.json", dict(v=1, platform="telegram", visibility="private", sha256=sha,
         title=plan["title"], description=plan["caption"], hashtags=["#учебныйпример"], source=plan["facts"]["kind"]))
    (folder / "caption.txt").write_text(plan["caption"] + "\n")
    (folder / "picture.mp4").unlink()
    (folder / "music.wav").unlink(missing_ok=True)
    usage = dict(planning_audio_s=round(ready-started,3), encode_s=round(encoded-ready,3),
                 verify_mux_s=round(time.monotonic()-encoded,3), total_s=round(time.monotonic()-started,3),
                 process_peak_kib=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss,
                 child_peak_kib=resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss,
                 model_calls=0, model_microusd=0)
    dump(folder / "usage.json", usage)
    os.replace(temp, folder / "video.mp4")
    return dict(plan=plan, manifest=manifest, quality=report, usage=usage)
