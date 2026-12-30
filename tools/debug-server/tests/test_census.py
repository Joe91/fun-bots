"""python -m unittest discover -s tests (from tools/debug-server)"""

from __future__ import annotations

import math
import sys
import tempfile
import time
import unittest
import unittest.mock
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from funbots_debug.census.report import area_graph, build_report  # noqa: E402
from funbots_debug.census.store import load  # noqa: E402
from funbots_debug.hub import CENSUS_SCAN_BASE, Hub  # noqa: E402


def _nodes_event(path, points, **fields):
    count = len(points)
    event = {"type": "census_nodes", "census": 1, "path": path, "first": 1, "last": True, "loops": False,
             "points": points, "inputs": [3] * count, "ground": [0.0] * count, "normal": [1.0] * count,
             "water": [False] * count, "ceiling": [False] * count, "left": [2.0] * count, "right": [False] * count,
             "next": [[False, False, False]] * (count - 1) + [False], "nextHit": [False] * count, "links": [],
             "actions": [], "objectives": ["a"]}
    event.update(fields)
    return event


def _census_events():
    walk = [[float(x), 0.0, 0.0] for x in range(10)]
    return [
        {"type": "census_started", "census": 1, "level": "Levels/MP_001/MP_001", "mode": "ConquestLarge0",
         "paths": "MP_001_ConquestLarge0", "parts": ["entities", "nodes", "areas"]},
        {"type": "census_entities", "census": 1, "data": {
            "capturePoints": [
                {"name": "CP_A", "objective": "a", "pos": [5.0, 0.0, 0.0], "radius": 10.0, "hq": False},
                {"name": "CP_B", "objective": "b", "pos": [500.0, 0.0, 0.0], "radius": 10.0, "hq": False}],
            "combatAreas": [{"team": 1, "teamSpecific": False,
                             "shapes": [{"points": [[-50, 0, -50], [50, 0, -50], [50, 0, 50], [-50, 0, 50]]}]}],
            "spawns": [], "vehicleSpawns": [], "errors": []}},
        # Point 3 floats 2 m over the ground, the way from point 5 is a wall.
        _nodes_event(1, walk, ground=[0.0, 0.0, -2.0] + [0.0] * 7,
                     next=[[False, False, False]] * 4 + [[0.5, 0.5, 0.5]] + [[False, False, False]] * 4 + [False]),
        {"type": "census_area", "census": 1, "area": 1, "name": "a", "kind": "capturepoint",
         "center": [5.0, 0.0, 0.0], "radius": 2.0, "x0": 3.0, "z0": -2.0, "step": 1.0, "columns": 5, "rows": 5,
         "layers": 2},
        *[{"type": "census_area_row", "census": 1, "area": 1, "row": row,
           # Flat floor, a wall between column 2 and 3 (chest-ray of column 2 to +x hits).
           "cells": [[0.0, 1.0, 2 if column == 2 else 0, -1] for column in range(5)]} for row in range(5)],
        {"type": "census_done", "census": 1, "raycasts": 123, "seconds": 1.5, "nodes": 10, "cells": 25},
    ]


