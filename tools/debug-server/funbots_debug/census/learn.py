"""Connections of the mesh bots don't get along, learned from recordings of rounds (debug-server --record).

A bot that doesn't get on writes the event "zone_stuck" with the connection it was on (from, to). In the game the
connection is given up for the rest of the round only, in the next round the bots run into the same fence again. Here the
failures of all recordings are counted per connection, against how often soldiers got past it:

- failed in at least MIN_FAILS cases, in at least MIN_ROUNDS recordings, and in MIN_SHARE of all tries: left out of
  the mesh ("blockedEdges", along recorded waypoints "blockedTraces" from TRACE_SHARE on: a person walked there);
- only one way fails, the other one is walked (a ledge): one way only ("oneWay", from the first point to the second);
- stuck at two places next to each other and nobody ever walked across between them: a barrier (the edge of a runway).
  All connections over it are left out, also the ones no bot tried enough yet (barriers);
- there is no other way of at most DETOUR metres: only reported, a mesh in two pieces is worse.

The other way round (walked, census learn --free): the rays of the check found a connection blocked, but soldiers walk it
from one end to the other (the gangways of a ship, MP_018 rush): it is free, one way only if they only dropped down there.

The findings go into check_overrides.json (check.apply_overrides), each new build of the mesh leaves them out, and
the mesh as it is gets them right away (patch).

    python -m funbots_debug.census learn recordings/*XP5_001*.jsonl.gz --write
"""

from __future__ import annotations

import gzip
import heapq
import json
import math
import re
from collections import Counter, defaultdict
from pathlib import Path
from typing import Iterable, Iterator

from .check import MATCH, OVERRIDES

MIN_FAILS = 4
MIN_ROUNDS = 2
MIN_SHARE = 0.25
TRACE_SHARE = 0.5
MIN_WALKED = 3             # Got past this often one way: that way is open.
DETOUR = 45.0              # Metres of the way round a left out connection at most (any, if nobody ever got past).
PASS_ASIDE = 2.0           # A soldier got past a connection: over the line across its middle, this close to it,
PASS_BEYOND = 1.0          # ...from this far before it to this far behind it (a quarter of a short connection),
PASS_HEIGHT = 2.0          # ...on its floor.
ON_WAY = 2.0               # Stuck this close to a connection on the way to its end: on this connection.
EVENT_REACH = 25.0         # Farther from both points of its connection: the event is of another mesh.
WALKED_END = 1.0           # Walked: this close to both ends (WALKED_HEIGHT up or down),
WALKED_HEIGHT = 1.3
WALKED_ASIDE = 1.5         # ...never this far beside the straight way between them,
WALKED_STEP = 3.0          # ...without a jump like this between two frames (put across),
WALKED_DROP = 0.5          # Walked down this far and never up again: a ledge, one way only.
MIN_WALKERS = 2            # ...by this many bots of different rounds or numbers.
CELL = 4.0
BARRIER_GAP = 12.0         # Two places bots get stuck at, this close to each other: one barrier, if nobody gets across.
BARRIER_HEIGHT = 1.0       # ...on the same floor,
BARRIER_ACROSS = 0.5       # ...and the connections go across it (sine of the angle), not along it.
BARRIER_END = 1.0          # It goes on this far beyond the two places,
BARRIER_SIDE = 1.0         # ...and who gets this far from it on the other side got across.
JUMP = 6.0                 # Metres between two frames: a spawn or a reset, not walked.


def read(file: Path) -> Iterator[dict]:
    """The messages of a recording (its end can be cut off)."""
    with gzip.open(file, "rt", encoding="utf-8") as stream:
        try:
            for line in stream:
                yield json.loads(line)["payload"]
        except (EOFError, OSError, ValueError, KeyError):
            return


def layout(message: dict) -> str | None:
    for frame in message.get("frames") or []:
        name = (frame.get("meta") or {}).get("paths")
        if name:
            return str(name)
    return None


