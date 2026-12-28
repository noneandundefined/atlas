"""Fetch only the pinned Linux x64 voice engine and offline Russian model at build time."""
import hashlib
import io
from pathlib import Path
import urllib.request
from zipfile import ZipFile


def archive(url, digest):
    with urllib.request.urlopen(url, timeout=180) as response:
        payload = response.read(64 * 1024 * 1024)
    if hashlib.sha256(payload).hexdigest() != digest:
        raise ValueError("Unexpected voice dependency digest")
    return ZipFile(io.BytesIO(payload))


root = Path("/opt/atlas-voice")
root.mkdir(parents=True, exist_ok=True)
with archive("https://files.pythonhosted.org/packages/fc/ca/83398cfcd557360a3d7b2d732aee1c5f6999f68618d1645f38d53e14c9ff/vosk-0.3.45-py3-none-manylinux_2_12_x86_64.manylinux2010_x86_64.whl",
             "25e025093c4399d7278f543568ed8cc5460ac3a4bf48c23673ace1e25d26619f") as wheel:
    (root / "libvosk.so").write_bytes(wheel.read("vosk/libvosk.so"))
    for name in wheel.namelist():
        if "LICENSE" in name:
            (root / "LICENSE").write_bytes(wheel.read(name))

with archive("https://alphacephei.com/vosk/models/vosk-model-small-ru-0.22.zip",
             "961d5ff98a17f4aa6de69864d0aa71fa5bac682301d2b5d17a3f24c5c99a46d4") as model:
    model.extractall(root)
