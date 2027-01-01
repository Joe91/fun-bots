"""The walking mesh of a level, generated from the grids of a census, with the zones as labels on its points.

Inside a capture zone, around an MCOM, in a base the bots move freely instead of following waypoints. For that the
level gets a mesh over the areas of its census: a few points (about every SPACING metres) and the straight walkable
connections between them. The fine grid of the census (report.area_graph) is only needed to make it, the mesh itself is
small. Areas overlap (rush: the bases of one stage lie at the MCOMs of the other), so all grids are put onto one lattice
first (_Merged) and there is one mesh, the zones are lists of its points.

1. The walkable surfaces of the grids and their connections (report.area_graph), on one lattice. Only the parts the
   waypoints reach are kept, so roofs and closed rooms don't get points.
2. Every surface gets its distance to the next wall or edge (clearance).
3. Points: the surfaces with the most clearance first, each at least SPACING away from the points so far.
4. Every surface belongs to the point it is closest to, walking (a Voronoi-diagram along the surfaces). Points whose
   areas touch are connected, with the shortest way between them on the grid, straightened where a straight line is
   walkable. So the mesh is connected wherever the grid is.
5. Each point knows whether it is in a zone, indoors, how much cover is around it and whether it needs crouching. Each
   zone lists its points.
6. The waypoints are attached where they enter, leave or end in the areas: those are the junctions between the paths
   and the mesh ([path, point, mesh-point, walking distance, position of the waypoint, corners of the way from the
   mesh-point towards the waypoint]).

Deathmatch (the whole arena is one area, MapCensus.lua): points and connections also right on the recorded paths (_anchors,
_recorded_edges), a point there has how many times the paths come by as its 7th value, a connection its paths as its 8th:
the bots walk on along them (NavZones:Stroll).

Format (version 2): {map, spacing, points, edges, attach, stats, vehicle: {points, edges, attach, stats},
zones: [{name, kind, center, radius, zone, inside: [points], vehicleInside: [vehicle-points]}],
areas: [{name, kind, center, radius, discs, inside: [points]}]}. The areas are the parts of the mesh that are no zone
(spawns of kind "spawn", the ways from the spawns to their targets of kind "way"): only the cut (navpaths.py) uses
them.

Land vehicles get a mesh of their own ("vehicle"): the same way, with the VEHICLE profile (wide and open ground only,
fewer points), attached to the paths with "Vehicles".
"""

from __future__ import annotations

import heapq
import json
import math
from collections import Counter, defaultdict, deque
from dataclasses import dataclass
from pathlib import Path

from ..protocol import as_list
from .check import apply as check_apply
from .report import _Nodes, area_graph, capture_points

VERSION = 2               # 2: one mesh for the level, the zones as labels on its points.
SPACING = 5.0             # Metres between the points.
MIN_CLEARANCE = 0.5       # Points only where the next wall is at least this far away.
WALL_COST = 4.0           # Ways along walls (clearance below MIN_CLEARANCE) cost this much more.
MIN_COMPONENT = 20        # Walkable parts with fewer surfaces are ignored.
MCOM_ZONE = 20.0          # Metres around an MCOM that count as its zone.
BASE_ZONE = 40.0          # Metres around an HQ that count as the base.
SPAWN_ZONE = 25.0         # Metres around the spawns of a spawn area that count as its zone.
SPAWN_HEIGHT = 1.0        # A spawn (on the ground) is on the surface this close above or below it.
SPAWN_ALIVE = 8.0         # A part of the mesh this close to a spawn stays (_drop_dead_parts).
CLOSED_PART = 20          # A part no path leads out of with fewer points goes, even with a spawn or in a zone: without it the
                          # bots take the path next to them (XP4_Quake Rush: they never got off a spawn 5 m below the way).
CROUCH_HEADROOM = 1.7     # Less headroom: crouching.
COVER_RANGE = 3           # Cells in each of the 8 directions that are checked for cover.
ATTACH_HEIGHT = 1.0       # A waypoint belongs to a surface this close below or above it...
ROAD_ATTACH_HEIGHT = 3.0  # ...a waypoint of a land vehicle path (where the vehicle was) this close.
STEP_HEIGHT = 0.6         # Same as report.STEP_HEIGHT: what a straight line may step up or down per cell.
CORNER_SHIFT = 2          # Cells a corner of a way may move to where it has more room (_center_corners).
CORNER_ROOM = 1.0         # A corner with this much room (metres, also along its lines) stays where it is.
STAIR_SLOPE = 0.45        # Stairs: from this rise per metre on, and this many metres up between two corners...
STAIR_RISE = 0.15
STAIR_LEVEL = 0.3         # ...after a stretch with less than this. Coming onto them at more than 40 degrees (cosine),
STAIR_ANGLE = 0.77
STAIR_RUN = 2.0           # to the direction of their first metres,
STAIR_BACK = 3            # the way first leads to their foot: so many cells back at most,
STAIR_FOOT = 0.6          # and so far below the first corner on them.
WIDTH_MAX = 6.0           # Metres to both sides of a connection that are checked for free ground (_widths)...
WIDTH_STEP = 0.5          # ...in steps of this, one digit each (0 to WIDTH_MAX / WIDTH_STEP, as a letter from 10 on).
MERGE_HEIGHT = 0.5        # Surfaces of the same cell from overlapping areas this close in height are the same.
MESH_ONLY = ("spawn", "way")  # Kinds of areas that are no zones, only mesh (spawns, the ways from them to the targets).

# Land vehicles: wide and open ground only.
VEHICLE_CLEARANCE = 1.8   # Metres to the next wall (half the width of a tank, and some).
VEHICLE_NORMAL_Y = 0.75   # Slopes up to about 41 degrees.
VEHICLE_HEADROOM = 4.0    # Under a roof only with this much space.


@dataclass(frozen=True)
class Profile:
    """What a network is made for."""

    spacing: float          # Metres between the points.
    point_clearance: float  # Points only where the next wall is at least this far away.
    line_clearance: float   # Straight lines only over cells with more clearance than this (0: off the walls).
    wall_clearance: float   # Ways over cells with less clearance cost WALL_COST times as much.
    attach_range: float     # A waypoint is attached to a surface of the network up to this far away.
    attach_distance: float  # Junctions more than this far (walking) from their network-point are left out.
    # Without a surface there (stairs down into a metro the census didn't measure): the end of a path is attached
    # straight to the closest point on its floor up to this far away (0: never).
    attach_fallback: float = 0.0


SOLDIER = Profile(SPACING, MIN_CLEARANCE, 0.0, MIN_CLEARANCE, 1.0, 20.0, 8.0)
FALLBACK_HEIGHT = 1.5     # The floor of a waypoint for attach_fallback: points this far above or below it...
FALLBACK_CLEARANCE = 1.0  # ...and this far from the next wall (not squeezed in a corner the bots don't get out of).
VEHICLE = Profile(10.0, VEHICLE_CLEARANCE, VEHICLE_CLEARANCE, VEHICLE_CLEARANCE, 6.0, 30.0)

# Flags of a point.
IN_ZONE = 1
INDOOR = 2
CROUCH = 4

Surface = tuple[int, int, int]  # row, column, layer


class _Area:
    """The grid of one area of the census, with what the generator needs of it."""

    def __init__(self, area: dict):
        self.area = area
        self.step = float(area["step"])
        self.x0 = float(area["x0"])
        self.z0 = float(area["z0"])
        self.center = as_list(area.get("center"))
        self.surfaces, self.links = area_graph(area)
        self.by_cell: dict[tuple[int, int], list[Surface]] = defaultdict(list)
        for key in self.surfaces:
            self.by_cell[(key[0], key[1])].append(key)

    def pos(self, key: Surface) -> tuple[float, float, float]:
        row, column, _ = key
        return self.x0 + column * self.step, self.surfaces[key][0], self.z0 + row * self.step

    def cell_of(self, x: float, z: float) -> tuple[int, int]:
        return round((z - self.z0) / self.step), round((x - self.x0) / self.step)

    def surface_at(self, pos: list[float], height: float = ATTACH_HEIGHT) -> Surface | None:
        best = None
        for key in self.by_cell.get(self.cell_of(pos[0], pos[2]), []):
            difference = abs(self.surfaces[key][0] - pos[1])
            if difference <= height and (best is None or difference < best[0]):
                best = (difference, key)
        return best[1] if best else None

    def distance(self, a: Surface, b: Surface) -> float:
        return math.dist(self.pos(a), self.pos(b))


def _clearance(grid: _Area) -> dict[Surface, float]:
    """Distance to the next surface that isn't connected to all four neighbours (a wall, an edge, a step)."""
    clearance: dict[Surface, float] = {}
    queue = deque()
    for key in grid.surfaces:
        if len(grid.links.get(key, [])) < 4:
            clearance[key] = 0.0
            queue.append(key)
    while queue:
        key = queue.popleft()
        for neighbour in grid.links.get(key, []):
            if neighbour not in clearance:
                clearance[neighbour] = clearance[key] + grid.step
                queue.append(neighbour)
    return clearance


def _components(grid: _Area, allowed: set[Surface] | None = None) -> list[set[Surface]]:
    seen: set[Surface] = set()
    components = []
    for start in grid.surfaces if allowed is None else allowed:
        if start in seen:
            continue
        component = {start}
        seen.add(start)
        queue = deque([start])
        while queue:
            for neighbour in grid.links.get(queue.popleft(), []):
                if neighbour not in seen and (allowed is None or neighbour in allowed):
                    seen.add(neighbour)
                    component.add(neighbour)
                    queue.append(neighbour)
        components.append(component)
    return components


def _place_points(grid: _Area, surfaces: set[Surface], clearance: dict[Surface, float],
                  components: list[set[Surface]], profile: Profile = SOLDIER,
                  first: list[Surface] | None = None) -> list[Surface]:
    """The surfaces with the most clearance first, each at least the spacing from the others (height counts double, so
    floors above each other get their own points). Every part gets at least one point. first: points that are set
    already (_anchors), the others keep the spacing from them."""
    spacing = profile.spacing
    candidates = sorted((key for key in surfaces if clearance.get(key, 0.0) >= profile.point_clearance),
                        key=lambda key: (-clearance[key], key))
    points: list[Surface] = []
    buckets: dict[tuple[int, int], list[tuple[float, float, float]]] = defaultdict(list)

    def free(pos: tuple[float, float, float]) -> bool:
        bucket = (math.floor(pos[0] / spacing), math.floor(pos[2] / spacing))
        for d_x in (-1, 0, 1):
            for d_z in (-1, 0, 1):
                for other in buckets.get((bucket[0] + d_x, bucket[1] + d_z), []):
                    if math.hypot(pos[0] - other[0], pos[2] - other[2], 2 * (pos[1] - other[1])) < spacing:
                        return False
        return True

    def add(key: Surface) -> None:
        pos = grid.pos(key)
        points.append(key)
        buckets[(math.floor(pos[0] / spacing), math.floor(pos[2] / spacing))].append(pos)

    for key in first or []:
        add(key)
    for key in candidates:
        if free(grid.pos(key)):
            add(key)
    taken = set(points)
    for component in components:
        if not component & taken:
            add(max(component, key=lambda key: (clearance.get(key, 0.0), key)))
    return points


def _cost(grid: _Area, clearance: dict[Surface, float], a: Surface, b: Surface, profile: Profile = SOLDIER) -> float:
    cost = grid.distance(a, b)
    return cost * WALL_COST if clearance.get(b, 0.0) < profile.wall_clearance else cost


