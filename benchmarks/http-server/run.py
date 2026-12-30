#!/usr/bin/env python3
"""HTTP/1.1 server benchmark: haxeon-http against NativeKit's C API and other runtimes' own servers, one core each.

    python3 benchmarks/http-server/run.py                                   # every target it can build, about 10 minutes
    python3 benchmarks/http-server/run.py --targets nativekit-c,haxeon-aot --workloads plaintext,json
    python3 benchmarks/http-server/run.py --compare before='/tmp/before/http-server-bench'
    python3 benchmarks/http-server/run.py --workloads plaintext,json --server-cpus 12-15 --workers 4 \\
        --driver-cpus 0-11 --driver-threads 8 --connections 1024             # four cores for each server

README.md describes the workloads and what each number means. A target whose tools are missing is skipped with the reason.
--json writes the run for to-site.py.
"""

import argparse
import contextlib
import datetime
import json
import os
import platform
import re
import select
import shlex
import shutil
import statistics
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
BUILD = HERE / "build"
SERVERS = HERE / "servers"
DRIVER = BUILD / "driver"
TARGETS = ["nativekit-c", "haxeon-aot", "haxeon-aot-async", "haxeon-jit", "rust", "go", "zig", "nim", "java", "dotnet", "node",
           "dart-aot", "dart-jit", "python"]
WORKLOADS = ["plaintext", "json", "upload", "file", "sse_mixed"]
MIB = 1 << 20


class Skip(Exception):
    """A target this machine cannot build."""


