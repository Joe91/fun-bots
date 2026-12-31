"""The paths of a level trimmed at the mesh: the bots walk the mesh in the zones and the paths between them.

The mesh (navzones.py) covers the objectives (capture points, MCOMs) and the spawns of the game. In there the bots walk
it freely, the paths lead from one area of the mesh to the next (NavRoutes.lua finds the way over both). This trims the
paths of a level (as they were recorded, with links) for that:

1. Foot paths lose their waypoints on the mesh in the zones: what is left are the pieces between the areas. A piece
   keeps the first waypoint on the mesh at each end, the junction with the mesh there. A piece shorter than MIN_LENGTH
   between two waypoints on the same part of the mesh is dropped (the mesh leads there). A path that never comes onto
   the mesh stays whole.
2. Foot paths need no names any more ("Objectives"): the bots find their way by the mesh and the waypoints. Their first
   waypoint has "Nav": {"Length": metres} instead, the mark of a trimmed level. The paths with an action (arming an
   MCOM, getting into a vehicle) and the ways to a vehicle or a beacon are dropped: the bots do that on the mesh.
3. Links stay where both waypoints are left, the others are dropped (the mesh is the way there).
4. Foot paths that lead nowhere are dropped, again until there is none: fewer than two ways out (a waypoint on the mesh,
   a link to a path that is left). A stub that touches the mesh once, a branch off a single link, a path without any
   connection: a bot on it would walk to its end and back.
5. Once the mesh is made with the junctions: a loose end (no junction, no link) is attached to the closest usable point
   of the mesh up to navzones.LOOSE_RANGE away, else the path is cut back to its outermost junction or link (cut_loose).
   Then again without the paths that lead nowhere, with the junctions the mesh really has, and without short foot
   paths (under SHORTCUT_LENGTH) whose ends the mesh connects about as well (prune_unattached). Junctions and links
   within PLACE_DISTANCE along a path are one way out.

Vehicle paths stay as they are, with their names: the vehicles still find their way by them, and the soldiers walk the
roads (land vehicle paths) too where they lead to the target (the mesh gets junctions with them). Their links to dropped
foot waypoints are dropped.

The waypoint-file as it is now is the only source: a level that is cut already is cut again with the paths recorded
since (foot paths without "Nav"). The paths that are cut already stay as they are (they may have been edited in the
game), nothing drops or shortens them; only the new ones are trimmed. Their links to the old ones are kept. The new
paths also teach the mesh (recorded_nodes): where one walks from one part of the mesh into another the census didn't
connect (a ramp, stairs), the mesh gets a connection along its waypoints.

A waypoint is on the mesh where a point of a part the bots can use (MIN_PART points) is close (MESH_DISTANCE, on the same
floor) and it lies inside of the circle of an area of the census.

    python -m funbots_debug.census navpaths MP_012_ConquestSmall0 [--write] [--db ../../mod.db]
"""

from __future__ import annotations

import heapq
import json
import math
import sqlite3
from collections import defaultdict
from dataclasses import dataclass, field
from pathlib import Path

from ..paths.mapfile import MapData, Node, PathData
from .navzones import BEFORE_OFFSET, RECORDED_OFFSET, in_polygon

MESH_DISTANCE = 4.0       # A waypoint this close to a point of the mesh (horizontally)...
FLOOR_HEIGHT = 1.5        # ...and on its floor is on the mesh...
COVER_MARGIN = 0.5        # ...if it lies at least this far inside of the circle of an area.
MIN_PART = 10             # Same as NavZones.lua: parts of the mesh with fewer points get no junctions.
LOOP_CLOSE = 30.0         # A looping path whose ends are this close is walked over from its last waypoint to its first.
MIN_LENGTH = 10.0         # Shorter pieces between two waypoints on the same part of the mesh: the mesh leads there.
SHORTCUT_LENGTH = 50.0    # A shorter foot path whose ends the mesh connects with a way at most SHORTCUT_DETOUR times as
SHORTCUT_DETOUR = 1.5     # long (plus SHORTCUT_SLACK metres) is dropped once the mesh is made: a bit at the edge of an
SHORTCUT_SLACK = 20.0     # area that only irritates. Stairs the mesh doesn't see stay (it leads far around or not).
PLACE_DISTANCE = 10.0     # Junctions and links of a path this close along it are one way out (_places).
FUNCTION_WORDS = ("vehicle", "beacon", "interact")  # Names of the ways to something to do.

