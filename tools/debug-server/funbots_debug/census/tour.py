"""The walking test: all bots walk every connection of a mesh once in each direction, without a fight.

Rounds of the same version differ by 30 % in how often the bots get stuck, and most connections are never walked in them. Here
every version walks the same: a closed route over every connection in both directions exists for each part of a mesh (as many
ways lead to a point as away from it), without a metre walked twice. It is cut into pieces of the same length, more than
there are bots, so that all are busy until the end. The bots walk as in a round (ext/Server/Debug/MeshTour.lua).

  python3 -m funbots_debug.census.tour <Level> <Mode> [--server URL] [--out FILE] [--share 0.2] [--seed 1]
  python3 -m funbots_debug.census.tour <Level> <Mode> --learn FILE.. [--navzones DIR]

--suspects: for large maps. First rays along all connections, in the middle and SUSPECT_SIDE metres beside it; bots only walk
the ones where something is hit. XP2 maps: 9 % of the way with 23 of the 28 connections the bots failed on.

--learn: the connections several walks failed on (their --out files, three of the same mesh) go into check_overrides.json for
all modes of the level, as census learn does with recorded rounds. First only what stands there, as rays from the stuck bots
found it ("obstacles"): the next build leads the way around it, through the same door. Where they still fail with that, the
connection is left out. Connections through breakable things always stay, and so do the ones the bots walked every time
right past an obstacle (walked/<Level>.json).
"""
from __future__ import annotations

import argparse
import json
import math
import random
import sys
import time
from collections import Counter, defaultdict
from pathlib import Path
from types import SimpleNamespace

from . import __main__ as tools
from . import check, fit, learn, shared

PIECES_PER_BOT = 3
SEND = 2500             # Points in one command.
MAX_SECONDS = 1500.0
WALK_WEIGHT = 2         # A walk counts as this many tries of a round for learn.judge: every walk is the same, two failures of
                        # three are no accident.
SUSPECT_SIDE = 0.2      # Metres beside the line...
SUSPECT_HEIGHTS = (0.5, 0.9, 1.3, 1.6)  # ...and above it: anything in the way there, a bot may get stuck.
OBSTACLE_CLIMB = 0.6    # Metres up or down to the target: the ground is in the way, not an obstacle.
OBSTACLE_SAME = 0.25    # Metres between two obstacles: the same one.
RAYS = 3500             # In one command.
DEAD_END = 6            # Points behind a connection nobody ever got past: a dead end, out of the mesh with it.
WALK_SPEED = 3.0        # m/s, below it a connection counts as slow.


def circuits(edges: list, rng: random.Random) -> list[list[int]]:
    """For each part of the mesh the closed route over all its connections in both directions (Hierholzer)."""
    ways: dict[int, list[int]] = defaultdict(list)
    for edge in edges:
        ways[edge[0]].append(edge[1])
        ways[edge[1]].append(edge[0])
    for others in ways.values():
        rng.shuffle(others)
    result = []
    for start in sorted(ways):
        if not ways[start]:
            continue
        stack, route = [start], []
        while stack:
            if ways[stack[-1]]:
                stack.append(ways[stack[-1]].pop())
            else:
                route.append(stack.pop())
        result.append(route[::-1])
    return result


def pieces(routes: list[list[int]], length: dict, size: float, never: set = frozenset()) -> list[list[int]]:
    """never: connections against their one way (a jump down), the piece ends there."""
    result = []
    for route in routes:
        piece, walked = [route[0]], 0.0
        for a, b in zip(route, route[1:]):
            if (a, b) in never:
                if len(piece) > 1:
                    result.append(piece)
                piece, walked = [b], 0.0
                continue
            piece.append(b)
            walked += length[min(a, b), max(a, b)]
            if walked >= size:
                result.append(piece)
                piece, walked = [b], 0.0
        if len(piece) > 1:
            result.append(piece)
    return result


def summary(edges: list, walks: list, fails: list) -> dict:
    length = {(min(e[0], e[1]), max(e[0], e[1])): e[2] for e in edges}
    ways = [length.get((min(walk[0], walk[1]), max(walk[0], walk[1])), 0.0) for walk in walks]
    seconds = sum(walk[2] for walk in walks)
    slow = [walk for walk, way in zip(walks, ways) if walk[2] > way / WALK_SPEED + 2.0]
    return {"walked": len(walks), "metres": round(sum(ways)), "speed": round(sum(ways) / max(seconds, 1.0), 2),
            "slow": len(slow), "fails": dict(Counter(fail[2] for fail in fails))}


