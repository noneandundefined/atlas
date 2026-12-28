"""Compile checked coin/character geometry and ask Blender for a local VFX pass."""
import json
from math import cos, log2, sin
from pathlib import Path
import subprocess

from ..art.canvas import ease, lerp
from ..art.mint import coin_state, towers
from ..scenes_cli import run


def frame_geometry(plan, frame):
    if plan["mechanic"] == "receipt":
        reaction = ease((frame-plan["reveal"]+3)/10)
        return {"frame": frame, "gaze": .8*sin(frame*.047)+.2, "reaction": reaction}
    step, count = coin_state(plan, frame)
    hits = plan["hits"]
    last = hits[step-1] if step else 0
    upcoming = hits[step] if step < len(hits) else plan["frames"]
    t = (frame-last)/(upcoming-last)
    growth = ease(1-(upcoming-frame)/min(13, upcoming-last)) if step < len(hits) else 0
    angle = .015*plan["seed"]%1 + (step+t)*.067
    now = {(x, y): n for x, y, n in towers(count)}
    stacks = []
    for x, y, amount in towers(count*2 if growth else count):
        mass = lerp(now.get((x, y), 0), amount, growth)
        height = .105*mass if mass <= 8 else .84+.23*log2(mass/8)
        if height > .015:
            stacks.append([x*cos(angle)-y*sin(angle), y*cos(angle)+x*sin(angle), height])
    return {"frame": frame, "stacks": stacks, "progress": step+t, "logical_count": count}


def render(plan, start, end, width, context, clip):
    geometry = {"width": width, "prop": plan["mechanic"],
                "frames": [frame_geometry(plan, frame) for frame in range(start, end)]}
    (context / "geometry.json").write_text(json.dumps(geometry, allow_nan=False))
    script = Path(__file__).with_name("geometry.py")
    subprocess.run(["blender", "--background", "--factory-startup", "--disable-autoexec", "--threads", "4",
                    "--python-exit-code", "1", "--python", str(script)], cwd=context,
                   timeout=7200, check=True)
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-framerate", "30", "-i", str(context / "%04d.png"),
                    "-vf", "scale=out_color_matrix=bt709:out_range=tv,format=yuv420p,hqdn3d=5:4:2.5:2",
                    "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709",
                    "-an", "-c:v", "libx264", "-movflags", "+faststart", str(clip)],
                   timeout=180, check=True)


if __name__ == "__main__":
    run("blender", ("R01", "R06"), ("coins", "receipt"), render)