class CensusTest(unittest.TestCase):
    def test_hub_collects_saves_and_reports(self):
        with tempfile.TemporaryDirectory() as folder:
            hub = Hub([], census=Path(folder))
            hub.ingest({"v": 1, "seq": 1, "frames": [], "events": _census_events()})

            for _ in range(100):
                if hub.census_report is not None:
                    break
                time.sleep(0.05)
            self.assertIsNotNone(hub.census_report)

            file = Path(folder) / "MP_001_ConquestLarge0.json.gz"
            census = load(file)
            self.assertEqual(len(census["nodes"]["1"]["points"]), 10)
            self.assertEqual(len(census["areas"][0]["cells"]), 5)

            # The grid shows up as scan, census-events stay out of the log.
            self.assertIn(CENSUS_SCAN_BASE + 100 + 1, hub.state.scans)
            self.assertFalse(any(str(event.get("type")).startswith("census") for event in hub.state.log))

            kinds = hub.census_report.counts()
            self.assertEqual(kinds.get("floating"), 1)
            self.assertEqual(kinds.get("wall"), 1)
            self.assertEqual(kinds.get("capture-uncovered"), 1)  # b has no waypoint
            self.assertNotIn("out-of-area", kinds)

            findings = hub.snapshot()["analysis"]["findings"]
            self.assertTrue(any(finding["analyzer"] == "census" for finding in findings))

    def test_area_graph_respects_walls(self):
        area = {"cells": [[[0.0, 1.0, 2 if column == 1 else 0, -1] for column in range(3)]]}
        surfaces, links = area_graph(area)
        self.assertEqual(len(surfaces), 3)
        self.assertIn((0, 1, 0), links[(0, 0, 0)])
        self.assertNotIn((0, 2, 0), links[(0, 1, 0)])

    def test_partial_census_merged_into_the_file(self):
        """census run --parts areas: the grids new, the census of the paths and the entities from the file there is."""
        import gzip
        import json
        from funbots_debug.census.store import merge
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder) / "MP_001_RushLarge0.json.gz"
            old = {"level": "Levels/MP_001/MP_001", "mode": "RushLarge0", "parts": ["entities", "nodes", "areas"],
                   "created": "2026-10-06", "entities": {"mcoms": [1]}, "nodes": {"1": {"points": [[0, 0, 0]]}},
                   "links": [[1, 1, 2, 1]], "areas": [{"name": "old"}]}
            with gzip.open(file, "wt", encoding="utf-8") as stream:
                json.dump(old, stream)
            new = {"level": old["level"], "mode": old["mode"], "parts": ["areas"], "created": "2026-10-17",
                   "entities": {}, "nodes": {}, "links": [], "areas": [{"name": "new"}]}
            merged = merge(new, file)
            self.assertEqual(merged["areas"], [{"name": "new"}])
            self.assertEqual(merged["nodes"], old["nodes"])
            self.assertEqual(merged["links"], old["links"])
            self.assertEqual(merged["entities"], old["entities"])
            self.assertEqual(merged["parts"], ["entities", "nodes", "areas"])
            # The capture zones the probe didn't measure this time stay as measured before.
            old["zones"] = [{"name": "A", "pos": [1, 2, 3], "samples": 5, "radius": 41.0}]
            with gzip.open(file, "wt", encoding="utf-8") as stream:
                json.dump(old, stream)
            new["zones"] = [{"name": "A", "pos": [1, 2, 3], "samples": 0, "radius": None}]
            self.assertEqual(merge(new, file)["zones"][0]["radius"], 41.0)
            new["zones"] = [{"name": "A", "pos": [1, 2, 3], "samples": 9, "radius": 44.0}]
            self.assertEqual(merge(new, file)["zones"][0]["radius"], 44.0)
            # Another level, or a census of all parts: as it is.
            self.assertEqual(merge(dict(new, mode="ConquestLarge0"), file)["nodes"], {})
            self.assertEqual(merge(dict(new, parts=["entities", "nodes", "areas"]), file)["nodes"], {})

    def test_new_census_keeps_the_recorded_paths(self):
        # The paths are cut at the mesh by now: the ones of the census before stay, also over the census after that.
        import gzip
        import json
        from funbots_debug.census.store import merge
        level = {"level": "Levels/MP_001/MP_001", "mode": "RushLarge0", "parts": ["entities", "nodes", "areas", "rooms"]}
        long = {"1": {"points": [[x, 0, 0] for x in range(30)]}, "2": {"points": [[0, 0, 0]] * 50, "vehicles": ["land"]}}
        cut = {"1": {"points": [[x, 0, 0] for x in range(5)]}}
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder) / "MP_001_RushLarge0.json.gz"
            for round_ in range(2):
                with gzip.open(file, "wt", encoding="utf-8") as stream:
                    json.dump(dict(level, nodes=long) if round_ == 0 else merged, stream)
                merged = merge(dict(level, nodes=cut), file)
                self.assertEqual(merged["nodes"], cut)
                self.assertEqual(merged["recorded"], {"1": long["1"]})
            self.assertNotIn("recorded", merge(dict(level, nodes=long, mode="ConquestLarge0"), file))

    def test_unknown_part_keeps_the_file(self):
        # A debug-server older than the mod: a census of a part it doesn't know overwrote the file with an empty one.
        import gzip
        import json
        from funbots_debug.census.store import merge
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder) / "MP_001_ConquestLarge0.json.gz"
            old = {"level": "Levels/MP_001/MP_001", "mode": "ConquestLarge0", "parts": ["entities", "nodes", "areas"],
                   "entities": {"mcoms": []}, "nodes": {"1": {}}, "links": [], "areas": [{"name": "a"}]}
            with gzip.open(file, "wt", encoding="utf-8") as stream:
                json.dump(old, stream)
            data = merge({"level": old["level"], "mode": old["mode"], "parts": ["something"], "areas": [], "nodes": {}}, file)
            self.assertEqual((data["areas"], data["nodes"]), (old["areas"], old["nodes"]))
            data = merge({"level": old["level"], "mode": old["mode"], "parts": ["rooms"], "areas": [], "nodes": {},
                          "rooms": {"1": {"left": [2], "right": [0], "sum": 1.0}}}, file)
            self.assertEqual((data["areas"], data["rooms"]["1"]["left"]), (old["areas"], [2]))

    def test_out_of_area(self):
        # Each team gets the smallest shape around its HQ, the big one (aircraft) counts for nobody.
        big = {"points": [[-500, 0, -500], [500, 0, -500], [500, 0, 500], [-500, 0, 500]]}
        team1 = {"points": [[-50, 0, -50], [50, 0, -50], [50, 0, 50], [-50, 0, 50]]}
        team2 = {"points": [[-60, 0, -60], [60, 0, -60], [60, 0, 60], [-60, 0, 60]]}
        census = {"nodes": {"1": _nodes_event(1, [[100.0, 0.0, 0.0], [101.0, 0.0, 0.0]])},
                  "entities": {
                      "capturePoints": [{"name": "US_HQ", "hq": True, "team": 1, "pos": [0, 0, 0]},
                                        {"name": "RU_HQ", "hq": True, "team": 2, "pos": [55, 0, 0]}],
                      "combatAreas": [{"teamSpecific": True, "team": team, "shapes": [team1, big, team2]}
                                      for team in (1, 2)]}}
        report = build_report(census)
        self.assertEqual(report.counts().get("out-of-area"), 1)
        self.assertIn("team 1: 0.01 km²", report.summary["combat area"])

    def test_zone_estimator(self):
        from funbots_debug.census.zones import ZoneEstimator
        from funbots_debug.state import WorldState

        state = WorldState()
        state.apply_frame({"t": 1.0, "meta": {"level": "Levels/MP_001/MP_001", "mode": "ConquestLarge0"},
                           "bots": [{"id": 1, "alive": True, "pos": [8.0, 0.0, 0.0]},
                                    {"id": 2, "alive": True, "pos": [0.0, 0.0, 12.0]}],
                           "players": [],
                           "objectives": {"flags": [{"name": "CP_A", "pos": [0.0, 0.0, 0.0], "inside": [1]}]}})
        zones = ZoneEstimator()
        zones.on_frame(state)
        zone = zones.to_json()[0]
        self.assertEqual((zone["radius"], zone["outside"], zone["samples"]), (8.0, 12.0, 1))

    def test_zone_probe(self):
        from funbots_debug.census.report import capture_points
        from funbots_debug.census.zones import ZoneEstimator
        from funbots_debug.hub import Hub

        # 10 m to the east half (+x), 30 m to the west half: the shape, not a circle of 30 m.
        directions = [{"angle": index * 2 * math.pi / 16, "inside": 10.0 if index < 4 or index >= 12 else 30.0,
                       "outside": 40.0} for index in range(16)]
        flags = [{"name": "ID_H_US_A", "pos": [0.0, 0.0, 0.0], "active": True, "directions": directions},
                 {"name": "ID_H_US_C", "pos": [200.0, 0.0, 0.0], "active": False, "directions": []}]
        zones = ZoneEstimator()
        zones.apply_probe(flags)
        result = {zone["name"]: zone for zone in zones.to_json()}
        self.assertEqual((result["ID_H_US_A"]["radius"], result["ID_H_US_A"]["samples"]), (30.0, 16))
        self.assertEqual((result["ID_H_US_C"]["samples"], result["ID_H_US_C"]["active"]), (0, False))

        census = {"zones": zones.to_json(), "entities": {"capturePoints": [
            {"name": "ID_H_US_A", "pos": [0.0, 0.0, 0.0], "objective": "a"},
            {"name": "ID_H_US_C", "pos": [200.0, 0.0, 0.0], "objective": "c"}]}}
        points = {point["name"]: point for point in capture_points(census)}
        self.assertFalse(points["ID_H_US_A"]["inactive"])
        self.assertTrue(points["ID_H_US_C"]["inactive"])
        cell = points["ID_H_US_A"]["cell"]
        self.assertIn((math.floor(-25 / cell), 0), points["ID_H_US_A"]["zoneCells"])  # 25 m west: inside
        self.assertNotIn((math.floor(20 / cell), 0), points["ID_H_US_A"]["zoneCells"])  # 20 m east: outside

        # The census areas: the measured one, not the one nobody is inside of.
        hub = Hub([])
        hub.state.objectives = {"flags": [dict(flag, objective=flag["name"][-1].lower()) for flag in flags]}
        hub.zones.apply_probe(flags)
        self.assertEqual([(area["name"], area["radius"]) for area in hub._census_areas()], [("a", 45.0)])


