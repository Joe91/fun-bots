"""The vehicle-mesh of a layout from a scan of its whole area (`census vehicles`), the mesh of the soldiers stays as it is.

Land vehicles leave the roads where their mesh leads to the objective (Bot:_StartFreeDrive). The census of a mode without
an open mesh has only the ground around its objectives and spawns: islands. A scan of the whole area for the vehicles alone:

    python -m funbots_debug.census run MP_007_ConquestLarge0 --arena ...    # then the file into census/vehicles/
    python -m funbots_debug.census vehicles MP_007_ConquestLarge0 --write --db ../../mod.db

`census shared` does it as well for every mode with such a scan.

Places the scan takes for free and drivers get stuck at round after round (a step in a slope, a wreck) are learned from
recordings of rounds, of all modes of the level, and are left out from then on (vehicle_spots.json):

    python -m funbots_debug.census vehicles XP5_002_ConquestLarge0 --learn recordings/*.jsonl.gz --write
"""
from __future__ import annotations

import itertools
import json
import math
from pathlib import Path

from ..paths.mapfile import MapData
from . import check, learn, navpaths, navzones as nz, record, shared
from .store import load

FOLDER = "vehicles"
SPOTS = Path(__file__).with_name("vehicle_spots.json")
SPOT_SAME = 8.0        # Stuck this close to each other: the same place,
SPOT_ROUNDS = 2        # in at least this many rounds,
SPOT_SHARE = 0.2       # and at least this often compared to the vehicles that came past.
SPOT_CELL = 4.0
SPOT_OBJECTIVE = 40.0  # Closer to the objective of the driver: it is there.
SPOT_POINT = 5.0       # Points of the mesh this close to the spot go,
SPOT_WAY = 3.5         # and connections that lead past it this close.
SPOT_HEIGHT = 4.0
SPOT_LOOSE = 4         # At most this many points may lose their connection to the rest by it.


CTF = "_CaptureTheFlag0"
ROADS = "_ConquestLarge0"     # The layout the roads are taken from if there are none.


def scan_file(census: Path, name: str) -> Path:
    file = census / FOLDER / f"{name}.json.gz"
    return census / file.name if name.endswith(CTF) and not file.is_file() else file


def road_nodes(mapfiles: Path, name: str) -> tuple[dict, bool]:
    """The waypoints the mesh starts from, and whether they are the ones of the layout itself."""
    nodes = navpaths.attach_nodes(MapData.load(mapfiles / f"{name}.map"))
    if name.endswith(CTF) and not any("land" in (path["vehicles"] or []) for path in nodes.values()):
        return navpaths.attach_nodes(MapData.load(mapfiles / f"{name.removesuffix(CTF)}{ROADS}.map")), False
    return nodes, True


def network(scan: dict, attach: dict, obstacles: list | None = None) -> dict:
    """The vehicle-mesh of the whole scan with its junctions at the roads: as navzones.build makes it. attach: the
    waypoints of the layout (navpaths.attach_nodes)."""
    areas = [area for area in scan.get("areas") or [] if area.get("cells")]
    grid = nz._Merged(areas)
    if obstacles:
        shared.put_obstacles(grid, obstacles)
    clearance = nz._clearance(grid)
    nodes = nz._Nodes({"nodes": attach})
    walked = nz._walked(grid, nodes, nz._land(nodes), 3.0)
    return nz._network(grid, clearance, nz.vehicle_surfaces(grid, clearance, set(grid.surfaces)), walked, nodes,
                       lambda x, z: False, nz.VEHICLE, False, (walked, nodes))


def put(data: dict, census: dict, vehicle: dict) -> dict:
    """The mesh of the mode with this one for the vehicles: which of its points are in the zones."""
    data = dict(data, vehicle=dict(vehicle, points=[list(point) for point in vehicle["points"]]))
    tests = {area.get("name"): nz._zone_test(census, area)[0] for area in census.get("areas") or []}
    zones = []
    for zone in data["zones"]:
        inside = tests[zone["name"]]
        within = [index for index, point in enumerate(data["vehicle"]["points"]) if inside(point[0], point[2])]
        for index in within:
            data["vehicle"]["points"][index][5] |= nz.IN_ZONE
        zones.append(dict(zone, vehicleInside=within))
    data["zones"] = zones
    return data


