import io
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))  # when run from another directory

import report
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
            for lang in ("haxeon", "haxeon-jit", "haxeon-aot"):
                work = Path(tmp) / lang
                with self.assertRaisesRegex(run.Skip, "stop before compilation"):
                    run.build(lang, "binarytrees", run.PROBLEMS["binarytrees"], work)
                manifest = tomllib.loads((work / "haxeon.toml").read_text())
                self.assertEqual(manifest["nullSafety"], "off")
                self.assertEqual(manifest["compat"], ["haxe"])

    def commands(self, lang, problem="nbody"):
        """The build commands of a target, its run command and its work directory's files, with every tool present."""
        commands = []

        def execute(cmd, cwd, env=None):
            commands.append([str(part) for part in cmd])
            if "gen/app.c" in cmd:
                (cwd / "gen").mkdir()
                (cwd / "gen/app.c").write_text("\ufeff\tr8 = ((vbyte**)(r6 + 1))[r14];\n", encoding="utf-8")
            if lang == "haxeon-aot":
                system = {"darwin": "macos", "win32": "windows"}.get(run.sys.platform, run.sys.platform)
                exe = cwd / "build" / system / "bin" / ("bench.exe" if run.os.name == "nt" else "bench")
                exe.parent.mkdir(parents=True)
                exe.touch()

        with tempfile.TemporaryDirectory() as tmp, patch.object(run, "vm", return_value=Path(tmp)), \
                patch.object(run, "HAXE", Path(tmp)), patch.object(run, "find", side_effect=lambda _, name: name), \
                patch.object(run.shutil, "which", side_effect=lambda name: name), \
                patch.object(run, "sh", side_effect=execute):
            work = Path(tmp) / "work"
            cmd, _ = run.build(lang, problem, run.PROBLEMS[problem], work)
            files = {str(f.relative_to(work)): f.read_text() for f in work.rglob("*") if f.is_file()}
        return commands, [part.replace(str(work), "WORK") for part in cmd], files

    def test_targets(self):
        self.assertEqual(run.LANGS, ["haxeon-aot", "haxe-hlc", "csharp-aot", "dart-aot",
                                     "haxeon-jit", "haxeon", "haxe-hl", "csharp", "dart-jit"])
        self.assertEqual(set(run.TITLES), set(run.LANGS))
        for lang in run.LANGS:
            for spec in run.PROBLEMS.values():
                self.assertTrue(run.source_name(lang, spec).endswith(
                    {"h": ".hx", "c": ".cs", "d": ".dart"}[lang[0]]), lang)
        with self.assertRaises(ValueError):
            run.build("rust", "nbody", run.PROBLEMS["nbody"], Path("."))

    def test_aliases(self):
        self.assertEqual(run.canonical(["dart", "haxeon", "haxeon-dev", "dart-aot"]), ["dart-aot", "haxeon"])

    def test_haxeon_builds(self):
        for lang, options in [("haxeon", []), ("haxeon-jit", ["--compiler-only", "--build-mode", "release"]),
                              ("haxeon-aot", ["--build-mode", "release"])]:
            commands, cmd, _ = self.commands(lang)
            self.assertEqual([c[2:] for c in commands], [options])
            self.assertEqual(any(part.endswith("main.hl") for part in cmd), lang != "haxeon-aot")

    def test_haxe_hlc_build(self):
        commands, cmd, files = self.commands("haxe-hlc")
        self.assertEqual([c[0] for c in commands[1:]], ["cmake", "cmake"])
        self.assertEqual(cmd, ["WORK/build/app"])
        self.assertIn("${HAXEON_C_MODULE_OPTIONS} -O2", files["CMakeLists.txt"])
        self.assertIn("r8 = hl_aptr(r6,vbyte*)[r14];", files["gen/app.c"])

    def test_haxe_hlc_flags_match_haxeon_aot(self):
        sdk = (run.ROOT / "cmake/sdk/HaxeonApp.cmake").read_text()
        self.assertIn("target_compile_options(${target} PRIVATE ${HAXEON_C_MODULE_OPTIONS})", sdk)
        self.assertIn("$<IF:$<BOOL:${C_DEVELOPMENT}>,-O0,-O2>", sdk)

    def test_unknown_array_access(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "app.c").write_text("x = ((int*)(f(r1) + 1))[r2];")
            with self.assertRaisesRegex(RuntimeError, "unrecognized array access"):
                run.port_hlc_arrays(Path(tmp))

    def test_csharp_builds(self):
        _, cmd, files = self.commands("csharp-aot")
        self.assertEqual(cmd, ["WORK/pub/app"])
        self.assertIn("<PublishAot>true</PublishAot><IlcInstructionSet>avx<", files["app.csproj"])
        _, _, files = self.commands("csharp-aot", "lru")
        self.assertNotIn("IlcInstructionSet", files["app.csproj"])
        _, cmd, files = self.commands("csharp")
        self.assertEqual(cmd, ["dotnet", "WORK/pub/app.dll"])
        self.assertNotIn("PublishAot", files["app.csproj"])

    def test_native_aot_unavailable(self):
        def attempt(lang, output=None, linker="clang"):
            with tempfile.TemporaryDirectory() as tmp, patch.object(run, "find", return_value="dotnet"), \
                    patch.object(run.shutil, "which", return_value=linker), \
                    patch.object(run, "sh", side_effect=run.BuildError(output or "")):
                run.build(lang, "lru", run.PROBLEMS["lru"], Path(tmp))
        with self.assertRaisesRegex(run.Skip, "clang or gcc"):
            attempt("csharp-aot", linker=None)
        for output in ("error : Platform linker ('clang' or 'gcc') not found in PATH.",
                       "error NU1301: Unable to load the service index" + "." * 1000):
            with self.assertRaisesRegex(run.Skip, "NativeAOT unavailable"):
                attempt("csharp-aot", output)
            with self.assertRaises(run.BuildError):
                attempt("csharp", output)
        with self.assertRaises(run.BuildError):
            attempt("csharp-aot", "Program.cs(1,1): error CS1002: ; expected")

    def test_dart_builds(self):
        commands, cmd, _ = self.commands("dart-jit")
        self.assertEqual(commands[0][1:3], ["compile", "kernel"])
        self.assertEqual(cmd, ["dart", "run", "WORK/app.dill"])
        commands, cmd, _ = self.commands("dart-aot")
        self.assertEqual(commands[0][1:3], ["compile", "exe"])
        self.assertEqual(cmd, ["WORK/app"])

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
        self.assertEqual([r["lang"] for r in rows], run.LANGS +
                         ["base-haxeon-aot", "base-haxeon-jit", "base-haxeon"])
        self.assertEqual([c.args[-1] for c in build.call_args_list], [run.ROOT]*9 + [baseline]*3)
        self.assertEqual(len({c.args[3] for c in build.call_args_list}), 12)
        self.assertTrue(all(r["times"] == [1] for r in rows))


