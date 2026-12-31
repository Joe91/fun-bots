"""python -m unittest discover -s tests (from tools/debug-server)"""

from __future__ import annotations

import copy
import math
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from funbots_debug.census import level, navzones, shared  # noqa: E402
from test_census import _rooms_area  # noqa: E402

FLOOR = [0.0, 1.0, 0, -1]


def _measure(strip: dict) -> dict:
    """The strip as the mod measures it on flat ground."""
    rows = []
    for runs in strip["runs"]:
        line = [False] * strip["columns"]
        for start, count in zip(runs[::2], runs[1::2]):
            line[start:start + count] = [list(FLOOR)] * count
        rows.append(line)
    return {"areas": [{**{key: strip[key] for key in ("name", "kind", "x0", "z0", "columns", "rows")}, "step": 0.5,
                       "layers": 12, "center": strip["pos"], "cells": rows}]}


class LevelTest(unittest.TestCase):
    MODES = {
        "X_A": [{"center": [0, 0, 0], "radius": 10, "x0": -10, "z0": -10, "columns": 41, "rows": 41}],
        "X_B": [{"center": [0, 0, 0], "radius": 90, "x0": -10.2, "z0": -10.2, "columns": 220, "rows": 90,
                 "discs": [[0, 0, 5], [40.3, 0, 8], [90, 0, 7]]}],
        "X_C": [{"center": [0, 0, 0], "radius": 90, "x0": -30, "z0": -30, "columns": 121, "rows": 121,
                 "polygon": [[-30, -30], [30, -30], [30, 30], [0, 0], [-30, 30]]}],
    }

    def test_covered_cells_are_the_ones_of_the_areas(self):
        ground = level.raster(self.MODES)
        for row in range(-70, 71):
            for column in range(-70, 210):
                x, z = column * 0.5, row * 0.5
                bits = ground.bits(row, column)
                self.assertEqual(bits & 1, int(math.hypot(x, z) <= 10))
                self.assertEqual(bits >> 1 & 1, int(any(math.hypot(x - a, z - b) <= r for a, b, r in
                                                        self.MODES["X_B"][0]["discs"])))
                if bits >> 2 & 1:
                    self.assertTrue(navzones.in_polygon(self.MODES["X_C"][0]["polygon"], x, z))
                    self.assertLessEqual(max(abs(x), abs(z)), 28.01)
        self.assertEqual(ground.bits(-20, 0), 1 | 4)
        self.assertEqual(ground.bits(-54, 54) >> 2, 1)

    def test_strips_measure_each_cell_once(self):
        ground = level.raster(self.MODES)
        for count in (1, 3, 5):
            strips = level.strips(ground, 0.0, 0.0, count)
            self.assertLessEqual(len(strips), count)
            area = level.join([_measure(strip) for strip in reversed(strips)])
            d_row, d_column = round(area["z0"] / 0.5), round(area["x0"] / 0.5)
            measured = {(row + d_row, column + d_column) for row, line in enumerate(area["cells"])
                        for column, cell in enumerate(line) if cell}
            covered = {(index + ground.row0, column + ground.column0) for index, line in enumerate(ground.rows)
                       for column, bits in enumerate(line) if bits}
            self.assertEqual(measured, covered)
            self.assertEqual(sum(strip["count"] for strip in strips), len(covered))

    def test_ground_only_one_mode_has(self):
        both = _rooms_area(True)
        deck = copy.deepcopy(both)
        for line in deck["cells"]:
            for column in range(25, 41):
                line[column] = [6.0, 1.0, 0, -1, 0.0, 1.0, 0, -1]
        ground = level.Ground(copy.deepcopy(both), {"X_A": [both], "X_B": [deck]})
        self.assertEqual(ground.patched, {"X_B": 16 * 20})
        high = [key for key in ground.surfaces if ground.surfaces[key][0] == 6.0]
        self.assertEqual({ground.groups[key] for key in high}, {2})
        self.assertEqual({ground.groups[key] for key in ground.surfaces if ground.surfaces[key][0] == 0.0}, {3})
        self.assertEqual(len(ground.links[5, 30, 1]), 4)
        self.assertEqual(sorted(ground.links[5, 24, 0]), sorted(navzones._Merged([both]).links[5, 24, 0]))

    def test_what_stands_in_one_mode_only_is_not_its_ground(self):
        """Sandbags around an MCOM: the census of the level (another mode) has open floor there (MP_018 Rush)."""
        def area(wall):
            cells = [[list(FLOOR) for _ in range(41)] for _ in range(41)]
            for column in range(10, 21) if wall else ():
                cells[20][column] = [0.0, 1.0, 4 | 8, -1]    # no way on to the next row
            return {"name": "a", "kind": "level", "x0": 0.0, "z0": 0.0, "step": 0.5, "columns": 41, "rows": 41,
                    "layers": 12, "center": [10, 0, 10], "radius": 40, "cells": cells}
        ground = level.Ground(area(False), {"X_A": [area(False)], "X_B": [area(True)]})
        self.assertEqual(ground.obstacles, {"X_B": 22})
        self.assertEqual({ground.groups[20, 15, 0], ground.groups[21, 15, 0]}, {1})
        self.assertEqual({ground.groups[20, 9, 0], ground.groups[19, 15, 0], ground.groups[22, 15, 0]}, {3})
        # The level has it as well: a wall of all modes, the mesh knows it.
        self.assertEqual(level.Ground(area(True), {"X_A": [area(True)], "X_B": [area(True)]}).obstacles, {})

    def test_gap_in_a_wall_only_the_level_has_is_closed(self):
        """A ray that missed a concrete barrier (XP5_004): closed unless a mode has the way through, a door, as well."""
        def area(gap, x0=0.0):
            cells = [[list(FLOOR) for _ in range(41)] for _ in range(41)]
            for column in range(5, 31):
                if column not in gap:
                    cells[20][column] = [0.0, 1.0, 4 | 8, -1]
            return {"name": "a", "kind": "level", "x0": x0, "z0": 0.0, "step": 0.5, "columns": 41, "rows": 41,
                    "layers": 12, "center": [10, 0, 10], "radius": 40, "cells": cells}
        whole, door, wide = area([], 0.2), area([15], 0.2), area([15, 16, 17])
        ground = level.Ground(area([15]), {"X_A": [whole], "X_B": [whole]})
        self.assertEqual(ground.closed, [((20, 15, 0), (21, 15, 0))])
        made = shared.Shared.__new__(shared.Shared)
        made.grid = ground
        made.walls = made._closed_gaps()
        self.assertTrue(made._through_wall([7.5, 0.0, 9.0], [7.4, 0.0, 12.0]))
        self.assertFalse(made._through_wall([7.5, 0.0, 9.0], [7.5, 0.0, 10.0]))     # up to the wall
        self.assertFalse(made._through_wall([8.5, 0.0, 9.0], [8.5, 0.0, 12.0]))     # beside it (its own ray is the wall)
        self.assertFalse(made._through_wall([7.5, 5.0, 9.0], [7.5, 5.0, 12.0]))     # on the floor above
        ground = level.Ground(area([15]), {"X_A": [whole], "X_B": [door]})
        self.assertEqual((ground.gaps, ground.closed), (1, []))
        self.assertEqual(level.Ground(wide, {"X_A": [whole]}).gaps, 0)


if __name__ == "__main__":
    unittest.main()
