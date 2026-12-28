"""The vehicle-mesh of a layout from a scan of its whole area (`census vehicles`), the mesh of the soldiers stays as it is.

Land vehicles leave the roads where their mesh leads to the objective (Bot:_StartFreeDrive). The census of a mode without
an open mesh has only the ground around its objectives and spawns: islands. A scan of the whole area for the vehicles alone:

    python -m funbots_debug.census run MP_007_ConquestLarge0 --arena ...    # then the file into census/vehicles/
    python -m funbots_debug.census vehicles MP_007_ConquestLarge0 --write --db ../../mod.db

`census shared` does it as well for every mode with such a scan.
"""
from __future__ import annotations

import json
import math
from pathlib import Path

from ..paths.mapfile import MapData
from . import check, navpaths, navzones as nz, shared
from .store import load

FOLDER = "vehicles"


def scan_file(census: Path, name: str) -> Path:
    return census / FOLDER / f"{name}.json.gz"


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
    modes."""
    base = json.loads(shared.base_file(navzones, level).read_text(encoding="utf-8"))
    meshes = {file.stem: shared.load(file) for file in sorted(navzones.glob(f"{level}_*.json"))
              if shared.is_section(file) and json.loads(file.read_text(encoding="utf-8"))["base"] == level}
    for name in names:
        data = MapData.load(mapfiles / f"{name}.map")
        found = network(load(scan_file(census, name)), navpaths.attach_nodes(data), check.obstacles(level))
        before = meshes[name].get("vehicle") or {"points": [], "attach": []}
        meshes[name] = put(meshes[name], load(census / f"{name}.json.gz"), found)
        log(f"{name}: vehicle-mesh {len(before['points'])} -> {len(found['points'])} points, {found['stats']['parts']} parts, "
            f"{len(before['attach'])} -> {len(found['attach'])} junctions with roads; without: "
            + (", ".join(zone["name"] for zone in meshes[name]["zones"]
                         if not zone["vehicleInside"] and zone["kind"] == "capturepoint") or "no capture point"))
    base = dict(base, vehicle=common(meshes))
    base["id"] = shared.make_id(base)
    return base, meshes


def save(level: str, base: dict, meshes: dict, navzones: Path, mapfiles: Path, db: Path | None) -> None:
    nz.save(base, shared.base_file(navzones, level))
    for name, data in meshes.items():
        shared.save(data, navzones / f"{name}.json")
        if db:
            navpaths.write_db(db, name, MapData.load(mapfiles / f"{name}.map"), data, navzones)
