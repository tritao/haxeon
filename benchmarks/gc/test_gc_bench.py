import importlib.util
import tempfile
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location("gc_bench", Path(__file__).with_name("run.py"))
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)


class BenchmarkTest(unittest.TestCase):
    def timeline(self, events):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "trace"
            path.write_text("# hashlink gc timeline clock=steady frequency=1000000\n" + events)
            return bench.pauses(path)

    def test_intervals(self):
        self.assertEqual(self.timeline("S 250 0 0\ns 1750 0 0\nS 2000 0 0\ns 3000 0 0\n"), [1.5, 1.0])

    def test_missing_or_unpaired_intervals(self):
        for events in ("S 1\n", "s 1\n", "S 1\nS 2\ns 3\n", "S 2\ns 1\n"):
            with self.assertRaises(ValueError):
                self.timeline(events)

    def test_checksums(self):
        self.assertEqual([bench.expected(c) for c in bench.CASES[:-1]],
                         [139095026, 205941746, 272788466, 272788466, 147450866])
