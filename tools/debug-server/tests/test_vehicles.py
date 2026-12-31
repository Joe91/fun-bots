"""python -m unittest discover -s tests (from tools/debug-server)"""

from __future__ import annotations

import gzip
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from funbots_debug.census import autoroads, boats, navzones, shared, vehicles  # noqa: E402
from funbots_debug.paths.mapfile import MapData, Node, PathData  # noqa: E402
from test_paths import make_map, straight  # noqa: E402

FLOOR = [0.0, 1.0, 0, -1]


def _area(name: str, kind: str, x: float, radius: float) -> dict:
    """Flat ground around x, 0."""
    count = int(radius * 4) + 1
    return {"name": name, "kind": kind, "center": [x, 0.0, 0.0], "radius": radius, "x0": x - radius, "z0": -radius,
            "step": 0.5, "columns": count, "rows": count, "layers": 1, "cells": [[list(FLOOR)] * count] * count}


def _nodes() -> dict:
    return {"1": {"points": [[float(x), 1.0, 0.0] for x in range(-100, 101, 10)], "vehicles": ["land"]},
            "2": {"points": [[float(x), 0.0, 3.0] for x in range(-100, 101, 10)]}}


class VehiclesTest(unittest.TestCase):
    def test_the_scan_only_changes_the_mesh_of_the_vehicles(self):
        flags = [_area("a", "capturepoint", -80.0, 20.0), _area("b", "capturepoint", 80.0, 20.0)]
        censuses = {f"X_{mode}": {"paths": f"X_{mode}", "mode": mode, "nodes": _nodes(), "areas": flags}
                    for mode in ("ConquestLarge0", "ConquestSmall0")}
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "navzones" / shared.FOLDER).mkdir(parents=True)
            (root / "mapfiles").mkdir()
            (root / "census" / vehicles.FOLDER).mkdir(parents=True)
            made = shared.Shared("X", {name: (census, census["nodes"]) for name, census in censuses.items()})
            navzones.save(made.base(), shared.base_file(root / "navzones", "X"))
            for name, census in censuses.items():
                data = navzones.build(census, attach=census["nodes"], shared=made.part(name))
                shared.save(dict(data, base="X", map=name), root / "navzones" / f"{name}.json")
                with gzip.open(root / "census" / f"{name}.json.gz", "wt") as stream:
                    json.dump(census, stream)
                paths = MapData()
                paths.paths[1] = PathData(1, [Node(1, point, tuple(pos), 0, {"Vehicles": ["land"]} if point == 1 else {})
                                              for point, pos in enumerate(_nodes()["1"]["points"], start=1)])
                paths.save(root / "mapfiles" / f"{name}.map")
            with gzip.open(vehicles.scan_file(root / "census", "X_ConquestLarge0"), "wt") as stream:
                json.dump(dict(censuses["X_ConquestLarge0"], areas=[_area("arena", "spawn", 0.0, 100.0)]), stream)

            before = {name: shared.load(root / "navzones" / f"{name}.json") for name in censuses}
            self.assertEqual(before["X_ConquestLarge0"]["vehicle"]["stats"]["parts"], 2)
            base, meshes = vehicles.widen("X", ["X_ConquestLarge0"], root / "navzones", root / "mapfiles", root / "census",
                                          log=lambda message: None)
            vehicles.save("X", base, meshes, root / "navzones", root / "mapfiles", None)
            after = {name: shared.load(root / "navzones" / f"{name}.json") for name in censuses}

        def soldiers(data: dict) -> dict:
            return {key: value for key, value in data.items() if key not in ("vehicle", "zones")}

        def positions(data: dict) -> list:
            return sorted(tuple(point[:3]) for point in data["vehicle"]["points"])

        for name in censuses:
            self.assertEqual(soldiers(before[name]), soldiers(after[name]))
        self.assertEqual(positions(before["X_ConquestSmall0"]), positions(after["X_ConquestSmall0"]))
        wide = after["X_ConquestLarge0"]
        self.assertEqual(wide["vehicle"]["stats"]["parts"], 1)
        for zone in wide["zones"]:
            self.assertGreater(len(zone["vehicleInside"]), 0)
            for index, point in enumerate(wide["vehicle"]["points"]):
                away = ((point[0] - zone["center"][0]) ** 2 + point[2] ** 2) ** 0.5
                self.assertEqual(index in zone["vehicleInside"], away <= zone["radius"])

    def test_a_way_over_the_mesh_leads_around_the_spots_where_it_failed(self):
        mesh = {"points": [[0, 0, 0], [20, 0, 10], [20, 0, -20], [40, 0, 0]],
                "edges": [[0, 1, 22.4, []], [1, 3, 22.4, []], [0, 2, 28.3, [[10, 0, -20]]], [3, 2, 28.3, [[30, 0, -20]]]]}
        start, goal = [-3, 0, 0], [43, 0, 0]
        self.assertEqual(autoroads.mesh_way(mesh, start, goal, 100.0),
                         [start, [0, 0, 0], [20, 0, 10], [40, 0, 0], goal])
        self.assertEqual(autoroads.mesh_way(mesh, start, goal, 100.0, [[20, 0, 12]]),
                         [start, [0, 0, 0], [10, 0, -20], [20, 0, -20], [30, 0, -20], [40, 0, 0], goal])
        self.assertIsNone(autoroads.mesh_way(mesh, start, goal, 50.0, [[20, 0, 12]]))
        self.assertIsNone(autoroads.mesh_way(mesh, [-30, 0, 0], goal, 100.0))

    def test_spots_drivers_got_stuck_at_are_left_out(self):
        # A ladder of two rows of points, 10 m apart: the spot is on the upper one.
        points = [[10.0 * i, 0.0, 10.0 * row, 9.0, 0, 0] for row in range(2) for i in range(6)]
        edges = [[6 * row + i, 6 * row + i + 1, 10.0, []] for row in range(2) for i in range(5)] + [[i, i + 6, 10.0, []] for i in range(6)]
        mesh = {"points": points, "edges": edges, "attach": [[1, 5, 3, 0.0], [1, 9, 11, 0.0]], "stats": {"parts": 1}}
        left, count = vehicles.leave_out(mesh, [[30.0, 0.0, 1.0]])
        self.assertEqual((count, len(left["points"]), len(left["edges"])), (1, 11, 13))
        self.assertNotIn(points[3], left["points"])
        self.assertEqual([(entry[1], left["points"][entry[2]]) for entry in left["attach"]], [(9, points[11])])
        self.assertEqual(vehicles.leave_out(left, [[30.0, 0.0, 1.0]]), (left, 0))  # Once is enough
        self.assertEqual(vehicles.leave_out(mesh, [[30.0, 20.0, 1.0]])[1], 0)      # Another floor
        # One long row: without the spot it falls apart, it stays.
        row = {"points": [[10.0 * i, 0.0, 0.0, 9.0, 0, 0] for i in range(20)], "edges": [[i, i + 1, 10.0, []] for i in range(19)]}
        self.assertEqual(vehicles.leave_out(row, [[100.0, 0.0, 0.0]]), (row, 0))

    def test_spots_from_rounds(self):
        def one(vehicle: int, x: float, stuck: bool, objective: str = "b") -> list:
            frame = {"bots": [{"id": 1, "name": "bot", "zone": "way", "objective": objective}],
                     "vehicles": [{"id": vehicle, "name": "T90", "pos": [x, 0.0, 0.0], "occupants": [{"id": 1, "seat": 0}]}]}
            return [{"frames": [frame]}, {"events": [{"type": "vehicle_stuck", "bot": "bot", "vehicle": "[T-90A]",
                                                      "pos": [x, 0.0, 0.0]}] if stuck else []}]
        centers = {"a": [0.0, 0.0, 0.0], "b": [500.0, 0.0, 0.0]}
        rounds = [vehicles.round_drives(one(i, 100.0 + i, i < 2), centers) for i in range(5)]
        self.assertEqual([spot[3:] for spot in vehicles.stuck_spots(rounds)], [[2, 5, 2]])
        self.assertEqual(vehicles.stuck_spots(rounds[1:]), [])          # Only once
        self.assertEqual(vehicles.stuck_spots(rounds + rounds[4:] * 10), [])  # Most get past
        self.assertEqual(vehicles.round_drives(one(1, 20.0, True, "a"), centers)[0], [])  # At its objective
        self.assertEqual(vehicles.round_drives(one(1, 100.0, True), centers, ("T-90",))[0], [])

    def test_boats_land_where_no_other_water_path_goes_on(self):
        def path(index: int, x: float, end: float, vehicles: list[str], links: list | None = None) -> PathData:
            nodes = [Node(index, 1, (x, 0.0, 0.0), 3, {"Vehicles": vehicles}), Node(index, 2, (end, 0.0, 0.0), 3, {})]
            nodes[-1].set_links(links or [])
            return PathData(index, nodes)

        data = MapData({1: path(1, 0.0, 300.0, ["water"]), 2: path(2, 310.0, 600.0, ["water"], [[3, 1]]),
                        3: path(3, 605.0, 700.0, ["land"]), 4: path(4, 900.0, 1200.0, ["water"], [[5, 2]]),
                        5: path(5, 2000.0, 1200.0, ["land", "water"])})
        self.assertEqual([node.path for node in boats.open_landings(data)], [2, 4])
        self.assertEqual(boats.add_exits(data), 2)
        self.assertEqual(data.paths[2].nodes[-1].data["Action"]["type"], "exit")
        self.assertEqual(boats.open_landings(data), [])


