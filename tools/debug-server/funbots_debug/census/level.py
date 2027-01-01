"""One measurement of the ground of a level for all of its modes (census level).

Each census of a mode (MapCensus.lua) measures its own areas on grids of their own, up to a quarter of a metre apart: on the
same ground two of them disagreed about 3 to 5 % of the floors. For the mesh all modes share (shared.py) the ground is
measured once, on one lattice: every cell an area of any mode covers. The rows are split into strips, each server measures
one. The result is census/<Level>.json.gz with a single area of kind "level".

The censuses of the modes are still needed for what the modes have of their own: objectives, spawns, waypoints, zones, and
which of the ground is theirs (their areas). Where something stands in one mode only (the sandbags and containers around the MCOMs), its own census
has a wall the level doesn't have: that ground isn't its (obstacles). Ground only one mode has (a carrier) is taken from its
own census (patches).

    python -m funbots_debug.census level MP_018 --servers http://127.0.0.1:8766,http://127.0.0.1:8767
"""

from __future__ import annotations

import gzip
import json
import math
from collections import defaultdict, deque
from pathlib import Path

from ..protocol import as_list
from . import navzones
from .report import LAYER_GAP, WALK_HEADROOM, WALK_NORMAL_Y, area_graph

KIND = "level"
BORDER = 2.0               # The mesh ends this far inside of the combat area (ARENA_BORDER of MapCensus.lua).
UP, DOWN = 30.0, 10.0      # The vertical rays: from this far above the highest known floor to this far below the lowest.
PATCH_HEIGHT = 1.0         # A floor of a mode is known if the level has one this close in height in the cell or beside it.
OBSTACLE_HEIGHT = 0.5      # A floor of the level is the one of a mode if they are this close in height.
OBSTACLE_CELLS = 4         # Fewer cells than this together with a wall only the mode has: the lattices are a bit apart.
GAP_REACH = 0.75           # A gap one cell wide in a wall: whether a mode has it as well, this far to both sides of the wall...
GAP_BESIDE = 0.5           # ...and beside it.
PATCH_CELLS = 60           # Less ground than this (15 m2 of 0.5 m cells) only one mode has isn't worth a patch.


class Raster:
    """Which modes cover each cell of the lattice, a bit per mode."""

    def __init__(self, row0: int, column0: int, rows: int, columns: int, step: float) -> None:
        self.row0, self.column0, self.columns, self.step = row0, column0, columns, step
        self.rows = [bytearray(columns) for _ in range(rows)]

    def add(self, areas: list[dict], bit: int) -> None:
        own = [bytearray(self.columns) for _ in self.rows]
        for area in areas:
            if area.get("polygon"):
                self._polygon(own, area["polygon"])
            else:
                center = as_list(area.get("center"))
                for x, z, radius in area.get("discs") or [[center[0], center[2], area.get("radius") or 0]]:
                    self._disc(own, float(x), float(z), float(radius), 1)
        for row, line in zip(self.rows, own):
            if any(line):
                row[:] = bytes(a | (bit if b else 0) for a, b in zip(row, line))

    def _span(self, own: list[bytearray], row: int, low: float, high: float, value: int) -> None:
        """The cells of the row (of the lattice) between two x."""
        if not 0 <= row - self.row0 < len(own):
            return
        first = max(0, math.ceil(low / self.step - 1e-9) - self.column0)
        last = min(self.columns - 1, math.floor(high / self.step + 1e-9) - self.column0)
        if last >= first:
            own[row - self.row0][first:last + 1] = bytes([value]) * (last - first + 1)

    def _disc(self, own: list[bytearray], x: float, z: float, radius: float, value: int) -> None:
        for row in range(math.ceil((z - radius) / self.step), math.floor((z + radius) / self.step) + 1):
            half = math.sqrt(max(0.0, radius * radius - (row * self.step - z) ** 2))
            self._span(own, row, x - half, x + half, value)

    def _polygon(self, own: list[bytearray], polygon: list) -> None:
        inside = [bytearray(self.columns) for _ in own]
        sides = list(zip(polygon, polygon[1:] + polygon[:1]))
        for index in range(len(own)):
            z = (index + self.row0) * self.step
            crossings = sorted(a[0] + (b[0] - a[0]) * (z - a[1]) / (b[1] - a[1]) for a, b in sides if (a[1] > z) != (b[1] > z))
            for low, high in zip(crossings[::2], crossings[1::2]):
                self._span(inside, index + self.row0, low, high, 1)
        for a, b in sides:
            count = max(1, math.ceil(math.dist(a[:2], b[:2]) / (self.step / 2)))
            for number in range(count + 1):
                self._disc(inside, a[0] + (b[0] - a[0]) * number / count, a[1] + (b[1] - a[1]) * number / count, BORDER, 0)
        for row, line in zip(own, inside):
            row[:] = bytes(x | y for x, y in zip(row, line))

    def bits(self, row: int, column: int) -> int:
        """Of the cell of the lattice."""
        row, column = row - self.row0, column - self.column0
        return self.rows[row][column] if 0 <= row < len(self.rows) and 0 <= column < self.columns else 0

    def runs(self, index: int) -> list[int]:
        """The covered cells of a row of the raster: start, count, start, count."""
        result, line, column = [], self.rows[index], 0
        while column < self.columns:
            if not line[column]:
                column += 1
                continue
            start = column
            while column < self.columns and line[column]:
                column += 1
            result += [start, column - start]
        return result