def _regions(grid: _Area, points: list[Surface], clearance: dict[Surface, float], surfaces: set[Surface],
             profile: Profile = SOLDIER) -> tuple[dict[Surface, int], dict[Surface, float]]:
    """Every surface belongs to the point it's closest to, walking."""
    owner: dict[Surface, int] = {}
    distance: dict[Surface, float] = {}
    heap = [(0.0, index, key) for index, key in enumerate(points)]
    heapq.heapify(heap)
    while heap:
        cost, index, key = heapq.heappop(heap)
        if key in owner:
            continue
        owner[key] = index
        distance[key] = cost
        for neighbour in grid.links.get(key, []):
            if neighbour in surfaces and neighbour not in owner:
                heapq.heappush(heap, (cost + _cost(grid, clearance, key, neighbour, profile), index, neighbour))
    return owner, distance


def _grid_way(grid: _Area, clearance: dict[Surface, float], start: Surface, goal: Surface,
              allowed: set[int], owner: dict[Surface, int], profile: Profile = SOLDIER) -> list[Surface] | None:
    """Shortest way on the grid (A*), only over the surfaces of the allowed points."""
    goal_pos = grid.pos(goal)
    heap = [(math.dist(grid.pos(start), goal_pos), 0.0, start)]
    came: dict[Surface, Surface | None] = {start: None}
    costs = {start: 0.0}
    while heap:
        _, cost, key = heapq.heappop(heap)
        if key == goal:
            way = [key]
            while came[way[-1]] is not None:
                way.append(came[way[-1]])  # type: ignore[arg-type]
            return way[::-1]
        if cost > costs.get(key, math.inf):
            continue
        for neighbour in grid.links.get(key, []):
            if owner.get(neighbour) not in allowed:
                continue
            new_cost = cost + _cost(grid, clearance, key, neighbour, profile)
            if new_cost < costs.get(neighbour, math.inf):
                costs[neighbour] = new_cost
                came[neighbour] = key
                heapq.heappush(heap, (new_cost + math.dist(grid.pos(neighbour), goal_pos), new_cost, neighbour))
    return None


def _straight(grid: _Area, clearance: dict[Surface, float], a: Surface, b: Surface, profile: Profile = SOLDIER,
              allowed: set[Surface] | None = None) -> bool:
    """Whether a soldier (or vehicle) can move the straight line from a to b: every cell on the way has a surface
    connected to the one before, away from walls (except at both ends)."""
    ax, _, az = grid.pos(a)
    bx, _, bz = grid.pos(b)
    samples = max(1, math.ceil(math.hypot(bx - ax, bz - az) / (grid.step / 2)))
    current = a
    for index in range(1, samples + 1):
        t = index / samples
        cell = grid.cell_of(ax + (bx - ax) * t, az + (bz - az) * t)
        if cell == (current[0], current[1]):
            continue
        if cell == (b[0], b[1]):
            return b == current or b in grid.links.get(current, []) or _diagonal(grid, current, b)
        nxt = None
        y = grid.surfaces[current][0]
        for key in grid.by_cell.get(cell, []):
            if key in grid.links.get(current, []) or (abs(grid.surfaces[key][0] - y) <= STEP_HEIGHT and
                                                      _diagonal(grid, current, key)):
                nxt = key
                break
        if nxt is None or (allowed is not None and nxt not in allowed):
            return False
        value = clearance.get(nxt, 0.0)
        if value <= 0.0 or value < profile.line_clearance:
            return False
        current = nxt
    return current == b


def _diagonal(grid: _Area, a: Surface, b: Surface) -> bool:
    """Diagonal neighbours: connected over one of the two cells in between."""
    if abs(a[0] - b[0]) != 1 or abs(a[1] - b[1]) != 1:
        return False
    for middle in ((a[0], b[1]), (b[0], a[1])):
        for key in grid.by_cell.get(middle, []):
            links = grid.links.get(key, [])
            if a in links and b in links:
                return True
    return False


def _simplify(grid: _Area, clearance: dict[Surface, float], way: list[Surface], profile: Profile = SOLDIER,
              allowed: set[Surface] | None = None) -> list[Surface]:
    """Drops the corners of a way on the grid as long as the straight line stays walkable."""
    result = [way[0]]
    index = 0
    while index < len(way) - 1:
        reach = index + 1
        for candidate in range(len(way) - 1, index + 1, -1):
            if _straight(grid, clearance, way[index], way[candidate], profile, allowed):
                reach = candidate
                break
        result.append(way[reach])
        index = reach
    return result


def _line_room(grid: _Area, clearance: dict[Surface, float], a: Surface, b: Surface, profile: Profile = SOLDIER,
               allowed: set[Surface] | None = None) -> float | None:
    """As _straight, the least clearance of the cells the straight line from a to b crosses (inf if none in between);
    None where it isn't walkable."""
    ax, _, az = grid.pos(a)
    bx, _, bz = grid.pos(b)
    samples = max(1, math.ceil(math.hypot(bx - ax, bz - az) / (grid.step / 2)))
    current = a
    room = math.inf
    for index in range(1, samples + 1):
        t = index / samples
        cell = grid.cell_of(ax + (bx - ax) * t, az + (bz - az) * t)
        if cell == (current[0], current[1]):
            continue
        if cell == (b[0], b[1]):
            return room if (b == current or b in grid.links.get(current, []) or _diagonal(grid, current, b)) else None
        nxt = None
        y = grid.surfaces[current][0]
        for key in grid.by_cell.get(cell, []):
            if key in grid.links.get(current, []) or (abs(grid.surfaces[key][0] - y) <= STEP_HEIGHT and
                                                      _diagonal(grid, current, key)):
                nxt = key
                break
        if nxt is None or (allowed is not None and nxt not in allowed):
            return None
        value = clearance.get(nxt, 0.0)
        if value <= 0.0 or value < profile.line_clearance:
            return None
        room = min(room, value)
        current = nxt
    return room if current == b else None


def _center_corners(grid: _Area, clearance: dict[Surface, float], corners: list[Surface], profile: Profile = SOLDIER,
                    allowed: set[Surface] | None = None) -> list[Surface]:
    """Moves each corner of a simplified way (not its ends) up to CORNER_SHIFT cells to where the corner and both
    straight lines to its neighbours have the most room. _simplify keeps the farthest corner the line still passes,
    right at the end of what it goes round: MP_Subway conquest, a corner 0.1 m from the end of a barrier in the middle
    of a 1.5 m gap, 60-90 bots per round ran into the barrier."""
    result = list(corners)
    for index in range(1, len(result) - 1):
        before, corner, after = result[index - 1], result[index], result[index + 1]
        y = grid.surfaces[corner][0]

        def score(candidate: Surface) -> tuple[float, float] | None:
            first = _line_room(grid, clearance, before, candidate, profile, allowed)
            second = _line_room(grid, clearance, candidate, after, profile, allowed)
            if first is None or second is None:
                return None
            length = grid.distance(before, candidate) + grid.distance(candidate, after)
            return min(first, second, clearance.get(candidate, 0.0)), -length

        best, best_score = corner, score(corner)
        if best_score is None or best_score[0] >= CORNER_ROOM:
            continue
        for d_row in range(-CORNER_SHIFT, CORNER_SHIFT + 1):
            for d_column in range(-CORNER_SHIFT, CORNER_SHIFT + 1):
                for candidate in grid.by_cell.get((corner[0] + d_row, corner[1] + d_column), []):
                    if candidate == corner or abs(grid.surfaces[candidate][0] - y) > STEP_HEIGHT \
                            or (allowed is not None and candidate not in allowed):
                        continue
                    value = score(candidate)
                    # More room only: the shortest way among equal ones stays where it was.
                    if value is not None and value[0] > best_score[0]:
                        best, best_score = candidate, value
        result[index] = best
    return result


def _slope(a: tuple, b: tuple) -> float:
    return (b[1] - a[1]) / max(0.1, math.hypot(b[0] - a[0], b[2] - a[2]))


def _foot(grid: _Area, clearance: dict[Surface, float], before: Surface, corner: Surface, up: list[Surface],
          profile: Profile, allowed: set[Surface] | None) -> Surface | None:
    """The spot at the foot of stairs, straight before the first step, for a way from before that gets onto them at corner
    and leads up over these surfaces. None if it comes about straight already, or there is no room for it."""
    first, here = grid.pos(before), grid.pos(corner)
    if _slope(here, grid.pos(up[0])) < STAIR_SLOPE or grid.pos(up[0])[1] - here[1] < STAIR_RISE \
            or abs(_slope(first, here)) > STAIR_LEVEL:
        return None
    # The direction of the flight: to where it still climbs, up to STAIR_RUN away.
    top = here
    for last, key in zip([corner, *up], up):
        if _slope(grid.pos(last), grid.pos(key)) < STAIR_SLOPE or math.dist(here[::2], top[::2]) >= STAIR_RUN:
            break
        top = grid.pos(key)
    run = math.dist(here[::2], top[::2])
    x, z = (top[0] - here[0]) / run, (top[2] - here[2]) / run
    came = math.dist(first[::2], here[::2])
    if (here[0] - first[0]) * x + (here[2] - first[2]) * z >= STAIR_ANGLE * came:
        return None

    def floor(away: float, aside: float = 0.0) -> Surface | None:
        cell = grid.cell_of(here[0] - x * away - z * aside, here[2] - z * away + x * aside)
        keys = [key for key in grid.by_cell.get(cell, []) if (allowed is None or key in allowed)
                and -STAIR_FOOT <= grid.surfaces[key][0] - here[1] <= 0.05]
        return max(keys, key=lambda key: grid.surfaces[key][0]) if keys else None

    # Back down to where the ground is level, one step of the grid more if there is room.
    step = grid.step
    for count in range(1, STAIR_BACK + 1):
        near, far = floor(count * step), floor((count + 1) * step)
        if near is None:
            return None
        if far is not None and abs(grid.surfaces[near][0] - grid.surfaces[far][0]) > 0.1:
            continue
        best, best_score = None, (0.0, 0.0)
        for key, back in ((far, 1.0), (near, 0.0)):
            if key is None or key in (before, corner):
                continue
            rooms = [_line_room(grid, clearance, before, key, profile, allowed),
                     _line_room(grid, clearance, key, corner, profile, allowed)]
            if None in rooms:
                continue
            score = (min(*rooms, clearance.get(key, 0.0), CORNER_ROOM), back)
            if best is None or score > best_score:
                best, best_score = key, score
        return best
    return None


def _onto_stairs(grid: _Area, clearance: dict[Surface, float], corners: list[Surface], profile: Profile = SOLDIER,
                 allowed: set[Surface] | None = None) -> list[Surface]:
    """The simplified way with a corner at the foot of the stairs it leads over (_foot), going there and back. From the
    side it met the second or third step: the bots walked past beside the stairs (XP1_003 Rush MCOM 1)."""
    result = list(corners)
    for _ in range(2):
        way = result[:1]
        for index in range(1, len(result)):
            if index < len(result) - 1:
                foot = _foot(grid, clearance, way[-1], result[index], result[index + 1:], profile, allowed)
                if foot is not None:
                    way.append(foot)
            way.append(result[index])
        result = way[::-1]
    return result