def tries(mesh: dict, runs: list[dict], network: dict) -> SimpleNamespace:
    """What the walks over the mesh say about the connections of the network (another mode of the level, its points have
    other numbers), for learn.judge. Bots that stood in each other's way or died say nothing."""
    number = {tuple(point[:3]): index for index, point in enumerate(network["points"])}
    numbers = [number.get(tuple(point[:3])) for point in mesh["points"]]
    result = SimpleNamespace(fails=Counter(), passes=Counter(), rounds=defaultdict(set), barriers=[])
    for run, found in enumerate(runs):
        ways = [(result.passes, walk) for walk in found["walks"]]
        ways += [(result.fails, fail) for fail in found["failed"] if fail[2] == "stuck"]
        for counter, (first, second, *_) in ways:
            pair = numbers[first], numbers[second]
            if None not in pair:
                counter[pair] += WALK_WEIGHT
                result.rounds[min(pair), max(pair)].add(run)
    return result


def side_rays(mesh: dict) -> tuple[list[list[float]], list[int]]:
    """The rays along all connections, and the index of the connection of each."""
    points = mesh["points"]
    rays, owners = [], []
    for index, edge in enumerate(mesh["edges"]):
        line = [points[edge[0]][:3], *(edge[3] if len(edge) > 3 and edge[3] else []), points[edge[1]][:3]]
        for (x1, y1, z1), (x2, y2, z2) in zip(line, line[1:]):
            length = math.hypot(x2 - x1, z2 - z1)
            if length < 0.1:
                continue
            for side in (0.0, -SUSPECT_SIDE, SUSPECT_SIDE):
                right, ahead = -(z2 - z1) / length * side, (x2 - x1) / length * side
                for height in SUSPECT_HEIGHTS:
                    rays.append([round(value, 3) for value in (x1 + right, y1 + height, z1 + ahead,
                                                               x2 + right, y2 + height, z2 + ahead)])
                    owners.append(index)
    return rays, owners


def suspects(server, mesh: dict) -> list[list[int]]:
    """Each connection something stands in or right beside the way of, in the directions bots walk it."""
    rays, owners = side_rays(mesh)
    hit = set()
    for start in range(0, len(rays), RAYS):
        answer = server.request("/api/command?wait=60", {"type": "rays", "args": {"rays": rays[start:start + RAYS]}}, 70)
        hits = (answer.get("result") or {}).get("hits")
        if hits is None:
            raise RuntimeError(f"rays: {answer.get('error') or answer}")
        hit |= {owner for owner, distance in zip(owners[start:], hits) if distance >= 0}
    result = []
    for index in sorted(hit):
        first, second, *more = mesh["edges"][index]
        one_way = more[4] if len(more) > 4 else 0
        result += [way for way, against in (([first, second], -1), ([second, first], 1)) if one_way != against]
    return result


def dead_ends(network: dict, stays: list) -> list:
    """Of the connections without another way ("only" of learn.judge) the ones nobody got past in either direction with at
    most DEAD_END points behind them."""
    number = {tuple(point[:3]): index for index, point in enumerate(network["points"])}
    others: dict[int, set[int]] = defaultdict(set)
    for edge in network["edges"]:
        others[edge[0]].add(edge[1])
        others[edge[1]].add(edge[0])
    result = []
    for entry, numbers in stays:
        if numbers[1] or numbers[3] or not numbers[0] or not numbers[2]:
            continue
        ends = number[tuple(entry[:3])], number[tuple(entry[3:])]
        for start, behind in (ends, ends[::-1]):
            part, todo = {start}, [start]
            while todo and len(part) <= DEAD_END:
                here = todo.pop()
                found = {other for other in others[here] if (here, other) != (start, behind)} - part
                part |= found
                todo += found
            if len(part) <= DEAD_END and behind not in part:
                result.append([entry, numbers])
                break
    return result


