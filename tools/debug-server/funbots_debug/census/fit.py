"""The exact way through narrow places: doors, gaps between crates, past a pillar.

The grid of the census has cells of half a metre, a door of the game is 0.7 m wide: the line of a connection can be a quarter
of a metre beside its middle, and the bots catch on the frame. XP2 maps: on 37 % of the connections with an opening narrower
than a soldier on their line the bots got stuck again and again, on 0.7 % of the ones without a narrow place.

  python3 -m funbots_debug.census.fit <Level> <Mode> [--server URL] [--navzones DIR]

Rays to both sides of every connection find the narrow places. Around those connections many short rays make a map with cells
of CELL metres, and the way is laid over it again, in the middle of the openings. Panes and other breakable things count as
open (dearer): the bots break them. A connection without any way on the fine map stays as it is and is only reported.

The new lines are kept in fits/<Level>.json, census shared puts them into the mesh (apply) as long as the connection
still has the line they were measured for.
"""
from __future__ import annotations

import argparse
import heapq
import json
import math
import sys
import time
from pathlib import Path

from . import check, shared

FITS = Path(__file__).with_name("fits")

STEP = 0.25             # Metres between the places on a connection that are looked at.
TIGHT = 0.5             # Something this close beside the line: a narrow place.
HEIGHTS = (0.5, 0.9, 1.3, 1.6)
RANGE = 1.5             # Metres beside the line the fine map covers.
ROWS = 0.1              # Metres between its rays...
RAY = 0.5               # ...and their length: short, they follow the ground.
CELL = 0.05
FRAME = 2               # Cells around a spot of a frame that belong to it.
GROUND = 0.1            # Metres between the rays down to the ground.
CLIMB = 0.3             # Ground this much higher than right beside it: a sill, a low crate. Bots don't walk up there.
DROP = 0.6              # No ground this far below the line: not there.
BODY = 0.4              # Metres a soldier needs to each side: 117 bots that got stuck stood 0.39 m or more from what the
                        # rays found there, most of them 0.39 to 0.42.
ROOM = 0.7              # More room than this isn't better.
BREAK_COST = 12.0       # A metre through something breakable counts as this many more: about 8 m for a pane.
# Materials (the lower half of their flags) the bots don't get broken, with the knife or the gun: still there after 103 of
# 114 tries (grating, some glass; XP2 maps). Part of a BreakablePhysicsEntity all the same.
NEVER_BREAK = (0x5a43, 0x26ce, 0x0488, 0x6748)
TIGHT_COST = 6.0        # A metre with just BODY of room...
WALL_COST = 60.0        # ...and one with less, up to four times as much right at the wall.
BETTER = 0.8            # The new line has to cost less than this share of the old one.
STEEP = 1.0             # Rise per metre: a ladder or a drop, not for this.
RAYS = 3500             # In one command.


def line_of(points: list, edge: list) -> list[list[float]]:
    return [list(points[edge[0]][:3]), *([list(corner) for corner in edge[3]] if len(edge) > 3 and edge[3] else []),
            list(points[edge[1]][:3])]


def places(line: list) -> list[tuple]:
    """x, y, z and the direction every STEP metres along the line."""
    result = []
    for (x1, y1, z1), (x2, y2, z2) in zip(line, line[1:]):
        length = math.hypot(x2 - x1, z2 - z1)
        if length < 0.1:
            continue
        count = max(1, round(length / STEP))
        result += [(x1 + (x2 - x1) * i / count, y1 + (y2 - y1) * i / count, z1 + (z2 - z1) * i / count,
                    (x2 - x1) / length, (z2 - z1) / length) for i in range(count + 1)]
    return result


def fits(edge: list, points: list) -> bool:
    """Whether the connection is one over the ground (no jump, no drop, no ladder)."""
    if len(edge) > 5 and edge[5] or len(edge) > 6 and edge[6]:
        return False
    return steepest(line_of(points, edge)) <= STEEP


def steepest(line: list) -> float:
    """The most rise per metre of its pieces, short ones count as half a metre."""
    return max(abs(b[1] - a[1]) / max(0.5, math.hypot(b[0] - a[0], b[2] - a[2])) for a, b in zip(line, line[1:]))


