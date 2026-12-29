"""Vehicle paths for the layouts that have vehicles but no road for them (`census autoroads`), without anybody driving:

1. Plan (offline): the vehicle spawns and objectives of the census of the layout, the vehicle paths it has, the roads of the
   other layouts of the level (roads.py). Rush: a chain of legs base -> MCOMs 1/2 -> MCOMs 3/4 ..., each leg with the
   objectives of its stage. Capture points: a leg between neighbours. Then a feeder from every vehicle spawn that is off
   the roads, or beside one with something in between that the vehicle doesn't get over. Only what is missing.
   Where they don't lead: over the vehicle-mesh of the level, then planned with the rays of the game.
2. Drive: bots drive every leg with a tank and a light vehicle. In the layout with the largest open area of the level
   (conquest large), not in the layout itself: there the later rush stages are out of the combat-area.
3. The legs that work go into the waypoint-file, linked where they meet; cut next (census navpaths), then play.

    python -m funbots_debug.census autoroads --plan                     # all layouts, what is missing
    python -m funbots_debug.census autoroads MP_007_RushLarge0 --write [--server URL]
"""
from __future__ import annotations

import copy
import gzip
import heapq
import json
import math
import time
from pathlib import Path

from ..paths.mapfile import MapData
from . import navzones as mesh_builder
from . import record, roads, shared

HEAVY = ("M1Abrams", "T90", "M1128-Stryker", "2S25_SPRUT-SD", "BMP2", "LAV25", "9K22_Tunguska_M", "LAV_AD", "HIMARS",
         "STAR_1466")
LIGHT = ("HumveeArmored", "GAZ-3937_Vodnik", "GrowlerITV", "VDV Buggy", "HumveeModified", "VodnikModified_V2",
         "Humvee_ASRAD", "VodnikPhoenix", "VanModified", "DPV", "SkidLoader")
BIKES = ("KLR650", "QuadBike")  # They get along every road the others do: no road only for them.
MODES = ("RushLarge0", "ConquestLarge0", "ConquestSmall0", "ConquestAssaultLarge0", "ConquestAssaultSmall0",
         "ConquestAssaultSmall1", "TankSuperiority0", "CaptureTheFlag0")
DRIVE_MODES = ("ConquestLarge0", "ConquestAssaultLarge0", "ConquestSmall0", "ConquestAssaultSmall0", "ConquestAssaultSmall1")

NEAR = 40.0        # A spawn or an objective this close to a road (metres, and NEAR_HEIGHT) has one.
NEAR_HEIGHT = 12.0
GOAL_NEAR = 75.0   # The end of a leg is at most this far from its objective.
FEEDER_MAX = 400.0
MIN_LEG = 40.0
START_RANGE = 20.0
END_RANGE = 15.0   # Where the drives fail at its end, a leg may end this far from it.
LINK_RANGE = 15.0  # The ends of a new path are linked to a waypoint of another road this close (and LINK_HEIGHT).
LINK_HEIGHT = 5.0
CROSSING = 5.0     # Rush: roads of following stages this close to each other (and CROSSING_HEIGHT) get a link there,
CROSSING_HEIGHT = 2.0
CROSSINGS = 3      # at most this many per pair of paths,
CROSSINGS_APART = 60.0  # this far apart.
LINK_LONG = 25.0    # A link longer than this needs a road (long_links),
LINK_AROUND = 2.0   # or is left out where the others lead there within this many times its length.
SHORTCUT = 150.0    # Conquest: a crossing gets a link where the way over the links there are is longer (metres).
SPAWN_OFF = 8.0    # A vehicle spawn farther than this from the roads needs a road to them, if something stands in between
SPAWN_STEP = 0.5   # (a step in the ground of the census higher than this, or this much of the way without ground)
SPAWN_UNKNOWN = 0.3  # and the vehicle doesn't get over it.
PARKED = 5.0       # Another vehicle this close to the straight way: it is what stands in between, no road for that.
TRACE_MAX = 150.0  # A vehicle spawn without a road nearby, two roads without one between them: a way planned with the
                   # rays of the game (record.py) up to this far.
DETOUR = 4.0       # Rather than a route over the roads this many times as long as the gap (and 50 m).
JOIN_MAX = 400.0   # Longer pieces between the roads of two stages aren't tried.
MESH_NEAR = 12.0   # The way over the vehicle-mesh begins and ends this close to the ends of the leg.
MESH_BLOCK = 6.0   # Its connections this close to where a drive failed aren't tried again.
SHORT_BACK = 3     # Points before the spot where a drive ended that a shortened leg ends at.
BOT_WAIT = 40.0    # Seconds to wait for a living bot of the team (all of them can be dead for a moment).
TRIES = 5          # Routes per leg, each one around the spots where the ones before failed.


def flat(a, b) -> float:
    return math.hypot(a[0] - b[0], a[2] - b[2])