def _listed(entries: list | None, ends: list[float]) -> bool:
    """Whether the connection between the two positions (a + b) is one of the entries (either way round, check.MATCH)."""
    a, b = ends[:3], ends[3:]
    for entry in entries or []:
        if (math.dist(entry[:3], a) <= 0.3 and math.dist(entry[3:], b) <= 0.3) or \
                (math.dist(entry[:3], b) <= 0.3 and math.dist(entry[3:], a) <= 0.3):
            return True
    return False


def _cover(grid: _Area, key: Surface) -> int:
    """In how many of the 8 directions a wall is within COVER_RANGE cells (at chest height, or no floor)."""
    blocked = 0
    for d_row, d_column in ((0, 1), (1, 1), (1, 0), (1, -1), (0, -1), (-1, -1), (-1, 0), (-1, 1)):
        current = key
        for _ in range(COVER_RANGE):
            target = (current[0] + d_row, current[1] + d_column)
            y = grid.surfaces[current][0]
            nxt = next((other for other in grid.by_cell.get(target, [])
                        if abs(grid.surfaces[other][0] - y) <= STEP_HEIGHT
                        and (other in grid.links.get(current, []) or _diagonal(grid, current, other))), None)
            if nxt is None:
                blocked += 1
                break
            current = nxt
    return blocked


def _zone_test(census: dict, area: dict):
    """Whether a position is inside the zone of the objective of the area: the measured shape of the capture point,
    its radius, or MCOM_ZONE around an MCOM."""
    center = as_list(area.get("center"))
    if area.get("kind") == "mcom":
        return (lambda x, z: math.hypot(x - center[0], z - center[2]) <= MCOM_ZONE), f"{MCOM_ZONE:.0f} m around the MCOM"
    spawns = [as_list(pos) for pos in as_list(area.get("spawns"))]
    if spawns:
        return (lambda x, z: any(math.hypot(x - pos[0], z - pos[2]) <= SPAWN_ZONE for pos in spawns)), \
            f"{SPAWN_ZONE:.0f} m around {len(spawns)} spawns"
    if area.get("kind") == "base":
        return (lambda x, z: math.hypot(x - center[0], z - center[2]) <= BASE_ZONE), f"{BASE_ZONE:.0f} m around the HQ"
    point = next((point for point in capture_points(census)
                  if not point["inactive"] and not point.get("hq")
                  and str(point.get("objective") or point.get("name")) == str(area.get("name"))), None)
    if point is None:
        radius = float(area.get("radius") or 0)
        return (lambda x, z: math.hypot(x - center[0], z - center[2]) <= radius), "the whole area"
    if point["zoneCells"]:
        # Where players were inside, and within the measured radius where nobody was ever seen outside: the cells
        # with players inside lie along the waypoints, the zone goes beyond them.
        cell = point["cell"]
        radius = point["radius"]
        inside_cells = point["zoneCells"]
        outside_cells = point["outsideCells"] - inside_cells

        def inside(x: float, z: float) -> bool:
            key = (math.floor(x / cell), math.floor(z / cell))
            if key in inside_cells:
                return True
            return math.hypot(x - center[0], z - center[2]) <= radius and key not in outside_cells

        return inside, f"measured: radius {radius:.0f} m, {len(inside_cells)} cells inside, " \
            f"{len(outside_cells)} outside"
    radius = point["radius"]
    return (lambda x, z: math.hypot(x - center[0], z - center[2]) <= radius), \
        f"radius {radius:.0f} m ({'measured' if point['samples'] else 'not measured'})"


def _round(pos) -> list[float]:
    return [round(value, 2) for value in pos]


def _least_clearance(grid: _Area, clearance: dict[Surface, float], a: Surface, b: Surface) -> float | None:
    """The least clearance on the straight line from a to b, both ends included; None where a soldier can't walk it."""
    ax, _, az = grid.pos(a)
    bx, _, bz = grid.pos(b)
    samples = max(1, math.ceil(math.hypot(bx - ax, bz - az) / (grid.step / 2)))
    current = a
    least = clearance.get(a, 0.0)
    for index in range(1, samples + 1):
        t = index / samples
        cell = grid.cell_of(ax + (bx - ax) * t, az + (bz - az) * t)
        if cell == (current[0], current[1]):
            continue
        y = grid.surfaces[current][0]
        links = grid.links.get(current, [])
        nxt = next((key for key in grid.by_cell.get(cell, [])
                    if key in links or (abs(grid.surfaces[key][0] - y) <= STEP_HEIGHT and _diagonal(grid, current, key))),
                   None)
        if nxt is None:
            return None
        least = min(least, clearance.get(nxt, 0.0))
        current = nxt
    return least if current == b else None


def _side_width(grid: _Area, clearance: dict[Surface, float], a: Surface, b: Surface, side: int) -> int:
    """How far the whole line from a to b can be moved to one side (1: right, -1: left, seen from a) over free ground,
    in WIDTH_STEP. Right at the wall a line touches the cells next to it, the ones farther away don't."""
    ax, _, az = grid.pos(a)
    bx, _, bz = grid.pos(b)
    length = math.hypot(bx - ax, bz - az)
    if length < grid.step:
        return 0
    # Right of the direction (dx, dz) is (dz, -dx).
    nx, nz = side * (bz - az) / length * WIDTH_STEP, -side * (bx - ax) / length * WIDTH_STEP

    def beside(key: Surface, x: float, z: float) -> Surface | None:
        """The surface of the cell at x, z, on from key (a neighbour, on its floor)."""
        cell = grid.cell_of(x, z)
        if cell == (key[0], key[1]):
            return key
        for other in grid.by_cell.get(cell, []):
            if other in grid.links.get(key, []) or (abs(grid.surfaces[other][0] - grid.surfaces[key][0]) <= STEP_HEIGHT
                                                    and _diagonal(grid, key, other)):
                return other
        return None

    first, second = a, b
    steps = 0
    for step in range(1, int(WIDTH_MAX / WIDTH_STEP) + 1):
        first = beside(first, ax + nx * step, az + nz * step)
        second = beside(second, bx + nx * step, bz + nz * step) if first is not None else None
        least = _least_clearance(grid, clearance, first, second) if first is not None and second is not None else None
        if least is None or (least <= 0.0 and steps > 0):
            break
        if least > 0.0:
            steps = step
    return steps


def _widths(grid: _Area, clearance: dict[Surface, float], points: list, edges: list) -> str:
    """The free ground beside each connection: two digits (left and right, seen from its first point) for each straight
    piece of it, from corner to corner. The bots walk next to each other on it and straight over open ground
    (NavZones.lua, _Lanes)."""
    keys = [grid.surface_at(point[:3], 0.2) for point in points]
    result = []
    for edge in edges:
        way = [keys[edge[0]], *(grid.surface_at(corner, 0.2) for corner in edge[3]), keys[edge[1]]]
        for a, b in zip(way, way[1:]):
            if a is None or b is None or _least_clearance(grid, clearance, a, b) is None:
                result.append("00")
                continue
            for side in (-1, 1):
                result.append("0123456789abcdefghijklmnopqrstuvwxyz"[_side_width(grid, clearance, a, b, side)])
    return "".join(result)


def rooms(census: dict) -> dict:
    """What the census measured beside the waypoints (MapCensus.lua, _ProbeRoom), for the mesh file: path -> [sum of x + z
    of its waypoints, two digits per waypoint]."""
    return {path: [entry["sum"], "".join(f"{left}{right}" for left, right in zip(entry["left"], entry["right"]))]
            for path, entry in (census.get("rooms") or {}).items()}


@dataclass
class _Ground:
    """What a network stands on: its surfaces, points and the connections of the grid between them."""

    surfaces: set[Surface]
    parts: int
    points: list[Surface]
    owner: dict[Surface, int]
    distance: dict[Surface, float]
    edges: list
    centered: list
    visits: list[int]
    stops: dict[int, list[tuple[int, int]]]


def _kept(grid: _Area, allowed: set[Surface], walked: list, nodes: _Nodes, profile: Profile, cover: bool,
          attached: tuple[list, _Nodes] | None, spawns: list | None) -> list[set[Surface]]:
    """The parts of the allowed surfaces somebody gets to: a path walks there or ends there, the game spawns there."""
    components = [component for component in _components(grid, allowed) if len(component) >= MIN_COMPONENT]
    seeds = {key for _, _, _, key in walked if key is not None}
    for pos in spawns or []:
        key = grid.surface_at(pos, SPAWN_HEIGHT)
        if key is not None:
            seeds.add(key)
    if cover:
        seeds |= _path_end_seeds(grid, components, seeds, [(walked, nodes)] + ([attached] if attached else []), profile)
    kept = [component for component in components if component & seeds]
    if not kept and components and cover:
        kept = [max(components, key=len)]
    return kept


def _split_before(walked: list) -> tuple[list, list]:
    """The paths from before the cut only join what the grid doesn't (_trace_edges): as ways of their own over open
    ground the bots got stuck on them (XP1_001 rush: twice as often)."""
    before = [entry for entry in walked if BEFORE_OFFSET <= entry[0] < RECORDED_OFFSET]
    return [entry for entry in walked if not BEFORE_OFFSET <= entry[0] < RECORDED_OFFSET], before


def _connect(grid: _Area, clearance: dict[Surface, float], surfaces: set[Surface], points: list[Surface],
             owner: dict[Surface, int], profile: Profile, keep_corners: list | None, wanted=None) -> tuple[list, list]:
    """Connections between points whose areas touch (wanted(a, b): only these), and the ones with moved corners."""
    pairs = set()
    for key in surfaces:
        for neighbour in grid.links.get(key, []):
            a, b = owner.get(key), owner.get(neighbour)
            if a is not None and b is not None and a != b:
                pairs.add((min(a, b), max(a, b)))
    if wanted is not None:
        pairs = {pair for pair in pairs if wanted(*pair)}
    edges = []
    centered = []
    for a, b in sorted(pairs):
        way = _grid_way(grid, clearance, points[a], points[b], {a, b}, owner, profile)
        if way is None:
            continue
        corners = _simplify(grid, clearance, way, profile, surfaces)
        # The length (what the connection costs the routes) is the one of the corners of _simplify: moved corners make
        # the walk a little longer, the ways around a spot seemed longer than through it (XP1_003 rush: twice the bots
        # on the stairs at (274, 96, -140) and stuck there).
        straight = [grid.pos(key) for key in corners]
        length = sum(math.dist(p, q) for p, q in zip(straight, straight[1:]))
        ends = _round(grid.pos(points[a])) + _round(grid.pos(points[b]))
        if not _listed(keep_corners, ends):
            moved = _center_corners(grid, clearance, corners, profile, surfaces)
            if moved != corners:
                corners = moved
                centered.append(ends)
        if profile is SOLDIER:
            corners = _onto_stairs(grid, clearance, corners, profile, surfaces)
        positions = [grid.pos(key) for key in corners]
        edges.append([a, b, round(length, 1), [_round(pos) for pos in positions[1:-1]]])
    return edges, centered


