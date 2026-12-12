#!/usr/bin/env python3
"""Cross-language benchmark runner: Haxeon JIT and AOT vs stock Haxe/HashLink, .NET, Dart.

Sources live in <problem>/<variant>.{hx,cs,dart}; expected outputs in
<problem>/<input>_out. Problems and variants are adapted from
hanabi1224/Programming-Language-Benchmarks (see NOTICE.md).

  ./benchmarks/cross-lang/run.py                      # all problems, all available langs
  ./benchmarks/cross-lang/run.py --langs haxeon,csharp --problems nbody --runs 10
  ./benchmarks/cross-lang/run.py --test-only          # build + verify outputs only

Languages whose toolchain is missing are skipped, not failed; a program that does not build or gives the wrong output
makes the run exit 1, so `--test-only` checks the benchmark programs.
Times are whole-process wall clock (startup included) plus peak RSS.

Timed runs are pinned to one core (a P-core on hybrid CPUs) so results do not depend on where the scheduler places
the process; this also makes the multi-threaded C# variants single-threaded, matching the single-threaded Haxe.
Use --no-pin to let the OS schedule freely. The load average is recorded before and after, and a busy machine warns.
"""
import argparse, json, os, shutil, statistics, subprocess, sys, tempfile, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
TOOLS = ROOT / ".tools"
# The checkout's own VM (scripts/hashlink-path.sh), where scripts/build-native.sh puts it.
HASHLINK_DIR = Path(subprocess.run([str(ROOT / "scripts" / "hashlink-path.sh")], capture_output=True, text=True).stdout.strip()
                    or TOOLS / "hashlink")
HL = HASHLINK_DIR / "hl"
HAXE = TOOLS / "haxe" / "haxe"
DOTNET = TOOLS / "dotnet" / "dotnet"
DART = TOOLS / "dart-sdk" / "bin" / "dart"


def parse_cpu_list(text):
    cpus = []
    for part in text.strip().split(","):
        if "-" in part:
            low, high = part.split("-")
            cpus.extend(range(int(low), int(high) + 1))
        elif part:
            cpus.append(int(part))
    return cpus


def default_cpu():
    """The first performance core on a hybrid CPU, otherwise CPU 0."""
    try:
        return parse_cpu_list(Path("/sys/devices/cpu_core/cpus").read_text())[0]
    except (OSError, ValueError, IndexError):
        return 0


def find(local, name):
    return str(local) if local.exists() else shutil.which(name)


def tool_env():
    return dict(os.environ, DOTNET_CLI_TELEMETRY_OPTOUT="1", DOTNET_NOLOGO="1",
                DOTNET_ROOT=str(TOOLS / "dotnet"), NUGET_PACKAGES=str(TOOLS / "nuget"),
                HOME=os.environ.get("HOME", ""))

# variant file per language, unit-test inputs (with expected-output file) and bench inputs.
PROBLEMS = {
    "binarytrees": dict(haxe="1.hx", csharp="1.cs", dart="1.dart",
                        tests=[("10", "10_out")], bench=["18", "20"]),
    "nbody": dict(haxe="1.hx", csharp="2.cs", dart="3.dart",
                  tests=[("1000", "1000_out")], bench=["5000000", "20000000"]),
    "spectral-norm": dict(haxe="1.hx", csharp="3.cs", dart="1.dart",
                          tests=[("100", "100_out")], bench=["2000", "4000"]),
    "fasta": dict(haxe="1.hx", csharp="5.cs", dart="1.dart",
                  tests=[("1000", "1000_out")], bench=["2500000", "10000000"]),
    "merkletrees": dict(haxe="1.hx", csharp="1.cs", dart="1.dart",
                        tests=[("10", "10_out")], bench=["16", "18"]),
    "lru": dict(haxe="1.hx", csharp="2.cs", dart="1.dart",
                tests=[("10 1000", "10_1000_out")], bench=["100 1000000", "1000 3000000"]),
}
LANGS = ["haxeon", "haxeon-aot", "haxe-hl", "csharp", "dart"]


def source_name(lang, spec):
    return spec["haxe" if lang in ("haxeon", "haxeon-aot", "haxe-hl") else lang]


class Skip(Exception):
    pass


