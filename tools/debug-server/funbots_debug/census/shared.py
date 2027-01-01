"""One mesh for all modes of a level: the ground is the same, only the objectives, the paths and the area differ.

The points and connections (with the free ground beside them) are made once, from the censuses of all modes together, and
saved in navzones/shared/<Level>.json. The mesh of a mode (navzones/<Level>_<Mode>.json) then only holds its section:
which of the points it uses, the connections it has in addition (along its recorded paths) or leaves out (blocked in this
mode), its junctions with the paths, and its zones. In mod.db the shared part is the table <Level>_navzones, the section
is in the table of the mode as before.

Everything else works on whole meshes: load() puts one together from both parts, save() takes it apart again, and
NavZones.lua does the same as load() when the level starts (_Expand). A mesh without "base" is saved as it is.

A mode only gets the ground its own census measured: the area it is played in, also where a wide mesh was no better.

    python -m funbots_debug.census shared MP_018 [--write] [--db ../../mod.db]
"""

from __future__ import annotations

import hashlib
import heapq
import json
import math
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path

from . import navzones as nz
from .report import SEA

VERSION = 3
FOLDER = "shared"
TILE = 40.0             # Metres: points of the same modes are sorted by such tiles, the sections are lists of runs then.
LOST_RANGE = 4.0          # Ground of the mesh from before is lost without a way of the new one this close...
LOST_HEIGHT = 2.0         # ...and on this height.
WAY_END = 6.0             # Metres from the end of a proven connection to a point of the mesh that takes it, at most.
SPAWN_SIGHT = 8.0        # Metres from a spawn to a point a straight line away, else it gets its own (_shut_spawns).
WAY_AROUND = 20.0         # Metres the way in the mesh of a mode may be longer than a proven connection between two points.
OBSTACLE_RADIUS = 0.45    # Metres around what a bot got stuck at that are no ground (fit.BODY, and some).
OBSTACLE_HEIGHT = 0.8     # Its y is the one of the feet of the bot.
IN_MODE_HEIGHT = 1.0    # The line of a connection may be this far above or below the ground of the mode.


# --- taking a mesh apart and putting it together -------------------------------------------------------------------------

def _runs(indices: list[int]) -> list[int]:
    """[3, 4, 5, 9] -> [3, 3, 9, 1]: start, count, start, count."""
    result: list[int] = []
    for index in indices:
        if result and result[-2] + result[-1] == index:
            result[-1] += 1
        else:
            result += [index, 1]
    return result


def _unrun(runs: list[int]) -> list[int]:
    return [index for start, count in zip(runs[::2], runs[1::2]) for index in range(start, start + count)]


def _digits(edges: list, widths: str | None) -> list[str] | None:
    """The digits of each connection, None if they don't belong to these connections (same test as NavZones.lua)."""
    if not widths or len(widths) != sum(2 * len(edge[3]) + 2 for edge in edges):
        return None
    result, start = [], 0
    for edge in edges:
        result.append(widths[start:start + 2 * len(edge[3]) + 2])
        start += 2 * len(edge[3]) + 2
    return result


def _pack_network(base: dict, data: dict) -> dict:
    index_of = {tuple(point[:3]): index for index, point in enumerate(base["points"])}
    where = [index_of[tuple(point[:3])] for point in data["points"]]
    section = {"points": _runs(sorted(where))}
    here = set(where)
    known = {(edge[0], edge[1]): number for number, edge in enumerate(base["edges"])}
    base_digits, digits = _digits(base["edges"], base.get("widths")), _digits(data["edges"], data.get("widths"))
    used, extra, extra_digits, other = set(), [], [], []
    for position, edge in enumerate(data["edges"]):
        a, b = where[edge[0]], where[edge[1]]
        number = known.get((a, b))
        if number is not None and len(edge) == 4 and list(edge[2:]) == list(base["edges"][number][2:]):
            used.add(number)
            if digits is not None and (base_digits is None or digits[position] != base_digits[number]):
                other += [number, digits[position]]
        else:
            extra.append([a, b, *edge[2:]])
            extra_digits.append(digits[position] if digits is not None else "")
    section["without"] = _runs([number for number, edge in enumerate(base["edges"])
                                if edge[0] in here and edge[1] in here and number not in used])
    section["edges"] = extra
    if digits is not None:
        section["widths"] = "".join(extra_digits)
        section["otherWidths"] = other
    section["attach"] = [[entry[0], entry[1], where[entry[2]], *entry[3:]] for entry in data.get("attach") or []]
    visits = [value for index, point in zip(where, data["points"]) if len(point) > 6 and point[6]
              for value in (index, point[6])]
    if any(len(point) > 6 for point in data["points"]):
        section["visits"] = visits
    if data.get("centered") is not None:
        section["centered"] = data["centered"]
    if data.get("stats"):
        section["stats"] = data["stats"]
    return section


