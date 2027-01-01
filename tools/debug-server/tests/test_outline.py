"""Wide areas that are only known by their outline (census outline), measured with the level."""
import json
import tempfile
import unittest
from pathlib import Path

from funbots_debug.census import level, navzones


class Outlines(unittest.TestCase):
    def test_saved_by_layout(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            self.assertEqual({}, level.load_outlines(Path(folder), "MP_013"))
            level.outline_file(Path(folder), "MP_013").write_text(json.dumps({"MP_013_RushLarge0": {"name": "arena"}}))
            self.assertEqual("arena", level.load_outlines(Path(folder), "MP_013")["MP_013_RushLarge0"]["name"])

    def test_covers_and_is_wide_without_cells(self) -> None:
        area = {"name": "arena", "kind": "spawn", "center": [10, 0, 0], "radius": 20, "x0": 0.0, "z0": -10.0, "columns": 41,
                "rows": 41, "step": 0.5, "discs": [[10.0, 0.0, 10.0]], "cells": [[]]}
        bits = level.raster({"a": [area], "b": []})
        self.assertEqual(1, bits.bits(0, 20))
        self.assertEqual(0, bits.bits(0, 45))
        self.assertTrue(navzones.is_arena([area]))
        ground = {"step": 0.5, "x0": 0.0, "z0": 0.0, "columns": 1, "rows": 1, "cells": [[False]]}
        self.assertEqual([], level.patches([area], ground), "nothing measured, nothing to patch")


if __name__ == "__main__":
    unittest.main()
