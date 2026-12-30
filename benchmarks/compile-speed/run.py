#!/usr/bin/env python3
"""Compile-speed benchmark: Haxeon against stock Haxe and other languages' compilers on equivalent programs.

gen.py writes the same synthetic program in every language (see its docstring); this times each compiler on it and
records peak memory, then runs the built program once and checks it prints the expected checksum.

  ./benchmarks/compile-speed/run.py                                  # sizes 100,1000; every installed toolchain
  ./benchmarks/compile-speed/run.py --sizes 2000 --only haxeon,haxe-hl,go --runs 5
  ./benchmarks/compile-speed/run.py --mode incremental --sizes 1000  # warm rebuilds only: no-op, body and signature edits
  ./benchmarks/compile-speed/install-toolchains.sh                   # C#, Dart, Kotlin, Swift, TypeScript, tsrs, Blood, Zig, Nim, Porffor into .tools/

A cold build (--mode cold, the default) removes outputs and compiler caches first, and each run happens in its own
transient systemd scope (a cgroup), which is torn down afterwards, so a compile server or worker it started (the Haxeon compiler worker,
the .NET build server, MSBuild nodes) is stopped and the next run starts it again. The scope also gives
whole-process-tree numbers that a parent-process measurement misses, since those servers run detached:

  wall   the build command's own elapsed time
  cpu    user+system time of every process in the scope (above wall means the compiler ran in parallel)
  anon   peak anonymous memory of the scope: heaps and stacks of all its processes together, polled every 5 ms;
         page cache from reading sources and writing outputs is left out (it is in the JSON as `peak_total_mib`)

--mode incremental times rebuilds instead, in a session per toolchain that keeps its servers and caches warm: nothing
changed, one function's body edited, one function's signature and its caller edited, and a type every unit uses edited.
Every rebuilt program must print the checksum of its edit. See the README's "Edit mode". --mode both does both.

Builds run unpinned on all cores, because several of these compilers are parallel. Compare runs only on a quiet
machine; the load average is printed and saved.
"""
import argparse, importlib.util, itertools, json, os, platform, select, shlex, shutil, socket, statistics, struct, subprocess, sys, tempfile, threading, time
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
TSRS = TOOLS / "tsrs" / "bin" / "tsrs"
BLOOD = TOOLS / "blood" / "bin" / "blood"
ZIG = TOOLS / "zig" / "zig"
NIM = TOOLS / "nim" / "bin" / "nim"
PORFFOR = TOOLS / "porffor" / "bin" / "porf"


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


def hl_env(**extra):
    return base_env(LD_LIBRARY_PATH=":".join([str(HASHLINK_DIR), str(ROOT / "out"), os.environ.get("LD_LIBRARY_PATH", "")]),
                    **extra)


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
    max_units = None  # the largest program the compiler can be asked to build; larger sizes are skipped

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

    def __init__(self, mode="build", self_hosted=False, one_shot=False):
        self.mode, self.self_hosted, self.one_shot = mode, self_hosted, one_shot
        self.name = ("haxeon" + ("-self-hosted" if self_hosted else "") + ("-one-shot" if one_shot else "")
                     + ("-check" if mode == "check" else ""))

    def setup(self, work):
        if not HL.exists():
            raise Skip("run scripts/build-native.sh")

    def clean(self, work):
        remove(work / "build", work / ".digests")

    def command(self, work):
        return [str(ROOT / "scripts" / "haxeon"), self.mode, "--timings"] + (["--self-hosted"] if self.self_hosted else [])

    def env(self, work):
        # The CLI's store of file digests, which a user's next build reuses, kept with the project instead of the user's.
        # A build's compile server stays for the next edit, with what it keeps for it; a one-shot build has none, as in CI.
        return hl_env(HAXEON_DIGEST_STORE=str(work / ".digests"), HAXEON_COMPILER_SERVER="0" if self.one_shot else "1")

    def run_command(self, work):
        return None if self.mode == "check" else [str(HL), "build/host/main.hl"]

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
    # Its incremental rebuild follows a changed declaration through every file that imports it by recursion
    # (handleDtsMayChangeOfFileAndExportsOfFile), which at 3000 units overflows V8's default stack of about 1 MB. In KB, within
    # the 8 MB a main thread has; node refuses this option in NODE_OPTIONS.
    STACK = "--stack-size=3900"

    def __init__(self, compiler, mode):
        self.compiler, self.mode = compiler, mode
        self.name = compiler + ("-check" if mode == "check" else "")

    def tsc(self):
        if self.compiler == "tsc6":
            path = TS_MODULES / "typescript6" / "bin" / "tsc"
            if not path.exists():
                raise Skip("run install-toolchains.sh typescript")
            return ["node", self.STACK, str(path)]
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


class Tsrs(TypeScript):
    """tsrs, the Rust port of TypeScript 7: the same command line and output as `tsc`. `fast` adds its own `--fast` preset
    (adaptive checker counts, more caches), which may report diagnostics in a different order than TypeScript."""

    def __init__(self, mode, fast=False):
        super().__init__("tsrs", mode)
        self.fast = fast
        self.name = "tsrs" + ("-fast" if fast else "") + ("-check" if mode == "check" else "")

    def tsc(self):
        return [tool(TSRS, "tsrs")]

    def command(self, work):
        return super().command(work) + ["--fast", "true" if self.fast else "false"]


class Blood(Entry):
    """Blood's self-hosted compiler, which writes LLVM IR for the whole program and runs LLVM 18's llc and clang on it.
    `--no-parallel` because its parallel code generation, on by default above 200 functions, writes IR llc rejects when
    a `&dyn` cast is in it."""
    source = "blood"
    # Its time and memory grow faster than the program: 200 units take 5 GB, and 1000 would not fit a CI runner.
    max_units = 100

    def __init__(self, mode):
        self.mode = mode
        self.name = "blood-check" if mode == "check" else "blood"

    def setup(self, work):
        tool(BLOOD, "blood")
        for llvm in ("llc-18", "clang-18"):
            if not shutil.which(llvm):
                raise Skip(f"{llvm} not installed (on Ubuntu 24.04: apt install llvm-18 clang-18)")

    def clean(self, work):
        remove(work / "out", work / "build", work / ".blood-cache")

    def command(self, work):
        if self.mode == "check":
            return [tool(BLOOD, "blood"), "check", "src/main.blood"]
        (work / "out").mkdir(exist_ok=True)
        return [tool(BLOOD, "blood"), "build", "--no-parallel", "--build-dir", "build", "src/main.blood", "-o", "out/app"]

    def env(self, work):
        # Its cache of whole-program IR, kept with the project instead of in the user's ~/.blood.
        return base_env(BLOOD_CACHE=str(work / ".blood-cache"))

    def run_command(self, work):
        return None if self.mode == "check" else ["out/app"]

    def version(self):
        commit = BLOOD.parent.parent / "COMMIT"
        return first_line([tool(BLOOD, "blood"), "version"]) + (f" ({commit.read_text()[:10]})" if commit.exists() else "")


