"""Runs the census of levels through a running debug-server, and checks saved ones.

    python -m funbots_debug.census run --current                      # the level that runs now
    python -m funbots_debug.census run --map "MP_001 ConquestLarge0"  # switches the level over RCON first
    python -m funbots_debug.census run --maplist ../../MapList.txt    # every level of the list, one after the other
    python -m funbots_debug.census run --all --modes ConquestSmall0,ConquestLarge0,RushLarge0 --apply
                                                                     # every waypoint-file of these modes
    python -m funbots_debug.census report census/XP3_Desert_ConquestLarge0.json.gz [--issues 40]
    python -m funbots_debug.census navzones census/*.json.gz        # walking networks of the zones (navzones.py)
    python -m funbots_debug.census navpaths MP_012_RushLarge0 [--write] [--db ../../mod.db]
                                                                     # trim the paths at the mesh (navpaths.py)
    python -m funbots_debug.census check MP_Subway_RushLarge0        # rays of the game over the mesh (check.py)

The debug-server saves every census into its census-folder (--census, default tools/debug-server/census). Switching
levels needs the RCON-connection of the debug-server. Afterwards the map-list of the game-server is loaded again
from its MapList.txt (mapList.load).

Per level: the bots measure the capture zones first (zone probe, ZoneProbe.lua: they are put around each capture
point), then the census runs with a larger raycast-budget (20 ms per update). Kicking the bots first (--kick-bots) is
only 5 % faster, and crashed the game-server on rush maps (the vehicles they leave behind?).
"""

from __future__ import annotations

import argparse
import gc
import gzip
import itertools
import json
import math
import multiprocessing
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from ..backups import backup
from ..paths.mapfile import MapData
from . import autoroads, boats, check, climbs, connect, fit, learn, level as level_census, lint, navpaths, navzones, record, roads, shared, vehicles
from .report import build_report
from .store import load

MAPFILES = Path(__file__).resolve().parents[4] / "mapfiles"
NAVZONES = MAPFILES.parent / "navzones"
CENSUS = Path(__file__).resolve().parents[2] / "census"
# Seconds to wait for a level to load, and for the waypoints after that.
LEVEL_TIMEOUT = 300.0
WAYPOINT_TIMEOUT = 120.0
# Seconds to wait for the objectives of a new level (the GameDirector sets them up), and for bots to probe with.
OBJECTIVES_TIMEOUT = 60.0
DEATHMATCH = ("TeamDeathMatch", "SquadDeathMatch", "GunMaster")  # Modes without objectives.
BOTS_TIMEOUT = 120.0
PROBE_BOTS = 4
# Seconds the zone probe may take.
PROBE_TIMEOUT = 300.0
# Seconds to wait for the zone networks the debug-server builds after a census.
NAVZONES_TIMEOUT = 180.0
# Seconds without the mod during a census: the game-server is gone.
DISCONNECT_TIMEOUT = 60.0