def _network(grid: _Area, clearance: dict[Surface, float], allowed: set[Surface],
             walked: list[tuple[int, int, list[float], Surface | None]], nodes: _Nodes, inside, profile: Profile,
             cover: bool, attached: tuple[list, _Nodes] | None = None, spawns: list | None = None,
             keep_corners: list | None = None, recorded: bool = False, ground: _Ground | None = None) -> dict:
    """Points, connections and junctions over the allowed surfaces. walked: the waypoints in the area that choose the
    parts that are kept and get attached ([path, point, position, surface]). attached: other waypoints to attach instead
    (walked, nodes), e.g. the paths cut at the zones (navpaths.py), while the parts still come from the census.
    spawns: where the game spawns soldiers (on the ground), they keep their parts as well. keep_corners: connections
    ([a, b] positions, check.py "blockedCentered") the check found blocked with moved corners (_center_corners): they
    keep the corners of _simplify, the next check decides on those. recorded: points and connections right on the
    recorded paths (_anchors, _recorded_edges). ground: the points and connections are there already (shared.py)."""
    if ground is None:
        kept = _kept(grid, allowed, walked, nodes, profile, cover, attached, spawns)
        surfaces = set().union(*kept) if kept else set()
        walked, before = _split_before(walked)
        anchors, visits, stops = _anchors(grid, surfaces, clearance, walked, profile) if recorded else ([], [], {})
        points = _place_points(grid, surfaces, clearance, kept, profile, anchors)
        owner, owner_distance = _regions(grid, points, clearance, surfaces, profile)
        edges, centered = _connect(grid, clearance, surfaces, points, owner, profile, keep_corners)
        parts = len(kept)
    else:
        walked, before = _split_before(walked)
        surfaces, parts, points = ground.surfaces, ground.parts, ground.points
        owner, owner_distance, centered = ground.owner, ground.distance, ground.centered
        visits, stops = ground.visits, ground.stops
        edges = [list(edge) for edge in ground.edges]
    if recorded:
        edges += _recorded_edges(grid, points, edges, walked, nodes, stops)
        if before:
            edges += _trace_edges(grid, owner, points, edges, before, nodes)
    elif cover:
        edges += _trace_edges(grid, owner, points, edges, walked + before, nodes)
    if cover:
        _lead_around(grid, clearance, owner, points, edges, profile)

    point_entries = []
    for index, key in enumerate(points):
        x, y, z = grid.pos(key)
        flags = 0
        if inside(x, z):
            flags |= IN_ZONE
        headroom = grid.surfaces[key][3]
        if key[2] > 0 and headroom >= 0:
            flags |= INDOOR
        if 0 <= headroom < CROUCH_HEADROOM:
            flags |= CROUCH
        point_entries.append([round(x, 2), round(y, 2), round(z, 2), round(clearance.get(key, 0.0), 1),
                              _cover(grid, key) if cover else 0, flags]
                             + ([visits[index]] if index < len(visits) else []))

    # Junctions with the waypoints: where a path enters, leaves or ends in the area.
    attach = []
    unattached = 0
    if attached is not None:
        walked, nodes = attached
    by_path: dict[int, list[tuple[int, list[float], Surface | None]]] = defaultdict(list)
    for path, point, pos, key in walked:
        by_path[path].append((point, pos, key))
    for path, entries in by_path.items():
        count = len(nodes.paths[path]["points"])
        points_in = {point for point, _, _ in entries}
        for point, pos, key in entries:
            ends_run = point - 1 not in points_in or point + 1 not in points_in or point in (1, count)
            if not ends_run:
                continue
            if key is None or key not in owner:
                key = _nearest_owned(grid, owner, pos, profile.attach_range)
            if key is None:
                fallback = _closest_point(grid, clearance, points, pos, profile.attach_fallback) \
                    if point in (1, count) and profile.attach_fallback > 0 else None
                if fallback is None:
                    unattached += 1
                else:
                    attach.append([path, point, fallback, round(math.dist(grid.pos(points[fallback]), pos), 1),
                                   _round(pos), []])
                continue
            # The way from the network-point to the waypoint, around walls (the action-node of an MCOM in a room).
            network = owner[key]
            if owner_distance[key] > profile.attach_distance:
                unattached += 1
                continue
            way = _grid_way(grid, clearance, points[network], key, {network}, owner, profile)
            corners = [_round(grid.pos(corner)) for corner in _simplify(grid, clearance, way, profile, surfaces)[1:]] \
                if way and len(way) > 1 else []
            attach.append([path, point, network, round(owner_distance[key] + math.dist(grid.pos(key), pos), 1),
                           _round(pos), corners])

    return {
        "points": point_entries,
        "edges": edges,
        "attach": attach,
        "centered": centered,
        "stats": {
            "kept": len(surfaces),
            "parts": parts,
            "points": len(points),
            "inZone": sum(1 for entry in point_entries if entry[5] & IN_ZONE),
            "edges": len(edges),
            "attached": len(attach),
            "unattached": unattached,
        },
    }


def _path_end_seeds(grid: _Area, components: list[set[Surface]], seeds: set[Surface], paths: list, profile: Profile
                    ) -> set[Surface]:
    """The parts of the ground a path ends at without a kept part in reach. A path cut at the mesh no longer walks over
    the ground there: after a new census the platform at the top of a ladder was gone (MP_012 rush, above MCOM 3)."""
    kept = set().union(*(component for component in components if component & seeds))
    ground = set().union(*components)
    result = set()
    for walked, nodes in paths:
        for path, point, pos, _ in walked:
            if point not in (1, len(nodes.paths[path]["points"])) \
                    or _nearest_owned(grid, kept, pos, profile.attach_range) is not None:
                continue
            key = _nearest_owned(grid, ground, pos, profile.attach_range)
            if key is not None:
                result.add(key)
    return result


def _closest_point(grid: _Area, clearance: dict[Surface, float], points: list[Surface], pos: list[float],
                   distance: float) -> int | None:
    """The point of the network closest to the position on its floor (FALLBACK_HEIGHT) with room around it
    (FALLBACK_CLEARANCE), up to the distance."""
    best = None
    for index, key in enumerate(points):
        x, y, z = grid.pos(key)
        if abs(y - pos[1]) > FALLBACK_HEIGHT or clearance.get(key, 0.0) < FALLBACK_CLEARANCE:
            continue
        horizontal = math.hypot(x - pos[0], z - pos[2])
        if horizontal <= distance and (best is None or horizontal < best[0]):
            best = (horizontal, index)
    return best[1] if best else None


def _nearest_owned(grid: _Area, owner: dict[Surface, int], pos: list[float], distance: float) -> Surface | None:
    """The surface of the network closest to the position, up to the distance away (horizontally) and 3 m up or down."""
    row, column = grid.cell_of(pos[0], pos[2])
    cells = math.ceil(distance / grid.step)
    best = None
    for d_row in range(-cells, cells + 1):
        for d_column in range(-cells, cells + 1):
            for key in grid.by_cell.get((row + d_row, column + d_column), []):
                if key not in owner:
                    continue
                x, y, z = grid.pos(key)
                horizontal = math.hypot(x - pos[0], z - pos[2])
                if horizontal <= distance and abs(y - pos[1]) <= 3.0 and (best is None or horizontal < best[0]):
                    best = (horizontal, key)
    return best[1] if best else None


LADDER_RISE = 1.5          # Waypoints that go up or down this much within LADDER_RUN horizontally: a ladder. The bots
LADDER_RUN = 0.5           # can't climb it on the mesh, the path stays (navpaths.py).


def _blocked(nodes: _Nodes, path: int, point: int) -> bool:
    """Whether the census found the way from the waypoint to the next one blocked at every height (a door that is
    closed, a wall that wasn't there when the path was recorded), or whoever recorded it swam there."""
    if any(nodes.swims(pos) for pos in nodes.paths[path]["points"][max(point - 1, 0):point + 1]):
        return True
    following = nodes.paths[path].get("next") or []
    if not 0 < point <= len(following):
        return False
    values = as_list(following[point - 1])
    return bool(values) and all(value is not False and value is not None for value in values)


def _jumps(nodes: _Nodes, path: int, point: int) -> bool:
    """Whether the waypoint is a jump (extra-mode 1 of its inputVar, NodeCollection.lua)."""
    inputs = nodes.paths[path].get("inputs") or []
    return 0 < point <= len(inputs) and (int(inputs[point - 1] or 0) >> 4) & 0xF == 1


def _ladder(positions: list) -> bool:
    """Whether the waypoints go up or down a ladder somewhere."""
    for index, start in enumerate(positions):
        for end in positions[index + 1:]:
            if math.hypot(end[0] - start[0], end[2] - start[2]) > LADDER_RUN:
                break
            if abs(end[1] - start[1]) >= LADDER_RISE:
                return True
    return False


DROP_RISE = 1.5            # From one waypoint to the next this much down (up), steeper than DROP_SLOPE (about 50 degrees,
DROP_SLOPE = 1.2           # stairs have 30 to 40): the person jumped down there, the way leads down only (XP1_003 rush:
                           # off the deck at MCOM 6, 7 m; the bots that took it up stood at the wall).


def _drop(positions: list) -> int | None:
    """0: no drop along the waypoints, 1: drops down in their order (a one-way connection from the first to the last),
    -1: against it, None: drops both ways (no way at all)."""
    ways = set()
    for start, end in zip(positions, positions[1:]):
        rise = end[1] - start[1]
        if abs(rise) >= DROP_RISE and abs(rise) > DROP_SLOPE * math.hypot(end[0] - start[0], end[2] - start[2]):
            ways.add(1 if rise < 0 else -1)
    if len(ways) > 1:
        return None
    return ways.pop() if ways else 0


# Paths of the census from this number on were recorded since the last cut (navpaths.recorded_nodes).
RECORDED_OFFSET = 100000
# From this one on: from before the cut, kept over a new census (store.recorded_paths).
BEFORE_OFFSET = 50000
# Two points this far apart in height that a path walks between (stairs, a ramp): the connection takes the way of the
# person also where the grid connects them. The straight line of the grid runs into the stairs, the check left it out
# and cut the floors apart (XP2_Factory Domination: b and c unreachable, once the census kept the floors of the steps).
TRACE_CLIMB = 1.0