class Barrier:
    """The line between two places bots got stuck at."""

    def __init__(self, first: list[float], second: list[float], fails: int) -> None:
        length = math.hypot(second[0] - first[0], second[2] - first[2])
        self.x, self.z = (second[0] - first[0]) / length, (second[2] - first[2]) / length
        self.start = [first[0] - self.x * BARRIER_END, (first[1] + second[1]) / 2, first[2] - self.z * BARRIER_END]
        self.length = length + 2 * BARRIER_END
        self.fails = fails
        self.passes = 0

    def place(self, position: list[float]) -> tuple[float, float]:
        """Metres along the barrier and beside it (the sign: the side)."""
        x, z = position[0] - self.start[0], position[2] - self.start[2]
        return x * self.x + z * self.z, x * self.z - z * self.x

    def crossed(self, first: list[float], second: list[float]) -> bool:
        """The straight way between the two positions goes over it."""
        (along, side), (along_after, side_after) = self.place(first), self.place(second)
        if (side > 0) == (side_after > 0):
            return False
        share = side / (side - side_after)
        height = first[1] + (second[1] - first[1]) * share
        return 0 <= along + (along_after - along) * share <= self.length and abs(height - self.start[1]) <= PASS_HEIGHT


class Tries:
    """How often bots failed on a connection and got past it, per direction."""

    def __init__(self) -> None:
        self.fails: Counter = Counter()
        self.rounds: defaultdict[tuple[int, int], set] = defaultdict(set)
        self.passes: Counter = Counter()
        # Where: (position, direction of the connection x, z, recording).
        self.spots: list[tuple[list[float], float, float, object]] = []
        self.barriers: list[Barrier] = []


def _beside(position: list[float], one: list[float], other: list[float]) -> float:
    """Horizontal metres from the position to the straight way between the two."""
    x, z = other[0] - one[0], other[2] - one[2]
    share = ((position[0] - one[0]) * x + (position[2] - one[2]) * z) / ((x * x + z * z) or 1.0)
    share = min(1.0, max(0.0, share))
    return math.hypot(position[0] - one[0] - share * x, position[2] - one[2] - share * z)


def failures(messages: Iterable[dict], points: list, tries: Tries, name: object,
             edges: Iterable[list] = ()) -> list[tuple[int, int]]:
    """Counts the stuck events of a recording, returns their connections (first point < second). A bot on the way to its
    first point has no connection yet: the one to that point it stands on (edges: the ones of the mesh)."""
    found = []
    ways: defaultdict[int, list[tuple[int, list]]] = defaultdict(list)
    for edge in edges:
        corners = [points[int(edge[0])], *(edge[3] if len(edge) > 3 else []), points[int(edge[1])]]
        ways[int(edge[0])].append((int(edge[1]), corners))
        ways[int(edge[1])].append((int(edge[0]), corners))
    for message in messages:
        for event in message.get("events") or []:
            if event.get("type") != "zone_stuck" or event.get("crowded") or "(vehicles)" in str(event.get("zone")):
                continue
            first, second, pos = event.get("from"), event.get("to"), event.get("pos")
            if not isinstance(first, int) or not isinstance(second, int) or not pos \
                    or not (0 <= first < len(points) and 0 <= second < len(points)):
                continue
            if first == second:
                near = min(((min(_beside(pos, one, other) for one, other in zip(corners, corners[1:])), start)
                            for start, corners in ways.get(second, ())), default=None)
                if near is None or near[0] > ON_WAY or abs(points[second][1] - pos[1]) > PASS_HEIGHT:
                    continue
                first = near[1]
            if min(math.dist(points[first][:3], pos), math.dist(points[second][:3], pos)) > EVENT_REACH:
                continue
            tries.fails[first, second] += 1
            pair = (min(first, second), max(first, second))
            tries.rounds[pair].add(name)
            a, b = points[first], points[second]
            length = math.hypot(b[0] - a[0], b[2] - a[2])
            if length >= 0.5:
                tries.spots.append((pos, (b[0] - a[0]) / length, (b[2] - a[2]) / length, name))
            found.append(pair)
    return found