def _stairs_area() -> dict:
    """Level ground, 10 x 10 m (0.5 m cells). Stairs 1.5 m wide (columns 9 to 11) up from row 8 to a landing 2.7 m above the
    ground, from row 15 on; beside them the ground goes on."""
    rows = []
    for row in range(21):
        cells = []
        for column in range(21):
            height = 0.35 * min(8, row - 7) if 9 <= column <= 11 and row >= 8 else 0.0
            cells.append([height, 1.0, 0, -1])
        rows.append(cells)
    return {"name": "a", "kind": "capturepoint", "center": [5.0, 0.0, 5.0], "radius": 30.0, "x0": 0.0,
            "z0": 0.0, "step": 0.5, "columns": 21, "rows": 21, "layers": 1, "cells": rows}


def _rooms_area(door: bool) -> dict:
    """Two flat 10 x 10 m rooms side by side (0.5 m cells), a wall between them at column 20, with a door or not."""
    rows = []
    for row in range(20):
        cells = []
        for column in range(41):
            if column == 20:
                cells.append([0.0, 1.0, 0, -1] if door and 9 <= row <= 11 else False)
            else:
                cells.append([0.0, 1.0, 0, -1])
        rows.append(cells)
    return {"name": "a", "kind": "capturepoint", "center": [10.0, 0.0, 5.0], "radius": 30.0, "x0": 0.0,
            "z0": 0.0, "step": 0.5, "columns": 41, "rows": 20, "layers": 1, "cells": rows}