def _trace_edges(grid: _Area, owner: dict[Surface, int], points: list[Surface], edges: list,
                 walked: list[tuple[int, int, list[float], Surface | None]], nodes: _Nodes) -> list:
    """Connections along the waypoints between parts of the network that the grid doesn't connect: stairs, jumps the
    vertical rays don't see. A path that walks from one part into another joins them, over its waypoints. Not up a
    ladder (_ladder): the bots can't climb it on the mesh, the cut keeps the path there. Not where the census found the
    way between two of its waypoints blocked (_blocked).
    Paths recorded since the last cut (RECORDED_OFFSET) show the way also within a part: a person walked there because
    the bots didn't get along (a ramp the mesh only reaches over its side, past a railing). Each stretch between two
    points becomes a connection along it: a new one, or the one of the grid between them takes the way of the person
    (the straight line of the grid ran into something the census didn't see). All paths do that between two points
    TRACE_CLIMB apart in height (stairs, a ramp)."""
    parent = list(range(len(points)))

    def find(index: int) -> int:
        while parent[index] != index:
            parent[index] = parent[parent[index]]
            index = parent[index]
        return index

    for a, b, *_ in edges:
        parent[find(a)] = find(b)
    grid_edges = {(min(edge[0], edge[1]), max(edge[0], edge[1])): edge for edge in edges}
    along: set[tuple[int, int]] = set()

    by_path: dict[int, dict[int, list[float]]] = defaultdict(dict)
    owned: dict[tuple[int, int], int] = {}
    for path, point, pos, key in walked:
        by_path[path][point] = pos
        key = key if key is not None and key in owner else _nearest_owned(grid, owner, pos, 1.0)
        if key is not None:
            owned[(path, point)] = owner[key]

    result = []
    for path, positions in by_path.items():
        last = None  # (point, network-point)
        for point in sorted(positions):
            network = owned.get((path, point))
            if network is None:
                continue
            # Only along waypoints that all lie in the areas: where the path leaves them in between, the corners
            # would skip that stretch (a straight line across), the navigation paths lead there.
            pair = (min(last[1], network), max(last[1], network)) if last is not None else None
            other = last is not None and last[1] != network and pair not in along
            recorded = other and path >= RECORDED_OFFSET
            climb = other and abs(grid.pos(points[last[1]])[1] - grid.pos(points[network])[1]) >= TRACE_CLIMB
            if last is not None and point - last[0] <= 40 and (find(last[1]) != find(network) or recorded or climb) \
                    and all(index in positions for index in range(last[0], point + 1)) \
                    and not _ladder([positions[index] for index in range(last[0], point + 1)]) \
                    and _drop([positions[index] for index in range(last[0], point + 1)]) is not None \
                    and not (pair in grid_edges and _drop([positions[index] for index in range(last[0], point + 1)])) \
                    and not any(_blocked(nodes, path, index) for index in range(last[0], point)):
                corners = [_round(positions[index]) for index in range(last[0], point + 1) if index in positions]
                way = [points_pos for points_pos in [grid.pos(points[last[1]])] + corners + [grid.pos(points[network])]]
                length = sum(math.dist(p, q) for p, q in zip(way, way[1:]))
                # 1: along waypoints, a way a person walked (the check of the mesh leaves it alone). Then the corners
                # (counted from 0) where the person jumped (the extra-mode of the waypoint): the bots jump there too.
                jumps = [number for number, index in enumerate(range(last[0], point + 1))
                         if _jumps(nodes, path, index)]
                # 7th: one way only (_drop), 1 from the first point to the second, -1 back.
                one_way = _drop([positions[index] for index in range(last[0], point + 1)])
                entry = [last[1], network, round(length, 1), corners, 1] + ([jumps] if jumps or one_way else []) \
                    + ([one_way] if one_way else [])
                if pair in grid_edges:
                    # The connection of the grid takes the way the person walked (both directions in the game).
                    grid_edges[pair][:] = entry
                else:
                    result.append(entry)
                parent[find(last[1])] = find(network)
                along.add(pair)
            last = (point, network)
    return result


LEAD_RANGE = 12.0          # The way from a point to the first waypoint of a connection: over the areas of points this close,
LEAD_DETOUR = 3.0          # at most this many times as long as the straight line, plus LEAD_SLACK metres.
LEAD_SLACK = 4.0


def _lead_around(grid: _Area, clearance: dict[Surface, float], owner: dict[Surface, int], points: list[Surface],
                 edges: list, profile: Profile) -> int:
    """The connections along waypoints begin and end at the points of the mesh: straight from there to the first waypoint
    and from the last one on, nobody walked that (XP5_004 Rush: through the handrail of stairs, half of the bots that got
    stuck). Where the ground doesn't connect that line, around it. Returns how many ends changed."""
    changed = 0
    for edge in edges:
        if len(edge) <= 4 or edge[4] != 1 or not edge[3]:
            continue
        for end in (0, 1):
            start = points[edge[end]]
            corner = edge[3][-1 if end else 0]
            goal = _nearest_owned(grid, owner, corner, 1.0)
            if goal is None or goal == start or abs(grid.pos(goal)[1] - corner[1]) > MERGE_HEIGHT \
                    or _straight(grid, clearance, start, goal, profile):
                continue
            here, there = grid.pos(start), grid.pos(goal)
            allowed = {index for index, key in enumerate(points) if math.dist(grid.pos(key), here) <= LEAD_RANGE}
            way = _grid_way(grid, clearance, start, goal, allowed, owner, profile)
            if way is None:
                continue
            corners = [_round(grid.pos(key)) for key in _simplify(grid, clearance, way, profile, owner)[1:-1]]
            line = [here, *corners, there]
            length, straight = sum(math.dist(p, q) for p, q in zip(line, line[1:])), math.dist(here, there)
            if not corners or length > LEAD_DETOUR * straight + LEAD_SLACK:
                continue
            if end:
                edge[3] = edge[3] + corners[::-1]
            else:
                edge[3] = corners + edge[3]
                if len(edge) > 5 and edge[5]:
                    edge[5] = [number + len(corners) for number in edge[5]]
            edge[2] = round(edge[2] + length - straight, 1)
            changed += 1
    return changed


# Deathmatch: the bots prefer the ways a person recorded (stairs, passages, jumps), so they are in the mesh as they are.
ARENA = "arena"           # The name of the area (MapCensus.lua: _ArenaArea, _ArenaDiscs).
ANCHOR_SPACING = 5.0      # Metres along a path between two points on it...
ANCHOR_SQUEEZED = 7.5     # ...up to this far if the waypoints there stand against a wall.
ANCHOR_SAME = 1.0         # A point of another path (or lap) this close is taken instead, from ANCHOR_MIN metres on...
ANCHOR_MIN = 2.5
ANCHOR_MERGE = 2.0        # ...and this close where a new one is due.
ANCHOR_SHARE = 3.5        # A point of another mode (shared.py) this close is taken where a new one is due: each mode gets
                          # the points on the paths of all, and where they lie close together beside a wall bots got
                          # stuck 8 times as often as elsewhere (0.9 % of the moves, 60 % of what the shared meshes had
                          # more than the ones before).
ANCHOR_ROOM = 1.0         # A new one with less room moves up to ANCHOR_SHIFT to where it has more.
ANCHOR_SHIFT = 1.0
RECORDED_LINE = 0.25      # Waypoints this close to the line between two others are left out of a connection.


def _roomier(grid: _Area, surfaces: set[Surface], clearance: dict[Surface, float], key: Surface,
             profile: Profile = SOLDIER) -> Surface:
    """The surface with the most room (up to ANCHOR_ROOM) a straight line away from this one, ANCHOR_SHIFT at most; the
    closest of several."""
    if clearance.get(key, 0.0) >= ANCHOR_ROOM:
        return key
    x, y, z = grid.pos(key)
    cells = math.ceil(ANCHOR_SHIFT / grid.step)
    best, best_score = key, (clearance.get(key, 0.0), 0.0)
    for d_row in range(-cells, cells + 1):
        for d_column in range(-cells, cells + 1):
            for other in grid.by_cell.get((key[0] + d_row, key[1] + d_column), []):
                there = grid.pos(other)
                away = math.hypot(there[0] - x, there[2] - z)
                score = min(clearance.get(other, 0.0), ANCHOR_ROOM), -away
                if other in surfaces and away <= ANCHOR_SHIFT and abs(there[1] - y) <= MERGE_HEIGHT and score > best_score \
                        and _straight(grid, clearance, key, other, profile, surfaces):
                    best, best_score = other, score
    return best


def _anchors(grid: _Area, surfaces: set[Surface], clearance: dict[Surface, float],
             walked: list[tuple[int, int, list[float], Surface | None]],
             profile: Profile, known: list[Surface] | None = None
             ) -> tuple[list[Surface], list[int], dict[int, list[tuple[int, int]]]]:
    """Points of the mesh on the paths, one every ANCHOR_SPACING metres; paths that run along each other share them.
    known: points that are there already (of other modes, shared.py), the paths share them as well, also a bit farther
    away (ANCHOR_SHARE), and the new ones keep off the walls (_roomier).
    Returns the points, how many times a path comes by each, and per path its waypoints at a point: (waypoint, index of
    the point)."""
    anchors: list[Surface] = list(known or [])
    visits: list[int] = [0] * len(anchors)
    stops: dict[int, list[tuple[int, int]]] = defaultdict(list)
    buckets: dict[tuple[int, int], list[int]] = defaultdict(list)
    by_path: dict[int, list[tuple[int, list[float], Surface | None]]] = defaultdict(list)
    for path, point, pos, key in walked:
        by_path[path].append((point, pos, key))

    others = len(anchors)

    def bucket(pos) -> tuple[int, int]:
        return math.floor(pos[0] / ANCHOR_SHARE), math.floor(pos[2] / ANCHOR_SHARE)

    for index, key in enumerate(anchors):
        buckets[bucket(grid.pos(key))].append(index)

    def closest(key: Surface, distance: float, share: float = 0.0) -> int | None:
        pos = grid.pos(key)
        cell = bucket(pos)
        found = []
        for d_x in (-1, 0, 1):
            for d_z in (-1, 0, 1):
                for index in buckets.get((cell[0] + d_x, cell[1] + d_z), []):
                    other = grid.pos(anchors[index])
                    away = math.hypot(other[0] - pos[0], other[2] - pos[2])
                    if away <= (max(distance, share) if index < others else distance) \
                            and abs(other[1] - pos[1]) <= MERGE_HEIGHT:
                        found.append((away, index))
        for _, index in sorted(found):
            if anchors[index] == key or _straight(grid, clearance, key, anchors[index], profile, surfaces):
                return index
        return None

    for path in sorted(by_path):
        entries = sorted(by_path[path])
        run = math.inf
        last_pos = last_point = None
        for number, (point, pos, key) in enumerate(entries):
            if last_point is not None:
                run = run + math.dist(last_pos, pos) if last_point == point - 1 else math.inf
            last_pos, last_point = pos, point
            if key is None or key not in surfaces:
                continue
            end = number + 1 == len(entries) or entries[number + 1][0] != point + 1
            if run < ANCHOR_MIN and not end:
                continue
            index = closest(key, ANCHOR_SAME)
            if index is None:
                if run < ANCHOR_SPACING and not end:
                    continue
                index = closest(key, ANCHOR_MERGE, ANCHOR_SHARE)
                if index is None:
                    if clearance.get(key, 0.0) < profile.point_clearance and run < ANCHOR_SQUEEZED and not end:
                        continue
                    if known is not None:
                        key = _roomier(grid, surfaces, clearance, key, profile)
                    index = len(anchors)
                    anchors.append(key)
                    visits.append(0)
                    buckets[bucket(grid.pos(key))].append(index)
            if stops[path] and stops[path][-1][1] == index and run != math.inf:
                continue  # Still at the point before (a path that stands still, its end next to its last point).
            visits[index] += 1
            stops[path].append((point, index))
            run = 0.0
    return anchors, visits, stops


def _thin(positions: list[list[float]], keep: set[int]) -> list[int]:
    """The indices of the positions a line needs to stay within RECORDED_LINE of all of them (Douglas-Peucker)."""
    result = {0, len(positions) - 1} | keep
    fixed = sorted(result)
    stack = list(zip(fixed, fixed[1:]))
    while stack:
        first, last = stack.pop()
        a, b = positions[first], positions[last]
        line = [b[i] - a[i] for i in range(3)]
        length = sum(value * value for value in line)
        worst = None
        for index in range(first + 1, last):
            offset = [positions[index][i] - a[i] for i in range(3)]
            share = max(0.0, min(1.0, sum(p * q for p, q in zip(offset, line)) / length)) if length > 0 else 0.0
            away = math.dist(offset, [share * value for value in line])
            if away > RECORDED_LINE and (worst is None or away > worst[0]):
                worst = (away, index)
        if worst is not None:
            result.add(worst[1])
            stack += [(first, worst[1]), (worst[1], last)]
    return sorted(result)


HOP_BACK = 0.6       # A soldier who is this close (m) to where it was before a jump ...
HOP_LENGTH = 12.0    # ... after at most this many metres didn't get over: it jumped at a wall and turned back.