def causes(mesh: dict, runs: list[dict], known: list) -> tuple[set, list, list]:
    """Of the connections at least two walks failed on in the same direction: the ones something breakable stands in (a way
    all the same, the bots have to break it), the obstacles in the others the census missed: [position, [fails]], and what
    stays of the breakable things (their frames) in the same form.
    With the obstacles known already in the build and still no way past, the connection itself is wrong."""
    edges = {(min(edge[0], edge[1]), max(edge[0], edge[1])): edge for edge in mesh["edges"]}
    found: dict[tuple[int, int], dict[int, list]] = defaultdict(dict)
    for number, run in enumerate(runs):
        for fail in run["failed"]:
            if fail[2] == "stuck" and len(fail) > 7 and fail[5] and fail[6]:
                found[fail[0], fail[1]][number] = fail
    breakable, solid, frames = set(), [], []
    for (first, second), fails in sorted(found.items()):
        if len(fails) < 2:
            continue
        pair = min(first, second), max(first, second)
        if any(spot[3] for fail in fails.values() for spot in fail[7]):
            breakable.add(pair)
            for fail in fails.values():
                for x, _, z, kind in fail[7]:
                    spot = [round(x, 1), round(fail[5][1], 1), round(z, 1)]
                    if kind == 2 and not any(math.dist(spot, other) < 0.1 for other, _ in frames):
                        frames.append([spot, [len(fails)]])
            continue
        edge = edges.get(pair)
        # Along waypoints the way isn't made from the ground of the census.
        if edge is None or (len(edge) > 4 and edge[4] == 1):
            continue
        for fail in fails.values():
            position, target = fail[5], fail[6]
            if abs(target[1] - position[1]) > OBSTACLE_CLIMB:
                continue    # Stairs, a drop: the rays hit the steps.
            for x, _, z, _ in fail[7]:
                spot = [round(x, 1), round(position[1], 1), round(z, 1)]
                if not any(math.dist(spot, other) < OBSTACLE_SAME for other in [*known, *(entry for entry, _ in solid)]):
                    solid.append([spot, [len(fails)]])
    return breakable, solid, frames


def walked_ways(mesh: dict, runs: list[dict], obstacles: list, known: list) -> list:
    """The connections right past an obstacle all walks got along in both directions, as lines: the ground around the
    obstacle is gone in the next build, and valid ways with it. Of the known ones the ones nobody failed on now."""
    good = Counter((walk[0], walk[1]) for run in runs for walk in run["walks"])
    bad = {tuple(sorted(fail[:2])) for run in runs for fail in run["failed"]}
    result, failed = [], set()
    for edge in mesh["edges"]:
        first, second = edge[0], edge[1]
        line = shared.mesh_ways({"points": mesh["points"], "edges": [edge]})[0]
        ends = frozenset((tuple(line[0]), tuple(line[-1])))
        if tuple(sorted((first, second))) in bad:
            failed.add(ends)
        elif min(good[first, second], good[second, first]) >= len(runs) and not (len(edge) > 5 and edge[5]) \
                and shared.hits_obstacle(line, obstacles):
            result.append(line)
    here = {frozenset((tuple(line[0]), tuple(line[-1]))) for line in result}
    return [line for line in known if frozenset((tuple(line[0]), tuple(line[-1]))) not in failed | here] + result


