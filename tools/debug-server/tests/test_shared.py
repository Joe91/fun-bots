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


class LostGround(unittest.TestCase):
    def test_points_without_a_way_nearby(self):
        before = {"points": [[0, 0, 0], [6, 0, 0], [12, 0, 0], [30, 0, 0], [30, 5, 0]],
                  "edges": [[0, 1, 6, []], [1, 2, 6, []], [2, 3, 18, []]]}
        after = {"points": [[0, 0, 1], [13, 0, 1], [30, 4, 1]], "edges": [[0, 1, 13, []]]}
        # 30 m away: no way there, its neighbour comes along. The last one had no connection before either.
        self.assertEqual(shared.lost_ground(before, after), [[12, 0, 0], [30, 0, 0]])
        self.assertEqual(shared.lost_ground(before, before), [])


if __name__ == "__main__":
    unittest.main()