class LongLinks(unittest.TestCase):
    def test_needless_and_needed(self):
        def road(index: int, points: list, links: dict) -> PathData:
            nodes = [Node(index, number, (float(x), 0.0, float(z)), 3, {"Vehicles": ["land"]} if number == 1 else {})
                     for number, (x, z) in enumerate(points, start=1)]
            for number, targets in links.items():
                nodes[number - 1].set_links(targets)
            path = PathData(index, nodes)
            path.loops = False
            return path

        # 1 ends 40 m before 2, and is linked over 60 m to its middle as well: the way over the end of 2 is short enough.
        data = MapData({1: road(1, [(0, 0), (10, 0)], {2: [(2, 1), (2, 3)]}),
                        2: road(2, [(50, 0), (60, 0), (70, 0)], {1: [(1, 2)], 3: [(1, 2)]}),
                        3: road(3, [(72, 0), (90, 0)], {1: [(2, 3)]})})
        needless, needed = autoroads.long_links(data)
        self.assertEqual((needless, needed), ([((1, 2), (2, 3))], [((1, 2), (2, 1))]))
        autoroads.remove_link(data, *needless[0])
        self.assertEqual((data.paths[1].nodes[1].links, data.paths[2].nodes[2].links), ([(2, 1)], []))
        self.assertEqual(autoroads.long_links(data), ([], needed))


