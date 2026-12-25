import json
import tempfile
import unittest
from pathlib import Path

from funbots_debug.census import check, learn


def _square() -> dict:
    """Four points in a square of 10 m, all sides connected, and a stub from the third one."""
    return {
        "points": [[0, 0, 0, 5], [10, 0, 0, 5], [10, 0, 10, 5], [0, 0, 10, 5], [30, 0, 10, 5]],
        "edges": [[0, 1, 10.0, []], [1, 2, 10.0, [[10, 0, 5]]], [2, 3, 10.0, []], [0, 3, 10.0, []], [2, 4, 20.0, []]],
        "attach": [],
        "widths": "11" + "2222" + "33" + "44" + "55",
    }


def _stuck(first: int, second: int, pos: list) -> dict:
    return {"events": [{"type": "zone_stuck", "zone": "@mesh", "from": first, "to": second, "pos": pos}]}


def _walk(bot: int, *positions: list) -> list[dict]:
    return [{"frames": [{"bots": [{"id": bot, "alive": True, "pos": position}]}]} for position in positions]


class LearnTest(unittest.TestCase):
    def _judge(self, stuck: list, walked: list) -> dict:
        network, tries = _square(), learn.Tries()
        for name in ("one", "two"):
            learn.failures(stuck, network["points"], tries, name)
            learn.passes(walked, network["points"], list(tries.rounds), tries)
        return learn.judge(network, tries)

    def test_connection_bots_fail_on_is_left_out(self) -> None:
        found = self._judge([_stuck(0, 1, [4, 0, 0])] * 3, [])
        self.assertEqual([[0, 0, 0, 10, 0, 0]], [entry for entry, _ in found["blockedEdges"]])
        self.assertEqual([], found["oneWay"] + found["only"])

    def test_connection_most_get_past_stays(self) -> None:
        there = _walk(1, [4, 0, 0], [6, 0, 0], [4, 0, 0], [6, 0, 0]) * 8
        found = self._judge([_stuck(0, 1, [4, 0, 0])] * 3, there)
        self.assertEqual({"blockedEdges": [], "blockedTraces": [], "oneWay": [], "only": []}, found)

    def test_to_and_fro_over_the_middle_is_not_past(self) -> None:
        jitter = _walk(1, [3, 0, 0], [4.8, 0, 0], [5.2, 0, 0], [4.8, 0, 0], [5.2, 0, 0], [4.8, 0, 0])
        found = self._judge([_stuck(0, 1, [4.8, 0, 0])] * 3, jitter * 8)
        self.assertEqual([[6, 0, 0, 0]], [numbers for _, numbers in found["blockedEdges"]])

    def test_ledge_is_one_way(self) -> None:
        down = [message for bot in range(3) for message in _walk(bot, [6, 0, 0], [4, 0, 0])]
        found = self._judge([_stuck(0, 1, [4, 0, 0])] * 3, down)
        self.assertEqual([[10, 0, 0, 0, 0, 0]], [entry for entry, _ in found["oneWay"]])
        self.assertEqual([], found["blockedEdges"])

    def test_only_way_stays(self) -> None:
        found = self._judge([_stuck(2, 4, [20, 0, 10])] * 3, [])
        self.assertEqual([[10, 0, 10, 30, 0, 10]], [entry for entry, _ in found["only"]])
        self.assertEqual([], found["blockedEdges"])

    def test_never_passed_goes_for_any_way_round(self) -> None:
        network = _square()
        for edge in network["edges"]:
            if edge[:2] == [2, 3]:
                edge[2] = 500.0
        for walked, key in (([], "blockedEdges"), (_walk(9, [4, 0, 0], [6, 0, 0]), "only")):
            tries = learn.Tries()
            for name in ("one", "two", "three", "four"):
                learn.failures([_stuck(0, 1, [4, 0, 0])], network["points"], tries, name)
            learn.passes(walked, network["points"], [(0, 1)], tries)
            found = learn.judge(network, tries)
            self.assertEqual([[0, 0, 0, 10, 0, 0]], [entry for entry, _ in found[key]], key)

    def test_on_the_way_to_the_first_point(self) -> None:
        # No connection yet (from = to): the one the bot stands on.
        network, tries = _square(), learn.Tries()
        self.assertEqual([(0, 1), (1, 2)], learn.failures([_stuck(1, 1, [6, 0, 0.5]), _stuck(1, 1, [10, 0, 4]),
                                                           _stuck(1, 1, [6, 0, 6])],
                                                          network["points"], tries, "one", network["edges"]))
        self.assertEqual(1, tries.fails[0, 1])
        self.assertEqual(1, tries.fails[2, 1])

    def test_barrier_takes_all_connections_over_it(self) -> None:
        # Three ways over the line z = 5, bots stuck on the outer two, too seldom for each alone; a way around at x = 40.
        points = [[x, 0, z, 5] for x in (0, 3, 6, 40) for z in (0, 10)]
        edges = [[a, a + 1, 10.0, []] for a in (0, 2, 4, 6)]
        edges += [[a, a + 2, 5.0, []] for a in range(6)]
        network = {"points": points, "edges": edges, "attach": []}
        stuck = [_stuck(0, 1, [0, 0, 4.5]), _stuck(4, 5, [6, 0, 4.5])]
        jitter = _walk(7, [3, 0, 4.2], [3, 0, 4.7], [3, 0, 4.2])
        for walked, left_out in ((jitter, 3), (_walk(8, [3, 0, 2], [3, 0, 4], [3, 0, 6], [3, 0, 8]), 0)):
            tries = learn.Tries()
            for name in ("one", "two"):
                learn.failures(stuck, points, tries, name)
            learn.find_barriers(tries)
            self.assertEqual(1, len(tries.barriers))
            learn.cross_barriers(walked, tries)
            self.assertEqual(left_out, len(learn.judge(network, tries)["blockedEdges"]))

    def test_other_mesh_crowds_and_vehicles_do_not_count(self) -> None:
        network, tries = _square(), learn.Tries()
        crowded, vehicle = _stuck(0, 1, [4, 0, 0]), _stuck(0, 1, [4, 0, 0])
        crowded["events"][0]["crowded"] = True
        vehicle["events"][0]["zone"] = "A (vehicles)"
        self.assertEqual([], learn.failures([crowded, vehicle, _stuck(0, 1, [400, 0, 0]), _stuck(0, 9, [4, 0, 0])],
                                            network["points"], tries, "one"))

    def test_patch_keeps_the_widths_of_the_others(self) -> None:
        found = {"blockedEdges": [[[10, 0, 0, 10, 0, 10], []]], "blockedTraces": [], "oneWay": [[[0, 0, 10, 10, 0, 10], []]]}
        mesh = learn.patch(_square(), found)
        self.assertEqual([[0, 1], [2, 3], [0, 3], [2, 4]], [edge[:2] for edge in mesh["edges"]])
        self.assertEqual("11334455", mesh["widths"])
        self.assertEqual([2, 3, 10.0, [], 0, [], -1], mesh["edges"][1])

    def test_walked_although_the_check_found_it_blocked(self) -> None:
        way, beside, down = [0.0, 0.0, 0.0, 6.0, 0.0, 0.0], [0.0, 0.0, 20.0, 6.0, 0.0, 20.0], [0.0, 1.0, 40.0, 6.0, 0.0, 40.0]
        walked = learn.Walked([way, beside, down])
        line = [[x, 0.0, 0.0] for x in (0.0, 2.0, 4.0, 6.0)]
        round_about = [[0.0, 0.0, 20.0], [1.0, 0.0, 22.0], [3.0, 0.0, 23.0], [5.0, 0.0, 22.0], [6.0, 0.0, 20.0]]
        one_way = [[x, 1.0 - x / 6.0, 40.0] for x in (0.0, 2.0, 4.0, 6.0)]
        for bot in range(3):
            walked.add(_walk(bot, *line, *reversed(line)) + _walk(bot + 10, *round_about) + _walk(bot + 20, *one_way), bot)
        found = walked.found()
        self.assertEqual([entry for entry, _ in found["free"]], [way, down])
        self.assertEqual([entry for entry, _ in found["oneWay"]], [down])
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder) / "overrides.json"
            self.assertEqual(learn.write("X", found, "note", file), 3)
            self.assertEqual(learn.write("X", found, "note", file), 0)
            overrides = json.loads(file.read_text(encoding="utf-8"))["maps"]
            checks = check.apply_overrides("X", {"blockedEdges": [way, beside, down]}, overrides)
            self.assertEqual(checks["blockedEdges"], [beside])
            self.assertEqual(checks["oneWay"], [down])

    def test_findings_are_added_once_and_the_build_takes_them(self) -> None:
        found = {"blockedEdges": [[[0, 0, 0, 10, 0, 0], []]], "blockedTraces": [], "oneWay": [[[0, 0, 10, 10, 0, 10], []]]}
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder) / "overrides.json"
            self.assertEqual(2, learn.write("Level", found, "Rounds.", file))
            self.assertEqual(0, learn.write("Level", found, "Rounds.", file))
            maps = json.loads(file.read_text())["maps"]
        self.assertEqual("Rounds.", maps["Level"]["why"])
        network = dict(_square(), attach=[[1, 1, 0, 1.0, [0, 0, 0]]])
        built = check.apply(network, check.apply_overrides("Level", None, maps))
        self.assertEqual([[1, 2], [2, 3], [0, 3], [2, 4]], [edge[:2] for edge in built["edges"]])
        self.assertEqual(-1, built["edges"][1][6])


if __name__ == "__main__":
    unittest.main()