def find_barriers(tries: Tries) -> None:
    """The lines between neighbouring places bots got stuck at, on ways across the line (tries.barriers)."""
    places: dict[tuple[int, int, int], list] = {}
    for spot in tries.spots:
        places.setdefault((round(spot[0][0]), round(spot[0][1] / 2), round(spot[0][2])), []).append(spot)
    known = [(spots[0], len(spots), {spot[3] for spot in spots}) for _, spots in sorted(places.items())]
    for index, (one, fails, rounds) in enumerate(known):
        for other, other_fails, other_rounds in known[index + 1:]:
            x, z = other[0][0] - one[0][0], other[0][2] - one[0][2]
            length = math.hypot(x, z)
            if not 2.0 <= length <= BARRIER_GAP or abs(other[0][1] - one[0][1]) > BARRIER_HEIGHT \
                    or fails + other_fails < MIN_FAILS or len(rounds | other_rounds) < MIN_ROUNDS \
                    or any(abs(x * spot[2] - z * spot[1]) < BARRIER_ACROSS * length for spot in (one, other)):
                continue
            tries.barriers.append(Barrier(one[0], other[0], fails + other_fails))


def cross_barriers(messages: Iterable[dict], tries: Tries) -> None:
    """Counts who walked across the barriers: from BARRIER_SIDE on one side to BARRIER_SIDE on the other one. A bot that
    is stuck at it moves to and fro over the line."""
    grid: defaultdict[tuple[int, int], list[int]] = defaultdict(list)
    reach = BARRIER_GAP / 2 + BARRIER_END + JUMP
    for index, barrier in enumerate(tries.barriers):
        x = barrier.start[0] + barrier.x * barrier.length / 2
        z = barrier.start[2] + barrier.z * barrier.length / 2
        for cell_x in range(int((x - reach) // CELL), int((x + reach) // CELL) + 1):
            for cell_z in range(int((z - reach) // CELL), int((z + reach) // CELL) + 1):
                grid[cell_x, cell_z].append(index)
    last: dict[int, list[float]] = {}
    sides: dict[tuple[int, int], tuple[bool, bool]] = {}       # (bot, barrier) -> its side, went over the line since
    for message in messages:
        for frame in message.get("frames") or []:
            for bot in frame.get("bots") or []:
                before = last.pop(bot["id"], None)
                if not bot.get("alive") or bot.get("vehicle"):
                    continue
                here = last[bot["id"]] = bot["pos"]
                if here == before:
                    continue
                spawned = before is None or math.dist(here, before) > JUMP
                for index in grid.get((int(here[0] // CELL), int(here[2] // CELL)), ()):
                    barrier, key = tries.barriers[index], (bot["id"], index)
                    side = barrier.place(here)[1]
                    known = None if spawned else sides.get(key)
                    over = known is not None and (known[1] or barrier.crossed(before, here))
                    if abs(side) < BARRIER_SIDE:
                        if known is not None:
                            sides[key] = (known[0], over)
                        else:
                            sides.pop(key, None)
                        continue
                    if known is not None and over and known[0] != (side > 0):
                        barrier.passes += 1
                    sides[key] = (side > 0, False)


def passes(messages: Iterable[dict], points: list, pairs: Iterable[tuple[int, int]], tries: Tries) -> None:
    """Counts the soldiers that got past the connections: over the line across their middle, from PASS_BEYOND before it to
    PASS_BEYOND behind it. A bot stuck there moves to and fro over the line."""
    grid: defaultdict[tuple[int, int], list] = defaultdict(list)
    for first, second in pairs:
        a, b = points[first], points[second]
        length = math.hypot(b[0] - a[0], b[2] - a[2])
        if length < 0.5:
            continue
        middle = [(a[axis] + b[axis]) / 2 for axis in range(3)]
        entry = (first, second, middle, (b[0] - a[0]) / length, (b[2] - a[2]) / length, min(PASS_BEYOND, length / 4))
        for x in range(int((middle[0] - JUMP) // CELL), int((middle[0] + JUMP) // CELL) + 1):
            for z in range(int((middle[2] - JUMP) // CELL), int((middle[2] + JUMP) // CELL) + 1):
                grid[x, z].append(entry)
    last: dict[int, list[float]] = {}
    sides: dict[tuple[int, int, int], tuple[bool, bool]] = {}   # (bot, connection) -> its side, went over the line since
    for message in messages:
        for frame in message.get("frames") or []:
            for bot in frame.get("bots") or []:
                before = last.pop(bot["id"], None)
                if not bot.get("alive") or bot.get("vehicle"):
                    continue
                here = last[bot["id"]] = bot["pos"]
                if here == before:
                    continue
                spawned = before is None or math.dist(here, before) > JUMP
                for first, second, middle, x, z, beyond in grid.get((int(here[0] // CELL), int(here[2] // CELL)), ()):
                    key = (bot["id"], first, second)
                    along = (here[0] - middle[0]) * x + (here[2] - middle[2]) * z
                    known = None if spawned else sides.get(key)
                    if known is None:
                        if abs(along) >= beyond:
                            sides[key] = (along > 0, False)
                        else:
                            sides.pop(key, None)
                        continue
                    over = known[1]
                    along_before = (before[0] - middle[0]) * x + (before[2] - middle[2]) * z
                    if (along > 0) != (along_before > 0):
                        over = abs(here[1] - middle[1]) <= PASS_HEIGHT \
                            and abs((here[2] - middle[2]) * x - (here[0] - middle[0]) * z) <= PASS_ASIDE
                    if abs(along) < beyond:
                        sides[key] = (known[0], over)
                        continue
                    if over and known[0] != (along > 0):
                        tries.passes[(first, second) if along > 0 else (second, first)] += 1
                    sides[key] = (along > 0, False)


class Walked:
    """How often soldiers walked along ways the check found blocked ([x, y, z, x, y, z]), per direction."""

    def __init__(self, entries: list[list[float]]) -> None:
        self.entries = entries
        self.count: Counter = Counter()                         # (entry, 0 from its first point | 1 back)
        self.walkers: defaultdict[int, set] = defaultdict(set)
        self.ends: defaultdict[tuple[int, int], list[tuple[int, int, list[float]]]] = defaultdict(list)
        for index, entry in enumerate(entries):
            for end, position in enumerate((entry[:3], entry[3:])):
                for x in (-1, 0, 1):
                    for z in (-1, 0, 1):
                        self.ends[position[0] // WALKED_END + x, position[2] // WALKED_END + z].append((index, end, position))

    def add(self, messages: Iterable[dict], name: object) -> None:
        # Per bot the ends it came by and is still on the way from: (entry, end).
        ways: defaultdict[int, set[tuple[int, int]]] = defaultdict(set)
        last: dict[int, list[float]] = {}
        for message in messages:
            for frame in message.get("frames") or []:
                for bot in frame.get("bots") or []:
                    number = bot["id"]
                    before = last.pop(number, None)
                    if not bot.get("alive") or bot.get("vehicle"):
                        ways.pop(number, None)
                        continue
                    here = last[number] = bot["pos"]
                    if here == before:
                        continue
                    if before is None or math.dist(before, here) > WALKED_STEP:
                        ways.pop(number, None)
                    under_way = {(index, end) for index, end in ways.get(number, ())
                                 if _beside(here, self.entries[index][:3], self.entries[index][3:]) <= WALKED_ASIDE}
                    for index, end, position in self.ends.get((here[0] // WALKED_END, here[2] // WALKED_END), ()):
                        if math.hypot(here[0] - position[0], here[2] - position[2]) > WALKED_END \
                                or abs(here[1] - position[1]) > WALKED_HEIGHT:
                            continue
                        if (index, 1 - end) in under_way:
                            under_way.discard((index, 1 - end))
                            self.count[index, 1 - end] += 1
                            self.walkers[index].add((name, number))
                        under_way.add((index, end))
                    ways[number] = under_way

    def found(self) -> dict[str, list]:
        """"free": the ways that are open after all, "oneWay": the ones of them bots only drop down."""
        result: dict[str, list] = {"free": [], "oneWay": []}
        for index, entry in enumerate(self.entries):
            there, back = self.count[index, 0], self.count[index, 1]
            if max(there, back) < MIN_WALKED or len(self.walkers[index]) < MIN_WALKERS:
                continue
            result["free"].append([entry, [there, back]])
            walked = entry if there else entry[3:] + entry[:3]
            if min(there, back) == 0 and walked[1] - walked[4] >= WALKED_DROP:
                result["oneWay"].append([walked, [there, back]])
        return result


def _way(neighbours: dict[int, list[tuple[int, float]]], start: int, goal: int, limit: float,
         without: set[tuple[int, int]]) -> float | None:
    """Metres from the start to the goal without these connections, None if more than the limit."""
    costs = {start: 0.0}
    heap = [(0.0, start)]
    while heap:
        cost, point = heapq.heappop(heap)
        if point == goal:
            return cost
        if cost > costs[point]:
            continue
        for other, length in neighbours.get(point, ()):
            if (min(point, other), max(point, other)) in without:
                continue
            total = cost + length
            if total <= limit and total < costs.get(other, math.inf):
                costs[other] = total
                heapq.heappush(heap, (total, other))
    return None


def judge(network: dict, tries: Tries) -> dict[str, list]:
    """blockedEdges, blockedTraces and oneWay for check_overrides.json, "only": the ones without another way."""
    points = network["points"]
    edges = {(min(int(edge[0]), int(edge[1])), max(int(edge[0]), int(edge[1]))): edge for edge in network["edges"]}
    neighbours: dict[int, list[tuple[int, float]]] = {}
    for (first, second), edge in edges.items():
        neighbours.setdefault(first, []).append((second, float(edge[2])))
        neighbours.setdefault(second, []).append((first, float(edge[2])))
    result: dict[str, list] = {"blockedEdges": [], "blockedTraces": [], "oneWay": [], "only": []}
    without: set[tuple[int, int]] = set()

    def fails(pair: tuple[int, int]) -> int:
        return tries.fails[pair] + tries.fails[pair[1], pair[0]]

    for pair in sorted(tries.rounds, key=lambda known: (-fails(known), known)):
        edge = edges.get(pair)
        if edge is None or len(tries.rounds[pair]) < MIN_ROUNDS or fails(pair) < MIN_FAILS:
            continue
        there, back = pair, (pair[1], pair[0])
        traced = len(edge) > 4 and edge[4] == 1
        share = TRACE_SHARE if traced else MIN_SHARE

        def bad(way: tuple[int, int]) -> bool:
            return tries.fails[way] > 0 and tries.fails[way] >= share * (tries.fails[way] + tries.passes[way])

        entry = points[pair[0]][:3] + points[pair[1]][:3]
        numbers = [tries.fails[there], tries.passes[there], tries.fails[back], tries.passes[back]]
        if not bad(there) and not bad(back):
            continue
        # Nobody ever got past: any way round is better, however long.
        never = tries.passes[there] + tries.passes[back] == 0
        limit = math.inf if never else float(edge[2]) + DETOUR
        for bad_way, open_way in ((there, back), (back, there)):
            if bad(bad_way) and not bad(open_way) and tries.passes[open_way] >= MIN_WALKED and not traced \
                    and tries.fails[bad_way] >= MIN_FAILS:
                if _way(neighbours, *bad_way, limit, without | {pair}) is None:
                    result["only"].append([entry, numbers])
                else:
                    result["oneWay"].append([points[open_way[0]][:3] + points[open_way[1]][:3], numbers])
                break
        else:
            if _way(neighbours, *there, limit, without | {pair}) is None:
                result["only"].append([entry, numbers])
            else:
                without.add(pair)
                result["blockedTraces" if traced else "blockedEdges"].append([entry, numbers])

    # The other connections over a barrier nobody ever got across. Not along recorded waypoints: a person walked there.
    done = {tuple(entry) for found in result.values() for entry, _ in found}
    barriers = [barrier for barrier in tries.barriers if barrier.passes == 0]
    for pair, edge in sorted(edges.items()):
        entry = points[pair[0]][:3] + points[pair[1]][:3]
        if (len(edge) > 4 and edge[4] == 1) or tuple(entry) in done or tuple(entry[3:] + entry[:3]) in done:
            continue
        corners = [points[pair[0]], *(edge[3] if len(edge) > 3 else []), points[pair[1]]]
        if any(barrier.crossed(one, other) for barrier in barriers for one, other in zip(corners, corners[1:])) \
                and _way(neighbours, *pair, math.inf, without | {pair}) is not None:
            without.add(pair)
            result["blockedEdges"].append([entry, [tries.fails[pair], tries.passes[pair], tries.fails[pair[1], pair[0]],
                                                   tries.passes[pair[1], pair[0]]]])
    return result


def patch(network: dict, found: dict[str, list]) -> dict:
    """The finished mesh (navzones/<map>.json) without the blocked connections and with the one-way ones. The points stay
    where they are: there is another way to each."""
    blocked = [entry for key in ("blockedEdges", "blockedTraces") for entry, _ in found[key]]
    one_way = [entry for entry, _ in found["oneWay"]]
    points, widths = network["points"], network.get("widths")

    def same(entry: list, first: list, second: list) -> bool:
        return math.dist(entry[:3], first[:3]) <= MATCH and math.dist(entry[3:], second[:3]) <= MATCH

    edges, kept, digit = [], [], 0
    for edge in network["edges"]:
        # Two digits for each straight piece of the connection (navzones._widths).
        size = 2 * len(edge[3] if len(edge) > 3 else []) + 2
        own = widths[digit:digit + size] if widths else ""
        digit += size
        a, b = points[int(edge[0])], points[int(edge[1])]
        if any(same(entry, a, b) or same(entry, b, a) for entry in blocked):
            continue
        way = next((1 if same(entry, a, b) else -1 for entry in one_way if same(entry, a, b) or same(entry, b, a)), 0)
        if way:
            edge = (list(edge) + [[], 0, []][len(edge) - 3:] if len(edge) < 6 else list(edge[:6])) + [way] + list(edge[7:])
        edges.append(edge)
        kept.append(own)
    result = dict(network, edges=edges)
    if widths:
        result["widths"] = "".join(kept)
    return result


def _same_way(entry: list, others: list) -> bool:
    return any(math.dist(entry[:3], other[:3]) <= MATCH and math.dist(entry[3:], other[3:]) <= MATCH for other in others)


def write(name: str, found: dict[str, list], note: str, file: Path = OVERRIDES) -> int:
    """Adds the findings to the ones of the level ("free": taken off the ones of the check), returns how many are new."""
    data = json.loads(file.read_text(encoding="utf-8")) if file.is_file() else {"maps": {}}
    level = data.setdefault("maps", {}).setdefault(name, {})
    count = 0
    for what, key, source in (("add", "blockedEdges", "blockedEdges"), ("add", "blockedTraces", "blockedTraces"),
                              ("add", "oneWay", "oneWay"), ("remove", "blockedEdges", "free")):
        for entry, _ in found.get(source) or []:
            known = level.setdefault(what, {}).setdefault(key, [])
            if not _same_way(entry, known):
                known.append(entry)
                count += 1
    for what in ("add", "remove"):
        level[what] = {key: entries for key, entries in level.get(what, {}).items() if entries}
        if not level[what]:
            del level[what]
    if count:
        level["why"] = (level["why"] + " " if level.get("why") else "") + note
        text = json.dumps(data, indent=1, ensure_ascii=False)
        # One entry (six numbers) per line.
        text = re.sub(r"\[\s+(-?[\d.]+(?:,\s+-?[\d.]+){5})\s+\]", lambda m: "[" + re.sub(r"\s+", " ", m[1]) + "]", text)
        file.write_text(text + "\n", encoding="utf-8")
    return count