class NavzonesTest(unittest.TestCase):
    def _build(self, door):
        from funbots_debug.census import navzones
        census = {"paths": "MP_001_ConquestLarge0", "areas": [_rooms_area(door)], "entities": {},
                  "nodes": {"1": _nodes_event(1, [[2.0, 0.0, 5.0], [3.0, 0.0, 5.0]]),
                            "2": _nodes_event(2, [[17.0, 0.0, 5.0], [18.0, 0.0, 5.0]])}}
        return navzones.build(census)

    def _connected(self, zone):
        links = {}
        for a, b, *_ in zone["edges"]:
            links.setdefault(a, set()).add(b)
            links.setdefault(b, set()).add(a)
        seen, todo = {0}, [0]
        while todo:
            for other in links.get(todo.pop(), ()):
                if other not in seen:
                    seen.add(other)
                    todo.append(other)
        return len(seen) == len(zone["points"])

    def test_door_connects_rooms(self):
        zone = self._build(door=True)
        self.assertGreaterEqual(len(zone["points"]), 4)
        self.assertTrue(self._connected(zone))
        # Both paths are attached at both ends.
        self.assertEqual(sorted((path, point) for path, point, *_ in zone["attach"]), [(1, 1), (1, 2), (2, 1), (2, 2)])
        # No connection goes through the wall: every edge crosses column 20 (x = 10 m) only at the door.
        for a, b, _, corners, *_ in zone["edges"]:
            line = [zone["points"][a]] + corners + [zone["points"][b]]
            for p, q in zip(line, line[1:]):
                if (p[0] - 10.0) * (q[0] - 10.0) < 0:
                    t = (10.0 - p[0]) / (q[0] - p[0])
                    self.assertTrue(4.0 <= p[2] + t * (q[2] - p[2]) <= 6.0)

    def test_way_onto_stairs_begins_at_their_foot(self):
        from funbots_debug.census import navzones
        grid = navzones._Area(_stairs_area())
        clearance = navzones._clearance(grid)

        def key(row, column):
            return next(other for other in grid.surfaces if other[:2] == (row, column))

        # From the side onto the first step: first to the foot of the stairs, level and in line with them.
        way = [key(8, 17), key(8, 10), key(15, 10)]
        found = navzones._onto_stairs(grid, clearance, way)
        self.assertEqual(found, [way[0], key(6, 10), *way[1:]])
        self.assertEqual(navzones._onto_stairs(grid, clearance, way[::-1]), found[::-1])
        # Coming about straight, or past them over level ground: as it is.
        for way in ([key(2, 10), key(8, 10), key(15, 10)], [key(8, 17), key(6, 10), key(3, 4)]):
            self.assertEqual(navzones._onto_stairs(grid, clearance, way), way)

    def test_corner_in_the_middle_of_a_door(self):
        # A 2.5 m door (rows 8-12): the simplified way leads past the end of the wall (row 11), its corner is moved to
        # where the way through the door has the most room (MP_Subway conquest: a corner 0.1 m from the end of a
        # barrier, the bots ran into it).
        from funbots_debug.census import navzones
        area = _rooms_area(True)
        for row in (8, 12):
            area["cells"][row][20] = [0.0, 1.0, 0, -1]
        grid = navzones._Merged([area])
        clearance = navzones._clearance(grid)

        def key(row, column):
            return grid.by_cell[(row, column)][0]

        corners = navzones._center_corners(grid, clearance, [key(3, 10), key(11, 20), key(17, 30)],
                                           navzones.SOLDIER, set(grid.surfaces))
        line = [grid.pos(corner) for corner in corners]
        crossings = [p[2] + (10.0 - p[0]) / (q[0] - p[0]) * (q[2] - p[2])
                     for p, q in zip(line, line[1:]) if (p[0] - 10.0) * (q[0] - 10.0) <= 0 and p[0] != q[0]]
        self.assertTrue(crossings)
        for z in crossings:
            self.assertTrue(4.75 <= z <= 5.25, z)

    def test_free_ground_beside_a_connection(self):
        # From z = 2 m to 8 m in the left room, the wall at x = 10 m is on its right.
        from funbots_debug.census import navzones
        grid = navzones._Merged([_rooms_area(True)])
        clearance = navzones._clearance(grid)

        def widths(x):
            a, b = (grid.by_cell[(row, round(x / 0.5))][0] for row in (4, 16))
            return [navzones._side_width(grid, clearance, a, b, side) * navzones.WIDTH_STEP for side in (-1, 1)]

        left, right = widths(7.0)
        self.assertTrue(1.0 <= right <= 2.5, right)
        self.assertTrue(5.0 <= left <= navzones.WIDTH_MAX, left)
        # Right at the wall: nothing on that side, but the ground on the other one.
        left, right = widths(9.5)
        self.assertEqual(right, 0)
        self.assertGreaterEqual(left, 4.0)
        # Two digits for each straight piece, from corner to corner.
        zone = self._build(door=True)
        self.assertEqual(len(zone["widths"]), sum(2 * len(edge[3]) + 2 for edge in zone["edges"]))

    def test_connection_blocked_with_moved_corners_gets_the_census_corners(self):
        from funbots_debug.census import navzones
        area = _rooms_area(True)
        for row in (8, 12):
            area["cells"][row][20] = [0.0, 1.0, 0, -1]
        census = {"paths": "MP_001_ConquestLarge0", "areas": [area], "entities": {},
                  "nodes": {"1": _nodes_event(1, [[2.0, 0.0, 1.0], [3.0, 0.0, 1.5]]),
                            "2": _nodes_event(2, [[17.0, 0.0, 8.5], [18.0, 0.0, 9.0]])}}
        first = navzones.build(census)
        self.assertTrue(first["centered"])
        again = navzones.build(census, checks={"blockedCentered": first["centered"]})
        self.assertEqual(again["centered"], [])

        def corners(zone):
            points = zone["points"]
            return {tuple(points[a][:3] + points[b][:3]): tuple(map(tuple, c)) for a, b, _, c, *_ in zone["edges"]}
        before, after = corners(first), corners(again)
        for ends in first["centered"]:
            key = tuple(ends) if tuple(ends) in after else tuple(ends[3:] + ends[:3])
            self.assertIn(key, after)
            self.assertNotEqual(before[key], after[key])

    def test_path_end_without_surface_attached_to_closest_point(self):
        # The ends of path 4 lie in a gap the census has no surfaces in (stairs down into a metro), 2.5 m from the
        # first room: attached straight to its closest point there.
        from funbots_debug.census import navzones
        area = _rooms_area(False)
        for cells in area["cells"]:
            for column in range(20, 31):
                cells[column] = False
        census = {"paths": "MP_001_ConquestLarge0", "areas": [area], "entities": {},
                  "nodes": {"1": _nodes_event(1, [[2.0, 0.0, 5.0], [3.0, 0.0, 5.0]])}}
        zone = navzones.build(census, attach={4: {"points": [[12.5, 0.0, 5.0], [12.5, 0.0, 7.0]], "vehicles": [],
                                                   "objectives": []}})
        ends = {(path, point): (network, corners) for path, point, network, _, _, corners in zone["attach"]}
        self.assertIn((4, 1), ends)
        self.assertEqual(ends[(4, 1)][1], [])
        self.assertLess(zone["points"][ends[(4, 1)][0]][0], 10.0)

    def test_wall_separates_rooms(self):
        zone = self._build(door=False)
        self.assertEqual(zone["stats"]["parts"], 2)
        self.assertFalse(self._connected(zone))

    def test_objective_keeps_its_mesh_without_paths(self):
        # No waypoints at all (a level recorded by bots): the room the capture point is in has mesh, the other not.
        from funbots_debug.census import navzones
        area = dict(_rooms_area(door=False), center=[15.0, 0.0, 5.0])
        zone = navzones.build({"paths": "MP_001_ConquestLarge0", "areas": [area], "entities": {}, "nodes": {}})
        self.assertGreater(len(zone["points"]), 0)
        self.assertTrue(all(point[0] > 10.0 for point in zone["points"]))

    def test_trace_joins_parts(self):
        # No door, but path 3 walks from one room into the other (e.g. over stairs the grid doesn't see).
        from funbots_debug.census import navzones
        census = {"paths": "MP_001_ConquestLarge0", "areas": [_rooms_area(False)], "entities": {},
                  "nodes": {"3": _nodes_event(3, [[float(x), 0.0, 5.0] for x in range(2, 19)])}}
        zone = navzones.build(census)
        self.assertTrue(self._connected(zone))

    def test_stairs_walked_by_a_path_follow_its_waypoints(self):
        # The grid connects the floors over the steps (0.2 m per cell), and a path walks up there: the connections
        # between points 1 m and more apart in height take the way of the path (the check leaves those alone; its
        # straight lines through the stairs cut the floors apart on XP2_Factory).
        from funbots_debug.census import navzones
        rows = []
        for row in range(20):
            rows.append([[min(max(column - 10, 0), 20) * 0.2, 1.0, 0, -1] for column in range(41)])
        area = {"name": "a", "kind": "capturepoint", "center": [10.0, 0.0, 5.0], "radius": 30.0, "x0": 0.0,
                "z0": 0.0, "step": 0.5, "columns": 41, "rows": 20, "layers": 1, "cells": rows}
        walk = [[x * 0.5, min(max(x - 10, 0), 20) * 0.2, 5.0] for x in range(2, 39)]
        census = {"paths": "MP_001_ConquestLarge0", "areas": [area], "entities": {}, "nodes": {"1": _nodes_event(1, walk)}}
        zone = navzones.build(census)
        points = zone["points"]
        climbing = [edge for edge in zone["edges"] if abs(points[edge[0]][1] - points[edge[1]][1]) >= 1.0]
        self.assertTrue(climbing)
        self.assertTrue(any(len(edge) > 4 and edge[4] == 1 for edge in climbing))

    def test_drop_leads_down_only_without_corners_in_the_air(self):
        from funbots_debug.census import navzones
        # XP2_Office: over the railing of the upper floor, 4 m down. The proven way didn't tell that it leads down only.
        line = [[31.0, 10.8, -14.5], [30.0, 10.8, -13.0], [30.8, 12.6, -17.4], [30.8, 11.2, -18.2], [30.9, 9.7, -19.0],
                [30.9, 7.4, -19.9], [31.0, 6.4, -19.0], [31.0, 6.4, -19.5]]
        for way in (1, -1):
            points = [[*line[0], 1, 0, 0], [*line[-1], 1, 0, 0]][::way]
            network = navzones._drops({"points": points, "edges": [[0, 1, 15.0, line[1:-1][::way]], [0, 1, 5.0, []]]})
            edge = network["edges"][0]
            self.assertEqual(edge[3][::way], [[30.0, 10.8, -13.0], [30.8, 11.6, -17.4], [31.0, 6.4, -19.0]])
            self.assertEqual((edge[5], edge[6]), ([1], way))
        # Stairs stay as they are.
        stairs = [[0, 1, 9.0, [[1.0, 0.8, 0], [4.0, 3.2, 0]]]]
        self.assertEqual(navzones._drops({"points": [[0, 0, 0], [5.0, 4.0, 0]], "edges": stairs})["edges"], stairs)

    def test_junction_not_back_past_its_waypoint(self):
        from funbots_debug.census import navzones
        # The path ends at (0, 0, 0) on the connection from the dead end 0 to 1.
        def network(more=()):
            return {"points": [[-4.0, 0, 0, 1, 0, 0], [6.0, 0, 2.0, 1, 0, 0], [-4.0, 0, 8.0, 1, 0, 0]],
                    "edges": [[0, 1, 11.0, [[0.5, 0, 0], [4.0, 0, 0]]], *more], "attach": [[5, 9, 0, 4.0, [0.0, 0.0, 0.0], []]]}
        moved = navzones._not_back(network())["attach"][0]
        self.assertEqual((moved[2], moved[5]), (1, [[4.0, 0, 0]]))
        self.assertAlmostEqual(moved[3], 6.8, places=1)
        # Another way on from there: it stays. So does it where the game's rays found the new one blocked.
        self.assertEqual(navzones._not_back(network([[0, 2, 8.0, []]]))["attach"][0][2], 0)
        blocked = {"blockedJunctions": [[6.0, 0, 2.0, 0.0, 0.0, 0.0]]}
        self.assertEqual(navzones._not_back(network(), blocked)["attach"][0][2], 0)

    def test_loose_end_past_a_blocked_point(self):
        # The checks blocked the way to the only point within LOOSE_RANGE: the next one, 17 m away, is taken instead
        # of cutting the path back (MP_001 Squad Rush: spawn us 1 was cut off). Not one beyond LOOSE_FALLBACK.
        from funbots_debug.census import navzones
        def network(first):
            points = [[12.0, 0.0, 0.0]] + [[first + i, 0.0, 0.0] for i in range(11)]
            edges = [[i, i + 1, 1.0, []] for i in range(len(points) - 1)]
            return {"points": points, "edges": edges, "attach": []}
        checks = {"blockedJunctions": [[12.0, 0.0, 0.0, 0.0, 0.0, 0.0]]}
        result = navzones._attach_loose(network(17.0), [[5, 1, [0.0, 0.0, 0.0]]], checks)
        self.assertEqual([(entry[0], entry[1], entry[2]) for entry in result["attach"]], [(5, 1, 1)])
        self.assertEqual(navzones._attach_loose(network(25.0), [[5, 1, [0.0, 0.0, 0.0]]], checks)["attach"], [])
        # Nothing blocked: the closest point, as before.
        self.assertEqual(navzones._attach_loose(network(17.0), [[5, 1, [0.0, 0.0, 0.0]]], {})["attach"][0][2], 0)

    def test_overlapping_areas_one_mesh(self):
        # Two areas over the same flat ground, shifted by 6.25 m (a quarter cell off the lattice): one mesh, both zones
        # on it.
        from funbots_debug.census import navzones
        first = _rooms_area(True)
        second = dict(_rooms_area(True), name="b", center=[16.25, 0.0, 5.0], x0=6.25)
        census = {"paths": "MP_001_ConquestLarge0", "areas": [first, second], "entities": {},
                  "nodes": {"1": _nodes_event(1, [[2.0, 0.0, 5.0], [3.0, 0.0, 5.0]])}}
        data = navzones.build(census)
        self.assertTrue(self._connected(data))
        points = data["points"]
        for i, p in enumerate(points):
            for q in points[i + 1:]:
                self.assertGreaterEqual(((p[0] - q[0]) ** 2 + (p[2] - q[2]) ** 2) ** 0.5, navzones.SPACING - 0.01)
        zones = {zone["name"]: zone for zone in data["zones"]}
        self.assertEqual(set(zones), {"a", "b"})
        self.assertTrue(zones["a"]["inside"] and zones["b"]["inside"])
        # The x of the second area is off the lattice by a quarter cell: the merged grid puts it onto it.
        self.assertTrue(all(abs(p[0] / 0.5 - round(p[0] / 0.5)) < 1e-6 for p in points))


