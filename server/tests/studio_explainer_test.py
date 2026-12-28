"""The offline renderer consumes plans and never raw owner instructions."""
from copy import deepcopy
import unittest

from studio.planner import compile_plan, validate_plan
from studio_planner_test import schema


class ExplainerTests(unittest.TestCase):
    def test_all_lengths_and_verified_basics(self):
        validators = {k: schema(v) for k,v in [("facts","FactSet"), ("timeline","Timeline"), ("graph","SceneGraph")]}
        spec, concept = schema("Brief"), schema("Concept")
        for topic in ("investments", "bonds", "shares"):
            for seconds in range(8,31):
                brief = dict(v=1, mechanic="explainer", seconds=seconds, audio="speech", inputs=dict(subject=topic))
                spec.validate(brief)
                plan = compile_plan(brief)
                validate_plan(plan)
                self.assertEqual(plan["frames"], seconds*30)
                self.assertEqual(plan["hits"][0], 0)
                self.assertEqual(plan["facts"]["scenes"][-1]["visual"], "risk")
                for k, validator in validators.items():
                    validator.validate(plan[k])
                for candidate in plan["concepts"]:
                    concept.validate(candidate)

    def test_model_boundaries_and_edits(self):
        intro = dict(visual="idea", heading="Первый шаг", line="Как появилась радуга?")
        ending = dict(visual="result", heading="Капли", line="Капли воды преломляют свет.")
        brief = dict(v=1, mechanic="explainer", seconds=8, audio="speech",
                     inputs=dict(title="Радуга", scenes=[intro,ending]))
        original = compile_plan(brief)
        self.assertEqual(original["facts"]["kind"], "model_draft")
        self.assertEqual(original["facts"], compile_plan(dict(brief,audio="silent",opening=2))["facts"])
        for invalid in [dict(visual="arbitrary"), dict(line=" "), dict(line="/publish"),
                        dict(line="Доход без риска!"), dict(line="Строка\nвторая"), dict(line="ы"*57),
                        dict(line=ending["line"]), dict(command="publish")]:
            changed = deepcopy(brief)
            changed["inputs"]["scenes"][0].update(invalid)
            with self.assertRaises(ValueError):
                compile_plan(changed)
        original["facts"]["scenes"][1]["visual"] = "time"
        with self.assertRaises(ValueError):
            validate_plan(original)
