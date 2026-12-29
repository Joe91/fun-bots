"""python -m unittest discover -s tests (from tools/debug-server)"""

from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from funbots_debug.census import autoroads, roads  # noqa: E402
from funbots_debug.paths.mapfile import MapData, Node, PathData  # noqa: E402


def _road(index, points, speed=3):
    nodes = [Node(index, number, (float(x), 0.0, float(z)), speed, {}) for number, (x, z) in enumerate(points, start=1)]
    nodes[0].data["Vehicles"] = ["land"]
    return PathData(index, nodes)


def _layout():
    """Road 1 along x (z 0, x 0..100), road 2 along z from its middle (x 50, z 2..100, slow), a foot path."""
    data = MapData({1: _road(1, [(x, 0) for x in range(0, 101, 5)]),
                    2: _road(2, [(50, z) for z in range(2, 101, 5)], speed=2),
                    3: PathData(3, [Node(3, 1, (0.0, 0.0, 50.0)), Node(3, 2, (50.0, 0.0, 50.0))])})
    return data


class RoadsTest(unittest.TestCase):
    def test_route_over_a_crossing(self):
        network = roads.Roads([_layout()])
        # The foot path is no road.
        self.assertEqual(len(network.nodes), 21 + 20)
        way = network.route([0.0, 0.0, 0.0], [50.0, 0.0, 97.0], 5.0, 2.0, set(), set())
        self.assertIsNotNone(way)
        positions = [network.nodes[index] for index in way]
        self.assertEqual(positions[0][:3], [0.0, 0.0, 0.0])
        self.assertAlmostEqual(positions[-1][2], 97.0)
        # Over the crossing at x 50: along road 1, then road 2.
        self.assertTrue(all(pos[2] == 0.0 for pos in positions if pos[0] < 50.0))

    def test_blocked_crossing_no_route(self):
        network = roads.Roads([_layout()])
        way = network.route([0.0, 0.0, 0.0], [50.0, 0.0, 97.0], 5.0, 5.0, set(), set())
        blocked = network.near(way, [50.0, 0.0, 1.0])
        self.assertTrue(blocked)
        self.assertIsNone(network.route([0.0, 0.0, 0.0], [50.0, 0.0, 97.0], 5.0, 5.0, blocked, set()))

    def test_points_carry_the_speed_players_drove(self):
        network = roads.Roads([_layout()])
        way = network.route([0.0, 0.0, 0.0], [50.0, 0.0, 97.0], 5.0, 5.0, set(), set())
        points = network.points(way)
        self.assertEqual(points[0][3], 3)
        # On road 2 (slow) and up to SLOW_RANGE before it: speed 2.
        self.assertEqual(points[-1][3], 2)

    def test_add_vehicle_path(self):
        data = MapData({})
        index = roads.add_vehicle_path(data, [[0.0, 0.0, 0.0, 3], [4.0, 0.0, 0.0, 2]], ["base us", "a"])
        path = data.paths[index]
        self.assertEqual(path.vehicles, ["land"])
        self.assertEqual(path.objectives, ["base us", "a"])
        self.assertFalse(path.loops)
        self.assertEqual([node.input & 0xF for node in path.nodes], [3, 2])