class DriverTest(unittest.TestCase):
    def test_level_matches_waits_for_the_waypoints_of_the_mode(self):
        from funbots_debug.census.__main__ import _level_matches
        # Same level, the game already reports the next mode, the waypoints are still the ones of the old mode.
        meta = {"level": "Levels/MP_012/MP_012", "mode": "RushLarge0", "paths": "MP_012_ConquestSmall0"}
        self.assertFalse(_level_matches(meta, "MP_012", "RushLarge0"))
        meta["paths"] = "MP_012_RushLarge0"
        self.assertTrue(_level_matches(meta, "MP_012", "RushLarge0"))
        self.assertTrue(_level_matches({"level": "Levels/MP_001/MP_001", "mode": "RushLarge0"}, "MP_001", "RushLarge0"))
        # The close quarters: TeamDeathMatchC0 in the game, played on the waypoints of TeamDeathMatch0.
        meta = {"level": "Levels/XP2_Office/XP2_Office", "mode": "TeamDeathMatchC0", "paths": "XP2_Office_TeamDeathMatch0"}
        self.assertTrue(_level_matches(meta, "XP2_Office", "TeamDeathMatch0"))

    def test_quiet_bots_keeps_the_settings_before(self):
        from funbots_debug.census import __main__ as driver

        class FakeServer:
            def __init__(self):
                self.config = {"BotsAttackBots": "true", "UseVehicles": "true"}

            def rcon(self, *words):
                name = words[0].rsplit(".", 1)[-1]
                if len(words) > 1:
                    self.config[name] = words[1]
                    return ["OK"]
                return ["OK", f"value of var {name} is {self.config[name]}"]

        server = FakeServer()
        before = driver.quiet_bots(server)
        self.assertEqual(server.config, {"BotsAttackBots": "false", "UseVehicles": "false"})
        driver.restore_bots(server, before)
        self.assertEqual(server.config, {"BotsAttackBots": "true", "UseVehicles": "true"})


