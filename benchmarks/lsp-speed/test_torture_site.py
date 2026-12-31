"""Tests of torture.py's scoring and to-site.py's --torture conversion: python3 -m unittest discover benchmarks/lsp-speed"""
import importlib.util, json, sys, tempfile, unittest
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import run as lsp
import torture

spec = importlib.util.spec_from_file_location("to_site", HERE / "to-site.py")
to_site = importlib.util.module_from_spec(spec)
spec.loader.exec_module(to_site)


def row(entry, scenarios, **summary):
    return dict(entry=entry, units=100, lines=8000, status="ok", notes="n", scenarios=scenarios,
                capabilities=dict(diagnostics="pull"), unchecked=[],
                summary=dict(torture.summarize(scenarios), **summary))


def report():
    good = {sid: dict(status="pass", errors=[]) for sid in torture.SCENARIOS}
    mixed = dict(good, s5=dict(status="n/a", reason="unsupported: no recheck", errors=[]),
                 s6=dict(status="fail", errors=["server exited: /tmp/lsp-torture-abc/zena-s6/project/a.zena\nbacktrace"]))
    return dict(
        mode="torture", date="2026-12-31", load_start=1.0, load_end=2.0, sizes=[100],
        machine=dict(cpu="cpu", cores=4, mem_gib=16.0, kernel="k"),
        config=dict(scenarios=list(torture.SCENARIOS), soak_edits=200),
        versions=dict(zena="zena 1", haxeon="haxeon 1", dart="dart 1"),
        results=[row("zena", mixed, crashes=1, rss_growth_mib=3.5),
                 row("haxeon", good, preempted_hover_p95_ms=12.5),
                 dict(entry="dart", units=100, status="skip", detail="dart not installed")])


class Summaries(unittest.TestCase):
    def test_not_applicable_is_neither_pass_nor_fail(self):
        scenarios = dict(s1=dict(status="pass"), s2=dict(status="fail"), s5=dict(status="n/a"))
        self.assertEqual(torture.summarize(scenarios), dict(passed=1, failed=1, total=2, not_applicable=1))

    def test_gates(self):
        servers = {s.name: s for s in lsp.SERVERS}
        self.assertIsNotNone(torture.unsupported_reason(servers["zena"], "s5"))
        self.assertIsNone(torture.unsupported_reason(servers["zena"], "s6"))
        self.assertIsNone(torture.unsupported_reason(servers["tsrs"], "s5"))
        self.assertEqual(torture.unchecked_features(servers["tsrs"]), [])
        self.assertTrue(torture.unchecked_features(servers["zena"]))


class TortureData(unittest.TestCase):
    def test_rows(self):
        data = to_site.torture_data(report(), "machine", note="loaded")
        self.assertEqual([r["entry"] for r in data["rows"]], ["haxeon", "zena"])
        self.assertEqual(data["versions"], dict(zena="zena 1", haxeon="haxeon 1"))
        self.assertEqual((data["label"], data["note"], data["sizes"], data["load"]), ("machine", "loaded", [100], [1.0, 2.0]))
        haxeon, zena = data["rows"]
        self.assertEqual((haxeon["passed"], haxeon["total"], haxeon["preempted_hover_p95_ms"]), (6, 6, 12.5))
        self.assertEqual((zena["passed"], zena["total"], zena["not_applicable"], zena["crashes"]), (4, 5, 1, 1))
        self.assertEqual(zena["rss_growth_mib"], 3.5)
        self.assertEqual(zena["scenarios"]["s5"], dict(status="n/a", reason="unsupported: no recheck"))
        self.assertEqual(zena["scenarios"]["s6"], dict(status="fail", reason="server exited: a.zena"))

    def test_cli(self):
        with tempfile.TemporaryDirectory() as tmp:
            source, out = Path(tmp) / "run.json", Path(tmp) / "out.json"
            source.write_text(json.dumps(report()))
            with redirect_stdout(StringIO()):
                to_site.main([str(source), "--torture", "--label", "m", "--out", str(out)])
            self.assertEqual(len(json.loads(out.read_text())["rows"]), 2)
            with redirect_stderr(StringIO()), self.assertRaises(SystemExit):
                to_site.main([str(source), "--label", "m", "--out", str(out)])


if __name__ == "__main__":
    unittest.main()