def raster(modes: dict[str, list[dict]], step: float = 0.5) -> Raster:
    """modes: {name: areas of its census}, their bits in the order of the names."""
    if len(modes) > 8:
        raise ValueError(f"{len(modes)} modes, a byte per cell holds 8")
    low_x = low_z = math.inf
    high_x = high_z = -math.inf
    for areas in modes.values():
        for area in areas:
            low_x, low_z = min(low_x, float(area["x0"])), min(low_z, float(area["z0"]))
            high_x = max(high_x, float(area["x0"]) + int(area["columns"]) * step)
            high_z = max(high_z, float(area["z0"]) + int(area["rows"]) * step)
    row0, column0 = math.floor(low_z / step) - 1, math.floor(low_x / step) - 1
    result = Raster(row0, column0, math.ceil(high_z / step) + 2 - row0, math.ceil(high_x / step) + 2 - column0, step)
    for number, (_, areas) in enumerate(sorted(modes.items())):
        result.add(areas, 1 << number)
    return result


def heights(censuses: list[dict]) -> tuple[float, float]:
    """The lowest and the highest floor of the areas."""
    low, high = math.inf, -math.inf
    for census in censuses:
        for area in census.get("areas") or []:
            for cells in area.get("cells") or []:
                for cell in cells or []:
                    if cell:
                        high = max(high, cell[0])
                        low = min(low, cell[-4])
    return low, high


def strips(ground: Raster, low: float, high: float, count: int) -> list[dict]:
    """The areas for the census command: neighbouring rows with about as many cells each."""
    runs = [ground.runs(index) for index in range(len(ground.rows))]
    sizes = [sum(run[1::2]) for run in runs]
    total, result, start, done = sum(sizes), [], 0, 0
    for index, size in enumerate(sizes):
        done += size
        if done >= total * (len(result) + 1) / count or index == len(sizes) - 1:
            while start < index and not runs[start]:
                start += 1
            part = runs[start:index + 1]
            if any(part):
                first = min(run[0] for run in part if run)
                last = max(run[-2] + run[-1] for run in part if run)
                part = [[value - first if number % 2 == 0 else value for number, value in enumerate(run)] for run in part]
                x0, z0 = (ground.column0 + first) * ground.step, (ground.row0 + start) * ground.step
                width, depth = (last - first) * ground.step, len(part) * ground.step
                result.append({"name": KIND, "kind": KIND, "pos": [x0 + width / 2, (low + high) / 2, z0 + depth / 2],
                               "radius": round(math.hypot(width, depth) / 2, 2), "x0": x0, "z0": z0,
                               "columns": last - first, "rows": len(part), "top": high + UP, "bottom": low - DOWN,
                               "runs": part, "count": sum(sum(run[1::2]) for run in part)})
            start = index + 1
    return result


