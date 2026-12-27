#!/usr/bin/env python3
"""Cross-language benchmark runner: Haxeon, stock Haxe, .NET and Dart, ahead of time and on their JITs.

Targets come in two groups, compared like with like (GROUPS): release native executables, and programs a JIT or VM runs.

Sources live in <problem>/<variant>.{hx,cs,dart}; expected outputs in
<problem>/<input>_out. Problems and variants are adapted from
hanabi1224/Programming-Language-Benchmarks (see NOTICE.md).

  ./benchmarks/cross-lang/run.py                      # all problems, all available langs
  ./benchmarks/cross-lang/run.py --langs haxeon-jit,csharp --problems nbody --runs 10
  ./benchmarks/cross-lang/run.py --test-only          # build + verify outputs only

Languages whose toolchain is missing are skipped, not failed; a program that does not build or gives the wrong output
makes the run exit 1, so `--test-only` checks the benchmark programs.
Times are whole-process wall clock (startup included) plus peak RSS.

Timed runs are pinned to one core (a P-core on hybrid CPUs) so results do not depend on where the scheduler places
the process; this also makes the multi-threaded C# variants single-threaded, matching the single-threaded Haxe.
Use --no-pin to let the OS schedule freely. The load average is recorded before and after, and a busy machine warns.
"""
import argparse, hashlib, json, math, os, platform, re, shutil, statistics, subprocess, sys, tempfile, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
TOOLS = ROOT / ".tools"


def vm(root):
    directory = subprocess.check_output([root / "scripts/hashlink-path.sh"], text=True).strip()
    return Path(directory) / "hl"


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
    """Prefer a performance core within the current affinity mask."""
    allowed = os.sched_getaffinity(0) if hasattr(os, "sched_getaffinity") else {0}
    try:
        for cpu in parse_cpu_list(Path("/sys/devices/cpu_core/cpus").read_text()):
            if cpu in allowed:
                return cpu
    except (OSError, ValueError):
        pass
    return min(allowed)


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
    # The C# source calls AVX intrinsics unconditionally. The .NET JIT compiles for the host, but NativeAOT's default x64
    # baseline has no AVX, so this one program asks for it.
    "nbody": dict(haxe="1.hx", csharp="2.cs", dart="3.dart", csharp_aot_isa="avx",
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
# Report groups: targets are compared within their group.
GROUPS = [
    ("AOT vs. AOT (Release)", ["haxeon-aot", "haxe-hlc", "csharp-aot", "dart-aot"]),
    ("JIT / VM vs. JIT / VM", ["haxeon-jit", "haxeon", "haxe-hl", "csharp", "dart-jit"]),
]
LANGS = [lang for _, langs in GROUPS for lang in langs]
TITLES = {
    "haxeon-aot": "Haxeon AOT", "haxe-hlc": "Haxe HL/C", "csharp-aot": "C# NativeAOT", "dart-aot": "Dart AOT",
    "haxeon-jit": "Haxeon JIT", "haxeon": "Haxeon JIT (dev)", "haxe-hl": "Haxe/HL JIT", "csharp": "C# JIT",
    "dart-jit": "Dart JIT",
}
# Other names --langs accepts; results always carry the canonical one.
ALIASES = {"dart": "dart-aot", "haxeon-dev": "haxeon"}
# The targets --baseline-root also builds from the other checkout.
BASELINE_LANGS = ["haxeon-aot", "haxeon-jit", "haxeon"]


def canonical(langs):
    return list(dict.fromkeys(ALIASES.get(lang, lang) for lang in langs))


def source_name(lang, spec):
    return spec["haxe" if lang.startswith("haxe") else lang.partition("-")[0]]


class Skip(Exception):
    pass


class BuildError(RuntimeError):
    def __init__(self, output):
        super().__init__(output[-600:])
        self.output = output


def sh(cmd, cwd, env=None):
    r = subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True)
    if r.returncode:
        raise BuildError((r.stdout + r.stderr).strip())


NATIVE_MISSING = "run scripts/bootstrap-tools.sh and scripts/build-native.sh"

# Stock Haxe's C, built with what a Haxeon release executable gets (haxeon_add_c_executable in the SDK's HaxeonApp.cmake):
# the same C compiler, code generation flags and optimization level, and the same static runtime without its JIT.
HLC_CMAKE = """\
cmake_minimum_required(VERSION 3.24)
project(app C)
find_package(Haxeon REQUIRED CONFIG)
add_executable(app gen/app.c)
target_include_directories(app PRIVATE gen "${HASHLINK_SOURCE}")
target_compile_options(app PRIVATE ${HAXEON_C_MODULE_OPTIONS} -O2)
set_target_properties(app PROPERTIES C_STANDARD 11 C_EXTENSIONS ON ENABLE_EXPORTS ON)
target_link_libraries(app PRIVATE Haxeon::aot Haxeon::ffi ${HAXEON_APP_SYSTEM_LIBRARIES})
"""