class LeadAroundTest(unittest.TestCase):
    def test_no_straight_line_through_a_wall_to_the_first_waypoint(self):
        """XP5_004 Rush: from the point to the first waypoint of the stairs through their handrail."""
        from funbots_debug.census import navzones
        grid = navzones._Merged([_rooms_area(True)])
        clearance = navzones._clearance(grid)
        first, second = grid.surface_at([8.0, 0.0, 2.0]), grid.surface_at([18.0, 0.0, 5.0])
        points = [first, second]
        owner, _ = navzones._regions(grid, points, clearance, set(grid.surfaces))
        behind = [14.0, 0.0, 2.0]    # the door between the rooms is at z 5
        self.assertFalse(navzones._straight(grid, clearance, first, grid.surface_at(behind)))
        walked = [0, 1, 11.0, [behind, [16.0, 0.0, 4.0]], 1, [1]]
        plain = [0, 1, 10.4, []]
        edges = [walked, plain]
        self.assertEqual(navzones._lead_around(grid, clearance, owner, points, edges, navzones.SOLDIER), 1)
        self.assertEqual(plain, [0, 1, 10.4, []])
        self.assertGreater(len(walked[3]), 2)
        self.assertEqual(walked[3][-2:], [behind, [16.0, 0.0, 4.0]])
        self.assertEqual(walked[5], [len(walked[3]) - 1])    # the jump stays at its waypoint
        self.assertGreater(walked[2], 11.0)
        way = [grid.pos(first), *walked[3]]
        for a, b in zip(way, way[1:]):
            self.assertTrue(navzones._straight(grid, clearance, grid.surface_at(a), grid.surface_at(b)))
        self.assertEqual(navzones._lead_around(grid, clearance, owner, points, edges, navzones.SOLDIER), 0)


