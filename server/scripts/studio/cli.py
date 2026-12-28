"""Reproducible offline Studio acceptance runs."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

from PIL import Image, ImageFont

from studio.audio import FF, piper_voice, russian_line
from studio.catalog_facts import ROOT as PROJECT
from studio.planner import demo
from studio.render import checksum, render

ROOT = Path("build/studio/acceptance")
FULL = ("R01", "R02", "R03", "R04", "R05", "R06")
SAMPLES = ("chart", "towers", "pipe", "audit_miss", "savings", "break_even")


def doctor():
    ROOT.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=ROOT):
        pass
    if shutil.disk_usage(ROOT).free < (512 << 20):
        raise SystemExit("Для рендера нужно не менее 512 МиБ.")
    codecs = subprocess.check_output([*FF, "-encoders"], text=True)
    for codec in ("libx264", "aac"):
        if codec not in codecs:
            raise SystemExit("Отсутствует " + codec)
    if not shutil.which("ffprobe"):
        raise SystemExit("Нет ffprobe")
    if shutil.which("espeak-ng"):
        test = subprocess.check_output(["espeak-ng", "--stdout", "-v", "ru", "Рубль"], timeout=8)
        if not test.startswith(b"RIFF") or len(test) <= 44:
            raise SystemExit("Не удалось синтезировать русскую речь.")
    if piper_voice() is not None:
        sound, rate = russian_line("Инвестиции", 155)
        if not sound or not rate:
            raise SystemExit("Не удалось проверить голос для коротких роликов.")
        print("Озвучка объяснений · Piper · Дмитрий")
    elif shutil.which("espeak-ng"):
        print("Озвучка объяснений · резервный голос eSpeak NG")
    else:
        print("Русский голос недоступен. Для роликов укажи «без диктора».")
    for name in ("DejaVuSans.ttf", "DejaVuSans-Bold.ttf"):
        font = ImageFont.truetype(name, 34)
        if any(not font.getmask(c).getbbox() for c in "Я−₽"):
            raise SystemExit("Неполный шрифт " + name)
    for optional in ("espeak-ng", "blender", "remotion"):
        print(optional, shutil.which(optional) or "не установлен, необязательно")
    print("CPU · libx264 · AAC · 540×960 и 1080×1920 · кириллица · ₽ · запись разрешена")
    print("Свободно", shutil.disk_usage(ROOT).free >> 20, "МиБ")


def compare():
    with tempfile.TemporaryDirectory(dir=ROOT) as temp:
        args = []
        for example in FULL[1:4]:
            dest = Path(temp)/example
            render(demo(example), dest, width=540, clip=True, drawings=False)
            args += ["-i", str(dest/"video.mp4")]
        path = ROOT/"openings.mp4"
        subprocess.run([*FF,"-v","error","-y",*args,"-filter_complex","hstack=inputs=3",
                        "-an","-c:v","libx264","-pix_fmt","yuv420p","-movflags","+faststart", str(path)], check=True)
        subprocess.run([*FF,"-v","error","-xerror","-i",str(path),"-f","null","-"], check=True)


def verify_bundle(folder, validators):
    files = {}
    for key, validator in validators.items():
        files[key] = json.loads((folder / f"{key}.json").read_text())
        validator.validate(files[key])
    meta = files["manifest"]
    plan = json.loads((folder / "plan.json").read_text())
    ok = (files["quality"]["ok"] and all(files["quality"]["checks"].values())
          and checksum(folder / "video.mp4") == meta["sha256"] == files["package"]["sha256"]
          and (folder / "video.mp4").stat().st_size == meta["bytes"]
          and checksum(folder / "plan.json") == meta["plan_sha256"]
          and all(files[key] == plan[key] for key in ("facts", "graph", "timeline"))
          and files["package"]["description"] == plan["caption"] == (folder / "caption.txt").read_text().strip())
    if not ok:
        raise ValueError(f"{folder.name} · проверь целостность демо")
    return files


def report():
    from jsonschema import Draft202012Validator

    schemas = {"manifest": "RenderManifest", "quality": "QualityReport", "package": "PublicationPackage",
               "facts": "FactSet", "graph": "SceneGraph", "timeline": "Timeline", "brief": "Brief"}
    validators = {key: Draft202012Validator(json.loads(
        (PROJECT / "src/modules/studio/schemas" / f"{name}.json").read_text())) for key, name in schemas.items()}
    for example in SAMPLES:
        verify_bundle(ROOT / example, validators)
    sheet = Image.new("RGB", (216*len(FULL), 384*3))
    lines = ["# Atlas Studio · учебные ролики", "",
             "[Первые две секунды без подписей](openings.mp4) · [Сравнение кадров](frames.jpg) · [Проверка повторов](diversity.json)",
             "", "У каждой полной версии 480 кадров, 16 секунд, 1080 × 1920, 30 кадров/с.", "",
             "| Видео | Качество | Размер, МиБ | LUFS | Пик, дБТП | Сборка, с | Python, МиБ | Дочерние процессы, МиБ |",
             "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |"]
    total = calls = cost = 0
    for col, name in enumerate(FULL):
        folder = ROOT / name
        files = verify_bundle(folder, validators)
        meta = files["manifest"]
        usage = json.loads((folder / "usage.json").read_text())
        data = files["quality"]["measurements"]
        if [meta[key] for key in ("frames", "width", "height", "fps")] != [480, 1080, 1920, 30]:
            raise ValueError(f"{name} · проверь целостность демо")
        for row, key in enumerate(("start", "middle", "result")):
            with Image.open(folder / f"{key}.jpg") as frame:
                sheet.paste(frame.resize((216, 384), Image.Resampling.LANCZOS), (216*col, 384*row))
        total += usage["total_s"]
        calls += usage["model_calls"]
        cost += usage["model_microusd"]
        lines.append(f"| [{name}]({name}/video.mp4) | [Отчёт]({name}/quality.json) | {meta['bytes']/1048576:.2f} | "
                     f"{data.get('lufs', '—')} | {data.get('true_peak_dbtp', '—')} | {usage['total_s']:.2f} | "
                     f"{usage['process_peak_kib']/1024:.1f} | {usage['child_peak_kib']/1024:.1f} |")
    lines += ["", f"Сумма длительностей сборки {total:.2f} с. Вызовов модели {calls}. Расход на модель {cost/1e6:.6f} USD.",
              "Указаны максимумы RSS к моменту записи каждого отчёта. Пики процессов могли приходиться на разное время.",
              "", "В папке каждой версии лежат факты, таймлайн, граф, манифест, обложка, кадры, подпись и замеры.",
              "Для оценки на телефоне посмотри ролик один раз без звука. Что произошло? Что хотелось узнать? Чем это доказано?"]
    sheet.save(ROOT / "frames.jpg", quality=95)
    (ROOT / "report.md").write_text("\n".join(lines)+"\n", encoding="utf-8")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("examples", nargs="+", choices=FULL+SAMPLES+("doctor","compare","report","all"))
    parser.add_argument("--audio", choices=("silent","music","speech"))
    args = parser.parse_args()
    doctor()
    for example in (FULL+SAMPLES+("compare","report") if "all" in args.examples else args.examples):
        if example == "doctor":
            continue
        if example == "compare":
            compare()
            continue
        if example == "report":
            report()
            continue
        brief = demo(example)
        brief["audio"] = args.audio or ("speech" if example == "R05" else "music")
        result = render(brief, ROOT / example, width=1080 if example in FULL else 540)
        print(example, result["usage"], result["manifest"]["bytes"], flush=True)


if __name__ == "__main__":
    main()
