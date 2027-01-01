"""python -m unittest discover -s tests (from tools/debug-server)"""

from __future__ import annotations

import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from funbots_debug.census import navzones, shared  # noqa: E402
from test_census import _rooms_area  # noqa: E402

NAVZONES_LUA = Path(__file__).resolve().parents[3] / "ext" / "Server" / "NavZones.lua"


def _census(mode: str, points: list, area: dict | None = None) -> dict:
    return {"paths": f"MP_001_{mode}", "mode": mode, "areas": [area or _rooms_area(True)], "entities": {},
            "nodes": {"1": {"points": points, "vehicles": [], "objectives": ["a"]}}}


def _nodes(census: dict) -> dict:
    return {int(path): entry for path, entry in census["nodes"].items()}


def lua(value) -> str:
    if isinstance(value, dict):
        return "{" + ",".join(f"[{json.dumps(key)}]={lua(item)}" for key, item in value.items() if item is not None) + "}"
    if isinstance(value, (list, tuple)):
        return "{" + ",".join(map(lua, value)) + "}"
    return json.dumps(value)


def expand_in_lua(base: dict, section: dict) -> dict:
    """The mesh as NavZones.lua puts it together (_Expand)."""
    source = NAVZONES_LUA.read_text(encoding="utf-8")
    code = source[source.index("local function _EachOf"):source.index("---After the waypoints of the level are loaded.")]
    dump = """
local function dump(v)
    if type(v) ~= 'table' then return type(v) == 'string' and string.format('%q', v) or tostring(v) end
    local out = {}
    if #v > 0 or next(v) == nil then for i = 1, #v do out[i] = dump(v[i]) end return '[' .. table.concat(out, ',') .. ']' end
    for k, x in pairs(v) do out[#out + 1] = string.format('%q', k) .. ':' .. dump(x) end
    return '{' .. table.concat(out, ',') .. '}'
end
"""
    with tempfile.TemporaryDirectory() as folder:
        file = Path(folder) / "expand.lua"
        file.write_text(f"NavZoneFlags = {{ InZone = {navzones.IN_ZONE} }}\nlocal base = {lua(base)}\nlocal section = {lua(section)}\n{code}\n{dump}\n"
                        "print(dump(_Expand(base, section)))", encoding="utf-8")
        return json.loads(subprocess.run([shutil.which("lua"), str(file)], capture_output=True, text=True,
                                         check=True).stdout)


def in_game(data: dict) -> dict:
    """What the mod reads of a whole mesh."""
    def network(part: dict) -> dict:
        points = [[*point[:6], point[6] if len(point) > 6 else 0] for point in part["points"]]
        return {"points": points, "edges": part["edges"], "attach": part["attach"], "widths": part.get("widths")}

    return {"mesh": network(data), "vehicle": network(data["vehicle"]) if data.get("vehicle") else None,
            "zones": [[zone["name"], zone["inside"], zone.get("vehicleInside") or []] for zone in data["zones"]],
            "rooms": data.get("rooms")}


