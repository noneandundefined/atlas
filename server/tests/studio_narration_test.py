"""Offline checks for narration, timing and the original template soundtrack."""
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import wave

import numpy as np

from studio.audio import RATE, SPF, measure, score, stamp, voices


LINES = (
    "Когда воздух в помещении остывает, водяной пар превращается в капельки воды.",
    "Если капель становится слишком много, они сливаются и стекают по стеклу.",
    "Как рождаются облака?",
    "Вода испаряется и поднимается вверх.",
    "Миллионы капель образуют облако.",
    "Теперь ты знаешь, как начинается дождь.",
)


def explainer(seconds=8, count=2):
    scenes = [dict(heading="Заголовок", line=line, visual="rain") for line in LINES[:count]]
    return dict(mechanic="explainer", facts=dict(scenes=scenes), frames=seconds * 30,
                hits=[i * seconds * 30 // count for i in range(count)])


class NarrationTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)

    def test_complete_lines_and_soundtrack(self):
        for seconds, count in ((8, 2), (30, 6)):
            plan = explainer(seconds, count)
            cues = voices(plan, self.root)
            self.assertEqual([row[2] for row in cues], list(LINES[:count]))
            self.assertEqual((self.root / "speech.txt").read_text().splitlines(), list(LINES[:count]))
            vtt = (self.root / "speech.vtt").read_text()
            srt = (self.root / "speech.srt").read_text()
            self.assertTrue(vtt.startswith("WEBVTT\n\n"))
            for i, (start, end, line, audio) in enumerate(cues):
                self.assertEqual(start, plan["hits"][i] * SPF)
                self.assertEqual(end-start, len(audio))
                self.assertLess(end, (plan["hits"]+[plan["frames"]])[i+1] * SPF)
                self.assertGreater(np.std(audio), .015)
                interval = f"{stamp(start)} --> {stamp(end)}"
                self.assertIn(f"{interval}\n{line}\n", vtt)
                self.assertIn(f"{interval.replace('.', ',')}\n{line}\n", srt)
                self.assertEqual(vtt.count(line), 1)
                self.assertEqual(srt.count(line), 1)
            path, gain, hits = score(plan, "speech", 1, self.root, cues, plan["frames"])
            self.assertEqual(hits, [row[0] for row in cues])
            with wave.open(str(path)) as stream:
                self.assertEqual(stream.getframerate(), RATE)
                self.assertEqual(stream.getnframes(), RATE*seconds)
            level, peak = measure(path)
            self.assertTrue(-22 <= level+gain <= -12)
            self.assertLessEqual(peak+gain, -1.9)

    def test_bad_timing_and_blank_lines(self):
        for hits in ([1, 120], [0, 0], [0, 240], [0], [0, 30, 60]):
            with self.assertRaisesRegex(ValueError, "speech_timing"):
                voices({**explainer(), "hits": hits}, self.root)
        for line in (" ", "a"*79, "a\nb", "[[b]]", "a --> b"):
            plan = explainer()
            plan["facts"]["scenes"][0]["line"] = line
            with self.assertRaisesRegex(ValueError, "speech_line"):
                voices(plan, self.root)
        self.assertFalse((self.root / "speech.srt").exists())

    def test_no_truncation_or_filler(self):
        source = (np.sin(np.arange(6*22050)*.1)*20000).astype("<i2").tobytes()
        with patch("studio.audio.russian_line", return_value=(source, 22050)) as synthesizer:
            with self.assertRaisesRegex(ValueError, "speech_too_long"):
                voices(explainer(), self.root)
        self.assertTrue(all(call.args[0] == LINES[0] for call in synthesizer.call_args_list))
        self.assertFalse((self.root / "speech.vtt").exists())

    def test_templates_still_work(self):
        plan = dict(mechanic="scales", frames=480, topic="ledger", reveal=330)
        self.assertEqual(len(voices(plan, self.root)), 3)


if __name__ == "__main__":
    unittest.main()