class Zig(Entry):
    """`zig build-exe` in its default, Debug, mode: the self-hosted x86_64 backend, without LLVM. It compiles what a program
    uses of the standard library with the program, and without `-fincremental` a new process compiles all of it again."""
    source = "zig"

    def __init__(self, mode):
        self.mode = mode
        self.name = "zig-check" if mode == "check" else "zig"

    def setup(self, work):
        zig = tool(ZIG, "zig")
        # As for Go: each cold build starts from a global cache that holds what the toolchain builds once (compiler_rt).
        seed = work.parent / "zig-seed-cache"
        if not seed.exists():
            probe = work.parent / "zig-seed"
            probe.mkdir(exist_ok=True)
            (probe / "main.zig").write_text("pub fn main() void {}\n")
            subprocess.run([zig, "build-exe", "main.zig", "--cache-dir", "cache", "--global-cache-dir", str(seed)],
                           cwd=probe, env=base_env(), check=True, capture_output=True)
        self.seed = seed

    def clean(self, work):
        remove(work / "out", work / ".zig-cache", work / ".zig-global")
        shutil.copytree(self.seed, work / ".zig-global")

    def compile(self):
        return [tool(ZIG, "zig"), "build-exe", "src/main.zig", "--name", "app", "--cache-dir", ".zig-cache",
                "--global-cache-dir", ".zig-global"]

    def command(self, work):
        if self.mode == "check":
            return self.compile() + ["-fno-emit-bin"]
        (work / "out").mkdir(exist_ok=True)
        return self.compile() + ["-femit-bin=out/app"]

    def run_command(self, work):
        return None if self.mode == "check" else ["out/app"]

    def version(self):
        return "zig " + first_line([tool(ZIG, "zig"), "version"])


class Nim(Entry):
    """`nim c` in its default, debug, mode: Nim to C, compiled by gcc on all cores. A rebuild runs the front end again and
    reuses the objects in nimcache of the C files that did not change."""
    source = "nim"

    def __init__(self, mode):
        self.mode = mode
        self.name = "nim-check" if mode == "check" else "nim"

    def setup(self, work):
        tool(NIM, "nim")
        if not shutil.which("gcc"):
            raise Skip("gcc not installed, which Nim compiles with")

    def clean(self, work):
        remove(work / "out", work / "nimcache")

    def command(self, work):
        options = ["--mm:orc", "--hints:off"]
        if self.mode == "check":
            return [tool(NIM, "nim"), "check", *options, "src/main.nim"]
        return [tool(NIM, "nim"), "c", *options, "--nimcache:nimcache", "--out:out/app", "src/main.nim"]

    def run_command(self, work):
        return None if self.mode == "check" else ["out/app"]

    def version(self):
        return first_line([tool(NIM, "nim"), "--version"])


class Porffor(Entry):
    """`porf native -O0`: TypeScript/JavaScript compiled ahead of time to split C units and linked by clang (or cc).
    A rebuild reuses the objects in `$HOME/.cache/porffor/build/` of the C units that did not change."""
    name, source = "porffor", "typescript"

    def setup(self, work):
        tool(PORFFOR, "porf")
        if not (shutil.which("clang") or shutil.which("cc")):
            raise Skip("clang or cc not installed, which Porffor compiles with")

    def clean(self, work):
        remove(work / "out", work / ".porf-home")

    def command(self, work):
        (work / "out").mkdir(exist_ok=True)
        return [tool(PORFFOR, "porf"), "native", "-O0", "src/main.ts", "-o", "out/app"]

    def env(self, work):
        # Its cache of compiled C units (~/.cache/porffor/build), kept with the project instead of in the user's HOME.
        return base_env(HOME=str(work / ".porf-home"))

    def run_command(self, work):
        return ["out/app"]

    def version(self):
        return "porffor " + first_line([tool(PORFFOR, "porf"), "--version"])


def check_size(entry, size):
    if entry.max_units and size > entry.max_units:
        raise Skip(f"measured up to {entry.max_units} units only (see the README)")


ENTRIES = [Haxeon(), Haxeon(one_shot=True), Haxeon("check"), Haxeon(self_hosted=True), Haxe("hl", "build"), Haxe("hl", "check"), Haxe("js", "build"), Go(), Rust("build"),
           Rust("check"), Java(), CSharp(), Dart("kernel"), Dart("exe"), Kotlin(), Swift("build"),
           TypeScript("tsc", "build"), TypeScript("tsc", "check"), TypeScript("tsc6", "build"),
           TypeScript("tsc6", "check"), Tsrs("build"), Tsrs("check"), Tsrs("build", fast=True), Tsrs("check", fast=True),
           Blood("build"), Blood("check"), Zig("build"), Zig("check"), Nim("build"), Nim("check"), Porffor()]

SCOPES = itertools.count()


def read_kv(path):
    try:
        return {k: int(v) for k, v in (line.split() for line in path.read_text().splitlines())}
    except (OSError, ValueError):
        return {}


def scope_prefix(unit, pin=()):
    """The command prefix that runs a program in a new transient systemd scope named `unit`, with its memory and cpu
    accounted, on the cpus `pin` (a taskset prefix) names."""
    return ["systemd-run", "--user", "--scope", "--quiet", f"--unit={unit}", "-p", "MemoryAccounting=yes",
            "-p", "CPUAccounting=yes", "--", *pin]


def scope_unit():
    return f"compile-bench-{os.getpid()}-{next(SCOPES)}"