def _unpack_network(base: dict, section: dict) -> dict:
    where = _unrun(section["points"])
    local = {index: number for number, index in enumerate(where)}
    visits = dict(zip((section.get("visits") or [])[::2], (section.get("visits") or [])[1::2]))
    points = [list(base["points"][index]) + ([visits.get(index, 0)] if "visits" in section else []) for index in where]
    without = set(_unrun(section["without"]))
    other = dict(zip((section.get("otherWidths") or [])[::2], (section.get("otherWidths") or [])[1::2]))
    base_digits = _digits(base["edges"], base.get("widths"))
    edges, digits = [], []
    for number, edge in enumerate(base["edges"]):
        if number in without or edge[0] not in local or edge[1] not in local:
            continue
        edges.append([local[edge[0]], local[edge[1]], *edge[2:]])
        digits.append(other.get(number) or (base_digits[number] if base_digits else ""))
    edges += [[local[edge[0]], local[edge[1]], *edge[2:]] for edge in section["edges"]]
    data = {"points": points, "edges": edges,
            "attach": [[entry[0], entry[1], local[entry[2]], *entry[3:]] for entry in section["attach"]]}
    if "widths" in section:
        data["widths"] = "".join(digits) + section["widths"]
    for key in ("centered", "stats"):
        if key in section:
            data[key] = section[key]
    return data


def _entries(data: dict, mapping, vehicle_mapping) -> tuple[list, list]:
    """The zones and areas with other indices of their points."""
    result = []
    for kind in ("zones", "areas"):
        entries = []
        for entry in data.get(kind) or []:
            entry = dict(entry, inside=mapping(entry["inside"]))
            if "vehicleInside" in entry:
                entry["vehicleInside"] = vehicle_mapping(entry["vehicleInside"])
            entries.append(entry)
        result.append(entries)
    return result[0], result[1]


def pack(base: dict, data: dict) -> dict:
    """The section of a whole mesh on the shared part."""
    section = {"version": VERSION, "map": data.get("map"), "base": base["map"], "id": base["id"],
               "spacing": data.get("spacing"), **_pack_network(base, data)}
    if data.get("vehicle"):
        section["vehicle"] = _pack_network(base["vehicle"], data["vehicle"])

    def shared_runs(network: dict, own: dict):
        index_of = {tuple(point[:3]): index for index, point in enumerate(network["points"])}
        return lambda inside: _runs(sorted(index_of[tuple(own["points"][index][:3])] for index in inside))

    section["zones"], section["areas"] = _entries(
        data, shared_runs(base, data), shared_runs(base["vehicle"], data["vehicle"]) if data.get("vehicle") else None)
    if data.get("rooms"):
        section["rooms"] = data["rooms"]
    return section


def unpack(base: dict, section: dict) -> dict:
    """The whole mesh of a mode (as navzones.build makes it), "base": where it came from, for save()."""
    if section["id"] != base["id"]:
        raise ValueError(f"{section.get('map')}: made for another version of the shared mesh {base['map']}")
    data = {"version": nz.VERSION, "map": section.get("map"), "spacing": section.get("spacing"),
            **_unpack_network(base, section)}
    if section.get("vehicle"):
        data["vehicle"] = _unpack_network(base["vehicle"], section["vehicle"])

    def own(runs: list[int]):
        local = {index: number for number, index in enumerate(_unrun(runs))}
        return lambda inside: [local[index] for index in _unrun(inside)]

    data["zones"], data["areas"] = _entries(section, own(section["points"]),
                                            own(section["vehicle"]["points"]) if section.get("vehicle") else None)
    for network, key in ((data, "inside"), (data.get("vehicle"), "vehicleInside")):
        for zone in data["zones"] if network else []:
            for index in zone[key]:
                network["points"][index][5] |= nz.IN_ZONE
    if section.get("rooms"):
        data["rooms"] = section["rooms"]
    if base.get("water") is not None:
        data["water"] = base["water"]
    data["base"] = section["base"]
    return data


def make_id(base: dict) -> str:
    return hashlib.sha1(json.dumps([base["points"], base["edges"], base["vehicle"]]).encode()).hexdigest()[:12]


def base_file(folder: Path, level: str) -> Path:
    return folder / FOLDER / f"{level}.json"