MESH_ROW = "@mesh"  # The one row of <map>_navzones in mod.db: the whole mesh (NavZones.lua).

Vertex = tuple[int, int]  # path, point


@dataclass
class Result:
    data: MapData
    kept: int = 0  # foot paths that never come onto the mesh
    pieces: int = 0  # pieces of foot paths between areas of the mesh
    on_mesh: int = 0  # foot paths all on the mesh
    short: int = 0  # pieces dropped: shorter than MIN_LENGTH where the mesh connects their ends
    functions: int = 0  # ways to something to do dropped (actions, vehicles, beacons)
    vehicles: int = 0  # vehicle paths kept as they are
    links: int = 0  # links kept (each direction counted)
    lost_links: int = 0  # links to dropped waypoints
    dead_ends: int = 0  # foot paths dropped that lead nowhere (fewer than two ways out)
    shortcuts: int = 0  # short foot paths dropped whose ends the mesh connects
    cut_ends: int = 0  # foot paths cut back to their outermost junction or link (a loose end)
    cut_before: int = 0  # foot paths that were cut already (kept as they are)
    dropped: dict[int, str] = field(default_factory=dict)  # old path -> why it's gone
    protected: set[int] = field(default_factory=set)  # paths (new numbers) that were cut already: never dropped or cut


class Mesh:
    """The points of the mesh in buckets: is a waypoint on it, on which part."""

    def __init__(self, navzones: dict, cell: float = 10.0):
        self.cell = cell
        self.points = navzones.get("points") or []
        parent = list(range(len(self.points)))

        def find(index: int) -> int:
            while parent[index] != index:
                parent[index] = parent[parent[index]]
                index = parent[index]
            return index

        for edge in navzones.get("edges") or []:
            parent[find(int(edge[0]))] = find(int(edge[1]))
        self.part = [find(index) for index in range(len(self.points))]
        self.sizes: dict[int, int] = defaultdict(int)
        for part in self.part:
            self.sizes[part] += 1
        # Where the census measured: discs [x, z, radius] of all areas.
        self.discs: list[list[float]] = []
        self.polygons: list[list] = []
        for area in list(navzones.get("zones") or []) + list(navzones.get("areas") or []):
            if area.get("discs"):
                self.discs += [[float(disc[0]), float(disc[1]), float(disc[2])] for disc in area["discs"]]
            elif area.get("polygon"):
                self.polygons.append(area["polygon"])
            elif area.get("radius"):
                center = area.get("center") or [0.0, 0.0, 0.0]
                self.discs.append([float(center[0]), float(center[2]), float(area["radius"])])
        self.buckets: dict[tuple[int, int], list[int]] = defaultdict(list)
        for index, point in enumerate(self.points):
            self.buckets[self._key(point)].append(index)

    def _key(self, pos) -> tuple[int, int]:
        return math.floor(pos[0] / self.cell), math.floor(pos[2] / self.cell)

    def point_of(self, pos, distance: float = MESH_DISTANCE) -> int | None:
        """The closest point of a usable part on the floor of the position, up to distance away (horizontally)."""
        x, z = self._key(pos)
        best = None
        for d_x in (-1, 0, 1):
            for d_z in (-1, 0, 1):
                for index in self.buckets.get((x + d_x, z + d_z), []):
                    point = self.points[index]
                    if abs(point[1] - pos[1]) > FLOOR_HEIGHT or self.sizes[self.part[index]] < MIN_PART:
                        continue
                    horizontal = math.hypot(point[0] - pos[0], point[2] - pos[2])
                    if horizontal <= distance and (best is None or horizontal < best[0]):
                        best = (horizontal, index)
        return best[1] if best else None

    def covered(self, pos) -> bool:
        return any(math.hypot(disc[0] - pos[0], disc[1] - pos[2]) <= disc[2] - COVER_MARGIN for disc in self.discs) \
            or any(in_polygon(polygon, pos[0], pos[2]) for polygon in self.polygons)

    def on_mesh(self, pos) -> bool:
        return self.point_of(pos) is not None and self.covered(pos)


