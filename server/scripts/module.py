"""Generate a disabled example workflow without overwriting an existing module."""
import json
import os
from pathlib import Path
import re
import sys


def save(path, data):
    with path.open("x", encoding="utf-8") as file:
        json.dump(data, file, ensure_ascii=False, indent=2)
        file.write("\n")


def create(root, name):
    if not re.fullmatch(r"[a-z][a-z0-9_]{0,30}", name):
        raise ValueError("Invalid module name")
    destination = root / name
    destination.mkdir(parents=True, exist_ok=False)
    for folder in ("schemas", "workflows", "templates", "tests"):
        (destination / folder).mkdir()

    tool = name + ".preview"
    save(destination / "manifest.json", {
        "id": name, "version": "1.0.0", "kind": "workflow", "enabled": False,
        "roles": ["owner"], "permissions": ["text.read"], "requires": ["echo"],
        "commands": [{"name": name, "tool": tool}],
        "tools": [{"name": tool, "version": 1, "input_schema": "schemas/input.json",
                   "output_schema": "schemas/output.json", "workflow": "workflows/preview.json"}],
    })
    schema = {"type": "object", "properties": {"text": {"type": "string"}},
              "required": ["text"], "additionalProperties": False}
    for direction in ("input", "output"):
        save(destination / "schemas" / (direction + ".json"), schema)
    save(destination / "workflows/preview.json", {
        "id": tool, "version": 1,
        "steps": [{"id": "echoed", "tool": "echo.repeat", "args": {"text": "$input.text"}}],
        "output": {"text": "$steps.echoed.text"},
    })
    save(destination / "tests/preview.json", {
        "input": {"text": "Проверка"}, "expected": {"text": "Проверка"}
    })
    return destination


if __name__ == "__main__":
    try:
        print(create(Path("src/modules"), os.environ.get("ATLAS_MODULE_NAME", "")))
    except (ValueError, FileExistsError) as error:
        sys.exit(str(error))