class Cgroup:
    """The cgroup of the transient systemd scope `unit` that `proc` was started in (scope_prefix): its memory and cpu over a
    build, and the processes in it; stopping it stops all of them.

    A build's sample: wall from its start to its end; cpu as the user and system time of every process in the scope over it;
    peak anonymous memory of the scope over it, polled every 5 ms; and the scope's anonymous memory once it ended, which is
    what the servers it kept hold (`resident`)."""

    def __init__(self, unit, proc):
        self.unit, self.proc = unit, proc
        self.cgroup, deadline = None, time.monotonic() + 30
        while self.cgroup is None:
            try:
                path = Path("/sys/fs/cgroup" + Path(f"/proc/{self.proc.pid}/cgroup").read_text().strip().split("::", 1)[1])
                if path.name == self.unit + ".scope":
                    self.cgroup = path
            except (OSError, IndexError):
                pass
            if self.proc.poll() is not None:
                raise RuntimeError("systemd-run failed: " + self.output())
            if time.monotonic() > deadline:
                self.stop()
                raise RuntimeError("the scope's cgroup did not appear")
            time.sleep(0.005)

    def output(self):
        return self.proc.stderr.read()[-400:] if self.proc.stderr else ""

    def anon(self):
        return read_kv(self.cgroup / "memory.stat").get("anon", 0)

    def wait(self, done, timeout):
        """Polls the scope's memory until done() holds; returns the peak anonymous bytes seen."""
        peak, deadline = 0, time.monotonic() + timeout
        while True:
            peak = max(peak, self.anon())
            if done():
                return max(peak, self.anon())
            if self.proc.poll() is not None:
                raise RuntimeError(f"the scope's program left (exit {self.proc.returncode}): " + self.output())
            if time.monotonic() > deadline:
                raise RuntimeError(f"timed out after {timeout}s")
            time.sleep(0.005)

    def sample(self, start, end, before, after, peak):
        cpu = {k: (after.get(k, 0) - before.get(k, 0)) / 1e6 for k in ("usage_usec", "user_usec", "system_usec")}
        return dict(wall=end - start, cpu=cpu["usage_usec"], user=cpu["user_usec"], sys=cpu["system_usec"],
                    peak_anon_mib=peak / 2**20, resident_anon_mib=self.anon() / 2**20)

    def processes(self):
        """The programs running in the scope besides its shell, the servers a session kept: each executable's name, and for
        a runtime that runs a program file (dotnet, java, node, dartaotruntime) that file's too."""
        names = set()
        for pid in (self.cgroup / "cgroup.procs").read_text().split():
            try:
                args = Path(f"/proc/{pid}/cmdline").read_bytes().decode(errors="replace").split("\0")
            except OSError:
                continue
            name = Path(args[0]).name
            program = next((Path(a).name for a in args[1:] if Path(a).suffix in (".dll", ".jar", ".js", ".snapshot")), "")
            names.add(f"{name} {program}".strip())
        return sorted(names - {"bash", "taskset", "sleep"})

    def stop(self):
        subprocess.run(["systemctl", "--user", "stop", self.unit + ".scope"], capture_output=True)
        self.proc.wait()


class Scope(Cgroup):
    """A transient systemd scope holding a shell that runs the commands it is given one at a time, so that a server one
    command starts is still there, and still counted, for the next."""

    def __init__(self, cwd, env, pin=()):
        unit = scope_unit()
        self.status, self.log = cwd / ".bench-status", cwd / ".bench-log"
        script = ('while IFS= read -r line; do s=$EPOCHREALTIME; eval "$line" > "$BENCH_LOG" 2>&1 < /dev/null; rc=$?; '
                  'e=$EPOCHREALTIME; echo "$rc $s $e" > "$BENCH_STATUS.tmp"; mv "$BENCH_STATUS.tmp" "$BENCH_STATUS"; done')
        super().__init__(unit, subprocess.Popen(scope_prefix(unit, pin) + ["bash", "-c", script], cwd=cwd,
                                                env=dict(env, BENCH_LOG=str(self.log), BENCH_STATUS=str(self.status)),
                                                stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                                                text=True))

    def run(self, cmd, timeout, prepare=None, line=None):
        """Runs cmd (or a shell `line`) in the scope; returns its sample, timed from `prepare` (the edit it times) when
        given. Raises on a non-zero exit."""
        remove(self.status)
        before = read_kv(self.cgroup / "cpu.stat")
        started = time.time()
        if prepare:
            prepare()
        self.proc.stdin.write((line or shlex.join(cmd)) + "\n")
        self.proc.stdin.flush()
        peak = self.wait(self.status.exists, timeout)
        after = read_kv(self.cgroup / "cpu.stat")
        # $EPOCHREALTIME follows the locale's decimal separator.
        rc, start, end = self.status.read_text().replace(",", ".").split()
        if rc != "0":
            raise RuntimeError(f"exit status {rc}: " + self.log.read_text(errors="replace")[-1500:])
        return self.sample(started if prepare else float(start), float(end), before, after, peak)


def measure(cmd, cwd, env, timeout):
    """Runs cmd in its own systemd scope; returns wall/cpu seconds and peak memory of the whole scope."""
    scope = Scope(cwd, env)
    try:
        result = scope.run(cmd, timeout)
        result["peak_total_mib"] = int((scope.cgroup / "memory.peak").read_text()) / 2**20
    finally:
        scope.stop()
    del result["resident_anon_mib"]
    return result


def verify(entry, work, want):
    cmd = entry.run_command(work)
    if cmd is None:
        return
    r = subprocess.run(cmd, cwd=work, env=entry.env(work), capture_output=True, text=True, timeout=600)
    if r.returncode or r.stdout.strip() != want:
        raise RuntimeError(f"program printed {r.stdout.strip()!r} (exit {r.returncode}), expected {want!r}: {r.stderr[-400:]}")


# --- Edit mode: resident and incremental rebuilds ---

