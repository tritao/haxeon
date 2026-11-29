#!/usr/bin/env python3
"""Compile-speed benchmark: Haxeon against stock Haxe and other languages' compilers on equivalent programs.

gen.py writes the same synthetic program in every language (see its docstring); this times each compiler on it and
records peak memory, then runs the built program once and checks it prints the expected checksum.

  ./benchmarks/compile-speed/run.py                                  # sizes 100,1000; every installed toolchain
  ./benchmarks/compile-speed/run.py --sizes 2000 --only haxeon,haxe-hl,go --runs 5
  ./benchmarks/compile-speed/install-toolchains.sh                   # C#, Dart, Kotlin, Swift, TypeScript into .tools/

Every build is cold: outputs and compiler caches are removed first, and each run happens in its own transient systemd
scope (a cgroup), which is torn down afterwards, so a compile server or worker it started (the Haxeon compiler worker,
the .NET build server, MSBuild nodes) is stopped and the next run starts it again. The scope also gives
whole-process-tree numbers that a parent-process measurement misses, since those servers run detached:

  wall   the build command's own elapsed time
  cpu    user+system time of every process in the scope (above wall means the compiler ran in parallel)
  anon   peak anonymous memory of the scope: heaps and stacks of all its processes together, polled every 5 ms;
         page cache from reading sources and writing outputs is left out (it is in the JSON as `peak_total_mib`)

Builds run unpinned on all cores, because several of these compilers are parallel. Compare runs only on a quiet
machine; the load average is printed and saved.
"""
import argparse, itertools, json, os, platform, shutil, statistics, subprocess, sys, tempfile, time
from pathlib import Path

import gen

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
TOOLS = ROOT / ".tools"
HASHLINK_DIR = Path(subprocess.run([str(ROOT / "scripts" / "hashlink-path.sh")], capture_output=True, text=True).stdout.strip())
HL = HASHLINK_DIR / "hl"
HAXE = TOOLS / "haxe" / "haxe"
DOTNET = TOOLS / "dotnet" / "dotnet"
DART = TOOLS / "dart-sdk" / "bin" / "dart"
KOTLINC = TOOLS / "kotlinc" / "bin" / "kotlinc"
SWIFTC = TOOLS / "swift" / "usr" / "bin" / "swiftc"
GO = TOOLS / "go" / "bin" / "go"
TS_MODULES = TOOLS / "typescript" / "node_modules"


class Skip(Exception):
    pass


def tool(local, name):
    if local.exists():
        return str(local)
    found = shutil.which(name)
    if not found:
        raise Skip(f"{name} not installed")
    return found


def base_env(**extra):
    env = dict(os.environ, DOTNET_CLI_TELEMETRY_OPTOUT="1", DOTNET_NOLOGO="1", DOTNET_SKIP_FIRST_TIME_EXPERIENCE="1",
               DOTNET_ROOT=str(TOOLS / "dotnet"), NUGET_PACKAGES=str(TOOLS / "nuget"), GOTOOLCHAIN="local",
               GOFLAGS="-mod=mod -buildvcs=false", CARGO_TERM_COLOR="never", HAXE_STD_PATH=str(TOOLS / "haxe" / "std"),
               HAXEON_NATIVE_READY="1")
    env.update(extra)
    return env


def hl_env():
    return base_env(LD_LIBRARY_PATH=":".join([str(HASHLINK_DIR), str(ROOT / "out"), os.environ.get("LD_LIBRARY_PATH", "")]))


def remove(*paths):
    for path in paths:
        if path.is_dir():
            shutil.rmtree(path)
        elif path.exists():
            path.unlink()


def file_list(work, pattern, name="files.txt"):
    files = sorted(str(p.relative_to(work)) for p in (work / "src").rglob(pattern))
    (work / name).write_text("\n".join(files) + "\n")
    return "@" + name


class Entry:
    """One compiler configuration: `source` names the generated tree it builds (a gen.LANGS name)."""
    source = None
    mode = "build"  # "check" (front end only, no output) or "build" (a debug artifact)

    def setup(self, work):
        """Untimed, once per size: anything a cold build may assume, such as restored package metadata."""

    def clean(self, work):
        """Untimed, before every run: removes outputs and caches so the run is cold."""

    def command(self, work):
        raise NotImplementedError

    def env(self, work):
        return base_env()

    def run_command(self, work):
        """The built program, or None when the mode produces nothing to run."""
        return None

    def version(self):
        return ""