class Rays:
    """Casts rays on the server, (distance or -1, breakable) for each."""

    def __init__(self, server) -> None:
        self.server = server
        self.count = 0

    def __call__(self, rays: list) -> list[tuple[float, bool]]:
        result = []
        self.count += len(rays)
        for start in range(0, len(rays), RAYS):
            answer = self.server.request("/api/command?wait=60", {"type": "rays", "args": {
                "rays": rays[start:start + RAYS], "materials": True}}, 70)
            found = answer.get("result") or {}
            if "hits" not in found:
                raise RuntimeError(f"rays: {answer.get('error') or answer}")
            result += [(distance, bool(material) and "Breakable" in (material[1] or "") and int(material[0]) & 0xffff not in NEVER_BREAK)
                       for distance, material in zip(found["hits"], found["materials"])]
        return result


def no_room(mesh: dict) -> set[int]:
    """The connections with a piece the census knows no free ground beside: a tenth to a quarter of them on a large map, with
    nine of ten narrow places (XP2 maps, MP_Subway)."""
    digits = shared._digits(mesh["edges"], mesh.get("widths"))
    return {index for index in range(len(mesh["edges"])) if digits is None or "0" in digits[index]}


def tight(mesh: dict, cast, only: set[int] | None = None) -> list[int]:
    """The connections with something right beside or on their line."""
    rays, owners = [], []
    for index, edge in enumerate(mesh["edges"]):
        if not fits(edge, mesh["points"]) or only is not None and index not in only:
            continue
        for x, y, z, dx, dz in places(line_of(mesh["points"], edge)):
            for side in (-TIGHT, TIGHT):
                for height in HEIGHTS:
                    rays.append([round(v, 3) for v in (x, y + height, z, x - dz * side, y + height, z + dx * side)])
                    owners.append(index)
    return sorted({owner for owner, (distance, _) in zip(owners, cast(rays)) if distance >= 0})