def near(a, b, distance: float = NEAR) -> bool:
    return flat(a, b) <= distance and abs(a[1] - b[1]) <= NEAR_HEIGHT


def is_land(path) -> bool:
    return "land" in [str(vehicle).lower() for vehicle in path.vehicles]


class Ground:
    """The ground the census measured: is there something between two places?"""

    def __init__(self, data: dict):
        self.areas = [area for area in data.get("areas") or [] if area.get("cells")]
        self.merged, self.cells = None, {}

    def height(self, x: float, z: float, y: float) -> float | None:
        if self.merged is None:
            self.merged = mesh_builder._Merged(self.areas)
            for key, surface in self.merged.surfaces.items():
                self.cells.setdefault(key[:2], []).append(surface[0])
        heights = [height for height in self.cells.get(self.merged.cell_of(x, z), ()) if abs(height - y) < 3.0]
        return min(heights, key=lambda height: abs(height - y)) if heights else None

    def blocked(self, start, goal, clear: float = 2.5, side: float = 1.3) -> bool:
        """Something on the straight way, as wide as a vehicle. clear: metres at the start that are the vehicle itself."""
        length = flat(start, goal)
        if not self.areas or length < 1.0:
            return False
        dx, dz = (goal[0] - start[0]) / length, (goal[2] - start[2]) / length
        unknown = steps = 0
        for offset in (-side, 0.0, side):
            y, last = start[1], None
            for step in range(int(length * 2) + 1):
                along = step / 2
                height = self.height(start[0] + dx * along - dz * offset, start[2] + dz * along + dx * offset, y)
                steps += 1
                if height is None:
                    unknown, last = unknown + 1, None
                    continue
                if last is not None and along > clear and abs(height - last) > SPAWN_STEP:
                    return True
                last = y = height
        return unknown > SPAWN_UNKNOWN * steps


class Layout:
    """What a layout has: its vehicle spawns, objectives and vehicle paths; the roads of the other layouts."""

    def __init__(self, name: str, mapfiles: Path, census: Path, navzones: Path):
        self.name = name
        self.level, _, self.mode = name.rpartition("_")
        self.data = MapData.load(mapfiles / f"{name}.map")
        file = census / f"{name}.json.gz"
        census_data = json.load(gzip.open(file)) if file.is_file() else {}
        entities = census_data.get("entities") or {}
        self.ground = Ground(census_data)
        seen, self.spawns = set(), []
        for spawn in entities.get("vehicleSpawns") or []:
            kind = str(spawn.get("blueprint") or "").rsplit("/", 1)[-1]
            key = (kind, *(round(value) for value in spawn["pos"]))
            if kind in HEAVY + LIGHT and key not in seen:
                seen.add(key)
                self.spawns.append({"kind": kind, "pos": spawn["pos"], "team": spawn.get("team") or 0})
        zones = navzones / f"{name}.json"
        self.zones = {zone["name"]: zone["center"] for zone in json.loads(zones.read_text()).get("zones") or []} \
            if zones.is_file() else {}
        self.meshes = [navzones / f"{self.level}_{mode}.json" for mode in dict.fromkeys((self.mode, *DRIVE_MODES))]
        self.refs = [file for file in sorted(mapfiles.glob(f"{self.level}_*.map")) 
                     if file.stem != name and "Air" not in file.stem]
        self.own = [list(node.pos) for path in self.data.paths.values() if is_land(path) for node in path.nodes]
        self.network = roads.Roads([MapData.load(file) for file in self.refs] + [self.data])

    def stages(self) -> list[list[tuple[str, list[float]]]]:
        """The objectives by rush stage (two MCOMs each), else one list per capture point."""
        if "Rush" in self.mode:
            mcoms = sorted((int(name.split()[1]), center) for name, center in self.zones.items()
                           if name.startswith("mcom ") and name.split()[1].isdigit())
            return [[(f"mcom {index}", center) for index, center in mcoms[i:i + 2]] for i in range(0, len(mcoms), 2)]
        if self.mode.startswith("CaptureTheFlag"):
            return [[("flag " + name[5:], center)] for name, center in sorted(self.zones.items())
                    if name.startswith("base ")]
        return [[(name, center)] for name, center in sorted(self.zones.items()) if len(name) == 1 or name.startswith("flag")]

    def drive_mode(self) -> str:
        """The layout to drive in: rush opens its stages one by one, the others are open from the start."""
        modes = {file.stem[len(self.level) + 1:] for file in self.refs} | {self.mode}
        return next((mode for mode in DRIVE_MODES if mode in modes), self.mode)

    def test_vehicles(self) -> list[str]:
        """The kinds a leg is driven with: the heaviest of the layout and a light one."""
        kinds = {spawn["kind"] for spawn in self.spawns}
        return [kind for kind in (next((kind for kind in group if kind in kinds), None) for group in (HEAVY, LIGHT)) if kind]

    def add(self, points: list[list[float]], objectives: list[str], from_spawn: bool = False) -> tuple[int, list]:
        """The driven way as a new vehicle path, linked at its ends: (path, links). from_spawn: only at the last one. The
        road can be a few metres from the first, behind what the way leads around (MP_003 Rush: a tank slid down there)."""
        index = roads.add_vehicle_path(self.data, points, objectives)
        nodes, links = self.data.paths[index].nodes, []
        for node in (nodes[-1],) if from_spawn else (nodes[0], nodes[-1]):
            others = [(math.dist(node.pos, other.pos), other) for path in self.data.paths.values()
                      if path.index != index and is_land(path) for other in path.nodes
                      if flat(node.pos, other.pos) <= LINK_RANGE and abs(node.pos[1] - other.pos[1]) <= LINK_HEIGHT]
            if others:
                other = min(others, key=lambda entry: entry[0])[1]
                node.set_links(node.links + [(other.path, other.point)])
                other.set_links(other.links + [(node.path, node.point)])
                links.append((node.point, (other.path, other.point)))
        self.own.extend(list(node.pos) for node in nodes)
        return index, links

    def road_at(self, positions: list[list[float]], limit: float) -> list[float] | None:
        """The road point with the smallest sum of distances to the positions, within limit of one of them."""
        best, result = math.inf, None
        for node in self.network.nodes:
            distances = [flat(node, pos) for pos in positions if abs(node[1] - pos[1]) <= NEAR_HEIGHT]
            if distances and min(distances) <= limit:
                cost = sum(distances) + (len(positions) - len(distances)) * limit
                if cost < best:
                    best, result = cost, node
        return result