class SharedTest(unittest.TestCase):
    def setUp(self):
        # Two modes on the same ground: one walks through the rooms, the other one only knows a part of the area.
        conquest = _census("ConquestSmall0", [[2.5, 0.0, 5.0], [12.5, 0.0, 5.0]])
        rush = _census("RushLarge0", [[2.5, 0.0, 5.0], [2.5, 0.0, 7.0]])
        self.censuses = {census["paths"]: census for census in (conquest, rush)}
        self.shared = shared.Shared("MP_001", {name: (census, _nodes(census)) for name, census in self.censuses.items()})
        self.base = self.shared.base()

    def _mesh(self, name: str) -> dict:
        census = self.censuses[name]
        data = navzones.build(census, attach=_nodes(census), shared=self.shared.part(name))
        return dict(data, base="MP_001")

    def test_section_and_shared_part_are_the_whole_mesh(self):
        for name in self.censuses:
            data = self._mesh(name)
            self.assertTrue(data["points"], name)
            section = shared.pack(self.base, data)
            whole = shared.unpack(self.base, section)
            self.assertEqual(len(whole["points"]), len(data["points"]))
            self.assertEqual(sorted(map(json.dumps, whole["points"])), sorted(map(json.dumps, data["points"])))
            self.assertEqual(shared.pack(self.base, whole), section)

    def test_points_are_those_of_the_shared_part(self):
        places = {tuple(point[:3]) for point in self.base["points"]}
        for name in self.censuses:
            self.assertTrue({tuple(point[:3]) for point in self._mesh(name)["points"]} <= places)

    def test_left_out_connection_stays_left_out(self):
        data = shared.unpack(self.base, shared.pack(self.base, self._mesh("MP_001_ConquestSmall0")))
        digits = shared._digits(data["edges"], data["widths"])
        gone = data["edges"].pop(0)
        data["widths"] = "".join(digits[1:])
        again = shared.unpack(self.base, shared.pack(self.base, data))
        self.assertNotIn(gone[:2], [edge[:2] for edge in again["edges"]])
        self.assertEqual(again["edges"], data["edges"])
        self.assertEqual(again["widths"], data["widths"])

    def test_other_version_of_the_shared_part(self):
        section = shared.pack(self.base, self._mesh("MP_001_RushLarge0"))
        with self.assertRaises(ValueError):
            shared.unpack(dict(self.base, id="other"), section)

    def test_proven_way_is_kept_where_the_mesh_has_none(self):
        name = "MP_001_ConquestSmall0"
        ground = self.shared.part(name).soldier
        pos = [navzones._round(self.shared.grid.pos(key)) for key in ground.points]
        # The rays found every connection between the two halves blocked.
        middle = sum(entry[0] for entry in pos) / len(pos)
        crossing = [edge for edge in ground.edges if (pos[edge[0]][0] < middle) != (pos[edge[1]][0] < middle)]
        self.assertTrue(crossing)
        checks = {"blockedEdges": [pos[edge[0]] + pos[edge[1]] for edge in crossing]}
        known = {frozenset(edge[:2]) for edge in ground.edges}
        a, b = next((a, b) for a in range(len(pos)) for b in range(len(pos))
                    if pos[a][0] < middle <= pos[b][0] and frozenset((a, b)) not in known)
        self.assertEqual(self.shared.part(name, checks).soldier.edges, ground.edges)
        self.shared.ways = {name: [[pos[a], [middle, 0.0, 5.0], pos[b]]]}
        self.assertIn([a, b], [edge[:2] for edge in self.shared.part(name, checks).soldier.edges])
        self.assertEqual(self.shared.used_ways[name], self.shared.ways[name])
        # Not without need, and not where bots got stuck on it.
        self.assertEqual(self.shared.part(name).soldier.edges, ground.edges)
        checks["blockedEdges"].append(pos[a] + pos[b])
        self.assertEqual(self.shared.part(name, checks).soldier.edges, ground.edges)

    def test_room_only_a_walked_way_leads_into(self):
        # No door: nothing leads into the room behind the wall, until a line says the bots get through there.
        census = _census("ConquestSmall0", [[2.5, 0.0, 5.0], [4.5, 0.0, 5.0]],
                         dict(_rooms_area(False), center=[4.0, 0.0, 5.0]))
        name = census["paths"]
        way = [[8.0, 0.0, 5.0], [9.5, 0.0, 5.0], [10.5, 0.0, 5.0], [12.0, 0.0, 5.0]]
        behind = []
        for walked in (None, [way]):
            built = shared.Shared("MP_001", {name: (census, _nodes(census))}, walked=walked)
            behind.append(sum(built.grid.pos(key)[0] > 10.0 for key in built.part(name).soldier.points))
        self.assertEqual(behind[0], 0)
        self.assertGreater(behind[1], 0)

    def test_way_down_a_ledge_is_ground_of_the_mode(self):
        view = self.shared.views["MP_001_ConquestSmall0"]
        keys = sorted(view.own)[:1]
        x, y, z = self.shared.grid.pos(keys[0])
        self.shared.grid.by_cell = {cell: [("low", cell)] if cell != self.shared.grid.cell_of(x, z) else ["top"]
                                    for cell in {self.shared.grid.cell_of(x + step / 4, z) for step in range(0, 25)}}
        self.shared.grid.surfaces = {"top": [2.0], **{("low", cell): [0.0] for cell in self.shared.grid.by_cell}}
        self.shared.grid.pos = lambda key: {"top": (x, 2.0, z), "end": (x + 6, 0.0, z)}[key]
        own = set(self.shared.grid.surfaces)
        self.assertTrue(self.shared._walkable(view, [0, 1, 6, []], ["top", "end"], own))
        gone = own - {("low", self.shared.grid.cell_of(x + 3, z))}
        self.assertFalse(self.shared._walkable(view, [0, 1, 6, []], ["top", "end"], gone))

    def test_files(self):
        with tempfile.TemporaryDirectory() as name:
            folder = Path(name)
            shared.base_file(folder, "MP_001").parent.mkdir()
            navzones.save(self.base, shared.base_file(folder, "MP_001"))
            file = folder / "MP_001_RushLarge0.json"
            shared.save(self._mesh("MP_001_RushLarge0"), file)
            self.assertTrue(shared.is_section(file))
            data = shared.load(file)
            self.assertEqual(set(shared.rows("MP_001_RushLarge0", data, folder)),
                             {"MP_001_RushLarge0_navzones", "MP_001_navzones"})

    @unittest.skipUnless(shutil.which("lua"), "no lua")
    def test_the_mod_puts_it_together_the_same_way(self):
        for name in self.censuses:
            section = shared.pack(self.base, self._mesh(name))
            self.assertEqual(json.loads(json.dumps(in_game(expand_in_lua(self.base, section)))),
                             in_game(shared.unpack(self.base, section)))


