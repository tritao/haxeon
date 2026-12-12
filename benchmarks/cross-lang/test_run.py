import unittest
from pathlib import Path
from unittest.mock import patch

import run


class RunnerTest(unittest.TestCase):
    def measure(self, outputs, runs=2):
        langs = ["haxeon", "dart"]
        calls = []

        def execute(cmd, args, env):
            if args == "10":
                return (run.HERE / "binarytrees/10_out").read_bytes(), 0, 0
            calls.append(cmd)
            return next(outputs), len(calls), 10 * len(calls)

        with patch.object(run, "build", side_effect=lambda lang, *_: (lang, None)), \
                patch.object(run, "run_once", side_effect=execute):
            rows = run.measure("binarytrees", langs, Path("."), 0, runs, False)
        return calls, rows

    def test_rounds(self):
        calls, rows = self.measure(iter([b"abc", b"abc\n"] * 3))
        self.assertEqual(calls, ["haxeon", "dart", "haxeon", "dart", "dart", "haxeon"])
        self.assertEqual(rows[0]["times"], [3, 6])
        self.assertEqual(rows[0]["median"], 4.5)
        self.assertEqual(rows[0]["mad"], 1.5)
        self.assertEqual(rows[0]["rss_mib"], 60)
        self.assertEqual(rows[0]["output_sha256"], rows[1]["output_sha256"])

    def test_disagreement(self):
        for index in (0, 4):
            outputs = [b"abc"] * 6
            outputs[index] = b"wrong"
            _, rows = self.measure(iter(outputs))
            for row in rows:
                self.assertEqual(row["status"], "fail")
                self.assertNotIn("median", row)

    def test_missing_and_failed_builds(self):
        with patch.object(run, "build", side_effect=[run.Skip("missing"), RuntimeError("failed")]):
            rows = run.measure("binarytrees", ["dart", "haxeon"], Path("."), 0, 1, False)
        self.assertEqual([row["status"] for row in rows], ["skip", "build-fail"])

    def test_nearest_rank(self):
        self.assertEqual(run.summarize([(i, 1) for i in range(20, 0, -1)])["p95"], 19)