def plan(layout: Layout, skip: set[str] | frozenset = frozenset()) -> tuple[list[dict], list[str]]:
    """The legs that are missing: [{"from", "to", "objectives", "team", "metres", "what"}], and what has no road at all.
    skip: legs (their "what") that were driven or failed already."""
    legs, notes = [], []
    if not layout.spawns or not layout.network.nodes:
        return legs, [] if not layout.spawns else [f"{len(layout.spawns)} vehicles, no road in any layout of the level"]
    have = list(layout.own)

    def route(start, goal, goal_range=6.0):
        way = layout.network.route(start, goal, START_RANGE, goal_range, set(), set())
        if way is None:
            return None, 0.0
        points = [layout.network.nodes[index] for index in way]
        return points, sum(math.dist(a, b) for a, b in zip(points, points[1:]))

    def add(start, goal, objectives, team, what):
        if what in skip:
            return
        points, metres = route(start, goal)
        if points is None:
            notes.append(f"{what}: no way over the roads")
            return
        if metres >= MIN_LEG:
            legs.append({"from": points[0], "to": points[-1], "objectives": objectives, "team": team,
                         "metres": round(metres), "what": what})
            have.extend(points)

    stages = layout.stages()
    ends = []
    for stage in stages:
        ends.append(layout.road_at([center for _, center in stage], GOAL_NEAR))
        if ends[-1] is None:
            notes.append(f"{stage[0][0]}: no road within {GOAL_NEAR:.0f} m")
    rush = "Rush" in layout.mode
    if rush and stages:
        # The attackers' base: their vehicle spawn farthest from the first MCOMs that is closer to them than to the others.
        first = [center for _, center in stages[0]]
        others = [center for stage in stages[1:] for _, center in stage]
        base = [spawn for spawn in layout.spawns if spawn["team"] == 1
                and min(flat(spawn["pos"], c) for c in first) <= min((flat(spawn["pos"], c) for c in others), default=math.inf)
                and layout.road_at([spawn["pos"]], NEAR)]
        base.sort(key=lambda spawn: -min(flat(spawn["pos"], c) for c in first))
        start = layout.road_at([base[0]["pos"]], NEAR) if base else None
        for number, (stage, end) in enumerate(zip(stages, ends), 1):
            names = [name for name, _ in stage]
            if end is None:
                continue
            covered = any(near(node, center, NEAR + 20) for node in layout.own for _, center in stage)
            if start is not None and not covered:
                add(start, end, names, 1, f"stage {number}")
            start = end
    elif len(stages) > 1:
        # A tree over the capture points: the shortest ways first.
        ways = []
        for i, a in enumerate(ends):
            for j in range(i):
                if a is not None and ends[j] is not None:
                    _, metres = route(ends[j], a)
                    if metres:
                        ways.append((metres, j, i))
        group = list(range(len(ends)))
        for i in range(len(ends)):  # Already on the own roads: one group.
            if ends[i] is not None and any(near(node, stages[i][0][1], NEAR + 20) for node in layout.own):
                group[i] = -1
        for metres, i, j in sorted(ways):
            if group[i] != group[j]:
                old = group[j]
                group = [group[i] if g == old else g for g in group]
                add(ends[i], ends[j], [stages[i][0][0], stages[j][0][0]], 2, f"{stages[i][0][0]} - {stages[j][0][0]}")
    for spawn in layout.spawns:
        if not have or any(near(node, spawn["pos"]) for node in have):
            continue
        start = layout.road_at([spawn["pos"]], NEAR)
        if start is None:
            goal = min(have, key=lambda node: math.dist(node, spawn["pos"]))
            gap = math.dist(goal, spawn["pos"])
            what = f"feeder {spawn['kind']} {[round(v) for v in spawn['pos']]}"
            if gap > TRACE_MAX:
                notes.append(f"{spawn['kind']} at {[round(v) for v in spawn['pos']]}: {gap:.0f} m to the roads")
            elif what not in skip:
                legs.append({"from": list(spawn["pos"]), "to": goal, "objectives": [], "team": spawn["team"] or 1,
                             "metres": round(gap), "what": what, "trace": True})
                have.append(list(spawn["pos"]))
            continue
        goal = min(have, key=lambda node: math.dist(node, start))
        if math.dist(goal, start) > FEEDER_MAX:
            notes.append(f"{spawn['kind']} at {[round(v) for v in spawn['pos']]}: {math.dist(goal, start):.0f} m to the roads")
            continue
        add(start, goal, [], spawn["team"] or 1, f"feeder {spawn['kind']} {[round(v) for v in spawn['pos']]}")
    legs += [leg for leg in spawn_legs(layout) if leg["what"] not in skip]
    if rush:
        for join in _joins(layout):
            if join["what"] not in skip and join["metres"] <= JOIN_MAX:
                legs.append(join)
            elif join["what"] not in skip:
                notes.append(f"{join['what']}: {join['metres']} m apart")
    legs += [leg for leg in link_legs(layout) if leg["what"] not in skip]
    return legs, notes