def join(parts: list[dict]) -> dict:
    """The strips as one area (their grids are on the lattice)."""
    areas = sorted((part["areas"][0] for part in parts), key=lambda area: area["z0"])
    step = float(areas[0]["step"])
    x0 = min(float(area["x0"]) for area in areas)
    columns = max(round((float(area["x0"]) - x0) / step) + int(area["columns"]) for area in areas)
    z0 = float(areas[0]["z0"])
    cells: list[list] = []
    for area in areas:
        row = round((float(area["z0"]) - z0) / step)
        cells += [[] for _ in range(row - len(cells))]
        before = [False] * round((float(area["x0"]) - x0) / step)
        for line in area["cells"]:
            if line is None:
                raise ValueError("a strip has rows that didn't arrive")
            cells.append(before + line if any(line) else [])
    return {**{key: areas[0][key] for key in ("name", "kind", "step", "layers")}, "x0": x0, "z0": z0, "columns": columns,
            "rows": len(cells), "center": [x0 + columns * step / 2, areas[0]["center"][1], z0 + len(cells) * step / 2],
            "radius": round(math.hypot(columns, len(cells)) * step / 2, 2), "cells": cells}


def outline_file(folder: Path, level: str) -> Path:
    return folder / f"{level}.outlines.json"


def load_outlines(folder: Path, level: str) -> dict[str, dict]:
    """The wide areas of the modes of a level that weren't measured for themselves (census outline): {<Level>_<Mode>: area}."""
    file = outline_file(folder, level)
    return json.loads(file.read_text(encoding="utf-8")) if file.is_file() else {}


def load_ground(folder: Path, level: str) -> dict | None:
    """The area of census/<Level>.json.gz, None without one."""
    file = folder / f"{level}.json.gz"
    if not file.is_file():
        return None
    with gzip.open(file, "rt", encoding="utf-8") as stream:
        return json.load(stream)["areas"][0]