class FineMap:
    """What stands around the line, in cells of CELL metres: 1 solid, 2 breakable."""

    def __init__(self, line: list) -> None:
        self.line = line
        self.x0 = math.floor((min(p[0] for p in line) - RANGE) / RAY) * RAY
        self.z0 = math.floor((min(p[2] for p in line) - RANGE) / RAY) * RAY
        self.wide = math.ceil((max(p[0] for p in line) + RANGE - self.x0) / RAY) * RAY
        self.deep = math.ceil((max(p[2] for p in line) + RANGE - self.z0) / RAY) * RAY
        self.taken: dict[tuple[int, int], int] = {}
        self.floor: dict[tuple[int, int], float] = {}     # Metres above the line, the cells with ground.

    def on_line(self, x: float, z: float) -> tuple[float, float]:
        """Distance to the line and its height there."""
        best = (math.inf, 0.0)
        for a, b in zip(self.line, self.line[1:]):
            square = (b[0] - a[0]) ** 2 + (b[2] - a[2]) ** 2
            t = max(0.0, min(1.0, ((x - a[0]) * (b[0] - a[0]) + (z - a[2]) * (b[2] - a[2])) / square)) if square else 0.0
            away = math.hypot(a[0] + (b[0] - a[0]) * t - x, a[2] + (b[2] - a[2]) * t - z)
            if away < best[0]:
                best = (away, a[1] + (b[1] - a[1]) * t)
        return best

    def cell(self, x: float, z: float) -> tuple[int, int]:
        return round((x - self.x0) / CELL), round((z - self.z0) / CELL)

    def pos(self, cell: tuple[int, int]) -> tuple[float, float]:
        return self.x0 + cell[0] * CELL, self.z0 + cell[1] * CELL

    def segments(self) -> list[tuple]:
        """The short rays: from, to on the ground."""
        result = []
        for across, along, turned in ((self.deep, self.wide, False), (self.wide, self.deep, True)):
            for row in range(round(across / ROWS) + 1):
                for number in range(round(along / RAY)):
                    a, b = (number * RAY, row * ROWS), ((number + 1) * RAY, row * ROWS)
                    if turned:
                        a, b = a[::-1], b[::-1]
                    a, b = (self.x0 + a[0], self.z0 + a[1]), (self.x0 + b[0], self.z0 + b[1])
                    (near, first), (other, second) = self.on_line(*a), self.on_line(*b)
                    if min(near, other) <= RANGE:
                        result.append((a[0], first, a[1], b[0], second, b[1]))
        return result

    def mark(self, segment: tuple, start: float, end: float, breakable: bool) -> None:
        x1, _, z1, x2, _, z2 = segment
        for number in range(max(0, math.ceil((end - start) / CELL)) + 1):
            t = min(1.0, max(0.0, min(end, start + number * CELL) / RAY))
            cell = self.cell(x1 + (x2 - x1) * t, z1 + (z2 - z1) * t)
            if not breakable or cell not in self.taken:
                self.taken[cell] = 2 if breakable else 1

    def measure(self, cast, frames: list | None = None) -> None:
        """frames: what stays of breakable things, solid."""
        jobs = [(segment, height) for segment in self.segments() for height in HEIGHTS]

        def ray(segment: tuple, height: float, back: bool) -> list[float]:
            a, b = (segment[0], segment[1] + height, segment[2]), (segment[3], segment[4] + height, segment[5])
            return [round(v, 3) for v in ((*b, *a) if back else (*a, *b))]

        # Both ways: a ray that starts inside of something doesn't see it.
        there = cast([ray(*job, False) for job in jobs])
        back = cast([ray(*job, True) for job in jobs])
        for (segment, _), (first, soft), (last, soft_back) in zip(jobs, there, back):
            # Along a slope the ray is a bit longer than RAY.
            length = math.hypot(RAY, segment[4] - segment[1])
            start = first / length * RAY if first >= 0 else None
            end = RAY - last / length * RAY if last >= 0 else None
            if start is not None and end is not None and start <= end:
                if soft == soft_back:
                    self.mark(segment, start, end, soft)
                else:
                    self.mark(segment, start, start, soft)
                    self.mark(segment, end, end, soft_back)
            else:
                if start is not None:
                    self.mark(segment, start, start, soft)
                if end is not None:
                    self.mark(segment, end, end, soft_back)
        for x, y, z in frames or []:
            row, column = self.cell(x, z)
            for i in range(-FRAME, FRAME + 1):
                for j in range(-FRAME, FRAME + 1):
                    if self.taken.get((row + i, column + j)) == 2 and abs(self.on_line(x, z)[1] - y) < 1.0:
                        self.taken[row + i, column + j] = 1
        down, cells = [], []
        for i in range(round(self.wide / GROUND) + 1):
            for j in range(round(self.deep / GROUND) + 1):
                x, z = self.x0 + i * GROUND, self.z0 + j * GROUND
                away, y = self.on_line(x, z)
                if away <= RANGE:
                    down.append([round(v, 3) for v in (x, y + 0.9, z, x, y - DROP, z)])
                    cells.append((i, j))
        self.floor = {cell: 0.9 - distance for cell, (distance, _) in zip(cells, cast(down)) if distance >= 0}
        wide = round(GROUND / CELL)
        for (i, j), y in self.floor.items():
            if any(y - self.floor.get((i + n, j + m), y) > CLIMB for n, m in ((0, 1), (1, 0), (0, -1), (-1, 0))):
                self.taken[i * wide, j * wide] = 1

    def rooms(self) -> tuple[dict, dict]:
        """Metres to the next solid and the next breakable cell, for the ones closer than ROOM."""
        reach = round(ROOM / CELL)
        disc = [(math.hypot(i, j) * CELL, i, j) for i in range(-reach, reach + 1) for j in range(-reach, reach + 1)
                if math.hypot(i, j) <= reach]
        near: tuple[dict, dict] = ({}, {})
        for (row, column), kind in self.taken.items():
            into = near[kind - 1]
            # In the middle of something solid nothing changes.
            if all(self.taken.get((row + i, column + j)) == kind for i, j in ((0, 1), (1, 0), (0, -1), (-1, 0))):
                into[row, column] = 0.0
                continue
            for away, i, j in disc:
                key = (row + i, column + j)
                if away < into.get(key, ROOM):
                    into[key] = away
        return near

    def prepare(self) -> None:
        self.solid, self.soft = self.rooms()

    def cost(self, cell: tuple[int, int]) -> float | None:
        """What a metre over the cell counts, None: not on the map."""
        x, z = self.pos(cell)
        if (round((x - self.x0) / GROUND), round((z - self.z0) / GROUND)) not in self.floor:
            return None
        room = self.solid.get(cell, ROOM)
        result = WALL_COST * (4.0 - 3.0 * room / BODY) if room < BODY - CELL / 2 else 1.0 + (TIGHT_COST - 1.0) * (ROOM - room) / (ROOM - BODY)
        return result + (BREAK_COST if self.soft.get(cell, ROOM) < BODY - CELL / 2 else 0.0)

    def straight(self, a: tuple[int, int], b: tuple[int, int]) -> tuple[float, float]:
        """What the straight line costs, and its least room."""
        length = math.dist(a, b) * CELL
        count = max(1, math.ceil(math.dist(a, b)))
        total, least = 0.0, ROOM
        for number in range(count + 1):
            cell = (round(a[0] + (b[0] - a[0]) * number / count), round(a[1] + (b[1] - a[1]) * number / count))
            cost = self.cost(cell)
            if cost is None:
                return math.inf, 0.0
            total += cost
            least = min(least, self.solid.get(cell, ROOM))
        return total / (count + 1) * length, least

    def line_cost(self, line: list) -> tuple[float, float]:
        cells = [self.cell(pos[0], pos[2]) for pos in line]
        found = [self.straight(a, b) for a, b in zip(cells, cells[1:])]
        return sum(cost for cost, _ in found), min(least for _, least in found)

    def way(self) -> list[tuple[int, int]] | None:
        """The cheapest way over the cells."""
        start, goal = self.cell(self.line[0][0], self.line[0][2]), self.cell(self.line[-1][0], self.line[-1][2])
        costs: dict[tuple[int, int], float | None] = {}
        best, before, heap, done = {start: 0.0}, {}, [(0.0, start)], set()
        while heap:
            _, current = heapq.heappop(heap)
            if current == goal:
                break
            if current in done:
                continue
            done.add(current)
            for i in (-1, 0, 1):
                for j in (-1, 0, 1):
                    other = (current[0] + i, current[1] + j)
                    if (i or j) and other not in done:
                        if other not in costs:
                            costs[other] = self.cost(other)
                        if costs[other] is None:
                            continue
                        cost = best[current] + math.hypot(i, j) * CELL * costs[other]
                        if cost < best.get(other, math.inf):
                            best[other], before[other] = cost, current
                            heapq.heappush(heap, (cost + math.dist(other, goal) * CELL, other))
        if goal not in best:
            return None
        way = [goal]
        while way[-1] != start:
            way.append(before[way[-1]])
        return way[::-1]

    def corners(self, way: list[tuple[int, int]]) -> list[tuple[int, int]]:
        """The way as few straight lines that cost hardly more."""
        sums = [0.0]
        for a, b in zip(way, way[1:]):
            sums.append(sums[-1] + self.straight(a, b)[0])
        result, index = [way[0]], 0
        while index < len(way) - 1:
            following = index + 1
            for other in range(len(way) - 1, index, -1):
                if self.straight(way[index], way[other])[0] <= (sums[other] - sums[index]) * 1.05 + 0.1:
                    following = other
                    break
            index = following
            result.append(way[index])
        return result