def _is_function(path: PathData) -> bool:
    """The way to something to do: an action on it (arm an MCOM, get into a vehicle), or named so."""
    if any(node.data.get("Action") for node in path.nodes):
        return True
    return any(word in name.lower() for name in path.objectives for word in FUNCTION_WORDS)


LOOSE_RANGE = 15.0  # Same as navzones.LOOSE_RANGE: an end this close to the mesh gets a junction there.


def _near_ends(mesh: Mesh, nodes: list[Node]) -> set[int]:
    """The ends of a path close enough to the mesh to get a junction there (navzones._attach_loose)."""
    return {point for point in {1, len(nodes)} if mesh.point_of(nodes[point - 1].pos, LOOSE_RANGE) is not None}


def _length(positions: list) -> float:
    return sum(math.dist(a, b) for a, b in zip(positions, positions[1:]))


def _pieces(path: PathData, on: list[bool]) -> list[list[int]]:
    """The runs of waypoints off the mesh, with the waypoint on the mesh at each end where there is one. Point
    numbers from 1. A closed loop is walked around once, from a waypoint on the mesh."""
    count = len(path.nodes)
    order = list(range(1, count + 1))
    if count > 2 and path.loops and path.gap <= LOOP_CLOSE:
        first_on = next(index for index in order if on[index - 1])
        order = order[first_on - 1:] + order[:first_on - 1] + [first_on]
    pieces = []
    run: list[int] = []
    before: int | None = None
    for point in order:
        if not on[point - 1]:
            run.append(point)
            continue
        if run:
            pieces.append(([before] if before is not None else []) + run + [point])
            run = []
        before = point
    if run:
        pieces.append(([before] if before is not None else []) + run)
    return pieces


def is_cut(path: PathData) -> bool:
    """A foot path that was cut already (its first waypoint has "Nav")."""
    return not path.vehicles and "Nav" in path.first.data




def recorded_nodes(data: MapData) -> dict[str, dict]:
    """The foot paths of the file that aren't cut yet (recorded since the last cut, or all of a level never cut), as
    waypoints of the census (census["nodes"]): the mesh gets connections along them where they walk from one of its
    parts into another (navzones._trace_edges). Numbered from RECORDED_OFFSET."""
    return {str(RECORDED_OFFSET + index): {"points": [list(node.pos) for node in path.nodes],
                                           "inputs": [node.input for node in path.nodes],
                                           "vehicles": [], "objectives": path.objectives}
            for index, path in data.paths.items()
            if path.nodes and not path.vehicles and not is_cut(path) and not _is_function(path)}


def with_recorded(census: dict, data: MapData) -> dict:
    """The census with the paths recorded since the last cut among its waypoints (recorded_nodes), and the ones from
    before the cut (census["recorded"], store.recorded_paths)."""
    before = {str(BEFORE_OFFSET + int(path)): entry for path, entry in (census.get("recorded") or {}).items()}
    recorded = recorded_nodes(data)
    if not recorded and not before:
        return census
    return dict(census, nodes={**(census.get("nodes") or {}), **before, **recorded})