def sh(cmd, cwd, env=None):
    r = subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True)
    if r.returncode:
        raise RuntimeError((r.stdout + r.stderr).strip()[-600:])


def build(lang, problem, spec, work):
    src = HERE / problem / source_name(lang, spec)
    work.mkdir(parents=True, exist_ok=True)
    if lang == "haxe-hl":
        if not HAXE.exists() or not HL.exists():
            raise Skip("run scripts/bootstrap-tools.sh and scripts/build-native.sh")
        shutil.copy(src, work / "App.hx")
        env = dict(os.environ, HAXE_STD_PATH=str(TOOLS / "haxe" / "std"))
        sh([str(HAXE), "-m", "App", "--hl", "app.hl"], work, env)
        return [str(HL), str(work / "app.hl")], hl_env()
    if lang in ("haxeon", "haxeon-aot"):
        if not HL.exists():
            raise Skip("run scripts/bootstrap-tools.sh and scripts/build-native.sh")
        (work / "src").mkdir(exist_ok=True)
        shutil.copy(src, work / "src" / "App.hx")
        (work / "haxeon.json").write_text(json.dumps(dict(
            version=1, package=dict(name="bench"), entry="App", sources=["src/App.hx"],
            sourceRoots=["src"], target="host", defines=[], outputDir="build")))
        build_cmd = [str(ROOT / "scripts" / "haxeon"), "build"]
        if lang == "haxeon-aot":
            if not shutil.which("cmake"):
                raise Skip("CMake is required for Haxeon AOT")
            sh([*build_cmd, "--build-mode", "release"], work)
            platform = {"darwin": "macos", "win32": "windows"}.get(sys.platform, sys.platform)
            exe = work / "build" / platform / "bin" / ("bench.exe" if os.name == "nt" else "bench")
            if not exe.is_file():
                raise RuntimeError(f"release build did not produce {exe}")
            return [str(exe)], None
        sh(build_cmd, work)
        return [str(HL), str(work / "build" / "host" / "main.hl")], hl_env(ROOT / "out")
    if lang == "csharp":
        dotnet = find(DOTNET, "dotnet")
        if not dotnet:
            raise Skip("dotnet not installed (.tools/dotnet)")
        (work / "app.csproj").write_text(
            '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType>'
            "<TargetFramework>net9.0</TargetFramework><Nullable>disable</Nullable>"
            "<ImplicitUsings>enable</ImplicitUsings><AllowUnsafeBlocks>true</AllowUnsafeBlocks>"
            "<InvariantGlobalization>true</InvariantGlobalization>"
            "<TieredPGO>true</TieredPGO></PropertyGroup></Project>")
        shutil.copy(src, work / "Program.cs")
        sh([dotnet, "publish", "-c", "Release", "-o", "pub", "-v", "q", "--nologo"], work, tool_env())
        return [dotnet, str(work / "pub" / "app.dll")], tool_env()
    if lang == "dart":
        dart = find(DART, "dart")
        if not dart:
            raise Skip("dart not installed (.tools/dart-sdk)")
        shutil.copy(src, work / "app.dart")
        sh([dart, "compile", "exe", "app.dart", "-o", "app"], work, tool_env())
        return [str(work / "app")], None
    raise ValueError(lang)


def hl_env(*extra):
    paths = [str(HASHLINK_DIR), str(ROOT / "out"), *map(str, extra), os.environ.get("LD_LIBRARY_PATH", "")]
    return dict(os.environ, LD_LIBRARY_PATH=":".join(paths))


PIN = []  # a taskset prefix for timed runs, set from --cpu / --no-pin


# /usr/bin/time reports the child's own peak RSS; wait4's ru_maxrss would inherit ours. GNU time (Linux) prints it in KB
# as asked; BSD time (macOS) has no format option, and -l prints it among its counts, in bytes.
BSD_TIME = sys.platform == "darwin"