def fit_line(line: list, cast, frames: list | None = None) -> tuple[str, list | None, float, float]:
    """What became of the connection ("fine", "better", "closed"), its new corners, its least room before and after."""
    fine = FineMap(line)
    fine.measure(cast, frames)
    fine.prepare()
    cost, room = fine.line_cost(line)
    way = fine.way()
    if way is None:
        return "closed", None, room, 0.0
    cells = fine.corners(way)
    ends = [fine.pos(cell) for cell in cells[1:-1]]
    new = [line[0], *([round(x, 2), round(fine.on_line(x, z)[1], 2), round(z, 2)] for x, z in ends), line[-1]]
    new_cost, new_room = fine.line_cost(new)
    # Still against something (a step the rays take for a wall): only with more room than before.
    # The height of the wrong flight of the stairs (MP_Subway, over an edge of 2 m): never steeper than before.
    if steepest(new) > steepest(line) + 0.2:
        return "stairs", None, room, new_room
    if new_cost > cost * BETTER or new_room < BODY - CELL and new_room < room + CELL:
        return ("closed" if room < BODY - CELL else "fine"), None, room, new_room
    return ("better" if new_room >= BODY - CELL else "closer"), new[1:-1], room, new_room


def key_of(a: list, b: list) -> tuple:
    return tuple(round(v, 2) for v in (*a[:3], *b[:3]))


def load(level: str) -> dict[tuple, tuple[list, list | None]]:
    """The new lines of a level: {ends: (old corners, new corners)}, None as new ones: measured, it stays as it is."""
    file = FITS / f"{level}.json"
    entries = json.loads(file.read_text(encoding="utf-8")) if file.is_file() else []
    return {tuple(ends): (old, new) for ends, old, new in entries}


def save(level: str, lines: dict[tuple, tuple[list, list | None]]) -> None:
    text = ",\n".join(json.dumps([list(ends), old, new], separators=(",", ":")) for ends, (old, new) in sorted(lines.items()))
    FITS.mkdir(exist_ok=True)
    (FITS / f"{level}.json").write_text(f"[\n{text}\n]\n" if text else "[]\n", encoding="utf-8")