def trim(data: MapData, navzones: dict) -> Result:
    mesh = Mesh(navzones)
    result = Result(MapData(info=data.info))
    paths: dict[int, PathData] = {}
    moved: dict[Vertex, Vertex] = {}  # old waypoint -> new one
    sources: dict[int, list[Vertex]] = {}  # new path -> its old waypoints
    ends: dict[int, set[int]] = {}  # new foot path -> its points on the mesh (its junctions to be)

    def add(nodes: list[Node], old: list[Vertex], loops: bool, keep_data: bool) -> int:
        number = len(paths) + 1
        new_nodes = []
        for point, (node, vertex) in enumerate(zip(nodes, old), start=1):
            node_data = {key: value for key, value in node.data.items() if key not in ("Links", "LinkMode")} \
                if keep_data else {}
            new_nodes.append(Node(number, point, node.pos, node.input, node_data))
            moved.setdefault(vertex, (number, point))
        path = PathData(number, new_nodes)
        path.loops = loops
        if not keep_data:
            # The mark of a trimmed foot path (a level is trimmed once, from the paths as recorded).
            new_nodes[0].data["Nav"] = {"Length": round(_length([node.pos for node in nodes]), 1)}
        paths[number] = path
        sources[number] = old
        return number

    for index, path in sorted(data.paths.items()):
        if not path.nodes:
            continue
        if path.vehicles:
            add(path.nodes, [(index, node.point) for node in path.nodes], path.loops, True)
            result.vehicles += 1
            continue
        if is_cut(path):
            # Cut already: as it is (an edit in the game stays), only without names (the mesh has the objectives).
            number = add(path.nodes, [(index, node.point) for node in path.nodes], path.loops, True)
            paths[number].objectives = []
            ends[number] = {node.point for node in path.nodes if mesh.on_mesh(node.pos)} | _near_ends(mesh, path.nodes)
            result.protected.add(number)
            result.cut_before += 1
            continue
        if _is_function(path):
            result.functions += 1
            result.dropped[index] = "the way to something to do"
            continue
        on = [mesh.on_mesh(node.pos) for node in path.nodes]
        if not any(on):
            number = add(path.nodes, [(index, node.point) for node in path.nodes], path.loops, False)
            ends[number] = _near_ends(mesh, path.nodes)
            result.kept += 1
            continue
        if all(on):
            result.on_mesh += 1
            result.dropped[index] = "all on the mesh"
            continue
        made = 0
        for points in _pieces(path, on):
            if len(points) < 2:
                continue
            positions = [path.nodes[point - 1].pos for point in points]
            first, last = on[points[0] - 1], on[points[-1] - 1]
            if first and last and _length(positions) < MIN_LENGTH:
                a, b = mesh.point_of(positions[0]), mesh.point_of(positions[-1])
                if a is not None and b is not None and mesh.part[a] == mesh.part[b]:
                    result.short += 1
                    continue
            number = add([path.nodes[point - 1] for point in points], [(index, point) for point in points], False, False)
            ends[number] = {new for new, point in enumerate(points, start=1) if on[point - 1]} \
                | _near_ends(mesh, [path.nodes[point - 1] for point in points])
            result.pieces += 1
            made += 1
        if not made:
            result.dropped[index] = "only short pieces where the mesh leads"

    # Links between the waypoints that are left, both ways.
    for number, path in paths.items():
        for node, vertex in zip(path.nodes, sources[number]):
            old = data.node(*vertex)
            links = []
            for link in old.links if old is not None else []:
                target = moved.get(link)
                if target is None or target[0] == number:
                    result.lost_links += 1
                    continue
                links.append(target)
            node.set_links(list(dict.fromkeys(node.links + links)))
    for number, path in paths.items():
        for node in path.nodes:
            for target in node.links:
                back = paths[target[0]].nodes[target[1] - 1]
                if (number, node.point) not in back.links:
                    back.set_links(back.links + [(number, node.point)])
    result.data.paths = _prune(paths, ends, result)
    result.links = sum(len(node.links) for path in result.data.paths.values() for node in path.nodes)
    return result


def _mesh_distance(networks: dict, start: int, goal: int, limit: float) -> float:
    """Metres over the mesh from point to point (inf beyond limit or where it doesn't lead)."""
    points = networks.get("points") or []
    neighbours: dict[int, list[tuple[int, float]]] = networks.setdefault("_neighbours", {})
    if not neighbours:
        for edge in networks.get("edges") or []:
            a, b = int(edge[0]), int(edge[1])
            length = float(edge[2]) if edge[2] is not None else math.dist(points[a][:3], points[b][:3])
            neighbours.setdefault(a, []).append((b, length))
            neighbours.setdefault(b, []).append((a, length))
    best = {start: 0.0}
    queue = [(0.0, start)]
    while queue:
        cost, point = heapq.heappop(queue)
        if point == goal:
            return cost
        if cost > best.get(point, math.inf) or cost > limit:
            continue
        for other, length in neighbours.get(point, []):
            if cost + length < best.get(other, math.inf):
                best[other] = cost + length
                heapq.heappush(queue, (cost + length, other))
    return math.inf


