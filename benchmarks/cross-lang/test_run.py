import importlib
import io
import json
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))  # when run from another directory

import report
import run

to_site = importlib.import_module("to-site")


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
                patch.object(run, "sizes", return_value={}), patch.object(run, "run_once", side_effect=execute):
            rows = run.measure("binarytrees", langs, Path("."), 0, runs, False)
        return calls, rows

    def test_haxeon_sources_use_legacy_nullability(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(run, "vm", return_value=Path(tmp)), \
                patch.object(run.shutil, "which", return_value="cmake"), \
                patch.object(run, "sh", side_effect=run.Skip("stop before compilation")):
            for lang in ("haxeon", "haxeon-jit", "haxeon-aot"):
                work = Path(tmp) / lang
                with self.assertRaisesRegex(run.Skip, "stop before compilation"):
                    run.build(lang, "binarytrees", run.PROBLEMS["binarytrees"], work)
                manifest = tomllib.loads((work / "haxeon.toml").read_text())
                self.assertEqual(manifest["nullSafety"], "off")
                self.assertNotIn("compat", manifest)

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
        self.assertEqual(run.LANGS, ["haxeon-aot", "haxe-hlc", "csharp-aot", "dart-aot", "go", "rust", "zig", "nim",
                                     "blood", "porffor", "haxeon-jit", "haxeon", "haxe-hl", "csharp", "dart-jit",
                                     "luajit", "node", "bun", "haxeon-wasm-gc", "haxeon-wasm32", "dart-wasm", "zena-wasm-gc",
                                     "rust-wasm32", "zig-wasm32"])
        self.assertEqual(set(run.TITLES), set(run.LANGS))
        for lang in run.LANGS:
            for spec in run.PROBLEMS.values():
                suffix = ".js" if lang in ("porffor", "node", "bun") else ".zena" if lang == "zena-wasm-gc" else \
                    {"h": ".hx", "c": ".cs", "d": ".dart", "g": ".go", "r": ".rs", "b": ".blood",
                     "z": ".zig", "n": ".nim", "l": ".lua"}[lang[0]]
                self.assertTrue(run.source_name(lang, spec).endswith(suffix), lang)
        with self.assertRaises(ValueError):
            run.build("cobol", "nbody", run.PROBLEMS["nbody"], Path("."))

    def test_aliases(self):
        self.assertEqual(run.canonical(["dart", "haxeon", "haxeon-dev", "dart-aot"]), ["dart-aot", "haxeon"])

    def test_haxeon_builds(self):
        for lang, options in [("haxeon", []), ("haxeon-jit", ["--compiler-only", "--build-mode", "release"]),
                              ("haxeon-aot", ["--build-mode", "release"])]:
            commands, cmd, _ = self.commands(lang)
            self.assertEqual([c[2:] for c in commands], [options])
            self.assertEqual(any(part.endswith("main.hl") for part in cmd), lang != "haxeon-aot")

    def test_other_wasm_builds(self):
        def which(name):
            return name

        for lang, program in [("dart-wasm", "dart-wasm-host.js"), ("rust-wasm32", "wasi-host.js")]:
            with tempfile.TemporaryDirectory() as tmp, patch.object(run.shutil, "which", side_effect=which), \
                    patch.object(run, "find_node", return_value="node"), patch.object(run, "sh") as sh, \
                    patch.object(run.subprocess, "run") as probe:
                probe.return_value.stdout = tmp
                cmd, _ = run.build(lang, "fasta", run.PROBLEMS["fasta"], Path(tmp) / lang)
                self.assertTrue(any(part.endswith(program) for part in cmd))
                self.assertTrue(cmd[-1].endswith("app.wasm"))
                build = [str(part) for part in sh.call_args.args[0]]
                if lang == "dart-wasm":
                    self.assertEqual(build[1:3], ["compile", "wasm"])
                    self.assertNotIn("dart:io", (Path(tmp) / lang / "app.dart").read_text())
                else:
                    self.assertIn("wasm32-wasip1", build)

    def test_wasm_builds(self):
        def execute(cmd, cwd, env=None):
            module = cwd / "build" / cmd[cmd.index("--target") + 1] / "main.wasm"
            module.parent.mkdir(parents=True)
            module.write_bytes(bytes(5))

        for lang, target in [("haxeon-wasm-gc", "wasm-gc"), ("haxeon-wasm32", "wasm32")]:
            with tempfile.TemporaryDirectory() as tmp, patch.object(run, "vm", return_value=Path(tmp)), \
                    patch.object(run, "find_node", return_value=sys.executable), \
                    patch.object(run, "sh", side_effect=execute):
                work = Path(tmp) / lang
                cmd, _ = run.build(lang, "nbody", run.PROBLEMS["nbody"], work)
                manifest = tomllib.loads((work / "haxeon.toml").read_text())
                self.assertEqual((manifest["target"], manifest["ffi"]["interfaces"]), (target, ["bench.hxi"]))
                source = (work / "src/App.hx").read_text()
                self.assertIn("BenchArgs.args()", source)
                self.assertNotIn("Environment.arguments()", source)
                sizes = run.sizes(lang, cmd)
                self.assertEqual((sizes["exe_bytes"], sizes["shipped_bytes"]),
                                 (5, 5 + Path(cmd[-2]).stat().st_size))

    def test_zena_wasm_build(self):
        def execute(cmd, cwd, env=None):
            self.assertEqual(cmd[1:8], ["-O", "2", "build", "app.zena", "--target", "zena-js", "--no-cache"])
            self.assertEqual(Path(env["ZENA_CACHE_DIR"]), cwd.parent / "zena-cache")  # one compiler for the run
            Path(cmd[-1]).write_bytes(bytes(5))

        with tempfile.TemporaryDirectory() as tmp, patch.object(run, "find", return_value="zena"), \
                patch.object(run, "find_node", return_value=sys.executable) as node, \
                patch.object(run, "sh", side_effect=execute):
            work = Path(tmp) / "zena-wasm-gc"
            cmd, _ = run.build("zena-wasm-gc", "nbody", run.PROBLEMS["nbody"], work)
            node.assert_called_once_with(24)
            self.assertEqual(cmd[1:], [str(run.HERE / "zena-wasm-host.js"), str(work / "app.wasm")])
            sizes = run.sizes("zena-wasm-gc", cmd)
            self.assertEqual((sizes["exe_bytes"], sizes["shipped_bytes"]), (5, 5 + Path(cmd[-2]).stat().st_size))
        with tempfile.TemporaryDirectory() as tmp, patch.object(run, "find", return_value=None), \
                self.assertRaisesRegex(run.Skip, "not installed"):
            run.build("zena-wasm-gc", "nbody", run.PROBLEMS["nbody"], Path(tmp))

    def test_old_node_is_skipped(self):
        with patch.object(run.shutil, "which", return_value="node"), patch.object(run.subprocess, "run") as node:
            node.return_value.stdout = "v20.19.0\n"
            with self.assertRaisesRegex(run.Skip, "Node 22"):
                run.find_node()
            node.return_value.stdout = "v22.12.0\n"
            with self.assertRaisesRegex(run.Skip, "Node 24"):
                run.find_node(run.ZENA_NODE_VERSION)

    def test_haxe_hlc_build(self):
        commands, cmd, files = self.commands("haxe-hlc")
        self.assertEqual([c[0] for c in commands[1:]], ["cmake", "cmake"])
        self.assertEqual(cmd, ["WORK/build/bin/app"])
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
        with patch.object(run.platform, "machine", return_value="x86_64"):
            _, cmd, files = self.commands("csharp-aot")
            self.assertEqual(cmd, ["WORK/pub/app"])
            self.assertIn("<PublishAot>true</PublishAot><IlcInstructionSet>avx<", files["app.csproj"])
            self.assertIn("Avx.", files["Program.cs"])
        with patch.object(run.platform, "machine", return_value="aarch64"):
            _, _, files = self.commands("csharp-aot")
            self.assertIn("<PublishAot>true</PublishAot>", files["app.csproj"])
            self.assertNotIn("IlcInstructionSet", files["app.csproj"])
            self.assertNotIn("Avx.", files["Program.cs"])
            _, _, files = self.commands("csharp")
            self.assertNotIn("Avx.", files["Program.cs"])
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
        self.assertEqual(cmd, ["WORK/bin/app"])

    def test_go_and_rust_builds(self):
        for lang, compiler in [("go", ["go", "build"]), ("rust", ["rustc", "--edition", "2021", "-O"])]:
            commands, cmd, files = self.commands(lang)
            self.assertEqual(commands[0][:len(compiler)], compiler)
            self.assertEqual(cmd, ["WORK/bin/app"])
            with tempfile.TemporaryDirectory() as tmp, patch.object(run, "find", return_value=None), \
                    patch.object(run.shutil, "which", return_value=None), \
                    self.assertRaisesRegex(run.Skip, "not installed"):
                run.build(lang, "nbody", run.PROBLEMS["nbody"], Path(tmp))

    def test_zig_and_nim_builds(self):
        commands, cmd, files = self.commands("zig")
        self.assertEqual(commands[0][:4], ["zig", "build-exe", "-OReleaseFast", "-fstrip"])
        self.assertNotIn("-target", commands[0])
        self.assertEqual(cmd, ["WORK/bin/app"])
        self.assertIn("app.zig", files)
        commands, cmd, files = self.commands("nim")
        self.assertEqual(commands[0][:5], ["nim", "c", "-d:release", "--mm:orc", "--passC:-O3"])
        self.assertEqual(cmd, ["WORK/bin/app"])
        self.assertIn("app.nim", files)  # `1.nim` would not name a module
        for lang in ("zig", "nim"):
            with tempfile.TemporaryDirectory() as tmp, patch.object(run, "find", return_value=None), \
                    self.assertRaisesRegex(run.Skip, "not installed"):
                run.build(lang, "nbody", run.PROBLEMS["nbody"], Path(tmp))

    def test_zig_wasm_build(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(run, "find", return_value="zig"), \
                patch.object(run, "find_node", return_value="node"), patch.object(run, "sh") as sh:
            cmd, _ = run.build("zig-wasm32", "fasta", run.PROBLEMS["fasta"], Path(tmp) / "zig-wasm32")
            self.assertEqual(cmd[2:], [str(run.HERE / "wasi-host.js"), str(Path(tmp) / "zig-wasm32" / "app.wasm")])
            build = sh.call_args.args[0]
            self.assertEqual(build[build.index("-target") + 1], "wasm32-wasi")

    def test_blood_build(self):
        def execute(cmd, cwd, env=None):
            self.assertEqual(cmd, ["blood", "build", "--release", "app.blood", "-o", "app"])
            self.assertEqual(Path(env["BLOOD_CACHE"]).parent, cwd)  # not the user's
            (cwd / "app").write_bytes(b"exe")
            (cwd / "app.o").write_bytes(b"object")

        def attempt(which):
            with tempfile.TemporaryDirectory() as tmp, patch.object(run, "find", return_value="blood"), \
                    patch.object(run.shutil, "which", side_effect=which), patch.object(run, "sh", side_effect=execute):
                cmd, _ = run.build("blood", "nbody", run.PROBLEMS["nbody"], Path(tmp))
                self.assertEqual(cmd, [str(Path(tmp) / "bin" / f"app{run.EXE}")])
                return run.sizes("blood", cmd)
        self.assertEqual(attempt(lambda name: name), dict(exe_bytes=3, shipped_bytes=3))
        with self.assertRaisesRegex(run.Skip, "llvm-18"):
            attempt(lambda name: None if name == "llc-18" else name)

    def test_porffor_build(self):
        def execute(cmd, cwd, env=None):
            exe = str(cwd / "bin" / f"app{run.EXE}")
            self.assertEqual(cmd, ["porf", "native", "-O3", "-s", "app.js", "-o", exe])
            self.assertEqual(Path(env["HOME"]).parent, cwd)  # not the user's
            Path(exe).write_bytes(b"exe")

        def attempt(porf="porf", which=lambda name: name):
            with tempfile.TemporaryDirectory() as tmp, patch.object(run, "find", return_value=porf), \
                    patch.object(run.shutil, "which", side_effect=which), patch.object(run, "sh", side_effect=execute):
                cmd, _ = run.build("porffor", "nbody", run.PROBLEMS["nbody"], Path(tmp))
                self.assertEqual(cmd, [str(Path(tmp) / "bin" / f"app{run.EXE}")])
                return run.sizes("porffor", cmd)
        self.assertEqual(attempt(), dict(exe_bytes=3, shipped_bytes=3))
        with self.assertRaisesRegex(run.Skip, "not installed"):
            attempt(porf=None)
        with self.assertRaisesRegex(run.Skip, "clang or cc"):
            attempt(which=lambda name: None)

    def test_luajit_build(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(run, "find", return_value="luajit"), \
                patch.object(run, "sh") as sh:
            work = Path(tmp) / "luajit"
            cmd, env = run.build("luajit", "lru", run.PROBLEMS["lru"], work)
            self.assertEqual((cmd, env), (["luajit", str(work / "app.lua")], None))
            self.assertEqual((work / "app.lua").read_text(), (run.HERE / "lru/1.lua").read_text())
            sh.assert_not_called()  # there is nothing to compile
            vm = Path(tmp) / "vm"
            vm.write_bytes(bytes(7))
            size = (work / "app.lua").stat().st_size
            self.assertEqual(run.sizes("luajit", [str(vm), cmd[1]]),
                             dict(exe_bytes=size, shipped_bytes=size, runtime_bytes=7))
        with tempfile.TemporaryDirectory() as tmp, patch.object(run, "find", return_value=None), \
                self.assertRaisesRegex(run.Skip, "not installed"):
            run.build("luajit", "nbody", run.PROBLEMS["nbody"], Path(tmp))

    def test_javascript_runtime_builds(self):
        for lang, missing in [("node", "node not installed"), ("bun", "bun not installed")]:
            with tempfile.TemporaryDirectory() as tmp:
                work = Path(tmp) / "work"
                runtime = Path(tmp) / lang
                runtime.write_bytes(bytes(7))
                with patch.object(run, "find", return_value=str(runtime)), \
                        patch.object(run.shutil, "which", return_value=str(runtime)), patch.object(run, "sh") as sh:
                    cmd, env = run.build(lang, "fasta", run.PROBLEMS["fasta"], work)
                    sh.assert_not_called()  # nothing to compile
                self.assertEqual((cmd, env), ([str(runtime), str(work / "app.js")], None))
                self.assertEqual((work / "app.js").read_text(), (run.HERE / "fasta/1.js").read_text())
                size = (work / "app.js").stat().st_size
                self.assertEqual(run.sizes(lang, cmd), dict(exe_bytes=size, shipped_bytes=size, runtime_bytes=7))
                with patch.object(run, "find", return_value=None), patch.object(run.shutil, "which", return_value=None), \
                        self.assertRaisesRegex(run.Skip, missing):
                    run.build(lang, "fasta", run.PROBLEMS["fasta"], work)

    def test_sizes(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            for name, size in {"app": 100, "libruntime.so": 20, "app.dbg": 1000, ".marker": 1,
                               "vm": 7, "sub/data.dll": 3}.items():
                (work / name).parent.mkdir(exist_ok=True)
                (work / name).write_bytes(bytes(size))
            self.assertEqual(run.sizes("rust", [str(work / "app")]), dict(exe_bytes=100, shipped_bytes=130))
            self.assertEqual(run.sizes("haxeon-jit", [str(work / "vm"), str(work / "app")]),
                             dict(exe_bytes=100, shipped_bytes=100, runtime_bytes=7))

    def test_dotnet_runtime_is_the_newest_patch(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name, size in {"dotnet": 1, "host/fxr/9.0.9/a.so": 10, "host/fxr/9.0.20/a.so": 20,
                               "shared/Microsoft.NETCore.App/9.0.20/b.dll": 300,
                               "shared/Microsoft.NETCore.App/10.0.1/b.dll": 5000}.items():
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_bytes(bytes(size))
            self.assertEqual(run.runtime_bytes("csharp", [str(root / "dotnet"), "app.dll"]), 321)

    def test_startup(self):
        times = iter([9, .003, .001, .002])
        with patch.object(run, "build", return_value=([], None)), patch.object(run, "sizes", return_value={}), \
                patch.object(run, "run_once", return_value=(b"hello\n", 0, 0)), \
                patch.object(run, "run_startup", side_effect=lambda *_: (b"hello\n", next(times), 1.5)):
            row, = run.measure(run.STARTUP, ["rust"], Path("."), 0, 1, False, startup_runs=3)
        self.assertEqual(row["times"], [.003, .001, .002])  # neither the warmup nor --runs
        self.assertEqual((row["median_ms"], row["p95_ms"], row["rss_kib"]), (2, 3, 1536))
        self.assertIn("build_s", row)

    def test_startup_restores_affinity(self):
        if not hasattr(run.os, "sched_getaffinity"):
            self.skipTest("no CPU affinity")
        allowed = run.os.sched_getaffinity(0)
        code = "import os; print(len(os.sched_getaffinity(0)))"
        with patch.object(run, "PIN", ["taskset", "-c", str(min(allowed))]):
            output, elapsed, rss = run.run_startup([sys.executable, "-c", code], "", None)
            with self.assertRaisesRegex(RuntimeError, "exit status 1"):
                run.run_startup(["false"], "", None)
        self.assertEqual(output, b"1\n")
        self.assertTrue(elapsed > 0 and rss > 1)
        self.assertEqual(run.os.sched_getaffinity(0), allowed)

    def test_prime_ignores_failures(self):
        with patch.object(run, "build", side_effect=[run.Skip("missing"), run.BuildError("broken")]) as build:
            run.prime(run.build_targets(["haxeon-aot", "haxeon-jit"]), Path("."))
        self.assertEqual([c.args[:2] for c in build.call_args_list],
                         [("haxeon-aot", run.STARTUP), ("haxeon-jit", run.STARTUP)])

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
                patch.object(run, "sizes", return_value={}), \
                patch.object(run, "run_once", return_value=(expected, 1, 2)):
            rows = run.measure("binarytrees", run.LANGS, Path("."), 0, 1, False, baseline)
        self.assertEqual([r["lang"] for r in rows], run.LANGS +
                         ["base-haxeon-aot", "base-haxeon-jit", "base-haxeon"])
        self.assertEqual([c.args[-1] for c in build.call_args_list], [run.ROOT]*len(run.LANGS) + [baseline]*3)
        self.assertEqual(len({c.args[3] for c in build.call_args_list}), len(run.LANGS) + 3)
        self.assertTrue(all(r["times"] == [1] for r in rows))


class ReportTest(unittest.TestCase):
    build = dict(revision="abc", vm_revision="def")

    def data(self, targets, seconds=1, **extra):
        return {**self.build, "runs": 1, "size": 0, "pinned_cpu": 0, "load_before": 0, "load_after": 0, "cpus": 4,
                "results": self.rows(targets, seconds), **extra}

    def rows(self, langs, seconds):
        return [dict(problem=p, lang=l, status="ok", **run.summarize([(seconds, 2)]))
                for p in run.PROBLEMS if p != run.STARTUP for l in langs]

    def render(self, data, **kwargs):
        with patch("sys.stdout", new_callable=io.StringIO) as output:
            return report.report(data, **kwargs), output.getvalue()

    def test_grouped_tables(self):
        status, text = self.render(self.data(run.LANGS))
        self.assertEqual(status, 0)
        self.assertIn("### AOT vs. AOT (Release)\n\n"
                      "| Problem | Haxeon AOT | Haxe HL/C | C# NativeAOT | Dart AOT | Go | Rust | Zig | Nim | Blood | TypeScript (Porffor) |\n"
                      "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|\n"
                      "| binarytrees | 1000.00 (1.00×) |", text)
        self.assertIn("### JIT / VM vs. JIT / VM\n\n"
                      "| Problem | Haxeon JIT | Haxeon JIT (dev) | Haxe/HL JIT | C# JIT | Dart JIT | LuaJIT | Node (V8) | Bun (JSC) |\n"
                      "|---|---:|---:|---:|---:|---:|---:|---:|---:|\n", text)

    def test_ratio_is_within_the_group(self):
        data = self.data(run.LANGS)
        for row in data["results"]:
            row["median"] = {"haxeon-aot": 2, "dart-aot": 1, "haxeon-jit": 4, "dart-jit": 6}.get(row["lang"], 1)
        _, text = self.render(data)
        self.assertIn("| lru | 2000.00 (1.00×) | 1000.00 (0.50×) | 1000.00 (0.50×) | 1000.00 (0.50×) | "
                      "1000.00 (0.50×) | 1000.00 (0.50×) | 1000.00 (0.50×) | 1000.00 (0.50×) | 1000.00 (0.50×) | "
                      "1000.00 (0.50×) |", text)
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

    def test_startup_and_size(self):
        langs = ["rust", "haxeon-jit"]
        data = self.data(langs, langs=langs, startup_runs=2, baseline=self.build,
                         problems=[run.STARTUP, *(p for p in run.PROBLEMS if p != run.STARTUP)])
        data["results"].extend(self.rows(["base-haxeon-jit"], 1))
        for row in data["results"]:
            row["build_s"] = 0.25
        self.assertIn("- hello/rust missing or incomplete", self.render(data)[1])
        for lang in ["rust", "haxeon-jit", "base-haxeon-jit"]:
            data["results"].append(dict(
                problem=run.STARTUP, lang=lang, status="ok", **run.summarize([(.001, 2), (.002, 2)]), median_ms=1.5,
                p95_ms=2, rss_kib=2048, exe_bytes=2048000, shipped_bytes=4096000, runtime_bytes=1024, build_s=0.5))
        status, text = self.render(data)
        self.assertEqual(status, 0)
        self.assertIn("1 samples per target (2 for `hello`)", text)
        self.assertIn("| Target | Startup median ms | Startup p95 ms | Peak RSS MiB | Executable KiB | Shipped KiB | Build s |\n"
                      "|---|---:|---:|---:|---:|---:|---:|\n"
                      "| Rust | 1.50 | 2.00 | 2.0 | 2,000 | 4,000 | 0.50 |\n", text)
        self.assertIn("| Haxeon JIT (baseline) | 1.50 | 2.00 | 2.0 | 2,000 | 4,000 | 1 | 0.50 |", text)
        self.assertIn("### Build time (s): AOT vs. AOT (Release)\n\n| Problem | Rust |\n|---|---:|\n"
                      "| binarytrees | 0.25 |\n", text)

    def test_startup_alone(self):
        data = self.data([], langs=["rust"], problems=[run.STARTUP], startup_runs=1)
        data["results"] = [dict(problem=run.STARTUP, lang="rust", status="ok", **run.summarize([(.001, 2)]))]
        status, text = self.render(data)
        self.assertEqual(status, 0)
        self.assertNotIn("Median milliseconds", text)

    def test_is_haxeon_target(self):
        expected = {"haxeon-aot", "haxeon-jit", "haxeon", "haxeon-wasm-gc", "haxeon-wasm32"}
        self.assertEqual({lang for lang in run.LANGS if run.is_haxeon_target(lang)}, expected)
        for lang in expected:
            self.assertTrue(run.is_haxeon_target("base-" + lang))
        for peer in ("haxe-hlc", "haxe-hl", "zig", "nim", "blood", "porffor", "zig-wasm32"):
            self.assertFalse(run.is_haxeon_target(peer))

    def test_allow_skip_optional_peers_pass(self):
        skipped_peers = {"zig", "zig-wasm32", "nim", "blood", "porffor"}
        problems = [run.STARTUP, *(p for p in run.PROBLEMS if p != run.STARTUP)]
        data = self.data([], langs=run.LANGS, problems=problems, startup_runs=1)
        all_rows = self.rows(run.LANGS, 1) + [
            dict(problem=run.STARTUP, lang=lang, status="ok", **run.summarize([(.001, 2)]),
                 median_ms=1.0, p95_ms=1.0, rss_kib=2048, exe_bytes=2048, shipped_bytes=4096,
                 runtime_bytes=1024, build_s=0.5)
            for lang in run.LANGS
        ]
        data["results"] = [
            dict(problem=r["problem"], lang=r["lang"], status="skip", detail=f"{r['lang']} not installed")
            if r["lang"] in skipped_peers else r
            for r in all_rows
        ]
        # Strict mode still rejects skipped peers.
        self.assertEqual(self.render(data)[0], 1)
        # --allow-skip passes, omits skipped columns, and reports skipped optional targets.
        status, text = self.render(data, allow_skip=True)
        self.assertEqual(status, 0)
        self.assertIn("| Problem | Haxeon AOT | Haxe HL/C | C# NativeAOT | Dart AOT | Go | Rust |\n", text)
        self.assertIn("| Problem | Haxeon Wasm GC | Haxeon Wasm32 | Dart Wasm GC | Zena Wasm GC | Rust Wasm32 |\n", text)
        self.assertNotIn("TypeScript (Porffor)", text)
        self.assertIn("Skipped optional targets: `zig`, `nim`, `blood`, `porffor`, `zig-wasm32`.", text)
        # A peer skipped on just one problem renders a dash instead of crashing.
        for row in data["results"]:
            if row["problem"] == "nbody" and row["lang"] == "rust":
                row.clear()
                row.update(problem="nbody", lang="rust", status="skip", detail="skipped on nbody")
        status, text = self.render(data, allow_skip=True)
        self.assertEqual(status, 0)
        self.assertIn("| nbody | 1000.00 (1.00×) | 1000.00 (1.00×) | 1000.00 (1.00×) | 1000.00 (1.00×) | 1000.00 (1.00×) | – |", text)

    def test_allow_skip_still_fails_on_peer_failure(self):
        for failure in (
            dict(status="fail", detail="benchmark outputs disagree for input '1000'"),
            dict(status="build-fail", detail="compile error"),
            dict(status="ok", times=[]),  # incomplete sample count
        ):
            data = self.data(run.LANGS, langs=run.LANGS)
            for row in data["results"]:
                if row["problem"] == "nbody" and row["lang"] == "zig":
                    row.update(failure)
            status, text = self.render(data, allow_skip=True)
            self.assertEqual(status, 1, failure)
            self.assertIn("- nbody/zig ", text)

    def test_allow_skip_still_fails_on_skipped_haxeon_target(self):
        required = ["haxeon-aot", "haxeon-jit", "haxeon", "haxeon-wasm-gc", "haxeon-wasm32"]
        for target in required:
            data = self.data(run.LANGS, langs=run.LANGS)
            for row in data["results"]:
                if row["problem"] == "binarytrees" and row["lang"] == target:
                    row.clear()
                    row.update(problem="binarytrees", lang=target, status="skip", detail="missing")
            status, text = self.render(data, allow_skip=True)
            self.assertEqual(status, 1, target)
            self.assertIn(f"- binarytrees/{target} skip: missing", text)
        for base in ("base-" + lang for lang in run.BASELINE_LANGS):
            data = self.data(run.LANGS, langs=run.LANGS, baseline=self.build)
            data["results"].extend(self.rows(["base-" + lang for lang in run.BASELINE_LANGS], 0.5))
            for row in data["results"]:
                if row["problem"] == "binarytrees" and row["lang"] == base:
                    row.clear()
                    row.update(problem="binarytrees", lang=base, status="skip", detail="missing")
            status, text = self.render(data, allow_skip=True)
            self.assertEqual(status, 1, base)
            self.assertIn(f"- binarytrees/{base} skip: missing", text)

    def test_unpinned_cpu_on_macos_vs_linux(self):
        linux = self.data(["haxeon-aot", "rust"], langs=["haxeon-aot", "rust"],
                          system="Linux-6.8.0-aarch64-with-glibc2.39", pinned_cpu=None)
        status, text = self.render(linux, allow_skip=True)
        self.assertEqual(status, 1)
        self.assertIn("- CPU pinning unavailable", text)
        status, text = self.render(linux, allow_skip=True, allow_unpinned=True)
        self.assertEqual(status, 0)
        self.assertIn("unpinned.", text)

        macos = self.data(["haxeon-aot", "rust"], langs=["haxeon-aot", "rust"],
                          system="macOS-15.4-arm64-arm-64bit", pinned_cpu=None)
        status, text = self.render(macos, allow_skip=True)
        self.assertEqual(status, 0)
        self.assertIn("unpinned.", text)

    def test_report_cli_allow_skip(self):
        data = self.data(["haxeon-aot", "zig"], langs=["haxeon-aot", "zig"],
                         system="macOS-15.4-arm64-arm-64bit", pinned_cpu=None)
        for row in data["results"]:
            if row["lang"] == "zig":
                problem = row["problem"]
                row.clear()
                row.update(problem=problem, lang="zig", status="skip", detail="zig not installed")
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "cross-lang.json"
            path.write_text(json.dumps(data))
            with patch("sys.stdout", new_callable=io.StringIO):
                self.assertEqual(report.main([str(path)]), 1)
            with patch("sys.stdout", new_callable=io.StringIO) as out:
                self.assertEqual(report.main(["--allow-skip", str(path)]), 0)
                self.assertIn("Skipped optional targets: `zig`.", out.getvalue())

    def test_site_data(self):
        langs = ["haxeon-aot", "go", "rust", "haxeon-jit"]
        size = dict(exe_bytes=2048, shipped_bytes=4096, build_s=0.5)

        def row(problem, lang, median):
            return dict(problem=problem, lang=lang, status="ok", input="", **run.summarize([(median, 2)]), **size)

        data = dict(self.data([], langs=langs, problems=[run.STARTUP, "nbody"], startup_runs=1), test_only=False,
                    system="Linux")
        data["results"] = [row(run.STARTUP, "haxeon-aot", .001), row("nbody", "haxeon-aot", .2), row("nbody", "go", .3),
                           row("nbody", "base-haxeon-aot", .9),
                           dict(problem="nbody", lang="rust", status="build-fail", detail="error: no\nmore"),
                           dict(problem="nbody", lang="haxeon-jit", status="skip", detail="missing")]
        site = to_site.convert(data, "a machine", "2026-12-28")
        [aot] = site["groups"]  # nothing of the JIT group ran
        self.assertEqual([entry["entry"] for entry in aot["entries"]], ["haxeon-aot", "go", "rust"])
        [nbody] = aot["problems"]
        self.assertEqual([(r["entry"], r["median_ms"], r["ratio"]) for r in nbody["results"]],
                         [("haxeon-aot", 200, 1), ("go", 300, 1.5)])
        self.assertEqual([(r["entry"], r["median_ms"], r["exe_bytes"]) for r in aot["startup"]], [("haxeon-aot", 1, 2048)])
        self.assertEqual(site["failed"], [dict(entry="rust", problem="nbody", reason="error: no")])

    def test_site_wasm_group(self):
        langs = ["haxeon-wasm-gc", "haxeon-wasm32"]
        data = dict(self.data([], langs=langs, problems=["nbody"], startup_runs=1), test_only=False, system="Linux")
        data["results"] = [dict(problem="nbody", lang=lang, status="ok", input="", **run.summarize([(median, 2)]))
                           for lang, median in zip(langs, [.2, .4])]
        [group] = to_site.convert(data, "a machine", "2026-12-28")["groups"]
        self.assertEqual(group["kind"], "wasm")
        self.assertEqual([r["ratio"] for r in group["problems"][0]["results"]], [1, 2])

    def test_site_host(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "runtime-host.txt"
            path.write_text("model name\t: A CPU\nHaxe 4.3.7\n.NET 9.0.321\ngo version go1.26.11 linux/amd64\n"
                            "cc (Ubuntu 13.3.0) 13.3.0\nUbuntu clang version 18.1.3 (1ubuntu1)\nother 1.2\n")
            self.assertEqual(to_site.host(path), ("A CPU", {
                "Haxe": "4.3.7", ".NET SDK": "9.0.321", "Go": "1.26.11", "C compiler": "cc (Ubuntu 13.3.0) 13.3.0",
                "Clang": "18.1.3", "other": "1.2"}))
