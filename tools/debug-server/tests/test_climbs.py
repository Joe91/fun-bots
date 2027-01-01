"""The climbs of the census (census/climbs.py): found over a wall with a crate, tried, put into a mesh."""
import json
import math
import tempfile
import unittest
from pathlib import Path

from funbots_debug.census import climbs


class World:
    """Boxes on flat ground: (x0, x1, z0, z1, top). Answers rays as the game does: one that starts inside goes out freely."""

    def __init__(self, boxes: list[tuple]) -> None:
        self.boxes = boxes

    def top(self, x: float, z: float, below: float) -> float:
        return max([0.0] + [top for x0, x1, z0, z1, top in self.boxes if x0 <= x <= x1 and z0 <= z <= z1 and top <= below])

    def cast(self, rays: list) -> list:
        result = []
        for x1, y1, z1, x2, y2, z2 in rays:
            if abs(x1 - x2) + abs(z1 - z2) < 1e-6:
                top = self.top(x1, z1, y1)
                result.append(y1 - top if y2 <= top else None)
                continue
            inside = lambda t: any(x0 <= x1 + (x2 - x1) * t <= x3 and z0 <= z1 + (z2 - z1) * t <= z3 and y1 < top
                                   for x0, x3, z0, z3, top in self.boxes)
            hit = next((t / 20 for t in range(1, 21) if inside(t / 20) and not inside(0)), None)
            result.append(hit and hit * math.dist((x1, z1), (x2, z2)))
        return result


WALL = (4.9, 5.3, -50.0, 50.0, 2.6)
CRATE = (3.5, 4.9, -0.6, 0.9, 1.3)


def mesh() -> dict:
    """Two points with the wall between them, 60 m apart on the mesh."""
    return {"points": [[2.0, 0.0, 0.0], [8.0, 0.0, 0.0], [5.0, 0.0, 60.0]], "edges": [[0, 2, 60.0, []], [1, 2, 60.0, []]],
            "widths": "0000"}


class Climbs(unittest.TestCase):
    def test_finds_the_crate(self) -> None:
        found = climbs.find(mesh(), World([WALL, CRATE]), log=lambda _: None)
        self.assertEqual(1, len(found), "the way back is too high")
        self.assertEqual([2.0, 0.0, 0.0], found[0]["from"])
        self.assertAlmostEqual(2.6, max(corner[1] for corner in found[0]["corners"]), places=2)
        self.assertEqual(2, len(found[0]["jumps"]))
        self.assertFalse(climbs.both_ways(found[0]))

    def test_no_way_over_a_bare_wall(self) -> None:
        self.assertEqual([], climbs.find(mesh(), World([WALL]), log=lambda _: None))

    def test_low_wall_once_for_both_ways(self) -> None:
        found = climbs.find(mesh(), World([(4.9, 5.3, -50.0, 50.0, 1.0)]), log=lambda _: None)
        self.assertEqual(1, len(found))
        self.assertTrue(climbs.both_ways(found[0]))

    def test_short_way_round_or_climb_there(self) -> None:
        near = mesh()
        near["edges"] = [[0, 2, 5.0, []], [1, 2, 5.0, []]]
        self.assertEqual([], climbs.pairs(near))
        near["edges"].append([0, 1, 7.0, [[5.0, 2.6, 0.0]], 1, [0]])
        near["edges"][0][2] = near["edges"][1][2] = 60.0
        self.assertEqual(2, len(climbs.pairs(near)), "a climb that is there is no way round")

    def test_learn_and_apply(self) -> None:
        entry = {"from": [2.0, 0.0, 0.0], "to": [8.0, 0.0, 0.0], "corners": [[4.0, 1.3, 0.0], [5.0, 2.0, 0.0], [6.0, 0.0, 0.0]],
                 "jumps": [0], "drop": 1.0, "saved": 50}
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder) / "walk.json"
            file.write_text(json.dumps({"walks": [[1, 0, 3.0, 7]] * 5, "failed": [[0, 1, "stuck", 7]] * 5 + [[1, 0, "crowded", 7]] * 9}))
            kept = climbs.learn(mesh(), [entry], [file])
        self.assertEqual([8.0, 0.0, 0.0], kept[0]["from"], "only the way back works")
        self.assertEqual([2], kept[0]["jumps"])
        self.assertFalse(kept[0]["both"])
        network = mesh()
        self.assertEqual(1, climbs.apply(network, kept))
        self.assertEqual([1, 0], network["edges"][-1][:2])
        self.assertEqual(1, network["edges"][-1][6])
        self.assertEqual(sum(2 * len(edge[3]) + 2 for edge in network["edges"]), len(network["widths"]))
        self.assertEqual(0, climbs.apply(network, kept), "once is enough")


if __name__ == "__main__":
    unittest.main()