def stuck_spots(rounds: list[tuple[list, dict]]) -> list[list]:
    """The places on the mesh where drivers got stuck in round after round: [[x, y, z, times, vehicles that got past, rounds]].
    rounds: of each one what round_drives found."""
    left = [(number, pos) for number, (stuck, _) in enumerate(rounds) for pos in stuck]
    spots = []
    while left:
        middle = max(left, key=lambda entry: sum(math.dist(entry[1], other[1]) < SPOT_SAME for other in left))[1]
        here = [entry for entry in left if math.dist(entry[1], middle) < SPOT_SAME]
        left = [entry for entry in left if entry not in here]
        count = len({number for number, _ in here})
        if count < SPOT_ROUNDS:
            continue
        past = sum(len(set().union(*(cells.get((round(middle[0] / SPOT_CELL) + i, round(middle[2] / SPOT_CELL) + j), set())
                                     for i in (-1, 0, 1) for j in (-1, 0, 1)))) for _, cells in rounds)
        if len(here) >= SPOT_SHARE * max(past, 1):
            spots.append([*(round(value, 1) for value in middle), len(here), past, count])
    return spots


def round_drives(messages, centers: dict[str, list], skip: tuple = ()) -> tuple[list, dict]:
    """One round: where drivers on the mesh got stuck, not at their objective (they drive up and down there), and which
    vehicles were in each cell of the ground. centers: of the objectives. skip: names of vehicles that don't count."""
    drivers: dict[str, tuple] = {}
    stuck, cells = [], {}
    for message in messages:
        for frame in message.get("frames") or []:
            bots = {bot["id"]: bot for bot in frame.get("bots") or []}
            for vehicle in frame.get("vehicles") or []:
                for seat in vehicle.get("occupants") or []:
                    bot = bots.get(seat["id"]) if seat["seat"] == 0 else None
                    if bot is None:
                        continue
                    drivers[bot["name"]] = (bool(bot.get("zone")), bot.get("objective"))
                    if bot.get("zone"):
                        x, _, z = vehicle["pos"]
                        cells.setdefault((round(x / SPOT_CELL), round(z / SPOT_CELL)), set()).add((vehicle["id"], bot["name"]))
        for event in message.get("events") or []:
            if event.get("type") != "vehicle_stuck" or any(name in str(event.get("vehicle")) for name in skip):
                continue
            on_mesh, objective = drivers.get(event.get("bot"), (False, None))
            center = centers.get(objective)
            if on_mesh and (center is None or math.dist(center[::2], event["pos"][::2]) > SPOT_OBJECTIVE):
                stuck.append(event["pos"])
    return stuck, cells


def drives_of(recording: Path, centers: dict[str, dict], skip: tuple) -> tuple[str | None, tuple]:
    """The layout of a recording and round_drives of it. centers: of each layout."""
    messages = learn.read(recording)
    first = []
    for message in messages:
        first.append(message)
        name = learn.layout(message)
        if name:
            if name not in centers:
                return None, ([], {})
            return name, round_drives(itertools.chain(first, messages), centers[name], skip)
    return None, ([], {})


def _parts(count: int, edges: list) -> list[int]:
    """Of each point the size of its part of the mesh."""
    above = list(range(count))

    def top(index: int) -> int:
        while above[index] != index:
            above[index] = above[above[index]]
            index = above[index]
        return index

    for edge in edges:
        above[top(edge[0])] = top(edge[1])
    sizes: dict[int, int] = {}
    for index in range(count):
        sizes[top(index)] = sizes.get(top(index), 0) + 1
    return [sizes[top(index)] for index in range(count)]


def leave_out(vehicle: dict, spots: list, log=lambda message: None) -> tuple[dict, int]:
    """The vehicle-mesh without the ground right at the spots: the points there and the connections over them. A spot
    without a way around it stays (the mesh would fall apart). Returns the mesh and the number of spots left out."""
    count = 0
    for spot in spots:
        def close(pos, reach: float) -> bool:
            return abs(pos[1] - spot[1]) < SPOT_HEIGHT and math.dist(pos[:3:2], spot[:3:2]) < reach

        points = vehicle["points"]
        gone = {index for index, point in enumerate(points) if close(point, SPOT_POINT)}
        edges = [edge for edge in vehicle["edges"] if edge[0] not in gone and edge[1] not in gone and not any(
            close(pos, SPOT_WAY) for pos in record.resample([points[edge[0]][:3], *(edge[3] if len(edge) > 3 else []),
                                                             points[edge[1]][:3]], 1.0))]
        if len(edges) == len(vehicle["edges"]):
            continue
        before, after = _parts(len(points), vehicle["edges"]), _parts(len(points), edges)
        # Points that hang on nothing any more go too, but only a handful.
        loose = {index for index in range(len(points)) if index not in gone and after[index] < min(before[index], SPOT_LOOSE)}
        if len(loose) > SPOT_LOOSE or any(after[index] < before[index] - len(gone) - len(loose)
                                          for index in range(len(points)) if index not in gone | loose):
            log(f"  no way around {[round(value) for value in spot[:3]]}, it stays")
            continue
        order = [index for index in range(len(points)) if index not in gone | loose]
        place = {old: new for new, old in enumerate(order)}
        vehicle = dict(vehicle, points=[points[index] for index in order],
                       edges=[[place[edge[0]], place[edge[1]], *edge[2:]] for edge in edges
                              if edge[0] in place and edge[1] in place],
                       attach=[[*entry[:2], place[entry[2]], *entry[3:]] for entry in vehicle.get("attach") or []
                               if entry[2] in place])
        count += 1
    return vehicle, count