def load(file: Path) -> dict:
    """The whole mesh of navzones/<map>.json, whether it is one or a section."""
    data = json.loads(file.read_text(encoding="utf-8"))
    if data.get("version") != VERSION:
        return data
    return unpack(json.loads(base_file(file.parent, data["base"]).read_text(encoding="utf-8")), data)


def is_section(file: Path) -> bool:
    return file.is_file() and json.loads(file.read_text(encoding="utf-8")).get("version") == VERSION


def rows(name: str, data: dict, folder: Path | None) -> dict[str, dict]:
    """What goes into mod.db for the mesh of a mode: {table: content}, for a section the shared part as well."""
    if not data.get("base"):
        return {f"{name}_navzones": data}
    base = json.loads(base_file(folder, data["base"]).read_text(encoding="utf-8"))
    section = data if data.get("version") == VERSION else pack(base, data)
    return {f"{name}_navzones": section, f"{base['map']}_navzones": base}


def save(data: dict, file: Path) -> None:
    """The mesh as it came: a section goes back onto its shared part."""
    if data.get("base"):
        data = pack(json.loads(base_file(file.parent, data["base"]).read_text(encoding="utf-8")), data)
    nz.save(data, file)


# --- making the shared part ----------------------------------------------------------------------------------------------

@dataclass
class Part:
    """What a mode has of the shared mesh, for navzones.build(shared=...)."""

    grid: "_View"
    clearance: dict
    surfaces: set
    soldier: nz._Ground
    vehicle: nz._Ground | None


class _View:
    """The common grid as one mode sees it: its own areas and surfaces."""

    def __init__(self, grid: nz._Merged, areas: list[dict], surfaces: set) -> None:
        self.step, self.x0, self.z0 = grid.step, grid.x0, grid.z0
        self.surfaces, self.links, self.by_cell = grid.surfaces, grid.links, grid.by_cell
        self.pos, self.cell_of, self.distance = grid.pos, grid.cell_of, grid.distance
        self.areas, self.own = areas, surfaces

    def covers(self, pos) -> bool:
        return any(nz.area_covers(area, pos) for area in self.areas)

    def surface_at(self, pos, height: float = nz.ATTACH_HEIGHT):
        found = [(abs(self.surfaces[key][0] - pos[1]), key) for key in self.by_cell.get(self.cell_of(pos[0], pos[2]), [])
                 if key in self.own]
        best = min(found, default=None)
        return best[1] if best is not None and best[0] <= height else None


class _Mode:
    def __init__(self, name: str, census: dict, attach: dict | None, bit: int) -> None:
        self.name, self.census, self.bit = name, census, bit
        self.areas = [area for area in census.get("areas") or [] if area.get("cells")]
        self.nodes = nz._Nodes(census)
        self.attach = nz._Nodes({"nodes": attach}) if attach is not None else None
        self.arena = nz.is_arena(self.areas)


def put_obstacles(grid: nz._Merged, obstacles: list) -> int:
    """Takes the ground right at each obstacle out of the grid: the connections lead around it, through the same door if
    there is room. Returns the number of cells."""
    reach = math.ceil(OBSTACLE_RADIUS / grid.step)
    gone = set()
    for x, y, z in obstacles:
        row, column = grid.cell_of(x, z)
        for i in range(-reach, reach + 1):
            for j in range(-reach, reach + 1):
                for key in grid.by_cell.get((row + i, column + j), ()):
                    here = grid.pos(key)
                    if abs(here[1] - y) <= OBSTACLE_HEIGHT and math.hypot(here[0] - x, here[2] - z) <= OBSTACLE_RADIUS:
                        gone.add(key)
    for key in gone:
        for other in grid.links.pop(key, ()):
            if other in grid.links:
                grid.links[other] = [link for link in grid.links[other] if link != key]
        grid.by_cell[key[0], key[1]] = [other for other in grid.by_cell[key[0], key[1]] if other != key]
        del grid.surfaces[key]
        grid.groups.pop(key, None)
    for key, links in grid.links.items():
        if any(link in gone for link in links):
            grid.links[key] = [link for link in links if link not in gone]
    if gone and getattr(grid, "closed", None):
        grid.closed = [pair for pair in grid.closed if not gone & set(pair)]
    return len(gone)