def prune_unattached(result: Result, networks: dict) -> int:
    """Again with the junctions the mesh really has (navzones.build can leave a waypoint on the mesh without one: too far
    from its point, a point the checks removed), and without short foot paths (SHORTCUT_LENGTH) whose first and last
    junction the mesh connects about as well (SHORTCUT_DETOUR): bits at the edge of an area, they only irritate. Returns
    how many paths were dropped: then the mesh has to be made again (the paths are numbered anew)."""
    ends: dict[int, set[int]] = {index: set() for index, path in result.data.paths.items() if not path.vehicles}
    junctions: dict[int, list[tuple[int, int]]] = defaultdict(list)
    for entry in networks.get("attach") or []:
        if int(entry[0]) in ends:
            ends[int(entry[0])].add(int(entry[1]))
            junctions[int(entry[0])].append((int(entry[1]), int(entry[2])))
    shortcuts = set()
    for index, entries in junctions.items():
        path = result.data.paths[index]
        length = _length([node.pos for node in path.nodes])
        if length >= SHORTCUT_LENGTH or len(entries) < 2 or index in result.protected:
            continue
        first, last = min(entries)[1], max(entries)[1]
        limit = SHORTCUT_DETOUR * length + SHORTCUT_SLACK
        if first == last or _mesh_distance(networks, first, last, limit) <= limit:
            shortcuts.add(index)
    result.shortcuts += len(shortcuts)
    before = result.dead_ends
    result.data.paths = _prune(result.data.paths, ends, result, shortcuts)
    return result.dead_ends - before + len(shortcuts)


def _places(path: PathData, points: set[int]) -> int:
    """How many places the waypoints connect: the ones within PLACE_DISTANCE along the path are one (two junctions
    next to each other are one way out)."""
    count = 0
    start = None
    walked = 0.0
    for index, node in enumerate(path.nodes, start=1):
        if index > 1:
            walked += math.dist(path.nodes[index - 2].pos, node.pos)
        if index in points and (start is None or walked - start > PLACE_DISTANCE):
            count += 1
            start = walked
    return count


def thin_junctions(data: MapData, networks: dict) -> int:
    """One junction per place of a foot path (PLACE_DISTANCE along it): the one closest to the end of the path. Two
    junctions next to each other with different points of the mesh let the bots go off the mesh at the one and onto it
    at the other, again and again. Junctions onto different parts of the mesh stay: the path is the way between them
    (a gap of 8 m between two islands, recorded by census connect). Returns how many were dropped."""
    attach = networks.get("attach") or []
    owner: dict[int, int] = {}

    def part(point: int) -> int:
        owner.setdefault(point, point)
        while owner[point] != point:
            owner[point] = owner[owner[point]]
            point = owner[point]
        return point

    for edge in networks.get("edges") or []:
        owner[part(int(edge[0]))] = part(int(edge[1]))
    by_path: dict[int, list] = defaultdict(list)
    for entry in attach:
        path = data.paths.get(int(entry[0]))
        if path is not None and not path.vehicles:
            by_path[int(entry[0])].append(entry)
    drop = set()
    for index, entries in by_path.items():
        path = data.paths[index]
        count = len(path.nodes)
        along = [0.0]
        for a, b in zip(path.nodes, path.nodes[1:]):
            along.append(along[-1] + math.dist(a.pos, b.pos))
        entries.sort(key=lambda entry: int(entry[1]))
        cluster: list = []
        for entry in entries + [None]:
            if entry is not None and cluster and along[int(entry[1]) - 1] - along[int(cluster[0][1]) - 1] <= PLACE_DISTANCE:
                cluster.append(entry)
                continue
            by_part: dict[int, list] = defaultdict(list)
            for item in cluster:
                by_part[part(int(item[2]))].append(item)
            for twins in by_part.values():
                if len(twins) > 1:
                    keep = min(twins, key=lambda item: min(int(item[1]) - 1, count - int(item[1])))
                    drop.update(id(item) for item in twins if item is not keep)
            cluster = [entry] if entry is not None else []
    networks["attach"] = [entry for entry in attach if id(entry) not in drop]
    return len(drop)


