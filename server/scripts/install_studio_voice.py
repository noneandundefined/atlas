"""Install the pinned Piper CPU runtime and Russian voice in a clean Docker build stage."""
import hashlib
import io
import json
from pathlib import Path
import platform
import sys
import time
import urllib.error
import urllib.request
from zipfile import ZipFile


LIB = Path("/usr/lib/atlas/tts")
DATA = Path("/usr/share/atlas/tts")
VOICE = ("https://huggingface.co/rhasspy/piper-voices/resolve/"
         "6992629d6fdfcf57cbf19cae34e747a532a390f6/ru/ru_RU/dmitri/medium/")
FILES = {
    "MODEL_CARD": "4da875aca6642bd96f0327705e874cbbcc44bc1790ee1d08b3fc0eb266523e5d",
    "ru_RU-dmitri-medium.onnx": "9ed9941bac7373f2ec1be36627e0e71a349a59ca5522d4363fd50701db05193a",
    "ru_RU-dmitri-medium.onnx.json": "c3741c9c1558fc38e902fd80d39155c32a7d019d7d17e3a43eac66b7bd3fbe09",
}
# The media image already provides NumPy. Only the CPU runtime wheels are
# required here. Never invoke setup.py, install training tools or start Piper.
COMMON = {
    "flatbuffers/26.12.11": "d66fbef33012bcb895eed8254f91ced8c3d5ef4ed6019ae3fe96195edd53e6b3",
    "packaging/26.4": "81383611a09c1bc0b08b76e0fd5829d7c6824c65b27a6aee339da133f4233ea2",
    "pathvalidate/3.3.1": "5263baab691f8e1af96092fa5137ee17df5bdfbd6cff1fcac4d6ef4bc2e1735f",
    "protobuf/7.37.1": "4bd055200f6efc2ce1a7bdfc73c9849092b2c12b3a3f6be4d39cc1d1c4a7331d",
}
NATIVE = {
    "x86_64": {
        "piper-tts/1.9.2": "d6a62533362dc536efba5a71723a53c12676466904bea0ffe0d9e731b2e212a5",
        "onnxruntime/1.32.0": "02ea12a28c069ea8510093d95a7f6ff8126bfd9fc5c0d3381c03b80fb2b424ba",
    },
    "aarch64": {
        "piper-tts/1.9.2": "1105913940446b371c4561a2ddbb06b13aacacaa60cffb1301a2ac982780545e",
        "onnxruntime/1.32.0": "54d02baff2df38777b4c3cc7af326406fe8b8a48f54720f4c446d2d327920a79",
    },
}


def fetch(url, digest=None):
    limit = (64 if digest else 2) << 20
    for attempt in range(3):
        try:
            with urllib.request.urlopen(url, timeout=180) as response:
                body = response.read(limit+1)
            break
        except (urllib.error.URLError, TimeoutError):
            if attempt == 2:
                raise
            time.sleep(2**attempt)
    if len(body) > limit or (digest and hashlib.sha256(body).hexdigest() != digest):
        raise ValueError("Unexpected Studio voice dependency digest or size")
    return body


def wheel(release, digest):
    # PyPI only locates a file whose content hash was fixed above.
    metadata = json.loads(fetch(f"https://pypi.org/pypi/{release}/json"))
    for entry in metadata["urls"]:
        url = entry["url"]
        if (url.startswith("https://files.pythonhosted.org/packages/") and url.endswith(".whl")
                and entry["digests"]["sha256"] == digest):
            return fetch(url, digest)
    raise ValueError(f"Pinned wheel unavailable for {release}")


def main():
    machine = platform.machine()
    if sys.version_info[:2] != (3, 13) or machine not in NATIVE:
        raise RuntimeError("Studio voice requires CPython 3.13 on Linux amd64 or arm64")
    LIB.mkdir(parents=True, exist_ok=True)
    DATA.mkdir(parents=True, exist_ok=True)
    for name, digest in FILES.items():
        (DATA / name).write_bytes(fetch(VOICE+name, digest))
    for release, digest in (COMMON | NATIVE[machine]).items():
        with ZipFile(io.BytesIO(wheel(release, digest))) as archive:
            archive.extractall(LIB)


if __name__ == "__main__":
    main()
