#!/usr/bin/env python3
"""Profiler overhead: what turning a runtime's profiler on costs, in time and memory, on the same workload in every language.

    python3 benchmarks/profile-overhead/run.py                          # every target this machine can run
    python3 benchmarks/profile-overhead/run.py --only haxeon-hl,node --runs 3
    python3 benchmarks/profile-overhead/run.py --only rust --modes cpu --json out/profile-overhead.json

Each target runs without a profiler (`baseline`), with CPU profiling (`cpu`) and with CPU and allocation profiling
(`cpu_alloc`). Every run must print the workload's checksum, and every profiled run must leave a capture that holds what the
mode records. README.md describes the workload, the fairness rules and each profiler's flags. A target whose tools are
missing is skipped with the reason. --json writes the run for to-site.py.
"""

import argparse
import datetime
import gzip
import json
import os
import platform
import pstats
import re
import shlex
import shutil
import signal
import statistics
import socket
import subprocess
import sys
import tempfile
import threading
import time
import tracemalloc
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
BUILD = HERE / "build"
WORKLOADS = HERE / "workloads"
TARGETS = ["haxeon-hl", "haxeon-aot", "node", "go", "python", "rust", "csharp"]
MODES = ["cpu", "cpu_alloc"]
# rounds, tree depth, map updates (and as many lookups) a round, distinct keys, depth of the tree kept to the end. Every
# target gets these, so the checksum they print is one number, checked on every run.
WORKLOAD = ["250", "14", "20000", "50000", "16"]
CHECKSUM = 921733
# The functions of the workload a CPU profile has to name, where the capture holds names.
HOT = ("build", "total", "update", "lookup")
RATE_HZ = 1000
TIMEOUT = 600


class Skip(Exception):
    """A target this machine cannot run."""