def loose_ends(data: MapData) -> list[list]:
    """The ends of the foot paths without a link: the mesh attaches them where it has no junction for them
    (navzones.build(..., loose=...), up to navzones.LOOSE_RANGE away). [path, point, position, inward]: inward are the
    waypoints after the end up to LOOSE_RANGE along the path, [point, position, metres along], where the junction may
    be instead (the end in a house, the mesh in the alley behind its window). Not past the middle of the path, nor
    within PLACE_DISTANCE of its other end: on a short one the junction went next to the one of the other end, and one
    of them was dropped as the twin of the other (thin_junctions): the path was a dead end (XP3_Valley rush path 56,
    11 m)."""
    result = []
    for index, path in data.paths.items():
        if path.vehicles:
            continue
        nodes = path.nodes
        length = sum(math.dist(a.pos, b.pos) for a, b in zip(nodes, nodes[1:]))
        limit = min(LOOSE_RANGE, length / 2.0, length - PLACE_DISTANCE)
        for order in ({nodes[0].point: nodes, nodes[-1].point: list(reversed(nodes))}).values():
            if order[0].links:
                continue
            inward = []
            along = 0.0
            for before, node in zip(order, order[1:-1]):
                along += math.dist(before.pos, node.pos)
                if along > limit or node.links:
                    break
                inward.append([node.point, list(node.pos), round(along, 2)])
            result.append([index, order[0].point, list(order[0].pos), inward])
    return result


def cut_loose(result: Result, networks: dict) -> int:
    """Foot paths whose end still has neither a junction nor a link: cut back to the outermost waypoints that have one
    (a bot would walk the rest to its end and back). Returns how many were cut: then the mesh has to be made again."""
    junctions: dict[int, set[int]] = defaultdict(set)
    for entry in networks.get("attach") or []:
        junctions[int(entry[0])].add(int(entry[1]))
    cuts: dict[int, tuple[int, int]] = {}
    for index, path in result.data.paths.items():
        if path.vehicles or index in result.protected:
            continue
        connected = junctions[index] | {node.point for node in path.nodes if node.links}
        count = len(path.nodes)
        if not connected or (1 in connected and count in connected):
            continue
        cuts[index] = (min(connected), max(connected))
    if not cuts:
        return 0
    # Waypoint numbers of the cut paths anew, the links to them with them.
    moved: dict[tuple[int, int], tuple[int, int]] = {}
    for index, (first, last) in cuts.items():
        for point in range(first, last + 1):
            moved[(index, point)] = (index, point - first + 1)
    paths: dict[int, PathData] = {}
    for index, path in result.data.paths.items():
        first, last = cuts.get(index, (1, len(path.nodes)))
        nodes = []
        for node in path.nodes[first - 1:last]:
            data = {key: value for key, value in node.data.items() if key != "Nav"}
            fresh = Node(index, node.point - first + 1, node.pos, node.input, data)
            links = []
            for link in node.links:
                if link[0] in cuts:
                    link = moved.get(link)
                if link is not None:
                    links.append(link)
            fresh.set_links(links)
            nodes.append(fresh)
        cut = PathData(index, nodes)
        cut.loops = path.loops if index not in cuts else False
        if "Nav" in path.first.data:
            nodes[0].data["Nav"] = {"Length": round(_length([node.pos for node in nodes]), 1)}
        paths[index] = cut
    result.data.paths = paths
    result.cut_ends += len(cuts)
    return len(cuts)


def _prune(paths: dict[int, PathData], ends: dict[int, set[int]], result: Result,
           drop: set[int] = frozenset()) -> dict[int, PathData]:
    """Without the foot paths that lead nowhere: fewer than two ways out, again and again (the next one may lead nowhere
    now). A way out is a waypoint on the mesh (a junction) or a link to a path that is left (a vehicle path always is).
    So no stub that only touches the mesh once, no branch off a single link, no path without any connection: a bot on
    it would walk to its end and back. The paths are numbered anew, their links with them."""
    alive = set(paths) - (set(drop) - result.protected)
    changed = True
    while changed:
        changed = False
        for number in sorted(alive):
            if number not in ends or number in result.protected:
                continue  # A vehicle path, or one that was cut already.
            linked = {node.point for node in paths[number].nodes
                      if any(target in alive for target, _ in node.links)}
            points = ends[number] | linked
            # Connected at both its ends: a way between them however short (a few metres from the mesh of a spawn to a
            # road, XP5_002 rush: as one place it was dropped with every cut). Two ends on the same mesh: a shortcut,
            # prune_unattached drops those.
            nodes = paths[number].nodes
            both_ends = len(nodes) > 1 and nodes[0].point in points and nodes[-1].point in points
            if not both_ends and _places(paths[number], points) < 2:
                alive.discard(number)
                result.dead_ends += 1
                changed = True
    new_index = {old: new for new, old in enumerate(sorted(alive), start=1)}
    kept: dict[int, PathData] = {}
    for old, new in new_index.items():
        path = paths[old]
        nodes = []
        for node in path.nodes:
            fresh = Node(new, node.point, node.pos, node.input, dict(node.data))
            fresh.set_links([(new_index[target], point) for target, point in node.links if target in new_index])
            nodes.append(fresh)
        kept[new] = PathData(new, nodes)
    result.protected = {new_index[old] for old in result.protected if old in new_index}
    return kept


