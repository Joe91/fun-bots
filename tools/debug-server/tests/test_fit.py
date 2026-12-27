"""The exact way through narrow places (census/fit.py), with walls made of rectangles instead of the server."""
import math
import unittest

from funbots_debug.census import fit, shared


def world(*boxes):
    """A cast() over rectangles (x1, z1, x2, z2, breakable) on a floor at height 0."""
    def hit(ray, box):
        x1, _, z1, x2, _, z2 = ray
        first, last = 0.0, 1.0
        for start, delta, low, high in ((x1, x2 - x1, box[0], box[2]), (z1, z2 - z1, box[1], box[3])):
            if abs(delta) < 1e-9:
                if not low <= start <= high:
                    return None
                continue
            a, b = sorted(((low - start) / delta, (high - start) / delta))
            first, last = max(first, a), min(last, b)
        # As in the game: nothing from the inside.
        inside = box[0] < x1 < box[2] and box[1] < z1 < box[3]
        return first if first <= last and not inside else None

    def cast(rays):
        result = []
        for ray in rays:
            if ray[0] == ray[3] and ray[2] == ray[5]:
                result.append((0.9, False))     # Down to the floor.
                continue
            found = min(((t, box[4]) for box in boxes if (t := hit(ray, box)) is not None), default=None)
            result.append((-1, False) if found is None else (found[0] * math.dist(ray[:3], ray[3:]), found[1]))
        return result
    return cast


def crossing(line, z):
    """Where the line crosses z."""
    for a, b in zip(line, line[1:]):
        if min(a[2], b[2]) <= z <= max(a[2], b[2]) and a[2] != b[2]:
            return a[0] + (b[0] - a[0]) * (z - a[2]) / (b[2] - a[2])
    return None


LINE = [[0.0, 0.0, 0.0], [0.0, 0.0, 4.0]]


class FitTest(unittest.TestCase):
    def test_through_the_middle_of_a_door(self):
        # A door of 0.7 m, its middle 0.25 m beside the line.
        cast = world((-3, 1.9, -0.1, 2.1, False), (0.6, 1.9, 3, 2.1, False))
        what, corners, before, after = fit.fit_line(LINE, cast)
        self.assertEqual(what, "better")
        line = [LINE[0], *corners, LINE[1]]
        for z in (1.9, 2.0, 2.1):
            self.assertAlmostEqual(crossing(line, z), 0.25, delta=0.08)
        self.assertLess(before, 0.15)
        self.assertGreaterEqual(after, fit.BODY - fit.CELL)

    def test_not_onto_the_other_flight_of_the_stairs(self):
        # Up along x, back down beside it: something on the way back pushes the line towards the flight above.
        line = [[0.0, 0.0, 0.0], [4.0, 2.0, 0.0], [4.0, 2.0, 1.0], [0.0, 4.0, 1.0]]
        _, corners, _, _ = fit.fit_line(line, world((1.0, 0.7, 2.0, 2.4, False)))
        if corners is not None:
            self.assertLessEqual(fit.steepest([line[0], *corners, line[-1]]), fit.steepest(line) + 0.2)

    def test_open_ground_stays(self):
        self.assertEqual(fit.fit_line(LINE, world())[:2], ("fine", None))
        self.assertEqual(fit.tight({"points": LINE, "edges": [[0, 1, 4.0, []]]}, world()), [])

    def test_breakable_stays_open(self):
        # The only way leads through a pane: neither closed nor led anywhere else.
        cast = world((-3, 1.9, -0.6, 2.1, False), (0.6, 1.9, 3, 2.1, False), (-0.6, 1.98, 0.6, 2.02, True))
        what, corners, _, _ = fit.fit_line(LINE, cast)
        self.assertNotEqual(what, "closed")
        line = [LINE[0], *(corners or []), LINE[1]]
        self.assertAlmostEqual(crossing(line, 2.0), 0.0, delta=0.3)

    def test_beside_the_frame_of_a_pane(self):
        # The pane breaks, the post in its middle stays.
        cast = world((-3, 1.9, -1.2, 2.1, False), (1.2, 1.9, 3, 2.1, False), (-1.2, 1.98, 1.2, 2.02, True))
        _, corners, _, _ = fit.fit_line(LINE, cast, [[0.0, 0.0, 2.0]])
        self.assertGreaterEqual(abs(crossing([LINE[0], *corners, LINE[1]], 2.0)), 0.4)

    def test_wall_is_reported_and_stays(self):
        what, corners, _, _ = fit.fit_line(LINE, world((-9, 1.9, 9, 2.1, False)))
        self.assertEqual((what, corners), ("closed", None))

    def test_no_jumps_drops_and_ladders(self):
        points = [[0, 0, 0], [0, 0, 4], [0, 5, 4]]
        self.assertTrue(fit.fits([0, 1, 4.0, []], points))
        self.assertFalse(fit.fits([0, 1, 4.0, [], 0, [1]], points))
        self.assertFalse(fit.fits([0, 1, 4.0, [], 0, [], 1], points))
        self.assertFalse(fit.fits([1, 2, 5.0, []], points))

    def test_apply(self):
        points = [[0.0, 0.0, 0.0, 1.0, 0, 0], [0.0, 0.0, 4.0, 1.0, 0, 0], [5.0, 0.0, 4.0, 1.0, 0, 0]]
        mesh = {"points": points, "edges": [[0, 1, 4.0, [[0.5, 0.0, 2.0]]], [1, 2, 5.0, []]], "widths": "112233"}
        lines = {fit.key_of(points[1], points[0]): ([[0.5, 0.0, 2.0]], [[0.25, 0.0, 2.5], [0.25, 0.0, 1.5]]),
                 fit.key_of(points[1], points[2]): ([[9.0, 0.0, 9.0]], []),
                 fit.key_of(points[2], points[1]): ([], None)}
        self.assertEqual(fit.apply(mesh, lines), 1)     # The other one has another line by now.
        self.assertEqual(mesh["edges"][0][3], [[0.25, 0.0, 1.5], [0.25, 0.0, 2.5]])     # Its other direction.
        self.assertEqual(mesh["widths"], "000000" + "33")
        self.assertIsNotNone(shared._digits(mesh["edges"], mesh["widths"]))
        self.assertEqual(fit.apply(mesh, lines), 0)


if __name__ == "__main__":
    unittest.main()