def first_line(cmd, env=None):
    r = subprocess.run(cmd, capture_output=True, text=True, env=env or base_env())
    return ((r.stdout or r.stderr).strip().splitlines() or [""])[0]


class Haxeon(Entry):
    source = "haxe"

    def __init__(self, self_hosted=False):
        self.self_hosted = self_hosted
        self.name = "haxeon-self-hosted" if self_hosted else "haxeon"

    def setup(self, work):
        if not HL.exists():
            raise Skip("run scripts/build-native.sh")

    def clean(self, work):
        remove(work / "build")

    def command(self, work):
        return [str(ROOT / "scripts" / "haxeon"), "build", "--timings"] + (["--self-hosted"] if self.self_hosted else [])

    def env(self, work):
        return hl_env()

    def run_command(self, work):
        return [str(HL), "build/host/main.hl"]

    def version(self):
        return "haxeon " + subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--short", "HEAD"], capture_output=True, text=True).stdout.strip()


class Haxe(Entry):
    source = "haxe"

    def __init__(self, target, mode):
        self.target, self.mode = target, mode
        self.name = f"haxe-{target}" + ("-check" if mode == "check" else "")

    def setup(self, work):
        tool(HAXE, "haxe")
        if self.target == "hl" and self.mode == "build" and not HL.exists():
            raise Skip("run scripts/build-native.sh")

    def clean(self, work):
        remove(work / "out.hl", work / "out.js")

    def command(self, work):
        cmd = [tool(HAXE, "haxe"), "-cp", "src", "-m", "Main", f"--{self.target}", f"out.{self.target}"]
        return cmd + (["--no-output"] if self.mode == "check" else [])

    def env(self, work):
        return hl_env()

    def run_command(self, work):
        if self.mode == "check":
            return None
        return [str(HL), "out.hl"] if self.target == "hl" else ["node", "out.js"]

    def version(self):
        return "haxe " + first_line([tool(HAXE, "haxe"), "--version"])


class Go(Entry):
    name, source = "go", "go"

    def setup(self, work):
        go = tool(GO, "go")
        # A cold build here means the project's packages; the standard library comes prebuilt with every other
        # toolchain, so each run starts from a cache that holds only the standard packages the program imports.
        seed = work.parent / "go-seed-cache"
        if not seed.exists():
            probe = work.parent / "go-seed"
            probe.mkdir(exist_ok=True)
            (probe / "go.mod").write_text("module seed\n")
            (probe / "main.go").write_text('package main\n\nimport (\n\t"fmt"\n\t"strconv"\n\t"strings"\n)\n\n'
                                           'func main() {\n\tvar b strings.Builder\n\tb.WriteString(strconv.Itoa(1))\n'
                                           '\tfmt.Println(b.String(), map[string]int{})\n}\n')
            subprocess.run([go, "build", "-o", "seed", "."], cwd=probe, env=base_env(GOCACHE=str(seed)), check=True)
        self.seed = seed

    def clean(self, work):
        remove(work / "app", work / ".gocache")
        shutil.copytree(self.seed, work / ".gocache")

    def command(self, work):
        return [tool(GO, "go"), "build", "-o", "app", "."]

    def env(self, work):
        return base_env(GOCACHE=str(work / ".gocache"))

    def run_command(self, work):
        return ["./app"]

    def version(self):
        return first_line([tool(GO, "go"), "version"])


class Rust(Entry):
    source = "rust"

    def __init__(self, mode):
        self.mode = mode
        self.name = "rust-check" if mode == "check" else "rust"

    def setup(self, work):
        tool(Path("/nonexistent"), "cargo")

    def clean(self, work):
        remove(work / "target")

    def command(self, work):
        return ["cargo", "check" if self.mode == "check" else "build", "--offline", "-q"]

    def run_command(self, work):
        return None if self.mode == "check" else ["target/debug/bench"]

    def version(self):
        return first_line(["rustc", "--version"])


class Java(Entry):
    name, source = "java", "java"

    def setup(self, work):
        tool(Path("/nonexistent"), "javac")
        file_list(work, "*.java")

    def clean(self, work):
        remove(work / "out")

    def command(self, work):
        return ["javac", "-d", "out", "@files.txt"]

    def run_command(self, work):
        return ["java", "-cp", "out", "Main"]

    def version(self):
        return first_line(["javac", "-version"])