class ReportTest(unittest.TestCase):
    build = dict(revision="abc", vm_revision="def")

    def data(self, targets, seconds=1, **extra):
        return dict(**self.build, runs=1, size=0, pinned_cpu=0, load_before=0, load_after=0, cpus=4,
                    results=self.rows(targets, seconds), **extra)

    def rows(self, langs, seconds):
        return [dict(problem=p, lang=l, status="ok", **run.summarize([(seconds, 2)]))
                for p in run.PROBLEMS for l in langs]

    def render(self, data):
        with patch("sys.stdout", new_callable=io.StringIO) as output:
            return report.report(data), output.getvalue()

    def test_grouped_tables(self):
        status, text = self.render(self.data(run.LANGS))
        self.assertEqual(status, 0)
        self.assertIn("### AOT vs. AOT (Release)\n\n"
                      "| Problem | Haxeon AOT | Haxe HL/C | C# NativeAOT | Dart AOT |\n"
                      "|---|---:|---:|---:|---:|\n"
                      "| binarytrees | 1000.00 (1.00×) |", text)
        self.assertIn("### JIT / VM vs. JIT / VM\n\n"
                      "| Problem | Haxeon JIT | Haxeon JIT (dev) | Haxe/HL JIT | C# JIT | Dart JIT |\n"
                      "|---|---:|---:|---:|---:|---:|\n", text)

    def test_ratio_is_within_the_group(self):
        data = self.data(run.LANGS)
        for row in data["results"]:
            row["median"] = {"haxeon-aot": 2, "dart-aot": 1, "haxeon-jit": 4, "dart-jit": 6}.get(row["lang"], 1)
        _, text = self.render(data)
        self.assertIn("| lru | 2000.00 (1.00×) | 1000.00 (0.50×) | 1000.00 (0.50×) | 1000.00 (0.50×) |", text)
        self.assertIn("| 6000.00 (1.50×) |", text)

    def test_requested_targets_only(self):
        status, text = self.render(self.data(["haxeon-aot", "haxe-hlc"], langs=["haxeon-aot", "haxe-hlc"]))
        self.assertEqual(status, 0)
        self.assertIn("| Problem | Haxeon AOT | Haxe HL/C |\n", text)
        self.assertNotIn("JIT", text)

    def test_results_from_before_the_split(self):
        old = ["haxeon", "haxeon-aot", "haxe-hl", "csharp", "dart"]
        status, text = self.render(self.data(old, langs=old))
        self.assertEqual(status, 0)
        self.assertIn("| Problem | Haxeon AOT | Dart AOT |\n", text)
        self.assertIn("| Problem | Haxeon JIT (dev) | Haxe/HL JIT | C# JIT |\n", text)

    def test_advisory_delta_and_required_rows(self):
        data = self.data(run.LANGS, baseline=self.build)
        self.assertEqual(self.render(data)[0], 1)
        data["results"].extend(self.rows(["base-" + lang for lang in run.BASELINE_LANGS], 0.5))
        status, text = self.render(data)
        self.assertEqual(status, 0)
        self.assertIn("| binarytrees | Haxeon JIT | 500.00 | 1000.00 | **+100.0%** |", text)
        data["results"][2].update(status="skip", detail="NativeAOT unavailable")
        status, text = self.render(data)
        self.assertEqual(status, 1)
        self.assertIn("- binarytrees/csharp-aot skip: NativeAOT unavailable", text)