def _cut_hops(stretch: list, jumps: set[int]) -> tuple[list, set[int]]:
    """A stretch of a recorded path without the jumps that led nowhere: XP3_Desert at (-309, 61, 62), somebody tried twice
    to get up a wall. The bots copied that, up to 12 of them stood there. A jump over a thin wall ends close by as well,
    but the soldier got there straight."""
    for jump in sorted(jumps):
        best = None
        for first in range(max(0, jump - 3), jump + 1):
            length = flat = 0.0
            for last in range(first + 1, len(stretch)):
                p, q = stretch[last - 1], stretch[last]
                length += math.dist(p, q)
                flat += math.hypot(q[0] - p[0], q[2] - p[2])
                if length > HOP_LENGTH:
                    break
                a = stretch[first]
                if last > jump and math.dist(a, q) < HOP_BACK and flat > 2 * math.hypot(q[0] - a[0], q[2] - a[2]) + 0.3 \
                        and (best is None or last - first > best[1] - best[0]):
                    best = (first, last)
        if best is not None:
            first, last = best
            rest = {index if index <= first else index - (last - first) for index in jumps
                    if index < first or index >= last}
            return _cut_hops(stretch[:first + 1] + stretch[last + 1:], {i for i in rest if i != first})
    return stretch, jumps


def _recorded_edges(grid: _Area, points: list[Surface], edges: list,
                    walked: list[tuple[int, int, list[float], Surface | None]], nodes: _Nodes,
                    stops: dict[int, list[tuple[int, int]]]) -> list:
    """The paths as connections between their points (_anchors), over their waypoints. They replace the ones of the grid
    between the same points. Left out are the stretches _trace_edges leaves out as well: outside of the areas, up a
    ladder, drops both ways, blocked in the census. The 8th value of a connection: the paths that run over it."""
    positions = {(path, point): pos for path, point, pos, _ in walked}
    known = {(min(edge[0], edge[1]), max(edge[0], edge[1])): edge for edge in edges}
    done: dict[tuple[int, int], list] = {}
    result = []
    for path, entries in sorted(stops.items()):
        for (first, a), (last, b) in zip(entries, entries[1:]):
            pair = (min(a, b), max(a, b))
            stretch = [positions.get((path, point)) for point in range(first, last + 1)]
            if a == b or None in stretch or _ladder(stretch) \
                    or any(_blocked(nodes, path, point) for point in range(first, last)):
                continue
            one_way = _drop(stretch)
            if one_way is None or (one_way and (pair in known or pair in done)):
                continue  # Down only, and there is a way both ways.
            # A jump at the last waypoint belongs to the stretch that starts there, else the bots jump twice.
            jumps = {index for index in range(len(stretch) - (last != entries[-1][0]))
                     if _jumps(nodes, path, first + index)}
            stretch, jumps = _cut_hops(stretch, jumps)
            # The ends are the points themselves (another path's, up to ANCHOR_MERGE away), a jump there stays a corner.
            way = [list(grid.pos(points[a]))] + stretch + [list(grid.pos(points[b]))]
            kept = _thin(way, {index + 1 for index in jumps})[1:-1]
            corners = [_round(way[index]) for index in kept]
            length = round(sum(math.dist(p, q) for p, q in zip(way, way[1:])), 1)
            old = done.get(pair)
            if old is not None and not old[6] and old[2] <= length:
                if path not in old[7]:
                    old[7].append(path)
                continue
            at = [number for number, index in enumerate(kept) if index - 1 in jumps]
            entry = [a, b, length, corners, 1, at, one_way, sorted({path, *(old[7] if old is not None else ())})]
            if old is not None:
                old[:] = entry
            elif pair in known:
                known[pair][:] = entry
                done[pair] = known[pair]
            else:
                result.append(entry)
                done[pair] = entry
    return result


MIN_PART = 10             # Same as NavZones.lua: parts of the mesh with fewer points get no junctions in the game.
REATTACH_DISTANCE = 6.0   # A junction on such a part is moved to the closest point of a bigger one this close (same as
REATTACH_FLOOR = 1.5      # navpaths.MATCH_DISTANCE) on its floor: the cut counted the waypoint as there.
REATTACH_MATCH = 0.3      # Same as check.MATCH: a blocked junction of the checks is at this point and waypoint.


def _reattach(network: dict, checks: dict | None = None) -> dict:
    """Junctions on islands of the mesh (fewer than MIN_PART points, left over where the checks of the game removed
    connections, a point that only owns the cells under the waypoint) onto the closest point of a part the bots can use:
    the cut (navpaths.py) took the waypoint to be there, and the game drops junctions on islands. Not onto a point the
    checks found the way from blocked (blockedJunctions: behind the side of an escalator)."""
    points = network.get("points") or []
    blocked = [entry for entry in (checks or {}).get("blockedJunctions") or []]

    def is_blocked(point: list, pos: list) -> bool:
        return any(math.dist(entry[:3], point[:3]) <= REATTACH_MATCH and math.dist(entry[3:], pos[:3]) <= REATTACH_MATCH
                   for entry in blocked)

    parent = list(range(len(points)))

    def find(index: int) -> int:
        while parent[index] != index:
            parent[index] = parent[parent[index]]
            index = parent[index]
        return index

    for edge in network.get("edges") or []:
        parent[find(int(edge[0]))] = find(int(edge[1]))
    sizes: dict[int, int] = defaultdict(int)
    for index in range(len(points)):
        sizes[find(index)] += 1
    moved = 0
    for entry in network.get("attach") or []:
        if sizes[find(int(entry[2]))] >= MIN_PART:
            continue
        pos = entry[4]
        best = None
        for index, point in enumerate(points):
            if abs(point[1] - pos[1]) > REATTACH_FLOOR or sizes[find(index)] < MIN_PART or is_blocked(point, pos):
                continue
            horizontal = math.hypot(point[0] - pos[0], point[2] - pos[2])
            if horizontal <= REATTACH_DISTANCE and (best is None or horizontal < best[0]):
                best = (horizontal, index)
        if best is not None:
            entry[2] = best[1]
            entry[3] = round(math.dist(points[best[1]][:3], pos), 1)
            entry[5] = []
            moved += 1
    if moved:
        network["stats"] = dict(network.get("stats") or {}, reattached=moved)
    return network


PAST_WAYPOINT = 0.8        # Metres: a connection passes a waypoint this close.
PAST_DISTANCE = 1.5        # A junction with a point at least this far away can lead back past its waypoint.


def _segment_distance(pos: list, a: list, b: list) -> float:
    step = [b[i] - a[i] for i in range(3)]
    square = sum(value * value for value in step)
    t = max(0.0, min(1.0, sum((pos[i] - a[i]) * step[i] for i in range(3)) / square)) if square else 0.0
    return math.dist(pos, [a[i] + step[i] * t for i in range(3)])


def _not_back(network: dict, checks: dict | None = None) -> dict:
    """Junctions with a point from where every connection leads back past their waypoint: to the other end of the
    connection instead, along the rest of it. XP4_FD Squad Rush: the path of the attackers ends on a ledge one soldier
    wide, its point was a dead end 4 m aside. All went there and back, against the ones behind them (6 stood there)."""
    points = network.get("points") or []
    blocked = [entry for entry in (checks or {}).get("blockedJunctions") or []]
    lines: dict[int, list] = defaultdict(list)
    for edge in network.get("edges") or []:
        line = [points[edge[0]][:3], *(edge[3] if len(edge) > 3 and edge[3] else []), points[edge[1]][:3]]
        lines[edge[0]].append((edge[1], line))
        lines[edge[1]].append((edge[0], line[::-1]))
    moved = 0
    for entry in network.get("attach") or []:
        pos = entry[4]
        if math.dist(points[entry[2]][:3], pos) < PAST_DISTANCE:
            continue
        best = None
        for other, line in lines[entry[2]]:
            near = [_segment_distance(pos, a, b) for a, b in zip(line, line[1:])]
            passed = min(range(len(near)), key=near.__getitem__)
            if near[passed] > PAST_WAYPOINT:
                best = None
                break
            way = [corner for corner in line[passed + 1:-1] if math.dist(corner, pos) > PAST_WAYPOINT]
            whole = [pos, *way, points[other][:3]]
            length = sum(math.dist(a, b) for a, b in zip(whole, whole[1:]))
            if (best is None or length < best[0]) and not any(
                    math.dist(found[:3], points[other][:3]) <= REATTACH_MATCH and math.dist(found[3:], pos[:3]) <= REATTACH_MATCH
                    for found in blocked):
                best = (length, other, way)
        if best is not None:
            entry[2], entry[3], entry[5] = best[1], round(best[0], 1), [list(corner) for corner in best[2]]
            moved += 1
    if moved:
        network["stats"] = dict(network.get("stats") or {}, notBack=moved)
    return network


HOP = 0.8                 # Metres above the ground: the corner at a railing the way leads over, down from a deck.
AIR_SLOPE = 0.7           # Below a drop the way is still in the air while it goes down steeper than this.


def _fall_line(line: list, jumps: set) -> tuple[list, set]:
    """The way down a drop (its points in the order down) without the ones in the air: a soldier who falls can't get to
    them, the bot landed and stood below them. Kept are the place it walks off, the railing it hops over, the landing."""
    def in_air(index: int) -> bool:
        return line[index][1] - line[index + 1][1] > AIR_SLOPE * max(
            0.1, math.hypot(line[index + 1][0] - line[index][0], line[index + 1][2] - line[index][2]))

    fall = next(index for index in range(len(line) - 1) if _drop(line[index:index + 2]) == 1)
    land = fall + 1
    while fall > 0 and in_air(fall - 1):
        fall -= 1
    while land + 1 < len(line) and in_air(land):
        land += 1
    before, off = list(line[:fall + 1]), set(index for index in jumps if index <= fall)
    if fall > 0 and line[fall][1] - line[fall - 1][1] > HOP / 2:
        # Up in the air already where it goes down: over something.
        before[fall] = [line[fall][0], round(line[fall - 1][1] + HOP, 2), line[fall][2]]
        off.add(fall)
    rest = line[land:]
    if any(_drop(rest[index:index + 2]) == 1 for index in range(len(rest) - 1)):
        rest, more = _fall_line(rest, {index - land for index in jumps if index >= land})
    else:
        more = {index - land for index in jumps if index >= land}
    return before + rest, off | {index + len(before) for index in more}


def _drops(network: dict) -> dict:
    """Connections that go down a drop lead down only, whatever they were made from (the proven ways of the mesh from
    before didn't tell: 304 on 105 layouts were used both ways), and without corners in the air."""
    points = network.get("points") or []
    edges = []
    count = 0
    for edge in network.get("edges") or []:
        line = [list(points[edge[0]][:3]), *map(list, edge[3] if len(edge) > 3 and edge[3] else []), list(points[edge[1]][:3])]
        way = _drop(line)
        if way == 0:
            edges.append(edge)
            continue
        count += 1
        if way is None:
            continue
        jumps = {index + 1 for index in (edge[5] if len(edge) > 5 and edge[5] else [])}
        if way == -1:
            line, jumps = line[::-1], {len(line) - 1 - index for index in jumps}
        line, jumps = _fall_line(line, jumps)
        if way == -1:
            line, jumps = line[::-1], {len(line) - 1 - index for index in jumps}
        edges.append([*edge[:3], [_round(pos) for pos in line[1:-1]], edge[4] if len(edge) > 4 else 0,
                      sorted(index - 1 for index in jumps if 0 < index < len(line) - 1), way, *edge[7:]])
    network["edges"] = edges
    if count:
        network["stats"] = dict(network.get("stats") or {}, drops=count)
    return network