def learn_walks(level: str, mode: str, navzones: Path, files: list[Path]) -> None:
    mesh = shared.load(navzones / f"{level}_{mode}.json")
    runs = [json.loads(file.read_text()) for file in files]
    note = f"Walking test on {mode}, {len(runs)} times."
    breakable, solid, frames = causes(mesh, runs, check.obstacles(level))
    ends = [[mesh["points"][point][:3] for point in pair] for pair in breakable]
    count = learn.write(level, {"obstacles": solid, "frames": frames}, note)
    # Lines through a frame are measured again.
    lines = fit.load(level)
    new = {ends: line for ends, line in lines.items() if not frames or not shared.hits_obstacle(
        [ends[:3], *(line[0] if line[1] is None else line[1]), ends[3:]], [spot for spot, _ in frames])}
    if len(new) < len(lines):
        fit.save(level, new)
    print(f"{level}: {len(breakable)} connections through breakable things stay, {count} obstacles and frames new")
    for first, second in ends:
        print("  breakable:", first, second)

    ways = walked_ways(mesh, runs, check.obstacles(level), check.walked(level))
    file = check.walked_file(level)
    if ways or file.is_file():
        file.parent.mkdir(exist_ok=True)
        file.write_text("[\n" + ",\n".join(json.dumps(way, separators=(",", ":")) for way in ways) + "\n]\n", encoding="utf-8")
    print(f"{level}: {len(ways)} connections right past an obstacle the bots walked every time stay")

    around = set()
    for spot, _ in solid:
        for edge in mesh["edges"]:
            line = [mesh["points"][edge[0]][:3], *(edge[3] if len(edge) > 3 and edge[3] else []), mesh["points"][edge[1]][:3]]
            if shared.hits_obstacle(line, [spot]):
                around |= {tuple(line[0] + line[-1]), tuple(line[-1] + line[0])}
    kept = around | {tuple(one + other) for first, second in ends for one, other in ((first, second), (second, first))}
    for file in sorted(navzones.glob(f"{level}_*.json")):
        if file.stem.rpartition("_")[0] != level:
            continue
        network = shared.load(file)
        found = learn.judge(network, tries(mesh, runs, network))
        dead = dead_ends(network, found["only"])
        found["blockedEdges"] += dead
        found["only"] = [stay for stay in found["only"] if stay not in dead]
        for key in ("blockedEdges", "blockedTraces", "oneWay", "only"):
            found[key] = [entry for entry in found[key] if tuple(entry[0]) not in kept]
        count = learn.write(file.stem, found, note)
        print(f"{file.stem}: {len(found['blockedEdges']) + len(found['blockedTraces'])} left out, "
              f"{len(found['oneWay'])} one way only, {len(found['only'])} without another way stay, {count} new")
        for entry, numbers in found["only"]:
            print("  stays:", entry, numbers)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("level")
    parser.add_argument("mode")
    parser.add_argument("--server", default="http://127.0.0.1:8765")
    parser.add_argument("--navzones", type=Path, default=Path(__file__).resolve().parents[4] / "navzones")
    parser.add_argument("--out", type=Path)
    parser.add_argument("--share", type=float, default=1.0, help="only this share of the pieces (a sample)")
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--only", help="only these connections, e.g. 18-51,250-236")
    parser.add_argument("--suspects", action="store_true", help="only the connections rays hit something beside")
    parser.add_argument("--learn", type=Path, nargs="+", metavar="FILE", help="results of walks (--out)")
    options = parser.parse_args()
    if options.learn:
        learn_walks(options.level, options.mode, options.navzones, options.learn)
        return 0
    server = tools.Server(options.server)
    mesh = shared.load(options.navzones / f"{options.level}_{options.mode}.json")
    old = tools.quiet_bots(server)
    try:
        tools.switch_level(server, options.level, options.mode, True)
        server.rcon("vu.DesertingAllowed", "true")
        end = time.monotonic() + 90
        bots = 0
        while time.monotonic() < end:
            time.sleep(4)
            alive = tools._bots_alive(server)
            if alive and alive == bots:
                break
            bots = alive
        if not bots:
            print("no bots", file=sys.stderr)
            return 1
        length = {(min(e[0], e[1]), max(e[0], e[1])): e[2] for e in mesh["edges"]}
        total = 2 * sum(length.values())
        never = {(e[1], e[0]) if e[6] == 1 else (e[0], e[1]) for e in mesh["edges"] if len(e) > 6 and e[6]}
        rng = random.Random(options.seed)
        cut = pieces(circuits(mesh["edges"], rng), length, max(60.0, total / (bots * PIECES_PER_BOT)), never)
        if options.only:
            cut = [[int(point) for point in way.split("-")] for way in options.only.split(",")]
        elif options.suspects:
            cut = suspects(server, mesh)
        rng.shuffle(cut)
        cut = cut[:max(1, math.ceil(len(cut) * options.share))]
        started, batch, first = time.monotonic(), [], True
        walks, fails = [], []

        def command(args: dict) -> dict:
            answer = server.request("/api/command?wait=60", {"type": "tour", "args": args}, 70)
            if "left" not in (answer.get("result") or {}):
                raise RuntimeError(f"tour: {answer.get('error') or answer}")
            walks.extend(answer["result"].get("walked") or [])
            fails.extend(answer["result"].get("failed") or [])
            return answer["result"]

        for index, piece in enumerate(cut):
            batch.append(piece)
            if sum(map(len, batch)) >= SEND or index == len(cut) - 1:
                left = command({"tours": batch, "add": not first})["left"]
                batch, first = [], False
        print(f"{options.level}_{options.mode}: {bots} bots, {len(cut)} pieces, {sum(length[min(way), max(way)] for piece in cut for way in zip(piece, piece[1:])) / 1000:.1f} km", flush=True)
        while left and time.monotonic() - started < MAX_SECONDS:
            time.sleep(3)
            left = command({"add": True})["left"]
        took = time.monotonic() - started
        command({"add": True})
        found = summary(mesh["edges"], walks, fails)
        found.update(level=options.level, mode=options.mode, bots=bots, seconds=round(took), left=left, of=2 * len(mesh["edges"]) - len(never))
        if options.out:
            options.out.write_text(json.dumps(found | {"walks": walks, "failed": fails}))
        print(found)
    finally:
        tools.restore_bots(server, old)
        server.rcon("vu.DesertingAllowed", "false")
    return 0


if __name__ == "__main__":
    sys.exit(main())