def _floors(cell) -> list[tuple[int, float]]:
    """(layer, height) of the floors of a cell, the same ones as report.area_graph."""
    result, above = [], None
    for layer in range(len(cell) // 4):
        y, normal, _, headroom = cell[layer * 4:layer * 4 + 4]
        if normal >= WALK_NORMAL_Y and (above is None or above - y >= LAYER_GAP) and (headroom < 0 or headroom >= WALK_HEADROOM):
            result.append((layer, y))
        above = y
    return result


def patches(areas: list[dict], ground: dict) -> list[dict]:
    """The ground in the areas of a mode the census of the level doesn't have, with a cell around it: it was measured in
    another mode, and there the carrier or the containers of this one don't stand."""
    step = float(ground["step"])
    row0, column0 = round(float(ground["z0"]) / step), round(float(ground["x0"]) / step)

    def known(row: int, column: int, height: float) -> bool:
        for line in ground["cells"][max(0, row - row0 - 1):max(0, row - row0 + 2)]:
            for cell in line[max(0, column - column0 - 1):max(0, column - column0 + 2)]:
                if cell and any(abs(y - height) <= PATCH_HEIGHT for y in cell[::4]):
                    return True
        return False

    result = []
    for area in areas:
        d_row, d_column = round(float(area["z0"]) / step), round(float(area["x0"]) / step)
        missing: dict[tuple[int, int], list[float]] = {}
        for row, cells in enumerate(area["cells"]):
            for column, cell in enumerate(cells or []):
                for _, y in _floors(cell) if cell else ():
                    if not known(row + d_row, column + d_column, y):
                        missing.setdefault((row, column), []).append(y)
        keep: set[tuple[int, int]] = set()
        seen: set[tuple[int, int]] = set()
        for start in missing:
            if start in seen:
                continue
            seen.add(start)
            part, queue = [start], deque([start])
            while queue:
                row, column = queue.popleft()
                for other in ((row + 1, column), (row - 1, column), (row, column + 1), (row, column - 1)):
                    if other in missing and other not in seen \
                            and any(abs(a - b) <= PATCH_HEIGHT for a in missing[row, column] for b in missing[other]):
                        seen.add(other)
                        part.append(other)
                        queue.append(other)
            if len(part) >= PATCH_CELLS:
                keep.update(part)
        if keep:
            wide = {(row + i, column + j) for row, column in keep for i in (-1, 0, 1) for j in (-1, 0, 1)}
            cells = [[cell if (row, column) in wide else False for column, cell in enumerate(line or [])]
                     for row, line in enumerate(area["cells"])]
            result.append({**area, "cells": cells, "patch": len(keep)})
    return result


def _at_walls(area: dict, surfaces: dict, links: dict, first_row: int = 0, first_column: int = 0) -> set[tuple[int, int, int]]:
    """The surfaces with no way to a cell beside them that was measured (a wall, a step, no floor)."""
    rows, result = area["cells"], set()
    for key in surfaces:
        ways = {other[:2] for other in links.get(key, ())}
        for d_row, d_column in ((1, 0), (-1, 0), (0, 1), (0, -1)):
            row, column = key[0] + d_row - first_row, key[1] + d_column - first_column
            if (row + first_row, column + first_column) not in ways and 0 <= row < len(rows) and rows[row] and 0 <= column < len(rows[row]) \
                    and rows[row][column] not in (None, False):
                result.add(key)
                break
    return result


def gaps(surfaces: dict, links: dict, by_cell: dict, walls: set) -> list[tuple]:
    """The connections through a wall a single cell wide, both cells beside them are walled: a door, or a ray that
    missed the wall (a concrete barrier on XP5_004, the bots ran against it)."""
    def walled(a, b) -> bool:
        """Floors on both sides at this height and no way between."""
        first = [key for key in by_cell.get(a[:2], ()) if abs(surfaces[key][0] - a[2]) < PATCH_HEIGHT]
        second = [key for key in by_cell.get(b[:2], ()) if abs(surfaces[key][0] - b[2]) < PATCH_HEIGHT]
        return bool(first and second) and not any(other in links.get(key, ()) for key in first for other in second)

    result = []
    for a in walls:
        # The cells beside a gap are at the wall, the ones of the gap mostly not: from there to the gap.
        for d_row, d_column in ((0, 1), (0, -1), (1, 0), (-1, 0)):
            for start in by_cell.get((a[0] + d_row, a[1] + d_column), ()):
                if abs(surfaces[start][0] - surfaces[a][0]) >= PATCH_HEIGHT:
                    continue
                for end in links.get(start, ()):
                    if end < start or (end[0] == start[0]) == (d_row == 0):
                        continue    # Each once, and only the ones along the wall's own direction.
                    y, other_y = surfaces[start][0], surfaces[end][0]
                    if all(walled((start[0] + i * d_row, start[1] + i * d_column, y),
                                  (end[0] + i * d_row, end[1] + i * d_column, other_y)) for i in (-1, 1)):
                        result.append((start, end))
    return sorted(set(result))


def _open_gap(area: dict, own: dict, links: dict, floors: dict, start: list[float], end: list[float]) -> bool | None:
    """Whether the census of a mode has a way through there as well, None if it didn't measure the place."""
    step = float(area["step"])
    middle = [(a + b) / 2 for a, b in zip(start, end)]
    along = 0 if abs(end[0] - start[0]) > abs(end[2] - start[2]) else 2
    origin = {0: float(area["x0"]), 2: float(area["z0"])}
    beside = 2 - along
    first, last = (round((middle[along] - origin[along] + side * GAP_REACH) / step) for side in (-1, 1))
    seen = False
    for lane in range(math.ceil((middle[beside] - GAP_BESIDE - origin[beside]) / step - 1e-6),
                      math.floor((middle[beside] + GAP_BESIDE - origin[beside]) / step + 1e-6) + 1):
        def cell(number: int) -> tuple[int, int]:
            return (lane, number) if along == 0 else (number, lane)
        at = {key for key in floors.get(cell(first), ()) if abs(own[key][0] - middle[1]) < PATCH_HEIGHT}
        if not at or not any(abs(own[key][0] - middle[1]) < PATCH_HEIGHT for key in floors.get(cell(last), ())):
            continue
        seen = True
        for number in range(first + 1, last + 1):
            at = {other for key in at for other in links.get(key, ()) if other[:2] == cell(number)}
        if at:
            return True
    return False if seen else None


def obstacles(areas: list[dict], ground: dict, surfaces: dict, by_cell: dict, walls: set, doubted: dict | None = None
              ) -> set[tuple[int, int, int]]:
    """The surfaces of the level where something stands in the mode of these areas: its own census has a wall or no floor
    there, and the level has no wall in the cell or beside it. surfaces, by_cell, walls: of the level, on the lattice.
    doubted: {gap: whether a mode has it as well, None if none measured it}, updated."""
    step = float(ground["step"])
    found = set()
    for area in areas:
        d_row, d_column = round(float(area["z0"]) / step), round(float(area["x0"]) / step)
        own, links = area_graph(area)
        own_walls = _at_walls(area, own, links)
        floors = defaultdict(list)
        for key in own:
            floors[key[0], key[1]].append(key)
        for gap in doubted or ():
            if not doubted[gap]:
                found_open = _open_gap(area, own, links, floors, *([key[1] * step, surfaces[key][0], key[0] * step] for key in gap))
                doubted[gap] = doubted[gap] if found_open is None else found_open
        for row, cells in enumerate(area["cells"]):
            for column, cell in enumerate(cells or []):
                if cell is None or cell is False:
                    continue
                for key in by_cell.get((row + d_row, column + d_column), ()):
                    y = surfaces[key][0]
                    same = [other for other in floors.get((row, column), ()) if abs(own[other][0] - y) < OBSTACLE_HEIGHT]
                    if key in found or same and not any(other in own_walls for other in same):
                        continue
                    if not any(other in walls and abs(surfaces[other][0] - y) < PATCH_HEIGHT
                               for i in (-1, 0, 1) for j in (-1, 0, 1)
                               for other in by_cell.get((key[0] + i, key[1] + j), ())):
                        found.add(key)
    result, seen = set(), set()
    for start in found:
        if start in seen:
            continue
        seen.add(start)
        part = [start]
        for key in part:
            for i in (-1, 0, 1):
                for j in (-1, 0, 1):
                    for other in by_cell.get((key[0] + i, key[1] + j), ()):
                        if other in found and other not in seen and abs(surfaces[other][0] - surfaces[key][0]) < PATCH_HEIGHT:
                            seen.add(other)
                            part.append(other)
        if len(part) >= OBSTACLE_CELLS:
            result.update(part)
    return result


class Ground(navzones._Merged):
    """The measured level with the patches of the modes, as navzones builds a mesh on it. groups: the modes (bits) whose
    areas cover each surface, without the ones where something stands in that mode only."""

    def __init__(self, ground: dict, modes: dict[str, list[dict]]) -> None:
        self.step = float(ground["step"])
        self.x0 = self.z0 = 0.0
        self.areas = [ground]
        cover = raster(modes, self.step)
        d_row, d_column = round(float(ground["z0"]) / self.step), round(float(ground["x0"]) / self.step)
        # The rows and columns of the lattice from the start: no second set of keys.
        self.surfaces, self.links = area_graph(ground, d_row, d_column)
        self.by_cell = defaultdict(list)
        self.groups = {}
        for key in self.surfaces:
            self.by_cell[key[0], key[1]].append(key)
            self.groups[key] = cover.bits(key[0], key[1])
        walls = _at_walls(ground, self.surfaces, self.links, d_row, d_column)
        doubted = dict.fromkeys(gaps(self.surfaces, self.links, self.by_cell, walls))
        taken = {name: obstacles(areas, ground, self.surfaces, self.by_cell, walls, doubted)
                 for name, areas in sorted(modes.items())}
        # Only the level has these gaps, every mode that measured the place has a wall there: no connection leads through
        # (shared.py). The links stay, the points and what the check found on their connections as well.
        self.closed = [gap for gap, is_open in doubted.items() if is_open is False]
        self.gaps = len(doubted)
        self.obstacles = {name: len(keys) for name, keys in taken.items() if keys}
        self.patched = {}
        for number, (name, areas) in enumerate(sorted(modes.items())):
            for patch in patches(areas, ground):
                self.patched[name] = self.patched.get(name, 0) + patch["patch"]
                self._add(patch, 1 << number)
            for key in taken[name]:
                self.groups[key] &= ~(1 << number)

    def _add(self, patch: dict, bit: int) -> None:
        """Only its new floors, and the links from and between them: around it the ground is known."""
        surfaces, links = area_graph(patch, round(float(patch["z0"]) / self.step), round(float(patch["x0"]) / self.step))
        own, new = {}, set()
        for key, surface in surfaces.items():
            cell = self.by_cell[key[0], key[1]]
            known = next((other for other in cell if abs(self.surfaces[other][0] - surface[0]) <= navzones.MERGE_HEIGHT), None)
            if known is None:
                known = (key[0], key[1], max((other[2] for other in cell), default=-1) + 1)
                self.surfaces[known] = surface
                cell.append(known)
                new.add(known)
            self.groups[known] = self.groups.get(known, 0) | bit
            own[key] = known
        for key, others in links.items():
            for other in others:
                a, b = own[key], own[other]
                if a != b and (a in new or b in new) and b not in self.links[a]:
                    self.links[a].append(b)