def _drop_dead_parts(network: dict, nav_paths: set[int], spawns: list | None = None) -> dict:
    """Without the parts of the mesh that have no point in a zone (or fewer than CLOSED_PART points) and no junction of a
    navigation path: no way leads out of them (a strip beside a tunnel the stub of a beacon path attaches to), a bot that gets there stays. Their
    junctions go as well. Only for cut paths (nav_paths: the navigation paths)."""
    points = network.get("points") or []
    parent = list(range(len(points)))

    def find(index: int) -> int:
        while parent[index] != index:
            parent[index] = parent[parent[index]]
            index = parent[index]
        return index

    for edge in network.get("edges") or []:
        parent[find(int(edge[0]))] = find(int(edge[1]))
    sizes = Counter(find(index) for index in range(len(points)))
    alive = {find(index) for index, point in enumerate(points) if int(point[5]) & IN_ZONE}
    # Where soldiers spawn the ground stays (the deck of a ship: they walk to its boats).
    for spawn in spawns or []:
        near = [(math.dist(point[:3], spawn[:3]), index) for index, point in enumerate(points)
                if abs(point[1] - spawn[1]) <= SPAWN_HEIGHT]
        if near and min(near)[0] <= SPAWN_ALIVE:
            alive.add(find(min(near)[1]))
    alive = {part for part in alive if sizes[part] >= CLOSED_PART}
    alive |= {find(int(entry[2])) for entry in network.get("attach") or [] if int(entry[0]) in nav_paths}
    kept = [index for index in range(len(points)) if find(index) in alive]
    if len(kept) == len(points):
        return network
    new_index = {old: new for new, old in enumerate(kept)}
    result = dict(network)
    result["points"] = [points[index] for index in kept]
    result["edges"] = [[new_index[int(edge[0])], new_index[int(edge[1])]] + list(edge[2:])
                       for edge in network.get("edges") or [] if int(edge[0]) in new_index]
    result["attach"] = [[entry[0], entry[1], new_index[int(entry[2])]] + list(entry[3:])
                        for entry in network.get("attach") or [] if int(entry[2]) in new_index]
    result["stats"] = dict(network.get("stats") or {}, deadPartPoints=len(points) - len(kept))
    return result


def _blocked_pairs(surfaces: dict, links: dict) -> set[tuple[Surface, Surface]]:
    """Neighbour surfaces of one area a soldier could step between (as area_graph looks at them) that its rays found
    a wall between: not linked."""
    by_cell: dict[tuple[int, int], list[Surface]] = defaultdict(list)
    for key in surfaces:
        by_cell[(key[0], key[1])].append(key)
    blocked = set()
    for key, surface in surfaces.items():
        for d_row, d_column in ((0, 1), (1, 0)):
            for other in by_cell.get((key[0] + d_row, key[1] + d_column), []):
                if abs(surfaces[other][0] - surface[0]) <= STEP_HEIGHT and other not in links.get(key, []):
                    blocked.add((key, other))
    return blocked


class _Merged:
    """The grids of all areas on one lattice: one mesh for the whole level, the zones are only labels on its points.
    All areas have the same cell size, each lies on the lattice shifted by whole cells (at most a quarter of a cell
    off). Surfaces of the same cell from several areas (where they overlap) are one if their heights match. Two of them
    are connected if an area connects them and no other area found a wall between them: where areas overlap, the rays
    of one may start inside of a solid (the inside of a wall, of a slab) and see nothing there."""

    def __init__(self, areas: list[dict], groups: list[int] | None = None):
        """groups: a bit per area (its mode, shared.py), self.groups has the ones each surface was measured in."""
        self.step = float(areas[0]["step"])
        self.x0 = self.z0 = 0.0
        self.areas = areas
        cells: dict[tuple[int, int], list[list]] = defaultdict(list)
        mapping: dict[tuple[int, Surface], tuple[tuple[int, int], int]] = {}
        area_links = []
        area_blocked = []
        for index, area in enumerate(areas):
            if abs(float(area["step"]) - self.step) > 1e-6:
                raise ValueError(f"area {area.get('name')}: cell size {area['step']} instead of {self.step}")
            d_row = round(float(area["z0"]) / self.step)
            d_column = round(float(area["x0"]) / self.step)
            surfaces, links = area_graph(area)
            area_blocked.append((index, _blocked_pairs(surfaces, links)))
            for (row, column, layer), surface in surfaces.items():
                cell = (row + d_row, column + d_column)
                entries = cells[cell]
                slot = next((i for i, entry in enumerate(entries) if abs(entry[0] - surface[0]) <= MERGE_HEIGHT), None)
                if slot is None:
                    entries.append(list(surface))
                    slot = len(entries) - 1
                mapping[(index, (row, column, layer))] = (cell, slot)
            area_links.append((index, links))

        # Layers of a cell from the top down, as in the grid of one area.
        order: dict[tuple[tuple[int, int], int], Surface] = {}
        self.surfaces: dict[Surface, tuple] = {}
        for cell, entries in cells.items():
            for layer, slot in enumerate(sorted(range(len(entries)), key=lambda i: -entries[i][0])):
                key = (cell[0], cell[1], layer)
                order[(cell, slot)] = key
                self.surfaces[key] = tuple(entries[slot])
        self.groups: dict[Surface, int] = {}
        if groups is not None:
            for (index, _), place in mapping.items():
                key = order[place]
                self.groups[key] = self.groups.get(key, 0) | groups[index]
        walls = set()
        for index, blocked in area_blocked:
            for a, b in blocked:
                merged_a, merged_b = order[mapping[(index, a)]], order[mapping[(index, b)]]
                walls.add((merged_a, merged_b))
                walls.add((merged_b, merged_a))
        self.walls = len(walls) // 2
        self.links: dict[Surface, list[Surface]] = defaultdict(list)
        for index, links in area_links:
            for a, neighbours in links.items():
                merged_a = order[mapping[(index, a)]]
                for b in neighbours:
                    merged_b = order[mapping[(index, b)]]
                    if merged_a != merged_b and merged_b not in self.links[merged_a] \
                            and (merged_a, merged_b) not in walls:
                        self.links[merged_a].append(merged_b)
        self.by_cell: dict[tuple[int, int], list[Surface]] = defaultdict(list)
        for key in self.surfaces:
            self.by_cell[(key[0], key[1])].append(key)

    def pos(self, key: Surface) -> tuple[float, float, float]:
        row, column, _ = key
        return column * self.step, self.surfaces[key][0], row * self.step

    def cell_of(self, x: float, z: float) -> tuple[int, int]:
        return round(z / self.step), round(x / self.step)

    def surface_at(self, pos: list[float], height: float = ATTACH_HEIGHT) -> Surface | None:
        best = None
        for key in self.by_cell.get(self.cell_of(pos[0], pos[2]), []):
            difference = abs(self.surfaces[key][0] - pos[1])
            if difference <= height and (best is None or difference < best[0]):
                best = (difference, key)
        return best[1] if best else None

    def distance(self, a: Surface, b: Surface) -> float:
        return math.dist(self.pos(a), self.pos(b))

    def covers(self, pos) -> bool:
        return any(area_covers(area, pos) for area in self.areas)


def in_polygon(polygon: list, x: float, z: float) -> bool:
    """Whether the point is in the polygon ([x, z])."""
    found = False
    for index, end in enumerate(polygon):
        start = polygon[index - 1]
        if (start[1] > z) != (end[1] > z) and \
                x < start[0] + (end[0] - start[0]) * (z - start[1]) / (end[1] - start[1]):
            found = not found
    return found


def area_covers(area: dict, pos, margin: float = 0.0) -> bool:
    """Whether the area of the census covers the position (horizontally), at least margin inside: its circle, the discs
    of a way, or the polygon of an arena (without the margin: the census stopped before its border)."""
    if area.get("polygon"):
        return in_polygon(area["polygon"], pos[0], pos[2])
    discs = area.get("discs")
    if discs:
        return any(math.hypot(pos[0] - float(disc[0]), pos[2] - float(disc[1])) + margin <= float(disc[2])
                   for disc in discs)
    center = as_list(area.get("center"))
    return math.hypot(pos[0] - float(center[0]), pos[2] - float(center[2])) + margin <= float(area.get("radius") or 0)


def _walked(grid: _Merged, nodes: _Nodes, paths: set[int], height: float) -> list:
    """The waypoints of the paths in the areas: [path, point, position, surface]."""
    walked = []
    for path in sorted(paths):
        for point, pos in enumerate(nodes.paths[path]["points"], start=1):
            if grid.covers(pos):
                walked.append((path, point, pos, grid.surface_at(pos, height)))
    return walked


def _land(nodes: _Nodes) -> set[int]:
    return {path for path, entry in nodes.paths.items()
            if "land" in [str(name).lower() for name in entry.get("vehicles") or []]}


def _roads(nodes: _Nodes) -> set[int]:
    """The paths soldiers walk besides their own: land vehicle paths that don't cross water (no amphibious ones)."""
    return {path for path in _land(nodes)
            if "water" not in [str(name).lower() for name in nodes.paths[path].get("vehicles") or []]}


def spawn_positions(census: dict) -> list[list[float]]:
    """Where the game spawns soldiers in the mode of the census, on the ground: the alternate spawns of the mode and the
    spawns of the spawn areas (MapCensus.lua). Censuses before them have none."""
    positions = [as_list(spawn.get("ground")) for spawn in as_list((census.get("entities") or {}).get("alternateSpawns"))]
    for area in census.get("areas") or []:
        positions += [as_list(pos) for pos in as_list(area.get("spawns"))]
    # The spawns of prefabs (the vehicles of MP_018) have their position in the prefab, about the origin of the level.
    return [pos for pos in positions if len(pos) >= 3 and max(abs(float(value)) for value in pos[:3]) >= 1.0]


def objective_seeds(census: dict) -> list[list[float]]:
    """Around the middle of each capture point and MCOM (the middle and a ring of 3 m, at its height; the flag can
    stand on a base, the MCOM is solid): the mesh
    there is kept even without a foot path that walks into it (a level recorded by bots, tank superiority: only roads
    lead to the flag)."""
    result = []
    # Capture the flag: the flag stands at the HQ, the spawns can be 100 m from it (XP5_001: no mesh at the stands).
    kinds = ("capturepoint", "mcom", "base") if "CaptureTheFlag" in str(census.get("mode")) else ("capturepoint", "mcom")
    for area in census.get("areas") or []:
        if area.get("kind") not in kinds:
            continue
        center = as_list(area.get("center"))
        if len(center) < 3:
            continue
        result.append(list(center[:3]))
        for radius in (3.0,):
            for index in range(8):
                angle = index * math.pi / 4
                result.append([center[0] + radius * math.cos(angle), center[1], center[2] + radius * math.sin(angle)])
    return result


# The checks blocked the way to every point up to LOOSE_RANGE: a point up to this far is taken (checked again then),
# not the end cut back. The points move with every new mesh (each is placed after the ones with more clearance): on
# MP_001 Squad Rush the free point 13 m from path 1 came to lie 17 m away, the spawn us 1 was cut off.
LOOSE_FALLBACK = 20.0
LOOSE_RANGE = 15.0        # A loose end of a trimmed path (no junction, no link) is attached to the closest point of a
LOOSE_FLOOR = 3.0         # usable part up to this far (horizontally) and this far above or below, also outside the areas.
LOOSE_ALONG = 0.25        # A waypoint after the end instead (navpaths.loose_ends), if its way onto the mesh plus this
                          # much per metre along the path is shorter. The path is cut back to it (navpaths.cut_loose),
                          # one cut before keeps the stub: no route leads into it.
