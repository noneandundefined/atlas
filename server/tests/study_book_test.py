"""Reproduce the PDF editions without a model, personal data or network access."""
import base64
from copy import deepcopy
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, "scripts")
from lessons import render
from materials import command
from study_book import LABELS


def export(lesson):
    result = render(lesson, command)
    assert "material" in result, result.get("text")
    data = base64.b64decode(result["material"]["data"])
    text = subprocess.check_output(["pdftotext", "-layout", "-", "-"], input=data).decode()
    assert text.count("\f") == lesson["limit"]
    assert text.count("?") == 3 and "�" not in text
    return data, text


figures = dict(buy="10000,00", sell="10200,00", rate="0,10", first="10,00", second="10,20",
               gross="200,00", fees="20,20", net="179,80")
sample = dict(format="pdf", style="blue", language="ru", level="beginner", page=0, limit=5,
              data={"sections": [{"title": "Sample", "body": "Example", "figures": figures}]})
original = deepcopy(sample)
editions = []
courses = []
for mode, (name, _) in LABELS.items():
    pdf, text = export(dict(sample, layout=mode))
    assert name.upper() in text and "179,80 ₽" in text
    editions.append(text)
    courses.append(render(dict(sample, layout=mode, format="course"), command)["text"])
    if len(sys.argv) > 1:
        (Path(sys.argv[1])/f"atlas-{mode}.pdf").write_bytes(pdf)
    if mode == "research":
        alternate, words = export(dict(sample, layout=mode, style="plum"))
        assert pdf != alternate and words == text
assert sample == original
assert len(set(editions)) == len(set(courses)) == 3
assert all("Занятие 3" in text and "179,80 ₽" in text and text.count("?") == 3 for text in courses)
assert "Ключ к заданиям" in courses[1]

_, single = export(dict(sample, limit=1, goal="Проверь округление", link="https://example.org/study"))
assert "example.org" in single and "Проверь округление" in single and "179,80 ₽" in single
_, zero = export(dict(sample, data={"sections": [{"title": "Zero", "body": "Fees", "figures":
    dict(figures, first="0,00", second="0,00", fees="0,00", rate="0,00", net="200,00")}]}))
assert "200,00 ₽" in zero

parts = [{"title": "Проверка текста", "body": "Отдели факт от предположения."}]
for value in ["Условие", "Допущение", "Ошибка", "Проверка"]:
    part = {"title": value, "body": value+" встречается в тексте."}
    if value != "Ошибка":
        part["quiz"] = {"question": "Что отмечено в тексте?", "choices": [value, "Прогноз", "Реклама"],
                        "reason": "Сопоставь ответ с исходным текстом.", "correct": 0}
    parts.append(part)
generated = dict(sample, layout="workbook", generated_topic="Критическое чтение", data={"sections": parts})
pdf, text = export(generated)
assert "Черновик ИИ" in text and all(part["title"] in text for part in parts)
if len(sys.argv) > 1:
    (Path(sys.argv[1])/"atlas-theory.pdf").write_bytes(pdf)
duplicate = deepcopy(generated)
duplicate["data"]["sections"][3]["body"] = parts[0]["body"]
assert "material" not in render(duplicate, command)
ambiguous = deepcopy(generated)
ambiguous["data"]["sections"][1]["quiz"]["choices"][1] = "условие"
assert "material" not in render(ambiguous, command)
assert "material" not in render(dict(generated, generated_topic="Текст "*300), command)
print("study book: three editions, quiz keys, restyle, draft label, one-page fallback and zero fees ok")
