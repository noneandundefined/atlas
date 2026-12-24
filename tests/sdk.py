import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def fixture(directory, library):
    for name in ("echo", "lesson", "remote"):
        root = directory / name
        shutil.copytree(Path("examples") / name, root)
        if name != "echo":
            shutil.copyfile("examples/echo/text.json", root / "text.json")
    shutil.copyfile(library, directory / "echo/module.so")


def checksum(worker):
    return hashlib.sha256(worker.read_bytes()).digest()


def run(output):
    worker = output / "worker"
    baseline = checksum(worker)
    with tempfile.TemporaryDirectory() as working:
        base = Path(working)
        root = base / "modules"
        root.mkdir()
        runner = (output / "registry-test").resolve()
        source = Path("examples/echo/module.c").resolve()
        compiler = [os.environ.get("CC", "cc"), "-std=c17", "-Wall", "-Wextra", "-Wpedantic",
                    "-Werror", "-fPIC", "-shared", "-I", str(Path("include").resolve()), str(source)]
        subprocess.run(compiler + ["-o", "module.so"], cwd=base, check=True)
        subprocess.run(compiler + ["-DTEST_BAD_ABI", "-o", "bad.so"], cwd=base, check=True)
        fixture(root, base / "module.so")
        invalid = base / "bad"
        invalid.mkdir()
        fixture(invalid, base / "bad.so")

        generator = Path("scripts/module.py").resolve()
        for name, valid in (("bad/../name", False), ("", False), ("education", True), ("education", False)):
            process = subprocess.run([sys.executable, generator], cwd=base,
                                     env=dict(os.environ, ATLAS_MODULE_NAME=name), capture_output=True)
            assert (process.returncode == 0) == valid
        generated = base / "src/modules/education"
        shutil.copytree(generated, root / "education")
        test = json.loads((generated / "tests/preview.json").read_text())
        assert test["input"] == test["expected"]
        subprocess.run([runner, root, invalid, "examples/policy.json"], check=True)
    assert baseline == checksum(worker)
    print("sdk: separate build, generated workflow, unchanged worker checksum ok")


if __name__ == "__main__":
    run(Path(sys.argv[1]))