LOOSE_STEP = 0.5          # Higher or lower than this, the way onto the mesh costs LOOSE_CLIMB metres per metre more (a
LOOSE_CLIMB = 2.0         # window sill 1 m above the alley).


def _attach_loose(network: dict, loose: list, checks: dict | None = None) -> dict:
    """Junctions for loose ends of the trimmed paths ([path, point, position]): straight to the closest point of a part
    with at least MIN_PART points (navpaths.py asks for them; a wrong junction is better than a dead end). Not to a
    point the checks found the way from blocked (blockedJunctions): these junctions come after check.apply, the same
    blocked one came back with every cut (XP3_Valley rush: a wall 3 m before the path, the bots ran against it)."""
    points = network.get("points") or []
    blocked = [entry for entry in (checks or {}).get("blockedJunctions") or []]

    def is_blocked(point: list, pos: list) -> bool:
        return any(math.dist(entry[:3], point[:3]) <= REATTACH_MATCH and math.dist(entry[3:], pos[:3]) <= REATTACH_MATCH
                   for entry in blocked)

    parent = list(range(len(points)))

    def find(index: int) -> int:
        while parent[index] != index:
            parent[index] = parent[parent[index]]
            index = parent[index]
        return index

    for edge in network.get("edges") or []:
        parent[find(int(edge[0]))] = find(int(edge[1]))
    sizes: dict[int, int] = defaultdict(int)
    for index in range(len(points)):
        sizes[find(index)] += 1
    attach = list(network.get("attach") or [])
    known = {(int(entry[0]), int(entry[1])) for entry in attach}
    for path, point, pos, *rest in loose:
        if (int(path), int(point)) in known:
            continue
        # The end itself, else a waypoint after it whose way onto the mesh is that much shorter (MP_011 path 13: the end
        # in a house, 14 m through its wall; 4 m on, out of the window and off its sill, 5 m over the alley).
        best = None
        for reach in (LOOSE_RANGE, LOOSE_FALLBACK):
            blocked_only = False
            for candidate, cpos, along in [[point, pos, 0.0]] + (rest[0] if rest else []):
                if (int(path), int(candidate)) in known:
                    break
                for index, entry in enumerate(points):
                    if abs(entry[1] - cpos[1]) > LOOSE_FLOOR or sizes[find(index)] < MIN_PART:
                        continue
                    horizontal = math.hypot(entry[0] - cpos[0], entry[2] - cpos[2])
                    if is_blocked(entry, cpos):
                        blocked_only = blocked_only or horizontal <= LOOSE_RANGE
                        continue
                    cost = horizontal + LOOSE_ALONG * along + LOOSE_CLIMB * max(0.0, abs(entry[1] - cpos[1]) - LOOSE_STEP)
                    if horizontal <= reach and (best is None or cost < best[0]):
                        best = (cost, index, candidate, cpos)
            # Farther only where the checks blocked the ways to the points within LOOSE_RANGE.
            if best is not None or not blocked_only:
                break
        if best is not None:
            distance = math.dist(points[best[1]][:3], best[3])
            attach.append([int(path), int(best[2]), best[1], round(distance, 1), _round(best[3]), []])
    result = dict(network)
    result["attach"] = attach
    return result


def build(census: dict, attach: dict | None = None, checks: dict | None = None, loose: list | None = None,
          shared=None) -> dict:
    """The mesh of a level from all areas of its census, with the zones as labels on its points. attach: other
    waypoints to attach it to ({path: {"points", "vehicles", "objectives"}}, e.g. the paths cut at the zones), the
    parts of the mesh still come from the waypoints of the census. checks: what the rays of the game found blocked
    (check.py, census/<map>.checks.json), left out of the mesh. shared: the part of the mode of a mesh all modes of the
    level have in common (shared.Part): its points and connections instead of new ones."""
    areas = [area for area in census.get("areas") or [] if area.get("cells")]
    data = {"version": VERSION, "map": census.get("paths"), "spacing": SPACING, "points": [], "edges": [],
            "attach": [], "zones": [], "areas": []}
    if not areas:
        return data
    nodes = _Nodes(census)
    attach_nodes = _Nodes({"nodes": attach}) if attach is not None else None
    grid = shared.grid if shared is not None else _Merged(areas)
    clearance = shared.clearance if shared is not None else _clearance(grid)
    allowed_all = shared.surfaces if shared is not None else set(grid.surfaces)
    # Areas of kind "spawn" (around the spawns of capture points and HQs) and "way" (from the spawns to their target)
    # only add to the mesh, they are no zones.
    tests = [(area, *_zone_test(census, area)) for area in areas if area.get("kind") not in MESH_ONLY]

    def inside_any(x: float, z: float) -> bool:
        return any(inside(x, z) for _, inside, _ in tests)

    def attached(paths: set[int], height: float) -> tuple[list, _Nodes] | None:
        return None if attach_nodes is None else (_walked(grid, attach_nodes, paths, height), attach_nodes)

    # The soldiers get junctions with the roads as well (the land vehicle paths, trimmed paths only): they walk them
    # where they lead to the target (NavRoutes.lua). Their waypoints are where the vehicle was, above the ground.
    soldier_attach = None
    if attach_nodes is not None:
        soldier_attach = (_walked(grid, attach_nodes, attach_nodes.foot, ATTACH_HEIGHT)
                          + _walked(grid, attach_nodes, _roads(attach_nodes), ROAD_ATTACH_HEIGHT), attach_nodes)
    soldier = _network(grid, clearance, allowed_all, _walked(grid, nodes, nodes.foot, ATTACH_HEIGHT), nodes,
                       inside_any, SOLDIER, True, soldier_attach,
                       spawns=spawn_positions(census) + objective_seeds(census),
                       keep_corners=(checks or {}).get("blockedCentered"),
                       recorded=is_arena(areas), ground=shared.soldier if shared is not None else None)
    # Capture the flag: the mesh at the stands of the flags stays as well (no spawn there, no path yet on a new level).
    flag_stands = objective_seeds(census) if "CaptureTheFlag" in str(census.get("mode")) else []
    soldier = _reattach(check_apply(soldier, checks, spawn_positions(census) + flag_stands), checks)
    nav_paths = {int(path) for path, entry in (attach or {}).items() if entry.get("nav")}
    if nav_paths:
        soldier = _drop_dead_parts(soldier, nav_paths, spawn_positions(census))
    if loose:
        soldier = _attach_loose(soldier, loose, checks)
    soldier = _drops(_not_back(soldier, checks))
    data.update(points=soldier["points"], edges=soldier["edges"], attach=soldier["attach"],
                widths=_widths(grid, clearance, soldier["points"], soldier["edges"]),
                centered=soldier.get("centered") or [],
                stats=dict(soldier["stats"], surfaces=len(allowed_all)))

    # Land vehicles: wide, open, not too steep. The waypoints of vehicle-paths are the position of the vehicle, about a
    # metre above the ground.
    land = _land(nodes)
    vehicle = None
    if land:
        allowed = vehicle_surfaces(grid, clearance, allowed_all)
        vehicle = _network(grid, clearance, allowed, _walked(grid, nodes, land, 3.0), nodes, inside_any, VEHICLE,
                           False, attached(_land(attach_nodes), 3.0) if attach_nodes else None,
                           ground=shared.vehicle if shared is not None else None)
        if vehicle["points"]:
            data["vehicle"] = vehicle

    for area, inside, source in tests:
        zone = {"name": area.get("name"), "kind": area.get("kind"), "center": as_list(area.get("center")),
                "radius": area.get("radius"), "zone": source,
                "inside": [index for index, point in enumerate(data["points"]) if inside(point[0], point[2])]}
        if "vehicle" in data:
            zone["vehicleInside"] = [index for index, point in enumerate(data["vehicle"]["points"])
                                     if inside(point[0], point[2])]
        data["zones"].append(zone)
    if census.get("rooms"):
        data["rooms"] = rooms(census)
    # The areas that are only mesh, with their points: the paths are cut there as well (navpaths.py), the mod doesn't
    # load them.
    for area in areas:
        if area.get("kind") in MESH_ONLY:
            entry = {"name": area.get("name"), "kind": area.get("kind"), "center": as_list(area.get("center")),
                     "radius": area.get("radius"),
                     "inside": [index for index, point in enumerate(data["points"]) if area_covers(area, point)]}
            for key in ("discs", "polygon"):
                if area.get(key):
                    entry[key] = area[key]
            data["areas"].append(entry)
    return data


def is_arena(areas: list[dict]) -> bool:
    """A mesh of open ground: with points and connections right on the recorded paths."""
    return any(area.get("polygon") or area.get("name") == ARENA for area in areas)


def vehicle_surfaces(grid: _Merged, clearance: dict[Surface, float], allowed: set[Surface]) -> set[Surface]:
    """Wide, open and not too steep: where a land vehicle fits."""
    return {key for key in allowed if clearance.get(key, 0.0) >= VEHICLE_CLEARANCE
            and grid.surfaces[key][1] >= VEHICLE_NORMAL_Y
            and (grid.surfaces[key][3] < 0 or grid.surfaces[key][3] >= VEHICLE_HEADROOM)}


def add_ground(data: dict, census: dict) -> dict:
    """The free ground beside the connections (_widths) and the waypoints (rooms) into a mesh as it is."""
    areas = [area for area in census.get("areas") or [] if area.get("cells")]
    result = {}
    for key, value in data.items():
        if key == "widths" and areas or key == "rooms" and census.get("rooms"):
            continue
        result[key] = value
    if areas and data.get("edges"):
        grid = _Merged(areas)
        result["widths"] = _widths(grid, _clearance(grid), data["points"], data["edges"])
    if census.get("rooms"):
        result["rooms"] = rooms(census)
    return result


def summary(data: dict) -> str:
    stats = data.get("stats") or {}
    lines = [f"mesh of {data.get('map')}: {len(data.get('points') or [])} points, {len(data.get('edges') or [])} "
             f"connections, {stats.get('parts', '?')} parts, {len(data.get('attach') or [])} junctions with waypoints "
             f"({stats.get('unattached', '?')} without surface)"]
    vehicle = data.get("vehicle")
    if vehicle:
        lines.append(f"  vehicles: {len(vehicle['points'])} points, {len(vehicle['edges'])} connections, "
                     f"{vehicle['stats']['parts']} parts, {len(vehicle['attach'])} junctions with vehicle-paths")
    for zone in data.get("zones") or []:
        vehicle_inside = f", {len(zone['vehicleInside'])} for vehicles" if "vehicleInside" in zone else ""
        lines.append(f"  {zone['name']} ({zone['kind']}, zone: {zone['zone']}): {len(zone['inside'])} points"
                     f"{vehicle_inside}")
    for area in data.get("areas") or []:
        lines.append(f"  {area['name']} ({area['kind']}, mesh only): {len(area['inside'])} points")
    return "\n".join(lines)


def save(data: dict, file: Path) -> None:
    file.write_text(json.dumps(data, separators=(",", ":")), encoding="utf-8")


def load_or_build(file: Path) -> dict:
    """Saved networks (.navzones.json, navzones/<map>.json), or the networks of a census (.json.gz)."""
    from . import shared
    from .store import load
    if file.name.endswith(".json"):
        return shared.load(file)
    return build(load(file))
