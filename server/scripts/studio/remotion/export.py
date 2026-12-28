"""Pass numerical chart fields only to a precompiled, isolated composition."""
import json
from pathlib import Path
import subprocess

from ..scenes_cli import run


def render(plan, start, end, width, context, clip):
    fields = {k: plan[k] for k in ("hits", "reveal", "frames")}
    fields.update(prices=plan["facts"]["prices"], cut=plan["facts"]["cut"],
                  ledger="entries" in plan["facts"], start=start, end=end, width=width)
    subprocess.run(["node", str(Path(__file__).with_name("render.mjs"))], cwd=context,
                   input=json.dumps(fields, allow_nan=False).encode(), timeout=900, check=True)
    if not clip.is_file():
        raise ValueError("renderer_no_output")


if __name__ == "__main__":
    run("remotion", ("chart",), ("chart",), render)