class DeadPartsTest(unittest.TestCase):
    def test_part_without_zone_or_navigation_path_is_dropped(self):
        from funbots_debug.census import navzones
        # Part 0-1: a zone. Part 2-3: the end of navigation path 5. Part 4-5: only the junction of a beacon path 7.
        points = [[0, 0, 0, 1, 0, navzones.IN_ZONE], [5, 0, 0, 1, 0, 0], [50, 0, 0, 1, 0, 0], [55, 0, 0, 1, 0, 0],
                  [90, 0, 0, 1, 0, 0], [95, 0, 0, 1, 0, 0]]
        network = {"points": points, "edges": [[0, 1, 5.0, []], [2, 3, 5.0, []], [4, 5, 5.0, []]],
                   "attach": [[5, 1, 2, 1.0, [50, 0, 1], []], [7, 1, 5, 1.0, [95, 0, 1], []]], "stats": {}}
        spawn = [[93.0, 0.5, 0.0]]
        with unittest.mock.patch.object(navzones, "CLOSED_PART", 2):
            result = navzones._drop_dead_parts(network, {5})
            self.assertEqual([point[0] for point in result["points"]], [0, 5, 50, 55])
            self.assertEqual([entry[0] for entry in result["attach"]], [5])
            self.assertEqual(result["edges"], [[0, 1, 5.0, []], [2, 3, 5.0, []]])
            # Soldiers spawn on part 4-5 (the deck of a ship): it stays.
            self.assertEqual(len(navzones._drop_dead_parts(network, {5}, spawn)["points"]), 6)
        # Too small to stay without a way out, in a zone and with a spawn or not: the bots take the path beside it.
        result = navzones._drop_dead_parts(network, {5}, spawn)
        self.assertEqual([point[0] for point in result["points"]], [50, 55])

    def test_ground_at_the_end_of_a_path_stays(self):
        # A ladder path ends 2 m before the second room, nothing walks in it: its ground stays. Not if it ends elsewhere.
        from funbots_debug.census import navzones
        for end, kept in (([10.5, 0.0, 5.0], True), ([10.5, 30.0, 5.0], False)):
            walk = [[2.0, 0.0, 5.0], [4.0, 0.0, 5.0]]
            census = {"paths": "MP_001_ConquestLarge0", "areas": [dict(_rooms_area(False), kind="spawn")], "entities": {},
                      "nodes": {"3": _nodes_event(3, walk), "4": _nodes_event(4, [[30.0, 0.0, 30.0], end])}}
            zone = navzones.build(census)
            self.assertEqual(any(point[0] > 11.0 for point in zone["points"]), kept, end)


