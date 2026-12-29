"""python -m unittest discover -s tests (from tools/debug-server)"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from funbots_debug.census import lint  # noqa: E402
from funbots_debug.paths.mapfile import MapData, Node, PathData  # noqa: E402


def _networks():
    """Three pieces of mesh in a row along x (points every 2 m, one line each): capture points a and b, a base."""
    points, edges, zones = [], [], []
    for name, kind, x0 in (("a", "capturepoint", 0), ("b", "capturepoint", 100), ("spawn us 1", "base", 200)):
        first = len(points)
        for i in range(6):
            points.append([x0 + 2.0 * i, 0.0, 0.0, 2.0, 0, 1])
            if i > 0:
                edges.append([len(points) - 2, len(points) - 1, 2.0, []])
        zones.append({"name": name, "kind": kind, "inside": list(range(first, len(points)))})
    return {"points": points, "edges": edges, "attach": [], "zones": zones}


def _path(index, x0, x1):
    nodes = [Node(index, point, (float(x), 0.0, 0.0), 3) for point, x in enumerate(range(x0, x1 + 1, 2), start=1)]
    return PathData(index, nodes)


class LintTest(unittest.TestCase):
    def test_unreachable_and_cut_off(self):
        networks = _networks()
        data = MapData({1: _path(1, 10, 100)})
        # Path 1 from the end of a (point 5, x 10) to the start of b (point 6, x 100).
        networks["attach"] = [[1, 1, 5, 0.0], [1, 46, 6, 0.0]]
        kinds = sorted((f.kind, f.severity) for f in lint.lint_map("X", networks, data))
        self.assertEqual(kinds, [("spawn-cut-off", "warning")])

        networks["attach"] = [[1, 1, 5, 0.0]]
        findings = lint.lint_map("X", networks, data)
        self.assertIn(("unreachable", "error"), [(f.kind, f.severity) for f in findings])
        self.assertIn(("dead-end", "warning"), [(f.kind, f.severity) for f in findings])

    def test_mcom_in_a_closed_room(self):
        networks = _networks()
        # Path 1 joins both, the MCOM b stands 3 m (then 8 m) behind the end of its mesh at x 110.
        networks["attach"] = [[1, 1, 5, 0.0], [1, 46, 6, 0.0]]
        data = MapData({1: _path(1, 10, 100)})
        zone = networks["zones"][1]
        found = []
        for x, height in ((113.0, 0.0), (118.0, 0.0), (113.0, 4.0)):
            zone.update(kind="mcom", center=[x, height, 0.0])
            found.append([f.message for f in lint.lint_map("X", networks, data) if f.kind == "mcom-far"])
        self.assertEqual(found, [[], ["b at (118, 0, 0): the ways end 8 m before it"],
                                 ["b at (113, 4, 0): the ways end on another floor"]])
        # Its last connection leads away from it only: 5 m away without, 3 m with it.
        zone["center"] = [115.0, 0.0, 0.0]
        networks["edges"][-6] = [*networks["edges"][-6][:4], 0, [], -1]
        self.assertEqual([networks["edges"][-6][:2]], [[10, 11]])
        self.assertIn("mcom-far", [f.kind for f in lint.lint_map("X", networks, data)])

    def test_far_junction(self):
        networks = _networks()
        # Point 5 of the mesh is at x 10, point 6 at x 100; path 1 has 46 waypoints.
        networks["attach"] = [[1, 1, 5, 0.0], [1, 40, 5, 0.0], [1, 46, 6, 0.0]]
        networks["vehicle"] = {"points": networks["points"], "attach": [[1, 47, 6, 0.0], [2, 1, 5, 0.0]]}
        found = [f.message for f in lint.lint_map("X", networks, MapData({1: _path(1, 10, 100)})) if f.kind == "far-junction"]
        self.assertEqual(found, ["waypoint 1:40 isn't at its point of the mesh",
                                 "waypoint 1:47 isn't at its point of the mesh of the vehicles",
                                 "waypoint 2:1 isn't at its point of the mesh of the vehicles"])

    def test_vehicle_paths_only_land_roads(self):
        networks = _networks()
        road = _path(1, 10, 100)
        road.first.data["Vehicles"] = ["land"]
        networks["attach"] = [[1, 1, 5, 0.0], [1, 46, 6, 0.0]]
        self.assertNotIn("unreachable", [f.kind for f in lint.lint_map("X", networks, MapData({1: road}))])
        road.first.data["Vehicles"] = ["water"]
        self.assertIn("unreachable", [f.kind for f in lint.lint_map("X", networks, MapData({1: road}))])

    def test_split_junctions(self):
        networks = _networks()
        # Two junctions on one path, 4 m apart straight onto points of a and b that the mesh doesn't connect.
        networks["points"][11][0] = 14.0
        data = MapData({1: _path(1, 10, 14)})
        networks["attach"] = [[1, 1, 5, 0.0], [1, 3, 11, 0.0]]
        self.assertIn("split-junctions", [f.kind for f in lint.lint_map("X", networks, data)])

    def test_blocked_junction(self):
        networks = _networks()
        data = MapData({1: _path(1, 10, 100)})
        networks["attach"] = [[1, 1, 5, 0.0, [10.0, 0.0, 0.0], []], [1, 46, 6, 0.0, [100.0, 0.0, 0.0], []]]
        self.assertNotIn("blocked-junction", [f.kind for f in lint.lint_map("X", networks, data)])
        checks = {"blockedJunctions": [[100.0, 0.0, 0.0, 100.0, 0.0, 0.0]]}
        found = [f for f in lint.lint_map("X", networks, data, checks) if f.kind == "blocked-junction"]
        self.assertEqual(len(found), 1)
        self.assertIn("path 1 point 46", found[0].message)

    def test_known_todos(self):
        import json
        import tempfile
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder) / "known.json"
            file.write_text(json.dumps({"known": ["M: spawn-cut-off: from s1", {"finding": "M: dead-end: path 2",
                                                                                "todo": "delete it"},
                                                  {"finding": "M: dead-end: path 3", "todo": "delete it"}],
                                        "tasks": [{"map": "N", "todo": "record a water path"}]}), encoding="utf-8")
            known = lint.load_known(file)
            self.assertEqual(known["M: spawn-cut-off: from s1"], "")
            found = [lint.Finding("M", "dead-end", "warning", "path 2"), lint.Finding("M", "dead-end", "warning", "path 3")]
            lines = lint.todo_list(found, known, lint.load_tasks(file))
            self.assertIn("  [fixed] spawn-cut-off: from s1 (remove it from lint_known.json)", lines)
            self.assertIn("  [dead-end x2] delete it", lines)
            self.assertIn("  [task] record a water path", lines)
            # Written anew: the todos stay, the tasks as well.
            lint.write_known(["M: dead-end: path 2"], file)
            data = json.loads(file.read_text(encoding="utf-8"))
            self.assertEqual(data["known"], [{"finding": "M: dead-end: path 2", "todo": "delete it"}])
            self.assertEqual(len(data["tasks"]), 1)


if __name__ == "__main__":
    unittest.main()
