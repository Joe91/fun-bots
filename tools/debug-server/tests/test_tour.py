"""python -m unittest discover -s tests (from tools/debug-server)"""

from __future__ import annotations

import random
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from funbots_debug.census import learn, tour  # noqa: E402

# A square with a diagonal: 0-1-2-3-0, 0-2.
POINTS = [[0, 0, 0], [10, 0, 0], [10, 0, 10], [0, 0, 10]]
EDGES = [[0, 1, 10.0], [1, 2, 10.0], [2, 3, 10.0], [0, 3, 10.0], [0, 2, 14.1]]


class TourTest(unittest.TestCase):
    def ways(self, never=frozenset()):
        length = {(a, b): size for a, b, size in EDGES}
        found = tour.pieces(tour.circuits(EDGES, random.Random(1)), length, 25.0, never)
        return sorted((a, b) for piece in found for a, b in zip(piece, piece[1:]))

    def test_every_connection_once_in_each_direction(self):
        self.assertEqual(self.ways(), sorted([(a, b) for a, b, _ in EDGES] + [(b, a) for a, b, _ in EDGES]))

    def test_not_against_a_jump_down(self):
        self.assertNotIn((2, 0), self.ways({(2, 0)}))
        self.assertEqual(len(self.ways({(2, 0)})), 9)

    def test_learn_from_walks(self):
        # Another mode has the same points with other numbers.
        network = {"points": POINTS[::-1], "edges": [[3 - a, 3 - b, size] for a, b, size in EDGES]}
        runs = [{"walks": [[0, 1, 3, 0], [1, 0, 3, 0], [2, 3, 3, 0]],
                 "failed": [[0, 2, "stuck", 1, 5], [2, 0, "stuck", 1, 9], [3, 2, "stuck", 1, 9], [1, 0, "crowded", 1, 9]]}] * 3
        found = learn.judge(network, tour.tries({"points": POINTS}, runs, network))
        self.assertEqual([entry for entry, _ in found["blockedEdges"]], [POINTS[2] + POINTS[0]])
        self.assertEqual([entry for entry, _ in found["oneWay"]], [POINTS[2] + POINTS[3]])

    def test_suspects(self):
        class Server:
            def request(self, _url, body, _timeout):
                # A post at (5, 0, -0.2), beside the way from 0 to 1.
                return {"result": {"hits": [5.0 if ray[2] == ray[5] == -0.2 else -1 for ray in body["args"]["rays"]]}}
        mesh = {"points": POINTS, "edges": EDGES}
        self.assertEqual(tour.suspects(Server(), mesh), [[0, 1], [1, 0]])
        down = [[0, 1, 10.0, [], 0, [], 1], *EDGES[1:]]
        self.assertEqual(tour.suspects(Server(), {"points": POINTS, "edges": down}), [[0, 1]])

    def test_what_stands_in_the_way(self):
        def fail(a, b, spots, up=0.0):
            return [a, b, "stuck", 1, 5, [5, 0, 0], [10, up, 0], spots]
        mesh = {"points": POINTS, "edges": EDGES}
        runs = [{"failed": [fail(0, 1, [[5.4, 0.8, 0.1, 0]]), fail(1, 2, [[5.4, 0.8, 0.1, 1]]), fail(2, 3, [[7, 1, 7, 0]], 2.0)]}] * 3
        breakable, solid, frames = tour.causes(mesh, runs, [])
        self.assertEqual((breakable, solid, frames), ({(1, 2)}, [[[5.4, 0, 0.1], [3]]], []))
        runs = [{"failed": [fail(1, 2, [[5.4, 0.8, 0.1, 2], [5.4, 0.8, 0.5, 1]])]}] * 2
        self.assertEqual(tour.causes(mesh, runs, []), ({(1, 2)}, [], [[[5.4, 0, 0.1], [2]]]))
        runs = [{"failed": [fail(0, 1, [[5.4, 0.8, 0.1, 0]])]}] * 3
        self.assertEqual(tour.causes(mesh, runs, [[5.5, 0, 0.1]])[1], [])
        self.assertEqual(tour.causes(mesh, runs[:1], [])[1], [])

    def test_dead_end_behind_a_wall(self):
        network = {"points": POINTS + [[20, 0, 0]], "edges": EDGES + [[1, 4, 10.0]]}
        stay = [POINTS[1] + [20, 0, 0], [6, 0, 6, 0]]
        self.assertEqual(tour.dead_ends(network, [stay]), [stay])
        self.assertEqual(tour.dead_ends(network, [[stay[0], [6, 0, 0, 6]]]), [])
        # There is another way: not a dead end.
        self.assertEqual(tour.dead_ends(network, [[POINTS[0] + POINTS[1], [6, 0, 6, 0]]]), [])


class WalkedWaysTest(unittest.TestCase):
    MESH = {"points": [[0.0, 0.0, 0.0, 1], [5.0, 0.0, 0.0, 1], [10.0, 0.0, 0.0, 1]], "edges": [[0, 1, 5.0, []], [1, 2, 5.0, []]]}
    WALKS = [[0, 1, 1.0], [1, 0, 1.0], [1, 2, 1.0], [2, 1, 1.0]]

    def test_walked_past_an_obstacle(self):
        runs = [{"walks": self.WALKS, "failed": []}] * 3
        self.assertEqual(tour.walked_ways(self.MESH, runs, [[2.5, 0.0, 0.4]], []), [[[0.0, 0.0, 0.0], [5.0, 0.0, 0.0]]])
        # Away from every obstacle the ground stays, nothing to remember.
        self.assertEqual(tour.walked_ways(self.MESH, runs, [[2.5, 0.0, 3.0]], []), [])

    def test_failed_once_is_forgotten(self):
        known = [[[0.0, 0.0, 0.0], [5.0, 0.0, 0.0]], [[7.0, 0.0, 7.0], [9.0, 0.0, 9.0]]]
        runs = [{"walks": self.WALKS, "failed": []}, {"walks": self.WALKS[1:], "failed": [[0, 1, "stuck"]]}]
        self.assertEqual(tour.walked_ways(self.MESH, runs, [[2.5, 0.0, 0.4]], known), [known[1]])


if __name__ == "__main__":
    unittest.main()
