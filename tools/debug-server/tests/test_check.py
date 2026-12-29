"""python -m unittest discover -s tests (from tools/debug-server)"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from funbots_debug.census import check, navzones  # noqa: E402


def _network():
    # A row of four points, a junction at the first one. Point 3 hangs on point 2 only.
    points = [[0.0, 0.0, 0.0, 2.0, 0, 0], [5.0, 0.0, 0.0, 2.0, 0, 0], [10.0, 0.0, 0.0, 2.0, 0, 0],
              [15.0, 0.0, 0.0, 2.0, 0, 0]]
    edges = [[0, 1, 5.0, []], [1, 2, 5.0, []], [2, 3, 5.0, []]]
    attach = [[1, 1, 0, 0.5, [0.0, 0.0, 0.0], []]]
    return {"points": points, "edges": edges, "attach": attach, "stats": {}}


class CheckTest(unittest.TestCase):
    def test_blocked_with_moved_corners_is_filed_apart(self):
        # A connection whose corners the builder moved (navzones._center_corners) and the rays found blocked: the next
        # cut gives it the corners of the census again instead of leaving it out.
        from funbots_debug.census import check
        networks = {"points": [[0.0, 0.0, 0.0, 2, 0, 0], [5.0, 0.0, 0.0, 2, 0, 0], [5.0, 0.0, 5.0, 2, 0, 0]],
                    "edges": [[0, 1, 5.0, []], [1, 2, 5.0, []]], "attach": [],
                    "centered": [[0.0, 0.0, 0.0, 5.0, 0.0, 0.0]]}
        rays, meaning = check.rays(networks)
        hits = [2.0 if what[0] == "edge" else (check.GROUND_ABOVE if what[0] == "ground" else -1) for what in meaning]
        found = check.evaluate(networks, hits, meaning)
        self.assertEqual(found["blockedCentered"], [[0.0, 0.0, 0.0, 5.0, 0.0, 0.0]])
        self.assertEqual(found["blockedEdges"], [[5.0, 0.0, 0.0, 5.0, 0.0, 5.0]])

    def test_a_block_has_to_hold_in_both_passes(self):
        from funbots_debug.census import check
        first = {"version": 1, "blockedEdges": [[0, 0, 0, 5, 0, 0], [5, 0, 0, 10, 0, 0]], "blockedTraces": [],
                 "blockedJunctions": [[1, 0, 1, 2, 0, 2]], "lowPoints": [[3, 0, 3]], "insidePoints": []}
        second = {"version": 1, "blockedEdges": [[5, 0, 0, 10, 0, 0], [10, 0, 0, 15, 0, 0]], "blockedTraces": [],
                  "blockedJunctions": [], "lowPoints": [[3, 0, 3]], "insidePoints": [[4, 0, 4]]}
        held = check.both(first, second)
        self.assertEqual(held["blockedEdges"], [[5, 0, 0, 10, 0, 0]])
        self.assertEqual(held["blockedJunctions"], [])
        self.assertEqual(held["lowPoints"], [[3, 0, 3]])
        self.assertEqual(held["insidePoints"], [])

    def test_blocked_connection_drops_what_lies_behind_it(self):
        result = check.apply(_network(), {"blockedEdges": [[5.0, 0.0, 0.0, 10.0, 0.0, 0.0]]})
        self.assertEqual([point[0] for point in result["points"]], [0.0, 5.0])
        self.assertEqual([edge[:2] for edge in result["edges"]], [[0, 1]])
        self.assertEqual(result["stats"]["checkRemovedPoints"], 2)

    def test_point_inside_of_a_solid_is_left_out(self):
        result = check.apply(_network(), {"insidePoints": [[10.1, 0.0, 0.0]]})
        self.assertEqual([point[0] for point in result["points"]], [0.0, 5.0])

    def test_evaluate_finds_inside_points(self):
        network = _network()
        rays, meaning = check.rays(network)
        hits = []
        for what in meaning:
            # Point 3: seen from outside in every direction, nothing from inside. Connection 0 blocked.
            hit = (what[0] == "back" and what[1] == 3) or (what[0] == "edge" and what[1] == 0 and what[4] == 0) \
                or (what[0] == "edge" and what[1] == 1 and what[3] == 0)
            if what[0] == "ground":
                hits.append(check.GROUND_ABOVE)  # flat ground below the connections
            else:
                hits.append(0.5 if hit else -1)
        found = check.evaluate(network, hits, meaning)
        self.assertEqual(found["insidePoints"], [[15.0, 0.0, 0.0]])
        self.assertEqual(found["blockedEdges"], [[0.0, 0.0, 0.0, 5.0, 0.0, 0.0]])
        self.assertEqual(len(rays), len(meaning))

    def test_ledge_blocks_a_connection(self):
        network = _network()
        rays, meaning = check.rays(network)
        # Connection 2: the ground drops 1.5 m in its middle.
        hits = [(check.GROUND_ABOVE + (1.5 if what[1] == 2 and what[3] > 5 else 0.0)) if what[0] == "ground" else -1
                for what in meaning]
        found = check.evaluate(network, hits, meaning)
        self.assertEqual(found["blockedEdges"], [[10.0, 0.0, 0.0, 15.0, 0.0, 0.0]])

    def test_connection_along_waypoints_stays(self):
        network = _network()
        network["edges"][1].append(1)
        rays, meaning = check.rays(network)
        self.assertNotIn(1, {what[1] for what in meaning if what[0] == "edge"})
        result = check.apply(network, {"blockedEdges": [[5.0, 0.0, 0.0, 10.0, 0.0, 0.0]]})
        self.assertEqual(len(result["points"]), 4)

    def test_blocked_junction_is_dropped(self):
        network = _network()
        # A second junction from point 3 to a waypoint behind a wall.
        network["attach"].append([2, 1, 3, 3.0, [15.0, 0.0, 3.0], []])
        rays, meaning = check.rays(network)
        hits = [check.GROUND_ABOVE if what[0] == "ground" else (0.5 if what[0] == "junction" and what[1] == 1 else -1)
                for what in meaning]
        found = check.evaluate(network, hits, meaning)
        self.assertEqual(found["blockedJunctions"], [[15.0, 0.0, 0.0, 15.0, 0.0, 3.0]])
        result = check.apply(network, found)
        self.assertEqual([entry[0] for entry in result["attach"]], [1])

    def test_junctions_only(self):
        network = _network()
        rays, meaning = check.rays(network, junctions_only=True)
        self.assertTrue(meaning)
        self.assertEqual({what[0] for what in meaning}, {"junction"})
        found = check.evaluate(network, [0.5] * len(meaning), meaning)
        self.assertEqual(found["blockedJunctions"], [[0.0, 0.0, 0.0, 0.0, 0.0, 0.0]])
        self.assertEqual(found["blockedEdges"], [])

    def test_hit_on_a_parked_vehicle_does_not_block(self):
        network = _network()
        network["attach"].append([2, 1, 3, 3.0, [15.0, 0.0, 3.0], []])
        rays, meaning = check.rays(network, junctions_only=True)
        # All junction rays hit 1 m after their start.
        hits = [1.0] * len(meaning)
        blocked = check.evaluate(network, hits, meaning)["blockedJunctions"]
        self.assertEqual(len(blocked), 2)
        # A car next to the second junction (15, 0, 1): only the first one stays blocked; a TOW there counts.
        car = check.vehicles_of({"vehicles": [{"pos": [15.0, 0.0, 1.5], "type": 3}]})
        self.assertEqual(check.evaluate(network, hits, meaning, rays, car)["blockedJunctions"],
                         [[0.0, 0.0, 0.0, 0.0, 0.0, 0.0]])
        tow = check.vehicles_of({"vehicles": [{"pos": [15.0, 0.0, 1.5], "type": 9}]})
        self.assertEqual(len(check.evaluate(network, hits, meaning, rays, tow)["blockedJunctions"]), 2)

    def test_loose_end_not_attached_where_the_checks_found_it_blocked(self):
        # A loose end 1 m beside point 3; the way from point 3 is blocked: the next closest point (2) instead. With 10
        # points in one part (navzones.MIN_PART).
        points = [[float(index * 5), 0.0, 0.0, 2.0, 0, 0] for index in range(10)]
        edges = [[index, index + 1, 5.0, []] for index in range(9)]
        network = {"points": points, "edges": edges, "attach": [], "stats": {}}
        loose = [[7, 1, [15.0, 0.0, 1.0]]]
        self.assertEqual(navzones._attach_loose(network, loose)["attach"][0][2], 3)
        checks = {"blockedJunctions": [[15.0, 0.0, 0.0, 15.0, 0.0, 1.0]]}
        self.assertEqual(navzones._attach_loose(network, loose, checks)["attach"][0][2], 2)

    def test_loose_end_attached_further_along_the_path(self):
        # The end 12 m beside the mesh (in a house), the path 4 m on 3 m beside it (out of the window): the junction there.
        points = [[float(index * 5), 0.0, 0.0, 2.0, 0, 0] for index in range(10)]
        edges = [[index, index + 1, 5.0, []] for index in range(9)]
        network = {"points": points, "edges": edges, "attach": [], "stats": {}}
        loose = [[7, 1, [15.0, 0.0, 12.0], [[2, [15.0, 0.0, 3.0], 4.0], [3, [20.0, 0.0, 1.5], 11.8]]]]
        self.assertEqual(navzones._attach_loose(network, loose)["attach"][0][:3], [7, 2, 3])
        # The way from there blocked: the next waypoint.
        checks = {"blockedJunctions": [[15.0, 0.0, 0.0, 15.0, 0.0, 3.0]]}
        self.assertEqual(navzones._attach_loose(network, loose, checks)["attach"][0][:3], [7, 3, 4])
        # The waypoint 4 m on is on a sill 1.5 m above the mesh: the next one.
        loose = [[7, 1, [15.0, 0.0, 12.0], [[2, [15.0, 1.5, 3.0], 4.0], [3, [20.0, 0.0, 1.5], 11.8]]]]
        self.assertEqual(navzones._attach_loose(network, loose)["attach"][0][:3], [7, 3, 4])
        # Close to the end itself: the end.
        loose = [[7, 1, [15.0, 0.0, 1.0], [[2, [15.0, 0.0, 0.5], 4.0]]]]
        self.assertEqual(navzones._attach_loose(network, loose)["attach"][0][:3], [7, 1, 3])


    def test_drop(self):
        # Stairs (35 degrees): no drop. Off a deck 4 m down over 1.5 m: one way down, in the order of the waypoints.
        stairs = [[0, 0, 0], [1, 0.7, 0], [2, 1.4, 0], [3, 2.1, 0]]
        self.assertEqual(navzones._drop(stairs), 0)
        deck = [[0, 7, 0], [1, 7, 0], [2.5, 3, 0], [4, 3, 0]]
        self.assertEqual(navzones._drop(deck), 1)
        self.assertEqual(navzones._drop(deck[::-1]), -1)
        self.assertIsNone(navzones._drop(deck + [[5.5, 7, 0]]))

class VehicleSpawnsTest(unittest.TestCase):
    def test_vehicle_spawns_of_the_census(self):
        # The vehicles stand on their spawns while the check runs, also before the state knows them; the stationary
        # weapons stay walls, the aircraft count farther.
        from funbots_debug.census import check
        census = {"entities": {"vehicleSpawns": [
            {"pos": [1.0, 2.0, 3.0], "blueprint": "Vehicles/9K22_Tunguska_M/9K22_Tunguska_M"},
            {"pos": [4.0, 5.0, 6.0], "blueprint": "Vehicles/TOW2/TOW2"},
            {"pos": [7.0, 8.0, 9.0], "blueprint": "Vehicles/AH1Z/AH1Z"}]}}
        self.assertEqual(check.vehicle_spawns_of(census),
                         [([1.0, 2.0, 3.0], check.VEHICLE_REACH), ([7.0, 8.0, 9.0], check.AIRCRAFT_REACH)])
        self.assertEqual(check.vehicle_spawns_of({}), [])


class OverridesTest(unittest.TestCase):
    def test_overrides_add_and_remove(self):
        # Set by hand: a junction the rays found blocked is free, a connection they found free is blocked.
        overrides = {"L": {"remove": {"blockedJunctions": [[0, 0, 0, 5, 0, 0]]},
                           "add": {"blockedEdges": [[1, 0, 1, 2, 0, 2]]}}}
        checks = {"version": 1, "blockedEdges": [], "blockedJunctions": [[0.1, 0, 0, 5, 0, 0], [3, 0, 3, 4, 0, 4]]}
        result = check.apply_overrides("L", checks, overrides)
        self.assertEqual(result["blockedJunctions"], [[3, 0, 3, 4, 0, 4]])
        self.assertEqual(result["blockedEdges"], [[1, 0, 1, 2, 0, 2]])
        # Applied twice: nothing more; another level and no checks yet.
        self.assertEqual(check.apply_overrides("L", result, overrides), result)
        self.assertIs(check.apply_overrides("M", checks, overrides), checks)
        self.assertEqual(check.apply_overrides("L", None, overrides)["blockedEdges"], [[1, 0, 1, 2, 0, 2]])

    def test_tracked_overrides_file(self):
        maps = __import__("json").loads(check.OVERRIDES.read_text(encoding="utf-8"))["maps"]
        for name, entry in maps.items():
            for part in ("add", "remove"):
                for key, entries in (entry.get(part) or {}).items():
                    self.assertIn(key, (*check.FINDINGS, "obstacles", "frames"), name)
                    self.assertTrue(all(len(found) in (3, 6) for found in entries), name)



class TrapTest(unittest.TestCase):
    def _ways(self, points: list, way: int, attach: list) -> list:
        """Four points in a row, the way between the last two only one way."""
        edges = [[0, 1, 5.0, []], [1, 2, 5.0, []], [2, 3, 5.0, [], 0, [], way]]
        return [edge[6:] for edge in check.open_traps(points, edges, attach, {2})]

    def test_nobody_walks_into_a_trap(self):
        flat = [[5.0 * x, 0.0, 0.0] for x in range(4)]
        pit = flat[:3] + [[15.0, -3.0, 0.0]]
        self.assertEqual(self._ways(flat, 1, []), [[], [], [0]])        # In, never out: both ways.
        self.assertEqual(self._ways(pit, 1, []), [[], []])              # Nobody climbs 3 m: left out.
        self.assertEqual(self._ways(flat, -1, []), [[], [], [-1]])      # Only out, down a ledge.
        path = [[7, 1, 3, 0.0], [7, 9, 0, 0.0]]                         # A path leads back.
        self.assertEqual(self._ways(pit, 1, path), [[], [], [1]])


if __name__ == "__main__":
    unittest.main()