def run_once(cmd, args, env):
    t0 = time.perf_counter()
    timer = ["/usr/bin/time", "-l"] if BSD_TIME else ["/usr/bin/time", "-f", "\n%M KB"]
    r = subprocess.run([*timer, *PIN, *cmd, *args.split()], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    dt = time.perf_counter() - t0
    err = r.stderr.decode(errors="replace").rstrip()
    if r.returncode:
        raise RuntimeError(f"exit status {r.returncode}: {err[-300:]}")
    if BSD_TIME:
        rss = next(line for line in err.splitlines() if line.strip().endswith("maximum resident set size"))
        mib = int(rss.split()[0]) / 1048576
    else:
        mib = int(err.rpartition("\n")[2].split()[0]) / 1024
    return r.stdout.decode(errors="replace"), dt, mib


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--langs", default=",".join(LANGS), help="comma-separated list (default: %(default)s)")
    ap.add_argument("--problems", default=",".join(PROBLEMS))
    ap.add_argument("--runs", type=int, default=5)
    ap.add_argument("--size", type=int, default=0, help="index into each problem's bench sizes")
    ap.add_argument("--test-only", action="store_true")
    ap.add_argument("--cpu", type=int, default=None, help="core to pin timed runs to (default: first performance core)")
    ap.add_argument("--no-pin", action="store_true", help="do not pin timed runs to a core")
    ap.add_argument("--json", default=str(ROOT / "out" / "cross-lang.json"))
    a = ap.parse_args()

    if not a.no_pin and shutil.which("taskset"):
        cpu = a.cpu if a.cpu is not None else default_cpu()
        PIN.extend(["taskset", "-c", str(cpu)])
    cores = os.cpu_count() or 1
    load_before = os.getloadavg()[0]
    if load_before > cores / 4:
        print(f"warning: load average {load_before:.1f} on {cores} cpus; other work may skew timings", file=sys.stderr)
    print(f"pinned to: {PIN[-1] if PIN else 'none'}   load: {load_before:.2f}")
    results, tmp = [], Path(tempfile.mkdtemp(prefix="xlang-"))
    print(f"{'problem':14}{'lang':12}{'status':9}{'median s':>10}{'p95 s':>9}{'rss MiB':>9}")
    for problem in a.problems.split(","):
        spec = PROBLEMS[problem]
        for lang in a.langs.split(","):
            row = dict(problem=problem, lang=lang, source=source_name(lang, spec))
            try:
                cmd, env = build(lang, problem, spec, tmp / f"{problem}-{lang}")
            except Skip as e:
                row.update(status="skip", detail=str(e))
            except RuntimeError as e:
                row.update(status="build-fail", detail=str(e))
            else:
                try:
                    for args, exp in spec["tests"]:
                        got, _, _ = run_once(cmd, args, env)
                        want = (HERE / problem / exp).read_text()
                        if got.strip() != want.strip():
                            raise RuntimeError(f"output mismatch for input '{args}'")
                    row["status"] = "ok"
                    if not a.test_only:
                        args = spec["bench"][a.size]
                        run_once(cmd, args, env)  # warmup, discarded
                        samples = [run_once(cmd, args, env) for _ in range(a.runs)]
                        ts = sorted(s[1] for s in samples)
                        row.update(input=args, times=ts, median=statistics.median(ts),
                                   p95=ts[min(len(ts) - 1, int(0.95 * len(ts)))],
                                   rss_mib=max(s[2] for s in samples))
                except RuntimeError as e:
                    row.update(status="fail", detail=str(e))
            results.append(row)
            print(f"{problem:14}{lang:12}{row['status']:9}"
                  + (f"{row['median']:10.3f}{row['p95']:9.3f}{row['rss_mib']:9.0f}" if "median" in row else
                     f"  {row.get('detail', '')[:60].splitlines()[0] if row.get('detail') else ''}"))
    load_after = os.getloadavg()[0]
    print(f"load: {load_after:.2f} (before {load_before:.2f})")
    Path(a.json).parent.mkdir(parents=True, exist_ok=True)
    Path(a.json).write_text(json.dumps(dict(runs=a.runs, pinned_cpu=int(PIN[-1]) if PIN else None, load_before=load_before,
                                            load_after=load_after, results=results), indent=2))
    shutil.rmtree(tmp, ignore_errors=True)
    # A missing toolchain is a skip; a program that does not build or gives the wrong output fails the run.
    failed = [f"{row['problem']}/{row['lang']}" for row in results if row["status"] in ("build-fail", "fail")]
    if failed:
        print(f"FAIL: {', '.join(failed)}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
