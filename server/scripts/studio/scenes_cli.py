"""Restricted entry point for optional, silent VFX passes. No owner credentials."""
import argparse
from hashlib import file_digest
import json
from pathlib import Path
import subprocess
import sys
import tempfile

from .planner import compile_plan, demo


def verify(path, n, width):
    info = subprocess.check_output(["ffprobe", "-v", "error", "-show_streams", "-of", "json",
                                    str(path)], timeout=15)
    streams = json.loads(info)["streams"]
    video = streams[0]
    if (len(streams) != 1 or video["codec_name"] != "h264" or video["pix_fmt"] != "yuv420p"
            or video["width"] != width or video["height"] != width*16//9
            or video["avg_frame_rate"] != "30/1" or int(video["nb_frames"]) != n):
        raise ValueError("invalid_clip")
    subprocess.run(["ffmpeg", "-v", "error", "-xerror", "-i", str(path), "-f", "null", "-"],
                   timeout=120, check=True)
    with path.open("rb") as stream:
        return file_digest(stream, "sha256").hexdigest()


def unique(pairs):
    if len(dict(pairs)) != len(pairs):
        raise ValueError("duplicate_field")
    return dict(pairs)


def run(engine, presets, mechanics, render):
    cli = argparse.ArgumentParser()
    cli.add_argument("preset", choices=(*presets, "stdin"))
    cli.add_argument("--start", type=int, default=0)
    cli.add_argument("--length", type=int, default=60)
    cli.add_argument("--width", type=int, default=540, choices=(270, 540, 1080))
    args = cli.parse_args()
    if args.preset == "stdin":
        data = sys.stdin.buffer.read(16385)
        if len(data) > 16384:
            raise ValueError("oversized_brief")
        brief = json.loads(data, object_pairs_hook=unique)
    else:
        brief = demo(args.preset)
    if not isinstance(brief, dict) or brief.get("auto") or brief.get("mechanic") not in mechanics:
        raise ValueError("explicit_pass_required")
    plan = compile_plan(brief)
    start = args.start
    end = start+args.length
    if (plan["mechanic"] not in mechanics or plan["opening"] or not 0 <= start < end <= plan["frames"]
            or (plan["mechanic"] == "receipt" and not plan["mascot"])):
        raise ValueError("unsupported_pass")
    output = Path("/out")
    if output.is_symlink() or any(output.iterdir()):
        raise ValueError("empty_destination_required")
    with tempfile.TemporaryDirectory() as scratch:
        context = Path(scratch)
        clip = output / ".clip.mp4"
        render(plan, start, end, args.width, context, clip)
        checksum = verify(clip, args.length, args.width)
        report = {"v": 1, "engine": engine, "mechanic": plan["mechanic"], "fingerprint": plan["fingerprint"],
                  "start": start, "end": end, "width": args.width, "fps": 30, "audio": "silent",
                  "sha256": checksum, "bytes": clip.stat().st_size}
        (output / "pass.json").write_text(json.dumps(report, indent=2))
        clip.rename(output / "clip.mp4")