def spawn_legs(layout: Layout) -> list[dict]:
    """The vehicle spawns beside a road with something in between: the driver heads straight for the road."""
    legs, places = [], []
    for spawn in layout.spawns:
        pos = spawn["pos"]
        beside = [node for node in layout.own if near(node, pos)]
        if not beside or any(math.dist(pos, place) < SPAWN_OFF for place in places):
            continue
        goal = min(beside, key=lambda node: math.dist(node, pos))
        if flat(goal, pos) > SPAWN_OFF and layout.ground.blocked(pos, goal):
            places.append(pos)
            legs.append({"from": list(pos), "to": list(goal), "objectives": [], "team": spawn["team"] or 1,
                         "metres": round(math.dist(goal, pos)), "trace": True, "kinds": [spawn["kind"]],
                         "what": f"spawn {spawn['kind']} {[round(v) for v in pos]}"})
    return legs


def link_legs(layout: Layout) -> list[dict]:
    """The roads the long links stand for. Not in tank superiority: links across the open ground of the bases."""
    if layout.mode.startswith("TankSuperiority"):
        return []
    legs = []
    for start, end in long_links(layout.data)[1]:
        a, b = (layout.data.paths[path].nodes[point - 1].pos for path, point in (start, end))
        legs.append({"from": list(a), "to": list(b), "objectives": [], "team": 1, "metres": round(math.dist(a, b)),
                     "what": f"link {start[0]}:{start[1]} - {end[0]}:{end[1]}", "exact": True, "link": (start, end)})
    return legs


def _closest(starts: list, goals: list, step: int = 6) -> tuple:
    """The closest pair of waypoints (distance, start, goal): over every step-th first, then around the best of them."""
    pairs = sorted((math.dist(a.pos, b.pos), i, j) for i, a in list(enumerate(starts))[::step]
                   for j, b in list(enumerate(goals))[::step])[:20]
    return min(((math.dist(a.pos, b.pos), a, b) for _, i, j in pairs for a in starts[max(0, i - step):i + step + 1]
                for b in goals[max(0, j - step):j + step + 1]), key=lambda entry: entry[0])


def _joins(layout: Layout) -> list[dict]:
    """Rush: the pieces between a road that doesn't lead on to the next stage and the closest one that does."""
    data = copy.deepcopy(layout.data)
    _, waiting = link_stages(data)
    stages = path_stages(data)
    joins, seen = [], set()
    for first in waiting:
        if first in seen:
            continue
        # The waiting roads that are linked to each other: one piece for all of them.
        group, todo = {first}, [first]
        while todo:
            index = todo.pop()
            linked = {link[0] for node in data.paths[index].nodes for link in node.links}
            linked |= {other for other in waiting for node in data.paths[other].nodes for link in node.links
                       if link[0] == index}
            for other in linked & set(waiting) - group:
                group.add(other)
                todo.append(other)
        seen |= group
        stage = max(max(stages[index]) for index in group)
        goals = [node for other, path in data.paths.items() if other in stages and other not in waiting
                 and (stage + 1 in stages[other] or max(stages[other], default=0) == stage) for node in path.nodes]
        if not goals:
            continue
        starts = [node for index in sorted(group) if stage in stages[index] for node in data.paths[index].nodes]
        distance, start, goal = _closest(starts, goals)
        joins.append({"from": list(start.pos), "to": list(goal.pos), "objectives": [], "team": 1, "metres": round(distance),
                      "what": f"stage {stage} on from path {start.path}", "exact": True})
    return joins