def port_hlc_arrays(directory):
    """Read array elements the way the pinned HashLink stores them.

    Stock Haxe writes `((T*)(array + 1))[i]`, elements right after the header. The pinned HashLink keeps them behind a
    pointer in the header, which its `hl_aptr` follows (as its JIT does for stock Haxe's bytecode).
    """
    for file in directory.rglob("*.c"):
        code = file.read_text(encoding="utf-8-sig")
        ported = re.sub(r"\(\(([^()]+)\*\)\((\w+) \+ 1\)\)\[", r"hl_aptr(\2,\1)[", code)
        if "+ 1))[" in ported:
            raise RuntimeError(f"unrecognized array access in {file}")
        if ported != code:
            file.write_text(ported, encoding="utf-8")


def build_haxe(lang, src, work, root):
    hl = vm(root)
    if not HAXE.exists() or not hl.exists():
        raise Skip(NATIVE_MISSING)
    shutil.copy(src, work / "App.hx")
    env = dict(os.environ, HAXE_STD_PATH=str(TOOLS / "haxe" / "std"))
    if lang == "haxe-hl":
        sh([str(HAXE), "-m", "App", "--hl", "app.hl"], work, env)
        return [str(hl), str(work / "app.hl")], hl_env(root, hl)
    if not shutil.which("cmake"):
        raise Skip("CMake is required for Haxe HL/C")
    # no-compilation: only write the C, instead of asking for haxelib's hashlink library to build it.
    sh([str(HAXE), "-m", "App", "-D", "no-compilation", "--hl", "gen/app.c"], work, env)
    port_hlc_arrays(work / "gen")
    (work / "CMakeLists.txt").write_text(HLC_CMAKE)
    generator = ["-G", "Ninja"] if shutil.which("ninja") else []
    sh(["cmake", "-S", ".", "-B", "build", *generator, f"-DHaxeon_DIR={root / 'out/sdk/cmake'}",
        f"-DHASHLINK_SOURCE={root / 'vendor/hashlink/src'}"], work)
    sh(["cmake", "--build", "build"], work)
    return [str(work / "build" / "app")], None


def build_haxeon(lang, src, work, root):
    hl = vm(root)
    if not hl.exists():
        raise Skip(NATIVE_MISSING)
    (work / "src").mkdir(exist_ok=True)
    shutil.copy(src, work / "src" / "App.hx")
    (work / "haxeon.toml").write_text(
        'version = 1\n'
        'entry = "App"\n'
        'sources = ["src/App.hx"]\n'
        'sourceRoots = ["src"]\n'
        'target = "host"\n'
        'defines = []\n'
        'compat = ["haxe"]\n'
        'nullSafety = "off"\n'
        'outputDir = "build"\n'
        '\n'
        '[package]\n'
        'name = "bench"\n'
    )
    build_cmd = [str(root / "scripts" / "haxeon"), "build"]
    if lang == "haxeon-aot":
        if not shutil.which("cmake"):
            raise Skip("CMake is required for Haxeon AOT")
        sh([*build_cmd, "--build-mode", "release"], work)
        system = {"darwin": "macos", "win32": "windows"}.get(sys.platform, sys.platform)
        exe = work / "build" / system / "bin" / ("bench.exe" if os.name == "nt" else "bench")
        if not exe.is_file():
            raise RuntimeError(f"release build did not produce {exe}")
        return [str(exe)], None
    if lang == "haxeon-jit":
        # A whole release build goes on to C; the compile step alone writes release bytecode.
        build_cmd += ["--compiler-only", "--build-mode", "release"]
    sh(build_cmd, work)
    return [str(hl), str(work / "build" / "host" / "main.hl")], hl_env(root, hl)


