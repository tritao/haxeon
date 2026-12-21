import json
import tempfile
import tomllib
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

    def test_shared_haxe_source_uses_legacy_nullability(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(run, "vm", return_value=Path(tmp)), \
                patch.object(run.shutil, "which", return_value="cmake"), \
                patch.object(run, "sh", side_effect=run.Skip("stop before compilation")):
            for lang in ("haxeon", "haxeon-aot"):
                work = Path(tmp) / lang
                with self.assertRaisesRegex(run.Skip, "stop before compilation"):
                    run.build(lang, "binarytrees", run.PROBLEMS["binarytrees"], work)
                manifest = tomllib.loads((work / "haxeon.toml").read_text())
                self.assertEqual(manifest["nullSafety"], "off")
                self.assertEqual(manifest["compat"], ["haxe"])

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

    def test_copied_sdk(self):
        with patch.object(Path, "is_file", return_value=True), \
                patch.object(Path, "read_text", return_value='source = "/candidate"'):
            run.check_sdk(Path("/candidate"))
            with self.assertRaises(ValueError):
                run.check_sdk(Path("/baseline"))

    def test_compare_checkout(self):
        baseline = Path("other")
        expected = (run.HERE / "binarytrees/10_out").read_bytes()
        with patch.object(run, "build", return_value=([], None)) as build, \
                patch.object(run, "run_once", return_value=(expected, 1, 2)):
            rows = run.measure("binarytrees", run.LANGS, Path("."), 0, 1, False, baseline)
        self.assertEqual([r["lang"] for r in rows], run.LANGS + ["base-haxeon", "base-haxeon-aot"])
        self.assertEqual([c.args[-1] for c in build.call_args_list], [run.ROOT]*5 + [baseline]*2)
        self.assertEqual(len({c.args[3] for c in build.call_args_list}), 7)
        self.assertTrue(all(r["times"] == [1] for r in rows))


class ReportTest(unittest.TestCase):
    def test_advisory_delta_and_required_rows(self):
        import io
        import report
        build = dict(revision="abc", vm_revision="def")
        data = dict(**build, runs=1, size=0, pinned_cpu=0, load_before=0, load_after=0, cpus=4,
                    results=[dict(problem=p, lang=l, status="ok", **run.summarize([(1, 2)]))
                             for p in run.PROBLEMS for l in run.LANGS])
        with patch("sys.stdout", new_callable=io.StringIO) as output:
            self.assertEqual(report.report(data), 0)
            data["baseline"] = build
            self.assertEqual(report.report(data), 1)
            data["results"].extend(dict(problem=p, lang=l, status="ok", **run.summarize([(0.5, 2)]))
                                   for p in run.PROBLEMS for l in ("base-haxeon", "base-haxeon-aot"))
            self.assertEqual(report.report(data), 0)
            self.assertIn("**+100.0%**", output.getvalue())
            data["results"][0]["status"] = "skip"
            self.assertEqual(report.report(data), 1)