def path_stages(data: MapData) -> dict[int, set[int]]:
    """The rush stages of the land vehicle paths: of their MCOMs (1 and 2: stage 1), of a path without the ones of the
    paths it is linked to (a way out of a base)."""
    land = {path.index: path for path in data.paths.values() if is_land(path)}
    own = {index: {(int(name.split()[1]) + 1) // 2 for name in path.nodes[0].data.get("Objectives") or []
                   if name.startswith("mcom ") and name.split()[1].isdigit()} for index, path in land.items()}
    linked: dict[int, set[int]] = {index: set() for index in land}
    for index, path in land.items():
        for node in path.nodes:
            for link in node.links:
                if link[0] in land and link[0] != index:
                    linked[index].add(link[0])
                    linked[link[0]].add(index)
    return {index: own[index] or set().union(*(own[other] for other in linked[index])) for index in land}


def _crossing_links(path, other) -> list[tuple]:
    """Links where the two paths cross, added to both: [((path, point), (path, point))]."""
    added = []
    taken = [node.pos for node in path.nodes if any(link[0] == other.index for link in node.links)] \
        + [path.nodes[link[1] - 1].pos for node in other.nodes for link in node.links if link[0] == path.index]
    pairs = sorted((math.dist(node.pos, goal.pos), node.point, goal.point) for node in path.nodes for goal in other.nodes
                   if flat(node.pos, goal.pos) <= CROSSING and abs(node.pos[1] - goal.pos[1]) <= CROSSING_HEIGHT)
    for _, point, goal_point in pairs:
        node, goal = path.nodes[point - 1], other.nodes[goal_point - 1]
        if len(taken) >= CROSSINGS or any(math.dist(node.pos, pos) < CROSSINGS_APART for pos in taken):
            continue
        node.set_links(node.links + [(other.index, goal_point)])
        goal.set_links(goal.links + [(path.index, point)])
        taken.append(node.pos)
        added.append(((path.index, point), (other.index, goal_point)))
    return added


