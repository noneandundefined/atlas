"""Synthetic Studio tracks through the same sandbox used by the C worker."""
import base64
import io
import json
import os
import subprocess
import unittest

import numpy as np
import soundfile as sf


def track(fmt="WAV", rate=16000, frames=1600, channels=1):
    output = io.BytesIO()
    data = np.full((frames, channels), .25, dtype=np.float32)
    sf.write(output, data, rate, format=fmt)
    return dict(kind="document", caption="/studio audio", data=base64.b64encode(output.getvalue()).decode())


def parse(*parts):
    request = json.dumps({"prepare": "studio_audio", "files": parts})
    result = subprocess.run(["python3", "-I", "-B", "scripts/materials.py"], input=request,
                            env={**os.environ, "OPENBLAS_NUM_THREADS": "1"}, capture_output=True,
                            timeout=20, text=True, check=True)
    return json.loads(result.stdout)


class StudioTrackTest(unittest.TestCase):
    def test_formats_and_bound(self):
        for fmt in ("WAV", "FLAC", "OGG"):
            result = parse(track(fmt, 48000, 48000, channels=2))
            self.assertEqual(set(result), {"studio_pcm"})
            samples = np.frombuffer(base64.b64decode(result["studio_pcm"], validate=True), dtype="<i2")
            self.assertEqual(len(samples), 16000)
            self.assertAlmostEqual(float(np.median(samples)), 8192, delta=400)
        full = parse(track(frames=480000))
        self.assertEqual(len(base64.b64decode(full["studio_pcm"], validate=True)), 960000)

    def test_rejections(self):
        single = track()
        for parts in ([track(frames=480001)], [track(channels=3)], [single, single],
                      [{**single, "kind": "voice"}], [{**single, "caption": "/transcribe"}],
                      [{**single, "data": "AA=="}]):
            self.assertEqual(set(parse(*parts)), {"text"})


if __name__ == "__main__":
    unittest.main()