def sh(command, cwd=None, env=None):
    result = subprocess.run([str(part) for part in command], cwd=cwd, env=env, text=True, timeout=TIMEOUT,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if result.returncode:
        raise RuntimeError(f"{shlex.join(map(str, command))} failed:\n{result.stdout[-3000:]}")
    return result.stdout


def tool(bundled, name):
    path = ROOT / ".tools" / bundled
    found = str(path) if path.is_file() else shutil.which(name)
    if not found:
        raise Skip(f"{name} is not installed")
    return found


def first_line(command, env=None):
    text = sh(command, env=env).strip()
    return text.splitlines()[0] if text else "unknown"


def fresh(directory):
    shutil.rmtree(directory, ignore_errors=True)
    directory.mkdir(parents=True)
    return directory


def require(condition, message):
    if not condition:
        raise RuntimeError(f"invalid capture: {message}")


def files_bytes(*paths):
    for path in paths:
        require(path.is_file() and path.stat().st_size > 0, f"{path.name} is missing or empty")
    return sum(path.stat().st_size for path in paths)


# --- Targets ---

class Target:
    """One runtime: how to build it, what a run of each mode starts, and how to check what the profiler wrote."""

    kind = ""  # What sort of profiler this is, for the report.
    flags = {}  # mode -> what turns the profiler on, for the report and the website.
    unsupported = {}  # mode -> why this target has no such mode.

    def build(self):
        raise NotImplementedError

    def version(self):
        raise NotImplementedError

    def plan(self, mode, directory):
        """The program's command and environment, the recorder's command if it is a process of its own, and a prefix
        that wraps the program in a recorder that launches it."""
        raise NotImplementedError

    def check(self, mode, directory):
        """What the capture holds: `capture_bytes`, `samples` and `alloc_samples`. Raises if it is not a real one."""
        raise NotImplementedError


def plan(command, env=None, recorder=None, prefix=(), port_socket=None, recorder_env=None):
    return {"command": [str(part) for part in command], "env": env, "socket": port_socket,
            "recorder_env": recorder_env or env,
            "recorder": None if recorder is None else [str(part) for part in recorder],
            "prefix": [str(part) for part in prefix]}


def haxeon_build(directory, *options):
    if not (ROOT / "out/sdk/bin/hl").is_file():
        raise Skip("no native build; run scripts/build-native.sh")
    fresh(directory)
    shutil.copytree(WORKLOADS / "haxeon/src", directory / "src")
    shutil.copy(WORKLOADS / "haxeon/haxeon.toml", directory)
    sh([ROOT / "scripts/haxeon", "build", *options], directory, dict(os.environ, CCACHE_DISABLE="1"))


def haxeon_version(mode):
    return f"haxeon {first_line(['git', '-C', ROOT, 'rev-parse', '--short', 'HEAD'])} ({mode})"


class HaxeonHL(Target):
    """The HashLink JIT, recorded by hlprof-live over the diagnostics port, as `haxeon run --profile=LIST` does."""

    kind = "in-runtime sampler, recorder process"
    flags = {"cpu": "hl --diagnostics PORT --diagnostics-wait + hlprof-live --sources sampling --rate 1000",
             "cpu_alloc": "... --sources sampling,alloc --rate 1000 --alloc-interval 65536"}

    def build(self):
        # The development build, which is what `haxeon run --profile` profiles.
        haxeon_build(BUILD / "haxeon-hl")
        self.hl = ROOT / "out/sdk/bin/hl"
        self.profiler = ROOT / "out/sdk/bin/hlprof-live"
        if not self.profiler.is_file():
            raise Skip("no hlprof-live; run scripts/build-native.sh")
        self.program = BUILD / "haxeon-hl/build/host/main.hl"
        libraries = f"{ROOT / 'out/sdk/bin'}:{ROOT / 'out'}"
        self.env = dict(os.environ, LD_LIBRARY_PATH=libraries)

    def version(self):
        return haxeon_version("HashLink JIT, development build")

    def plan(self, mode, directory):
        if mode == "baseline":
            return plan([self.hl, self.program, *WORKLOAD], self.env)
        port = free_port()
        sources = "sampling" if mode == "cpu" else "sampling,alloc"
        recorder = [self.profiler, "--connect-timeout", "15", "--sources", sources, "--rate", RATE_HZ]
        if mode == "cpu_alloc":
            recorder += ["--alloc-interval", "65536"]
        recorder += ["--max-size", "4096", "--interval", "2000", "--output", directory / "profile.hlpc", port]
        return plan([self.hl, "--diagnostics", port, "--diagnostics-wait", self.program, *WORKLOAD], self.env, recorder)

    def check(self, mode, directory):
        capture = directory / "profile.hlpc"
        size = files_bytes(capture)
        report = sh([self.profiler, "report", "--top", "40", capture], env=self.env)
        samples = re.search(r"^samples=(\d+)", report, re.M)
        require(samples and int(samples[1]) > 0, "no CPU samples")
        require(any(f"Main.{name}" in report for name in HOT), "no workload function in the CPU report")
        allocations = 0
        if mode == "cpu_alloc":
            report = sh([self.profiler, "report", "--alloc", "--top", "10", capture], env=self.env)
            found = re.search(r"from (\d+) allocation samples", report)
            require(found and int(found[1]) > 0, "no allocation samples")
            allocations = int(found[1])
        return {"capture_bytes": size, "samples": int(samples[1]), "alloc_samples": allocations}


class Perf(Target):
    """A native executable under Linux perf, sampling call stacks by frame pointer. Nothing in the program records, so
    there is no allocation mode."""

    kind = "external native sampler (perf)"
    flags = {"cpu": "perf record -F 999 --call-graph=fp"}
    unsupported = {"cpu_alloc": "native code has no allocation profiler of its own, and perf samples no allocations"}

    def find_perf(self):
        perf = shutil.which("perf")
        if not perf:
            raise Skip("perf is not installed")
        with tempfile.TemporaryDirectory(prefix="po-") as scratch:
            probe = subprocess.run([perf, "record", "-o", f"{scratch}/perf.data", "--", "true"], capture_output=True,
                                   text=True)
        if probe.returncode:
            paranoid = Path("/proc/sys/kernel/perf_event_paranoid")
            level = paranoid.read_text().strip() if paranoid.is_file() else "unknown"
            raise Skip(f"perf cannot record here (kernel.perf_event_paranoid={level})")
        self.perf = perf

    def plan(self, mode, directory):
        command = [self.binary, *WORKLOAD]
        if mode == "baseline":
            return plan(command)
        return plan(command, prefix=[self.perf, "record", "-F", "999", "--call-graph=fp", "-o", directory / "perf.data",
                                     "--"])

    def check(self, mode, directory):
        capture = directory / "perf.data"
        size = files_bytes(capture)
        # A line for each sample; the ones of `time`, which perf launches the program through, are left out.
        lines = sh([self.perf, "script", "-i", capture, "-F", "comm"]).split("\n")
        samples = sum(1 for line in lines if line.strip() and self.binary.name.startswith(line.strip()))
        require(samples > 0, "no samples of the program")
        return {"capture_bytes": size, "samples": samples, "alloc_samples": 0}


class HaxeonAOT(Perf):
    def build(self):
        self.find_perf()
        if not shutil.which("cmake") and not (ROOT / ".tools/cmake/bin/cmake").is_file():
            raise Skip("CMake is required for Haxeon AOT")
        haxeon_build(BUILD / "haxeon-aot", "--build-mode=release")
        self.binary = BUILD / "haxeon-aot/build/linux/bin/profile-overhead-workload"
        require(self.binary.is_file(), "the release build made no executable")

    def version(self):
        return haxeon_version("AOT release")


class Rust(Perf):
    def build(self):
        self.find_perf()
        self.rustc = tool("rust/bin/rustc", "rustc")
        self.binary = fresh(BUILD / "rust") / "workload"
        sh([self.rustc, "--edition", "2021", "-O", "-C", "debuginfo=1", "-C", "force-frame-pointers=yes", "-o",
            self.binary, WORKLOADS / "rust.rs"])

    def version(self):
        return first_line([self.rustc, "--version"])


class Node(Target):
    kind = "in-runtime sampler"
    flags = {"cpu": "node --cpu-prof --cpu-prof-interval=1000", "cpu_alloc": "... --heap-prof --heap-prof-interval=65536"}

    def build(self):
        self.node = tool("node/bin/node", "node")

    def version(self):
        return f"Node {first_line([self.node, '--version'])}"

    def plan(self, mode, directory):
        options = []
        if mode != "baseline":
            options = ["--cpu-prof", "--cpu-prof-interval=1000", f"--cpu-prof-dir={directory}"]
        if mode == "cpu_alloc":
            # Node's default of 512 KiB often records nothing here: a heap profile keeps only what is alive at exit.
            options += ["--heap-prof", "--heap-prof-interval=65536", f"--heap-prof-dir={directory}"]
        return plan([self.node, *options, WORKLOADS / "node.js", *WORKLOAD])

    def check(self, mode, directory):
        captures = list(directory.glob("*.cpuprofile"))
        require(len(captures) == 1, f"{len(captures)} .cpuprofile files")
        size = files_bytes(*captures)
        profile = json.loads(captures[0].read_text())
        require(profile.get("samples"), "no CPU samples")
        require(any(node["callFrame"]["functionName"] in HOT for node in profile["nodes"]), "no workload function")
        allocations = 0
        if mode == "cpu_alloc":
            heaps = list(directory.glob("*.heapprofile"))
            require(len(heaps) == 1, f"{len(heaps)} .heapprofile files")
            size += files_bytes(*heaps)
            heap = json.loads(heaps[0].read_text())
            allocations = len(heap.get("samples", []))
            require(allocations > 0, "no allocation samples")
        return {"capture_bytes": size, "samples": len(profile["samples"]), "alloc_samples": allocations}


def varint(data, at):
    value, shift = 0, 0
    while True:
        byte = data[at]
        value |= (byte & 0x7F) << shift
        at, shift = at + 1, shift + 7
        if byte < 0x80:
            return value, at


def pprof(path):
    """The number of samples and the strings of a pprof profile: a gzipped protobuf Profile (fields 2 and 6)."""
    data = gzip.decompress(path.read_bytes())
    at, samples, strings = 0, 0, []
    while at < len(data):
        key, at = varint(data, at)
        if key & 7 == 0:
            _, at = varint(data, at)
            continue
        require(key & 7 == 2, f"{path.name} is not a pprof profile")
        length, at = varint(data, at)
        if key >> 3 == 2:
            samples += 1
        elif key >> 3 == 6:
            strings.append(data[at:at + length].decode(errors="replace"))
        at += length
    return samples, strings


class Go(Target):
    kind = "in-runtime sampler"
    flags = {"cpu": "runtime/pprof StartCPUProfile at SetCPUProfileRate(1000)",
             "cpu_alloc": "... + WriteHeapProfile at exit (MemProfileRate 512 KiB; 0 in the other modes)"}

    def build(self):
        self.go = tool("go/bin/go", "go")
        self.binary = fresh(BUILD / "go") / "workload"
        sh([self.go, "build", "-o", self.binary, "."], WORKLOADS / "go", dict(os.environ, GOTOOLCHAIN="local"))

    def version(self):
        return first_line([self.go, "version"])

    def plan(self, mode, directory):
        options = []
        if mode != "baseline":
            options = ["-cpuprofile", directory / "cpu.pprof"]
        if mode == "cpu_alloc":
            options += ["-memprofile", directory / "mem.pprof"]
        return plan([self.binary, *options, *WORKLOAD])

    def check(self, mode, directory):
        size = files_bytes(directory / "cpu.pprof")
        samples, strings = pprof(directory / "cpu.pprof")
        require(samples > 0, "no CPU samples")
        require(any(f"main.{name}" in strings for name in HOT), "no workload function in the CPU profile")
        allocations = 0
        if mode == "cpu_alloc":
            size += files_bytes(directory / "mem.pprof")
            allocations = pprof(directory / "mem.pprof")[0]
            require(allocations > 0, "no allocation samples")
        return {"capture_bytes": size, "samples": samples, "alloc_samples": allocations}


class Python(Target):
    kind = "instrumentation (cProfile, tracemalloc), not sampling"
    flags = {"cpu": "cProfile.Profile around the workload", "cpu_alloc": "... + tracemalloc (1 frame), snapshot at exit"}

    def build(self):
        pass

    def version(self):
        return f"Python {platform.python_version()} ({platform.python_implementation()})"

    def plan(self, mode, directory):
        if mode == "baseline":
            return plan([sys.executable, WORKLOADS / "python.py", *WORKLOAD])
        outputs = [directory / "cpu.pstats", *([directory / "memory.tracemalloc"] if mode == "cpu_alloc" else [])]
        return plan([sys.executable, WORKLOADS / "python_profile.py", *outputs, "--", *WORKLOAD])

    def check(self, mode, directory):
        size = files_bytes(directory / "cpu.pstats")
        stats = pstats.Stats(str(directory / "cpu.pstats"))
        require(any(function in HOT for _, _, function in stats.stats), "no workload function in the profile")
        allocations = 0
        if mode == "cpu_alloc":
            size += files_bytes(directory / "memory.tracemalloc")
            allocations = len(tracemalloc.Snapshot.load(str(directory / "memory.tracemalloc")).traces)
            peak = int((directory / "memory.tracemalloc.peak").read_text().split()[1])
            require(allocations > 0 and peak > 1 << 20, "tracemalloc traced nothing")
        # cProfile counts calls rather than taking samples.
        return {"capture_bytes": size, "samples": stats.total_calls, "alloc_samples": allocations}


class CSharp(Target):
    kind = "in-runtime EventPipe sampler, dotnet-trace recorder process"
    sampler = "Microsoft-DotNETCore-SampleProfiler"
    # The runtime's GC keyword at verbose level, which has an allocation tick for about every 100 KiB allocated.
    allocator = "Microsoft-Windows-DotNETRuntime:0x1:5"
    flags = {"cpu": f"dotnet-trace collect --providers {sampler} (1 kHz)", "cpu_alloc": f"... ,{allocator}"}

    def environment(self):
        return dict(os.environ, DOTNET_CLI_TELEMETRY_OPTOUT="1", DOTNET_NOLOGO="1",
                    DOTNET_ROOT=str(Path(self.dotnet).resolve().parent), NUGET_PACKAGES=str(BUILD / "nuget"))

    def build(self):
        self.dotnet = tool("dotnet/dotnet", "dotnet")
        self.trace = tool("dotnet-trace/dotnet-trace", "dotnet-trace")
        self.env = self.environment()
        for name, source in (("csharp", WORKLOADS / "csharp"), ("verify-nettrace", HERE / "verify-nettrace")):
            # Publish from a copy, so obj/ and bin/ stay out of the sources.
            copy = fresh(BUILD / name / "source")
            for file in source.iterdir():
                if file.is_file():
                    shutil.copy(file, copy)
            sh([self.dotnet, "publish", "-c", "Release", "-o", BUILD / name / "out", "-v", "q",
                "--disable-build-servers"], copy, self.env)
        self.program = BUILD / "csharp/out/workload.dll"
        self.verifier = BUILD / "verify-nettrace/out/verify-nettrace.dll"

    def version(self):
        return (f".NET {first_line([self.dotnet, '--version'], self.env)}, "
                f"dotnet-trace {first_line([self.trace, '--version'], self.env).split('+')[0]}")

    def plan(self, mode, directory):
        command = [self.dotnet, self.program, *WORKLOAD]
        if mode == "baseline":
            return plan(command, self.env)
        # The program waits at startup for dotnet-trace to connect to this socket and start the session. A Unix socket
        # path is limited to about 100 bytes, so it is not in the run's directory.
        port_socket = Path(tempfile.mkdtemp(prefix="po-")) / "port.sock"
        providers = self.sampler if mode == "cpu" else f"{self.sampler},{self.allocator}"
        recorder = [self.trace, "collect", "--diagnostic-port", port_socket, "--providers", providers, "-o",
                    directory / "profile.nettrace"]
        return plan(command, dict(self.env, DOTNET_DiagnosticPorts=f"{port_socket},suspend"), recorder,
                    port_socket=port_socket, recorder_env=self.env)

    def check(self, mode, directory):
        capture = directory / "profile.nettrace"
        size = files_bytes(capture)
        counts = json.loads(sh([self.dotnet, self.verifier, capture], env=self.env).strip().splitlines()[-1])
        require(counts["samples"] > 0, "no CPU samples")
        require(mode != "cpu_alloc" or counts["alloc_samples"] > 0, "no allocation ticks")
        return {"capture_bytes": size, "samples": counts["samples"],
                "alloc_samples": counts["alloc_samples"] if mode == "cpu_alloc" else 0}


BUILDERS = {"haxeon-hl": HaxeonHL, "haxeon-aot": HaxeonAOT, "node": Node, "go": Go, "python": Python, "rust": Rust,
            "csharp": CSharp}


# --- Running ---

def free_port():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def kill(process):
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def finish(process, what, log):
    # A blocking wait: `wait(timeout)` polls, up to 50 ms late. The run's watchdog enforces the timeout.
    status = process.wait()
    if status:
        raise RuntimeError(f"{what} exited with {status}: {log.read_text(errors='replace')[-1000:]}")


def run_once(target, mode, directory, cpus):
    """One run: its time from starting the processes until the program has exited and the capture is written, the time
    the workload itself reports, and the peak RSS of the program and of a separate recorder."""
    fresh(directory)
    spec = target.plan(mode, directory)
    pin = ["taskset", "-c", cpus] if cpus else []
    timed = lambda rss: ["/usr/bin/time", "-o", str(directory / rss), "-f", "%M"]
    command = [*pin, *spec["prefix"], *timed("program.rss"), *spec["command"]]
    processes = []
    out, err, recorder_log = directory / "stdout", directory / "stderr", directory / "recorder.log"
    watchdog = threading.Timer(TIMEOUT, lambda: [kill(process) for process in processes])
    try:
        with out.open("w") as stdout, err.open("w") as stderr, recorder_log.open("w") as log:
            def start_program():
                processes.append(subprocess.Popen(command, env=spec["env"], stdin=subprocess.DEVNULL, stdout=stdout,
                                                  stderr=stderr, start_new_session=True))
                return processes[-1]

            def start_recorder():
                processes.append(subprocess.Popen([*pin, *timed("recorder.rss"), *spec["recorder"]],
                                                  env=spec["recorder_env"],
                                                  stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
                                                  start_new_session=True))
                return processes[-1]

            watchdog.start()
            started = time.perf_counter()
            recorder = None
            if spec["socket"]:
                # dotnet-trace listens on a socket the program connects to; a program that finds none backs off.
                recorder = start_recorder()
                while not spec["socket"].exists():
                    if recorder.poll() is not None:
                        raise RuntimeError(f"the recorder did not open its port: {recorder_log.read_text()[-1000:]}")
                    time.sleep(0.002)
            program = start_program()
            if spec["recorder"] and not recorder:
                # The program first, as `haxeon run --profile` does: it waits for the recorder to connect.
                recorder = start_recorder()
            finish(program, "the program", err)
            if recorder:
                finish(recorder, "the recorder", recorder_log)
            elapsed = time.perf_counter() - started
    finally:
        watchdog.cancel()
        for process in processes:
            if process.poll() is None:
                kill(process)
                process.wait()
        if spec["socket"]:
            shutil.rmtree(spec["socket"].parent, ignore_errors=True)
    text = out.read_text()
    checksum = re.search(r"^checksum=(\d+)", text, re.M)
    work = re.search(r"^work_ms=([\d.]+)", text, re.M)
    if not checksum or not work:
        raise RuntimeError(f"no result in the output: {text[-300:]} {err.read_text()[-300:]}")
    if int(checksum[1]) != CHECKSUM:
        raise RuntimeError(f"checksum {checksum[1]}, expected {CHECKSUM}")
    sample = {"ms": elapsed * 1000, "work_ms": float(work[1]),
              "rss_mib": int((directory / "program.rss").read_text().split()[-1]) / 1024}
    if spec["recorder"]:
        sample["recorder_rss_mib"] = int((directory / "recorder.rss").read_text().split()[-1]) / 1024
    if mode != "baseline":
        sample.update(target.check(mode, directory))
    return sample


def measure(options, targets):
    """Rounds are the outer loop, and the modes' order rotates, so a change in the machine's load falls on every target
    and mode alike. The first round is a warmup and is dropped."""
    samples, failed = {name: {} for name in targets}, {}
    for number in range(-1, options.runs):
        for name, target in targets.items():
            modes = ["baseline", *[mode for mode in options.modes if mode not in target.unsupported]]
            shift = max(number, 0) % len(modes)
            for mode in modes[shift:] + modes[:shift]:
                if (name, mode) in failed:
                    continue
                label = "warmup" if number < 0 else f"run {number + 1}/{options.runs}"
                print(f"\r\033[K{label}: {name} {mode}", end="", file=sys.stderr, flush=True)
                try:
                    sample = run_once(target, mode, BUILD / "runs" / name / mode, options.cpus)
                except (RuntimeError, OSError, ValueError) as error:
                    failed[name, mode] = str(error)
                    print(f"\r\033[K{name} {mode}: {error}", file=sys.stderr)
                    continue
                if number >= 0:
                    samples[name].setdefault(mode, []).append(sample)
    print("\r\033[K", end="", file=sys.stderr)
    return samples, failed


# --- Reporting ---

def medians(samples):
    return {key: statistics.median(sample[key] for sample in samples) for key in samples[0]}


def rows(samples, targets, modes):
    result = []
    for name, by_mode in samples.items():
        if "baseline" not in by_mode:
            continue
        base = medians(by_mode["baseline"])
        for mode in modes:
            if mode not in by_mode:
                continue
            profiled = medians(by_mode[mode])
            recorder = profiled.get("recorder_rss_mib")
            result.append({
                "target": name, "mode": mode, "kind": targets[name].kind, "runs": len(by_mode[mode]),
                "baseline_ms": round(base["ms"], 1), "profiled_ms": round(profiled["ms"], 1),
                "overhead_pct": round(100 * (profiled["ms"] / base["ms"] - 1), 1),
                "baseline_work_ms": round(base["work_ms"], 1), "profiled_work_ms": round(profiled["work_ms"], 1),
                "work_overhead_pct": round(100 * (profiled["work_ms"] / base["work_ms"] - 1), 1),
                "baseline_rss_mib": round(base["rss_mib"], 1), "profiled_rss_mib": round(profiled["rss_mib"], 1),
                "rss_overhead_mib": round(profiled["rss_mib"] - base["rss_mib"], 1),
                "recorder_rss_mib": None if recorder is None else round(recorder, 1),
                "capture_bytes": round(profiled["capture_bytes"]), "samples": round(profiled["samples"]),
                "alloc_samples": round(profiled["alloc_samples"])})
    return result


TITLES = {"cpu": "CPU profiling", "cpu_alloc": "CPU and allocation profiling"}


def report(table, unsupported):
    lines = []
    for mode in MODES:
        chosen = [row for row in table if row["mode"] == mode]
        if not chosen:
            continue
        lines += [f"### `{mode}`: {TITLES[mode]}", "",
                  "| target | profiler | off ms | on ms | overhead | in workload | off RSS MiB | on RSS MiB | RSS added | "
                  "recorder RSS MiB | capture KiB | samples | alloc samples |",
                  "|---|---|" + "---:|" * 11]
        for row in chosen:
            recorder = "-" if row["recorder_rss_mib"] is None else f"{row['recorder_rss_mib']:.1f}"
            lines.append(
                f"| `{row['target']}` | {row['kind']} | {row['baseline_ms']:.0f} | {row['profiled_ms']:.0f} | "
                f"{row['overhead_pct']:+.1f}% | {row['work_overhead_pct']:+.1f}% | {row['baseline_rss_mib']:.1f} | "
                f"{row['profiled_rss_mib']:.1f} | {row['rss_overhead_mib']:+.1f} | {recorder} | "
                f"{row['capture_bytes'] / 1024:,.0f} | {row['samples']:,} | {row['alloc_samples']:,} |")
        lines += [f"| `{entry['target']}` | not supported: {entry['reason']} |" + " |" * 11
                  for entry in unsupported if entry["mode"] == mode]
        lines.append("")
    return "\n".join(lines)


def fast_cpus(count=4):
    """Up to `count` CPUs of distinct physical cores, the fastest first, as a taskset list."""
    cores = {}
    for cpu in sorted(os.sched_getaffinity(0)):
        base = Path(f"/sys/devices/system/cpu/cpu{cpu}")
        try:
            siblings = (base / "topology/thread_siblings_list").read_text().strip()
            speed = int((base / "cpufreq/cpuinfo_max_freq").read_text())
        except (OSError, ValueError):
            siblings, speed = str(cpu), 0
        cores.setdefault(siblings, (-speed, cpu))
    return ",".join(str(cpu) for _, cpu in sorted(cores.values())[:count])


def machine(cpus):
    cpu = re.search(r"model name\s*: (.*)", Path("/proc/cpuinfo").read_text())
    memory = re.search(r"MemTotal:\s*(\d+)", Path("/proc/meminfo").read_text())
    return {"cpu": cpu[1] if cpu else platform.machine(), "cores": os.cpu_count(),
            "mem_gib": round(int(memory[1]) / (1 << 20), 1) if memory else None, "kernel": platform.release(),
            "cpus": cpus}


def names(allowed):
    def parse(text):
        chosen = text.split(",")
        for name in chosen:
            if name not in allowed:
                raise argparse.ArgumentTypeError(f"{name} is not one of {', '.join(allowed)}")
        return chosen
    return parse


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--only", type=names(TARGETS), default=TARGETS, help="targets, comma-separated (default: all)")
    parser.add_argument("--modes", type=names(MODES), default=MODES, help="comma-separated (default: both)")
    parser.add_argument("--runs", type=int, default=5, help="measured runs of each target and mode (default: 5)")
    parser.add_argument("--cpus", help="taskset list for the program and its profiler (default: four fast cores)")
    parser.add_argument("--json", type=Path, help="write every sample here")
    options = parser.parse_args()
    if sys.platform != "linux":
        parser.error("this needs taskset, /proc and GNU time: Linux only")
    if not Path("/usr/bin/time").is_file():
        parser.error("needs GNU time at /usr/bin/time")
    if options.runs < 1:
        parser.error("--runs needs at least 1")
    options.cpus = options.cpus or fast_cpus()

    BUILD.mkdir(exist_ok=True)
    targets, versions, skipped, build_failed = {}, {}, {}, {}
    for name in options.only:
        print(f"building {name}", file=sys.stderr)
        try:
            target = BUILDERS[name]()
            target.build()
            versions[name] = target.version()
            targets[name] = target
        except Skip as reason:
            skipped[name] = str(reason)
            print(f"skipping {name}: {reason}", file=sys.stderr)
        except (RuntimeError, OSError, subprocess.TimeoutExpired) as error:
            build_failed[name] = str(error)
            print(f"{name} did not build: {error}", file=sys.stderr)

    about = machine(options.cpus)
    date, load_start = datetime.date.today().isoformat(), os.getloadavg()[0]
    samples, failures = measure(options, targets)
    load_end = os.getloadavg()[0]
    table = rows(samples, targets, options.modes)
    unsupported = [{"target": name, "mode": mode, "reason": target.unsupported[mode]}
                   for name, target in targets.items() for mode in options.modes if mode in target.unsupported]
    failed = [{"target": name, "mode": None, "reason": reason} for name, reason in build_failed.items()]
    failed += [{"target": name, "mode": mode, "reason": reason} for (name, mode), reason in failures.items()]
    print(report(table, unsupported))
    for name, reason in skipped.items():
        print(f"Skipped `{name}`: {reason}.")
    for entry in failed:
        print(f"Failed `{entry['target']}` {entry['mode'] or 'build'}: {entry['reason'].splitlines()[0]}")
    print(f"\n{about['cpu']}, Linux {about['kernel']}, on CPUs {options.cpus}; medians of {options.runs} runs; "
          f"load average {load_start:.1f} at the start, {load_end:.1f} at the end; checksum {CHECKSUM} on every run")
    if options.json:
        run = {"date": date, "machine": about, "load_start": load_start, "load_end": load_end,
               "settings": {"runs": options.runs, "rate_hz": RATE_HZ},
               "workload": {"rounds": int(WORKLOAD[0]), "depth": int(WORKLOAD[1]), "operations": int(WORKLOAD[2]),
                            "keys": int(WORKLOAD[3]), "retained_depth": int(WORKLOAD[4]),
                            "checksum": CHECKSUM},
               "versions": versions, "targets": list(targets), "modes": options.modes,
               "profilers": {name: {"kind": target.kind, "flags": target.flags} for name, target in targets.items()},
               "rows": table, "unsupported": unsupported, "failed": failed, "skipped": skipped, "samples": samples}
        options.json.parent.mkdir(parents=True, exist_ok=True)
        options.json.write_text(json.dumps(run, indent=1) + "\n")
    return 1 if failed or not table else 0


if __name__ == "__main__":
    sys.exit(main())