def attach_nodes(data: MapData) -> dict[int, dict]:
    """The waypoints as the mesh needs them to attach (navzones.build(census, attach=...)). The foot paths and the roads
    (land vehicle paths) are the ways between the areas ("nav"): parts of the mesh without one and without an objective
    are dropped."""
    return {index: {"points": [list(node.pos) for node in path.nodes], "vehicles": path.vehicles,
                    "objectives": path.objectives, "nav": not path.vehicles or path.vehicles == ["land"]}
            for index, path in data.paths.items()}


def summary(result: Result, before: MapData, verbose: bool = False) -> str:
    old_count = sum(len(path.nodes) for path in before.paths.values())
    new_count = sum(len(path.nodes) for path in result.data.paths.values())
    lines = [
        f"{len(before.paths)} paths ({old_count} waypoints) -> {len(result.data.paths)} paths ({new_count} waypoints)",
        f"  foot paths: {result.kept} off the mesh kept whole, {result.pieces} pieces between areas of the mesh, "
        f"{result.on_mesh} all on the mesh dropped, {result.short} short pieces dropped where the mesh leads",
        f"  ways to something to do dropped: {result.functions}, vehicle paths kept: {result.vehicles}",
        f"  links: {result.links} kept, {result.lost_links} to dropped waypoints",
        f"  foot paths dropped that lead nowhere (a stub, a branch off one link, no connection): {result.dead_ends}",
    ]
    if result.cut_before:
        lines.insert(1, f"  {result.cut_before} foot paths cut already, kept as they are; "
                        f"{len(recorded_nodes(before))} recorded since, trimmed")
    if verbose:
        for index, reason in sorted(result.dropped.items()):
            lines.append(f"    dropped path {index} ({', '.join(before.paths[index].objectives) or '-'}): {reason}")
    return "\n".join(lines)


def write_db(db: Path, name: str, data: MapData, networks: dict, navzones: Path | None = None) -> None:
    """The waypoints and the networks of one level into mod.db (tables <name>_table and <name>_navzones), as the
    fun-bots-helper imports them. The tables of the other levels stay untouched. navzones: the folder of the meshes, for
    the shared part of a section (shared.py, table <Level>_navzones)."""
    from . import shared
    if networks.get("base") and navzones is None:
        raise ValueError(f"{name}: a section without the folder of its shared mesh")
    contents = shared.rows(name, networks, navzones)
    # The game-server and the debug-server read it as well: wait for them.
    connection = sqlite3.connect(db, timeout=30.0)
    try:
        with connection:
            table = f"{name}_table"
            connection.execute(f"DROP TABLE IF EXISTS {table}")
            connection.execute(f"CREATE TABLE {table} (id INTEGER PRIMARY KEY AUTOINCREMENT, pathIndex INTEGER, "
                               "pointIndex INTEGER, transX FLOAT, transY FLOAT, transZ FLOAT, inputVar INTEGER, "
                               "data TEXT)")
            rows = []
            for line in data.dumps().splitlines()[1:]:
                items = line.split(";", 6)
                rows.append((int(items[0]), int(items[1]), float(items[2]), float(items[3]), float(items[4]),
                             int(items[5]), items[6] if len(items) > 6 else ""))
            connection.executemany(f"INSERT INTO {table} (pathIndex, pointIndex, transX, transY, transZ, inputVar, "
                                   "data) VALUES (?, ?, ?, ?, ?, ?, ?)", rows)
            for zones, content in contents.items():
                connection.execute(f"DROP TABLE IF EXISTS {zones}")
                connection.execute(f"CREATE TABLE {zones} (name TEXT, data TEXT)")
                connection.execute(f"INSERT INTO {zones} (name, data) VALUES (?, ?)",
                                   (MESH_ROW, json.dumps(content, separators=(",", ":"))))
    finally:
        connection.close()
