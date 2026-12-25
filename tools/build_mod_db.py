#!/usr/bin/env python3
"""build_mod_db.py [FILE]: a clean mod.db from mapfiles/ and navzones/ (default: mod.db of the repository).

An existing file keeps everything else in it: settings, permissions and the traces without a file. A new one holds only
the levels, the mod makes the other tables at its first start."""
import json
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "tools" / "debug-server"))

from funbots_debug.maps import MapData, import_map  # noqa: E402


def build(db: Path, repo: Path = REPO) -> tuple[int, int]:
    """-> (levels, levels with a mesh)"""
    levels = meshes = 0
    for file in sorted((repo / "mapfiles").glob("*.map")):
        mesh = repo / "navzones" / f"{file.stem}.json"
        network = json.loads(mesh.read_text(encoding="utf-8")) if mesh.is_file() else None
        import_map(db, file.stem, MapData.load(file), network, repo / "navzones")
        levels, meshes = levels + 1, meshes + (network is not None)
    return levels, meshes


if __name__ == "__main__":
    target = Path(sys.argv[1]) if len(sys.argv) > 1 else REPO / "mod.db"
    print("%s: %d levels, %d with a mesh" % (target, *build(target)))
