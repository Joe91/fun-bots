"""Where the boats land: the crew gets out at the end of a water-path only with an "exit" there. Without one its driver sat
in the boat on the beach until it counted as stuck (MP_017 Rush: half a minute at every landing).

`census lint` finds the ends without one, `census autoroads --links --write` adds it.
"""
from __future__ import annotations

import math

from ..paths.mapfile import MapData, Node

# Another water-path begins this close to the end (metres): the boat goes on, as GameDirector.lua (LANDING_START_DISTANCE).
GOES_ON = 45.0
LINK_POINTS = 5     # ...or one of the last points has a link to one.
EXIT = {"inputs": [35], "onlyPassengers": False, "time": 0.5, "type": "exit"}    # As the node-editor records it.


def _is_water(path) -> bool:
    """For boats only, not a path of amphibious vehicles."""
    return [str(vehicle).lower() for vehicle in path.vehicles] == ["water"]


def open_landings(data: MapData) -> list[Node]:
    """The last waypoints of the water-paths where the boats land, without an "exit"."""
    water = {index: path for index, path in data.paths.items() if path.nodes and _is_water(path)}
    result = []
    for index, path in water.items():
        end = path.nodes[-1]
        if end.data.get("Action"):
            continue
        if any(link[0] in water for node in path.nodes[-LINK_POINTS:] for link in node.links):
            continue
        if any(other != index and math.dist(water[other].nodes[0].pos, end.pos) <= GOES_ON for other in water):
            continue
        result.append(end)
    return result


def add_exits(data: MapData) -> int:
    ends = open_landings(data)
    for node in ends:
        node.data["Action"] = {**EXIT, "inputs": list(EXIT["inputs"])}
    return len(ends)
