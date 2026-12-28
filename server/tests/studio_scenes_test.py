"""Physical invariants, evidence timing and camera checks for the CPU engine."""
from math import dist
import unittest

from studio.art.ledger import ARM, AXLE, bake_beam, pivots
from studio.art.mint import coin_state, towers
from studio.art.space import volumes
from studio.blender.export import frame_geometry
from studio.planner import compile_plan, demo
from studio.scenes import draw
from studio.scenes_cli import unique


class SceneTest(unittest.TestCase):
    def test_exact_commit_and_grouping(self):
        plan = compile_plan(demo("R01"))
        for n, frame in enumerate([0]+plan["hits"]):
            step, count = coin_state(plan, frame)
            self.assertEqual((step, count), (n, 2**n))
            if frame:
                self.assertEqual(coin_state(plan, frame-1), (n-1, 2**(n-1)))
            cells = towers(count)
            self.assertLessEqual(len(cells), 61)
            self.assertEqual(sum(mass for _, _, mass in cells), count)
            for i, cell in enumerate(cells):
                for other in cells[:i]:
                    self.assertGreaterEqual(dist(cell[:2], other[:2]), 1-1e-10)
        # A modified target affects the amount in the footer only after the gate opens.
        other = demo("R01")
        other["inputs"]["target_minor"] -= 50000
        alternative = compile_plan(other)

        def footer(p, i):
            return draw(p, i, 270).crop((0, 378, 270, 408)).tobytes()

        self.assertEqual(footer(plan, 360), footer(alternative, 360))
        self.assertNotEqual(footer(plan, 361), footer(alternative, 361))
        answer = next(event for event in plan["timeline"]["events"] if event["op"] == "reveal")
        self.assertEqual(answer["end"], 443)
        self.assertNotEqual(footer(plan, 442), footer(alternative, 442))
        self.assertEqual(footer(plan, 443), footer(alternative, 443))
        self.assertEqual(draw(plan, 0, 270).tobytes(), draw(plan, 479, 270).tobytes())

        for seconds in (8, 11, 25, 30):
            shortened = compile_plan({**demo("R01"), "seconds": seconds})
            gate = next(e for e in shortened["timeline"]["events"] if e["op"] == "reveal")
            before = footer(shortened, gate["start"]-1)
            self.assertNotEqual(before, footer(shortened, gate["end"]-1))
            self.assertEqual(before, footer(shortened, gate["end"]))
            self.assertEqual(draw(shortened, 0, 270).tobytes(),
                             draw(shortened, shortened["frames"]-1, 270).tobytes())

    def test_moment_and_settling(self):
        plan = compile_plan(demo("R02"))
        entries = tuple(plan["facts"]["entries"])
        hits = tuple(plan["hits"])
        angle = bake_beam(entries, hits, plan["frames"])
        for theta in angle:
            left, right = pivots(theta)
            self.assertAlmostEqual(dist(left, (270, AXLE)), ARM)
            self.assertAlmostEqual(dist(right, (270, AXLE)), ARM)
            self.assertAlmostEqual(left[1]+right[1], 2*AXLE)
        self.assertEqual(angle[:hits[0]], (0.,)*hits[0])
        self.assertLess(angle[hits[0]], 0)
        self.assertLess(angle[hits[-1]-1], 0)
        self.assertGreater(angle[hits[-1]], angle[hits[-1]-1])
        self.assertGreater(angle[-1], 0)
        self.assertLess(max(angle[-30:])-min(angle[-30:]), 1e-6)
        self.assertEqual(tuple(-a for a in angle),
                         bake_beam(tuple(-e for e in entries), hits, plan["frames"]))
        even = compile_plan(demo("break_even"))
        final = bake_beam(tuple(even["facts"]["entries"]), tuple(even["hits"]), even["frames"])[-1]
        self.assertAlmostEqual(final, 0, places=6)

    def test_causal_mask(self):
        first = compile_plan(demo("chart"))
        brief = demo("chart")
        data = brief["inputs"]
        data["prices"][data["cut"]:] = [5000] * (len(data["prices"])-data["cut"])
        second = compile_plan(brief)
        for frame in (0, 60, first["reveal"]-1):
            self.assertEqual(draw(first, frame, 270).tobytes(), draw(second, frame, 270).tobytes())
        frame = first["reveal"]+20
        self.assertNotEqual(draw(first, frame, 270).tobytes(), draw(second, frame, 270).tobytes())

    def test_rounding_conserves_input(self):
        for fee in (1, 503, 982):
            facts = {"total_minor": 983, "fee_minor": fee}
            for n in range(11):
                net, spent = volumes(facts, n, 10)
                self.assertEqual(net+spent, n*983//10)
                self.assertTrue(net >= 0 and spent >= 0)
            self.assertEqual(volumes(facts, 10, 10), (983-fee, fee))

    def test_numeric_blender_pass(self):
        plan = compile_plan(demo("R01"))
        for frame in [0, *plan["hits"], 360, 361, 479]:
            output = frame_geometry(plan, frame)
            self.assertEqual(output["logical_count"], coin_state(plan, frame)[1])
            self.assertTrue(1 <= len(output["stacks"]) <= 61)
            for i, stack in enumerate(output["stacks"]):
                self.assertGreater(stack[2], 0)
                self.assertTrue(all(dist(stack[:2], other[:2]) > .99 for other in output["stacks"][:i]))
        witness = compile_plan(demo("R06"))
        self.assertEqual(frame_geometry(witness, 100)["reaction"], 0)
        self.assertEqual(frame_geometry(witness, witness["reveal"]+11)["reaction"], 1)
        with self.assertRaises(ValueError):
            unique([("seed", 3), ("seed", 4)])

    def test_deterministic_motion_and_edit_window(self):
        for name in ("R01", "R02", "R03", "R04", "R05", "R06", "chart", "towers", "pipe"):
            with self.subTest(name=name):
                plan = compile_plan(demo(name))
                initial = draw(plan, 0, 180, text=False)
                self.assertEqual(initial.size, (180, 320))
                self.assertEqual(initial.mode, "RGB")
                self.assertNotEqual(initial.tobytes(), draw(plan, 56, 180, text=False).tobytes())
                self.assertEqual(initial.tobytes(), draw(plan, 0, 180, text=False).tobytes())
                for opening in (1, 2):
                    other = compile_plan({**demo(name), "opening": opening})
                    self.assertNotEqual(draw(plan, 0, 180).tobytes(), draw(other, 0, 180).tobytes())
                    self.assertEqual(draw(other, 21, 180).tobytes(), draw(other, 21, 180, text=False).tobytes())
                    self.assertEqual(plan["facts"], other["facts"])
                    self.assertEqual(plan["timeline"], other["timeline"])
                    for frame in (60, 61, plan["frames"]//2, plan["reveal"]-1,
                                  plan["reveal"], plan["reveal"]+1, plan["frames"]-1):
                        self.assertEqual(draw(plan, frame, 180).tobytes(), draw(other, frame, 180).tobytes())
                for frame in (plan["reveal"], plan["frames"]-1):
                    draw(plan, frame, 270)
                for index in (-1, plan["frames"]):
                    with self.assertRaises(ValueError):
                        draw(plan, index, 540)


if __name__ == "__main__":
    unittest.main()
