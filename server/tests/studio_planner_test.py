"""Studio's pure compiler, bounded chooser, and versioned public contracts."""

from bisect import bisect_right
from copy import deepcopy
import json
import unittest

import jsonschema

from studio.catalog_facts import ROOT
from studio.planner import compile_plan, concepts, demo, validate_plan


def schema(name):
    value = json.loads((ROOT / "src/modules/studio/schemas" / (name + ".json")).read_text())
    jsonschema.Draft202012Validator.check_schema(value)
    return jsonschema.Draft202012Validator(value)


class CompilerTest(unittest.TestCase):
    def test_schemas(self):
        validators = {path.stem: schema(path.stem) for path in (ROOT / "src/modules/studio/schemas").glob("*.json")}
        self.assertEqual(len(validators), 9)
        for key in json.loads((ROOT / "examples/studio/briefs.json").read_text()):
            brief = demo(key)
            validators["Brief"].validate(brief)
            plan = compile_plan(brief)
            for field, name in (("timeline", "Timeline"), ("graph", "SceneGraph"), ("facts", "FactSet")):
                validators[name].validate(plan[field])
            for concept in plan["concepts"]:
                validators["Concept"].validate(concept)
                validators["Choice"].validate(concept["id"])
                validators["Choice"].validate({"v": 1, "pick": concept["id"]})
            self.assertEqual(plan, compile_plan(brief))
            self.assertEqual(plan["facts"], compile_plan({**brief, "seed": 1})["facts"])
        for name in ("RenderManifest", "QualityReport", "PublicationPackage"):
            self.assertFalse(validators[name].is_valid({"v": 1}))

    def test_integer_clock(self):
        plan = compile_plan(demo("R01"))
        hits = plan["hits"]
        self.assertEqual(len(hits), 20)
        states = plan["facts"]["counts"]
        for n in range(21):
            self.assertEqual(states[n], 2 ** n)
        self.assertEqual(states[bisect_right(hits, 360)], 524288)
        self.assertEqual(states[bisect_right(hits, 361)], 1048576)
        self.assertEqual(plan["facts"]["advantage_minor"], 4857600)
        self.assertEqual(plan["reveal"], 361)
        events = {event["id"]: event for event in plan["timeline"]["events"]}
        self.assertEqual(events["impact20"]["sample"], 577600)
        self.assertEqual(events["move20"]["start"], 348)
        self.assertEqual(events["answer"]["start"], events["settle20"]["frame"])

    def test_amounts(self):
        for name in ("R02", "R03", "R04"):
            facts = compile_plan(demo(name))["facts"]
            self.assertEqual(facts["balances"][-2:], [10000, -20000])
            self.assertEqual(facts["positive_minor"], 70000)
            self.assertEqual(facts["negative_minor"], -90000)
        for seed in range(1, 13):
            data = dict(wins=seed, losses=2, gain_minor=10000, loss_minor=25000,
                        order=["win"] * (seed - 1) + ["loss", "loss", "win"])
            plan = compile_plan({"mechanic": "scales", "inputs": data})
            value = (seed - 5) * 10000
            self.assertEqual(plan["facts"]["net_minor"], value)
            self.assertEqual(plan["facts"]["entries"][-1], 10000)
            self.assertEqual(sum(plan["facts"]["entries"]), value)
            self.assertEqual(plan["graph"]["objects"][0]["arms"], [1, 1])
        self.assertEqual(compile_plan(demo("break_even"))["facts"]["net_minor"], 0)
        self.assertEqual(compile_plan(demo("savings"))["facts"]["net_minor"], 18000)
        self.assertNotEqual(compile_plan(demo("R02"))["caption"],
                            compile_plan({**demo("R02"), "topic": "savings"})["caption"])

    def test_evidence(self):
        self.assertTrue(compile_plan(demo("R05"))["facts"]["matched"])
        self.assertFalse(compile_plan(demo("audit_miss"))["facts"]["matched"])
        self.assertEqual(compile_plan(demo("R06"))["facts"]["duplicate"], [2, 5])
        chart = compile_plan(demo("chart"))
        self.assertEqual(chart["hits"][chart["facts"]["cut"]], chart["reveal"])
        pipe = compile_plan(demo("pipe"))
        self.assertEqual(pipe["facts"]["total_minor"], pipe["facts"]["fee_minor"] + pipe["facts"]["net_minor"])
        self.assertIn("witness", [obj["id"] for obj in pipe["graph"]["objects"]])

    def test_source_bounds(self):
        source = {"source_version": 2, "source": "421", "observed_at": "2026-01-03T00:00:00Z",
                  "checked_at": "2026-01-04T00:00:00+00:00"}
        request = {**demo("R03"), **source}
        plan = compile_plan(request)
        for key in source:
            self.assertEqual(source[key], plan["facts"][key])
        for stamp in ("2026-01-02T00:00:00Z", "2026-01-04T00:00:00", "2026-01-04T00:00:00+01:00"):
            with self.assertRaises(ValueError):
                compile_plan({**request, "checked_at": stamp})

    def test_bad_facts(self):
        bad = [{"mechanic": "../file"}, {"mechanic": "hands", "scope": "https://example.com"},
               {**demo("R02"), "seconds": 1}, {**demo("R02"), "seed": True}, {**demo("R01"), "inputs": {}},
               {**demo("R01"), "url": "https://example.org"},
               {"mechanic": "pipe", "inputs": {"total_minor": 1, "fee_minor": 5}},
               {"mechanic": "chart", "inputs": {"prices": [60, 90, 50], "cut": 3}}]
        for field, value in (("wins", 0), ("loss_minor", True), ("gain_minor", -100),
                             ("order", ["loss"]), ("net_minor", 10), ("wins", 99), ("gain_minor", 3.14)):
            raw = demo("R02")
            raw["inputs"][field] = value
            bad.append(raw)
        for key, value in (("id", "P9"), ("id", "owner name"), ("amount_minor", 10)):
            raw = demo("R06")
            raw["inputs"]["rows"][4][key] = value
            bad.append(raw)
        unmodified = demo("R05")
        unmodified["inputs"]["original"] = unmodified["inputs"]["rows"]
        bad.append(unmodified)
        for invalid in bad:
            with self.assertRaises(ValueError):
                compile_plan(invalid)

    def test_damage(self):
        plan = compile_plan(demo("R02"))
        for key, value in (("after", "unknown"), ("end", 600), ("fact", "forged"), ("start", -1)):
            changed = deepcopy(plan)
            changed["timeline"]["events"][0][key] = value
            with self.assertRaises(ValueError):
                validate_plan(changed)
        plan["facts"]["net_minor"] = 100
        with self.assertRaises(ValueError):
            validate_plan(plan)

    def test_variants(self):
        brief = {**demo("R02"), "auto": True}
        variants = concepts(brief)
        self.assertEqual(len(variants), 5)
        first = compile_plan(brief)
        self.assertNotEqual(first["mechanic"], compile_plan({**brief, "history": [first["fingerprint"]]})["mechanic"])
        self.assertEqual(len({v["mechanic"] for v in variants}), 5)
        # A camera crop alone is still the previously published composition.
        original = compile_plan({**demo("R01"), "auto": True})
        recolored = {**demo("R01"), "auto": True, "published": [original["fingerprint"]], "seed": 954}
        recolored["inputs"]["target_minor"] = 90000000
        with self.assertRaisesRegex(ValueError, "повторы"):
            compile_plan(recolored)

    def test_model_choice(self):
        brief = {**demo("R02"), "auto": True}
        baseline = compile_plan(brief)
        first = compile_plan(brief, model=lambda _: "A", budget=1)
        third = compile_plan(brief, model=lambda _: "C", budget=1)
        self.assertEqual(first["mechanic"], baseline["mechanic"])
        self.assertNotEqual(first["mechanic"], third["mechanic"])
        self.assertNotEqual(first["graph"], third["graph"])
        for reply in ("{", "F", "A; /post", "I" * 800, None, '{"v":1,"pick":"A","pick":"B"}',
                      '{"v":1,"pick":"A","hook":"Заработай миллион!"}', '{"v":1,"pick":"A","sum":1}',
                      '{"v":1,"pick":"B","source":"/file"}', '{"v":1,"pick":"A","hook":"<html>"}'):
            recovered = compile_plan(brief, model=lambda _: reply, budget=3)
            self.assertEqual(recovered["choice"]["mode"], "fallback")
            self.assertEqual(recovered["choice"]["calls"], 2)
            self.assertEqual(recovered["graph"], baseline["graph"])
        corrected = iter(["Z", "C"])
        fix = compile_plan(brief, model=lambda _: next(corrected), budget=2)
        self.assertEqual(fix["choice"]["mode"], "corrected")
        self.assertEqual(fix["graph"], third["graph"])

        def edit(_):
            return '{"v":1,"pick":"A","edit":{"opening":2}}'

        self.assertEqual(compile_plan(brief, model=edit, budget=1)["opening"], 2)
        locked = compile_plan({**brief, "locked": ["opening"]}, model=edit, budget=1)
        self.assertEqual(locked["opening"], 0)

    def test_scope_and_budget(self):
        cache = {}
        brief = {**demo("R02"), "auto": True, "scope": "a"}
        replies = iter(["A", "B"])
        one = compile_plan(brief, model=lambda _: next(replies), cache=cache, budget=1)
        two = compile_plan(brief, model=lambda _: next(replies), cache=cache, budget=1)
        three = compile_plan({**brief, "scope": "b"}, model=lambda _: next(replies), cache=cache, budget=1)
        self.assertEqual(one["graph"], two["graph"])
        self.assertTrue(two["choice"]["cached"])
        self.assertNotEqual(one["graph"], three["graph"])
        self.assertEqual(compile_plan(brief, model=lambda _: self.fail(), budget=0)["choice"]["calls"], 0)

        def unavailable(_):
            raise TimeoutError("private diagnostic")

        decision = compile_plan(brief, model=unavailable, budget=3)["choice"]
        self.assertEqual(decision["calls"], 1)
        self.assertTrue(decision["reserved"])
        self.assertNotIn("private", str(decision))


if __name__ == "__main__":
    unittest.main()