class Server:
    def __init__(self, url: str):
        self.url = url.rstrip("/")

    def request(self, path: str, data: dict | None = None, timeout: float = 30.0):
        body = None if data is None else json.dumps(data).encode()
        request = urllib.request.Request(self.url + path, data=body, method="GET" if data is None else "POST",
                                         headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                return json.loads(response.read())
        except urllib.error.HTTPError as error:
            return json.loads(error.read() or b"{}") | {"httpStatus": error.code}

    def meta(self) -> tuple[dict, dict]:
        state = self.request("/api/state")
        return state.get("meta") or {}, state.get("status") or {}

    def rcon(self, *words: str) -> list[str]:
        # Once more after an error: the connection of the debug-server may still be the one to a crashed game-server.
        for attempt in range(2):
            answer = self.request("/api/rcon", {"words": list(words)})
            if "error" not in answer:
                return answer.get("words") or []
            if attempt == 0:
                time.sleep(2)
        raise RuntimeError(f"rcon {' '.join(words)}: {answer['error']}")


# Quiet bots for the census and the check: the level is measured as it is at the start of a round. Bots that fight
# destroy walls (tanks, rockets), an MCOM that goes off destroys what is around it. So the bots don't fight and don't
# take vehicles while the level loads and the zone probe runs, then they are killed (funbots.killAll: no respawn until
# the next level).
QUIET_SETTINGS = (("BotsAttackBots", "false"), ("UseVehicles", "false"))
# Seconds to wait for the first bots of a level (the spawn-mode of the config only applies once they spawned).
QUIET_SPAWN_TIMEOUT = 60.0


def _config_value(server: Server, name: str) -> str | None:
    """A setting of the mod (funbots.config.<name> answers "value of var <name> is <value>")."""
    words = server.rcon(f"funbots.config.{name}")
    text = words[-1] if words else ""
    return text.rsplit(" is ", 1)[-1] if " is " in text else None


def quiet_bots(server: Server) -> dict[str, str]:
    """Bots that neither fight nor take vehicles (until restore_bots or a reload of the mod). Returns the settings
    before."""
    old = {}
    for name, value in QUIET_SETTINGS:
        before = _config_value(server, name)
        if before is not None:
            old[name] = before
        server.rcon(f"funbots.config.{name}", value)
    return old


def restore_bots(server: Server, old: dict[str, str]) -> None:
    for name, value in old.items():
        server.rcon(f"funbots.config.{name}", value)


def _bots_alive(server: Server) -> int:
    return sum(1 for bot in server.request("/api/state").get("bots") or [] if bot.get("alive"))


def kill_bots(server: Server, mode: str) -> None:
    """Kills all bots, they don't respawn until the next level. Waits for the first ones of the level: their spawn
    sets the spawn-mode of the config again, bots killed before would spawn. Deathmatch: without a player no bot spawns
    (BotSpawner), nobody to wait for."""
    if mode.startswith(DEATHMATCH) and not _bots_alive(server):
        return
    end = time.monotonic() + QUIET_SPAWN_TIMEOUT
    while not _bots_alive(server) and time.monotonic() < end:
        time.sleep(2)
    time.sleep(2)
    for _ in range(5):
        server.rcon("funbots.killAll")
        time.sleep(3)
        if not _bots_alive(server):
            return
    print("  some bots are still alive", file=sys.stderr)


# Modes of other mods whose waypoint-file has another name than the mode in the map-list: the mod names the mode
# itself (ServerUtils:SetCustomGameModeName, NodeEditor:OnLevelLoaded). MP_001_BFLAG.map is played as "MP_001 BFLAG0"
# (the BFLAG mod, an alias of ConquestSmall0).
MODE_ALIASES = {"BFLAG": "BFLAG0"}


def _game_mode(level: str, mode: str) -> str:
    """The mode in the map-list for a waypoint-file. The close quarters (XP2) only have TeamDeathMatchC0, played on the
    waypoints of TeamDeathMatch0 (NodeEditor:OnLevelLoaded)."""
    if mode == "TeamDeathMatch0" and level.upper().startswith("XP2_"):
        return "TeamDeathMatchC0"
    return MODE_ALIASES.get(mode, mode)


def _level_matches(meta: dict, level: str, mode: str) -> bool:
    # During a change of the mode on the same level, the game reports the new mode while the old one still runs. The
    # waypoints of the new one are only loaded with it.
    paths = meta.get("paths")
    return str(meta.get("level") or "").rsplit("/", 1)[-1].lower() == level.lower() and \
        str(meta.get("mode") or "").lower() == _game_mode(level, mode).lower() and \
        (paths is None or str(paths).lower() == f"{level}_{mode}".lower())


def switch_level(server: Server, level: str, mode: str, fresh: bool = False) -> None:
    """Loads the level. fresh: also if it runs already (a new round: nothing destroyed yet)."""
    meta, _ = server.meta()
    round_start = meta.get("roundStart")
    if _level_matches(meta, level, mode) and not fresh:
        return
    print(f"  {'loading' if _level_matches(meta, level, mode) else 'switching to'} {level} {mode}")
    server.rcon("mapList.clear")
    server.rcon("mapList.add", level, _game_mode(level, mode), "1")
    server.rcon("mapList.setNextMapIndex", "0")
    server.rcon("mapList.runNextRound")
    end = time.monotonic() + LEVEL_TIMEOUT
    while time.monotonic() < end:
        time.sleep(3)
        try:
            meta, status = server.meta()
        except OSError:
            continue
        # The round started after the command (roundStart is set at every level-load).
        if status.get("modConnected") and _level_matches(meta, level, mode) \
                and meta.get("roundStart") is not None and meta.get("roundStart") != round_start:
            return
    raise RuntimeError(f"{level} {mode} didn't load within {LEVEL_TIMEOUT:.0f} s")


def wait_objectives(server: Server, mode: str) -> int:
    """Waits until the debug-server knows the objectives of the level. Returns the number of capture points."""
    if mode.startswith(DEATHMATCH):
        return 0
    end = time.monotonic() + OBJECTIVES_TIMEOUT
    while True:
        objectives = server.request("/api/state").get("objectives") or {}
        flags = [flag for flag in objectives.get("flags") or [] if not flag.get("hq")]
        if flags or objectives.get("mcoms") or time.monotonic() > end:
            return len(flags)
        time.sleep(2)


def wait_command(server: Server, command: dict, timeout: float) -> dict:
    """Waits for the answer of the mod to a command of the debug-server."""
    command_id = command.get("id")
    if command_id is None:
        raise RuntimeError(f"command not sent: {command}")
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        entry = next((item for item in server.request("/api/commands") if item.get("id") == command_id), None)
        if entry and entry.get("status") not in ("queued", "sent"):
            return entry
        time.sleep(1)
    raise RuntimeError(f"no answer to {command.get('type')} within {timeout:.0f} s")


def probe_zones(server: Server) -> str:
    """Measures the capture zones with the bots (ZoneProbe.lua), once enough of them are alive and on foot (the mod can
    only put soldiers somewhere, not vehicles)."""
    end = time.monotonic() + BOTS_TIMEOUT
    while sum(1 for bot in server.request("/api/state").get("bots") or []
              if bot.get("alive") and not bot.get("vehicle")) < PROBE_BOTS:
        if time.monotonic() > end:
            return "no bots on foot"
        time.sleep(2)
    entry = wait_command(server, server.request("/api/command", {"type": "zone_probe", "args": {}}), PROBE_TIMEOUT)
    if entry.get("status") != "ok":
        return f"error: {entry.get('error')}"
    zones = server.request("/api/census").get("zones") or []
    active = [zone for zone in zones if zone.get("probed") and zone.get("active")]
    inactive = [zone["name"] for zone in zones if zone.get("probed") and not zone.get("active")]
    return f"{len(active)} zones" + (f", not active: {', '.join(inactive)}" if inactive else "")


def run_census(server: Server, args: dict, timeout: float, quiet: bool = False) -> dict:
    """Starts the census and waits until the debug-server saved it. Retries while the waypoints are still loading."""
    end = time.monotonic() + WAYPOINT_TIMEOUT
    saves = int(server.request("/api/census").get("saves") or 0)
    while True:
        command = server.request("/api/census", args)
        command_id = command.get("id")
        if command_id is None:
            raise RuntimeError(f"census not started: {command}")
        # Wait for the answer of the mod.
        deadline = time.monotonic() + timeout
        connected_at = time.monotonic()
        while time.monotonic() < deadline:
            time.sleep(2)
            if server.meta()[1].get("modConnected"):
                connected_at = time.monotonic()
            elif time.monotonic() - connected_at > DISCONNECT_TIMEOUT:
                raise RuntimeError("the mod is gone (game-server crashed?)")
            entry = next((item for item in server.request("/api/commands") if item.get("id") == command_id), None)
            status = server.request("/api/census")
            current = status.get("current") or {}
            if not quiet:
                print(f"\r  {current.get('nodes', 0)} waypoints, {current.get('areas', 0)} areas, rows "
                      f"{current.get('areaRows', '-')}   ", end="", flush=True)
            if entry and entry.get("status") in ("ok", "error"):
                break
        else:
            raise RuntimeError(f"census not done within {timeout:.0f} s")
        if not quiet:
            print()
        if entry.get("status") == "ok":
            break
        if "still loading" in str(entry.get("error")) and time.monotonic() < end:
            time.sleep(5)
            continue
        raise RuntimeError(f"census failed: {entry.get('error')}")

    # The debug-server saves and checks it in the background.
    for _ in range(60):
        status = server.request("/api/census")
        if int(status.get("saves") or 0) > saves:
            return status
        time.sleep(1)
    raise RuntimeError("the debug-server didn't save the census")


def restart_server(server: Server, options) -> bool:
    """Starts the game-server with --restart-command if the mod isn't connected (any more). True once it is."""
    try:
        if server.meta()[1].get("modConnected"):
            return True
    except OSError:
        pass
    print(f"  starting the game-server: {options.restart_command}")
    subprocess.Popen(options.restart_command, shell=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                     start_new_session=True)
    end = time.monotonic() + LEVEL_TIMEOUT
    while time.monotonic() < end:
        time.sleep(5)
        try:
            if server.meta()[1].get("modConnected"):
                time.sleep(20)  # The waypoints load after the level.
                return True
        except OSError:
            continue
    print("  the game-server didn't come back", file=sys.stderr)
    return False


def apply_navzones(server: Server, name: str) -> str:
    """Waits for the zone networks of the census (built by the debug-server) and sends them to the mod, which saves
    them into mod.db; the debug-server also writes navzones/<map>.json."""
    end = time.monotonic() + NAVZONES_TIMEOUT
    while time.monotonic() < end:
        # Only the networks of this census, not older ones of navzones/ the debug-server shows for the level.
        answer = server.request("/api/navzones/apply", {"save": True, "census": name}, timeout=120.0)
        result = answer.get("result") or {}
        if answer.get("status") == "ok":
            return f"{result.get('zones')} zones, {result.get('junctions')} junctions, {answer.get('file') or 'no file'}"
        if answer.get("status") == "error":
            return f"error: {answer.get('error')}"
        if answer.get("status") in ("queued", "sent"):
            return "no answer from the mod"
        time.sleep(3)
    return "not applied (no networks)"


def _maplist(file: Path) -> list[tuple[str, str]]:
    maps = []
    for line in file.read_text(encoding="utf-8").splitlines():
        words = line.split()
        if len(words) >= 2 and not line.lstrip().startswith("#"):
            maps.append((words[0], words[1]))
    return maps


def _same_areas(args: dict, level: str, mode: str) -> dict | None:
    """census run --parts areas on a level with a census: the areas of that census again (the floors measured anew in
    the same grids, the measured capture zones and the spawns as they were). A radius the zone probe measured a bit
    smaller left the end of a path outside (XP3_Shield path 86: 59 m from flag a, its area 61 m, then 58.5 m)."""
    file = CENSUS / f"{level}_{mode}.json.gz"
    if not file.is_file():
        return None
    areas = []
    for area in load(file).get("areas") or []:
        entry = {"name": area.get("name"), "kind": area.get("kind"), "pos": area.get("center"),
                 "radius": area.get("radius")}
        for key in ("spawns", "discs", "polygon"):
            if area.get(key):
                entry[key] = area[key]
        areas.append(entry)
    return dict(args, areas=areas, exactAreas=True) if areas else None


def command_run(options) -> int:
    server = Server(options.server)
    maps: list[tuple[str, str]] = []
    if options.maplist:
        maps += _maplist(options.maplist)
    if options.all:
        modes = [mode for mode in (options.modes or "").split(",") if mode]
        for file in sorted(options.mapfiles.glob("*.map")):
            level, _, mode = file.stem.rpartition("_")
            if level and (not modes or mode in modes):
                maps.append((level, mode))
    for entry in options.map or []:
        level, mode = entry.split()
        maps.append((level, mode))
    if options.current or not maps:
        meta, status = server.meta()
        if not status.get("modConnected"):
            print("the mod isn't connected to the debug-server", file=sys.stderr)
            return 1
        maps.insert(0, (str(meta.get("level") or "").rsplit("/", 1)[-1], str(meta.get("mode") or "")))

    args: dict = {"budgetMs": options.budget_ms}
    if options.parts:
        args["parts"] = options.parts.split(",")
    if options.arena:
        args["arena"] = True
    if options.arena_radius:
        args["arenaRadius"] = options.arena_radius
    if options.arena_fill:
        args["arenaFill"] = options.arena_fill
    if options.area_step:
        args["areaStep"] = options.area_step
    if options.area_layers:
        args["areaLayers"] = options.area_layers
    if options.detail_mesh:
        args["detailMesh"] = True

    switched = False
    failed = []
    retry: list[tuple[str, str]] = []
    queue = list(maps)
    index = 0
    quiet = options.quiet and options.warmup <= 0
    settings = quiet_bots(server) if quiet else {}
    while queue:
        level, mode = queue.pop(0)
        index += 1
        print(f"[{index}/{len(maps) + len(retry)}] {level} {mode}")
        try:
            meta, _ = server.meta()
            if quiet or not _level_matches(meta, level, mode):
                # Quiet: always a new round, the level as it is at the start (nothing destroyed yet).
                if quiet and (level, mode) in retry:
                    quiet_bots(server)  # The game-server was started again: the settings are the ones of the config.
                switch_level(server, level, mode, fresh=quiet)
                switched = True
            flags = wait_objectives(server, mode)
            same = _same_areas(args, level, mode) if args.get("parts") == ["areas"] else None
            if same is not None:
                print(f"  the {len(same['areas'])} areas of the census there is")
            if options.warmup > 0:
                # The bots play for a while, so the sizes of the capture zones get measured (zones.py).
                print(f"  bots play for {options.warmup:.0f} s first")
                time.sleep(options.warmup)
            if flags and options.probe and same is None:
                print(f"  zone probe: {probe_zones(server)}")
            if flags or options.warmup > 0:
                zones = server.request("/api/census").get("zones") or []
                print(f"  capture zones measured: {sum(1 for zone in zones if zone.get('samples'))}/{len(zones)}")
            if options.kick_bots:
                server.rcon("funbots.kickAll")
            elif quiet:
                kill_bots(server, mode)
            status = run_census(server, same or args, options.timeout)
            last = status["last"]
            print(f"  saved {last['file']}")
            report = status.get("report") or {}
            for kind, count in (report.get("issues") or {}).items():
                print(f"    {kind}: {count}")
            if options.apply:
                print(f"  networks: {apply_navzones(server, f'{level}_{mode}')}")
        except RuntimeError as error:
            print(f"\n  {error}", file=sys.stderr)
            # A crashed game-server: start it again and try this level once more.
            if options.restart_command and (level, mode) not in retry and restart_server(server, options):
                retry.append((level, mode))
                queue.insert(0, (level, mode))
                switched = True
                continue
            failed.append(f"{level} {mode}")

    if switched:
        server.rcon("mapList.load")
        print("map-list loaded again from the MapList.txt of the game-server")
    if quiet:
        restore_bots(server, settings)
        print("the bots fight and take vehicles again, they spawn again with the next level")
    if failed:
        print(f"failed: {', '.join(failed)}", file=sys.stderr)
    return 1 if failed else 0


def compare_mapfile(census: dict, mapfiles: Path) -> str:
    """Whether the waypoints of the census (mod.db of the game-server) are the ones of the waypoint-file in git."""
    file = mapfiles / f"{census.get('paths')}.map"
    if not file.is_file():
        return f"{file.name} not found"
    data = MapData.load(file)
    nodes = census.get("nodes") or {}
    differing = []
    for path, entry in nodes.items():
        mapped = data.paths.get(int(path))
        if mapped is None or len(mapped.nodes) != len(entry["points"]) or any(
                math.dist(node.pos, pos) > 0.05 for node, pos in zip(mapped.nodes, entry["points"])):
            differing.append(int(path))
    missing = [path for path in data.paths if str(path) not in nodes]
    if not differing and not missing:
        return f"same as {file.name}"
    return (f"differs from {file.name}: {len(differing)} paths changed, {len(missing)} missing in the game "
            f"(e.g. {sorted(differing + missing)[:8]})")


def command_report(options) -> int:
    for file in options.files:
        census = load(file)
        report = build_report(census)
        print(report.text())
        print(f"  waypoint-file: {compare_mapfile(census, options.mapfiles)}")
        if options.issues:
            print("  first issues:")
            for issue in report.limited()[:options.issues]:
                print(f"    [{issue.severity}] {issue.kind}: {issue.message}")
    return 0


def command_navzones(options) -> int:
    for file in options.files:
        data = navzones.build(load(file), checks=check.load_checks(file))
        target = file.with_name(file.name.replace(".json.gz", ".navzones.json"))
        navzones.save(data, target)
        print(navzones.summary(data))
        print(f"  saved {target}")
    return 0


def command_check(options) -> int:
    """Rays of the game over the mesh of each level (check.py): switches to the level, casts them, saves
    census/<map>.checks.json. The mesh is left as it is: cut the level again (navpaths) to leave the findings out."""
    server = Server(options.server)
    failed = []
    settings = quiet_bots(server) if options.quiet else {}
    for name in options.maps:
        name = Path(name).name.split(".")[0]
        level, _, mode = name.rpartition("_")
        zones_file = options.navzones / f"{name}.json"
        census_file = options.census / f"{name}.json.gz"
        if not zones_file.is_file():
            print(f"{name}: {zones_file} is missing", file=sys.stderr)
            failed.append(name)
            continue
        print(name, flush=True)
        try:
            switch_level(server, level, mode, fresh=options.quiet)
            if options.quiet:
                kill_bots(server, mode)
            networks = shared.load(zones_file)
            rays, meaning = check.rays(networks, junctions_only=options.junctions)

            def cast() -> dict:
                hits: list[float] = []
                for start in range(0, len(rays), check.CHUNK):
                    answer = server.request("/api/command?wait=120", {"type": "rays", "args": {
                        "rays": rays[start:start + check.CHUNK], "flags": check.RAY_FLAGS}}, timeout=130.0)
                    result = answer.get("result") or {}
                    if "hits" not in result:
                        raise RuntimeError(f"rays: {answer.get('error') or result.get('error') or answer}")
                    hits += result["hits"]
                vehicles = check.vehicles_of(server.request("/api/state")) + check.vehicle_spawns_of(load(census_file))
                return check.evaluate(networks, hits, meaning, rays, vehicles)

            found = cast()
            findings = check.FINDINGS
            if options.twice and any(found.get(key) for key in findings):
                time.sleep(check.RECHECK_WAIT)
                again = cast()
                held = check.both(found, again)
                dropped = sum(len(found.get(key) or []) - len(held.get(key) or []) for key in findings)
                print(f"  second pass: {dropped} finding(s) of the first one gone")
                found = held
            print(check.summary(networks, found) + (" (junctions only)" if options.junctions else ""))
            merged = check.apply_overrides(name, check.merge(check.load_checks(census_file), found))
            target = check.checks_file(census_file)
            backup(name, "check", [target])
            target.write_text(json.dumps(merged, separators=(",", ":")), encoding="utf-8")
            print(f"  saved {target}")
        except (RuntimeError, OSError) as error:
            print(f"  {name} failed: {error}", file=sys.stderr)
            failed.append(name)
    # switch_level leaves only the level in the map-list.
    server.rcon("mapList.load")
    if options.quiet:
        restore_bots(server, settings)
        print("the bots fight and take vehicles again, they spawn again with the next level")
    return 1 if failed else 0


def command_ground(options) -> int:
    """census ground: widths and rooms into navzones/<map>.json, nothing else changes."""
    for name in options.maps:
        file = options.navzones / f"{name}.json"
        census_file = options.census / f"{name}.json.gz"
        if not file.is_file() or not census_file.is_file():
            print(f"{name}: no mesh or no census", file=sys.stderr)
            continue
        data = navzones.add_ground(shared.load(file), load(census_file))
        digits = [int(digit, 36) * navzones.WIDTH_STEP for digit in data.get("widths") or ""]
        both = sorted(a + b for a, b in zip(digits[::2], digits[1::2]))
        beside = sorted(int(entry[1][i]) + int(entry[1][i + 1]) for entry in (data.get("rooms") or {}).values()
                        for i in range(0, len(entry[1]), 2))
        print(f"{name}: free ground beside the connections {both[len(both) // 2] if both else '-'} m, beside the waypoints "
              f"{beside[len(beside) // 2] if beside else '-'} m (median, both sides)")
        if options.write:
            shared.save(data, file)
    return 0


_learned: learn.Level | None = None      # Of the level command_learn_level works on: its processes take it over.


def _round_failures(recording: Path) -> tuple[Path, tuple[str | None, bool], learn.Tries]:
    tries, same = learn.Tries(), False
    name = next(filter(None, map(learn.layout, learn.read(recording))), None)
    if name in _learned.networks:
        messages = list(learn.read(recording, b"zone_stuck"))
        same = _learned.is_same_mesh(name, messages)
        _learned.failures(messages, tries, str(recording), name)
    return recording, (name, same), tries


def _round_passes(job: tuple[Path, list, list]) -> tuple[Path, learn.Tries]:
    recording, pairs, barriers = job
    tries = learn.Tries()
    tries.barriers = barriers
    for barrier in barriers:
        barrier.passes = 0
    # Only what the two need: a whole recording takes some 500 MB.
    messages = [{"frames": [{"bots": [{key: bot.get(key) for key in ("id", "alive", "vehicle", "pos")} for bot in frame.get("bots") or []]}
                            for frame in message["frames"]]} for message in learn.read(recording) if message.get("frames")]
    learn.passes(messages, _learned.points, pairs, tries, _learned.pairs)
    learn.cross_barriers(messages, tries)
    return recording, tries


def command_learn_level(options) -> int:
    """census learn --level: from the rounds of all modes of a level, on whatever mesh they were played."""
    global _learned
    files = [file for file in sorted(options.navzones.glob(f"{options.level}_*.json")) if file.stem.rpartition("_")[0] == options.level]
    if not files:
        print(f"{options.level}: no mesh", file=sys.stderr)
        return 1
    builds = [{file.stem: shared.load(folder / file.name) for file in files if (folder / file.name).is_file()}
              for folder in options.build]
    _learned = learn.Level({file.stem: shared.load(file) for file in files}, builds)
    rounds: dict[tuple[str, bool], learn.Tries] = {}
    names = {}
    # fork: the processes have the meshes without copying them.
    with ProcessPoolExecutor(options.jobs, mp_context=multiprocessing.get_context("fork")) as pool:
        for recording, name, tries in pool.map(_round_failures, sorted(set(options.recordings))):
            if name[0] not in _learned.networks:
                continue
            names[recording] = name
            known = rounds.setdefault(name, learn.Tries())
            known.fails.update(tries.fails)
            known.spots += tries.spots
            for pair, recordings in tries.rounds.items():
                known.rounds[pair] |= recordings
    together = learn.Tries()
    for tries in rounds.values():
        together.spots += tries.spots
    learn.find_barriers(together)
    # Only the ones that can count (judge): most of the time goes into the ways of all bots.
    pairs = sorted(pair for pair in {pair for tries in rounds.values() for pair in tries.rounds}
                   if sum(tries.fails[pair] + tries.fails[pair[1], pair[0]] for tries in rounds.values()) >= learn.MIN_FAILS
                   and sum(len(tries.rounds.get(pair, ())) for tries in rounds.values()) >= learn.MIN_ROUNDS)
    with ProcessPoolExecutor(options.jobs, mp_context=multiprocessing.get_context("fork")) as pool:
        known, batch = list(names), 4 * options.jobs
        for start in range(0, len(known), batch):
            # Barriers somebody got across are none: from thousands to a few after the first recordings.
            barriers = [barrier for barrier in together.barriers if barrier.passes == 0]
            for recording, tries in pool.map(_round_passes, [(recording, pairs, barriers) for recording in known[start:start + batch]]):
                rounds[names[recording]].passes.update(tries.passes)
                for barrier, counted in zip(barriers, tries.barriers):
                    barrier.passes += counted.passes
    for tries in rounds.values():
        tries.barriers = together.barriers
    print(f"{options.level}: {len(names)} rounds of {len({mode for mode, _ in rounds})} modes "
          f"({sum(same for _, same in names.values())} on this mesh), {sum(sum(tries.fails.values()) for tries in rounds.values())} "
          f"times stuck on {len(pairs)} of {len(_learned.pairs)} connections, "
          f"{sum(barrier.passes == 0 for barrier in together.barriers)} pieces of barriers")
    for file in files:
        name = file.stem
        found = learn.judge(_learned.networks[name], _learned.of(name, rounds))
        print(f"  {name}: {len(found['blockedEdges'])} left out, {len(found['blockedTraces'])} along waypoints, "
              f"{len(found['oneWay'])} one way only, {len(found['only'])} without another way stay")
        for key in found if options.verbose else ():
            for entry, (there, over, back, over_back) in found[key]:
                print(f"    {key}: {entry[:3]} - {entry[3:]}: failed {there} and {back} times, got past {over} and {over_back}")
        if options.write:
            count = learn.write(name, found, f"census learn --level, {time.strftime('%Y-%m-%d')}: {len(names)} rounds.")
            print(f"    {count} new in {check.OVERRIDES.name}, for the next build of the mesh")
    return 0


def command_learn(options) -> int:
    """census learn: the connections bots failed on in recorded rounds into check_overrides.json."""
    if options.level:
        return command_learn_level(options)
    by_layout: dict[str, list[Path]] = {}
    for recording in options.recordings:
        name = options.map or next(filter(None, map(learn.layout, learn.read(recording))), None)
        if name is None:
            print(f"{recording}: no layout in it", file=sys.stderr)
            continue
        by_layout.setdefault(name, []).append(recording)
    for name, recordings in sorted(by_layout.items()):
        if options.free:
            found_blocked = check.load_checks(options.census / f"{name}.json.gz") or {}
            walked = learn.Walked(found_blocked.get("blockedEdges") or [])
            for recording in recordings:
                walked.add(learn.read(recording), recording)
            found = walked.found()
            print(f"{name}: {len(recordings)} rounds, {len(found['free'])} of {len(walked.entries)} connections the check "
                  f"found blocked are walked, {len(found['oneWay'])} of them one way only")
            for entry, (there, back) in found["free"] if options.verbose else []:
                print(f"  free: {entry[:3]} - {entry[3:]}: walked {there} and {back} times")
            if options.write:
                count = learn.write(name, found, f"census learn --free, {time.strftime('%Y-%m-%d')}: {len(recordings)} rounds.")
                print(f"  {count} new in {check.OVERRIDES.name}, for the next build of the mesh")
            continue
        file = options.navzones / f"{name}.json"
        if not file.is_file():
            print(f"{name}: no mesh", file=sys.stderr)
            continue
        network = shared.load(file)
        tries = learn.Tries()
        for recording in recordings:
            learn.failures(learn.read(recording), network["points"], tries, recording, network["edges"])
        # Only the ones that can count: the recordings are read a second time for them.
        pairs = [pair for pair, rounds in tries.rounds.items() if len(rounds) >= learn.MIN_ROUNDS
                 and tries.fails[pair] + tries.fails[pair[1], pair[0]] >= learn.MIN_FAILS]
        learn.find_barriers(tries)
        corners = {}
        for edge in network["edges"]:
            way = edge[3] if len(edge) > 3 and edge[3] else []
            corners[int(edge[0]), int(edge[1])], corners[int(edge[1]), int(edge[0])] = way, way[::-1]
        for recording in recordings if pairs else []:
            learn.passes(learn.read(recording), network["points"], pairs, tries, corners)
        for recording in recordings if tries.barriers else []:
            learn.cross_barriers(learn.read(recording), tries)
        found = learn.judge(network, tries)
        print(f"{name}: {len(recordings)} rounds, {sum(tries.fails.values())} times stuck on {len(tries.rounds)} connections, "
              f"{len(pairs)} of them again and again, {sum(barrier.passes == 0 for barrier in tries.barriers)} pieces of barriers")
        for key, text in (("blockedEdges", "left out"), ("blockedTraces", "left out, along waypoints"),
                          ("oneWay", "one way only"), ("only", "no other way, stays: needs a path")):
            for entry, (there, over, back, over_back) in found[key]:
                print(f"  {text}: {entry[:3]} - {entry[3:]}: failed {there} and {back} times, got past {over} and {over_back}")
        if options.write:
            note = f"census learn, {time.strftime('%Y-%m-%d')}: {len(recordings)} rounds."
            count = learn.write(name, found, note)
            shared.save(learn.patch(network, found), file)
            print(f"  {count} new in {check.OVERRIDES.name}, the mesh is corrected (into mod.db: import the map)")
    return 0


def cut_paths(name: str, before: MapData, census: dict, checks: dict | None, options, part=None
              ) -> tuple[navpaths.Result, dict] | None:
    """The paths of the level trimmed at the mesh, and the mesh with the junctions on them. None without --write (only
    shows what the cut does). part: of a mesh all modes of the level share (shared.py)."""
    # The mesh as it will be (with the checks of the game): the paths are trimmed where it is.
    result = navpaths.trim(before, navzones.build(census, checks=checks, shared=part))
    print(name)
    print(navpaths.summary(result, before, options.verbose))
    if not options.write:
        return None
    # The mesh again, with the junctions on the trimmed paths (loose ends attached up to navzones.LOOSE_RANGE away).
    # Then the paths cut back where an end is still loose, without the paths that lead nowhere or that the mesh makes
    # useless (navpaths.cut_loose, prune_unattached), and the mesh again, until nothing changes.
    for _ in range(8):
        networks = navzones.build(census, attach=navpaths.attach_nodes(result.data), checks=checks,
                                  loose=navpaths.loose_ends(result.data), shared=part)
        cut = navpaths.cut_loose(result, networks)
        if cut:
            print(f"  {cut} foot paths cut back to their last junction or link (a loose end)")
            continue
        dropped = navpaths.prune_unattached(result, networks)
        if not dropped:
            break
        print(f"  {dropped} more foot paths dropped (without junctions, or short where the mesh leads)")
    else:
        networks = navzones.build(census, attach=navpaths.attach_nodes(result.data), checks=checks,
                                  loose=navpaths.loose_ends(result.data), shared=part)
    thinned = navpaths.thin_junctions(result.data, networks)
    if thinned:
        print(f"  {thinned} junctions dropped next to another one of the same path")
    if networks.get("stats", {}).get("checkRemovedPoints") is not None:
        print(f"  check: {networks['stats']['checkRemovedEdges']} connections and "
              f"{networks['stats']['checkRemovedPoints']} points left out")
    networks["map"] = name
    return result, networks


def save_cut(name: str, result: navpaths.Result, networks: dict, options) -> None:
    map_file, zones_file = options.mapfiles / f"{name}.map", options.navzones / f"{name}.json"
    saved = backup(name, "cut", [map_file, zones_file], options.db)
    if saved is not None:
        print(f"  backup of the files before: {saved}")
    result.data.save(map_file)
    shared.save(networks, zones_file)
    print(f"  written {map_file} and {zones_file} ({len(networks['attach'])} junctions)")
    if options.db:
        navpaths.write_db(options.db, name, result.data, networks, options.navzones)
        print(f"  written into {options.db}")


def command_navpaths(options) -> int:
    for name in options.maps:
        name = Path(name).name.split(".")[0]
        map_file = options.mapfiles / f"{name}.map"
        census_file = options.census / f"{name}.json.gz"
        for file in (map_file, census_file):
            if not file.is_file():
                print(f"{name}: {file} is missing", file=sys.stderr)
                return 1
        if shared.is_section(options.navzones / f"{name}.json"):
            print(f"{name}: shares its mesh with the other modes, use census shared {name.rpartition('_')[0]}", file=sys.stderr)
            return 1
        # The file as it is: cut already or not, with the paths recorded since (navpaths: those are trimmed, the cut
        # ones stay). They teach the mesh as well (navpaths.with_recorded).
        before = MapData.load(map_file)
        cut = cut_paths(name, before, navpaths.with_recorded(load(census_file), before), check.load_checks(census_file),
                        options)
        if cut is not None:
            save_cut(name, *cut, options)
    return 0


def measure_strip(server: Server, name: str, level: str, mode: str, strip: dict, options) -> dict:
    """The ground of a strip of the level into census/<name>.json.gz, returns it."""
    settings = quiet_bots(server)
    try:
        switch_level(server, level, mode, fresh=True)
        wait_objectives(server, mode)
        kill_bots(server, mode)
        args = {"parts": ["areas"], "exactAreas": True, "areas": [strip], "save": name, "budgetMs": options.budget_ms}
        status = run_census(server, args, options.timeout, quiet=True)
        file = Path(status["last"]["file"])
        result = load(file)
        file.unlink()
        return result
    finally:
        restore_bots(server, settings)


OUTLINE_MARGIN = 15.0


def command_outline(options) -> int:
    """census outline: where a wide mesh of these layouts would be, without measuring it: into census/<Level>.outlines.json.
    census level measures them all at once then."""
    server, failed = Server(options.server), 0
    for entry in options.maps:
        level, _, mode = entry.rpartition("_")
        name = f"{entry}.outline"
        settings = quiet_bots(server)
        try:
            switch_level(server, level, mode, fresh=True)
            wait_objectives(server, mode)
            file = Path(run_census(server, {"parts": ["areas"], "arena": True, "arenaFill": options.arena_fill, "outline": True,
                                            "save": name}, options.timeout, quiet=True)["last"]["file"])
            areas = load(file).get("areas") or []
            file.unlink()
        except RuntimeError as error:
            print(f"{entry}: {error}", file=sys.stderr)
            failed += 1
            continue
        finally:
            restore_bots(server, settings)
        if not areas:
            # Tank superiority: nothing to walk to. The mode keeps the mesh along its paths.
            print(f"{entry}: no wide area (no spawns, no paths, or no combat area), stays as it is", flush=True)
            continue
        outlines = level_census.load_outlines(options.census, level)
        outlines[entry] = {key: value for key, value in areas[0].items() if key != "cells"}
        level_census.outline_file(options.census, level).write_text(json.dumps(outlines, separators=(",", ":")), encoding="utf-8")
        print(f"{entry}: {len(areas[0].get('discs') or [])} discs", flush=True)
    return 1 if failed else 0


def command_level(options) -> int:
    """census level: the ground of all modes of a level in one measurement (level.py), strips of it on several servers."""
    servers = [Server(url) for url in options.servers.split(",")]
    failed = 0
    for level in options.levels:
        started = time.time()
        censuses = {}
        for file in sorted(options.mapfiles.glob(f"{level}_*.map")):
            census_file = options.census / f"{file.stem}.json.gz"
            if file.stem.rpartition("_")[0] == level and census_file.is_file():
                censuses[file.stem] = load(census_file)
        modes = {name: [area for area in census.get("areas") or [] if area.get("cells")] for name, census in censuses.items()}
        outlines = {name: area for name, area in level_census.load_outlines(options.census, level).items() if name in modes}
        for name, area in outlines.items():
            modes[name].append(area)
        if not modes:
            print(f"{level}: no census of a mode", file=sys.stderr)
            failed += 1
            continue
        ground = level_census.raster(modes)
        low, high = level_census.heights(list(censuses.values()))
        if outlines:
            # Hills and hollows between the paths.
            low, high = low - OUTLINE_MARGIN, high + OUTLINE_MARGIN
        cells = {name: sum(area["columns"] * area["rows"] for area in areas) for name, areas in modes.items()
                 if not name.rpartition("_")[2].startswith(("GunMaster", "BFLAG"))}
        mode = options.mode or max(cells, key=cells.get).rpartition("_")[2]
        strips = level_census.strips(ground, low, high, len(servers))
        del censuses, modes, ground
        print(f"{level}: {sum(strip['count'] for strip in strips)} cells in {len(strips)} strips, as in {mode}, floors from "
              f"{low:.0f} to {high:.0f} m", flush=True)
        todo = [(number, strip, 0) for number, strip in enumerate(strips)]
        parts: dict[int, dict] = {}
        lock = threading.Lock()

        def work(server: Server) -> None:
            while True:
                with lock:
                    if not todo:
                        return
                    number, strip, tries = todo.pop(0)
                try:
                    part = measure_strip(server, f"{level}.strip{number}", level, mode,
                                         {key: value for key, value in strip.items() if key != "count"}, options)
                    with lock:
                        parts[number] = part
                except (RuntimeError, OSError) as error:
                    print(f"  strip {number} on {server.url}: {error}", file=sys.stderr, flush=True)
                    if tries < 1:
                        with lock:
                            todo.append((number, strip, tries + 1))
                    return      # This server is gone or doesn't load the level, another one takes the strip.

        while todo:
            before = len(parts)
            threads = [threading.Thread(target=work, args=(server,)) for server in servers]
            for thread in threads:
                thread.start()
            for thread in threads:
                thread.join()
            if len(parts) == before:
                break
        if len(parts) < len(strips):
            print(f"{level}: {len(strips) - len(parts)} strips missing", file=sys.stderr)
            failed += 1
            continue
        area = level_census.join([parts[number] for number in sorted(parts)])
        file = options.census / f"{level}.json.gz"
        backup(level, "census", [file], None)
        with gzip.open(file, "wt", encoding="utf-8") as stream:
            json.dump({"version": 1, "level": level, "mode": mode, "created": time.strftime("%Y-%m-%d %H:%M:%S"),
                       "areas": [area]}, stream, separators=(",", ":"))
        print(f"{level}: saved {file.name}, {time.time() - started:.0f} s", flush=True)
    return 1 if failed else 0


def command_shared(options) -> int:
    """census shared: one mesh for all modes of each level (shared.py), from the censuses of all of them."""
    gc.disable()    # Millions of small objects without cycles: looking through them again and again took most of the time.
    for level in options.levels:
        names = [file.stem for file in sorted(options.mapfiles.glob(f"{level}_*.map"))
                 if file.stem.rpartition("_")[0] == level and (options.census / f"{file.stem}.json.gz").is_file()]
        if len(names) < 2:
            print(f"{level}: censuses of {len(names)} modes, nothing to share", file=sys.stderr)
            return 1
        started = time.time()
        data, modes, checks = {}, {}, {}
        for name in names:
            data[name] = MapData.load(options.mapfiles / f"{name}.map")
            census_file = options.census / f"{name}.json.gz"
            # Deathmatch: no cut, the paths are part of the mesh as they are (NEW_MAP.md).
            modes[name] = (load(census_file), None) if name.rpartition("_")[2].startswith(DEATHMATCH) else \
                (navpaths.with_recorded(load(census_file), data[name]), navpaths.attach_nodes(data[name]))
            checks[name] = check.load_checks(census_file)
        # The ground of all modes measured at once (census level), their own grids aren't needed anymore then.
        ground = level_census.load_ground(options.census, level)
        grid = None
        if ground is not None:
            # Wide areas nobody measured mode by mode: they are in the ground of the level.
            outlines = level_census.load_outlines(options.census, level)
            for name, (census, _) in modes.items():
                if name in outlines:
                    census["areas"] = (census.get("areas") or []) + [{**outlines[name], "cells": [[]]}]
            areas = {name: [area for area in census.get("areas") or [] if area.get("cells")]
                     for name, (census, _) in modes.items()}
            grid = level_census.Ground(ground, areas)
            for own in areas.values():
                for area in own:
                    area["cells"] = [True]
            ground.clear()
            print(f"{level}: measured at once, {len(grid.surfaces)} floors; only in one mode: " + (", ".join(
                f"{name.rpartition('_')[2]} {count} cells" for name, count in grid.patched.items()) or "nothing")
                + "; in the way in one mode only: " + (", ".join(
                    f"{name.rpartition('_')[2]} {count} cells" for name, count in grid.obstacles.items()) or "nothing")
                + f"; {len(grid.closed)} of {grid.gaps} gaps in walls closed, no mode has them")
        corners = [entry for found in checks.values() for entry in (found or {}).get("blockedCentered") or []]
        before = {name: shared.load(options.proven / f"{name}.json") for name in names
                  if (options.proven / f"{name}.json").is_file()}
        # The proven points of the last build: the same points again, what the check found on them holds.
        kept = options.census / f"{level}.proven.json"
        proven: dict[str, list] = json.loads(kept.read_text(encoding="utf-8")) \
            if kept.is_file() and not options.fresh else {}
        # Its proven connections, then the ones of the mesh from before (only used where the new mesh has a long way around).
        kept_ways = proven.pop("ways", {})
        obstacles = check.obstacles(level)
        ways = {name: kept_ways.get(name, []) + (shared.mesh_ways(before[name]) if name in before else []) for name in names}
        while True:
            made = shared.Shared(level, modes, corners, proven, grid, ways, obstacles, check.walked(level))
            base = made.base()
            print(f"{level}: {len(base['points'])} points and {len(base['edges'])} connections for {len(names)} modes, "
                  f"{time.time() - started:.0f} s")
            if proven or not before:
                break
            for name in before:
                whole = navzones.build(modes[name][0], checks=checks[name], shared=made.part(name, checks[name]))
                proven[name] = shared.lost_ground(before[name], whole)
            print("  ground of the meshes from before gets its points back: "
                  + ", ".join(f"{name.rpartition('_')[2]} {len(points)}" for name, points in proven.items()))
            if not any(proven.values()):
                break
        cuts = {}
        for name in names:
            if name.rpartition("_")[2].startswith(DEATHMATCH):
                networks = navzones.build(modes[name][0], checks=checks[name], shared=made.part(name, checks[name]))
                cuts[name] = (navpaths.Result(data[name]), dict(networks, map=name))
                print(f"{name}\n  {len(networks['points'])} points, the paths stay whole")
            else:
                cuts[name] = cut_paths(name, data[name], modes[name][0], checks[name], options, made.part(name, checks[name]))
        used = {name: found for name, found in made.used_ways.items() if found}
        if used:
            print("  proven connections of the mesh from before in use: "
                  + ", ".join(f"{name.rpartition('_')[2]} {len(found)}" for name, found in used.items()))
        if not options.write:
            continue
        kept.write_text(json.dumps(proven | ({"ways": used} if used else {}), separators=(",", ":")), encoding="utf-8")
        # The exact lines through doors and past pillars (fit.py).
        lines = fit.load(level)
        if lines:
            print(f"  exact lines through narrow places: {fit.apply(base, lines)} of "
                  f"{sum(new is not None for _, new in lines.values())}")
            for _, networks in cuts.values():
                fit.apply(networks, lines)
            base["id"] = shared.make_id(base)
        # Over the barriers the bots get over (climbs.py).
        over = climbs.load(level)
        if over:
            print(f"  climbs, of {len(over)}: " + ", ".join(f"{name.rpartition('_')[2]} {climbs.apply(networks, over)}"
                                                           for name, (_, networks) in cuts.items()))
        file = shared.base_file(options.navzones, level)
        file.parent.mkdir(exist_ok=True)
        backup(level, "shared", [file], None)
        navzones.save(base, file)
        for name, (result, networks) in cuts.items():
            networks["base"] = level
            save_cut(name, result, networks, options)
        scanned = [name for name in names if vehicles.scan_file(options.census, name).is_file()]
        if scanned or vehicles.spots_of(level):
            vehicles.save(level, *vehicles.widen(level, scanned, options.navzones, options.mapfiles, options.census),
                          options.navzones, options.mapfiles, options.db)
        print(f"{level}: {time.time() - started:.0f} s")
    return 0


def _learn_spots(level: str, options) -> None:
    """The places drivers get stuck at from the recordings of the level, added to the known ones."""
    centers = {file.stem: {zone["name"]: zone["center"] for zone in json.loads(file.read_text(encoding="utf-8")).get("zones") or []}
               for file in options.navzones.glob(f"{level}_*.json") if file.stem.rpartition("_")[0] == level}
    files = [file for file in options.learn if level in file.name]
    with ProcessPoolExecutor(options.jobs) as pool:
        rounds = [found for name, found in pool.map(vehicles.drives_of, files, itertools.repeat(centers),
                                                    itertools.repeat(tuple(options.skip or ()))) if name]
    found = vehicles.stuck_spots(rounds)
    known = vehicles.spots_of(level)
    new = [spot for spot in found if all(math.dist(spot[:3], other[:3]) >= vehicles.SPOT_SAME / 2 for other in known)]
    print(f"{level}: {len(rounds)} rounds, {sum(len(stuck) for stuck, _ in rounds)} times stuck on the mesh, {len(found)} places, "
          f"{len(new)} new")
    for *pos, times, past, count in new:
        print(f"  {[round(value) for value in pos]}: {times} times in {count} rounds, {past} vehicles there")
    vehicles.add_spots(level, new, options.write)


def command_vehicles(options) -> int:
    """census vehicles: the vehicle-mesh of a layout from a scan of its whole area (vehicles.py)."""
    for level in sorted({name.rpartition("_")[0] for name in options.maps}):
        names = [name for name in options.maps if name.rpartition("_")[0] == level]
        if options.learn:
            _learn_spots(level, options)
            names = []
        base, meshes = vehicles.widen(level, names, options.navzones, options.mapfiles, options.census)
        if options.write and meshes:
            backup(level, "vehicles", [shared.base_file(options.navzones, level),
                                       *(options.navzones / f"{name}.json" for name in meshes)], None)
            vehicles.save(level, base, meshes, options.navzones, options.mapfiles, options.db)
            print(f"  written: {len(meshes)} meshes of {level}")
    return 0


def command_lint(options) -> int:
    """Offline checks of the routes (lint.py). Exit code 1 if there are errors or warnings that aren't known."""
    names = options.maps or lint.all_maps(options.navzones, options.mapfiles)
    known = {} if options.all_findings else lint.load_known()
    findings = lint.lint(names, options.navzones, options.mapfiles, CENSUS)
    if options.todo:
        names_set = set(names)
        tasks = [task for task in lint.load_tasks() if task["map"] in names_set]
        for line in lint.todo_list(findings, {k: v for k, v in lint.load_known().items()
                                               if k.split(": ")[0] in names_set}, tasks):
            print(line)
        return 0
    shown = [f for f in findings if f.key not in known and (options.info or f.severity != "info")]
    for finding in shown:
        print(f"[{finding.severity}] {finding.key}")
    counts = {severity: sum(1 for f in findings if f.severity == severity) for severity in ("error", "warning", "info")}
    new = [f for f in findings if f.severity != "info" and f.key not in known]
    print(f"{len(names)} levels: {counts['error']} errors, {counts['warning']} warnings, {counts['info']} infos, "
          f"{len(findings) - len([f for f in findings if f.key not in known])} known; {len(new)} new errors/warnings")
    if options.write_known:
        keys = sorted(f.key for f in findings if f.severity != "info")
        lint.write_known(keys)
        print(f"written {len(keys)} known findings to {lint.KNOWN} (their todos kept)")
        return 0
    return 1 if new else 0


def command_record(options) -> int:
    """Records the missing ways of the cut-off spawns (record.py): planned with the rays of the game, walked by a bot.
    The paths go into mapfiles/<map>.map (cut them with `navpaths --write`) and census/recorded/<map>.json."""
    server = Server(options.server)
    status = 0
    for name in options.maps:
        name = Path(name).name.split(".")[0]
        level, _, mode = name.rpartition("_")
        networks = shared.load(options.navzones / f"{name}.json")
        map_file = options.mapfiles / f"{name}.map"
        data = MapData.load(map_file)
        found = [gap for gap in record.gaps(name, networks, data)
                 if not options.spawn or any(spawn in gap.spawn.split(" + ") for spawn in options.spawn)]
        census_file = options.census / f"{name}.json.gz"
        shapes = record.area_shapes(load(census_file)) if census_file.is_file() else []
        print(f"{name}: {len(found)} cut-off spawns", flush=True)
        if not found:
            continue
        switch_level(server, level, mode)
        settings = quiet_bots(server)
        entries = []
        try:
            end = time.monotonic() + QUIET_SPAWN_TIMEOUT
            while not _bots_alive(server) and time.monotonic() < end:
                time.sleep(2)
            for gap in found:
                distance = math.dist(*gap.best)
                if distance > options.max_gap:
                    print(f"  {gap.spawn}: {distance:.0f} m to the network, skipped (--max-gap)")
                    continue
                print(f"  {gap.spawn}: {distance:.0f} m to the network", flush=True)
                way = record.record_gap(server, gap, log=lambda message: print(message, flush=True), shapes=shapes)
                if way:
                    entries.append({"spawn": gap.spawn, "points": way, "link": record.link_of(gap, way[-1])})
                    print(f"  {gap.spawn}: way of {len(way)} points recorded")
                else:
                    print(f"  {gap.spawn}: no way found", file=sys.stderr)
                    status = 1
        finally:
            restore_bots(server, settings)
        if entries and not options.dry_run:
            for entry in entries:
                entry["path"] = record.add_path(data, entry["points"], entry.get("link"))
            data.save(map_file)
            print(f"  {len(entries)} paths added to {map_file}, recorded in {record.save_recorded(name, entries)}; "
                  f"cut them: census navpaths {name} --write")
    return status


def _ensure_bot(server: Server) -> None:
    """Living bots of both teams to walk the ways (after a census the bots are dead until the next level)."""
    end = time.monotonic() + QUIET_SPAWN_TIMEOUT
    while time.monotonic() < end:
        alive = {bot.get("team") for bot in server.request("/api/state").get("bots") or [] if bot.get("alive")}
        if {1, 2} <= alive:
            return
        for team in ({1, 2} - alive):
            server.rcon("funbots.spawn", "2", f"Team{team}")
        time.sleep(8)


def command_connect(options) -> int:
    """Records the paths of a level by itself (connect.py): ways between the islands of the mesh, walked by a bot, cut
    and loaded into the running round. With --stages through all rush stages: the bots play between them."""
    server = Server(options.server)
    name = Path(options.map).name.split(".")[0]
    level, _, mode = name.rpartition("_")
    map_file = options.mapfiles / f"{name}.map"
    census_file = options.census / f"{name}.json.gz"
    shapes = record.area_shapes(load(census_file)) if census_file.is_file() else []
    # The other layouts of the level: their foot paths join islands too far apart for a walk.
    refs = {file.stem: MapData.load(file) for file in sorted(options.mapfiles.glob(f"{level}_*.map"))
            if file.stem != name}
    # A new round: the bots of a census are dead until the next level, and rush starts at stage 1.
    switch_level(server, level, mode, fresh=True)
    settings = quiet_bots(server)
    total = 0
    try:
        for round_index in range(1, options.rounds + 1):
            _ensure_bot(server)
            networks = shared.load(options.navzones / f"{name}.json")
            data = MapData.load(map_file)
            print(f"{name}: round {round_index}", flush=True)
            walked, later = connect.record_round(server, name, networks, data,
                                                 log=lambda message: print(message, flush=True),
                                                 max_gap=options.max_gap, second_way=not options.no_second,
                                                 shapes=shapes, refs=refs)
            if walked and not options.dry_run:
                indices = connect.add_paths(data, walked)
                data.save(map_file)
                for entry, index in zip(walked, indices):
                    entry["path"] = index
                record.save_recorded(name, walked)
                total += len(walked)
                print(f"  paths {indices} written, cut:", flush=True)
                cut = argparse.Namespace(maps=[name], mapfiles=options.mapfiles, navzones=options.navzones,
                                         census=options.census, write=True, db=options.db, verbose=False)
                if command_navpaths(cut) != 0:
                    return 1
                answer = server.request("/api/command?wait=60", {"type": "paths_reload", "args": {}}, timeout=70)
                print(f"  loaded into the round: {answer.get('status')}", flush=True)
                time.sleep(10)
                continue
            if not later or not options.stages:
                break
            restore_bots(server, settings)
            moved = connect.wait_next_stage(server, log=lambda message: print(message, flush=True))
            settings = quiet_bots(server)
            if not moved:
                break
    finally:
        restore_bots(server, settings)
    print(f"{name}: {total} paths recorded")
    return 0


def command_roads(options) -> int:
    """Vehicle paths from the roads of other layouts of the level (roads.py), driven by bots; --write adds them."""
    server = Server(options.server)
    name = Path(options.map).name.split(".")[0]
    level, _, mode = name.rpartition("_")
    map_file = options.mapfiles / f"{name}.map"
    refs = [MapData.load(options.mapfiles / f"{ref}.map") for ref in options.refs.split(",")]
    network = roads.Roads(refs)
    blocked = set()
    for text in options.block or []:
        bx, bz, radius = (float(value) for value in text.split(","))
        blocked |= {index for index, pos in enumerate(network.nodes) if math.hypot(pos[0] - bx, pos[2] - bz) <= radius}
    print(f"{name}: {len(network.nodes)} waypoints of roads, {len(blocked)} left out", flush=True)
    switch_level(server, level, mode)
    settings = quiet_bots(server)
    found = []
    try:
        _ensure_bot(server)
        used: set = set()
        for number in range(1, options.k + 1):
            print(f"  route {number}", flush=True)
            points, _ = roads.drive_route(server, network, options.start, options.to, options.team,
                                          options.vehicles.split(","), lambda n, p: _pick_vehicle(server, n, p),
                                          tries=options.tries, start_range=options.start_range,
                                          goal_range=options.goal_range, blocked=blocked, used=used,
                                          log=lambda message: print(message, flush=True))
            if points is None:
                break
            found.append(points)
    finally:
        restore_bots(server, settings)
    if found and options.write:
        data = MapData.load(map_file)
        objectives = [name.strip() for name in options.objectives.split(",")] if options.objectives else None
        indices = [roads.add_vehicle_path(data, points, objectives) for points in found]
        data.save(map_file)
        print(f"  vehicle paths {indices} written into {map_file}; census and cut next")
    print(f"{name}: {len(found)} routes")
    return 0 if found else 1


def command_autoroads(options) -> int:
    """Vehicle paths for layouts whose vehicles have no road (autoroads.py): planned over the roads of the other layouts of
    the level, driven by bots; --write adds them."""
    names = [Path(name).name.split(".")[0] for name in options.maps]
    if not names:
        names = sorted(file.stem for file in options.mapfiles.glob("*.map") if file.stem.endswith(autoroads.MODES))
    if options.links and not options.maps:
        # Capture the flag and the modes without vehicles have nothing to link.
        names = [name for name in names if "CaptureTheFlag" not in name]
    server = None if options.plan or options.links else Server(options.server)
    if options.shortcuts:
        return _shortcuts(options, names, server)
    failed = 0
    for name in names:
        layout = autoroads.Layout(name, options.mapfiles, options.census, options.navzones)
        legs, notes = ([], []) if options.links else autoroads.plan(layout)
        # Links where the roads cross (Rush: of two stages), nothing to drive for them.
        rush = "Rush" in layout.mode
        links = (autoroads.link_stages(layout.data)[0] if rush else
                 autoroads.link_crossings(layout.data) if options.links else [])
        needless = [] if options.links or layout.mode.startswith("TankSuperiority") else autoroads.long_links(layout.data)[0]
        if needless:
            for link in needless:
                autoroads.remove_link(layout.data, *link)
            print(f"{name}: {len(needless)} long links the roads lead around"
                  + (", left out" if options.write and not options.plan else ""), flush=True)
            if options.write and not options.plan:
                layout.data.save(options.mapfiles / f"{name}.map")
        landings = boats.add_exits(layout.data)
        if landings:
            print(f"{name}: {landings} landings of boats without an exit"
                  + (", added" if options.write and not options.plan else ""), flush=True)
            if options.write and not options.plan:
                layout.data.save(options.mapfiles / f"{name}.map")
        if links:
            print(f"{name}: {len(links)} links between {'the roads of following stages' if rush else 'crossing roads'}"
                  + (" written" if options.write and not options.plan else " missing"), flush=True)
            if options.write and not options.plan:
                layout.data.save(options.mapfiles / f"{name}.map")
        if options.links or (not legs and not (notes and options.maps)):
            continue
        print(f"{name}: {len(legs)} roads missing" + ("" if options.plan else f", driven in {layout.drive_mode()} with "
                                                     f"{' and '.join(layout.test_vehicles())}"), flush=True)
        for leg in legs:
            print(f"  {leg['what']}: {leg['metres']} m, {[round(c) for c in leg['from']]} -> {[round(c) for c in leg['to']]}")
        for note in notes:
            print(f"  not possible: {note}")
        if server is None or not legs:
            continue
        switch_level(server, layout.level, layout.drive_mode())
        settings = quiet_bots(server)
        try:
            _ensure_bot(server)
            driven = autoroads.drive(server, layout, lambda n, p: _pick_vehicle(server, n, p),
                                     log=lambda message: print(f"  {message}", flush=True),
                                     save=(lambda: layout.data.save(options.mapfiles / f"{name}.map")) if options.write else None)
        finally:
            restore_bots(server, settings)
        driven = [leg for leg in driven if not leg.get("needless")]
        paths = [leg["path"] for leg in driven if leg["path"] is not None]
        failed += len(driven) - len(paths)
        print(f"{name}: {len(paths)}/{len(driven)} roads driven"
              + "".join(f"\n  failed: {leg['what']}" for leg in driven if leg["path"] is None), flush=True)
        if paths and options.write:
            print(f"  vehicle paths {paths} written; next: census navpaths {name} --write --db ../../mod.db", flush=True)
    return 1 if failed else 0


def _shortcuts(options, names: list[str], server: Server | None) -> int:
    """Short connections between the roads that save a long way round (shortcuts.py)."""
    from . import shortcuts  # Needs numpy, nothing else here does.

    for name in names:
        layout = autoroads.Layout(name, options.mapfiles, options.census, options.navzones)
        found = shortcuts.find(layout)
        print(f"{name}: {len(found)} short connections worth a road", flush=True)
        if server is None or not found:
            for shortcut in found:
                print(f"  {shortcuts.describe(shortcut)}")
            continue
        switch_level(server, layout.level, layout.drive_mode())
        settings = quiet_bots(server)
        try:
            _ensure_bot(server)
            paths = shortcuts.drive(server, layout, found, lambda n, p: _pick_vehicle(server, n, p),
                                    log=lambda message: print(f"  {message}", flush=True),
                                    save=(lambda: layout.data.save(options.mapfiles / f"{name}.map")) if options.write else None)
        finally:
            restore_bots(server, settings)
        print(f"{name}: {len(paths)} of them driven" + (", written" if paths and options.write else ""), flush=True)
    return 0


def _position(text: str) -> list[float]:
    values = [float(value) for value in text.replace(" ", "").split(",")]
    if len(values) != 3:
        raise argparse.ArgumentTypeError(f"x,y,z expected: {text}")
    return values


def _pick_vehicle(server: Server, name: str, near: list[float]) -> dict | None:
    """The vehicle of the level to drive: of that name (part of it, or its instance id), empty, the closest one."""
    vehicles = server.request("/api/state").get("vehicles") or []
    fitting = [v for v in vehicles if (name.isdigit() and v.get("id") == int(name))
               or (not name.isdigit() and name.lower() in str(v.get("name")).lower())]
    fitting.sort(key=lambda v: (bool(v.get("occupants")), math.dist(v.get("pos") or near, near)))
    return fitting[0] if fitting else None


def _waypoint_at(data: MapData, position: list[float] | None) -> tuple[int, int] | None:
    """The waypoint (path, point) at the position (up to 0.5 m away), if any."""
    if position is None:
        return None
    near = min(((math.dist(node.pos, position), (node.path, node.point)) for p in data.paths.values()
                for node in p.nodes), default=None)
    return near[1] if near and near[0] <= 0.5 else None


def _test_drives(server: Server, way: list[list[float]], names: list[str]) -> list[str]:
    """Drives the way with each of the vehicles (part of the name or instance id): what failed, empty if all got
    through."""
    failed = []
    for name in names:
        found = _pick_vehicle(server, name, way[0])
        if found is None:
            failed.append(f"{name}: not in the level")
            continue
        result = record.walk(server, way, vehicle=found["id"])
        if result.get("status") in ("exited", "dead"):
            # Put down onto another vehicle (the one of the spawn), or wrecked by the drive before: once more.
            found = _pick_vehicle(server, name, way[0]) or found
            result = record.walk(server, way, vehicle=found["id"])
        status = result.get("status")
        print(f"    {found['name']}: {status}, {result.get('reached')}/{len(way)} points in {result.get('time')} s",
              flush=True)
        if status != "done":
            failed.append(f"{found['name']}: {status} at {[round(c, 1) for c in result.get('pos') or []]}")
    return failed


def command_trace(options) -> int:
    """Traces one way with a bot (record.py): a stretch of a path again (--replace PATH:A-B, walked; driven with
    --vehicle), or a new path (--from, --to: on foot, or a vehicle path driven with --vehicle). Planned with the rays
    of the game, replanned where the bot gets stuck. The waypoints go into mapfiles/<map>.map (cut: `navpaths
    --write`) and census/recorded/<map>.json."""
    server = Server(options.server)
    name = Path(options.map).name.split(".")[0]
    level, _, mode = name.rpartition("_")
    map_file = options.mapfiles / f"{name}.map"
    data = MapData.load(map_file)
    link = None
    if options.replace:
        path_text, _, stretch = options.replace.partition(":")
        path, (first, last) = int(path_text), (int(value) for value in stretch.split("-"))
        entry = data.paths.get(path)
        if entry is None or first == last or not 1 <= min(first, last) <= max(first, last) <= len(entry.nodes):
            print(f"{name}: path {path} has no waypoints {first}-{last}", file=sys.stderr)
            return 2
        start, goal = list(entry.nodes[first - 1].pos), list(entry.nodes[last - 1].pos)
        if entry.vehicles and not options.vehicle and not set(entry.vehicles) <= {"foot"}:
            print(f"{name}: path {path} is a vehicle path ({', '.join(entry.vehicles)}): --vehicle NAME", file=sys.stderr)
            return 2
        label = f"path {path} {first}-{last}"
    else:
        if not options.start:
            print("--replace PATH:A-B or --from X,Y,Z [--to X,Y,Z]", file=sys.stderr)
            return 2
        start, goal = options.start, options.to
        # Ends at a waypoint: linked to it (a vehicle path also where it starts at one).
        link = _waypoint_at(data, goal)
        label = f"from {start} to {goal or 'the mesh'}"
    profile = record.PROFILES[options.profile] if options.profile else record.VEHICLE if options.vehicle else record.FOOT
    if goal is None:
        # Off an island of the mesh: to any point of the other parts.
        goals = record.mesh_outside(shared.load(options.navzones / f"{name}.json"), start)
        if not goals:
            print(f"{name}: no other part of the mesh", file=sys.stderr)
            return 1
        gap = record.Gap(label, [start], goals, (start, min(goals, key=lambda g: math.dist(g, start))))
    else:
        gap = record.Gap(label, [start], [goal], (start, goal))
    switch_level(server, level, mode)
    settings = quiet_bots(server)
    try:
        end = time.monotonic() + QUIET_SPAWN_TIMEOUT
        while not _bots_alive(server) and time.monotonic() < end:
            time.sleep(2)
        vehicle = None
        if options.vehicle:
            found = _pick_vehicle(server, options.vehicle, start)
            if found is None:
                print(f"{name}: no vehicle {options.vehicle} in the level", file=sys.stderr)
                return 1
            vehicle = found["id"]
            print(f"  {found['name']} {vehicle} at {[round(c) for c in found['pos']]}", flush=True)
        print(f"  {label}: {math.dist(*gap.best):.0f} m, margin {options.margin:.0f} m", flush=True)
        way = record.record_gap(server, gap, log=lambda message: print(message, flush=True), profile=profile,
                                vehicle=vehicle, margin=options.margin, via=options.via)
        failed = _test_drives(server, way, options.test_vehicles.split(",")) if way and options.test_vehicles else []
    finally:
        restore_bots(server, settings)
    if not way:
        print(f"  {label}: no way found", file=sys.stderr)
        return 1
    length = sum(math.dist(a, b) for a, b in zip(way, way[1:]))
    print(f"  {label}: way of {len(way)} points, {length:.0f} m")
    if failed:
        print(f"  {label}: not written, the test drives failed: {'; '.join(failed)}", file=sys.stderr)
        return 1
    if options.dry_run:
        for point in way:
            print("   ", [round(c, 2) for c in point])
        return 0
    if options.replace:
        # B < A: walked (driven) from A down to B, the waypoints in the order of the path.
        low, high, ordered = (first, last, way) if first < last else (last, first, way[::-1])
        for message in record.replace_stretch(data, path, low, high, ordered):
            print(f"  dropped {message}")
        entry_out = {"spawn": label, "points": way, "path": path}
    elif options.vehicle:
        start_link = _waypoint_at(data, start)
        index = record.add_path(data, way, link, vehicles=["land"], start_link=start_link)
        entry_out = {"spawn": label, "points": way, "link": link, "startLink": start_link, "path": index,
                     "vehicles": ["land"]}
    else:
        entry_out = {"spawn": label, "points": way, "link": link, "path": record.add_path(data, way, link)}
    data.save(map_file)
    print(f"  {map_file} written, recorded in {record.save_recorded(name, [entry_out])}; "
          f"cut: census navpaths {name} --write --db ../../mod.db")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(prog="python -m funbots_debug.census", description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)

    run = commands.add_parser("run", help="census of levels through the debug-server")
    run.add_argument("--server", default="http://127.0.0.1:8765", help="address of the debug-server")
    run.add_argument("--current", action="store_true", help="the level that runs now (default without maps)")
    run.add_argument("--map", action="append", metavar='"LEVEL MODE"', help='e.g. "MP_001 ConquestLarge0"')
    run.add_argument("--maplist", type=Path, metavar="FILE", help="all levels of a map-list (LEVEL MODE ROUNDS)")
    run.add_argument("--all", action="store_true", help="every waypoint-file of mapfiles/ (see --modes)")
    run.add_argument("--modes", help="with --all: only these modes, e.g. ConquestSmall0,ConquestLarge0,RushLarge0")
    run.add_argument("--mapfiles", type=Path, default=MAPFILES, help="waypoint-files for --all")
    run.add_argument("--apply", action="store_true", help="send the zone networks to the mod and save them")
    run.add_argument("--restart-command", metavar="CMD",
                     help="shell-command that starts the game-server again after a crash (the level is tried again)")
    run.add_argument("--parts", help="entities,nodes,rooms,areas (default: all)")
    run.add_argument("--arena", action="store_true",
                     help="capture the flag: mesh of the whole combat area, as in a deathmatch; rush, conquest: a wide mesh "
                          "along the paths")
    run.add_argument("--arena-radius", type=float, help="metres to each side of the paths (default 30)")
    run.add_argument("--arena-fill", type=float,
                     help="Rush and Conquest: also the ground between the paths, gaps up to twice this many metres wide")
    run.add_argument("--budget-ms", type=float, default=20.0,
                     help="ms of raycasts per update of the server (100k raycasts/s at most, from about 20 ms)")
    run.add_argument("--area-step", type=float, help="cell-size of the grids around the objectives (default 0.5)")
    run.add_argument("--area-layers", type=int, help="floors per cell of the grids (default 12)")
    run.add_argument("--detail-mesh", action="store_true",
                     help="the rays also hit the detail-meshes of the level (walls, ceilings, floors made of them)")
    run.add_argument("--timeout", type=float, default=3600.0, help="seconds per level")
    run.add_argument("--warmup", type=float, default=0.0, metavar="SECONDS",
                     help="let the bots play this long before each census (the zone probe measures the capture zones)")
    run.add_argument("--no-probe", dest="probe", action="store_false",
                     help="don't measure the capture zones with the zone probe")
    run.add_argument("--kick-bots", action="store_true",
                     help="kick the bots before the census (5 %% faster, but the game-server crashed on rush maps)")
    run.add_argument("--no-quiet", dest="quiet", action="store_false",
                     help="let the bots fight and take vehicles during the census (default: they don't, and are killed "
                          "after the zone probe, on a new round of the level: nothing is destroyed yet)")
    run.set_defaults(handler=command_run)

    report = commands.add_parser("report", help="check saved censuses")
    report.add_argument("files", nargs="+", type=Path)
    report.add_argument("--issues", type=int, default=0, metavar="N", help="also list the first N issues")
    report.add_argument("--mapfiles", type=Path, default=MAPFILES, help="waypoint-files to compare with")
    report.set_defaults(handler=command_report)

    zones = commands.add_parser("navzones", help="walking networks of the zones of saved censuses")
    zones.add_argument("files", nargs="+", type=Path)
    zones.set_defaults(handler=command_navzones)

    checks = commands.add_parser("check", help="rays of the game over the mesh: walls and ceilings the census missed")
    checks.add_argument("maps", nargs="+", help="<Level>_<Mode>, e.g. MP_Subway_RushLarge0")
    checks.add_argument("--server", default="http://127.0.0.1:8765", help="address of the debug-server")
    checks.add_argument("--navzones", type=Path, default=NAVZONES, help="the networks (navzones/<map>.json)")
    checks.add_argument("--census", type=Path, default=CENSUS, help="where the checks are saved (next to the census)")
    checks.add_argument("--no-quiet", dest="quiet", action="store_false",
                        help="check the level as it runs (default: a new round, the bots killed at once)")
    checks.add_argument("--once", dest="twice", action="store_false",
                        help="one pass of the rays (default: a second one after check.RECHECK_WAIT, blocks have to hold)")
    checks.add_argument("--junctions", action="store_true",
                        help="only the junctions with the paths (fast; after a cut that added junctions)")
    checks.set_defaults(handler=command_check)

    paths = commands.add_parser("navpaths", help="trim the paths at the mesh: the ways between its areas")
    paths.add_argument("maps", nargs="+", help="<Level>_<Mode>, e.g. MP_012_RushLarge0")
    paths.add_argument("--mapfiles", type=Path, default=MAPFILES)
    paths.add_argument("--navzones", type=Path, default=NAVZONES, help="the networks (navzones/<map>.json)")
    paths.add_argument("--census", type=Path, default=CENSUS, help="the censuses the networks were made from")
    paths.add_argument("--write", action="store_true",
                       help="write the waypoint-file and the mesh (with junctions on the trimmed paths)")
    paths.add_argument("--db", type=Path, metavar="MOD_DB", help="with --write: also into the tables of this mod.db")
    paths.add_argument("-v", "--verbose", action="store_true", help="list the dropped paths")
    paths.set_defaults(handler=command_navpaths)

    outline = commands.add_parser("outline", help="where a wide mesh would be, for census level (seconds instead of a scan)")
    outline.add_argument("maps", nargs="+", help="<Level>_<Mode>, e.g. MP_012_RushLarge0")
    outline.add_argument("--server", default="http://127.0.0.1:8765", help="address of the debug-server")
    outline.add_argument("--census", type=Path, default=CENSUS)
    outline.add_argument("--arena-fill", type=float, default=100.0, metavar="METRES", help="also the ground between the paths")
    outline.add_argument("--timeout", type=float, default=300.0)
    outline.set_defaults(handler=command_outline)

    levels = commands.add_parser("level", help="the ground of all modes of a level in one measurement, for census shared")
    levels.add_argument("levels", nargs="+", help="<Level>, e.g. MP_018 (needs the censuses of its modes)")
    levels.add_argument("--servers", default="http://127.0.0.1:8765", help="debug-servers, comma separated: each measures a "
                        "strip")
    levels.add_argument("--mode", help="the mode it is measured in (default: the one with the largest areas)")
    levels.add_argument("--mapfiles", type=Path, default=MAPFILES)
    levels.add_argument("--census", type=Path, default=CENSUS)
    levels.add_argument("--budget-ms", type=float, default=20.0)
    levels.add_argument("--timeout", type=float, default=3600.0, help="seconds per strip")
    levels.set_defaults(handler=command_level)

    together = commands.add_parser("shared", help="one mesh for all modes of a level, from the censuses of all of them")
    together.add_argument("levels", nargs="+", help="<Level>, e.g. MP_018")
    together.add_argument("--mapfiles", type=Path, default=MAPFILES)
    together.add_argument("--navzones", type=Path, default=NAVZONES)
    together.add_argument("--census", type=Path, default=CENSUS)
    together.add_argument("--proven", type=Path, default=NAVZONES, help="meshes from before (checked and played): where "
                          "the new one loses their ground, it takes their points")
    together.add_argument("--fresh", action="store_true", help="look for lost ground again (after a new census), else the "
                          "points of the last build stay")
    together.add_argument("--write", action="store_true", help="write the shared mesh, the sections and the waypoint-files")
    together.add_argument("--db", type=Path, metavar="MOD_DB", help="with --write: also into this mod.db")
    together.add_argument("-v", "--verbose", action="store_true", help="list the dropped paths")
    together.set_defaults(handler=command_shared)

    wide = commands.add_parser("vehicles", help="the vehicle-mesh of a layout from a scan of its whole area in "
                               "census/vehicles/, the mesh of the soldiers stays (vehicles.py)")
    wide.add_argument("maps", nargs="+", help="<Level>_<Mode>")
    wide.add_argument("--mapfiles", type=Path, default=MAPFILES)
    wide.add_argument("--navzones", type=Path, default=NAVZONES)
    wide.add_argument("--census", type=Path, default=CENSUS)
    wide.add_argument("--learn", nargs="+", type=Path, metavar="RECORDING", help="leave out the places drivers got stuck at in "
                      "these rounds, the mesh stays as it is else")
    wide.add_argument("--skip", nargs="+", metavar="VEHICLE", help="with --learn: vehicles that don't count")
    wide.add_argument("--jobs", type=int, default=3, help="with --learn: processes")
    wide.add_argument("--write", action="store_true", help="write the shared mesh and the sections")
    wide.add_argument("--db", type=Path, metavar="MOD_DB", help="with --write: also into this mod.db")
    wide.set_defaults(handler=command_vehicles)

    grounds = commands.add_parser("ground", help="the free ground beside the ways into the meshes as they are: beside their "
                                  "connections, and beside the waypoints (census run --parts rooms)")
    grounds.add_argument("maps", nargs="+", help="<Level>_<Mode>")
    grounds.add_argument("--navzones", type=Path, default=NAVZONES)
    grounds.add_argument("--census", type=Path, default=CENSUS)
    grounds.add_argument("--write", action="store_true")
    grounds.set_defaults(handler=command_ground)

    learns = commands.add_parser("learn", help="the connections of the mesh bots get stuck on round after round, from "
                                 "recordings (learn.py): left out of the next build")
    learns.add_argument("recordings", nargs="+", type=Path, help="recordings of rounds on the mesh as it is now")
    learns.add_argument("--map", help="<Level>_<Mode> of the recordings (default: from the recording)")
    learns.add_argument("--level", help="from the rounds of all modes of this level, on whatever mesh they were played")
    learns.add_argument("--build", type=Path, action="append", default=[],
                        help="with --level: the meshes of another build of the same points that rounds were played on")
    learns.add_argument("--jobs", type=int, default=3, help="with --level: processes")
    learns.add_argument("--navzones", type=Path, default=NAVZONES)
    learns.add_argument("--census", type=Path, default=CENSUS)
    learns.add_argument("--free", action="store_true", help="the other way round: connections the check found blocked and "
                        "bots walk along anyway are free (recordings of any mesh of the level)")
    learns.add_argument("--write", action="store_true")
    learns.add_argument("-v", "--verbose", action="store_true", help="with --free: list them")
    learns.set_defaults(handler=command_learn)

    roadss = commands.add_parser("roads", help="vehicle paths from the roads of other layouts of the level, driven by "
                                 "bots (roads.py)")
    roadss.add_argument("map", help="<Level>_<Mode>, e.g. XP3_Alborz_TankSuperiority0")
    roadss.add_argument("--refs", required=True, help="the layouts whose vehicle paths are the roads, comma separated")
    roadss.add_argument("--from", dest="start", type=_position, required=True, metavar="X,Y,Z")
    roadss.add_argument("--to", type=_position, required=True, metavar="X,Y,Z")
    roadss.add_argument("--team", type=int, required=True, help="the team whose bots drive (its combat-area)")
    roadss.add_argument("--vehicles", required=True, help="the vehicles of the team, part of the name, comma separated")
    roadss.add_argument("--objectives", help='of the paths, e.g. "base us,a"')
    roadss.add_argument("--block", action="append", metavar="X,Z,R", help="no roads within R m of X,Z (repeatable)")
    roadss.add_argument("--k", type=int, default=1, help="routes (each next one apart from the ones before)")
    roadss.add_argument("--tries", type=int, default=6)
    roadss.add_argument("--start-range", type=float, default=60.0)
    roadss.add_argument("--goal-range", type=float, default=25.0)
    roadss.add_argument("--write", action="store_true", help="add the routes as vehicle paths to the waypoint-file")
    roadss.add_argument("--server", default="http://127.0.0.1:8765", help="address of the debug-server")
    roadss.add_argument("--mapfiles", type=Path, default=MAPFILES)
    roadss.set_defaults(handler=command_roads)

    autos = commands.add_parser("autoroads", help="the vehicle paths a layout misses, planned over the roads of the other "
                                "layouts of the level and driven by bots (autoroads.py)")
    autos.add_argument("maps", nargs="*", help="<Level>_<Mode> (default: all layouts with vehicles)")
    autos.add_argument("--plan", action="store_true", help="only list what is missing (no game needed)")
    autos.add_argument("--links", action="store_true", help="only the links where roads cross (rush: of following stages) and the exits of the boats "
                       "(no game needed)")
    autos.add_argument("--shortcuts", action="store_true", help="short connections between the roads that save a long way round (needs numpy)")
    autos.add_argument("--write", action="store_true", help="add the driven roads to the waypoint-files")
    autos.add_argument("--server", default="http://127.0.0.1:8765", help="address of the debug-server")
    autos.add_argument("--mapfiles", type=Path, default=MAPFILES)
    autos.add_argument("--navzones", type=Path, default=NAVZONES)
    autos.add_argument("--census", type=Path, default=CENSUS)
    autos.set_defaults(handler=command_autoroads)

    connects = commands.add_parser("connect", help="record the paths of a level with bots: ways between the islands "
                                   "of the mesh (connect.py)")
    connects.add_argument("map", help="<Level>_<Mode>, e.g. MP_012_SquadRush0 (census and mesh done)")
    connects.add_argument("--stages", action="store_true",
                          help="rush: the bots play to the next stage where a way leaves the combat-area, then on")
    connects.add_argument("--rounds", type=int, default=12, help="at most this many rounds of joins")
    connects.add_argument("--max-gap", type=float, default=400.0, help="no way between islands farther apart (m)")
    connects.add_argument("--no-second", action="store_true", help="no second way between following objectives")
    connects.add_argument("--dry-run", action="store_true", help="plan and walk, don't write")
    connects.add_argument("--server", default="http://127.0.0.1:8765", help="address of the debug-server")
    connects.add_argument("--mapfiles", type=Path, default=MAPFILES)
    connects.add_argument("--navzones", type=Path, default=NAVZONES)
    connects.add_argument("--census", type=Path, default=CENSUS)
    connects.add_argument("--db", type=Path, default=MAPFILES.parent / "mod.db", help="mod.db the cut writes into")
    connects.set_defaults(handler=command_connect)

    lints = commands.add_parser("lint", help="offline checks of the routes over mesh and paths (no game needed)")
    records = commands.add_parser("record", help="record the missing ways of cut-off spawns with a bot (record.py)")
    records.add_argument("maps", nargs="+", help="<Level>_<Mode>, e.g. XP4_Rubble_RushLarge0")
    records.add_argument("--spawn", action="append", help="only this spawn (name of its zone, repeatable)")
    records.add_argument("--max-gap", type=float, default=120.0,
                         help="skip spawns farther from the network (metres; carriers, ships)")
    records.add_argument("--dry-run", action="store_true", help="plan and walk, don't write the paths")
    records.add_argument("--server", default="http://127.0.0.1:8765", help="address of the debug-server")
    records.add_argument("--navzones", type=Path, default=NAVZONES)
    records.add_argument("--mapfiles", type=Path, default=MAPFILES)
    records.add_argument("--census", type=Path, default=CENSUS, help="the censuses (combat-areas)")
    records.set_defaults(handler=command_record)

    traces = commands.add_parser("trace", help="trace one way with a bot: a stretch of a path again, or a new foot or vehicle path")
    traces.add_argument("map", help="<Level>_<Mode>, e.g. XP4_Parl_RushLarge0")
    traces.add_argument("--replace", metavar="PATH:A-B", help="the waypoints between A and B of the path, new (walked or "
                        "driven from A to B, B < A: against the path)")
    traces.add_argument("--from", dest="start", type=_position, metavar="X,Y,Z",
                        help="a new path from here (on foot; with --vehicle a vehicle path)...")
    traces.add_argument("--to", type=_position, metavar="X,Y,Z",
                        help="...to here (a waypoint there: linked); without: to the mesh off the island of --from")
    traces.add_argument("--margin", type=float, default=record.MARGIN,
                        help="how far the way may go round, beyond the box around start and goal (metres)")
    traces.add_argument("--navzones", type=Path, default=NAVZONES)
    traces.add_argument("--vehicle", help="driven in a vehicle of the level (part of its name, or its instance id); "
                        "with --from: a new vehicle path (land), linked at both ends where they are waypoints")
    traces.add_argument("--via", type=_position, action="append", metavar="X,Y,Z",
                        help="through this point (repeat for more, in order): another way than the shortest")
    traces.add_argument("--profile", choices=sorted(record.PROFILES),
                        help="what the way is planned for (default: vehicle with --vehicle, else foot); bike: narrow")
    traces.add_argument("--test-vehicles", metavar="NAME,...",
                        help="drive the way with these vehicles as well; written only if all of them get through")
    traces.add_argument("--dry-run", action="store_true", help="plan and walk, don't write")
    traces.add_argument("--server", default="http://127.0.0.1:8765", help="address of the debug-server")
    traces.add_argument("--mapfiles", type=Path, default=MAPFILES)
    traces.set_defaults(handler=command_trace)

    lints.add_argument("maps", nargs="*", help="<Level>_<Mode> (default: all with a mesh)")
    lints.add_argument("--mapfiles", type=Path, default=MAPFILES)
    lints.add_argument("--navzones", type=Path, default=NAVZONES, help="the networks (navzones/<map>.json)")
    lints.add_argument("--info", action="store_true", help="also list the infos (split junctions)")
    lints.add_argument("--all-findings", action="store_true", help="also list the known findings (lint_known.json)")
    lints.add_argument("--todo", action="store_true",
                       help="what to trace, by level: the todos of the known findings and the tasks (lint_known.json)")
    lints.add_argument("--write-known", action="store_true",
                       help="accept all errors and warnings as they are now (writes lint_known.json)")
    lints.set_defaults(handler=command_lint)

    options = parser.parse_args()
    return options.handler(options)


if __name__ == "__main__":
    sys.exit(main())
