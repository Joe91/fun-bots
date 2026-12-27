"""The walking test: all bots walk every connection of a mesh once in each direction, without a fight.

Rounds of the same version differ by 30 % in how often the bots get stuck, and most connections are never walked in them. Here
every version walks the same: a closed route over every connection in both directions exists for each part of a mesh (as many
ways lead to a point as away from it), without a metre walked twice. It is cut into pieces of the same length, more than
there are bots, so that all are busy until the end. The bots walk as in a round (ext/Server/Debug/MeshTour.lua).

  python3 -m funbots_debug.census.tour <Level> <Mode> [--server URL] [--out FILE] [--share 0.2] [--seed 1]
"""
from __future__ import annotations

import argparse
import gzip
import json
import math
import random
import sys
import time
from collections import defaultdict
from pathlib import Path

from . import __main__ as tools
from . import shared

PIECES_PER_BOT = 3
SEND = 2500             # Points in one command.
MAX_SECONDS = 1500.0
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


def pieces(routes: list[list[int]], length: dict, size: float) -> list[list[int]]:
    result = []
    for route in routes:
        piece, walked = [route[0]], 0.0
        for a, b in zip(route, route[1:]):
            piece.append(b)
            walked += length[min(a, b), max(a, b)]
            if walked >= size:
                result.append(piece)
                piece, walked = [b], 0.0
        if len(piece) > 1:
            result.append(piece)
    return result


def read_events(file: Path, since: float) -> list[dict]:
    result = []
    try:
        with gzip.open(file, "rt", encoding="utf-8") as lines:
            for line in lines:
                if '"tour_' in line:
                    result += [event for event in json.loads(line)["payload"].get("events") or []
                               if str(event.get("type")).startswith("tour_") and event["t"] >= since]
    except EOFError:
        pass    # Still written to.
    return result


def summary(edges: list, events: list[dict]) -> dict:
    length = {(min(e[0], e[1]), max(e[0], e[1])): e[2] for e in edges}
    walked, slow, metres, seconds = 0, 0, 0.0, 0.0
    fails: dict[str, list] = defaultdict(list)
    for event in events:
        if event["type"] == "tour_walk":
            for a, b, took in event["walked"]:
                way = length.get((min(a, b), max(a, b)), 0.0)
                walked, metres, seconds = walked + 1, metres + way, seconds + took
                slow += took > way / WALK_SPEED + 2.0
        elif event["type"] == "tour_fail":
            fails[event["kind"]].append([event["from"], event["to"], event.get("pos")])
    return {"walked": walked, "metres": round(metres), "speed": round(metres / max(seconds, 1.0), 2), "slow": slow,
            "fails": {kind: len(found) for kind, found in fails.items()}, "where": fails}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("level")
    parser.add_argument("mode")
    parser.add_argument("--server", default="http://127.0.0.1:8765")
    parser.add_argument("--navzones", type=Path, default=Path(__file__).resolve().parents[4] / "navzones")
    parser.add_argument("--out", type=Path)
    parser.add_argument("--share", type=float, default=1.0, help="only this share of the pieces (a sample)")
    parser.add_argument("--seed", type=int, default=1)
    options = parser.parse_args()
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
        rng = random.Random(options.seed)
        cut = pieces(circuits(mesh["edges"], rng), length, max(60.0, total / (bots * PIECES_PER_BOT)))
        rng.shuffle(cut)
        cut = cut[:max(1, math.ceil(len(cut) * options.share))]
        state = server.request("/api/state")
        since = max((frame.get("t") or 0.0) for frame in [state]) if state.get("t") else 0.0
        started, batch, first = time.monotonic(), [], True

        def command(args: dict) -> dict:
            answer = server.request("/api/command", {"type": "tour", "args": args}, 60)
            if not answer.get("ok"):
                raise RuntimeError(f"tour: {answer}")
            return answer["data"]

        for index, piece in enumerate(cut):
            batch.append(piece)
            if sum(map(len, batch)) >= SEND or index == len(cut) - 1:
                left = command({"tours": batch, "add": not first})["left"]
                batch, first = [], False
        print(f"{options.level}_{options.mode}: {bots} bots, {len(cut)} pieces, {total * options.share / 1000:.1f} km", flush=True)
        while left and time.monotonic() - started < MAX_SECONDS:
            time.sleep(3)
            left = command({"add": True})["left"]
        took = time.monotonic() - started
        command({})
        time.sleep(3)
        recording = Path(server.meta()[1]["recording"])
        found = summary(mesh["edges"], read_events(recording, since))
        found.update(level=options.level, mode=options.mode, bots=bots, seconds=round(took), left=left, of=2 * len(mesh["edges"]))
        if options.out:
            options.out.write_text(json.dumps(found))
        print({key: value for key, value in found.items() if key != "where"})
    finally:
        tools.restore_bots(server, old)
        server.rcon("vu.DesertingAllowed", "false")
    return 0


if __name__ == "__main__":
    sys.exit(main())
