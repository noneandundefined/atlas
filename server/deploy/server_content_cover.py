"""Validate and re-encode an AI image or return a verified course file."""
from base64 import b64decode, b64encode
from hashlib import sha256
from io import BytesIO
import json
from pathlib import Path
import signal
import sys
from uuid import UUID

from PIL import Image, ImageDraw, ImageFont


def file(data):
    snapshot = data["snapshot"]
    fmt = data["format"]
    if data["source"] != "course" or fmt not in ("pdf", "docx"):
        raise ValueError()
    folder = str(UUID(snapshot["artifact"]))
    path = Path("/studio") / folder / ("lesson." + fmt)
    if path.resolve(strict=True) != path or path.stat().st_size > 10 * 1024 * 1024:
        raise ValueError()
    raw = path.read_bytes()
    if not raw or sha256(raw).hexdigest() != snapshot["files"][fmt]:
        raise ValueError()
    return raw


def cover(data):
    source = b64decode(data["png"], validate=True)
    with Image.open(BytesIO(source), formats=["PNG"]) as image:
        if image.is_animated or min(image.size) < 256 or max(image.size) > 3072:
            raise ValueError()
        rgb = image.convert("RGB")
    if data["logo"]:
        draw = ImageDraw.Draw(rgb)
        unit = min(rgb.size) // 32
        font = ImageFont.truetype("/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", unit)
        badge = "ATLAS INVESTING"
        width = round(font.getlength(badge))
        draw.rounded_rectangle((unit, unit, width + 3 * unit, 4 * unit), unit // 2, fill="#141c2b")
        draw.text((2 * unit, 2 * unit), badge, font=font, fill="#a2e8cc")
    out = BytesIO()
    rgb.save(out, format="PNG")
    return out.getvalue()


if __name__ == "__main__":
    signal.alarm(20)
    try:
        request = json.load(sys.stdin)
        blob = cover(request) if "png" in request else file(request)
        if len(blob) > 10 * 1024 * 1024:
            raise ValueError()
        json.dump({"base64": b64encode(blob).decode("ascii")}, sys.stdout)
    except Exception:
        sys.exit(1)
