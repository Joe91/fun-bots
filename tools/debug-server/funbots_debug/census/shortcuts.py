"""Short connections between the roads of a layout that save its vehicles a long way round (`census autoroads --shortcuts`).

The roads as a network of waypoint and direction, as the drivers use it (NodeCollection:_VehicleField): turning round costs
TURN metres, a sharp corner CORNER. Between every vehicle spawn or objective and every objective: which straight connection
of LENGTH metres over free ground (the census) would save the most? The best one is taken, then it is looked again. What
works in both directions with a heavy and a light vehicle becomes a road, linked at both ends.
"""
from __future__ import annotations

import heapq
import math
import time

import numpy

from . import record, roads
from .autoroads import HEAVY, LIGHT, Layout, is_land

TURN, CORNER = 60.0, 10.0       # What the drivers count for it (VEHICLE_TURN_BACK_COST, VEHICLE_TURN_SHARP_COST).
TURN_COSINE, CORNER_COSINE = -0.4, 0.3
LENGTH = (10.0, 45.0)           # Metres of a connection,
SLOPE = 0.25                    # not steeper than this.
SAVES = 100.0                   # It saves at least this many metres on one way.
GOAL_RANGE, GOAL_HEIGHT = 45.0, 8.0  # The roads this close to an objective lead there.
SPAWN_RANGE = 15.0
COUNT = 12                      # At most this many for a layout.
LOOKED_AT = 1500                # Candidates looked at each time, the best ones first,
TRIED = 400                     # and how many of them have free ground and are calculated in full.
SAME = 12.0                     # One with both ends this close to one that saved too little isn't calculated.
MOVED = 0.5
DRIVE_TIME = 30.0
NO_VEHICLE_WAIT = 10.0


class Network:
    """The land roads: state 2 * index is a waypoint left towards the next one, 2 * index + 1 towards the one before."""

    def __init__(self, data):
        self.nodes = [node for path in data.paths.values() if is_land(path) for node in path.nodes]
        self.index = {(node.path, node.point): number for number, node in enumerate(self.nodes)}
        self.edges: list[list[tuple[int, float]]] = [[] for _ in range(2 * len(self.nodes))]
        for number, node in enumerate(self.nodes):
            self.edges[2 * number].append((2 * number + 1, TURN))
            self.edges[2 * number + 1].append((2 * number, TURN))
            following = self.index.get((node.path, node.point + 1))
            if following is not None:
                length = math.dist(node.pos, self.nodes[following].pos)
                self.edges[2 * number].append((2 * following, length))
                self.edges[2 * following + 1].append((2 * number + 1, length))
            for link in node.links or []:
                if tuple(link) in self.index:
                    self._connect(number, self.index[tuple(link)])

    def _heading(self, number: int, backwards: int) -> tuple[float, float]:
        node = self.nodes[number]
        for step, sign in ((-1, 1), (1, -1)) if backwards else ((1, 1), (-1, -1)):
            other = self.index.get((node.path, node.point + step))
            if other is not None:
                x = (self.nodes[other].pos[0] - node.pos[0]) * sign
                z = (self.nodes[other].pos[2] - node.pos[2]) * sign
                length = math.hypot(x, z)
                return (x / length, z / length) if length > 0.0 else (0.0, 0.0)
        return 0.0, 0.0

    def _connect(self, start: int, end: int) -> None:
        a, b = self.nodes[start].pos, self.nodes[end].pos
        length = math.dist(a, b)
        along = ((b[0] - a[0]) / length, (b[2] - a[2]) / length) if length > 4.0 else None
        for leaves in (0, 1):
            for arrives in (0, 1):
                before, after = self._heading(start, leaves), self._heading(end, arrives)
                cost = length
                for one, two in ((before, along), (along, after)) if along else ((before, after),):
                    cosine = one[0] * two[0] + one[1] * two[1]
                    cost += TURN if cosine < TURN_COSINE else CORNER if cosine < CORNER_COSINE else 0.0
                self.edges[2 * start + leaves].append((2 * end + arrives, cost))

    def with_connection(self, start: int, end: int) -> "Network":
        """A copy with a connection between the two waypoints, both ways."""
        copy = Network.__new__(Network)
        copy.nodes, copy.index = self.nodes, self.index
        copy.edges = [list(edges) for edges in self.edges]
        copy._connect(start, end)
        copy._connect(end, start)
        return copy

    def reversed(self) -> list[list[tuple[int, float]]]:
        edges: list[list[tuple[int, float]]] = [[] for _ in self.edges]
        for state, following in enumerate(self.edges):
            for other, cost in following:
                edges[other].append((state, cost))
        return edges

    def distances(self, states: list[int], edges=None) -> list[float]:
        """Metres from the closest of the states to every state."""
        edges = self.edges if edges is None else edges
        result = [math.inf] * len(edges)
        queue = [(0.0, state) for state in states]
        for state in states:
            result[state] = 0.0
        while queue:
            cost, state = heapq.heappop(queue)
            if cost > result[state]:
                continue
            for other, more in edges[state]:
                if cost + more < result[other]:
                    result[other] = cost + more
                    heapq.heappush(queue, (cost + more, other))
        return result


