"""Short offline probes for final media, timing, cache and ticket handling."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import uuid
import wave

import numpy as np
from PIL import Image

from studio import runner
from studio.audio import owner_bed, score, SPF
from studio.planner import compile_plan, demo
from studio.render import checksum, digest, inspect, render, reuse_picture


class OutputTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def test_silent_decode_and_forged_cache(self):
        folder = self.root / "sample"
        folder.mkdir()
        (folder / "speech.srt").write_text("stale")
        result = render(demo("R02"), folder, width=540, clip=True)
        self.assertFalse((folder / "speech.srt").exists())
        self.assertTrue(result["quality"]["ok"])
        self.assertEqual(result["manifest"]["audio"], "silent")
        self.assertEqual(result["manifest"]["frames"], 60)
        source = folder / "video.mp4"
        checks, data = inspect(source, 60, 540, False, 100, {0: Image.new("L", (90, 160), 255)})
        self.assertFalse(checks["size"])
        self.assertFalse(checks["decoded_keys"])
        self.assertGreater(data["moving_frames"], 8)
        previous = {"bytes": source.stat().st_size, "sha256": checksum(source), "key": "a"}
        destination = self.root / "picture.mp4"
        self.assertFalse(reuse_picture(folder, previous, "b", destination))
        self.assertTrue(reuse_picture(folder, previous, "a", destination))
        destination.unlink()
        with source.open("r+b") as output:
            output.write(b"altered")
        (folder / "manifest.json").write_text(json.dumps({"picture_key": "a", "sha256": checksum(source)}))
        self.assertFalse(reuse_picture(folder, previous, "a", destination))
        self.assertFalse(destination.exists())

    def test_audio_timing(self):
        plan = compile_plan(demo("R01"))
        path, _, hits = score(plan, "music", 0, self.root, [], 480)
        self.assertEqual(len(hits), 20)
        self.assertEqual(hits, [f*SPF for f in plan["hits"]])
        self.assertGreater(hits[-1]-hits[-2], hits[-2]-hits[-3])
        with wave.open(str(path)) as stream:
            self.assertEqual(stream.getnframes(), 480*SPF)
            self.assertEqual(stream.getframerate(), 48000)

    def test_owner_track_limits(self):
        brief = {**demo("R03"), "audio": "music"}
        for data in (b"", b"x", bytes(960002), bytes(32000)):
            with self.assertRaisesRegex(ValueError, "owner_pcm"):
                render({**brief, "owner_sha256": digest(data)}, self.root, owner_pcm=data)
        pcm = b"\0\x01" * 16000
        pinned = {**brief, "owner_sha256": digest(pcm)}
        for spec, raw in [(brief, pcm), (pinned, None), (pinned, pcm[:-2]), ({**pinned, "audio": "speech"}, pcm)]:
            with self.assertRaisesRegex(ValueError, "owner_pcm"):
                render(spec, self.root, owner_pcm=raw)
        self.assertFalse((self.root / "music.wav").exists())

    def test_owner_track_in_final_aac(self):
        pcm = (16000 * np.sin(np.arange(16000) * 2*np.pi*440/16000)).astype("<i2").tobytes()
        bed = owner_bed(pcm, 96000)
        self.assertEqual(bed[0], 0)
        self.assertFalse(np.any(bed[47999:]))
        self.assertEqual(owner_bed(pcm*30, 96000)[-1], 0)
        brief = {**demo("R03"), "audio": "music", "owner_sha256": digest(pcm)}
        result = render(brief, self.root, width=540, clip=True, owner_pcm=pcm)
        self.assertEqual(result["manifest"]["owner_sha256"], digest(pcm))
        self.assertTrue(result["quality"]["ok"])
        self.assertTrue(result["quality"]["checks"]["audio"])
        self.assertFalse((self.root / "music.wav").exists())
        video = self.root / "video.mp4"
        self.assertNotIn(digest(pcm).encode(), video.read_bytes())
        raw = subprocess.check_output(["ffmpeg", "-v", "error", "-i", str(video), "-vn", "-f", "s16le", "-"],
                                      timeout=20)
        samples = np.frombuffer(raw, dtype="<i2")[4800:28800]
        self.assertEqual(np.abs(np.fft.rfft(samples)).argmax()*2, 440)

    def test_ticket_and_limits(self):
        identifier = str(uuid.uuid4())
        with patch.object(runner, "STORE", self.root):
            self.assertEqual(runner.artifact(identifier), self.root / identifier)
            (self.root / identifier).symlink_to(self.root)
            for value in (None, "/tmp", "../"+identifier, identifier):
                with self.assertRaises(ValueError):
                    runner.artifact(value)
        for args in ({"limit": 50000001}, {"limit": 0}, {"width": 720}):
            with self.assertRaisesRegex(ValueError, "output_policy"):
                render(demo("R01"), self.root, **args)