class CSharp(Entry):
    name, source = "csharp", "csharp"

    def setup(self, work):
        dotnet = tool(DOTNET, "dotnet")
        subprocess.run([dotnet, "restore", "-v", "q", "--nologo"], cwd=work, env=base_env(), check=True,
                       stdout=subprocess.DEVNULL)

    def clean(self, work):
        remove(work / "bin", work / "obj" / "Debug")

    def command(self, work):
        return [tool(DOTNET, "dotnet"), "build", "--no-restore", "-v", "q", "--nologo"]

    def run_command(self, work):
        return [tool(DOTNET, "dotnet"), "bin/Debug/net9.0/bench.dll"]

    def version(self):
        return "dotnet " + first_line([tool(DOTNET, "dotnet"), "--version"])


class Dart(Entry):
    source = "dart"

    def __init__(self, kind):
        self.kind = kind
        self.name = f"dart-{kind}"

    def setup(self, work):
        subprocess.run([tool(DART, "dart"), "--disable-analytics"], capture_output=True)

    def clean(self, work):
        remove(work / "out")

    def command(self, work):
        (work / "out").mkdir(exist_ok=True)
        output = "out/main.dill" if self.kind == "kernel" else "out/app"
        return [tool(DART, "dart"), "compile", self.kind, "lib/main.dart", "-o", output]

    def run_command(self, work):
        return [tool(DART, "dart"), "out/main.dill"] if self.kind == "kernel" else ["out/app"]

    def version(self):
        return first_line([tool(DART, "dart"), "--version"])


class Kotlin(Entry):
    name, source = "kotlin", "kotlin"

    def setup(self, work):
        tool(KOTLINC, "kotlinc")
        file_list(work, "*.kt")

    def clean(self, work):
        remove(work / "out")

    def command(self, work):
        return [tool(KOTLINC, "kotlinc"), "-d", "out", "@files.txt"]

    def env(self, work):
        # The launcher's default JAVA_OPTS caps the heap at 256 MB; give it the JVM default like javac has.
        return base_env(JAVA_OPTS="-Xss2m")

    def run_command(self, work):
        stdlib = Path(tool(KOTLINC, "kotlinc")).resolve().parent.parent / "lib" / "kotlin-stdlib.jar"
        return ["java", "-cp", f"out:{stdlib}", "MainKt"]

    def version(self):
        return first_line([tool(KOTLINC, "kotlinc"), "-version"])


class Swift(Entry):
    source = "swift"

    def __init__(self, mode):
        self.mode = mode
        self.name = "swift-check" if mode == "check" else "swift"

    def setup(self, work):
        tool(SWIFTC, "swiftc")
        file_list(work, "*.swift")

    def clean(self, work):
        remove(work / "out")

    def command(self, work):
        swiftc = tool(SWIFTC, "swiftc")
        if self.mode == "check":
            return [swiftc, "-typecheck", "-module-name", "app", "@files.txt"]
        (work / "out").mkdir(exist_ok=True)
        return [swiftc, "-Onone", "-g", "-j", str(os.cpu_count() or 1), "-module-name", "app", "-o", "out/app", "@files.txt"]

    def env(self, work):
        lib = Path(tool(SWIFTC, "swiftc")).resolve().parent.parent / "lib" / "swift" / "linux"
        return base_env(LD_LIBRARY_PATH=f"{lib}:{os.environ.get('LD_LIBRARY_PATH', '')}")

    def run_command(self, work):
        return None if self.mode == "check" else ["out/app"]

    def version(self):
        return first_line([tool(SWIFTC, "swiftc"), "--version"])


class TypeScript(Entry):
    """`tsc` is TypeScript 7, the native compiler; `tsc6` is TypeScript 6, the last one written in JavaScript."""
    source = "typescript"

    def __init__(self, compiler, mode):
        self.compiler, self.mode = compiler, mode
        self.name = compiler + ("-check" if mode == "check" else "")

    def tsc(self):
        if self.compiler == "tsc6":
            path = TS_MODULES / "typescript6" / "bin" / "tsc"
            if not path.exists():
                raise Skip("run install-toolchains.sh typescript")
            return ["node", str(path)]
        return [tool(TS_MODULES / ".bin" / "tsc", "tsc")]

    def setup(self, work):
        self.tsc()

    def clean(self, work):
        remove(work / "out")

    def command(self, work):
        return self.tsc() + ["-p", "."] + (["--noEmit"] if self.mode == "check" else [])

    def run_command(self, work):
        return None if self.mode == "check" else ["node", "out/main.js"]

    def version(self):
        return f"{self.compiler} " + first_line(self.tsc() + ["-v"])