def sh(command, cwd=HERE, env=None):
    result = subprocess.run([str(part) for part in command], cwd=cwd, env=env, text=True, timeout=600,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if result.returncode:
        raise RuntimeError(f"{shlex.join(map(str, command))} failed:\n{result.stdout[-3000:]}")


def tool(bundled, name):
    path = ROOT / ".tools" / bundled
    found = str(path) if path.is_file() else shutil.which(name)
    if not found:
        raise Skip(f"{name} is not installed")
    return found


def tool_env(**extra):
    return dict(os.environ, DOTNET_CLI_TELEMETRY_OPTOUT="1", DOTNET_NOLOGO="1", DART_SUPPRESS_ANALYTICS="true", **extra)


# --- Building. Each function returns the server's command, which run_server gives the file's path, and its environment. ---

def build_haxeon(target):
    haxeon = ROOT / "scripts" / "haxeon"
    if not (ROOT / "out/sdk/bin/hl").is_file():
        raise Skip("no native build; run scripts/build-native.sh")
    project, output = SERVERS / "haxeon", BUILD / target
    env = dict(os.environ, CCACHE_DISABLE="1")
    # As benchmarks/cross-lang does: release C for AOT, and the same release bytecode on the JIT.
    command = [haxeon, "build", "--build-mode=release"]
    sh(command if target == "haxeon-aot" else [*command, "--compiler-only"], project, env)
    shutil.rmtree(output, ignore_errors=True)
    if target == "haxeon-aot":
        shutil.copytree(project / "build/linux/bin", output, symlinks=True)
        return [str(output / "http-server-bench")], None
    output.mkdir(parents=True)
    shutil.copy(project / "build/host/main.hl", output)
    libraries = ":".join([str(ROOT / "out/sdk/bin"), str(ROOT / "out"), str(nativekit_library())])
    return [str(ROOT / "out/sdk/bin/hl"), str(output / "main.hl")], dict(os.environ, LD_LIBRARY_PATH=libraries)


def build_haxeon_async(_):
    """The AOT server again, answering from `onRequestAsync`."""
    command, _env = build_haxeon("haxeon-aot")
    return command, dict(os.environ, HTTP_BENCH_ASYNC="1")


def nativekit_library():
    """The directory of a shared libnativekit.so for the C server and the JIT. The AOT server links NativeKit into its
    executable; this is the same headless variant from the same sources, built as CMake's Release like that one."""
    tree = BUILD / "nativekit"
    library = tree / "lib"
    cmake = tool("cmake/bin/cmake", "cmake")
    env = dict(os.environ, CCACHE_DISABLE="1")
    if not (tree / "CMakeCache.txt").is_file():
        sh([cmake, "-S", ROOT / "packages/nativekit/headless", "-B", tree, "-DCMAKE_BUILD_TYPE=Release",
            f"-DHAXEON_NATIVE_OUTPUT_DIR={library}"], env=env)
    sh([cmake, "--build", tree, "--parallel", "--target", "haxeon_nativekit_headless"], env=env)
    return library


def build_nativekit_c(_):
    library, output = nativekit_library(), BUILD / "nativekit-c"
    sh([os.environ.get("CXX", "c++"), "-std=c++20", "-O2", "-I", ROOT / "vendor/nativekit/include",
        SERVERS / "nativekit-c/main.cpp", "-o", output, "-L", library, "-lnativekit",
        f"-Wl,-rpath,{library}", f"-Wl,-rpath-link,{library}"])
    return [str(output)], None


def build_node(_):
    return [tool("node/bin/node", "node"), str(SERVERS / "node/server.mjs")], None


def build_rust(_):
    cargo = tool("rust/bin/cargo", "cargo")
    try:
        sh([cargo, "build", "--release", "--locked"], SERVERS / "rust", dict(os.environ, CARGO_TARGET_DIR=str(BUILD / "rust")))
    except RuntimeError as error:
        if re.search(r"failed to (download|get|query)|Could(n't| not) resolve", str(error)):
            raise Skip("cargo could not fetch hyper (offline)") from error
        raise
    return [str(BUILD / "rust/release/http-server-bench")], None


def build_dotnet(_):
    dotnet = tool("dotnet/dotnet", "dotnet")
    sh([dotnet, "publish", "-c", "Release", "-o", BUILD / "dotnet"], SERVERS / "dotnet", tool_env())
    return [dotnet, str(BUILD / "dotnet/HttpBench.dll")], tool_env()


def build_dart(target):
    dart = tool("dart-sdk/bin/dart", "dart")
    kind, output = ("exe", BUILD / "dart-server") if target == "dart-aot" else ("kernel", BUILD / "dart-server.dill")
    sh([dart, "compile", kind, SERVERS / "dart/server.dart", "-o", output], env=tool_env())
    return [str(output)] if kind == "exe" else [dart, str(output)], tool_env()


def build_go(_):
    go = tool("go/bin/go", "go")
    sh([go, "build", "-o", BUILD / "go-server", "."], SERVERS / "go", dict(os.environ, GOTOOLCHAIN="local"))
    return [str(BUILD / "go-server")], None


def build_zig(_):
    zig = tool("zig/zig", "zig")
    sh([zig, "build-exe", "-OReleaseFast", SERVERS / "zig/main.zig", f"-femit-bin={BUILD / 'zig-server'}",
        "--cache-dir", BUILD / "zig-cache"])
    return [str(BUILD / "zig-server")], None


def build_nim(_):
    nim = tool("nim/bin/nim", "nim")
    sh([nim, "c", "-d:release", "--mm:orc", "--hints:off", f"--nimcache:{BUILD / 'nim-cache'}",
        f"--out:{BUILD / 'nim-server'}", SERVERS / "nim/server.nim"])
    return [str(BUILD / "nim-server")], None


def build_java(_):
    javac, java = tool("jdk/bin/javac", "javac"), tool("jdk/bin/java", "java")
    shutil.rmtree(BUILD / "java", ignore_errors=True)
    # Virtual threads need 21.
    found = re.search(r"\d+", output([javac, "-version"]))
    if not found or int(found[0]) < 21:
        raise Skip("Java 21 or later is not installed")
    sh([javac, "--release", "21", "-d", BUILD / "java", SERVERS / "java/Main.java"])
    return [java, "-cp", str(BUILD / "java"), "Main"], None


def build_python(_):
    return [sys.executable, str(SERVERS / "python/server.py")], None


BUILDERS = {"nativekit-c": build_nativekit_c, "haxeon-aot": build_haxeon, "haxeon-aot-async": build_haxeon_async,
            "haxeon-jit": build_haxeon, "rust": build_rust, "go": build_go, "zig": build_zig, "nim": build_nim,
            "java": build_java, "dotnet": build_dotnet, "node": build_node, "dart-aot": build_dart, "dart-jit": build_dart,
            "python": build_python}


def output(command):
    """The first line a tool answers, on either stream."""
    text = subprocess.run([str(part) for part in command], text=True, timeout=60, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, env=tool_env()).stdout.strip()
    return text.splitlines()[0] if text else "unknown"


def version(name):
    """What `name` was built with."""
    if name == "nativekit-c":
        compiler = output([os.environ.get("CXX", "c++"), "--version"])
        return f"NativeKit {output(['git', '-C', ROOT / 'vendor/nativekit', 'rev-parse', '--short', 'HEAD'])}, {compiler}"
    if name.startswith("haxeon"):
        mode = "HashLink JIT" if name == "haxeon-jit" else "AOT"
        return f"haxeon {output(['git', '-C', ROOT, 'rev-parse', '--short', 'HEAD'])} ({mode})"
    if name == "rust":
        return output([tool("rust/bin/rustc", "rustc"), "--version"])
    if name == "go":
        return output([tool("go/bin/go", "go"), "version"])
    if name == "zig":
        return f"Zig {output([tool('zig/zig', 'zig'), 'version'])}"
    if name == "nim":
        return output([tool("nim/bin/nim", "nim"), "--version"])
    if name == "java":
        return output([tool("jdk/bin/java", "java"), "--version"])
    if name == "dotnet":
        return f".NET {output([tool('dotnet/dotnet', 'dotnet'), '--version'])}"
    if name == "node":
        return f"Node {output([tool('node/bin/node', 'node'), '--version'])}"
    if name.startswith("dart"):
        return output([tool("dart-sdk/bin/dart", "dart"), "--version"])
    return f"Python {platform.python_version()}"


# --- Running ---

# The servers that use several cores by themselves, told how many by HTTP_BENCH_WORKERS (Kestrel by the CPUs it may use).
OWN_WORKERS = ["node", "rust", "go", "zig", "java", "dotnet"]

def fast_cores():
    """One CPU of each physical core, the fastest cores first and CPU 0's last: it takes most of the machine's interrupts."""
    cores = {}
    for cpu in sorted(os.sched_getaffinity(0)):
        base = Path(f"/sys/devices/system/cpu/cpu{cpu}")
        try:
            siblings = (base / "topology/thread_siblings_list").read_text().strip()
            speed = int((base / "cpufreq/cpuinfo_max_freq").read_text())
        except (OSError, ValueError):
            siblings, speed = str(cpu), 0
        cores.setdefault(siblings, (cpu == 0, -speed, cpu))
    return [str(cpu) for _, _, cpu in sorted(cores.values())]


def descendants(pid):
    """`pid` and every process below it."""
    children = [int(child) for task in Path(f"/proc/{pid}/task").iterdir() for child in (task / "children").read_text().split()]
    return [pid, *(below for child in children for below in descendants(child))]


class RunningServer:
    """A server process on its own CPUs, from its PORT line until the block ends. `pids` are its and its children's."""

    def __init__(self, command, env, cpus, *arguments):
        self.command = ["taskset", "-c", cpus, *command, *map(str, arguments)]
        self.env = env

    def __enter__(self):
        # taskset execs the server, so the process's id is the server's.
        self.process = subprocess.Popen(self.command, env=self.env, stdout=subprocess.PIPE, text=True)
        ready, _, _ = select.select([self.process.stdout], [], [], 20)
        line = self.process.stdout.readline() if ready else ""
        if not line.startswith("PORT "):
            self.__exit__()
            raise RuntimeError(f"{shlex.join(self.command)} did not say its port")
        self.port = int(line.split()[1])
        time.sleep(0.1)
        self.pids = descendants(self.process.pid)
        return self

    def __exit__(self, *_):
        self.process.kill()
        self.process.wait()
        self.process.stdout.close()


@contextlib.contextmanager
def running(name, command, env, options, file):
    """The server's port and processes, with `options.workers` workers: its own, or as many processes sharing a port."""
    if options.workers == 1 or name in OWN_WORKERS:
        env = dict(env or os.environ, HTTP_BENCH_WORKERS=str(options.workers))
        if name == "dotnet" and options.workers > 1:
            env["DOTNET_gcServer"] = "1"  # A heap for each core, ASP.NET Core's default.
        if name == "go":
            env["GOMAXPROCS"] = str(options.workers)
        with RunningServer(command, env, options.server_cpus, file) as server:
            yield server.port, server.pids
        return
    with contextlib.ExitStack() as stack:
        port, pids = 0, []
        for _ in range(options.workers):
            server = stack.enter_context(RunningServer(command, env, options.server_cpus, file, port))
            port = server.port
            pids += server.pids
        yield port, pids


def drive(options, port, pids, workload, file):
    connections = 250 if workload == "sse_mixed" else options.connections
    pids = ",".join(map(str, pids))
    load = ["--threads", options.driver_threads, "load", port, pids, options.seconds, options.warmup, connections]
    arguments = {
        "plaintext": [*load, 0, "/plaintext", "Hello, World!"],
        "json": [*load, 0, "/json?name=haxeon", '{"message":"Hello, World!","name":"haxeon","id":"bench-42"}',
                 "X-Request-Id: bench-42", "User-Agent: http-server-bench", "Accept: application/json"],
        "sse_mixed": [*load, 500, "/plaintext", "Hello, World!"],
        "upload": ["upload", port, pids, options.upload_mib * MIB, 5],
        "file": ["file", port, pids, file, 15],
    }[workload]
    result = subprocess.run(["taskset", "-c", options.driver_cpus, str(DRIVER), *map(str, arguments)], timeout=60,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if result.returncode:
        raise RuntimeError(result.stderr.strip()[-400:])
    return json.loads(result.stdout)


def measure(options, commands, file):
    """Rounds are the outer loop, so a change in the machine's load falls on every target alike."""
    samples = {}
    for number in range(options.rounds):
        for name, (command, env) in commands.items():
            for workload in options.workloads:
                print(f"\r\033[Kround {number + 1}/{options.rounds}: {name} {workload}", end="", file=sys.stderr)
                try:
                    with running(name, command, env, options, file) as (port, pids):
                        result = drive(options, port, pids, workload, file)
                except (RuntimeError, subprocess.TimeoutExpired) as error:
                    print(f"\r\033[K{name} {workload}: {error}", file=sys.stderr)
                    samples.setdefault(workload, {}).setdefault(name, {"failures": []}).setdefault("failures", []).append(str(error))
                    continue
                samples.setdefault(workload, {}).setdefault(name, {}).setdefault("rounds", []).append(result)
    print("\r\033[K", end="", file=sys.stderr)
    for targets in samples.values():
        for entry in targets.values():
            rounds = entry.get("rounds")
            if rounds:
                entry["median"] = {key: statistics.median(sample[key] for sample in rounds) for key in rounds[0]}
    return samples


# --- Reporting ---

def mib(kib):
    return f"{kib / 1024:.1f}"


def columns(options, workload, median, rounds, reference):
    if workload in ("plaintext", "json", "sse_mixed"):
        rates = [sample["rps"] for sample in rounds]
        share = f"{100 * median['rps'] / reference['rps']:.0f}%" if reference else "-"
        cells = [f"{median['rps']:,.0f}", f"{min(rates):,.0f}-{max(rates):,.0f}", share, f"{median['p50_us'] / 1000:.2f}",
                 f"{median['p95_us'] / 1000:.2f}", f"{median['p99_us'] / 1000:.2f}", f"{median['cpu_us_per_request']:.2f}",
                 mib(median["rss_live_kib"])]
        if options.workers > 1:
            cells[-1:-1] = [f"{median['cpu_cores']:.1f}", f"{100 * median['busiest_driver_thread']:.0f}%"]
        if workload == "sse_mixed":
            cells.append(f"{(median['rss_watchers_kib'] - median['rss_before_kib']) / 500:.1f}")
        return cells
    growth = mib(median["peak_kib"] - median["rss_before_kib"])
    if workload == "upload":
        return [f"{median['mib_per_second']:,.0f}", mib(median["peak_kib"]), growth]
    return [f"{median['full_mib_per_second']:,.0f}", f"{median['range_mib_per_second']:,.0f}", mib(median["peak_kib"]), growth]


LOAD_HEADERS = ["req/s", "min-max", "of C", "p50 ms", "p95 ms", "p99 ms", "CPU µs/req", "RSS MiB"]
HEADERS = {"plaintext": LOAD_HEADERS, "json": LOAD_HEADERS, "sse_mixed": [*LOAD_HEADERS, "KiB/SSE conn"],
           "upload": ["MiB/s", "peak RSS MiB", "growth MiB"],
           "file": ["200 MiB/s", "206 MiB/s", "peak RSS MiB", "growth MiB"]}


def headers(options, workload):
    names = HEADERS[workload]
    if options.workers > 1 and workload in ("plaintext", "json", "sse_mixed"):
        at = names.index("RSS MiB")
        return [*names[:at], "server cores", "busiest driver thread", *names[at:]]
    return names


def report(options, samples):
    titles = {"plaintext": f"{options.connections} keep-alive connections", "json": f"{options.connections} keep-alive connections",
              "sse_mixed": "500 idle SSE watchers, 250 keep-alive connections on /plaintext",
              "upload": f"POST of {options.upload_mib} MiB", "file": f"{options.file_mib} MiB file, whole and half of it by Range"}
    lines = []
    for workload, targets in samples.items():
        lines += [f"### `{workload}`: {titles[workload]}", "", "| target | " + " | ".join(headers(options, workload)) + " |",
                  "|---|" + "---:|" * len(headers(options, workload))]
        reference = targets.get("nativekit-c", {}).get("median")
        for name, entry in targets.items():
            if "median" in entry:
                cells = columns(options, workload, entry["median"], entry["rounds"], reference)
                note = f" ({len(entry['failures'])} failed rounds)" if entry.get("failures") else ""
                lines.append(f"| `{name}`{note} | " + " | ".join(cells) + " |")
            else:
                lines.append(f"| `{name}` | failed: {entry['failures'][0]} |")
        lines.append("")
    return "\n".join(lines)


def machine(options):
    cpu = re.search(r"model name\s*: (.*)", Path("/proc/cpuinfo").read_text())
    memory = re.search(r"MemTotal:\s*(\d+)", Path("/proc/meminfo").read_text())
    return {"cpu": cpu[1] if cpu else platform.machine(), "cores": os.cpu_count(),
            "mem_gib": round(int(memory[1]) / MIB, 1) if memory else None, "kernel": platform.release(),
            "server_cpus": options.server_cpus, "driver_cpus": options.driver_cpus, "workers": options.workers,
            "driver_threads": options.driver_threads}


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
    parser.add_argument("--targets", type=names(TARGETS), default=TARGETS, help="comma-separated (default: all)")
    parser.add_argument("--workloads", type=names(WORKLOADS), default=WORKLOADS, help="comma-separated (default: all)")
    parser.add_argument("--compare", action="append", default=[], metavar="NAME=COMMAND",
                        help="also measure a server already built, such as one kept from another revision")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--seconds", type=float, default=1.5, help="measured time of each load workload")
    parser.add_argument("--warmup", type=float, default=0.7, help="load before it")
    parser.add_argument("--connections", type=int, default=256)
    parser.add_argument("--upload-mib", type=int, default=32)
    parser.add_argument("--file-mib", type=int, default=32)
    parser.add_argument("--server-cpus", help="taskset list for the server (default: one fast core)")
    parser.add_argument("--driver-cpus", help="taskset list for the driver (default: another)")
    parser.add_argument("--workers", type=int, default=1, help="processes or threads of each server, one for each of its cores")
    parser.add_argument("--driver-threads", type=int, default=1, help="threads of the driver's load workloads")
    parser.add_argument("--json", type=Path, help="write every sample here")
    options = parser.parse_args()
    if sys.platform != "linux":
        parser.error("the driver uses epoll and /proc: Linux only")
    cores = fast_cores()
    if len(cores) < 2:
        parser.error("needs two physical cores: one for the server, one for the driver")
    if options.workers > 1 and not (options.server_cpus and options.driver_cpus):
        parser.error("--workers needs --server-cpus and --driver-cpus")
    options.server_cpus = options.server_cpus or cores[0]
    options.driver_cpus = options.driver_cpus or cores[1]

    BUILD.mkdir(exist_ok=True)
    sh([os.environ.get("CXX", "c++"), "-std=c++20", "-O2", "-pthread", HERE / "driver.cpp", "-o", DRIVER])
    file = BUILD / "payload.bin"
    if not file.is_file() or file.stat().st_size != options.file_mib * MIB:
        file.write_bytes(os.urandom(options.file_mib * MIB))
    commands, versions, skipped, failed = {}, {}, {}, {}
    for name in options.targets:
        try:
            commands[name] = BUILDERS[name](name)
            versions[name] = version(name)
        except Skip as reason:
            skipped[name] = str(reason)
            print(f"skipping {name}: {reason}", file=sys.stderr)
        except (RuntimeError, subprocess.TimeoutExpired) as error:
            failed[name] = str(error)
            print(f"{name} did not build: {error}", file=sys.stderr)
    for extra in options.compare:
        name, _, command = extra.partition("=")
        commands[name] = (shlex.split(command), dict(os.environ))

    about = machine(options)
    date, load_start = datetime.date.today().isoformat(), os.getloadavg()[0]
    samples = measure(options, commands, file)
    load_end = os.getloadavg()[0]
    print(report(options, samples))
    print(f"{about['cpu']}, Linux {about['kernel']}; server on CPU {about['server_cpus']} with "
          f"{options.workers} worker(s), driver on CPU {about['driver_cpus']} with {options.driver_threads} thread(s); medians of {options.rounds} rounds; load average {load_start:.1f} at the start")
    if options.json:
        settings = {key: getattr(options, key) for key in ("rounds", "seconds", "warmup", "connections", "upload_mib", "file_mib")}
        run = {"date": date, "machine": about, "load_start": load_start, "load_end": load_end, "settings": settings,
               "versions": versions, "targets": list(commands), "skipped": skipped, "failed": failed, "workloads": samples}
        options.json.parent.mkdir(parents=True, exist_ok=True)
        options.json.write_text(json.dumps(run, indent=1) + "\n")
    return 1 if failed or any("failures" in entry for targets in samples.values() for entry in targets.values()) else 0


if __name__ == "__main__":
    sys.exit(main())
