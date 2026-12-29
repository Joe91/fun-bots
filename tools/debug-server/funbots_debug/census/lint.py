"""Offline checks of the routes of a level, the way the mod sees them (ext/Server/NavRoutes.lua): the mesh of
navzones/<map>.json, the walkable paths of mapfiles/<map>.map (foot paths, and land vehicle paths as roads), their
links and the junctions between both. No game needed: `python -m funbots_debug.census lint` (all levels with a mesh).

- unreachable (error): an objective (capture point, MCOM) the bots can't walk to from another one.
- mcom-far (warning): the closest place to an MCOM the bots can walk to from the other objectives (one-way connections
  only in their direction) is more than MCOM_FAR away: it stands in a room the mesh has no way into.
- spawn-cut-off (warning): a spawn area (base) from which no objective can be walked to. The carriers and ships of
  some levels are like that by design (boats, AMTRACs or helicopters are their way): list them in lint_known.json.
- dead-end (warning): a foot path with fewer than two ways out (junctions onto the mesh, links to other paths).
- split-junctions (info): two junctions next to each other on a path whose mesh points are close straight but far
  over the mesh (NavRoutes:Step goes on from the second only at a cost, NO_ENTER_RANGE).
- blocked-junction (warning): a junction the rays of the game found blocked (census/<map>.checks.json, check.py) is
  still in the mesh: the cut found no free one for that end of the path (a wall all around), it needs work by hand.
- far-junction (error): a junction whose waypoint is far from its mesh point or doesn't exist: the paths were changed
  after the mesh (a road removed or shortened, the junctions still count its old waypoints).
- boat-end (warning): a water-path that ends at the shore without an "exit" (boats.py): the driver stays in the boat.

The findings in lint_known.json (next to this file) are known and accepted: only others fail the check. Each one says
what to trace to fix it ("todo", empty if nothing: a ship whose boats are the way), and "tasks" lists more things to
trace that no check finds (a water path a ship lacks, an obstacle on a path). `census lint --todo` lists them by level.
"""

from __future__ import annotations

import heapq
import json
import math
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path

from ..paths.mapfile import MapData
from . import boats, shared

# As in NavRoutes.lua.
ROAD_FACTOR = 1.5
LINK_COST = 2.0
LINK_MAX = 15.0
MESH_CROSSING = 10.0
NO_ENTER_RANGE = 10.0
# Over the mesh this much longer than NO_ENTER_RANGE straight: the two junctions are "split".
SPLIT_DETOUR = 30.0
# A loop closes over its gap only if it is this short (NodeCollection).
LOOP_GAP = 30.0
# The junctions of all levels are at most 20 m from their mesh point.
JUNCTION_FAR = 25.0
# As check.MATCH: a blocked junction of the checks is at this point and waypoint.
CHECK_MATCH = 0.3
# The network ends 2.5 m before most MCOMs, the bots walk straight to them from there (5.4 m over open ground works).
MCOM_FAR = 6.0
# Points this much higher or lower than the MCOM are on another floor.
MCOM_FLOOR = 2.5
OBJECTIVE_KINDS = ("capturepoint", "mcom")
SPAWN_KINDS = ("base",)
KNOWN = Path(__file__).with_name("lint_known.json")


@dataclass
class Finding:
    map: str
    kind: str
    severity: str
    message: str

    @property
    def key(self) -> str:
        return f"{self.map}: {self.kind}: {self.message}"


def _walkable(path) -> bool:
    return not path.vehicles or path.vehicles == ["land"]


def build_graph(networks: dict, data: MapData) -> dict:
    """node -> [(node, metres)]: ("m", point) for the mesh, ("w", path, point) for waypoints."""
    graph: dict = defaultdict(list)

    def add(a, b, cost):
        graph[a].append((b, cost))
        graph[b].append((a, cost))

    for edge in networks.get("edges") or []:
        add(("m", edge[0]), ("m", edge[1]), edge[2])
    walkable = {index for index, path in data.paths.items() if _walkable(path)}
    for index in walkable:
        path = data.paths[index]
        factor = ROAD_FACTOR if path.vehicles else 1.0
        for a, b in zip(path.nodes, path.nodes[1:]):
            add(("w", index, a.point), ("w", index, b.point), math.dist(a.pos, b.pos) * factor)
        if len(path.nodes) > 2 and path.loops and path.gap <= LOOP_GAP:
            add(("w", index, path.nodes[-1].point), ("w", index, path.nodes[0].point), path.gap * factor)
        for node in path.nodes:
            for link in node.links:
                if link[0] not in walkable:
                    continue
                other = data.node(*link)
                if other is not None and math.dist(node.pos, other.pos) <= LINK_MAX:
                    add(("w", index, node.point), ("w", *link), math.dist(node.pos, other.pos) + LINK_COST)
    for attach in networks.get("attach") or []:
        if int(attach[0]) in walkable:
            add(("w", int(attach[0]), int(attach[1])), ("m", int(attach[2])), float(attach[3]) + MESH_CROSSING)
    return graph


