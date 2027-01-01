"""Ways over a barrier: crates next to a wall, a low wall, a ledge to jump off.

The ground of the census connects what can be walked. Where a wall leads the bots a long way round, a person climbs over it:
MP_013 Rush has one such place at its second stage (somebody recorded it), and up to fifteen bots queued there.

  python3 -m funbots_debug.census.climbs <Level> <Mode> [--server URL] [--navzones DIR]     finds them, writes climbs/<Level>.json
  python3 -m funbots_debug.census.climbs <Level> <Mode> --apply                             into the meshes of --navzones
  python3 -m funbots_debug.census.climbs <Level> <Mode> --learn walk1.json walk2.json       keeps the ones the bots get over

1. Pairs of points of the mesh close to each other with a long way between them on it.
2. A map of the heights between them (rays down every CELL metres), and the shortest way over it with jumps up to JUMP high.
3. Bots try it: the mesh with the climbs in (--apply), `census.tour --only` over them (the walks tell how often they got over).

census shared puts the ones that were kept into each later build.
"""
from __future__ import annotations

import argparse
import heapq
import json
import math
import sys
import time
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from . import shared
from .record import RAY_CHUNK, Rays

CLIMBS = Path(__file__).with_name("climbs")

NEAR = (2.0, 8.0)       # Metres between the two points...
LEVEL = 3.0             # ...and at most this much between their heights.
DETOUR = 25.0           # The way on the mesh is this much longer...
TIMES = 4.0             # ...and this many times as long.
MARGIN = 2.5            # Metres around both points the map covers.
CELL = 0.25
ABOVE = 6.0             # The rays down start this far above the higher point.
ROOF = 2.9              # Higher than this nobody climbs: a roof, the bots go below it.
BELOW = 3.5
STEP = 0.35             # A rise a soldier walks up.
JUMP = 1.6              # The highest a bot gets up with a jump, now and then (the crates at MP_013 are 1.2 to 1.5 m).
DROP = 3.0              # Jumping down hurts from about 4 m on.
BODY = 0.3              # Nothing higher than a step this close beside the way.
JUMP_COST = 4.0         # A jump counts as this many metres.
WALLS = (0.5, 1.2)      # Rays along the way at these heights: what is thinner than a cell.
TRIES = 8
APART = 3.0             # Another climb this close with both ends: one is enough.
BATCH = 25              # Places measured together.
MAPS = 1000             # Height maps per level at most, the longest detours first.
TAKES = 4               # Tries of the bots before one is judged...
GOOD = 0.6              # ...and the share that has to get over.