def hits_obstacle(way: list, obstacles: list) -> bool:
    """Whether the line of a proven way leads right through an obstacle."""
    for (x1, y1, z1, *_), (x2, y2, z2, *_) in zip(way, way[1:]):
        square = (x2 - x1) ** 2 + (z2 - z1) ** 2
        for x, y, z in obstacles:
            share = max(0.0, min(1.0, ((x - x1) * (x2 - x1) + (z - z1) * (z2 - z1)) / square)) if square else 0.0
            if math.hypot(x1 + (x2 - x1) * share - x, z1 + (z2 - z1) * share - z) <= OBSTACLE_RADIUS \
                    and abs(y1 + (y2 - y1) * share - y) <= OBSTACLE_HEIGHT:
                return True
    return False


def lost_ground(before: dict, after: dict) -> list[list[float]]:
    """The points of the mesh from before (whole, load()) the new one has no way close to, with their neighbours. The rays
    of the game found the connections there free; between points a metre or two beside they may hit a railing (MP_018
    Rush: the way back up to the first base was gone)."""
    near: dict[tuple[int, int], list] = defaultdict(list)
    for edge in after["edges"]:
        way = [after["points"][edge[0]][:3], *edge[3], after["points"][edge[1]][:3]]
        for a, b in zip(way, way[1:]):
            count = max(1, math.ceil(math.dist(a, b)))
            for number in range(count + 1):
                pos = [a[i] + (b[i] - a[i]) * number / count for i in range(3)]
                near[(math.floor(pos[0] / LOST_RANGE), math.floor(pos[2] / LOST_RANGE))].append(pos)
    neighbours: dict[int, set] = defaultdict(set)
    for edge in before["edges"]:
        neighbours[edge[0]].add(edge[1])
        neighbours[edge[1]].add(edge[0])
    lost = set()
    for index in neighbours:
        x, y, z = before["points"][index][:3]
        row, column = math.floor(x / LOST_RANGE), math.floor(z / LOST_RANGE)
        if not any(math.hypot(x - pos[0], z - pos[2]) < LOST_RANGE and abs(y - pos[1]) < LOST_HEIGHT
                   for i in (-1, 0, 1) for j in (-1, 0, 1) for pos in near[(row + i, column + j)]):
            lost |= {index} | neighbours[index]
    return [list(before["points"][index][:3]) for index in sorted(lost)]


def _within(links: dict[int, dict[int, float]], start: int, goal: int, limit: float) -> bool:
    """Whether the way over the connections is at most this long."""
    cost, heap = {start: 0.0}, [(0.0, start)]
    while heap:
        current, index = heapq.heappop(heap)
        if index == goal:
            return True
        if current > cost[index]:
            continue
        for other, length in links[index].items():
            if current + length <= limit and current + length < cost.get(other, math.inf):
                cost[other] = current + length
                heapq.heappush(heap, (current + length, other))
    return False


def mesh_ways(data: dict) -> list[list[list[float]]]:
    """The connections of a whole mesh as lines: [end, corners.., end]."""
    return [[list(data["points"][edge[0]][:3]), *edge[3], list(data["points"][edge[1]][:3])] for edge in data["edges"]]