def link_crossings(data: MapData) -> list[tuple]:
    """Conquest: links where two roads cross, so that a vehicle gets from the road of its spawn to every objective (the
    drivers take the shortest way over the links, NodeCollection:VehicleStep). Roads that run side by side cross all the
    time: a link only where the way over the others is longer than SHORTCUT, the closest waypoints first. Returns the new
    links [((path, point), (path, point))]."""
    land = {path.index: path for path in data.paths.values() if is_land(path)}
    near: dict[tuple, dict] = {}
    around: dict[tuple, list] = {}
    cells: dict[tuple, list] = {}
    for path in land.values():
        for node in path.nodes:
            key = (path.index, node.point)
            around.setdefault(key, [])
            if node.point < len(path.nodes):
                around[key].append((path.index, node.point + 1))
                around.setdefault((path.index, node.point + 1), []).append(key)
            for link in node.links:
                if link[0] in land and link[0] != path.index:
                    around[key].append((link[0], link[1]))
            cells.setdefault((int(node.pos[0] // CROSSING), int(node.pos[2] // CROSSING)), []).append(node)
        if path.loops and len(path.nodes) > 2:
            around[(path.index, 1)].append((path.index, len(path.nodes)))
            around[(path.index, len(path.nodes))].append((path.index, 1))
    owner = {id(node): path.index for path in land.values() for node in path.nodes}
    for (x, z), nodes in cells.items():
        others = [node for i in (-1, 0, 1) for j in (-1, 0, 1) for node in cells.get((x + i, z + j), [])]
        for node in nodes:
            for goal in others:
                if owner[id(node)] < owner[id(goal)] and flat(node.pos, goal.pos) <= CROSSING \
                        and abs(node.pos[1] - goal.pos[1]) <= CROSSING_HEIGHT:
                    # Per waypoint and road the closest one.
                    best = near.setdefault((owner[id(node)], node.point, owner[id(goal)]), {})
                    metres = math.dist(node.pos, goal.pos)
                    if not best or metres < best["metres"]:
                        best.update(metres=metres, goal=goal)

    def spot(key: tuple) -> list[float]:
        return land[key[0]].nodes[key[1] - 1].pos

    def close(start: tuple, end: tuple) -> bool:
        metres, heap = {start: 0.0}, [(0.0, start)]
        while heap:
            here, key = heapq.heappop(heap)
            if key == end:
                return True
            if here > metres[key]:
                continue
            for other in around[key]:
                there = here + math.dist(spot(key), spot(other))
                if there <= SHORTCUT and there < metres.get(other, math.inf):
                    metres[other] = there
                    heapq.heappush(heap, (there, other))
        return False

    added = []
    for (path, point, other), best in sorted(near.items(), key=lambda item: (item[1]["metres"], item[0])):
        goal = best["goal"]
        start, end = (path, point), (other, goal.point)
        if close(start, end):
            continue
        node = land[path].nodes[point - 1]
        node.set_links(node.links + [end])
        goal.set_links(goal.links + [start])
        around[start].append(end)
        around[end].append(start)
        added.append((start, end))
    return added


def long_links(data: MapData) -> tuple[list[tuple], list[tuple]]:
    """Links between waypoints of roads more than LINK_LONG apart: the driver heads straight for the other end, over
    whatever is between them (XP5_002: 117 m, into the wrecks beside the road). The longest first: the ones the other
    roads and links lead around within LINK_AROUND of the length aren't needed, the others need a road.
    Returns both, [((path, point), (path, point))]."""
    land = {path.index: path for path in data.paths.values() if is_land(path)}
    around: dict[tuple, dict] = {}
    long: dict[tuple, float] = {}

    def spot(key: tuple) -> list[float]:
        return land[key[0]].nodes[key[1] - 1].pos

    def connect(start: tuple, end: tuple) -> None:
        metres = math.dist(spot(start), spot(end))
        around.setdefault(start, {})[end] = metres
        around.setdefault(end, {})[start] = metres

    for path in land.values():
        for node in path.nodes[1:]:
            connect((path.index, node.point - 1), (path.index, node.point))
        if path.loops and len(path.nodes) > 2:
            connect((path.index, 1), (path.index, len(path.nodes)))
        for node in path.nodes:
            for link in node.links:
                if link[0] in land and link[0] != path.index and link[1] <= len(land[link[0]].nodes):
                    connect((path.index, node.point), tuple(link[:2]))
                    metres = math.dist(node.pos, spot(tuple(link[:2])))
                    if metres > LINK_LONG:
                        long[tuple(sorted(((path.index, node.point), tuple(link[:2]))))] = metres

    def leads(start: tuple, end: tuple, limit: float) -> bool:
        metres, heap = {start: 0.0}, [(0.0, start)]
        while heap:
            here, key = heapq.heappop(heap)
            if key == end:
                return True
            for other, more in around[key].items() if here <= metres[key] else ():
                if here + more <= limit and here + more < metres.get(other, math.inf):
                    metres[other] = here + more
                    heapq.heappush(heap, (here + more, other))
        return False

    needless, needed = [], []
    for (start, end), metres in sorted(long.items(), key=lambda item: (-item[1], item[0])):
        del around[start][end], around[end][start]
        if leads(start, end, metres * LINK_AROUND):
            needless.append((start, end))
        else:
            connect(start, end)
            needed.append((start, end))
    return needless, needed


def remove_link(data: MapData, start: tuple, end: tuple) -> None:
    for (path, point), other in ((start, end), (end, start)):
        node = data.paths[path].nodes[point - 1]
        node.set_links([link for link in node.links if tuple(link[:2]) != other])


def link_stages(data: MapData) -> tuple[list[tuple], list[int]]:
    """_link_stages until nothing is left: a way out of a base gets the stages of the roads it is linked to."""
    links: list[tuple] = []
    while True:
        added, waiting = _link_stages(data)
        links += added
        if not added:
            return links, waiting


def _link_stages(data: MapData) -> tuple[list[tuple], list[int]]:
    """Rush: links where a road of a stage crosses one of the next stage, so that a vehicle goes on when the MCOMs are
    destroyed (without, it drove on to the destroyed ones until it was shot). A road that doesn't cross one of the next
    stage gets a link to one of its own stage that leads on. Returns the new links [((path, point), (path, point))] and
    the paths whose vehicles still have no way on."""
    land = {path.index: path for path in data.paths.values() if is_land(path)}
    stages = path_stages(data)
    added = []
    for a, path in land.items():
        for b, other in land.items():
            if a != b and any(stage + 1 in stages[b] - stages[a] for stage in stages[a]):
                added += _crossing_links(path, other)

    neighbours: dict[int, set[int]] = {index: set() for index in land}
    for index, path in land.items():
        for node in path.nodes:
            for link in node.links:
                if link[0] in land and link[0] != index:
                    neighbours[index].add(link[0])
                    neighbours[link[0]].add(index)
    all_stages = set().union(*stages.values()) if stages else set()
    waiting = {index for index in land if stages[index] and max(stages[index]) + 1 in all_stages
               and not any(max(stages[index]) + 1 in stages[other] for other in neighbours[index])}
    leading = {index for index in land if index not in waiting and stages[index]}

    def spread(connect) -> bool:
        for index in sorted(waiting):
            for other in sorted(leading):
                if max(stages[index]) in stages[other] and connect(index, other):
                    waiting.discard(index)
                    leading.add(index)
                    return True
        return False

    while spread(lambda a, b: b in neighbours[a]):
        pass

    def cross(a: int, b: int) -> bool:
        new = _crossing_links(land[a], land[b])
        added.extend(new)
        return bool(new)

    while spread(cross) or spread(lambda a, b: b in neighbours[a]):
        pass
    return added, sorted(waiting)


def _with_bot(call, log):
    """The result of the drive, called again as long as no bot of the team is alive."""
    end = time.monotonic() + BOT_WAIT
    while True:
        try:
            return call()
        except RuntimeError as error:
            if "no living bot" not in str(error) or time.monotonic() > end:
                raise
            log("  no living bot, waiting")
            time.sleep(5)


def _shortened(server, layout: Layout, leg: dict, partial: list, kinds: list[str], pick, log) -> list | None:
    """The longest start of the failed routes that ends in sight of the objective already (GOAL_NEAR), driven by all."""
    centers = [center for stage in layout.stages() for name, center in stage if name == leg["objectives"][-1]]
    ends = [points[:-SHORT_BACK] for points in partial if len(points) > SHORT_BACK + 5
            and any(flat(points[-SHORT_BACK - 1], center) <= GOAL_NEAR for center in centers)]
    for points in sorted(ends, key=len, reverse=True)[:2]:
        log(f"  only up to {[round(c) for c in points[-1][:3]]}: {len(points)} points")
        for team in (leg["team"], 3 - leg["team"]):
            if all(_drives(server, points, pick(kind, points[0][:3]), team, log) for kind in kinds):
                return points
    return None


def mesh_way(mesh: dict, start, goal, limit: float, blocked: list | None = None) -> list[list[float]] | None:
    """The shortest way over the vehicle-mesh from start to goal, at most this long. blocked: spots it stays away from."""
    points = [point[:3] for point in mesh["points"]]

    def closest(pos) -> int | None:
        found = min(((math.dist(point, pos), index) for index, point in enumerate(points)), default=(math.inf, None))
        return found[1] if found[0] <= MESH_NEAR else None

    first, last = closest(start), closest(goal)
    if first is None or last is None:
        return None
    links: dict[int, list] = {}
    for a, b, length, corners in mesh["edges"]:
        way = record.resample([points[a], *corners, points[b]], 2.0) if blocked else ()
        if any(math.dist(pos, spot) <= MESH_BLOCK for pos in way for spot in blocked or ()):
            continue
        links.setdefault(a, []).append((b, length, corners))
        links.setdefault(b, []).append((a, length, corners[::-1]))
    cost, back, heap = {first: 0.0}, {}, [(0.0, first)]
    while heap:
        length, index = heapq.heappop(heap)
        if index == last:
            break
        if length > cost[index]:
            continue
        for other, more, corners in links.get(index, ()):
            if length + more <= limit and length + more < cost.get(other, math.inf):
                cost[other], back[other] = length + more, (index, corners)
                heapq.heappush(heap, (length + more, other))
    if last not in cost:
        return None
    way, index = [points[last]], last
    while index != first:
        index, corners = back[index]
        way = [points[index], *corners, *way]
    return [list(pos) for pos in [start, *way, goal]]


def _meshed(server, layout: Layout, leg: dict, kinds: list[str], pick, log) -> list | None:
    """A way over the vehicle-mesh of one of the layouts of the level, driven by all kinds."""
    for file in layout.meshes:
        mesh = shared.load(file).get("vehicle") if file.is_file() else None
        blocked: list = []
        for number in range(TRIES if mesh else 0):
            way = mesh_way(mesh, leg["from"][:3], leg["to"][:3], DETOUR * leg["metres"] + 50.0, blocked)
            if way is None:
                break
            points = record.resample(way, record.VEHICLE.spacing)
            length = sum(math.dist(a, b) for a, b in zip(points, points[1:]))
            log(f"  over the vehicle-mesh of {file.stem}, try {number + 1}: {len(points)} points, {length:.0f} m")
            failed = None
            for kind in kinds:
                vehicle = pick(kind, points[0])
                if vehicle is None:
                    continue
                result = _with_bot(lambda vehicle=vehicle: record.walk(server, points, vehicle=vehicle["id"], timeout=480,
                                                                       team=leg["team"]), log)
                log(f"    {vehicle['name']}: {result.get('status')}, {result.get('reached')}/{len(points)} points")
                if result.get("status") != "done":
                    failed = result.get("pos") or points[min(int(result.get("reached") or 0), len(points) - 1)]
                    break
            if failed is None:
                return [list(point[:3]) + [roads.EXACT_SPEED] for point in points]
            blocked.append(failed)
    return None


def _traced(server, leg: dict, kinds: list[str], pick, log) -> list | None:
    """A way planned with the rays of the game, driven by the heavy vehicle, then by the light one."""
    gap = record.Gap(leg["what"], [leg["from"]], [leg["to"]], (leg["from"], leg["to"]))
    tries = [leg["team"], 3 - leg["team"]]
    gone = 0
    while tries:
        team = tries[0]
        log(f"{leg['what']}: {leg['metres']} m off the roads, team {team}")
        vehicle = pick(kinds[0], leg["from"])
        if vehicle is None:
            return None
        try:
            way = _with_bot(lambda team=team, vehicle=vehicle: record.record_gap(
                server, gap, log=log, profile=record.VEHICLE, vehicle=vehicle["id"], team=team), log)
        except RuntimeError as error:
            if "no vehicle" in str(error) and gone < 3:
                gone += 1  # Wrecked by the drive before: the next one of its kind.
                time.sleep(5)
                continue
            if "no living bot" not in str(error) and "no vehicle" not in str(error):
                raise
            way = None
        if way and all(_drives(server, way, pick(kind, way[0]), team, log) for kind in kinds[1:]):
            return [list(point[:3]) + [roads.EXACT_SPEED] for point in way]
        tries.pop(0)
    return None


def _drives(server, points, vehicle, team, log) -> bool:
    if vehicle is None:
        return True
    result = _with_bot(lambda: record.walk(server, points, vehicle=vehicle["id"], timeout=480, team=team), log)
    log(f"    {vehicle['name']}: {result.get('status')}, {result.get('reached')}/{len(points)} points")
    return result.get("status") == "done"


def _parked(server, points, vehicle) -> str | None:
    """Another vehicle on the way. A road round it does harm once it is gone (MP_013: twice as long out of the base)."""
    if vehicle is None:
        return None
    for other in server.request("/api/state").get("vehicles") or []:
        if other.get("id") != vehicle["id"] and any(math.dist(point[:3], other["pos"]) < PARKED for point in points):
            return other.get("name")
    return None


def drive(server, layout: Layout, pick, log=print, save=None) -> list[dict]:
    """Drives the missing legs one after the other, each one planned with the ones before (a feeder ends at a road that
    is there now), and adds the ones that work to layout.data. Returns the legs with "path" (None: failed, or "needless":
    the vehicle gets to the road without one). save: called after every road that was added (a game-server that crashes
    doesn't take them along)."""
    done: list[dict] = []
    kinds = layout.test_vehicles()
    # In the drive layout there may be others: any of the same weight.
    groups = {kind: [kind] + [other for other in (HEAVY if kind in HEAVY else LIGHT) if other != kind]
              for kind in dict.fromkeys(kinds + [spawn["kind"] for spawn in layout.spawns])}

    def pick_kind(kind, near):
        return next((vehicle for name in groups[kind] if (vehicle := pick(name, near)) is not None), None)

    while True:
        legs, _ = plan(layout, {leg["what"] for leg in done})
        if not legs:
            return done
        leg = legs[0]
        done.append({**leg, "path": None})
        points, partial, tested = None, [], leg.get("kinds") or kinds
        if leg.get("kinds"):  # Beside a road: is there anything to do?
            straight = record.resample([leg["from"], leg["to"]], record.VEHICLE.spacing)
            vehicle = pick_kind(tested[0], leg["from"])
            parked = _parked(server, straight, vehicle)
            if any(_drives(server, straight, vehicle, team, log) for team in (leg["team"], 3 - leg["team"])):
                log(f"{leg['what']}: gets straight to the road")
                done[-1]["needless"] = True
                continue
            if parked:
                log(f"{leg['what']}: only {parked} stands in the way")
                done[-1]["needless"] = True
                continue
        # The combat-area differs by team around the bases.
        for team in (leg["team"], 3 - leg["team"]):
            log(f"{leg['what']}: {leg['metres']} m, team {team}")
            if leg.get("trace"):
                break
            try:
                points, _ = _with_bot(lambda team=team: roads.drive_route(
                    server, layout.network, leg["from"], leg["to"], team, kinds, pick_kind, tries=TRIES,
                    start_range=START_RANGE, goal_range=END_RANGE if leg["objectives"] else 6.0, log=log, partial=partial,
                    stop_at_border=True, exact=(leg["from"], leg["to"]) if leg.get("exact") else None,
                    max_length=math.inf if not leg.get("exact") else LINK_AROUND * leg["metres"] + 20.0 if leg.get("link")
                    else DETOUR * leg["metres"] + 50.0), log)
            except RuntimeError as error:
                # Conquest assault: the attackers only spawn into vehicles, which are off for the drives.
                if "no living bot" not in str(error):
                    raise
                log(f"  no bot of team {team}")
            if points:
                break
        if not points:
            points = _meshed(server, layout, leg, tested, pick_kind, log)
        if not points and (leg.get("trace") or leg.get("exact")) and leg["metres"] <= TRACE_MAX:
            points = _traced(server, leg, tested, pick_kind, log)
        if not points and leg["objectives"]:
            points = _shortened(server, layout, leg, partial, kinds, pick_kind, log)
        if points:
            done[-1]["path"], links = layout.add(points, leg["objectives"], bool(leg.get("kinds")))
            if leg.get("link"):
                remove_link(layout.data, *leg["link"])
            if "Rush" in layout.mode:
                links += link_stages(layout.data)[0]
            log(f"  vehicle path {done[-1]['path']}, linked {links}")
            if save is not None:
                save()