class RecordedTraceTest(unittest.TestCase):
    """Paths recorded since the cut take the connections of the grid along the way the person walked."""

    def trace(self, path):
        from funbots_debug.census.navzones import _trace_edges
        from funbots_debug.census.report import _Nodes

        class Grid:
            def pos(self, key):
                return key

        # Two points of the mesh, connected by the grid in a straight line; the person walked around at z = 3.
        points = [(0.0, 0.0, 0.0), (10.0, 0.0, 0.0)]
        owner = {points[0]: 0, (5.0, 0.0, 3.0): 0, points[1]: 1}
        walked = [(path, 1, [0.0, 0.0, 0.0], points[0]), (path, 2, [5.0, 0.0, 3.0], (5.0, 0.0, 3.0)),
                  (path, 3, [10.0, 0.0, 0.0], points[1])]
        nodes = _Nodes({"nodes": {str(path): {"points": [pos for _, _, pos, _ in walked]}}})
        edges = [[0, 1, 10.0, []]]
        return _trace_edges(Grid(), owner, points, edges, walked, nodes), edges

    def test_recorded_path_reroutes_the_grid_connection(self):
        from funbots_debug.census.navzones import RECORDED_OFFSET
        added, edges = self.trace(RECORDED_OFFSET + 1)
        self.assertEqual(added, [])
        self.assertEqual(edges[0][:2], [0, 1])
        self.assertEqual(edges[0][3], [[5.0, 0.0, 3.0], [10.0, 0.0, 0.0]])
        self.assertEqual(edges[0][4], 1)

    def test_census_path_leaves_a_connected_part_alone(self):
        added, edges = self.trace(1)
        self.assertEqual((added, edges), ([], [[0, 1, 10.0, []]]))


class SpawnPositionsTest(unittest.TestCase):
    def test_prefab_spawns_at_the_origin_are_left_out(self):
        from funbots_debug.census.navzones import spawn_positions
        census = {"entities": {"alternateSpawns": [{"ground": [0.03, -0.09, 0.0]}, {"ground": [-251.0, 91.0, -855.0]}]},
                  "areas": [{"spawns": [[0.0, 0.0, 0.0], [12.0, 5.0, -3.0]]}]}
        self.assertEqual(spawn_positions(census), [[-251.0, 91.0, -855.0], [12.0, 5.0, -3.0]])


if __name__ == "__main__":
    unittest.main()