class Shared:
    """The mesh of a level from the censuses of its modes: {name of the mode's mesh: (census, waypoints to attach)}."""

    def __init__(self, level: str, modes: dict[str, tuple[dict, dict | None]], keep_corners: list | None = None,
                 proven: dict[str, list] | None = None, grid: nz._Merged | None = None, ways: dict[str, list] | None = None,
                 obstacles: list | None = None, walked: list | None = None) -> None:
        """proven: positions per mode that get a point as they are (lost_ground). grid: the ground of all modes measured
        at once (level.Ground), else the censuses of the modes on one lattice. ways: proven connections per mode
        (mesh_ways), taken where the mesh of the mode has no way or a long one around; the ones in use are in used_ways.
        obstacles: where bots got stuck at something the census missed (put_obstacles). walked: lines right past them the
        bots walked every time (tour.walked_ways): like the proven ones, of all modes."""
        self.level = level
        self.keep_corners = keep_corners
        self.proven = proven or {}
        self.ways = ways or {}
        self.used_ways: dict[str, list] = {}
        self.modes = {name: _Mode(name, census, attach, 1 << number)
                      for number, (name, (census, attach)) in enumerate(sorted(modes.items()))}
        areas = [(area, mode.bit) for mode in self.modes.values() for area in mode.areas]
        self.grid = grid or nz._Merged([area for area, _ in areas], [bit for _, bit in areas])
        if obstacles:
            put_obstacles(self.grid, obstacles)
            self.ways = {name: [way for way in found if not hits_obstacle(way, obstacles)] for name, found in self.ways.items()}
        # Where these lines begin and end: also in a room nothing else leads into, behind a front the bots break.
        self.walked_ends = [line[index] for line in walked or [] for index in (0, -1)]
        if walked:
            self.ways = {name: self.ways.get(name, []) + walked for name in self.modes}
        self.clearance = nz._clearance(self.grid)
        self.walls = self._closed_gaps()
        self.views = {}
        for mode in self.modes.values():
            surfaces = {key for key, groups in self.grid.groups.items() if groups & mode.bit}
            self.views[mode.name] = _View(self.grid, mode.areas, surfaces)
        self.kept: dict[str, list[set]] = {}
        for mode in self.modes.values():
            view = self.views[mode.name]
            attached = None if mode.attach is None else (
                nz._walked(view, mode.attach, mode.attach.foot, nz.ATTACH_HEIGHT)
                + nz._walked(view, mode.attach, nz._roads(mode.attach), nz.ROAD_ATTACH_HEIGHT), mode.attach)
            self.kept[mode.name] = nz._kept(
                view, view.own, nz._walked(view, mode.nodes, mode.nodes.foot, nz.ATTACH_HEIGHT), mode.nodes, nz.SOLDIER, True,
                attached, nz.spawn_positions(mode.census) + nz.objective_seeds(mode.census) + self.walked_ends)
        self.soldier = self._ground(self.kept, nz.SOLDIER, keep_corners, True)
        kept = {}
        for mode in self.modes.values():
            land = nz._land(mode.nodes)
            view = self.views[mode.name]
            if land:
                kept[mode.name] = nz._kept(view, nz.vehicle_surfaces(self.grid, self.clearance, view.own),
                                           nz._walked(view, mode.nodes, land, 3.0), mode.nodes, nz.VEHICLE, False, None, None)
        self.vehicle_kept = kept
        self.vehicle = self._ground(kept, nz.VEHICLE, None, False)
        # Points and connections stand (what the check found holds): what the modes add leads around the closed gaps.
        closed = getattr(self.grid, "closed", ())
        if closed:
            links = self.grid.links.copy()
            for first, second in closed:
                links[first] = [key for key in links[first] if key != second]
                links[second] = [key for key in links[second] if key != first]
            for view in self.views.values():
                view.links = links

    def _ground(self, kept: dict[str, list[set]], profile: nz.Profile, keep_corners: list | None, anchors: bool
                ) -> nz._Ground:
        """The points and connections on the ground of all modes. The points right on the recorded paths of the modes with
        an open mesh come first, each mode takes the ones of the others where it can."""
        own = {name: set().union(*parts) if parts else set() for name, parts in kept.items()}
        surfaces = set().union(*own.values()) if own else set()
        first: list = []
        stops, visits = {}, {}
        for mode in self.modes.values():
            if anchors and mode.arena:
                view = self.views[mode.name]
                walked, _ = nz._split_before(nz._walked(view, mode.nodes, mode.nodes.foot, nz.ATTACH_HEIGHT))
                first, visits[mode.name], stops[mode.name] = nz._anchors(view, own[mode.name], self.clearance, walked, profile,
                                                                          first)
        if anchors:
            first = self._path_ends(own, first)
        parts = nz._components(self.grid, surfaces)
        points = nz._place_points(self.grid, surfaces, self.clearance, parts, profile, first)
        shut = self._shut_spawns(own, points) if anchors else []
        if shut:
            points = nz._place_points(self.grid, surfaces, self.clearance, parts, profile, first + shut)
        # Sorted by the modes that have them, then by place: the section of a mode is a few runs.
        masks = [sum(self.modes[name].bit for name, ground in own.items() if key in ground) for key in points]

        def place(index: int) -> tuple:
            x, _, z = self.grid.pos(points[index])
            return masks[index], math.floor(x / TILE), math.floor(z / TILE), index

        order = sorted(range(len(points)), key=place)
        new = {old: number for number, old in enumerate(order)}
        points = [points[index] for index in order]
        self.stops = getattr(self, "stops", {})
        self.visits = getattr(self, "visits", {})
        for name in stops:
            self.stops[name] = {path: [(point, new[index]) for point, index in entries]
                                for path, entries in stops[name].items()}
            self.visits[name] = {new[index]: count for index, count in enumerate(visits[name]) if count}
        owner, distance = nz._regions(self.grid, points, self.clearance, surfaces, profile)
        edges, centered = nz._connect(self.grid, self.clearance, surfaces, points, owner, profile, keep_corners)
        return nz._Ground(surfaces, len(parts), points, owner, distance, edges, centered, [], {})

    def _shut_spawns(self, own: dict[str, set], points: list) -> list:
        """The spawns no point is a straight line away from: a point there as well. A bot goes straight to the closest
        one, against the pane beside the door of the room (XP2_Skybar: 41 of 58 times stuck in three rounds)."""
        near: dict[tuple[int, int], list] = defaultdict(list)
        for key in points:
            x, _, z = self.grid.pos(key)
            near[math.floor(x / SPAWN_SIGHT), math.floor(z / SPAWN_SIGHT)].append(key)
        result: list = []
        for mode in self.modes.values():
            for pos in nz.spawn_positions(mode.census):
                key = self.views[mode.name].surface_at(pos)
                if key is None or key not in own[mode.name]:
                    continue
                here = self.grid.pos(key)
                row, column = math.floor(here[0] / SPAWN_SIGHT), math.floor(here[2] / SPAWN_SIGHT)
                others = [other for i in (-1, 0, 1) for j in (-1, 0, 1) for other in near[row + i, column + j]]
                if any(math.dist(here, self.grid.pos(other)) <= SPAWN_SIGHT and (key == other or nz._straight(
                        self.grid, self.clearance, key, other, nz.SOLDIER, own[mode.name])) for other in others + result):
                    continue
                result.append(nz._roomier(self.grid, own[mode.name], self.clearance, key))
        return result

    def _path_ends(self, own: dict[str, set], first: list) -> list:
        """Also a point where each trimmed foot path begins and ends. The path is there because the mesh doesn't lead on:
        a point a few metres away can be on the other side (MP_018 Squad Rush: a spawn was cut off), one a straight line away
        isn't. And the proven points
        of the mesh from before where this one lost ground."""
        result = list(first)
        near: dict[tuple[int, int], list] = defaultdict(list)

        def cell(pos) -> tuple[int, int]:
            return math.floor(pos[0] / nz.ANCHOR_SHARE), math.floor(pos[2] / nz.ANCHOR_SHARE)

        def taken(key, there, ground: set) -> bool:
            """Whether a point is as good: right there, or a straight line away."""
            row, column = cell(there)
            for i in (-1, 0, 1):
                for j in (-1, 0, 1):
                    for other in near[(row + i, column + j)]:
                        away = math.dist(there, self.grid.pos(other))
                        if away < nz.ANCHOR_SAME or (away <= nz.ANCHOR_SHARE and other in ground and nz._straight(
                                self.grid, self.clearance, key, other, nz.SOLDIER, ground)):
                            return True
            return False

        for key in result:
            near[cell(self.grid.pos(key))].append(key)
        for mode in self.modes.values():
            ends = [mode.attach.paths[path]["points"][index] for path in sorted(mode.attach.foot) for index in (0, -1)] \
                if mode.attach is not None else []
            for pos in ends + self.proven.get(mode.name, []) + self.walked_ends:
                key = self.views[mode.name].surface_at(pos)
                if key is None or key not in own[mode.name]:
                    continue
                if taken(key, self.grid.pos(key), own[mode.name]):
                    continue
                key = nz._roomier(self.grid, own[mode.name], self.clearance, key)
                near[cell(self.grid.pos(key))].append(key)
                result.append(key)
        return result

    def base(self) -> dict:
        """The shared part as it is saved."""
        def network(ground: nz._Ground, cover: bool) -> dict:
            entries = []
            for key in ground.points:
                x, y, z = self.grid.pos(key)
                headroom = self.grid.surfaces[key][3]
                flags = (nz.INDOOR if key[2] > 0 and headroom >= 0 else 0) \
                    | (nz.CROUCH if 0 <= headroom < nz.CROUCH_HEADROOM else 0)
                entries.append([round(x, 2), round(y, 2), round(z, 2), round(self.clearance.get(key, 0.0), 1),
                                nz._cover(self.grid, key) if cover else 0, flags])
            return {"points": entries, "edges": ground.edges}

        data = {"version": VERSION, "map": self.level, "spacing": nz.SPACING, **network(self.soldier, True)}
        data["widths"] = nz._widths(self.grid, self.clearance, data["points"], data["edges"])
        data["vehicle"] = network(self.vehicle, False)
        data["id"] = make_id(data)
        if self.level in SEA:
            data["water"] = SEA[self.level]
        return data

    def _closed_gaps(self) -> dict[tuple[int, int], list[tuple]]:
        """The gaps in walls no mode has (level.Ground), as bits of wall: the two ends and the height, by tile."""
        result: dict[tuple[int, int], list[tuple]] = defaultdict(list)
        for first, second in getattr(self.grid, "closed", ()):
            (ax, ay, az), (bx, by, bz) = self.grid.pos(first), self.grid.pos(second)
            x, z, half_x, half_z = (ax + bx) / 2, (az + bz) / 2, (bz - az) / 2, (bx - ax) / 2
            wall = (x - half_x, z - half_z, x + half_x, z + half_z, (ay + by) / 2)
            for tile in {(math.floor(px / TILE), math.floor(pz / TILE)) for px, pz in (wall[:2], wall[2:4])}:
                result[tile].append(wall)
        return result

    def _through_wall(self, a, b) -> bool:
        """Whether the straight line crosses one of the closed gaps."""
        def side(px, pz, qx, qz, x, z) -> float:
            return (qx - px) * (z - pz) - (qz - pz) * (x - px)

        for i in range(math.floor(min(a[0], b[0]) / TILE), math.floor(max(a[0], b[0]) / TILE) + 1):
            for j in range(math.floor(min(a[2], b[2]) / TILE), math.floor(max(a[2], b[2]) / TILE) + 1):
                for x, z, other_x, other_z, y in self.walls.get((i, j), ()):
                    if min(a[1], b[1]) - IN_MODE_HEIGHT <= y <= max(a[1], b[1]) + IN_MODE_HEIGHT \
                            and side(a[0], a[2], b[0], b[2], x, z) * side(a[0], a[2], b[0], b[2], other_x, other_z) <= 0 \
                            and side(x, z, other_x, other_z, a[0], a[2]) * side(x, z, other_x, other_z, b[0], b[2]) < 0:
                        return True
        return False

    def _walkable(self, view: _View, edge: list, points: list, surfaces: set) -> bool:
        """Whether the connection leads over ground of the mode all along (a crate or a barrier stands only in some)."""
        way = [self.grid.pos(points[edge[0]]), *edge[3], self.grid.pos(points[edge[1]])]
        for a, b in zip(way, way[1:]):
            if self.walls and self._through_wall(a, b):
                return False
            count = max(1, math.ceil(math.hypot(b[0] - a[0], b[2] - a[2]) / (self.grid.step / 2)))
            for number in range(count + 1):
                t = number / count
                pos = [a[i] + (b[i] - a[i]) * t for i in range(3)]
                heights = {key: self.grid.surfaces[key][0]
                           for key in self.grid.by_cell.get(self.grid.cell_of(pos[0], pos[2]), [])}
                here = [key for key, y in heights.items() if abs(y - pos[1]) <= IN_MODE_HEIGHT]
                if not here:
                    # Down a ledge the ground is further from the line in every mode.
                    here = [key for key, y in heights.items()
                            if min(a[1], b[1]) - IN_MODE_HEIGHT <= y <= max(a[1], b[1]) + IN_MODE_HEIGHT]
                if not any(key in surfaces for key in here):
                    return False
        return True

    def _joined(self, name: str, points: list, edges: list, surfaces: set, blocked: list) -> tuple[list, list]:
        """More connections of the mode, over its own ground, where the ones all modes share leave parts of its mesh apart: the
        shared one leads over ground of another mode, to a point of another mode, or the rays of the game hit something
        (XP2_Palace Domination: B in the middle was cut off). Then the connections of the mesh from before this one only
        has a way around for, or none (XP4_FD Squad Rush: one cell of the slope at the first base is missing in the census;
        XP2_Factory Domination: 103 m from B to C instead of 54, half as many captures)."""
        view = self.views[name]
        parent = list(range(len(points)))

        def find(index: int) -> int:
            while parent[index] != index:
                parent[index] = parent[parent[index]]
                index = parent[index]
            return index

        def is_blocked(a: int, b: int) -> bool:
            return bool(blocked) and nz._listed(blocked, nz._round(self.grid.pos(points[a])) + nz._round(self.grid.pos(points[b])))

        for edge in edges:
            if not is_blocked(edge[0], edge[1]):
                parent[find(edge[0])] = find(edge[1])
        found, centered = [], []
        if len({find(index) for index in range(len(points))}) > 1:
            owner, _ = nz._regions(view, points, self.clearance, surfaces, nz.SOLDIER)
            found, centered = nz._connect(view, self.clearance, surfaces, points, owner, nz.SOLDIER, self.keep_corners,
                                          lambda a, b: find(a) != find(b) and not is_blocked(a, b))
        result = []
        for edge in found:
            way = [self.grid.pos(points[edge[0]]), *edge[3], self.grid.pos(points[edge[1]])]
            if not (self.walls and any(self._through_wall(a, b) for a, b in zip(way, way[1:]))):
                result.append(edge)
        self.used_ways[name] = []
        links: dict[int, dict[int, float]] = defaultdict(dict)
        for edge in edges + result:
            if not is_blocked(edge[0], edge[1]):
                links[edge[0]][edge[1]] = links[edge[1]][edge[0]] = edge[2]
        for way in self.ways.get(name, []):
            if blocked and nz._listed(blocked, list(way[0]) + list(way[-1])):
                continue
            near = [self._points_at(view, points, surfaces, pos) for pos in (way[0], way[-1])]
            if not all(near):
                continue
            ends = [near[0][0][1], near[1][0][1]]
            if ends[0] == ends[1] or ends[1] in links[ends[0]]:
                continue
            if is_blocked(*ends):
                # The straight line between the points next to its ends is blocked, half a metre aside from the way
                # (XP2_Factory Domination, the direct way from B to C): from the next points around. Only the closest two:
                # most of the others are blocked as well, every build would try the next ones.
                others = [(a + b, first, second) for a, first in near[0] for b, second in near[1]
                          if first != second and {first, second} != set(ends)]
                if not others:
                    continue
                ends = list(min(others)[1:])
                if ends[1] in links[ends[0]] or is_blocked(*ends):
                    continue
            line = [nz._round(self.grid.pos(points[ends[0]])), *way, nz._round(self.grid.pos(points[ends[1]]))]
            line = [pos for index, pos in enumerate(line) if index == 0 or math.dist(pos, line[index - 1]) > 0.1]
            length = sum(math.dist(a, b) for a, b in zip(line, line[1:]))
            if _within(links, ends[0], ends[1], length + WAY_AROUND):
                continue
            result.append([*ends, round(length, 1), line[1:-1]])
            links[ends[0]][ends[1]] = links[ends[1]][ends[0]] = length
            self.used_ways[name].append(way)
        return result, centered

    def _points_at(self, view: _View, points: list, surfaces: set, pos) -> list[tuple[float, int]]:
        """The points a straight line over the ground of the mode away from an end of a proven way: (distance, index), the
        closest first. Only with one within ANCHOR_SHARE."""
        key = view.surface_at(pos)
        if key is None or key not in surfaces:
            return []
        near = sorted((math.dist(self.grid.pos(point), pos), index) for index, point in enumerate(points)
                      if math.dist(self.grid.pos(point), pos) <= WAY_END)
        near = [(away, index) for away, index in near if points[index] == key
                or nz._straight(self.grid, self.clearance, key, points[index], nz.SOLDIER, surfaces)]
        return near if near and near[0][0] <= nz.ANCHOR_SHARE else []

    def _part_ground(self, name: str, ground: nz._Ground, kept: list[set], recorded: bool, blocked: list | None = None
                     ) -> nz._Ground:
        """blocked: the connections the check of the mode found blocked, None: none are added (_joined)."""
        surfaces = set().union(*kept) if kept else set()
        where = [index for index, key in enumerate(ground.points) if key in surfaces]
        local = {index: number for number, index in enumerate(where)}
        view = self.views[name]
        edges = [[local[edge[0]], local[edge[1]], *edge[2:]] for edge in ground.edges
                 if edge[0] in local and edge[1] in local and self._walkable(view, edge, ground.points, surfaces)]
        visits, stops = [], {}
        if recorded:
            counts = self.visits[name]
            visits = [counts.get(index, 0) for index in where]
            stops = {path: [(point, local[index]) for point, index in entries if index in local]
                     for path, entries in self.stops[name].items()}
        owner = {key: local[index] for key, index in ground.owner.items() if index in local and key in surfaces}
        ends = {tuple(nz._round(self.grid.pos(ground.points[index]))) for index in where}
        centered = [entry for entry in ground.centered if tuple(entry[:3]) in ends and tuple(entry[3:]) in ends]
        if blocked is not None:
            more, moved = self._joined(name, [ground.points[index] for index in where], edges, surfaces, blocked)
            edges += more
            centered += moved
        return nz._Ground(surfaces, len(kept), [ground.points[index] for index in where], owner, ground.distance, edges,
                          centered, visits, stops)

    def part(self, name: str, checks: dict | None = None) -> Part:
        """checks: what the check of the mode found (check.load_checks)."""
        view = self.views[name]
        vehicle = self._part_ground(name, self.vehicle, self.vehicle_kept[name], False) if name in self.vehicle_kept else None
        clearance = {key: self.clearance[key] for key in view.own if key in self.clearance}
        return Part(view, clearance, view.own, self._part_ground(name, self.soldier, self.kept[name], self.modes[name].arena,
                                      (checks or {}).get("blockedEdges") or []), vehicle)