_tried: dict[str, list] = {}  # Spots of a run without --write.


def _known() -> dict[str, list]:
    return json.loads(SPOTS.read_text(encoding="utf-8")) if SPOTS.is_file() else {}


def spots_of(level: str) -> list:
    return [*_known().get(level, []), *_tried.get(level, [])]


def add_spots(level: str, spots: list, write: bool) -> None:
    if not write:
        _tried[level] = spots
        return
    known = _known()
    if spots:
        known[level] = [*known.get(level, []), *spots]
        lines = [f"  {json.dumps(name)}: [\n    " + ",\n    ".join(json.dumps(spot) for spot in known[name]) + "\n  ]"
                 for name in sorted(known)]
        SPOTS.write_text("{\n" + ",\n".join(lines) + "\n}\n", encoding="utf-8")


def common(meshes: dict[str, dict]) -> dict:
    """The shared vehicle-mesh of the modes: the points of all of them, sorted by the modes that have them and by place."""
    points: dict[tuple, list] = {}
    masks: dict[tuple, int] = {}
    for number, name in enumerate(sorted(meshes)):
        for point in (meshes[name].get("vehicle") or {}).get("points") or []:
            key = tuple(point[:3])
            points.setdefault(key, [*point[:5], point[5] & ~nz.IN_ZONE])
            masks[key] = masks.get(key, 0) | 1 << number
    order = sorted(points, key=lambda key: (masks[key], math.floor(key[0] / shared.TILE), math.floor(key[2] / shared.TILE), key))
    index_of = {key: index for index, key in enumerate(order)}
    edges: dict[tuple, list] = {}
    for name in sorted(meshes):
        vehicle = meshes[name].get("vehicle")
        for edge in vehicle["edges"] if vehicle else []:
            a, b = (index_of[tuple(vehicle["points"][index][:3])] for index in edge[:2])
            edges.setdefault((a, b), [a, b, *edge[2:]])
    return {"points": [points[key] for key in order], "edges": list(edges.values())}


def widen(level: str, names: list[str], navzones: Path, mapfiles: Path, census: Path, log=print) -> tuple[dict, dict]:
    """The shared mesh of the level and the whole meshes of all its modes, with the vehicle-meshes of the scans of these
    modes, all without the spots learned. No meshes: nothing changed."""
    base = json.loads(shared.base_file(navzones, level).read_text(encoding="utf-8"))
    meshes = {file.stem: shared.load(file) for file in sorted(navzones.glob(f"{level}_*.json"))
              if shared.is_section(file) and json.loads(file.read_text(encoding="utf-8"))["base"] == level}
    spots, changed = spots_of(level), False
    for name in sorted(set(names) | (set(meshes) if spots else set())):
        if not meshes[name].get("vehicle") and name not in names:
            continue
        if name in names:
            nodes, own = road_nodes(mapfiles, name)
            found = network(load(scan_file(census, name)), nodes, check.obstacles(level))
            if not own:
                found = dict(found, attach=[])
        else:
            found = meshes[name]["vehicle"]
        found, count = leave_out(found, spots, lambda message: log(f"{name}:{message}"))
        if name not in names and not count:
            continue
        changed = True
        before = meshes[name].get("vehicle") or {"points": [], "attach": []}
        meshes[name] = put(meshes[name], load(census / f"{name}.json.gz"), found)
        log(f"{name}: vehicle-mesh {len(before['points'])} -> {len(found['points'])} points, {found['stats']['parts']} parts, "
            f"{len(before['attach'])} -> {len(found['attach'])} junctions with roads; without: "
            + (", ".join(zone["name"] for zone in meshes[name]["zones"]
                         if not zone["vehicleInside"] and zone["kind"] == "capturepoint") or "no capture point"))
    if not changed:
        return base, {}
    base = dict(base, vehicle=common(meshes))
    base["id"] = shared.make_id(base)
    return base, meshes


def save(level: str, base: dict, meshes: dict, navzones: Path, mapfiles: Path, db: Path | None) -> None:
    nz.save(base, shared.base_file(navzones, level))
    for name, data in meshes.items():
        shared.save(data, navzones / f"{name}.json")
        if db:
            navpaths.write_db(db, name, MapData.load(mapfiles / f"{name}.map"), data, navzones)