def apply(network: dict, lines: dict[tuple, tuple[list, list | None]]) -> int:
    """Puts the new lines into a mesh. Beside them there is no free ground to walk on next to each other."""
    digits = shared._digits(network["edges"], network.get("widths"))
    count = 0
    for index, edge in enumerate(network["edges"]):
        a, b = network["points"][edge[0]], network["points"][edge[1]]
        old, new = lines.get(key_of(a, b), (None, None))
        if old is None and key_of(b, a) in lines:
            old, new = (found and found[::-1] for found in lines[key_of(b, a)])
        if new is None or [list(corner) for corner in edge[3]] != old:
            continue
        way = [a[:3], *new, b[:3]]
        length = round(sum(math.dist(p, q) for p, q in zip(way, way[1:])), 1)
        network["edges"][index] = [edge[0], edge[1], length, [list(corner) for corner in new], *edge[4:]]
        if digits is not None:
            digits[index] = "00" * (len(new) + 1)
        count += 1
    if digits is not None:
        network["widths"] = "".join(digits)
    return count


def apply_to_files(navzones: Path, level: str) -> int:
    """The lines into the finished meshes of a level, as the next build would."""
    lines = load(level)
    file = shared.base_file(navzones, level)
    base = json.loads(file.read_text(encoding="utf-8"))
    whole = {path: shared.load(path) for path in sorted(navzones.glob(f"{level}_*.json"))
             if path.stem.rpartition("_")[0] == level}
    count = apply(base, lines)
    for data in whole.values():
        apply(data, lines)
    base["id"] = shared.make_id(base)
    shared.nz.save(base, file)
    for path, data in whole.items():
        shared.save(data, path)
    return count


def main() -> int:
    from . import __main__ as tools     # It uses this module itself.

    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("level")
    parser.add_argument("mode")
    parser.add_argument("--server", default="http://127.0.0.1:8765")
    parser.add_argument("--navzones", type=Path, default=Path(__file__).resolve().parents[4] / "navzones")
    parser.add_argument("--fresh", action="store_true", help="forget the lines from before, else only connections that\n"
                        "aren't measured yet, or have another line since")
    parser.add_argument("--quick", action="store_true", help="large maps: only connections without free ground beside them")
    parser.add_argument("--apply", action="store_true", help="no measuring: the lines into the meshes of --navzones")
    options = parser.parse_args()
    if options.apply:
        print(f"{options.level}: {apply_to_files(options.navzones, options.level)} lines")
        return 0
    server = tools.Server(options.server)
    mesh = shared.load(options.navzones / f"{options.level}_{options.mode}.json")
    lines = {} if options.fresh else load(options.level)
    old = tools.quiet_bots(server)
    try:
        tools.switch_level(server, options.level, options.mode, True)
        time.sleep(4)
        tools.kill_bots(server, options.mode)
        frames = check.obstacles(options.level, "frames")
        started, cast, found = time.monotonic(), Rays(server), {}
        chosen, measured = tight(mesh, cast, no_room(mesh) if options.quick else None), 0
        for index in chosen:
            edge = mesh["edges"][index]
            line = line_of(mesh["points"], edge)
            known = lines.get(key_of(line[0], line[-1]))
            if known and line[1:-1] in known:
                continue
            measured += 1
            what, new, room, after = fit_line(line, cast, frames)
            found.setdefault(what, []).append((edge[0], edge[1], round(room, 2), round(after, 2)))
            lines[key_of(line[0], line[-1])] = (line[1:-1], new)
            if measured % 100 == 0:
                save(options.level, lines)
                print(f"  {measured} measured, {time.monotonic() - started:.0f} s", flush=True)
        save(options.level, lines)
        print(f"{options.level}_{options.mode}: {len(chosen)} of {len(mesh['edges'])} connections with a narrow place, {measured} measured, "
              f"{cast.count} rays, {time.monotonic() - started:.0f} s; "
              + ", ".join(f"{what} {len(entries)}" for what, entries in sorted(found.items())))
        for what in ("closer", "closed"):
            for entry in found.get(what, ()):
                print(f"  {what}: {entry[0]}-{entry[1]}, room {entry[2]} -> {entry[3]} m, at {mesh['points'][entry[0]][:3]}")
    finally:
        tools.restore_bots(server, old)
    return 0


if __name__ == "__main__":
    sys.exit(main())