class RoadNodes(unittest.TestCase):
    """Capture the flag has no roads: the ones of the Conquest layout are where its mesh starts."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        make_map({1: straight(0, 6), 2: straight(100, 120)}, {2: {"Vehicles": ["land"]}}).save(
            self.folder / "L_ConquestLarge0.map")

    def test_capture_the_flag_without_roads(self):
        make_map({1: straight(0, 6)}, {}).save(self.folder / "L_CaptureTheFlag0.map")
        nodes, own = vehicles.road_nodes(self.folder, "L_CaptureTheFlag0")
        self.assertFalse(own)
        self.assertEqual([index for index, path in nodes.items() if path["vehicles"] == ["land"]], [2])

    def test_own_roads(self):
        make_map({5: straight(0, 6)}, {5: {"Vehicles": ["land"]}}).save(self.folder / "L_CaptureTheFlag0.map")
        self.assertEqual((list(vehicles.road_nodes(self.folder, "L_CaptureTheFlag0")[0]),
                          vehicles.road_nodes(self.folder, "L_CaptureTheFlag0")[1]), ([5], True))
        self.assertTrue(vehicles.road_nodes(self.folder, "L_ConquestLarge0")[1])

    def test_scan_of_capture_the_flag_is_its_census(self):
        self.assertEqual(vehicles.scan_file(self.folder, "L_CaptureTheFlag0"), self.folder / "L_CaptureTheFlag0.json.gz")
        self.assertEqual(vehicles.scan_file(self.folder, "L_ConquestLarge0"),
                         self.folder / "vehicles" / "L_ConquestLarge0.json.gz")


if __name__ == "__main__":
    unittest.main()