def build_csharp(lang, src, work, spec):
    dotnet = find(DOTNET, "dotnet")
    if not dotnet:
        raise Skip("dotnet not installed (.tools/dotnet)")
    aot = lang == "csharp-aot"
    if aot and os.name != "nt" and not (shutil.which("clang") or shutil.which("gcc")):
        raise Skip("NativeAOT needs clang or gcc to link (on Ubuntu: apt install clang zlib1g-dev)")
    mode = "<TieredPGO>true</TieredPGO>"
    if aot:
        mode = "<PublishAot>true</PublishAot>"
        if "csharp_aot_isa" in spec:
            mode += f"<IlcInstructionSet>{spec['csharp_aot_isa']}</IlcInstructionSet>"
    (work / "app.csproj").write_text(
        '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType>'
        "<TargetFramework>net9.0</TargetFramework><Nullable>disable</Nullable>"
        "<ImplicitUsings>enable</ImplicitUsings><AllowUnsafeBlocks>true</AllowUnsafeBlocks>"
        f"<InvariantGlobalization>true</InvariantGlobalization>{mode}</PropertyGroup></Project>")
    shutil.copy(src, work / "Program.cs")
    try:
        sh([dotnet, "publish", "-c", "Release", "-o", "pub", "-v", "q", "--nologo"], work, tool_env())
    except BuildError as e:
        # The linker is missing, or NuGet could not supply the NativeAOT compiler (offline, or no package for this host).
        reason = re.search(r"(Platform linker .*|error (?:NU1101|NU1102|NU1301|NETSDK1203)\b.*)", e.output)
        if aot and reason:
            raise Skip(f"NativeAOT unavailable: {reason[1]}")
        raise
    if aot:
        return [str(work / "pub" / ("app.exe" if os.name == "nt" else "app"))], None
    return [dotnet, str(work / "pub" / "app.dll")], tool_env()


def build_dart(lang, src, work):
    dart = find(DART, "dart")
    if not dart:
        raise Skip("dart not installed (.tools/dart-sdk)")
    shutil.copy(src, work / "app.dart")
    if lang == "dart-jit":
        # A kernel snapshot, so the timed run does not include compiling the source.
        sh([dart, "compile", "kernel", "app.dart", "-o", "app.dill"], work, tool_env())
        return [dart, "run", str(work / "app.dill")], tool_env()
    sh([dart, "compile", "exe", "app.dart", "-o", "app"], work, tool_env())
    return [str(work / "app")], None


def build(lang, problem, spec, work, root=ROOT):
    """Build one target in `work`; returns its command and environment."""
    if lang not in LANGS:
        raise ValueError(lang)
    src = HERE / problem / source_name(lang, spec)
    work.mkdir(parents=True, exist_ok=True)
    if lang.startswith("haxeon"):
        return build_haxeon(lang, src, work, root)
    if lang.startswith("haxe-"):
        return build_haxe(lang, src, work, root)
    if lang.startswith("csharp"):
        return build_csharp(lang, src, work, spec)
    return build_dart(lang, src, work)


def hl_env(root, hl):
    paths = [str(hl.parent), str(root / "out"), os.environ.get("LD_LIBRARY_PATH", "")]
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
    return r.stdout, dt, mib