class AutoroadsTest(unittest.TestCase):
    def _rush(self, own=None):
        """Rush on the roads of _layout: MCOMs at the ends of road 1 and road 2, a tank at the start of road 1."""
        layout = autoroads.Layout.__new__(autoroads.Layout)
        layout.name, layout.level, layout.mode, layout.refs = "L_RushLarge0", "L", "RushLarge0", []
        layout.meshes, layout.ground = [], autoroads.Ground({})
        layout.data = own or MapData({})
        layout.own = [list(node.pos) for path in layout.data.paths.values() for node in path.nodes]
        layout.spawns = [{"kind": "T90", "pos": [0.0, 0.0, 5.0], "team": 1}]
        layout.zones = {"mcom 1": [100.0, 0.0, 5.0], "mcom 2": [100.0, 0.0, -5.0],
                        "mcom 3": [55.0, 0.0, 97.0], "mcom 4": [45.0, 0.0, 97.0], "base us": [0.0, 0.0, 0.0]}
        layout.network = roads.Roads([_layout()])
        return layout

    def test_spawn_behind_something(self):
        layout = self._rush(_layout())
        layout.spawns = [{"kind": "T90", "pos": [50.0, 0.0, -20.0], "team": 1}, {"kind": "BMP2", "pos": [52.0, 0.0, -20.0], "team": 2},
                         {"kind": "BMP2", "pos": [20.0, 0.0, 5.0], "team": 2}]
        heights = {}
        layout.ground.areas = [True]
        layout.ground.height = lambda x, z, y: heights.get((round(x), round(z)), 0.0)
        self.assertEqual(autoroads.spawn_legs(layout), [])
        heights.update({(x, -10): 1.2 for x in range(40, 60)})  # A wall between the first two and the road
        legs = autoroads.spawn_legs(layout)
        self.assertEqual([(leg["kinds"], leg["to"][2]) for leg in legs], [(["T90"], 0.0)])
        self.assertIn(legs[0]["what"], [leg["what"] for leg in autoroads.plan(layout)[0]])
        layout.ground.height = lambda x, z, y: None  # Never measured
        self.assertEqual(len(autoroads.spawn_legs(layout)), 1)
        # Round the wall: not linked across it, where it starts 12 m from the road.
        _, links = layout.add([[50.0, 0.0, -12.0], [70.0, 0.0, -12.0], [70.0, 0.0, 0.0]], [], True)
        self.assertEqual(links, [(3, (1, 15))])

    @unittest.skipIf(importlib.util.find_spec("numpy") is None, "needs numpy")
    def test_shortcuts(self):
        from funbots_debug.census import shortcuts
        # Two roads 20 m apart, joined only at their far end 200 m away: from the spawn on one to the flag on the other.
        data = MapData({})
        roads.add_vehicle_path(data, [[4.0 * i, 0.0, 0.0, 3] for i in range(51)], [])
        roads.add_vehicle_path(data, [[4.0 * i, 0.0, 20.0, 3] for i in range(51)], [])
        data.paths[1].nodes[50].set_links([(2, 51)])
        data.paths[2].nodes[50].set_links([(1, 51)])
        layout = self._rush(data)
        layout.spawns = [{"kind": "T90", "pos": [40.0, 0.0, 0.0], "team": 1}]
        layout.zones = {"a": [0.0, 0.0, 60.0]}
        found = shortcuts.find(layout)
        self.assertEqual({found[0]["a"][0], found[0]["b"][0]}, {1, 2})
        self.assertGreater(found[0]["saves"], 200)

        driven = []

        def walk(server, points, **options):
            driven.append(points)
            return {"status": "dead" if len(driven) == 1 else "done"}
        with mock.patch.object(shortcuts.record, "walk", walk):
            paths = shortcuts.drive(None, layout, found[:1] * 2, lambda kind, near: {"id": 1}, log=lambda message: None)
        # Two kinds both ways, once more for the bot that died, and not the same one again.
        self.assertEqual(len(driven), 5)
        self.assertEqual(len(data.paths[paths[0]].nodes[0].links), 1)
        self.assertEqual(shortcuts.find(layout), [])
        # Something in between: none.
        layout = self._rush(_layout())
        layout.ground.blocked = lambda *options: True
        self.assertEqual(shortcuts.find(layout), [])

    def test_parked_vehicle_is_no_obstacle(self):
        class Server:
            def request(self, path):
                return {"vehicles": [{"id": 1, "name": "T90", "pos": [0.0, 0.0, 0.0]}, {"id": 2, "name": "BMP2", "pos": [2.0, 0.0, 8.0]}]}
        way = [[0.0, 0.0, 4.0 * i] for i in range(5)]
        self.assertEqual(autoroads._parked(Server(), way, {"id": 1}), "BMP2")
        self.assertIsNone(autoroads._parked(Server(), way[:1], {"id": 1}))
        self.assertIsNone(autoroads._parked(Server(), way, None))

    def test_rush_stage_by_stage(self):
        legs, notes = autoroads.plan(self._rush())
        self.assertEqual([leg["objectives"] for leg in legs], [["mcom 1", "mcom 2"], ["mcom 3", "mcom 4"]])
        self.assertLessEqual(autoroads.flat(legs[1]["from"], legs[0]["to"]), 6.0)
        self.assertEqual(notes, [])

    def test_only_what_is_missing(self):
        layout = self._rush(MapData({1: _road(1, [(x, 0) for x in range(0, 101, 5)])}))
        legs, _ = autoroads.plan(layout)
        self.assertEqual([leg["objectives"] for leg in legs], [["mcom 3", "mcom 4"]])
        self.assertEqual(autoroads.plan(layout, {"stage 2"})[0], [])

    def test_new_road_is_linked(self):
        layout = self._rush(MapData({1: _road(1, [(x, 0) for x in range(0, 101, 5)])}))
        index, links = layout.add([[100.0, 0.0, 3.0, 3], [100.0, 0.0, 50.0, 3]], ["mcom 3", "mcom 4"])
        self.assertEqual(links, [(1, (1, 21))])
        self.assertEqual(layout.data.paths[1].nodes[-1].links, [(index, 1)])

    def test_following_stages_get_a_link(self):
        first, second = _road(1, [(x, 0) for x in range(0, 101, 5)]), _road(2, [(50, z) for z in range(2, 101, 5)])
        third = _road(3, [(x, 40) for x in range(80, 201, 5)])
        first.nodes[0].data["Objectives"] = ["mcom 1", "mcom 2"]
        second.nodes[0].data["Objectives"] = ["mcom 3", "mcom 4"]
        third.nodes[0].data["Objectives"] = ["mcom 1", "mcom 2"]
        data = MapData({1: first, 2: second, 3: third})
        added, waiting = autoroads.link_stages(data)
        self.assertEqual(added, [((1, 11), (2, 1))])
        # 30 m from the road of stage 2, 40 m from the one of its own stage: no way on.
        self.assertEqual(waiting, [3])
        self.assertEqual(autoroads.link_stages(data)[0], [])
        layout = self._rush(data)
        join = [leg for leg in autoroads.plan(layout)[0] if leg.get("exact")]
        self.assertEqual([(leg["from"][0], leg["to"][0]) for leg in join], [(80.0, 50.0)])

    def test_crossing_roads_get_links(self):
        # Road 2 crosses road 1 at x 50, road 3 runs along road 1, road 4 crosses it on a bridge.
        paths = {1: [[4.0 * i, 0.0, 0.0] for i in range(26)], 2: [[50.0, 0.0, 4.0 * i - 40.0] for i in range(21)],
                 3: [[4.0 * i, 0.0, 3.0] for i in range(26)], 4: [[80.0, 8.0, 4.0 * i - 40.0] for i in range(21)]}
        data = MapData({})
        for points in paths.values():
            roads.add_vehicle_path(data, [[*point, 3] for point in points], ["a"])
        added = autoroads.link_crossings(data)
        pairs = {(start[0], end[0]) for start, end in added}
        self.assertEqual({index for pair in pairs for index in pair}, {1, 2, 3})
        # Side by side for 100 m: one link, not one per waypoint.
        self.assertEqual(len(added), 2)
        for (path, point), (other, goal) in added:
            self.assertIn((other, goal), [tuple(link[:2]) for link in data.paths[path].nodes[point - 1].links])
            self.assertIn((path, point), [tuple(link[:2]) for link in data.paths[other].nodes[goal - 1].links])
        self.assertEqual(autoroads.link_crossings(data), [])

    def test_failed_drive_ends(self):
        layout = self._rush()
        server = object()
        calls = []
        original = roads.drive_route
        roads.drive_route = lambda *args, **more: calls.append(args[4]) or (None, None)
        try:
            driven = autoroads.drive(server, layout, lambda name, near: None, log=lambda message: None)
        finally:
            roads.drive_route = original
        self.assertEqual([leg["path"] for leg in driven], [None, None])
        self.assertEqual(calls, [1, 2, 1, 2])


if __name__ == "__main__":
    unittest.main()