def perf_guard():
    """scripts/perf-guard.py as a module: Haxeon's edits are counted with its compile-server instrumentation."""
    spec = importlib.util.spec_from_file_location("perf_guard", ROOT / "scripts" / "perf-guard.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class EditMode:
    """One toolchain's way of rebuilding after an edit. `kind` is "resident" (a server process kept between builds),
    "incremental" (state kept on disk, a new process per build) or "live" (the running program patched); `stops_at` is what the timed build hands back. It builds the
    sources of `entry`, the cold-build entry it shares setup, environment, version and checks with."""
    # Whether a rebuild with nothing changed means anything to the mode.
    noop = True

    def __init__(self, entry, kind, stops_at, name=None):
        self.entry, self.kind, self.stops_at = entry, kind, stops_at
        self.name, self.source = name or entry.name, entry.source

    def setup(self, work):
        self.entry.setup(work)
        self.entry.clean(work)

    def env(self, work):
        return self.entry.env(work)

    def open(self, work, pin):
        """The scope the session runs in, on the cpus `pin` names."""
        return Scope(work, self.env(work), pin)

    def start(self, scope, work, timeout):
        """Untimed, once per session: the servers the mode keeps."""

    def build(self, scope, work, timeout, prepare=None):
        return scope.run(self.command(work), timeout, prepare)

    def command(self, work):
        return self.entry.command(work)

    def verify(self, scope, work, want, timeout):
        verify(self.entry, work, want)

    def stop(self, scope):
        scope.stop()


def haxeon_session_env(entry, work):
    """The environment of a session through the CLI: its compile server, and the query store and compilation unit cache that
    server reads, kept with the project. Edits are deterministic, so from the user's own caches a session would be answered
    with what an earlier run of this benchmark built."""
    return dict(entry.env(work), HAXEON_COMPILER_SESSION_DIR=str(work / ".session"), HAXEON_COMPILER_IDLE_SECONDS="86400",
                HAXEON_BUILD_CACHE=str(work / ".queries"), HAXEON_UNIT_CACHE=str(work / ".units"))


class HaxeonServer(EditMode):
    """`scripts/haxeon build` with the project's compile server kept alive between builds, as a user's is. Each build also
    counts the server's main-thread instructions:u the way scripts/perf-guard.py does: the server settled first (its work
    between requests done), then perf --per-thread attached to it around the build."""

    def __init__(self, name=None, stops_at="HashLink bytecode written by the compile server, behind the CLI"):
        super().__init__(Haxeon(), "resident", stops_at, name)
        self.guard = None

    def env(self, work):
        return haxeon_session_env(self.entry, work)

    def server(self, work):
        states = sorted((work / ".session").glob("*.json"))
        return json.loads(states[0].read_text()) if states else None

    def counted(self, work, timed):
        """timed()'s sample, with the server's instructions over it where perf can count them."""
        if self.guard is None:
            self.guard = perf_guard()
        state, counter = self.server(work), None
        if state:
            self.guard.server_request(state, {"ping": True})
            if self.guard.perf_unavailable() is None:
                counter = self.guard.ThreadCounter(state["pid"], self.guard.performance_cores()[1], work)
                counter.command("enable")
        try:
            sample = timed()
        finally:
            try:
                counts = counter.counts() if counter else {}
            except SystemExit as e:
                # A thread that never ran while counted reads `<not counted>`: the CLI found the build current from its
                # digest store and sent the server nothing.
                if "<not counted>" not in str(e):
                    raise RuntimeError(str(e))
                counts = dict(instructions=0, cycles=0)
        sample.update(counts)
        return sample

    def build(self, scope, work, timeout, prepare=None):
        sample = self.counted(work, lambda: scope.run(self.command(work), timeout, prepare))
        log = scope.log.read_text(errors="replace")
        compiled = next((line for line in log.splitlines() if line.startswith("compiler: ")), "")
        if compiled:
            sample["server_compile"] = int(compiled.split()[1]) / 1000
        return sample


class HaxeonDirect(HaxeonServer):
    """Haxeon's compile server without the CLI: `haxeon-aot serve`, the server `haxeon build` starts, kept running, and each
    build the compile request the CLI sends for this project, over the server's protocol (CompilerServerProtocol: one local
    connection per request), so no process starts per edit, as none does for the Dart frontend server's open pipe. With `vm`,
    the same server as bytecode on the VM, which serves a checkout that has no haxeon-aot."""

    def __init__(self, vm=False):
        super().__init__("haxeon-server-vm" if vm else "haxeon-server", "build/host/main.hl, the whole program's bytecode, "
                         "written by the compile server" + (" on the VM" if vm else "") + " on a direct request")
        self.vm = vm

    def setup(self, work):
        super().setup(work)
        if self.vm:
            # The server's bytecode, from the checkout's tool cache, which compiles it when the compiler's sources changed.
            built = subprocess.run([str(ROOT / "scripts" / "haxeon"), "dev", "tool-path", "cli.CompilerServer"], env=hl_env(),
                                   capture_output=True, text=True)
            if built.returncode:
                raise RuntimeError("building the compile server's bytecode failed: " + (built.stdout + built.stderr)[-1500:])
            self.bytecode = built.stdout.strip().splitlines()[-1]

    def env(self, work):
        return hl_env(HAXEON_COMPILER_IDLE_SECONDS="86400")

    def server(self, work):
        state = work / ".server.json"
        return json.loads(state.read_text()) if state.exists() else None

    def start(self, scope, work, timeout):
        aot = HASHLINK_DIR / "haxeon-aot"
        if not self.vm and not aot.exists():
            raise Skip("run scripts/haxeon dev aot")
        server = [str(HL), self.bytecode] if self.vm else [str(aot), "serve"]
        if self.guard is None:
            self.guard = perf_guard()
        # The request `haxeon build` sends for this project.
        self.arguments = self.guard.generated_request(str(work), str(ROOT / "stdlib"), "minimal")
        scope.run(None, timeout, line=f"{shlex.join(server)} .server.json > haxeon-server.log 2>&1 &")
        scope.wait(lambda: (work / ".server.json").exists(), 60)

    def build(self, scope, work, timeout, prepare=None):
        state = self.server(work)

        def timed():
            before = read_kv(scope.cgroup / "cpu.stat")
            started = time.time()
            if prepare:
                prepare()
            answer = {}
            request = threading.Thread(target=lambda: answer.update(
                responses=self.guard.server_request(state, {"arguments": self.arguments})))
            request.start()
            peak = scope.wait(lambda: not request.is_alive(), timeout)
            end = time.time()
            statuses = [r.get("status") for r in answer.get("responses", []) if "status" in r]
            if statuses != [0]:
                messages = [r.get("message", "") + r.get("diagnostics", "") for r in answer.get("responses", [])]
                raise RuntimeError(f"the compile server answered {statuses}: " + "\n".join(messages)[-1500:])
            return scope.sample(started, end, before, read_kv(scope.cgroup / "cpu.stat"), peak)
        return self.counted(work, timed)


class HaxeonLive(EditMode):
    """`haxeon run --watch` on the program, which keeps it running and patches it on each save: the live host runs the
    program's live entry points (gen.haxe_main with `live`), and every edit is compiled into a patch (HLP 12, the sections
    whose digests changed) that the running program applies without compiling its unchanged functions again. The watch is
    read as scripts/perf-guard.py's live part reads it (its LiveWatch): each edit is timed from the save to the running
    program's patch-applied event, with the stages on the way. The first build is the watch's start, up to the program
    running. A save that changes nothing starts no build, so the mode has no no-op row. To check an edit, the program prints
    the checksum from the patched code on its next tick."""
    noop = False

    def __init__(self):
        super().__init__(Haxeon(), "live", "the running program patched (HLP 12, the sections whose digests changed), from "
                         "`haxeon run --watch`", "haxeon-live")
        self.guard = None

    def setup(self, work):
        super().setup(work)
        groups = len(list((work / "src").glob("g*/Group.hx")))
        (work / "src" / "Main.hx").write_text(gen.haxe_main(groups, live=True))

    def env(self, work):
        return haxeon_session_env(self.entry, work)

    def open(self, work, pin):
        if self.guard is None:
            self.guard = perf_guard()
        unit = scope_unit()
        self.watch = self.guard.LiveWatch("haxeon", str(work), str(work), self.env(work), scope_prefix(unit, pin))
        self.opened, self.printed, self.started = time.time(), 0, False
        return Cgroup(unit, self.watch.process)

    def build(self, scope, work, timeout, prepare=None):
        before, started, result = read_kv(scope.cgroup / "cpu.stat"), time.time(), {}
        self.printed = len(self.output().splitlines())
        if not self.started:
            # The session's first build: the watch's own, up to the program running.
            self.started = True
            peak = scope.wait(self.watch.running, timeout)
            return scope.sample(self.opened, time.time(), before, read_kv(scope.cgroup / "cpu.stat"), peak)

        def save():
            try:
                result["stage"] = self.watch.save(prepare, "the edit's files")
            except SystemExit as e:
                result["error"] = str(e)
        saving = threading.Thread(target=save)
        saving.start()
        peak = scope.wait(lambda: not saving.is_alive(), timeout)
        if "error" in result:
            raise RuntimeError(result["error"] + "\n" + self.output()[-1500:])
        stage = result["stage"]
        sample = scope.sample(started, time.time(), before, read_kv(scope.cgroup / "cpu.stat"), peak)
        # Wall is the save to the patch applied; cpu and peak run on to the end of the build (the stage `rest`).
        sample["wall"] = stage["total"] / 1000
        sample.update({name: stage[name] / 1000 for name in self.guard.LIVE_STAGES + ("rest",)}, functions=stage["functions"])
        return sample

    def output(self):
        return Path(self.watch.log.name).read_text(errors="replace")

    def verify(self, scope, work, want, timeout):
        """The checksum the program prints after the build: the first line of its output that is only a number."""
        def printed():
            lines = self.output().splitlines()[self.printed:]
            return next((line.strip() for line in lines if line.strip().isdigit()), None)
        scope.wait(printed, timeout)
        if printed() != want:
            raise RuntimeError(f"the patched program printed {printed()!r}, expected {want!r}")

    def stop(self, scope):
        self.watch.stop()
        scope.stop()


class HaxeServer(EditMode):
    """Stock Haxe's compile server: `haxe --wait PORT` kept running, each build `haxe --connect PORT ...`."""

    def __init__(self):
        super().__init__(Haxe("hl", "build"), "resident", "HashLink bytecode written by the compile server")

    def start(self, scope, work, timeout):
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            self.port = probe.getsockname()[1]
        scope.run(None, timeout, line=f"{shlex.quote(tool(HAXE, 'haxe'))} --wait {self.port} > haxe-server.log 2>&1 &")

        def listening():
            try:
                socket.create_connection(("127.0.0.1", self.port), timeout=1).close()
                return True
            except OSError:
                return False
        scope.wait(listening, 30)

    def command(self, work):
        return [tool(HAXE, "haxe"), "--connect", str(self.port), "-cp", "src", "-m", "Main", "--hl", "out.hl"]


class Incremental(EditMode):
    """A command whose rebuild reads state an earlier build left on disk (`extra` appended to the cold entry's command)."""

    def __init__(self, entry, stops_at, extra=()):
        super().__init__(entry, "incremental", stops_at)
        self.extra = list(extra)

    def command(self, work):
        return self.entry.command(work) + self.extra


class CSharpServers(EditMode):
    """`dotnet build --no-restore` with the .NET build servers kept between builds: the MSBuild server (opt-in through
    DOTNET_CLI_USE_MSBUILD_SERVER), which keeps the project evaluated, and the Roslyn compiler server (VBCSCompiler)."""

    def __init__(self):
        super().__init__(CSharp(), "resident", "a debug assembly (bin/Debug/net9.0/bench.dll), from MSBuild's incremental "
                         "build on the MSBuild server and the Roslyn server")

    def env(self, work):
        # Both servers are found by names made from the user and the SDK's path, so another build on the machine may already run
        # them, outside this session's scope and its counts. A name of its own gives the session its own servers.
        name = f"compile-bench-{os.getpid()}"
        return dict(self.entry.env(work), DOTNET_CLI_USE_MSBUILD_SERVER="1", MSBUILDNODEHANDSHAKESALT=name,
                    SharedCompilationId=name)


class DartFrontendServer(EditMode):
    """The Dart frontend server (the compiler behind `dart run`, `dart compile kernel` and Flutter's hot reload) in incremental
    mode: `compile` once, then for each edit `recompile` with the changed files and `accept`. Each recompile writes a kernel
    delta holding the changed libraries; to check it, a `reset` and an empty `recompile`, untimed, write the server's whole
    program as a full kernel, which is run."""

    def __init__(self):
        super().__init__(Dart("kernel"), "resident", "a kernel delta of the changed libraries (out/delta.dill)")
        self.keys = itertools.count()

    def start(self, scope, work, timeout):
        sdk = Path(tool(DART, "dart")).resolve().parent.parent
        (work / "out").mkdir(exist_ok=True)
        fifo_in, fifo_out = work / "fs-in.fifo", work / "fs-out.fifo"
        for fifo in (fifo_in, fifo_out):
            remove(fifo)
            os.mkfifo(fifo)
        # Both opened for reading and writing, so neither side waits for the other to open.
        self.stdin, self.stdout = os.open(fifo_in, os.O_RDWR), os.open(fifo_out, os.O_RDWR)
        self.buffer, self.compiled = b"", False
        cmd = [str(sdk / "bin" / "dartaotruntime"), str(sdk / "bin" / "snapshots" / "frontend_server_aot.dart.snapshot"),
               "--sdk-root", str(sdk / "lib" / "_internal") + "/", "--platform", str(sdk / "lib" / "_internal" / "vm_platform_strong.dill"),
               "--target=vm", "--incremental", "--output-dill", "out/main.dill", "--output-incremental-dill", "out/delta.dill"]
        scope.run(None, timeout, line=f"{shlex.join(cmd)} < fs-in.fifo > fs-out.fifo 2> frontend-server.log &")

    def request(self, scope, text, timeout, prepare=None):
        """Sends one request, `text` given what `prepare` (the edit) wrote; returns the sample up to its result line
        (`<key> <dill> <errors>`)."""
        before = read_kv(scope.cgroup / "cpu.stat")
        started = time.time()
        written = prepare() if prepare else []
        os.write(self.stdin, text(written).encode())
        result = {}

        def answered():
            while select.select([self.stdout], [], [], 0)[0]:
                self.buffer += os.read(self.stdout, 1 << 16)
            while b"\n" in self.buffer:
                line, self.buffer = self.buffer.split(b"\n", 1)
                words = line.decode(errors="replace").split()
                if "key" not in result and len(words) == 2 and words[0] == "result":
                    result["key"] = words[1]
                elif "key" in result and len(words) == 3 and words[0] == result["key"]:
                    result["errors"] = int(words[2])
                    return True
            return False
        peak = scope.wait(answered, timeout)
        end = time.time()
        if result["errors"]:
            raise RuntimeError(f"the frontend server reported {result['errors']} errors: "
                               + (scope.log.parent / "frontend-server.log").read_text(errors="replace")[-1500:])
        os.write(self.stdin, b"accept\n")
        return scope.sample(started, end, before, read_kv(scope.cgroup / "cpu.stat"), peak)

    def build(self, scope, work, timeout, prepare=None):
        if not self.compiled:
            self.compiled = True
            return self.request(scope, lambda written: "compile lib/main.dart\n", timeout, prepare)
        key = f"k{next(self.keys)}"
        # The files the edit wrote, named in the request as an editor integration (an IDE, Flutter's tool) names them.
        return self.request(scope, lambda written: f"recompile {key}\n" + "".join(f"{w}\n" for w in written) + f"{key}\n",
                            timeout, prepare)

    def verify(self, scope, work, want, timeout):
        key = f"k{next(self.keys)}"
        os.write(self.stdin, b"reset\n")
        self.request(scope, lambda written: f"recompile {key}\n{key}\n", timeout)
        r = subprocess.run([tool(DART, "dart"), "out/main.dill"], cwd=work, capture_output=True, text=True, timeout=600)
        if r.returncode or r.stdout.strip() != want:
            raise RuntimeError(f"program printed {r.stdout.strip()!r} (exit {r.returncode}), expected {want!r}: {r.stderr[-400:]}")


class ZigServer(EditMode):
    """The Zig compiler kept running with incremental compilation (`build-exe -fincremental --listen=-`, what `zig build
    --watch -fincremental` runs). Each build is an `update` request of std.zig.Client's protocol; the compiler finds the
    changed files itself, patches the executable in its cache and answers with its place and the errors."""
    EXIT, UPDATE = 0, 1  # std.zig.Client.Message.Tag
    ERROR_BUNDLE, EMIT_DIGEST = 1, 2  # std.zig.Server.Message.Tag

    def __init__(self):
        super().__init__(Zig("build"), "resident", "a debug executable, patched by the compiler's incremental compilation")

    def start(self, scope, work, timeout):
        fifo_in, fifo_out = work / "zig-in.fifo", work / "zig-out.fifo"
        for fifo in (fifo_in, fifo_out):
            remove(fifo)
            os.mkfifo(fifo)
        self.stdin, self.stdout = os.open(fifo_in, os.O_RDWR), os.open(fifo_out, os.O_RDWR)
        self.buffer, self.executable = b"", None
        cmd = self.entry.compile() + ["-fincremental", "--listen=-"]
        scope.run(None, timeout, line=f"{shlex.join(cmd)} < zig-in.fifo > zig-out.fifo 2> zig-server.log &")

    def build(self, scope, work, timeout, prepare=None):
        before = read_kv(scope.cgroup / "cpu.stat")
        started = time.time()
        if prepare:
            prepare()
        os.write(self.stdin, struct.pack("<II", self.UPDATE, 0))
        errors = None

        def answered():
            nonlocal errors
            while select.select([self.stdout], [], [], 0)[0]:
                self.buffer += os.read(self.stdout, 1 << 16)
            while len(self.buffer) >= 8:
                tag, size = struct.unpack_from("<II", self.buffer)
                if len(self.buffer) < 8 + size:
                    break
                body, self.buffer = self.buffer[8:8 + size], self.buffer[8 + size:]
                if tag == self.EMIT_DIGEST:
                    # One byte of flags, then the name of the cache directory.
                    self.executable = work / ".zig-cache" / "o" / body[1:17].hex() / "app"
                elif tag == self.ERROR_BUNDLE:
                    # It ends an update; its second word counts the errors.
                    errors = struct.unpack_from("<II", body)[1]
                    return True
            return False
        peak = scope.wait(answered, timeout)
        end = time.time()
        if errors or not self.executable:
            raise RuntimeError(f"the compiler reported {errors} errors: "
                               + (work / "zig-server.log").read_text(errors="replace")[-1500:])
        return scope.sample(started, end, before, read_kv(scope.cgroup / "cpu.stat"), peak)

    def verify(self, scope, work, want, timeout):
        r = subprocess.run([str(self.executable)], capture_output=True, text=True, timeout=600)
        if r.returncode or r.stdout.strip() != want:
            raise RuntimeError(f"program printed {r.stdout.strip()!r} (exit {r.returncode}), expected {want!r}: {r.stderr[-400:]}")

    def stop(self, scope):
        os.write(self.stdin, struct.pack("<II", self.EXIT, 0))
        scope.stop()
        os.close(self.stdin)
        os.close(self.stdout)


class SwiftIncremental(EditMode):
    """`swiftc -incremental`: the driver's own incremental mode, given an output file map, which names each source's object and
    dependency record (what SwiftPM passes it). It recompiles the files an edit reaches and links."""

    def __init__(self):
        super().__init__(Swift("build"), "incremental", "a debug executable, from the Swift driver's incremental compilation")

    def setup(self, work):
        super().setup(work)
        (work / "out").mkdir()
        # The entry with no source is the module's own record of the last build.
        outputs = {"": {"swift-dependencies": "out/app.swiftdeps"}}
        for source in (work / "files.txt").read_text().split():
            stem = "out/" + Path(source).with_suffix("").as_posix().replace("/", "-")
            outputs[source] = {"object": stem + ".o", "swift-dependencies": stem + ".swiftdeps"}
        (work / "outputs.json").write_text(json.dumps(outputs))

    def command(self, work):
        return self.entry.command(work) + ["-incremental", "-enable-batch-mode", "-output-file-map", "outputs.json",
                                            # Debug information needs the module, which an incremental build keeps.
                                            "-emit-executable", "-emit-module", "-emit-module-path", "out/app.swiftmodule"]


EDIT_MODES = [HaxeonServer(), HaxeonDirect(), HaxeonDirect(vm=True), HaxeonLive(), HaxeServer(),
              Incremental(Go(), "an executable linked from the warm build cache"),
              Incremental(Rust("build"), "a debug executable, from cargo's incremental compilation"),
              Incremental(Rust("check"), "diagnostics only (cargo check, incremental)"),
              CSharpServers(), DartFrontendServer(), SwiftIncremental(),
              Incremental(TypeScript("tsc", "build"), "JavaScript for the changed files (--incremental, .tsbuildinfo)",
                          ["--incremental"]),
              Incremental(TypeScript("tsc6", "build"), "JavaScript for the changed files (--incremental, .tsbuildinfo)",
                          ["--incremental"]),
              Incremental(Tsrs("build"), "JavaScript for the changed files (--incremental, .tsbuildinfo)", ["--incremental"]),
              Incremental(Tsrs("build", fast=True), "JavaScript for the changed files (--incremental, .tsbuildinfo)",
                          ["--incremental"]),
              Incremental(Blood("build"), "a debug executable; only a no-op reuses the cache, of the whole program's LLVM IR"),
              ZigServer(),
              Incremental(Nim("build"), "a debug executable; the front end runs again, and unchanged C files keep their objects"),
              Incremental(Porffor(), "a native executable; TypeScript types are stripped without type-checking, compiled to C, and unchanged C units keep their objects")]
# Compilers with no resident or incremental mode of their own; the edit mode reports them as n/a, with the reason.
NO_EDIT_MODE = {"java": "javac has no incremental mode; Gradle's and Maven's are the build system's",
                "kotlin": "kotlinc has no incremental mode; it is Gradle's and Maven's, through the build tools API"}


def edit_states(base, edited, source):
    """The text of each file an edit writes, in the unedited program ("base") and after each edit, by edit name."""
    paths = set()
    for tree in edited.values():
        for path in (tree / source).rglob("*"):
            if path.is_file():
                rel = path.relative_to(tree / source)
                if path.read_bytes() != (base / source / rel).read_bytes():
                    paths.add(rel)
    states = {"base": {rel: (base / source / rel).read_text() for rel in paths}}
    for name, tree in edited.items():
        states[name] = {rel: (tree / source / rel).read_text() for rel in paths}
    return states


def session_edits(size, runs, warmup):
    """The edits of a session in order, `warmup` unmeasured and then `runs` of each kind, each with a checksum of its own. The
    first edit of a kind also takes back the kind before it, which a warmup edit keeps out of the samples."""
    return gen.distinct_edits(size, [kind for kind in gen.EDITS for _ in range(warmup + runs)])


def edit_name(edit):
    return f"{edit[0]}-{edit[1]}"


def summary(samples):
    keys = [k for k in samples[0] if all(k in s for s in samples)]
    return dict(samples=samples, **{k: statistics.median(s[k] for s in samples) for k in keys})


# Each edit comes at least this long after the build before it ended, as a user's do; stock Haxe's compile server reads
# modification times to the second, so it misses a file written twice within one.
EDIT_GAP = 1.1


def edit_session(mode, work, states, wants, edits, runs, warmup, timeout, pin):
    """One session of `mode` on a fresh copy of the program: a first build, an unmeasured no-op, then `runs` no-op rebuilds
    (where the mode has them) and `edits` (session_edits), each checked by running what it built. Returns the
    samples."""
    mode.setup(work)
    scope = mode.open(work, pin)
    current, ended = "base", 0

    def build(state):
        nonlocal current, ended
        time.sleep(max(0, ended + EDIT_GAP - time.monotonic()))

        def prepare():
            nonlocal current
            written = [rel for rel, text in states[state].items() if text != states[current][rel]]
            for rel in written:
                (work / rel).write_text(states[state][rel])
            current = state
            return [str(rel) for rel in written]
        sample = mode.build(scope, work, timeout, prepare)
        ended = time.monotonic()
        mode.verify(scope, work, wants[current], timeout)
        return sample

    try:
        mode.start(scope, work, timeout)
        first = build("base")
        noop = None
        if mode.noop:
            build("base")
            noop = summary([build("base") for _ in range(runs)])
        built = {kind: [] for kind in gen.EDITS}
        for edit in edits:
            built[edit[0]].append(build(edit_name(edit)))
        servers = scope.processes()
    finally:
        mode.stop(scope)
    return dict(first=first, noop=noop, **{kind: summary(samples[warmup:]) for kind, samples in built.items()},
                servers=servers)


# The builds of an edit session, as `incremental` names them. Its signature edit is the parameter edit, one function and its
# caller; gen.py's `signature` edit changes the type every unit uses.
INCREMENTAL = dict(noop="noop", body="body_edit", parameter="signature_edit", signature="shared_type_edit")


def incremental_fields(row):
    """An edit row's medians in flat fields: per build its wall and cpu in ms and its peak anonymous MiB, and over the session
    the peak and what the servers hold after the last build (steady). None for a build the mode does not have."""
    fields = {}
    for build, name in INCREMENTAL.items():
        s = row[build]
        fields[f"{name}_ms"] = round(s["wall"] * 1000, 1) if s else None
        fields[f"{name}_cpu_ms"] = round(s["cpu"] * 1000, 1) if s else None
        fields[f"{name}_peak_anon_mib"] = round(max(x["peak_anon_mib"] for x in s["samples"]), 1) if s else None
    fields["peak_anon_mib"] = max(v for k, v in fields.items() if k.endswith("_peak_anon_mib") and v is not None)
    fields["steady_anon_mib"] = round(row["signature"]["samples"][-1]["resident_anon_mib"], 1)
    return fields


def markdown_table(header, rows):
    """A Markdown table, its first column (the entry) aligned left and the others right."""
    lines = [header, ["---"] + ["---:"] * (len(header) - 1)] + rows
    return "\n".join("| " + " | ".join(line) + " |" for line in lines)


def markdown(report):
    """The report's cold builds and rebuilds as Markdown tables, one of each per size, the fastest first, with the rows that have
    no numbers and why listed below."""
    def seconds(ms):
        return "–" if ms is None else f"{ms / 1000:.2f} s" if ms >= 1000 else f"{ms:.0f} ms"

    out = []
    for title, rows in (("Cold builds", report["results"]), ("Warm rebuilds (wall / cpu)", report["edits"])):
        for size in sorted({r["units"] for r in rows}):
            sized = [r for r in rows if r["units"] == size]
            ok = [r for r in sized if r["status"] == "ok"]
            out.append(f"### {title}, {size} units\n")
            if ok and title == "Cold builds":
                out.append(markdown_table(["entry", "lines", "wall", "cpu", "peak MiB"], [
                    [r["entry"], f"{r['lines']:,}", seconds(r["wall"] * 1000), seconds(r["cpu"] * 1000),
                     f"{r['peak_anon_mib']:.0f}"] for r in sorted(ok, key=lambda r: r["wall"])]) + "\n")
            elif ok:
                def cell(i, name):
                    return "–" if i[f"{name}_ms"] is None else f"{seconds(i[f'{name}_ms'])} / {seconds(i[f'{name}_cpu_ms'])}"
                out.append(markdown_table(
                    ["entry", "no-op", "body edit", "signature edit", "shared type edit", "peak MiB", "steady MiB"],
                    [[r["entry"]] + [cell(r["incremental"], name) for name in INCREMENTAL.values()]
                     + [f"{r['incremental'][k]:.0f}" for k in ("peak_anon_mib", "steady_anon_mib")]
                     for r in sorted(ok, key=lambda r: r["body"]["wall"])]) + "\n")
            missing = [f"- {r['entry']}: {r['status']}, {(r['detail'].strip().splitlines() or [''])[-1]}"
                       for r in sized if r["status"] != "ok"]
            if missing:
                out.append("\n".join(missing) + "\n")
    return "\n".join(out)


def cpu_model():
    try:
        return next(line.split(":", 1)[1].strip() for line in Path("/proc/cpuinfo").read_text().splitlines()
                    if line.startswith("model name"))
    except (OSError, StopIteration):
        return platform.processor() or platform.machine()


def run_edits(modes, absent, size, gen_dir, lines, work_root, report, a):
    """The edit sessions of one size; appends their rows to the report and returns whether any failed.
    `absent` names the entries that have no edit mode (NO_EDIT_MODE)."""
    for name in absent:
        report["edits"].append(dict(entry=name, units=size, status="n/a", detail=NO_EDIT_MODE[name]))
        print(f"{name:18}n/a: {NO_EDIT_MODE[name]}")
    if not modes:
        return False
    edits = session_edits(size, a.edit_runs, a.warmup)
    edited = {edit_name(edit): work_root / f"gen-{size}-{edit_name(edit)}" for edit in edits}
    sources = sorted({m.source for m in modes})
    for edit in edits:
        gen.generate(size, edited[edit_name(edit)], sources, edit=edit)
    wants = {"base": str(gen.expected(size)), **{edit_name(edit): str(gen.expected(size, edit)) for edit in edits}}
    # On a hybrid CPU the sessions run on its performance cores, as perf-guard runs Haxeon's server: its per-thread
    # instruction count reads that core type's counter only.
    pin = perf_guard().performance_cores()[0]
    print(f"\n{size} units, edit mode{' on cpus ' + pin[-1] if pin else ''}, load {os.getloadavg()[0]:.1f}")
    print(f"{'entry':18}{'kind':12}{'lines':>8}{'first s':>9}{'no-op s':>9}{'body s':>9}{'sig s':>9}{'shared s':>10}{'peak MiB':>10}"
          f"{'resident':>10}  status")
    failed = False
    for mode in modes:
        row = dict(entry=mode.name, units=size, lines=lines[mode.source], kind=mode.kind, stops_at=mode.stops_at,
                   load=os.getloadavg()[0])
        work = work_root / f"edit-{size}" / mode.name
        remove(work)
        shutil.copytree(gen_dir / mode.source, work)
        try:
            check_size(mode.entry, size)
            states = edit_states(gen_dir, edited, mode.source)
            if mode.name not in report["versions"]:
                report["versions"][mode.name] = mode.entry.version()
            row.update(edit_session(mode, work, states, wants, edits, a.edit_runs, a.warmup, a.timeout, pin))
            row["incremental"] = incremental_fields(row)
        except Skip as e:
            row.update(status="skip", detail=str(e))
        except (RuntimeError, subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError) as e:
            row.update(status="fail", detail=str(e))
            failed = True
        else:
            row["status"] = "ok"
        report["edits"].append(row)
        if row["status"] == "ok":
            noop = f"{row['noop']['wall']:>9.3f}" if row["noop"] else f"{'-':>9}"
            print(f"{mode.name:18}{mode.kind:12}{row['lines']:>8}{row['first']['wall']:>9.2f}{noop}"
                  f"{row['body']['wall']:>9.3f}{row['parameter']['wall']:>9.3f}{row['signature']['wall']:>10.3f}"
                  f"{row['incremental']['peak_anon_mib']:>10.0f}{row['incremental']['steady_anon_mib']:>10.0f}  ok"
                  + (f" (servers: {', '.join(row['servers'])})" if row["servers"] else ""), flush=True)
        else:
            detail = row["detail"].strip().splitlines()
            print(f"{mode.name:18}{mode.kind:12}{row['lines']:>8}{'':>65}  {row['status']}: {detail[-1] if detail else ''}",
                  flush=True)
            if row["status"] == "fail":
                print("    " + "\n    ".join(detail[-12:]), file=sys.stderr)
        if not a.work:
            remove(work)
    return failed


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--sizes", default="100,1000,3000", help="comma list of unit counts (about 80 lines per unit)")
    ap.add_argument("--only", help="comma list of entry names; default every installed one")
    ap.add_argument("--mode", choices=["cold", "incremental", "both"],
                    help="cold builds (the default), warm rebuilds after edits, or both")
    ap.add_argument("--runs", type=int, help="measured runs per build; default 3, and 5 per edit with --mode")
    ap.add_argument("--warmup", type=int, default=1, help="discarded runs first (file cache, tool caches), and discarded edits of each kind")
    ap.add_argument("--timeout", type=int, default=1800)
    ap.add_argument("--work", help="directory for generated projects (default: a temporary one, removed after)")
    ap.add_argument("--json", default=str(ROOT / "out" / "compile-speed.json"))
    ap.add_argument("--edits", action="store_true", help="the same as --mode both, with 3 runs per edit")
    ap.add_argument("--no-cold", action="store_true", help="skip the cold builds; with --edits, --mode incremental")
    ap.add_argument("--markdown", help="also write the Markdown tables printed at the end to this file")
    ap.add_argument("--list", action="store_true", help="list entry names and edit modes")
    a = ap.parse_args()
    if a.list:
        print("\n".join(e.name for e in ENTRIES))
        print("\nedit modes:\n" + "\n".join(f"{m.name:18}{m.kind:12}{m.stops_at}" for m in EDIT_MODES))
        print("\n".join(f"{name:18}{'n/a':12}{reason}" for name, reason in NO_EDIT_MODE.items()))
        return
    if a.mode and (a.edits or a.no_cold):
        ap.error("--mode replaces --edits and --no-cold")
    if a.runs is not None and a.runs < 1 or a.warmup < 0:
        ap.error("--runs is at least 1 and --warmup at least 0")
    a.edit_runs = a.runs or (5 if a.mode else 3)
    a.runs = a.runs or 3
    entries = [] if a.no_cold or a.mode == "incremental" else ENTRIES
    modes = EDIT_MODES if a.edits or a.mode in ("incremental", "both") else []
    absent = list(NO_EDIT_MODE) if modes else []
    if a.only:
        names = a.only.split(",")
        unknown = set(names) - {e.name for e in ENTRIES + EDIT_MODES}
        if unknown:
            sys.exit(f"unknown entries: {', '.join(sorted(unknown))} (see --list)")
        entries = [e for e in entries if e.name in names]
        modes = [m for m in modes if m.name in names]
        absent = [name for name in absent if name in names]

    cores = os.cpu_count() or 1
    load = os.getloadavg()[0]
    if load > cores / 4:
        print(f"warning: load average {load:.1f} on {cores} cpus; other work will skew these numbers", file=sys.stderr)
    work_root = Path(a.work) if a.work else Path(tempfile.mkdtemp(prefix="compile-speed-"))
    report = dict(machine=dict(cpu=cpu_model(), cores=cores,
                               mem_gib=round(os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / 2**30, 1),
                               kernel=platform.release()),
                  date=time.strftime("%Y-%m-%d"), load_start=load, runs=a.runs, edit_runs=a.edit_runs, versions={}, results=[], edits=[])
    failed = False
    try:
        for size in map(int, a.sizes.split(",")):
            gen_dir = work_root / f"gen-{size}"
            sources = sorted({e.source for e in entries + modes})
            lines = gen.generate(size, gen_dir, sources)
            want = gen.expected(size)
            print(f"\n{size} units (checksum {want}), load {os.getloadavg()[0]:.1f}")
            if entries:
                print(f"{'entry':16}{'lines':>9}{'wall s':>9}{'cpu s':>9}{'anon MiB':>10}{'klines/s':>10}  status")
            for entry in entries:
                row = dict(entry=entry.name, units=size, lines=lines[entry.source], mode=entry.mode, load=os.getloadavg()[0])
                work = work_root / f"run-{size}" / entry.name
                remove(work)
                shutil.copytree(gen_dir / entry.source, work)
                try:
                    check_size(entry, size)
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
            if modes or absent:
                failed |= run_edits(modes, absent, size, gen_dir, lines, work_root, report, a)
    finally:
        report["load_end"] = os.getloadavg()[0]
        Path(a.json).parent.mkdir(parents=True, exist_ok=True)
        Path(a.json).write_text(json.dumps(report, indent=2) + "\n")
        if not a.work:
            shutil.rmtree(work_root, ignore_errors=True)
    tables = markdown(report)
    print("\n" + tables)
    if a.markdown:
        Path(a.markdown).parent.mkdir(parents=True, exist_ok=True)
        Path(a.markdown).write_text(tables)
    print(f"wrote {a.json}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