def ways(layout: Layout, network: Network) -> tuple[list[tuple[str, list[int]]], list[tuple[str, list[int]]]]:
    """Where the vehicles start (spawns and objectives) and where they go: name and states."""
    def around(position, limit: float) -> list[int]:
        return [number for number, node in enumerate(network.nodes)
                if math.hypot(node.pos[0] - position[0], node.pos[2] - position[2]) < limit
                and abs(node.pos[1] - position[1]) < GOAL_HEIGHT]

    starts, goals = [], []
    for spawn in layout.spawns:
        close = around(spawn["pos"], SPAWN_RANGE)
        if close:
            number = min(close, key=lambda number: math.dist(network.nodes[number].pos, spawn["pos"]))
            # At the begin of a road the vehicle looks along it.
            states = [2 * number] if network.nodes[number].point <= 2 else [2 * number, 2 * number + 1]
            starts.append((f"{spawn['kind']} {[round(value) for value in spawn['pos']]}", states))
    for name, center in layout.zones.items():
        close = around(center, GOAL_RANGE)
        if close:
            goals.append((name, [2 * number + way for number in close for way in (0, 1)]))
    return starts + goals, goals


def _table(network: Network, starts, goals) -> list[list[float]]:
    result = []
    for _, states in starts:
        metres = network.distances(states)
        result.append([min(metres[state] for state in goal) for _, goal in goals])
    return result


def saving(network: Network, start: int, end: int, starts, goals, table) -> dict:
    """What a connection saves: on the way that gains the most, and in all."""
    after = _table(network.with_connection(start, end), starts, goals)
    gains = [(table[i][j] - after[i][j], starts[i][0], goals[j][0], table[i][j])
             for i in range(len(starts)) for j in range(len(goals)) if math.isfinite(table[i][j])]
    best = max(gains, default=(0.0, "", "", 0.0))
    return {"saves": round(best[0]), "from": best[1], "to": best[2], "metres": round(best[3]),
            "total": round(sum(gain[0] for gain in gains if gain[0] > 20.0))}