def _field(graph: dict, sources, limit: float = math.inf) -> dict:
    cost = {source: 0.0 for source in sources}
    heap = [(0.0, source) for source in cost]
    heapq.heapify(heap)
    while heap:
        current, node = heapq.heappop(heap)
        if current > cost[node] or current > limit:
            continue
        for other, metres in graph[node]:
            if current + metres < cost.get(other, math.inf):
                cost[other] = current + metres
                heapq.heappush(heap, (current + metres, other))
    return cost


def _walked_from(networks: dict, graph: dict, sources: set) -> set:
    """The nodes of build_graph that can be walked to from the sources, one-way connections only in their direction."""
    against = set()
    for edge in networks.get("edges") or []:
        way = edge[6] if len(edge) > 6 else 0
        if way:
            against.add((edge[1], edge[0]) if way > 0 else (edge[0], edge[1]))
    seen, stack = set(sources), list(sources)
    while stack:
        node = stack.pop()
        for other, _ in graph[node]:
            if other not in seen and not (node[0] == other[0] == "m" and (node[1], other[1]) in against):
                seen.add(other)
                stack.append(other)
    return seen


def _far_mcoms(networks: dict, data: MapData, graph: dict, objectives: list[dict]) -> list[tuple[dict, float]]:
    """The MCOMs the network ends too far from, with the metres (inf: nothing on their floor)."""
    result = []
    for zone in objectives:
        own = set(zone["inside"])
        sources = {("m", point) for other in objectives if other is not zone for point in other["inside"] if point not in own}
        if zone.get("kind") != "mcom" or not sources:
            continue
        near = math.inf
        for node in _walked_from(networks, graph, sources):
            place = networks["points"][node[1]] if node[0] == "m" else data.node(node[1], node[2]).pos
            if abs(place[1] - zone["center"][1]) < MCOM_FLOOR:
                near = min(near, math.dist(place[:3], zone["center"]))
        if near > MCOM_FAR:
            result.append((zone, near))
    return result


def lint_map(name: str, networks: dict, data: MapData, checks: dict | None = None) -> list[Finding]:
    findings: list[Finding] = []
    graph = build_graph(networks, data)
    zones = [zone for zone in networks.get("zones") or [] if zone.get("inside")]
    objectives = [zone for zone in zones if zone.get("kind") in OBJECTIVE_KINDS]
    if "CaptureTheFlag" in name:
        # The flags stand in the bases: each has to be walked to from the other.
        objectives = [zone for zone in zones if zone.get("kind") in SPAWN_KINDS]
    fields = {zone["name"]: _field(graph, [("m", point) for point in zone["inside"]]) for zone in objectives}

    def reaches(zone: dict, objective: dict) -> bool:
        field = fields[objective["name"]]
        return any(("m", point) in field for point in zone["inside"])

    for zone in objectives:
        for objective in objectives:
            if zone is not objective and zone["name"] < objective["name"] and not reaches(zone, objective):
                findings.append(Finding(name, "unreachable", "error",
                                        f"{objective['name']} can't be walked to from {zone['name']}"))
    for zone, near in _far_mcoms(networks, data, graph, objectives):
        findings.append(Finding(name, "mcom-far", "warning",
                                f"{zone['name']} at ({', '.join(f'{value:.0f}' for value in zone['center'])}): the ways end "
                                f"{f'{near:.0f} m before it' if near < math.inf else 'on another floor'}"))
    for zone in zones:
        if zone.get("kind") in SPAWN_KINDS and objectives and not any(reaches(zone, o) for o in objectives):
            findings.append(Finding(name, "spawn-cut-off", "warning",
                                    f"no objective can be walked to from {zone['name']}"))

    for mesh_name, network in (("", networks), (" of the vehicles", networks.get("vehicle") or {})):
        for path, point, index, *_ in network.get("attach") or []:
            node = data.node(int(path), int(point))
            if node is None or math.dist(node.pos, network["points"][index][:3]) > JUNCTION_FAR:
                findings.append(Finding(name, "far-junction", "error",
                                        f"waypoint {path}:{point} isn't at its point of the mesh{mesh_name}"))

    junctions = defaultdict(list)
    for attach in networks.get("attach") or []:
        junctions[int(attach[0])].append((int(attach[1]), int(attach[2])))
    for index, path in sorted(data.paths.items()):
        if path.vehicles:
            continue
        ways = len({point for point, _ in junctions[index]}) + len({link[0] for node in path.nodes for link in node.links})
        if ways < 2:
            findings.append(Finding(name, "dead-end", "warning",
                                    f"foot path {index} ({len(path.nodes)} waypoints) has {ways} ways out"))

    points = networks.get("points") or []
    mesh: dict = defaultdict(list)
    for edge in networks.get("edges") or []:
        mesh[("m", edge[0])].append((("m", edge[1]), edge[2]))
        mesh[("m", edge[1])].append((("m", edge[0]), edge[2]))
    for index, attached in sorted(junctions.items()):
        if index not in data.paths or not _walkable(data.paths[index]):
            continue
        attached.sort()
        for (point_a, mesh_a), (point_b, mesh_b) in zip(attached, attached[1:]):
            if mesh_a == mesh_b or math.dist(points[mesh_a][:3], points[mesh_b][:3]) >= NO_ENTER_RANGE:
                continue
            limit = NO_ENTER_RANGE + SPLIT_DETOUR
            if _field(mesh, [("m", mesh_a)], limit).get(("m", mesh_b), math.inf) > limit:
                findings.append(Finding(name, "split-junctions", "info",
                                        f"path {index} points {point_a} and {point_b}: mesh points {mesh_a} and "
                                        f"{mesh_b} close, but not over the mesh"))

    for node in boats.open_landings(data):
        findings.append(Finding(name, "boat-end", "warning",
                                f"path {node.path} ends at ({node.pos[0]:.0f}, {node.pos[1]:.0f}, {node.pos[2]:.0f}) without an "
                                f"exit: the driver stays in the boat"))

    blocked = (checks or {}).get("blockedJunctions") or []
    for attach in networks.get("attach") or [] if blocked else []:
        if len(attach) < 5:
            continue
        point, waypoint = points[int(attach[2])], attach[4]
        if any(math.dist(entry[:3], point[:3]) <= CHECK_MATCH and math.dist(entry[3:6], waypoint[:3]) <= CHECK_MATCH
               for entry in blocked):
            findings.append(Finding(name, "blocked-junction", "warning",
                                    f"path {attach[0]} point {attach[1]} at ({waypoint[0]:.0f}, {waypoint[1]:.0f}, "
                                    f"{waypoint[2]:.0f}): the way onto the mesh is blocked in the game"))
    return findings


