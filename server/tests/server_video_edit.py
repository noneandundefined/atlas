"""Network-free checks for model clip assembly. Run inside the server image."""
from hashlib import sha256
import json
from pathlib import Path
import shutil
import subprocess
import sys
import unittest
from uuid import uuid4

sys.path.insert(0, str(Path.cwd() / "scripts"))
from server_media_publish import verify
from studio.runner import artifact
from PIL import Image


def render(ticket):
    return subprocess.run([sys.executable, "-I", "-B", "scripts/server_media.py"],
                          input=json.dumps(ticket, ensure_ascii=False).encode(), timeout=320, capture_output=True)


def job(mode, width):
    scenes = [
        dict(prompt="Door opens", heading="Сколько стоит ждать?", line="Лена ждала скидку на камеру."),
        dict(prompt="Incoming call", heading="Один звонок", line="Клиенту нужен фотограф на выходные."),
        dict(prompt="Empty studio", heading="Цена промедления", line="Заказ забрал другой фотограф."),
    ]
    spec = dict(kind="idea", audio=mode, video_model="test-video", seconds=12)
    ticket = dict(id=19, kind="studio", width=width, artifact=str(uuid4()), spec=spec,
                  generated=dict(title="Неделя до распродажи", scenes=scenes), video_model="test-video",
                  durations=[3, 4, 5], demo=True)
    folder = artifact(ticket["artifact"])
    folder.mkdir(mode=0o700)
    for i, seconds in enumerate(ticket["durations"]):
        subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=360x640:r=24",
                        "-t", str(seconds), "-vf", f"hue=h={i*120}", "-an", "-c:v", "libx264",
                        "-threads", "1", "-preset", "ultrafast", str(folder / f"shot-{i}.mp4")],
                       check=True, timeout=30)
    return ticket, folder


class Edit(unittest.TestCase):
    def test_modes(self):
        for mode, width in (("silent", 540), ("speech", 540), ("music", 1080)):
            with self.subTest(mode=mode):
                ticket, folder = job(mode, width)
                if width == 1080:
                    ticket["spec"]["source"] = "https://example.test/".ljust(1900, "x")
                finished = render(ticket)
                self.assertEqual(finished.returncode, 0, finished.stderr)
                result = json.loads((folder / "result.json").read_text())
                self.assertEqual(result["video_model"], "test-video")
                self.assertEqual(result["manifest"]["frames"], 360)
                self.assertEqual(result["manifest"]["audio"], mode)
                self.assertTrue(result["quality"]["ok"])
                self.assertFalse(list(folder.glob("shot-*.mp4")))
                self.assertIn("ИИ", result["description"])
                self.assertNotIn("prompt", str(result))
                with Image.open(folder / "cover.jpg") as image:
                    self.assertEqual(image.size, (width, width * 16 // 9))
                for fmt, name in {"mp4":"video.mp4", "jpg":"cover.jpg", "txt":"caption.txt"}.items():
                    self.assertEqual(result["files"][fmt], sha256((folder / name).read_bytes()).hexdigest())
                if mode == "speech":
                    self.assertIn("00:00:03,000 -->", (folder / "speech.srt").read_text())
                    self.assertIn("00:00:07.000 -->", (folder / "speech.vtt").read_text())
                if width == 1080:
                    self.assertLessEqual(len(result["description"]), 2048)
                    self.assertIn(ticket["spec"]["source"], result["description"])
                    package = dict(artifact=ticket["artifact"], data=result, auto=False)
                    self.assertEqual(len(verify(package)), result["manifest"]["bytes"])
                    with self.assertRaises(ValueError):
                        verify(dict(package, auto=True))
                    with self.assertRaises(ValueError):
                        verify(dict(package, data=dict(result, description="Подмена")))
                    with self.assertRaises(ValueError):
                        verify(dict(package, data=dict(result, video_model="other")))

    def test_reject_unsafe_and_corrupt_clips(self):
        ticket, folder = job("silent", 540)
        bad = folder / "shot-1.mp4"
        bad.unlink()
        for case in ("missing", "symlink", "corrupt"):
            if case == "symlink":
                bad.symlink_to(folder / "shot-0.mp4")
            if case == "corrupt":
                bad.unlink()
                bad.write_bytes(b"not video")
            self.assertNotEqual(render(ticket).returncode, 0, case)
            self.assertFalse((folder / "result.json").exists(), case)

    def test_eight_clips(self):
        ticket, folder = job("silent", 540)
        ticket["spec"]["seconds"] = 24
        ticket["durations"] = [3] * 8
        ticket["generated"]["scenes"] = (ticket["generated"]["scenes"] * 3)[:8]
        for i in range(3, 8):
            shutil.copyfile(folder / "shot-0.mp4", folder / f"shot-{i}.mp4")
        finished = render(ticket)
        self.assertEqual(finished.returncode, 0, finished.stderr)
        manifest = json.loads((folder / "manifest.json").read_text())
        self.assertEqual(manifest["frames"], 720)

    def test_no_template_fallback(self):
        ticket, folder = job("silent", 540)
        ticket["durations"] = [3] * 3
        self.assertNotEqual(render(ticket).returncode, 0)
        self.assertFalse((folder / "result.json").exists())
        del ticket["video_model"]
        ticket["artifact"] = str(uuid4())
        self.assertNotEqual(render(ticket).returncode, 0)
        self.assertFalse(artifact(ticket["artifact"]).exists())


if __name__ == "__main__":
    unittest.main()