def find(layout: Layout, count: int = COUNT) -> list[dict]:
    """The connections worth a road, the best one first, each one with the ones before in place."""
    network = Network(layout.data)
    starts, goals = ways(layout, network)
    if not goals:
        return []
    places = numpy.array([node.pos for node in network.nodes])
    one, two = [], []
    for number, place in enumerate(places):
        apart = places - place
        length = numpy.sqrt((apart ** 2).sum(1))
        fits = numpy.nonzero((length >= LENGTH[0]) & (length <= LENGTH[1]) & (numpy.abs(apart[:, 1]) <= SLOPE * length))[0]
        one += [number] * len(fits)
        two += fits.tolist()
    if not one:
        return []
    one, two = numpy.array(one), numpy.array(two)
    length = numpy.sqrt(((places[one] - places[two]) ** 2).sum(1))
    found: list[dict] = []
    while len(found) < count:
        table, back = _table(network, starts, goals), network.reversed()
        # Without the turns at its ends, for all at once: never less than what it saves.
        there = numpy.array([network.distances(states) for _, states in starts]).reshape(len(starts), -1, 2).min(2)
        onwards = numpy.array([network.distances(states, back) for _, states in goals]).reshape(len(goals), -1, 2).min(2)
        total, most = numpy.zeros(len(one)), numpy.zeros(len(one))
        for i in range(len(starts)):
            for j in range(len(goals)):
                if math.isfinite(table[i][j]):
                    gain = table[i][j] - (there[i][one] + length + onwards[j][two])
                    total += numpy.where(gain > SAVES, gain, 0.0)
                    most = numpy.maximum(most, gain)
        best, poor = None, []
        for index in numpy.argsort(-total, kind="stable")[:LOOKED_AT]:
            if most[index] <= SAVES or len(poor) >= TRIED:
                continue
            start, end = int(one[index]), int(two[index])
            a, b = network.nodes[start].pos, network.nodes[end].pos
            if any(math.dist(a, c) < SAME and math.dist(b, d) < SAME for c, d in poor) \
                    or layout.ground.blocked(a, b, 0.0) or layout.ground.blocked(b, a, 0.0):
                continue
            gain = saving(network, start, end, starts, goals, table)
            if gain["saves"] >= SAVES:
                best = {**gain, "a": (network.nodes[start].path, network.nodes[start].point), "b": (network.nodes[end].path, network.nodes[end].point),
                        "ends": [list(a), list(b)]}
                network = network.with_connection(start, end)
                break
            poor.append((a, b))
        if best is None:
            break
        found.append(best)
    return found


def describe(shortcut: dict) -> str:
    a, b = shortcut["ends"]
    return (f"{shortcut['a'][0]}:{shortcut['a'][1]} - {shortcut['b'][0]}:{shortcut['b'][1]}, {math.dist(a, b):.0f} m at "
            f"{[round(value) for value in a]}: saves {shortcut['saves']} of {shortcut['metres']} m from {shortcut['from']} to {shortcut['to']}")


def drive(server, layout: Layout, found: list[dict], pick, log=print, save=None) -> list[int]:
    """Drives them both ways and adds the ones that work to layout.data: the new paths. One that saves too little by now
    (another one beside it is there) is left out."""
    paths: list[int] = []
    for shortcut in found:
        network = Network(layout.data)
        start, end = network.index.get(shortcut["a"]), network.index.get(shortcut["b"])
        if start is None or end is None or any(math.dist(network.nodes[number].pos, place) > MOVED
                                               for number, place in zip((start, end), shortcut["ends"])):
            log(f"{describe(shortcut)}: the roads changed")
            continue
        starts, goals = ways(layout, network)
        if saving(network, start, end, starts, goals, _table(network, starts, goals))["saves"] < SAVES:
            log(f"{describe(shortcut)}: no longer needed")
            continue
        way = record.resample(shortcut["ends"], record.VEHICLE.spacing)
        failed = next((reason for kinds in (HEAVY, LIGHT) for points in (way, way[::-1])
                       if (reason := _drive(server, points, kinds, pick)) is not None), None)
        if failed is not None:
            log(f"{describe(shortcut)}: {failed}")
            continue
        path, links = layout.add([list(point[:3]) + [roads.EXACT_SPEED] for point in way], [])
        log(f"{describe(shortcut)}: vehicle path {path}, linked {links}")
        paths.append(path)
        if save is not None:
            save()
    return paths


def _drive(server, points, kinds: tuple[str, ...], pick) -> str | None:
    """What stopped the vehicle (of one of these kinds), None if it got through. The combat-area differs by team around the
    bases, and a bot that dies on the way or a level without such a vehicle for the moment says nothing about the way."""
    reason = None
    for team in (1, 2, 1, 2):
        vehicle = next((vehicle for kind in kinds if (vehicle := pick(kind, points[0])) is not None), None)
        if vehicle is None:
            reason = f"none of {', '.join(kinds[:3])} ..."
            time.sleep(NO_VEHICLE_WAIT)
            continue
        result = record.walk(server, points, vehicle=vehicle["id"], timeout=DRIVE_TIME, team=team)
        if result.get("status") == "done":
            return None
        stopped = f"{vehicle.get('name')} {result.get('status')} at {[round(value) for value in result.get('pos') or []]}"
        if reason is not None and result.get("status") == "stuck":
            return stopped
        reason = stopped
    return reason