def pairs(mesh: dict) -> list[tuple[float, int, int]]:
    """Points close to each other with a long way between them: metres saved, both points. A climb that is there already
    doesn't count as a way: with one only, all of them queue there."""
    points, ways = mesh["points"], defaultdict(list)
    for edge in mesh["edges"]:
        one_way = edge[6] if len(edge) > 6 else 0
        if len(edge) > 5 and edge[5]:
            continue
        if one_way != -1:
            ways[edge[0]].append((edge[1], edge[2]))
        if one_way != 1:
            ways[edge[1]].append((edge[0], edge[2]))
    cells = defaultdict(list)
    for index, point in enumerate(points):
        cells[int(point[0] // NEAR[1]), int(point[2] // NEAR[1])].append(index)
    found = []
    for index, point in enumerate(points):
        column, row = int(point[0] // NEAR[1]), int(point[2] // NEAR[1])
        close = {}
        for i in (-1, 0, 1):
            for j in (-1, 0, 1):
                for other in cells.get((column + i, row + j), ()):
                    away = math.hypot(points[other][0] - point[0], points[other][2] - point[2])
                    if other != index and NEAR[0] <= away <= NEAR[1] and abs(points[other][1] - point[1]) <= LEVEL:
                        close[other] = away
        if not close:
            continue
        limit = max(max(DETOUR + away, TIMES * away) for away in close.values())
        best, heap = {index: 0.0}, [(0.0, index)]
        while heap:
            length, current = heapq.heappop(heap)
            if length > best[current]:
                continue
            for other, more in ways[current]:
                if length + more < min(best.get(other, math.inf), limit):
                    best[other] = length + more
                    heapq.heappush(heap, (length + more, other))
        for other, away in close.items():
            way = best.get(other, limit + 50.0)
            if way >= max(DETOUR + away, TIMES * away):
                found.append((way - away, index, other))
    return sorted(found, reverse=True)


class Heights:
    """The ground around two points, seen from above."""

    def __init__(self, a: list, b: list) -> None:
        self.x0, self.z0 = min(a[0], b[0]) - MARGIN, min(a[2], b[2]) - MARGIN
        self.wide = math.ceil((max(a[0], b[0]) + MARGIN - self.x0) / CELL)
        self.deep = math.ceil((max(a[2], b[2]) + MARGIN - self.z0) / CELL)
        low, high = min(a[1], b[1]), max(a[1], b[1])
        self.low, self.high = low, high
        self.cells = [(i, j) for i in range(self.wide + 1) for j in range(self.deep + 1)]
        self.ground: dict[tuple[int, int], float] = {}
        self.blocked: set[tuple] = set()
        reach = math.ceil(BODY / CELL)
        self.beside = [(i, j) for i in range(-reach, reach + 1) for j in range(-reach, reach + 1)
                       if (i or j) and math.hypot(i, j) * CELL <= BODY + 0.01]

    def down(self) -> list[list[float]]:
        return [[*self.at(cell, self.high + ABOVE), *self.at(cell, self.low - BELOW)] for cell in self.cells]

    def measured(self, hits: list[float | None]) -> list[list[float]]:
        """The first ground from above. Where that is a roof: the rays for the ground below it."""
        self.ground = {cell: self.high + ABOVE - hit for cell, hit in zip(self.cells, hits) if hit is not None}
        self.roofed = [cell for cell, y in self.ground.items() if y > self.high + ROOF]
        return [[*self.at(cell, self.high + ROOF - 0.1), *self.at(cell, self.low - BELOW)] for cell in self.roofed]

    def below(self, hits: list[float | None]) -> None:
        # A wall higher than that looks the same as a room: the rays along the way find it (thin).
        for cell, hit in zip(self.roofed, hits):
            if hit is None:
                del self.ground[cell]
            else:
                self.ground[cell] = self.high + ROOF - 0.1 - hit

    def at(self, cell: tuple[int, int], y: float) -> list[float]:
        return [round(self.x0 + cell[0] * CELL, 3), round(y, 3), round(self.z0 + cell[1] * CELL, 3)]

    def pos(self, cell: tuple[int, int]) -> list[float]:
        return self.at(cell, self.ground[cell])

    def cell(self, point: list) -> tuple[int, int] | None:
        cell = (round((point[0] - self.x0) / CELL), round((point[2] - self.z0) / CELL))
        return cell if abs(self.ground.get(cell, math.inf) - point[1]) < 0.6 else None

    def rise(self, cell: tuple[int, int]) -> float:
        """How much higher than the cell it is right beside it."""
        here = self.ground[cell]
        return max(self.ground.get((cell[0] + i, cell[1] + j), here + 9.0) - here for i, j in self.beside)

    def way(self, start: tuple[int, int], goal: tuple[int, int]) -> list[tuple[int, int]] | None:
        best, before, heap, done = {start: 0.0}, {}, [(0.0, start)], set()
        while heap:
            _, current = heapq.heappop(heap)
            if current == goal:
                way = [goal]
                while way[-1] != start:
                    way.append(before[way[-1]])
                return way[::-1]
            if current in done:
                continue
            done.add(current)
            here = self.ground[current]
            for i in (-1, 0, 1):
                for j in (-1, 0, 1):
                    other = (current[0] + i, current[1] + j)
                    if not (i or j) or other in done or other not in self.ground or (current, other) in self.blocked:
                        continue
                    up = self.ground[other] - here
                    if up > JUMP or up < -DROP:
                        continue
                    cost = math.hypot(i, j) * CELL
                    if up > STEP:
                        cost += JUMP_COST
                    elif up < -STEP:
                        cost += 1.0
                    elif self.rise(other) > STEP:
                        cost *= 2.5     # Right beside something: only to jump onto it or to come down from it.
                    if best[current] + cost < best.get(other, math.inf):
                        best[other], before[other] = best[current] + cost, current
                        heapq.heappush(heap, (best[other] + math.dist(other, goal) * CELL, other))
        return None

    def along(self, way: list[tuple[int, int]]) -> list[list[float]]:
        return [[*self.at(a, y + height), *self.at(b, y + height)] for a, b in zip(way, way[1:])
                for y in [max(self.ground[a], self.ground[b])] for height in WALLS]

    def thin(self, way: list[tuple[int, int]], hits: list[float | None]) -> bool:
        """Blocks the steps something thinner than a cell stands in. True if there was one."""
        bad = {(way[index // len(WALLS)], way[index // len(WALLS) + 1]) for index, hit in enumerate(hits) if hit is not None}
        self.blocked |= bad | {(b, a) for a, b in bad}
        return bool(bad)


def corners(heights: Heights, way: list[tuple[int, int]]) -> tuple[list[list[float]], list[int], float]:
    """The corners of the way, the ones to jump to (both ways, if the bots get back over it), and its deepest drop."""
    ground, result, jumps, drop, kept = heights.ground, [], [], 0.0, 0
    for index in range(1, len(way)):
        up = ground[way[index]] - ground[way[index - 1]]
        if abs(up) <= STEP:
            continue
        # One cell further, if it is as high: with both feet on it.
        landing = index
        if index + 1 < len(way) and abs(ground[way[index + 1]] - ground[way[index]]) <= 0.15:
            landing = index + 1
        if index - 1 > kept:
            result.append(heights.pos(way[index - 1]))
        if up > 0:
            jumps.append(len(result))
        else:
            drop = max(drop, -up)
            if result and -up <= JUMP:
                jumps.append(len(result) - 1)       # On the way back.
        result.append(heights.pos(way[landing]))
        kept = landing
    return result, sorted(set(jumps)), drop


def cast(rays: Rays, jobs: list[list]) -> list[list]:
    """The rays of several jobs at once, the answers job by job. Some requests at a time: most of the time goes into waiting."""
    flat = [ray for job in jobs for ray in job]
    with ThreadPoolExecutor(4) as pool:
        hits = [hit for part in pool.map(rays.cast, [flat[start:start + RAY_CHUNK] for start in range(0, len(flat), RAY_CHUNK)])
                for hit in part]
    result, start = [], 0
    for job in jobs:
        result.append(hits[start:start + len(job)])
        start += len(job)
    return result


def find(mesh: dict, rays: Rays, log=print) -> list[dict]:
    points, result = mesh["points"], []
    looked = []
    there = [(points[edge[i]], points[edge[j]]) for edge in mesh["edges"] if len(edge) > 5 and edge[5] for i, j in ((0, 1), (1, 0))]
    wanted = pairs(mesh)
    log(f"  {len(wanted)} pairs with a long way round")
    close = lambda a, b, c, d: max(math.dist(a[:3], c[:3]), math.dist(b[:3], d[:3])) < APART
    for saved, one, two in wanted:
        a, b = points[one], points[two]
        if not any(close(a, b, c, d) for c, d in there) and not any(close(a, b, c, d) for _, c, d in looked):
            looked.append((saved, a, b))
    log(f"  {len(looked)} places" + (f", only the first {MAPS}" if len(looked) > MAPS else ""))
    looked = looked[:MAPS]
    for start in range(0, len(looked), BATCH):
        part = [(saved, a, b, Heights(a, b)) for saved, a, b in looked[start:start + BATCH]]
        down = cast(rays, [heights.down() for *_, heights in part])
        below = cast(rays, [heights.measured(hits) for hits, (*_, heights) in zip(down, part)])
        for hits, (*_, heights) in zip(below, part):
            heights.below(hits)
        for _ in range(TRIES):
            found = []
            for saved, a, b, heights in part:
                ends = heights.cell(a), heights.cell(b)
                way = heights.way(*ends) if None not in ends else None
                if way is not None:
                    found.append((saved, a, b, heights, way))
            bad = cast(rays, [heights.along(way) for *_, heights, way in found])
            part = []
            for hits, (saved, a, b, heights, way) in zip(bad, found):
                if heights.thin(way, hits):
                    part.append((saved, a, b, heights))
                    continue
                way, jumps, drop = corners(heights, way)
                length = sum(math.dist(p, q) for p, q in zip([a[:3], *way], [*way, b[:3]]))
                if way and length <= saved / 2:
                    result.append({"from": a[:3], "to": b[:3], "corners": way, "jumps": jumps, "drop": round(drop, 2),
                                   "saved": round(saved)})
    # The way back over the same barrier, where the one there leads both ways.
    back = [(entry["to"], entry["from"]) for entry in result if entry["drop"] <= JUMP]
    kept = []
    for entry in result:
        ends = entry["from"], entry["to"]
        if not any(close(*ends, *other) and (other[1], other[0]) in [(e["from"], e["to"]) for e in kept] for other in back):
            kept.append(entry)
    return kept


def load(level: str) -> list[dict]:
    file = CLIMBS / f"{level}.json"
    return json.loads(file.read_text(encoding="utf-8")) if file.is_file() else []


def save(level: str, entries: list[dict]) -> None:
    CLIMBS.mkdir(exist_ok=True)
    text = ",\n".join(json.dumps(entry, separators=(",", ":")) for entry in entries)
    (CLIMBS / f"{level}.json").write_text(f"[\n{text}\n]\n" if text else "[]\n", encoding="utf-8")


def both_ways(entry: dict) -> bool:
    """As the bots found it (learn), before that whatever isn't too high."""
    return entry.get("both", entry["drop"] <= JUMP)


def edge_of(entry: dict, points: list) -> list | None:
    """The climb as a connection between the points of this mesh, one way only (1) where they don't get back."""
    ends = []
    for end in ("from", "to"):
        near = [(math.dist(entry[end], point[:3]), index) for index, point in enumerate(points)
                if abs(point[0] - entry[end][0]) < 1.0 and abs(point[2] - entry[end][2]) < 1.0]
        if not near or min(near)[0] > 1.0:
            return None
        ends.append(min(near)[1])
    way = [points[ends[0]][:3], *entry["corners"], points[ends[1]][:3]]
    return [*ends, round(sum(math.dist(p, q) for p, q in zip(way, way[1:])), 1), entry["corners"], 1, entry["jumps"],
            *([] if both_ways(entry) else [1])]


def apply(network: dict, entries: list[dict]) -> int:
    """The climbs into a mesh, where it has both ends and no connection between them yet. """
    known = {tuple(edge[:2]) for edge in network["edges"] if len(edge) > 6 and edge[6] == 1}
    walked = {frozenset(edge[:2]) for edge in network["edges"] if not (len(edge) > 6 and edge[6])}
    digits = shared._digits(network["edges"], network.get("widths"))
    count = 0
    for entry in entries:
        edge = edge_of(entry, network["points"])
        if edge is None or edge[0] == edge[1] or tuple(edge[:2]) in known or frozenset(edge[:2]) in walked:
            continue
        known.add(tuple(edge[:2]))
        if len(edge) < 7:
            walked.add(frozenset(edge[:2]))
        network["edges"].append(edge)
        if digits is not None:
            digits.append("00" * (len(edge[3]) + 1))
        count += 1
    if digits is not None:
        network["widths"] = "".join(digits)
    return count


def turned(entry: dict) -> dict:
    """The climb the other way."""
    last = len(entry["corners"]) - 1
    return {**entry, "from": entry["to"], "to": entry["from"], "corners": entry["corners"][::-1],
            "jumps": sorted(last - jump for jump in entry["jumps"])}


def learn(mesh: dict, entries: list[dict], files: list[Path], log=print) -> list[dict]:
    """The climbs the bots got over often enough, each way judged for itself. Bots in each other's way, or dead, say nothing."""
    over, stuck = defaultdict(int), defaultdict(int)
    for file in files:
        run = json.loads(file.read_text(encoding="utf-8"))
        for walk in run["walks"]:
            over[walk[0], walk[1]] += 1
        for fail in run["failed"]:
            if fail[2] == "stuck":
                stuck[fail[0], fail[1]] += 1

    def good(a: int, b: int) -> bool:
        tries = over[a, b] + stuck[a, b]
        if 0 < tries < TAKES:
            log(f"  {a}-{b}: only {tries} tries, out")
        return tries >= TAKES and over[a, b] >= GOOD * tries

    kept = []
    for entry in entries:
        edge = edge_of(entry, mesh["points"])
        if edge is None:
            continue
        there, back = good(edge[0], edge[1]), len(edge) < 7 and good(edge[1], edge[0])
        if there or back:
            kept.append({**(entry if there else turned(entry)), "both": there and back})
    return kept


def main() -> int:
    from . import __main__ as tools

    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("level")
    parser.add_argument("mode")
    parser.add_argument("--server", default="http://127.0.0.1:8765")
    parser.add_argument("--navzones", type=Path, default=Path(__file__).resolve().parents[4] / "navzones")
    parser.add_argument("--apply", action="store_true", help="no measuring: the climbs into the mesh of --navzones")
    parser.add_argument("--learn", type=Path, nargs="+", metavar="FILE", help="results of census.tour over them")
    options = parser.parse_args()
    file = options.navzones / f"{options.level}_{options.mode}.json"
    mesh, entries = shared.load(file), load(options.level)
    if options.apply:
        print(f"{apply(mesh, entries)} climbs")
        shared.save(mesh, file)
        edges = [edge_of(entry, mesh["points"]) for entry in entries]
        print(",".join(f"{edge[0]}-{edge[1]}" for edge in edges if edge))
        return 0
    if options.learn:
        kept = learn(mesh, entries, options.learn)
        save(options.level, kept)
        print(f"{len(kept)} of {len(entries)} climbs kept")
        return 0
    server = tools.Server(options.server)
    old = tools.quiet_bots(server)
    try:
        tools.switch_level(server, options.level, options.mode, True)
        time.sleep(4)
        tools.kill_bots(server, options.mode)
        rays, started = Rays(server), time.monotonic()
        entries = find(mesh, rays)
        save(options.level, entries)
        print(f"{options.level}_{options.mode}: {len(entries)} climbs, {rays.count} rays, {time.monotonic() - started:.0f} s")
    finally:
        tools.restore_bots(server, old)
    return 0


if __name__ == "__main__":
    sys.exit(main())