def _load(file: Path) -> dict:
    return json.loads(file.read_text(encoding="utf-8")) if file.is_file() else {}


def load_known(file: Path = KNOWN) -> dict[str, str]:
    """The known findings (their keys) with what to trace for each ("" if nothing). Plain keys are accepted too."""
    known = {}
    for entry in _load(file).get("known") or []:
        if isinstance(entry, str):
            known[entry] = ""
        else:
            known[entry["finding"]] = entry.get("todo") or ""
    return known


def load_tasks(file: Path = KNOWN) -> list[dict]:
    """More things to trace no check finds: {"map", "todo"}."""
    return list(_load(file).get("tasks") or [])


def write_known(keys: list[str], file: Path = KNOWN) -> None:
    """The findings as known, keeping the todos and tasks written so far."""
    data = _load(file)
    todos = load_known(file)
    data["known"] = [{"finding": key, "todo": todos.get(key, "")} for key in sorted(keys)]
    data.setdefault("tasks", [])
    file.write_text(json.dumps(data, indent=1, ensure_ascii=False) + "\n", encoding="utf-8")


def todo_list(findings: list[Finding], known: dict[str, str], tasks: list[dict]) -> list[str]:
    """What to trace, by level: the todos of the known findings still found, the tasks, and the known findings that are
    gone (fixed: to be removed from the file)."""
    found = {finding.key for finding in findings}
    by_map: dict[str, list[str]] = defaultdict(list)
    # The same todo for several findings (stubs of one stairway) once, with their count.
    counts: dict[tuple[str, str, str], int] = defaultdict(int)
    for key, todo in sorted(known.items()):
        name, _, rest = key.partition(": ")
        if key not in found:
            by_map[name].append(f"  [fixed] {rest} (remove it from lint_known.json)")
        elif todo:
            counts[(name, rest.split(":")[0], todo)] += 1
    for (name, kind, todo), count in counts.items():
        by_map[name].append(f"  [{kind}{f' x{count}' if count > 1 else ''}] {todo}")
    for task in tasks:
        by_map[task["map"]].append(f"  [task] {task['todo']}")
    lines = []
    for name in sorted(by_map):
        lines.append(name)
        lines.extend(by_map[name])
    return lines


def lint(names: list[str], navzones_dir: Path, mapfiles: Path, census_dir: Path | None = None) -> list[Finding]:
    """census_dir: where the checks of the game are (census/<map>.checks.json), for blocked-junction."""
    findings = []
    for name in names:
        networks = shared.load(navzones_dir / f"{name}.json")
        checks_file = census_dir / f"{name}.checks.json" if census_dir is not None else None
        checks = json.loads(checks_file.read_text(encoding="utf-8")) if checks_file and checks_file.is_file() else None
        findings.extend(lint_map(name, networks, MapData.load(mapfiles / f"{name}.map"), checks))
    return findings


def all_maps(navzones_dir: Path, mapfiles: Path) -> list[str]:
    """The levels with a mesh and a waypoint-file."""
    return [file.stem for file in sorted(navzones_dir.glob("*.json")) if (mapfiles / f"{file.stem}.map").is_file()]