def revision(directory):
    if not shutil.which("git") or not (directory / ".git").exists():
        return None
    r = subprocess.run(["git", "rev-parse", "HEAD"], cwd=directory, capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def summarize(samples):
    times = [elapsed for elapsed, _ in samples]
    median = statistics.median(times)
    return dict(times=times, median=median, mad=statistics.median(abs(t - median) for t in times),
                p95=sorted(times)[math.ceil(.95 * len(times)) - 1], rss_mib=max(m for _, m in samples))


def check_sdk(root):
    # The CLI resolves compiler sources through the manifest, even in a copied SDK.
    manifest = root / "out/sdk/haxeon-sdk.toml"
    if not manifest.is_file() or f'source = "{root.as_posix()}"' not in manifest.read_text().splitlines():
        raise ValueError(f"build the SDK in {root} before comparing revisions (check {manifest})")


def metadata(root):
    hl = vm(root)
    return dict(revision=revision(root), vm_revision=revision(root / "vendor/hashlink"),
                vm_sha256=hashlib.sha256(hl.read_bytes()).hexdigest() if hl.is_file() else None)


def measure(problem, langs, tmp, size, runs, test_only, baseline=None):
    spec = PROBLEMS[problem]
    rows, ready = [], []
    targets = [(lang, ROOT, lang) for lang in langs]
    if baseline:
        targets.extend((lang, baseline, "base-" + lang) for lang in langs if lang in BASELINE_LANGS)
    for lang, root, label in targets:
        row = dict(problem=problem, lang=label, source=source_name(lang, spec))
        rows.append(row)
        try:
            cmd, env = build(lang, problem, spec, tmp / f"{problem}-{label}", root)
        except Skip as e:
            row.update(status="skip", detail=str(e))
            continue
        except RuntimeError as e:
            row.update(status="build-fail", detail=str(e))
            continue
        try:
            for args, exp in spec["tests"]:
                got, _, _ = run_once(cmd, args, env)
                if got.strip() != (HERE / problem / exp).read_bytes().strip():
                    raise RuntimeError(f"output mismatch for input '{args}'")
        except RuntimeError as e:
            row.update(status="fail", detail=str(e))
            continue
        row["status"] = "ok"
        ready.append((row, cmd, env, []))

    if test_only or not ready:
        return rows
    args = spec["bench"][size]
    hashes = set()
    for i in range(-1, runs):
        # One discarded warmup per language, then rotate who runs first.
        offset = max(0, i) % len(ready)
        for row, cmd, env, samples in ready[offset:] + ready[:offset]:
            if row["status"] != "ok":
                continue
            try:
                output, elapsed, rss = run_once(cmd, args, env)
            except RuntimeError as e:
                row.update(status="fail", detail=str(e))
                continue
            digest = hashlib.sha256(output.strip()).hexdigest()
            hashes.add(digest)
            row.update(input=args, output_sha256=digest)
            if i >= 0:
                samples.append((elapsed, rss))
    for row, _, _, samples in ready:
        if row["status"] == "ok":
            if len(hashes) != 1:
                row.update(status="fail", detail=f"benchmark outputs disagree for input '{args}'")
            else:
                row.update(summarize(samples))
    return rows


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--langs", default=",".join(LANGS), help="comma-separated list (default: %(default)s); dart means dart-aot, haxeon-dev means haxeon")
    ap.add_argument("--problems", default=",".join(PROBLEMS))
    ap.add_argument("--runs", type=int, default=5)
    ap.add_argument("--size", type=int, default=0, help="index into each problem's bench sizes")
    ap.add_argument("--test-only", action="store_true")
    ap.add_argument("--cpu", type=int, default=None, help="core to pin timed runs to (default: first performance core)")
    ap.add_argument("--no-pin", action="store_true", help="do not pin timed runs to a core")
    ap.add_argument("--baseline-root", type=Path, help="also measure Haxeon's targets from another built checkout")
    ap.add_argument("--json", default=str(ROOT / "out" / "cross-lang.json"))
    a = ap.parse_args()

    langs, problems = canonical(a.langs.split(",")), a.problems.split(",")
    if a.runs < 1:
        ap.error("--runs must be positive")
    if not set(langs) <= set(LANGS) or not set(problems) <= set(PROBLEMS):
        ap.error("unknown language or problem")
    if any(not 0 <= a.size < len(PROBLEMS[p]["bench"]) for p in problems):
        ap.error("invalid --size")
    baseline = a.baseline_root.resolve() if a.baseline_root else None
    if baseline and not (baseline / "scripts/hashlink-path.sh").is_file():
        ap.error("invalid --baseline-root")
    if baseline:
        try:
            check_sdk(ROOT)
            check_sdk(baseline)
        except ValueError as e:
            ap.error(str(e))
    PIN.clear()
    if not a.no_pin and shutil.which("taskset"):
        cpu = a.cpu if a.cpu is not None else default_cpu()
        PIN.extend(["taskset", "-c", str(cpu)])
    cores = os.cpu_count() or 1
    load_before = os.getloadavg()[0]
    if load_before > cores / 4:
        print(f"warning: load average {load_before:.1f} on {cores} cpus; other work may skew timings", file=sys.stderr)
    print(f"pinned to: {PIN[-1] if PIN else 'none'}   load: {load_before:.2f}")
    results = []
    print(f"{'problem':14}{'lang':18}{'status':12}{'median s':>10}{'MAD s':>9}{'p95 s':>9}{'rss MiB':>9}")
    with tempfile.TemporaryDirectory(prefix="xlang-") as tmp:
        for problem in problems:
            for row in measure(problem, langs, Path(tmp), a.size, a.runs, a.test_only, baseline):
                results.append(row)
                values = (f"{row['median']:10.3f}{row['mad']:9.3f}{row['p95']:9.3f}{row['rss_mib']:9.0f}"
                          if "median" in row else row.get("detail", "")[:80].partition("\n")[0])
                print(f"{problem:14}{row['lang']:18}{row['status']:12}{values}")
    load_after = os.getloadavg()[0]
    print(f"load: {load_after:.2f} (before {load_before:.2f})")
    Path(a.json).parent.mkdir(parents=True, exist_ok=True)
    Path(a.json).write_text(json.dumps(dict(runs=a.runs, size=a.size, test_only=a.test_only,
                                            order="rotating", langs=langs, system=platform.platform(), cpus=cores,
                                            **metadata(ROOT), baseline=metadata(baseline) if baseline else None,
                                            pinned_cpu=int(PIN[-1]) if PIN else None, load_before=load_before,
                                            load_after=load_after, results=results), indent=2))
    # A missing toolchain is a skip; a program that does not build or gives the wrong output fails the run.
    failed = [f"{row['problem']}/{row['lang']}" for row in results if row["status"] in ("build-fail", "fail")]
    if failed:
        print(f"FAIL: {', '.join(failed)}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