ENTRIES = [Haxeon(), Haxeon(self_hosted=True), Haxe("hl", "build"), Haxe("hl", "check"), Haxe("js", "build"), Go(), Rust("build"),
           Rust("check"), Java(), CSharp(), Dart("kernel"), Dart("exe"), Kotlin(), Swift("build"),
           TypeScript("tsc", "build"), TypeScript("tsc", "check"), TypeScript("tsc6", "build"),
           TypeScript("tsc6", "check")]

SCOPES = itertools.count()


def read_kv(path):
    try:
        return {k: int(v) for k, v in (line.split() for line in path.read_text().splitlines())}
    except (OSError, ValueError):
        return {}


def measure(cmd, cwd, env, timeout):
    """Runs cmd in its own systemd scope; returns wall/cpu seconds and peak memory of the whole scope."""
    unit = f"compile-bench-{os.getpid()}-{next(SCOPES)}"
    status, log = cwd / ".bench-status", cwd / ".bench-log"
    remove(status)
    # The shell stays in the scope after the build so the cgroup's counters can be read before it is torn down.
    script = ('s=$EPOCHREALTIME; "$@" > "$BENCH_LOG" 2>&1; rc=$?; e=$EPOCHREALTIME; '
              'echo "$rc $s $e" > "$BENCH_STATUS.tmp"; mv "$BENCH_STATUS.tmp" "$BENCH_STATUS"; exec sleep 86400')
    proc = subprocess.Popen(["systemd-run", "--user", "--scope", "--quiet", f"--unit={unit}",
                             "-p", "MemoryAccounting=yes", "-p", "CPUAccounting=yes",
                             "--", "bash", "-c", script, "bench", *cmd],
                            cwd=cwd, env=dict(env, BENCH_LOG=str(log), BENCH_STATUS=str(status)),
                            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    cgroup, peak_anon, deadline = None, 0, time.monotonic() + timeout
    try:
        while not status.exists():
            if cgroup is None:
                try:
                    path = Path("/sys/fs/cgroup" + Path(f"/proc/{proc.pid}/cgroup").read_text().strip().split("::", 1)[1])
                    if path.name == unit + ".scope":
                        cgroup = path
                except (OSError, IndexError):
                    pass
            else:
                peak_anon = max(peak_anon, read_kv(cgroup / "memory.stat").get("anon", 0))
            if proc.poll() is not None and not status.exists():
                raise RuntimeError("systemd-run failed: " + proc.stderr.read().decode(errors="replace")[-400:])
            if time.monotonic() > deadline:
                raise RuntimeError(f"timed out after {timeout}s")
            time.sleep(0.005)
        if cgroup is None:
            raise RuntimeError("build finished before its cgroup was seen")
        peak_anon = max(peak_anon, read_kv(cgroup / "memory.stat").get("anon", 0))
        cpu = read_kv(cgroup / "cpu.stat")
        peak_total = int((cgroup / "memory.peak").read_text())
    finally:
        subprocess.run(["systemctl", "--user", "stop", unit + ".scope"], capture_output=True)
        proc.wait()
    # $EPOCHREALTIME follows the locale's decimal separator.
    rc, start, end = status.read_text().replace(",", ".").split()
    result = dict(wall=float(end) - float(start), cpu=cpu.get("usage_usec", 0) / 1e6,
                  user=cpu.get("user_usec", 0) / 1e6, sys=cpu.get("system_usec", 0) / 1e6,
                  peak_anon_mib=peak_anon / 2**20, peak_total_mib=peak_total / 2**20)
    if rc != "0":
        raise RuntimeError(f"exit status {rc}: " + log.read_text(errors="replace")[-1500:])
    return result


def verify(entry, work, want):
    cmd = entry.run_command(work)
    if cmd is None:
        return
    r = subprocess.run(cmd, cwd=work, env=entry.env(work), capture_output=True, text=True, timeout=600)
    if r.returncode or r.stdout.strip() != want:
        raise RuntimeError(f"program printed {r.stdout.strip()!r} (exit {r.returncode}), expected {want!r}: {r.stderr[-400:]}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--sizes", default="100,1000", help="comma list of unit counts (about 80 lines per unit)")
    ap.add_argument("--only", help="comma list of entry names; default every installed one")
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--warmup", type=int, default=1, help="discarded runs first (file cache, tool caches)")
    ap.add_argument("--timeout", type=int, default=1800)
    ap.add_argument("--work", help="directory for generated projects (default: a temporary one, removed after)")
    ap.add_argument("--json", default=str(ROOT / "out" / "compile-speed.json"))
    ap.add_argument("--list", action="store_true", help="list entry names")
    a = ap.parse_args()
    if a.list:
        print("\n".join(e.name for e in ENTRIES))
        return
    entries = ENTRIES
    if a.only:
        names = a.only.split(",")
        unknown = set(names) - {e.name for e in ENTRIES}
        if unknown:
            sys.exit(f"unknown entries: {', '.join(sorted(unknown))} (see --list)")
        entries = [e for e in ENTRIES if e.name in names]

    cores = os.cpu_count() or 1
    load = os.getloadavg()[0]
    if load > cores / 4:
        print(f"warning: load average {load:.1f} on {cores} cpus; other work will skew these numbers", file=sys.stderr)
    work_root = Path(a.work) if a.work else Path(tempfile.mkdtemp(prefix="compile-speed-"))
    report = dict(machine=dict(cpu=platform.processor() or platform.machine(), cores=cores,
                               mem_gib=round(os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / 2**30, 1),
                               kernel=platform.release()),
                  load_start=load, runs=a.runs, versions={}, results=[])
    failed = False
    try:
        for size in map(int, a.sizes.split(",")):
            gen_dir = work_root / f"gen-{size}"
            sources = sorted({e.source for e in entries})
            lines = gen.generate(size, gen_dir, sources)
            want = gen.expected(size)
            print(f"\n{size} units (checksum {want}), load {os.getloadavg()[0]:.1f}")
            print(f"{'entry':16}{'lines':>9}{'wall s':>9}{'cpu s':>9}{'anon MiB':>10}{'klines/s':>10}  status")
            for entry in entries:
                row = dict(entry=entry.name, units=size, lines=lines[entry.source], mode=entry.mode)
                work = work_root / f"run-{size}" / entry.name
                remove(work)
                shutil.copytree(gen_dir / entry.source, work)
                try:
                    entry.setup(work)
                    if entry.name not in report["versions"]:
                        report["versions"][entry.name] = entry.version()
                    samples = []
                    for i in range(a.warmup + a.runs):
                        entry.clean(work)
                        sample = measure(entry.command(work), work, entry.env(work), a.timeout)
                        if i >= a.warmup:
                            samples.append(sample)
                    verify(entry, work, str(want))
                except Skip as e:
                    row.update(status="skip", detail=str(e))
                except (RuntimeError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as e:
                    row.update(status="fail", detail=str(e))
                    failed = True
                else:
                    med = {k: statistics.median(s[k] for s in samples) for k in samples[0]}
                    row.update(status="ok", samples=samples, **med)
                report["results"].append(row)
                if row["status"] == "ok":
                    print(f"{entry.name:16}{row['lines']:>9}{row['wall']:>9.2f}{row['cpu']:>9.2f}"
                          f"{row['peak_anon_mib']:>10.0f}{row['lines'] / row['wall'] / 1000:>10.1f}  ok", flush=True)
                else:
                    detail = row["detail"].strip().splitlines()
                    print(f"{entry.name:16}{row['lines']:>9}{'':>38}  {row['status']}: {detail[-1] if detail else ''}", flush=True)
                    if row["status"] == "fail":
                        print("    " + "\n    ".join(detail[-12:]), file=sys.stderr)
                if not a.work:
                    remove(work)
    finally:
        report["load_end"] = os.getloadavg()[0]
        Path(a.json).parent.mkdir(parents=True, exist_ok=True)
        Path(a.json).write_text(json.dumps(report, indent=2) + "\n")
        if not a.work:
            shutil.rmtree(work_root, ignore_errors=True)
    print(f"\nwrote {a.json}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