class SharedAnchors(unittest.TestCase):
    """Points on the paths of several modes, on a flat floor of 20 x 10 m with walls around it."""

    def setUp(self):
        floor = [0.0, 1.0, 0, -1]
        self.grid = navzones._Merged([{"x0": 0.0, "z0": 0.0, "step": 0.5, "columns": 41, "rows": 21, "layers": 1, "center": [10, 0, 5],
                                       "radius": 12, "cells": [[list(floor) for _ in range(41)] for _ in range(21)]}], [1])
        self.surfaces = set(self.grid.surfaces)
        self.clearance = navzones._clearance(self.grid)

    def _anchors(self, z: float, known: list | None) -> list:
        walked = [(1, number + 1, [x, 0.0, z], self.grid.by_cell[self.grid.cell_of(x, z)][0])
                  for number, x in enumerate(range(2, 19))]
        return navzones._anchors(self.grid, self.surfaces, self.clearance, walked, navzones.SOLDIER, known)

    def test_path_of_another_mode_beside_it_shares_the_points(self):
        first, _, _ = self._anchors(3.0, [])
        points, visits, stops = self._anchors(6.0, first)
        self.assertEqual(points, first)
        self.assertEqual([index for _, index in stops[1]], list(range(len(first))))
        self.assertEqual(visits, [1] * len(first))

    def test_path_farther_away_gets_its_own(self):
        first, _, _ = self._anchors(3.0, [])
        self.assertGreater(len(self._anchors(8.0, first)[0]), len(first))

    def test_new_points_keep_off_the_wall(self):
        beside = [self.grid.pos(key)[2] for key in self._anchors(0.5, None)[0]]
        shared_points = self._anchors(0.5, [])[0]
        self.assertEqual(set(beside), {0.5})
        self.assertGreater(min(self.clearance[key] for key in shared_points), min(self.clearance[key] for key in self._anchors(0.5, None)[0]))
        self.assertTrue(all(self.grid.pos(key)[2] <= 0.5 + navzones.ANCHOR_SHIFT for key in shared_points))


class LostGround(unittest.TestCase):
    def test_way_within_a_limit(self):
        links = {0: {1: 5.0, 2: 1.0}, 1: {0: 5.0, 2: 2.0}, 2: {0: 1.0, 1: 2.0}, 3: {}}
        self.assertTrue(shared._within(links, 0, 1, 3.0))
        self.assertFalse(shared._within(links, 0, 1, 2.9))
        self.assertFalse(shared._within(links, 0, 3, 99.0))

    def test_points_without_a_way_nearby(self):
        before = {"points": [[0, 0, 0], [6, 0, 0], [12, 0, 0], [30, 0, 0], [30, 5, 0]],
                  "edges": [[0, 1, 6, []], [1, 2, 6, []], [2, 3, 18, []]]}
        after = {"points": [[0, 0, 1], [13, 0, 1], [30, 4, 1]], "edges": [[0, 1, 13, []]]}
        # 30 m away: no way there, its neighbour comes along. The last one had no connection before either.
        self.assertEqual(shared.lost_ground(before, after), [[12, 0, 0], [30, 0, 0]])
        self.assertEqual(shared.lost_ground(before, before), [])



class ObstacleTest(unittest.TestCase):
    def test_line_of_a_way(self):
        way = [[0, 0, 0], [10, 0, 0], [10, 0, 10]]
        self.assertTrue(shared.hits_obstacle(way, [[5, 0.1, 0.2]]))
        self.assertFalse(shared.hits_obstacle(way, [[5, 0.1, 1.0], [5, 3.0, 0.0]]))



class HopTest(unittest.TestCase):
    def test_jump_at_a_wall_that_led_nowhere(self):
        # Up to the wall, two jumps on the spot, back and on around it.
        way = [[0, 0, 0], [1, 0, 0], [2, 0, 0], [2.1, 0.7, 0], [2, 0, 0.1], [2.2, 0.6, 0], [1.9, 0, 0.1], [1, 0, 1], [1, 0, 3]]
        self.assertEqual(navzones._cut_hops(way, {3, 5}), ([way[0], way[1], way[2], way[7], way[8]], set()))

    def test_jump_over_a_thin_wall_stays(self):
        way = [[0, 0, 0], [1, 0, 0], [1.2, 1, 0], [1.5, 0, 0], [3, 0, 0]]
        self.assertEqual(navzones._cut_hops(way, {1}), (way, {1}))


if __name__ == "__main__":
    unittest.main()
