#!/usr/bin/env python3
"""Guards the cost of the compiler against tests/perf/*-baseline.json: compiling a frozen copy of its sources once and in a
compile server, and building a small project from a cold start.

    scripts/perf-guard.py                          measure, compare, fail on a regression beyond a metric's tolerance
    scripts/perf-guard.py --update                 also write into the baselines the metrics that improved beyond their tolerance
    scripts/perf-guard.py --raise=METRIC=REASON    also write METRIC's measured value though it is higher, with REASON beside it in
                                                   the baseline (`raise_reason`); repeat it for each metric raised
    scripts/perf-guard.py --repin=REV=REASON       move both frozen inputs (input_revision, ui_input_revision) to REV, a commit
                                                   origin/main holds, and write the metrics measured on them that moved beyond
                                                   their tolerance either way, the higher ones with the move and REASON beside them;
                                                   a REV whose inputs do not type-check leaves the baselines as they were
    scripts/perf-guard.py --only=incremental       only one part (self-compile, incremental, incremental-scenarios, small-project,
                                                   live, lsp or codegen); `--only incremental` is the same
    scripts/perf-guard.py --quick                  only the edit-cost session, without its signature edit, and the edit-scaling
                                                   session (see below): a few minutes, for a change to the IR, the backends or
                                                   the typer
    scripts/perf-guard.py --machine-independent    on a machine other than the baselines' (CI): fail only on the metrics any
                                                   machine measures alike; compare and print instructions and times
    scripts/perf-guard.py --live-owners            also print the live part's live data by owner (a full census: slower)
    scripts/perf-guard.py --no-cache               measure every part though the cache holds it, and keep what was measured
    scripts/perf-guard.py --check-inputs           only type-check both frozen inputs with the checkout's compiler, measuring
                                                   nothing (half a minute): a language rule their code breaks, or a standard library
                                                   API they use that is gone, leaves every part that compiles them measuring
                                                   nothing, so the push hook and CI run this

A baseline never moves up by itself: a metric that got worse within its tolerance is not written, so a series of updates
cannot ratchet it, and one raised on purpose carries why. A metric written as an improvement drops the raise reason it had.

Every metric fails the run beyond its tolerance, but they do not weigh the same. In order, the compiler is optimized for:
  1. edit latency in the compile server: main-thread instructions of a no-op rebuild (the floor every build pays), of a body edit
     and of a signature edit
  2. startup, which dominates a small project's build: instructions of a cold small-project build and check
  3. the compile server's live data, weighted above the one-shot compile's peak
These are the primary metrics: marked `*` where compared, and summed up in the first line of the summary the run ends with.
The cold self-compile (instructions, wall, peak RSS, allocation, live data) and the incremental part's allocation and function
counts are regression guards: they keep a change from making the rest worse, and are not themselves the target.

Two compiles, both in release mode: the tool-cache compiler builds the compiler from the checkout, and that build, which carries
the checkout's own code generation, compiles the frozen input: the compiler's sources at the revision the self-compile baseline
names (`input_revision`, extracted with git archive), the same for every checkout, so a change that adds code does not grow
what it is measured on, with the checkout's standard library, which ships with the compiler. The second compile is the one measured,
and like every compile the guard measures it is the request `haxeon build` sends for the program (cli_request, which lists the
few deliberate differences), so what the CLI's request makes each build do is measured too:
  allocated bytes   the driver's allocation phases summed (deterministic)
  collections       the driver phases' GC count
  live bytes        live data at the phase boundaries (tables, IR, backend), from a heap census taken there in a second
                    run of the same compile (deterministic to a fraction of a megabyte)
  peak RSS          the process's maximum resident set, an outcome of the collection schedule: gated loosely
  instructions      main-thread instructions:u from perf, when perf is installed and allowed; skipped otherwise
  cycles            main-thread cycles:u beside them, reported, never compared (they vary with the machine's load)
  wall              reported, never compared (noisy on a shared machine)

The incremental part (tests/perf/incremental-baseline.json) runs that build's compile server (CompilerServer, which keeps its
session) on a copy of the frozen input, through a scripted series of builds: cold, two no-op rebuilds, a body-only edit of the
entry module made and taken back a few times, an edit to a widely used constructor's signature, then the body edit again. Per
build it reads allocated bytes (the driver's allocation phases), functions retyped, artifacts invalidated and functions
regenerated (deterministic), and wall (reported). A heap census after each build (live data at its end, pages only) gives the
session's live bytes after the last body edit before the signature edit and their growth over the last of those, which stays
near zero unless the session keeps something from every build.

A second session of that server, without the census and the invalidation reports, measures what an edit costs: main-thread
instructions:u (cycles:u reported) of the no-op rebuild and of the body edit (each the median of three) and of the signature
edit, from perf --per-thread attached to the server around each build, and the collector's work in the body edit: the
collections inside it and their milliseconds (the driver's allocation phases, from the runtime's gc_collections and
gc_mark_micros), each the mean of the three. Main-thread instructions leave out marking, a fair part of an edit, which runs on
the collector's mark threads; these count it. The server compiles on a thread of its own, which inherits the main thread's
counters, so the main thread's row holds the build's work. Each build starts once the server has settled from the one before
(its collection between requests), and reports, never compares, its wall and the server's peak resident set over it. The
instructions are skipped where perf is not available; the collections are not.

The edit-scaling session (measure_edit_scaling) runs that server in development mode on the compile-speed benchmark's
generated program at two sizes (SCALING_UNITS) and gates the body edit's main-thread instructions at each and the slope between
them, per unit: the per-build work over the whole program, which the frozen input, one size, cannot tell from the edit's own.

A third session reports edit wall, never compared: the no-op rebuild, the body edit and the signature edit on the compile
server built ahead of time (haxeon-aot `serve`), the server a user's edits run on, with the collector marking on its threads
as a user's does (the other sessions ask for serial marking, CompileServer). The guard builds
haxeon-aot when it is not current (`haxeon dev aot`), for this session and the small project's aot mode, while the parts before
them measure on the VM (AotBuild), and removes it again at the end, so a checkout that had no current one is left without one,
as the aot-compiler suite leaves it.

The incremental-scenarios part (tests/perf/incremental-scenarios-baseline.json, measure_scenarios) drives the same compile server,
on the VM and in development mode, on the compile-speed benchmark's generated program through what the other sessions leave out:
  restarted_*        a server stopped and started again from the query store it wrote: a no-op, a body edit, and the resident set
                     once its idle pause has written the store, compacted the heap and evicted the store's mapped segments
  hlc_*              a body edit of the program as C (--target=hlc): the C files whose content it changes, and the time from the
                     edit to the linked executable (compile, ninja, link)
  wasm_gc_*          a body edit of the program as a Wasm-GC module
  *_recovery_*       the build that follows one a syntax error or a type error failed, once the error is fixed
  module_add_delete_ a module added with a call of it, then deleted: the functions both builds type, and, from the heap census over
                     several such cycles, the live data the session keeps of the modules that are gone
With --machine-independent it measures no times, so it builds no C and restarts once.

The small-project part (tests/perf/small-project-baseline.json) runs the CLI built from the checkout (`haxeon build` and
`haxeon check` of tests/perf/small-project) as a user does, from no compile server running: the CLI starts the project's
server and asks it to compile. It reads instructions:u of every process the command starts, counted until the server leaves
(perf cannot follow a detached server per thread), and the bytes the server allocated for the request (its worker
allocations); wall of the CLI is reported, never compared. The CLI keeps the digests of the files it fingerprints in a store
(build.execution.DigestStore), which the guard gives a file of its own (HAXEON_DIGEST_STORE), emptied at the start of each mode:
an unmeasured build fills it, as a user's first build does, and each measured command then runs on a fresh copy of the project.
One more build, with the store emptied again (`*_build_empty_store_instructions`, a regression guard), measures the build that
hashes every input, the checked-in compiler and the compiler's sources among them. No command the guard runs reads or writes the user's
store. The build and unit caches, which the CLI otherwise shares between the user's projects, are in the project's copy
(HAXEON_BUILD_CACHE, HAXEON_UNIT_CACHE), so each command starts from empty ones. It runs in two modes, each with metrics of its
own, so the result never depends on what happens to be built:
  vm    always: haxeon-aot set aside for the run, so the CLI and the server are the VM running their bytecode (the server's
        compiled once into the guard's session directory)
  aot   the CLI and compiler built ahead of time (haxeon-aot, built first when not current): it runs the CLI and serves the
        compile.

Measures on Linux x86-64 only, where the baseline was taken; elsewhere it says so and passes. A metric beyond its tolerance
below the baseline passes and asks for the baseline to be updated (--update), so gains are locked in.

Each part's metrics are cached (part_cache_key) by what decides them: the committed tree but for the baselines, the VM's native
files, the frozen inputs, this script and the machine. So a commit is measured once on a machine: comparing a change with its
base, or checking again after writing a baseline, measures only what was not measured before. A checkout with uncommitted
changes, or untracked files where the guard reads sources, is measured every time.
"""
import collections
import functools
import glob
import hashlib
import json
import os
import platform
import re
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import time
import tomllib
import urllib.parse

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BASELINE = os.path.join(ROOT, "tests", "perf", "self-compile-baseline.json")
INCREMENTAL_BASELINE = os.path.join(ROOT, "tests", "perf", "incremental-baseline.json")
SCENARIOS_BASELINE = os.path.join(ROOT, "tests", "perf", "incremental-scenarios-baseline.json")
SMALL_PROJECT_BASELINE = os.path.join(ROOT, "tests", "perf", "small-project-baseline.json")
LSP_BASELINE = os.path.join(ROOT, "tests", "perf", "lsp-baseline.json")
CODEGEN_BASELINE = os.path.join(ROOT, "tests", "perf", "codegen-baseline.json")
SMALL_PROJECT = os.path.join(ROOT, "tests", "perf", "small-project")
CODEGEN_DIR = os.path.join(ROOT, "tests", "perf", "codegen")
ALL_PARTS = ("self-compile", "incremental", "incremental-scenarios", "small-project", "live", "lsp", "codegen")
SOURCE_ROOTS = ["src", "stdlib"]
# What the frozen input pins: the program compiled, `src` and the libraries under `lib`. The standard library ships with the compiler,
# which names its declarations (the runtime's ABI), so it comes from the checkout; a pinned copy would break with the first change
# that couples the two.
PROGRAM_DIRECTORIES = ["src", "lib"]
# The checkout's compiler entry, and the frozen input's: the input names its entry as it was at input_revision, so a rename in the
# checkout moves INPUT_ENTRY (and BODY_EDIT's path) only with the input (--repin).
ENTRY = "compiler.driver.CompilerMain"
INPUT_ENTRY = "compiler.driver.CompilerMain"
SERVER_ENTRY = "cli.CompilerServer"
LSP_ENTRY = "editor.lsp.LspMain"
# Where the measured programs and the trees they compile are written (measured_root), set by main. A compile's work follows the
# length of the paths it reads and writes, so under the output directory, whose path is the checkout's, two checkouts would
# measure differently with nothing else changed. Everything a measured process is pointed at goes here: the trees, the
# projects, the digest store. The logs stay in the output directory.
MEASURED = None


def measured_root(out):
    """The directory MEASURED names for the output directory `out`: one of its own, so that guards run from two checkouts do not
    share one, at a path of the same length whatever `out` is. Under /var/tmp, whose few entries change little: the CLI lists each
    directory above a project for its workspace file, and /tmp holds whatever the machine's other programs left there."""
    root = os.path.join("/var/tmp", "haxeon-perf-guard", hashlib.sha256(os.path.realpath(out).encode()).hexdigest()[:16])
    os.makedirs(root, exist_ok=True)
    return root


CACHE = os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"), "haxeon", "perf-guard")
# The baselines are what a measurement is compared with, never what it measures: writing one keeps the cache.
BASELINE_FILES = re.compile(r"tests/perf/[^/]+-baseline\.json")


@functools.cache
def measured_state():
    """The digest of what decides every part's metrics but the part itself, or the reason there is none (a tuple: digest, reason).

    The tree is the commit's, the baselines left out, and counts only when the checkout holds no uncommitted change but to them and
    nothing untracked where the guard reads sources (SOURCE_ROOTS, tests/perf): the compiler is built from the files on disk. The VM is
    its native files as built, which a moved pin leaves stale until it is built again; the programs beside it (`.hl`, haxeon-aot)
    are built from the tree."""
    changed = run(["git", "status", "--porcelain", "--untracked-files=no"]).splitlines() + run(
        ["git", "status", "--porcelain", "--untracked-files=all", "--"] + SOURCE_ROOTS + ["tests/perf"]).splitlines()
    if any(not BASELINE_FILES.fullmatch(line[3:]) for line in changed):
        return None, "the checkout has changes not committed"
    digest = hashlib.sha256()
    for line in run(["git", "ls-tree", "-r", "HEAD"]).splitlines():
        if not BASELINE_FILES.fullmatch(line.split("\t", 1)[1]):
            digest.update(line.encode() + b"\n")
    for directory in (os.path.join(ROOT, "out", "sdk", "bin"), os.path.join(ROOT, "out", "sdk", "lib")):
        for path in sorted(glob.glob(os.path.join(directory, "**"), recursive=True)):
            name = os.path.basename(path)
            if not os.path.isfile(path) or name.endswith((".hl", ".sources")) or name.startswith(("haxeon-aot", "haxeon-cli-aot")):
                continue
            digest.update(os.path.relpath(path, ROOT).encode() + b"\0")
            with open(path, "rb") as source:
                digest.update(hashlib.sha256(source.read()).digest())
    for path, field in ((BASELINE, "input_revision"), (LIVE_BASELINE, "ui_input_revision")):
        with open(path) as source:
            digest.update(json.load(source)[field].encode() + b"\0")
    with open(os.path.abspath(__file__), "rb") as source:
        digest.update(source.read())
    with open("/proc/cpuinfo") as source:
        model = next((line for line in source if line.startswith("model name")), "")
    digest.update(model.encode() + str(os.cpu_count()).encode())
    digest.update((os.environ.get("HAXEON_COMPILER_HL") or "").encode())
    return digest.hexdigest(), None


def part_cache_key(part):
    """The file part `part`'s metrics are cached in, or None when the checkout's state cannot name them (measured_state)."""
    state, _ = measured_state()
    return None if state is None else os.path.join(CACHE, f"{part}-{state[:32]}.json")


def cached_part(part):
    """The cached result of part `part` (a dict: metrics, reported), or None."""
    path = part_cache_key(part)
    if path is None or not os.path.exists(path):
        return None
    with open(path) as source:
        entry = json.load(source)
    print(f"perf-guard: {part} from the cache, measured {entry['measured_at']} on {entry['commit'][:12]} ({path})")
    return entry


def keep_part(part, metrics, reported=None):
    """Caches part `part`'s measurement, when the checkout's state names it."""
    path = part_cache_key(part)
    if path is None:
        return
    os.makedirs(CACHE, exist_ok=True)
    entry = {"measured_at": time.strftime("%Y-%m-%d %H:%M:%S"), "commit": run(["git", "rev-parse", "HEAD"]).strip(),
             "metrics": metrics, "reported": reported or {}}
    with open(path + ".tmp", "w") as target:
        json.dump(entry, target, indent="\t")
    os.replace(path + ".tmp", path)


def run(command, **kwargs):
    return subprocess.run(command, cwd=ROOT, check=True, text=True, stdout=subprocess.PIPE, **kwargs).stdout


def hashlink():
    directory = run([os.path.join(ROOT, "scripts", "hashlink-path.sh")]).strip()
    paths = [os.path.join(ROOT, "out"), directory]
    if os.environ.get("LD_LIBRARY_PATH"):
        paths.append(os.environ["LD_LIBRARY_PATH"])
    os.environ["LD_LIBRARY_PATH"] = ":".join(paths)
    return os.path.join(directory, "hl")


def compiler_arguments(sources, output, entry=ENTRY):
    """The arguments that build the program `entry` of the compiler's sources (SOURCE_ROOTS, listed in `sources`) in release
    mode, as the compiler's own build does: the guard's tools, not a request it measures (cli_request)."""
    return ["--build-mode=release", f"--entry={entry}"] + [f"--root={root}" for root in SOURCE_ROOTS] + [
        f"--sources-file={sources}", f"--output={output}"]


def build_compiler(hl, compiler, sources, output, entry, log_path):
    """Builds the checkout's `entry` with `compiler` (compiler_arguments)."""
    with open(log_path, "w") as log:
        status = subprocess.run([hl, "--gc-full-only", compiler] + compiler_arguments(sources, output, entry), cwd=ROOT, stdout=log,
                                stderr=subprocess.STDOUT).returncode
    if status != 0:
        raise SystemExit(f"perf-guard: building {entry} failed (exit {status}); log: {log_path}")


# The verbosity the guard's requests ask for (cli_request).
REPORTS = "detailed"


def cli_request(project, package, entry, roots, stdlib, build_mode, sources=None, verbosity="minimal"):
    """The compile request `haxeon build` sends for `project`, a HashLink program of one package, `package` with its source
    `roots`, run from `project` without a terminal (build.provider.CompilerProvider, then compiler.driver.ReportStyle's
    presentation); writes the listing of its sources where the CLI does, at the output's side. `sources` are the manifest's
    when it lists them, else every `.hx` file under the roots, as the CLI collects them; `build_mode` is the CLI's
    `--build-mode`. With `package` None the sources are outside any package (frozen_request). Change this with
    CompilerProvider: every request the guard measures is this one.

    The guard's requests differ from the CLI's only in:
      verbosity   REPORTS: the reports the guard reads (driver allocation phases) come at the detailed level, which costs what a
                  user's build does; the CLI asks for minimal, and the diagnostic level adds the IR pass reports and metering
      stdlib      a copy of the checkout's standard library under MEASURED (measured_stdlib), not the SDK's: a compile's work
                  follows the length of the paths it reads
    and benchmarks/compile-speed/run.py sends it as is."""
    output = os.path.join(project, "build", "host", "main.hl")
    if sources is None:
        sources = sorted(os.path.join(directory, name) for root in roots for directory, _, names in os.walk(root)
                         for name in names if name.endswith(".hx"))
    os.makedirs(os.path.dirname(output), exist_ok=True)
    with open(output + ".sources.txt", "w") as listing:
        listing.write("".join(path + "\n" for path in sources))
    return (["--target=hl", f"--build-mode={build_mode}", f"--output={output}", f"--entry={entry}",
             f"--inputs-output={output}.inputs.json"]
            + ([f"--source-package={package}={project}"] if package else [])
            + [f"--root={root}" for root in roots]
            + [f"--sources-file={output}.sources.txt", f"--stdlib={stdlib}", f"--verbosity={verbosity}",
               "--diagnostic-format=full", "--color=never", f"--diagnostic-directory={project}"])


def measured_stdlib():
    """The copy of the checkout's standard library under MEASURED that every measured request names (cli_request), written
    by frozen_input."""
    return os.path.join(MEASURED, "stdlib")


def program_roots(tree):
    """The source roots of the frozen input at `tree`: `src` and each library under `lib`, as the input's revision lays them out,
    which the checkout's own layout (SOURCE_ROOTS) may have moved on from."""
    libraries = os.path.join(tree, "lib")
    if not os.path.isdir(libraries):
        return [os.path.join(tree, "src")]
    return [os.path.join(tree, "src")] + [os.path.join(libraries, name) for name in sorted(os.listdir(libraries))
                                          if os.path.isdir(os.path.join(libraries, name))]


def frozen_request(tree):
    """The request for the frozen input at `tree` (a copy of it): the compiler's program in release mode, the mode its baselines
    are taken in, outside any package, as the compiler's own build and check_inputs compile it: it calls `internal` members of
    the standard library, which no package may."""
    return cli_request(tree, None, INPUT_ENTRY, program_roots(tree),
                       measured_stdlib(), "release", verbosity=REPORTS)


def list_sources(tree, listing_path):
    """Writes the `.hx` files under `tree`'s source roots, relative to it, to `listing_path`."""
    with open(listing_path, "w") as listing:
        for root in SOURCE_ROOTS:
            for directory, _, names in sorted(os.walk(os.path.join(tree, root))):
                for name in sorted(names):
                    if name.endswith(".hx"):
                        listing.write(os.path.relpath(os.path.join(directory, name), tree) + "\n")


def frozen_input(out):
    """The frozen input's tree: the program at the baseline's revision (extracted once per revision); and the checkout's
    standard library, copied to measured_stdlib."""
    with open(BASELINE) as source:
        revision = json.load(source)["input_revision"]
    tree = os.path.join(out, "input-" + revision[:12])
    if not os.path.exists(os.path.join(tree, ".extracted")):
        shutil.rmtree(tree, ignore_errors=True)
        os.makedirs(tree)
        extract(ROOT, revision, PROGRAM_DIRECTORIES, tree)
        open(os.path.join(tree, ".extracted"), "w").close()
    shutil.rmtree(measured_stdlib(), ignore_errors=True)
    shutil.copytree(os.path.join(ROOT, "stdlib"), measured_stdlib())
    return tree


def fetch_revision(repository, revision):
    if subprocess.run(["git", "cat-file", "-e", revision + "^{tree}"], cwd=repository,
                      stderr=subprocess.DEVNULL).returncode != 0:
        subprocess.run(["git", "fetch", "--quiet", "--no-recurse-submodules", "--depth=1", "origin", revision], cwd=repository,
                       check=True)


def extract(repository, revision, paths, tree):
    """Writes `paths` of `repository` at `revision` into `tree` (git archive), without the submodules in them. A shallow clone
    (CI's) lacks the revision: it is fetched alone, without the submodules, whose pins it may not reach."""
    fetch_revision(repository, revision)
    # A revision need not have each path (`lib` left the compiler's sources), which git archive refuses to be asked for.
    paths = subprocess.run(["git", "ls-tree", "--name-only", revision, "--"] + paths, cwd=repository, check=True, text=True,
                           stdout=subprocess.PIPE).stdout.splitlines()
    archive = subprocess.run(["git", "archive", revision, "--"] + paths, cwd=repository, check=True,
                             stdout=subprocess.PIPE).stdout
    subprocess.run(["tar", "-x", "-C", tree], input=archive, check=True)


@functools.cache
def perf_unavailable():
    if shutil.which("perf") is None:
        return "perf is not installed"
    try:
        with open("/proc/sys/kernel/perf_event_paranoid") as source:
            level = int(source.read())
    except OSError:
        return "no perf_event_paranoid"
    if level > 2:
        return f"perf_event_paranoid is {level}"
    # A virtual machine may expose no hardware counters, which perf reports only when it is asked to count.
    pin, prefix = performance_cores()
    probe = subprocess.run(pin + ["perf", "stat", "-x,", "-e", prefix + "instructions/u", "--", "true"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    if not any(row.split(",")[0].isdigit() for row in probe.stderr.splitlines()):
        return "perf counts no instructions here: " + probe.stderr.strip().replace("\n", " ")[:200]
    return None


def performance_cores():
    """The command prefix and perf event prefix that keep a measured process on one core type and count its counter.

    On a hybrid CPU each core type has its own counter, multiplexed and extrapolated when the thread moves between them: keep the
    process on the performance cores and count theirs. Elsewhere the one core type's counter is `cpu`'s: an event written
    `instructions/u` without it names no counter."""
    hybrid = "/sys/bus/event_source/devices/cpu_core/cpus"
    if os.path.exists(hybrid):
        with open(hybrid) as source:
            return ["taskset", "-c", source.read().strip()], "cpu_core/"
    return [], "cpu/"


def measure(hl, compiler, tree, log_path):
    """Runs one compile of the frozen input at `tree`, from there as the CLI's compile without a server does; returns its
    metrics."""
    env = dict(os.environ, HL_GC_MARK_SERIAL="1",
               HAXEON_IR_THREADS=os.environ.get("HAXEON_IR_THREADS", "4"),
               HAXEON_SECTION_THREADS=os.environ.get("HAXEON_SECTION_THREADS", "4"))
    skip = perf_unavailable()
    command, prefix = [hl, "--gc-full-only", compiler] + frozen_request(tree), ""
    if skip is None:
        pin, prefix = performance_cores()
        command = pin + command
    events = {prefix + "instructions/u": "main_thread_instructions", prefix + "cycles/u": "main_thread_cycles"}
    started = time.monotonic()
    with open(log_path, "w") as log:
        process = subprocess.Popen(command, cwd=tree, env=env, stdout=log, stderr=subprocess.STDOUT)
        counter = None
        if skip is None:
            counter = subprocess.Popen(["perf", "stat", "--per-thread", "-x,", "-e", ",".join(events), "-p", str(process.pid)],
                                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        _, status, usage = os.wait4(process.pid, 0)
        process.returncode = os.waitstatus_to_exitcode(status)
    wall = time.monotonic() - started
    metrics = {"peak_rss_bytes": usage.ru_maxrss * 1024, "wall_seconds": round(wall, 2)}
    if counter is not None:
        _, errors = counter.communicate()
        # One row per thread, core type and event: `comm-tid,count,unit,event,...`; the main thread's tid is the pid.
        rows = [row.split(",") for row in errors.splitlines()]
        for event, name in events.items():
            counts = [int(row[1]) for row in rows
                      if len(row) > 3 and row[0].endswith(f"-{process.pid}") and row[1].isdigit() and row[3] == event]
            if counts:
                metrics[name] = sum(counts)
        if "main_thread_instructions" not in metrics:
            skip = "perf counted nothing: " + errors.strip().replace("\n", " ")[:200]
    with open(log_path) as source:
        log = source.read()
    if process.returncode != 0 or "driver allocation phases:" not in log:
        sys.stderr.write(log[-4000:])
        raise SystemExit(f"perf-guard: the measured compile failed (exit {process.returncode}); log: {log_path}; "
                         "if the error is in the frozen input, see scripts/perf-guard.py --check-inputs")
    line = next(line for line in log.splitlines() if line.startswith("driver allocation phases:"))
    fields = dict(field.split("=", 1) for field in line.split(":", 1)[1].split())
    metrics["allocated_bytes"] = sum(int(value) for key, value in fields.items() if key.endswith("-bytes"))
    metrics["collections"] = sum(int(value) for key, value in fields.items() if key.endswith("-gcs"))
    return metrics, skip


BOUNDARIES = ["tables", "ir", "backend"]


def measure_live(hl, compiler, tree, log_path):
    """Runs the compile again with a heap census at each phase boundary; returns the live bytes there."""
    env = dict(os.environ, HL_GC_MARK_SERIAL="1",
               HAXEON_IR_THREADS=os.environ.get("HAXEON_IR_THREADS", "4"),
               HAXEON_SECTION_THREADS=os.environ.get("HAXEON_SECTION_THREADS", "4"),
               HAXEON_PEAK_CENSUS=",".join(f"{name}-end" for name in BOUNDARIES))
    with open(log_path, "w") as log:
        status = subprocess.run([hl, "--gc-full-only", compiler] + frozen_request(tree), cwd=tree, env=env, stdout=log,
                                stderr=subprocess.STDOUT).returncode
    with open(log_path) as source:
        log = source.read()
    if status != 0:
        sys.stderr.write(log[-4000:])
        raise SystemExit(f"perf-guard: the census compile failed (exit {status}); log: {log_path}")
    metrics = {}
    for line in log.splitlines():
        # `census ir-end total mapped M MB resident R MB live L MB ...`
        words = line.split()
        if len(words) > 3 and words[0] == "census" and words[2] == "total" and "live" in words:
            name = words[1][:-len("-end")] if words[1].endswith("-end") else words[1]
            metrics[f"live_bytes_{name}"] = round(float(words[words.index("live") + 1]) * 1024 * 1024)
    missing = [name for name in BOUNDARIES if f"live_bytes_{name}" not in metrics]
    if missing:
        raise SystemExit(f"perf-guard: no census at the {', '.join(missing)} boundary; log: {log_path}")
    return metrics


# The edits the incremental part makes to its copy of the sources: each `old` occurs exactly once in its file. When the code they
# anchor on changes, pick another anchor of the same kind and update the incremental baseline.
BODY_EDIT = (
    "src/compiler/driver/CompilerMain.hx",
    '"haxeon compiler: internal error: " + error.message + std.StackTrace',
    '"haxeon compiler! internal error: " + error.message + std.StackTrace',
)
SIGNATURE_EDIT = ("src/compiler/core/InternalError.hx", "?previous:Exception) {",
                  "?previous:Exception, ?guardEdit:Int) {")
# A comment line inside a method: no code changes, and everything below it in the file is a line further down.
LINE_EDIT = ("src/compiler/ir/passes/IrInliner.hx", "	static function isStraightLine(fn:IrBody):Bool {",
             "	static function isStraightLine(fn:IrBody):Bool {\n\t\t// guard edit")
# A call of a function the program reached already: the method calls something else, and the program is made of the same functions.
CALL_EDIT = ("src/compiler/ir/passes/IrInliner.hx", "	static function isStraightLine(fn:IrBody):Bool {",
             "	static function isStraightLine(fn:IrBody):Bool {\n\t\tif (fn.rowLimit() < 0)\n\t\t\treturn fitsWithin(fn, MaxBlocks, SmallBudget);")
# A new method nothing calls yet: the program's functions are no longer the last build's, and nothing else is different.
METHOD_EDIT = ("src/compiler/ir/passes/IrInliner.hx", "	static function isStraightLine(fn:IrBody):Bool {",
               "	static function guardEdit(fn:IrBody):Int\n\t\treturn fn.rowLimit();\n\n	static function isStraightLine(fn:IrBody):Bool {")
# The body edit is made and taken back this many times, before the signature edit: the session's live bytes settle within the
# first few, and their growth is read over the last GROWTH_BUILDS, an even count so both ends build the same sources.
BODY_EDITS = 6
GROWTH_BUILDS = 2
# After the signature edit, the body edit again: the session now holds the rewrites of the constructor's many callers, which a
# body edit must reuse rather than redo. The second is measured, once the edit has settled.
LATE_BODY_EDITS = 2


def server_request(state, body, before_close=None):
    """Sends one request to the compile server that `state` (its state file's contents) describes; returns its responses.

    `before_close` runs once the answer has ended and before the connection closes. After a compile the server waits for that
    close before it collects (CompilerServer.awaitRequesterClose), so what `before_close` does, such as stopping a count of the
    server's instructions, comes before that collection however long the client takes."""
    payload = json.dumps(dict(body, token=state["token"])).encode()
    with socket.create_connection(("127.0.0.1", state["port"]), timeout=600) as client:
        client.sendall(struct.pack("<i", len(payload)) + payload)
        data = b""
        while True:
            chunk = client.recv(1 << 16)
            if not chunk:
                break
            data += chunk
        if before_close:
            before_close()
    return [json.loads(line) for line in data.decode().splitlines() if line]


class CompileServer:
    """A compile server on a copy of the sources, driven over its protocol (compiler.driver.CompilerServerProtocol).

    `command` runs the server given its state file's path: the VM and the server's bytecode, or haxeon-aot's `serve`. The
    environment asks for serial marking (HL_GC_MARK_SERIAL) unless `serial_mark` is off, as a session measured by wall time
    leaves it; the runtime marks serially only with one mark thread (HL_GC_THREADS=1), which no session sets, so marking runs on
    the collector's mark threads, outside the main thread's counters."""

    def __init__(self, command, tree, arguments, log_path, reports=True, serial_mark=True, environment=None):
        # `environment`: variables the server gets beside the session's own.
        # `arguments`: what each build asks for (cli_request), with the query store the CLI gives a build its worker serves
        # (build.execution.CompilerClient.withQueryStore), empty at the start: a session measures from a cold build.
        # An explicit store belongs to the caller. Restart replay carries it between servers.
        if not any(arg.startswith("--build-cache=") for arg in arguments):
            store = os.path.join(tree, "build", ".haxeon", "queries")
            shutil.rmtree(store, ignore_errors=True)
            arguments = arguments + [f"--build-cache={store}"]
        self.tree, self.arguments, self.log_path, self.reports = tree, arguments, log_path, reports
        state = os.path.join(tree, "server.json")
        env = dict(os.environ, HAXEON_COMPILER_IDLE_SECONDS="900",
                   HAXEON_IR_THREADS=os.environ.get("HAXEON_IR_THREADS", "4"),
                   HAXEON_SECTION_THREADS=os.environ.get("HAXEON_SECTION_THREADS", "4"))
        if serial_mark:
            env["HL_GC_MARK_SERIAL"] = "1"
        if reports:
            # The census at the end of each build (`write-done`) collects first and reports the live data per size class only;
            # the explanation of each build's invalidation names what it retyped and regenerated. The one at `request-start`
            # keeps the allocation count of a build from depending on what the server's threads reserved before it.
            env.update(HAXEON_PEAK_CENSUS="request-start,write-done,pause-done", HL_GC_CENSUS_PAGES_ONLY="1",
                       HAXEON_EXPLAIN_INVALIDATION="1")
        env.update(environment or {})
        self.log = open(log_path, "w")
        self.offset = 0
        self.process = subprocess.Popen(list(command) + [state], cwd=tree, env=env, stdin=subprocess.DEVNULL,
                                        stdout=self.log, stderr=subprocess.STDOUT)
        deadline = time.monotonic() + 60
        while not os.path.exists(state):
            if self.process.poll() is not None or time.monotonic() > deadline:
                raise SystemExit(f"perf-guard: the compile server did not start; log: {log_path}")
            time.sleep(0.05)
        with open(state) as source:
            self.state = json.load(source)

    def request(self, body, before_close=None):
        return server_request(self.state, body, before_close)

    def settle(self):
        """Waits until the server has finished what it does after the last request (its collection between requests): it serves a
        ping, which it does not answer but closes, only then."""
        self.request({"ping": True})

    def compile(self, label, settle=True, before_close=None):
        """One build, from a settled server (settled by the caller when not `settle`): its metrics, with its wall, the collections
        inside it and the server's peak resident set over it. `before_close` runs once the answer has ended, before the
        collection that follows the build (server_request)."""
        if settle:
            self.settle()
        # Resets the peak resident set (VmHWM) to the current one.
        with open(f"/proc/{self.process.pid}/clear_refs", "w") as refs:
            refs.write("5")
        started = time.monotonic()
        responses = self.request({"arguments": self.arguments}, before_close)
        wall = time.monotonic() - started
        # A server that died during the request may have no VmHWM or no /proc entry at all.
        # Keep the sample next to the request, but report the failed build and its log first.
        try:
            with open(f"/proc/{self.process.pid}/status") as status:
                peak = next((int(row.split()[1]) * 1024 for row in status if row.startswith("VmHWM:")), None)
        except (FileNotFoundError, ProcessLookupError):
            peak = None
        messages = [response["message"] for response in responses if "message" in response]
        # The build's own report (phases, IR passes), kept for reading a change in the metrics.
        with open(os.path.join(os.path.dirname(self.log_path), "server-messages.log"), "a") as report:
            report.write(f"== {label}\n" + "\n".join(messages) + "\n")
        with open(self.log_path) as source:
            source.seek(self.offset)
            log = source.read()
            self.offset = source.tell()
        if [response.get("status") for response in responses if "status" in response] != [0]:
            diagnostics = "".join(response["diagnostics"] for response in responses if "diagnostics" in response)
            sys.stderr.write("\n".join(messages)[-4000:] + "\n" + log[-2000:] + "\n" + diagnostics[-2000:] + "\n")
            raise SystemExit(f"perf-guard: the {label} build failed; server log: {self.log_path}")
        if peak is None:
            raise SystemExit(f"perf-guard: no peak RSS for the {label} build; server log: {self.log_path}")
        line = next((message for message in messages if message.startswith("driver allocation phases:")), None)
        if line is None and "--target=hlc" not in self.arguments:
            raise SystemExit(f"perf-guard: the {label} build reported no driver allocation phases; server log: {self.log_path}")
        # A C build reports no allocation phases, only what the server allocated for the request (`worker allocations`).
        fields = dict(field.split("=", 1) for field in line.split(":", 1)[1].split()) if line else {}
        build = {"label": label, "wall": wall, "peak_rss_bytes": peak,
                 "allocated_bytes": sum(int(value) for key, value in fields.items() if key.endswith("-bytes")),
                 "collections": sum(int(value) for key, value in fields.items() if key.endswith("-gcs")),
                 "collection_ms": sum(float(value) for key, value in fields.items() if key.endswith("-gc-ms"))}
        reuse = next((message for message in messages if message.startswith("compiler phases (reused: ")), "")
        build["phases"] = reuse
        worker = re.search(r"^worker allocations: bytes=(\d+)", "\n".join(messages), re.MULTILINE)
        if worker:
            build["worker_allocated_bytes"] = int(worker.group(1))
        build["reuse"] = reuse[len("compiler phases (reused: "):].split(", linked")[0].split(") (ms)")[0]
        # The functions the per-function IR stages made rather than took from their memos (IrStageMemos.rewrites).
        rewrites = re.search(r", stage rewrites: (\d+)", reuse)
        if rewrites:
            build["stage_rewrites"] = int(rewrites.group(1))
        for row in log.splitlines():
            words = row.split()
            # `invalidation: N artifacts, retyped R`, then `  regenerated G: [...]`
            if row.startswith("invalidation: "):
                build["invalidated_artifacts"], build["retyped_functions"] = int(words[1]), int(words[4])
            elif row.startswith("  regenerated "):
                build["regenerated_functions"] = int(words[1].rstrip(":"))
            # `census write-done total mapped M MB resident R MB live L MB ...`
            elif len(words) > 3 and words[0] == "census" and words[2] == "total" and "live" in words:
                build["live_bytes"] = round(float(words[words.index("live") + 1]) * 1024 * 1024)
        missing = [name for name in ("retyped_functions", "regenerated_functions", "stage_rewrites", "live_bytes")
                   if name not in build]
        if missing and self.reports:
            raise SystemExit(f"perf-guard: the {label} build reported no {', '.join(missing)}; server log: {self.log_path}")
        return build

    def paused_live_bytes(self):
        """The live data once the server found no request for its pause (CompilerServer.PAUSE_SECONDS): it then writes its query
        store and reads its IR bodies from there. The sessions' builds follow each other sooner, so none pauses before."""
        deadline = time.monotonic() + 90
        while time.monotonic() < deadline:
            with open(self.log_path) as source:
                source.seek(self.offset)
                for row in source.read().splitlines():
                    words = row.split()
                    if words[:3] == ["census", "pause-done", "total"] and "live" in words:
                        return round(float(words[words.index("live") + 1]) * 1024 * 1024)
            time.sleep(0.2)
        raise SystemExit(f"perf-guard: the server reported no live data after a pause; server log: {self.log_path}")

    def refused(self, label, code):
        """One build whose sources hold an error: it must fail with the diagnostic `code`."""
        self.settle()
        responses = self.request({"arguments": self.arguments})
        diagnostics = "".join(response["diagnostics"] for response in responses if "diagnostics" in response)
        if [response["status"] for response in responses if "status" in response] != [1] or f"[{code}]" not in diagnostics:
            raise SystemExit(f"perf-guard: the {label} build should fail with {code}: {json.dumps(responses)[-2000:]}; "
                             f"server log: {self.log_path}")

    def stop(self):
        if self.process.poll() is None:
            try:
                self.request({"shutdown": True})
                self.process.wait(timeout=60)
            except (OSError, subprocess.TimeoutExpired):
                self.process.kill()
                self.process.wait()
        self.log.close()


def edit(tree, change, forward=True):
    path, old, new = change
    if not forward:
        old, new = new, old
    with open(os.path.join(tree, path)) as source:
        text = source.read()
    if text.count(old) != 1:
        raise SystemExit(f"perf-guard: {path} no longer holds the incremental edit's anchor {old!r} exactly once; "
                         "choose another in scripts/perf-guard.py and update the incremental baseline")
    with open(os.path.join(tree, path), "w") as target:
        target.write(text.replace(old, new))


@functools.cache
def build_server(hl, compiler, out):
    """The compile server, built with `compiler` from the checkout's sources, once a run."""
    server = os.path.join(MEASURED, "compiler-server.hl")
    build_compiler(hl, compiler, os.path.join(out, "sources.txt"), server, SERVER_ENTRY, os.path.join(out, "server-build.log"))
    return server


def measure_incremental(hl, compiler, out, frozen, aot):
    """Builds the compile server with `compiler` and drives it through the scripted builds; returns their metrics, compared and
    reported. The last session runs haxeon-aot, which `aot` has built meanwhile."""
    server = build_server(hl, compiler, out)
    tree = copy_frozen(frozen, os.path.join(MEASURED, "incremental"))
    open(os.path.join(out, "server-messages.log"), "w").close()
    session = CompileServer([hl, "--gc-full-only", server], tree, frozen_request(tree), os.path.join(out, "server.log"))
    try:
        builds = [session.compile("cold"), session.compile("first no-op"), session.compile("no-op")]
        for index in range(BODY_EDITS):
            edit(tree, BODY_EDIT, forward=index % 2 == 0)
            builds.append(session.compile("body edit" if index == 0 else f"body edit {index + 1}"))
        settled = builds[-1 - GROWTH_BUILDS:]
        edit(tree, SIGNATURE_EDIT)
        builds.append(session.compile("signature edit"))
        for index in range(LATE_BODY_EDITS):
            edit(tree, BODY_EDIT, forward=index % 2 == 0)
            builds.append(session.compile(f"late body edit {index + 1}"))
        idle_live = session.paused_live_bytes()
        # Served once the pause is over, the mapped files' pages given back.
        session.settle()
        idle_resident, _ = resident_memory(session.process.pid)
    finally:
        session.stop()
    for build in builds:
        print(f"perf-guard: {build['label']:16} wall {build['wall']:6.2f} s (not compared), allocated {build['allocated_bytes']:>11}, "
              f"retyped {build['retyped_functions']:>5}, regenerated {build['regenerated_functions']:>5}, "
              f"stage rewrites {build['stage_rewrites']:>6}, "
              f"live {build['live_bytes'] / 1048576.0:7.1f} MB, reused: {build['reuse']}")
    named = {build["label"]: build for build in builds}
    metrics = {"cold_allocated_bytes": named["cold"]["allocated_bytes"]}
    for label, prefix in (("first no-op", "first_noop"), ("no-op", "noop"), ("body edit", "body_edit"),
                          ("signature edit", "signature_edit"), (f"late body edit {LATE_BODY_EDITS}", "late_body_edit")):
        for name in ("allocated_bytes", "retyped_functions", "invalidated_artifacts", "regenerated_functions",
                     "stage_rewrites"):
            metrics[f"{prefix}_{name}"] = named[label][name]
    metrics["server_live_bytes"] = settled[-1]["live_bytes"]
    metrics["server_live_growth_bytes"] = settled[-1]["live_bytes"] - settled[0]["live_bytes"]
    metrics["late_server_live_bytes"] = builds[-1]["live_bytes"]
    metrics["idle_server_live_bytes"] = idle_live
    metrics["idle_server_rss_bytes"] = idle_resident
    metrics.update(measure_edit_cost(hl, server, frozen, out))
    metrics.update(measure_edit_scaling(hl, server, out))
    aot.ready()
    reported = measure_edit_wall(os.path.join(os.path.dirname(hl), "haxeon-aot"), frozen, out)
    return metrics, reported


def copy_frozen(frozen, tree):
    """A fresh copy of the frozen input at `tree`, for a compile server to edit."""
    shutil.rmtree(tree, ignore_errors=True)
    os.makedirs(tree)
    for directory in PROGRAM_DIRECTORIES:
        if os.path.isdir(os.path.join(frozen, directory)):
            shutil.copytree(os.path.join(frozen, directory), os.path.join(tree, directory))
    return tree


class ThreadCounter:
    """perf stat --per-thread attached to a running process, counting only while enabled over its control fifos.

    A thread the process starts while counted (the server's compile thread, the threads it starts in turn) inherits its
    creator's counters, so the main thread's row holds the work of every thread it started."""

    def __init__(self, pid, prefix, directory):
        self.pid = pid
        self.events = {prefix + "instructions/u": "instructions", prefix + "cycles/u": "cycles"}
        self.control, self.ack = os.path.join(directory, "perf-control.fifo"), os.path.join(directory, "perf-ack.fifo")
        for path in (self.control, self.ack):
            if os.path.exists(path):
                os.remove(path)
            os.mkfifo(path)
        self.process = subprocess.Popen(["perf", "stat", "--per-thread", "-x,", "-e", ",".join(self.events), "-p", str(pid),
                                         "--delay=-1", f"--control=fifo:{self.control},{self.ack}"],
                                        stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        # Opened for reading and writing, as perf opens them, so neither side waits for the other to open.
        self.control_fd, self.ack_fd = os.open(self.control, os.O_RDWR), os.open(self.ack, os.O_RDWR)

    def command(self, word):
        os.write(self.control_fd, (word + "\n").encode())
        if not select.select([self.ack_fd], [], [], 60)[0] or not os.read(self.ack_fd, 64).startswith(b"ack"):
            self.process.kill()
            raise SystemExit(f"perf-guard: perf did not acknowledge {word!r}: " + self.process.communicate()[1][:200])

    def counts(self):
        """Stops counting; returns the main thread's counts by event name."""
        self.command("disable")
        self.process.send_signal(signal.SIGINT)
        _, errors = self.process.communicate()
        os.close(self.control_fd)
        os.close(self.ack_fd)
        rows = [row.split(",") for row in errors.splitlines()]
        counts = {}
        for event, name in self.events.items():
            found = [int(row[1]) for row in rows
                     if len(row) > 3 and row[0].endswith(f"-{self.pid}") and row[1].isdigit() and row[3] == event]
            if found:
                counts[name] = sum(found)
        if "instructions" not in counts:
            raise SystemExit("perf-guard: perf counted nothing: " + errors.strip().replace("\n", " ")[:200])
        return counts


# The edit-cost session measures the no-op and each body edit this many times (the body edit made and taken back) and keeps
# the median, or the mean for the collector's work.
LATENCY_REPEATS = 3


def report_build(build):
    """The build's line of the edit-cost and edit-wall sessions."""
    print(f"perf-guard: {build['label']:24} wall {build['wall']:6.2f} s, "
          + (f"cycles {build['cycles'] / 1e9:6.2f}G, " if "cycles" in build else "")
          + f"peak {build['peak_rss_bytes'] / 1048576.0:6.0f} MB (not compared), allocated {build['allocated_bytes']:>11}, "
          + f"collections {build['collections']} ({build['collection_ms']:7.1f} ms)"
          + (f", instructions {build['instructions'] / 1e9:6.2f}G" if "instructions" in build else ""))


def median(values):
    return sorted(values)[len(values) // 2]


def counted_build(session, label, prefix, out):
    """One build of `session` with its main-thread counts (ThreadCounter), from a server settled first, so that what it does
    after the last request is not counted, and stopped once the answer has ended, before the collection the server makes after
    the build: that collection is off the edit's path, and the server starts it only once the connection is closed."""
    session.settle()
    counter = ThreadCounter(session.process.pid, prefix, out)
    counter.command("enable")
    counts = {}
    build = session.compile(label, settle=False, before_close=lambda: counts.update(counter.counts()))
    build.update(counts)
    return build


def measure_edit_cost(hl, server, frozen, out, signature_edit=True):
    """What an edit costs as a user's edit pays it, in a session of its own, without the incremental part's census and
    invalidation reports, whose work would count: main-thread instructions of a no-op rebuild (the floor every build pays), of a
    body edit and, with `signature_edit`, of a comment line added in a method, of the signature edit and of a new method, where
    perf is available; and the collections in a body edit and their milliseconds."""
    tree = copy_frozen(frozen, os.path.join(MEASURED, "edit-cost"))
    skip = perf_unavailable()
    pin, prefix = performance_cores() if skip is None else ([], "")
    session = CompileServer(pin + [hl, "--gc-full-only", server], tree, frozen_request(tree), os.path.join(out, "edit-cost-server.log"),
                            reports=False)

    def counted(label):
        return session.compile(label) if skip is not None else counted_build(session, label, prefix, out)

    try:
        session.compile("edit cost cold")
        session.compile("edit cost first no-op")
        noop = [counted(f"edit cost no-op {index + 1}") for index in range(LATENCY_REPEATS)]

        def repeated(change, name, last=False):
            # The edit made and taken back in turn, and the sources as they were after, but for the last edit of a session.
            builds = []
            for index in range(LATENCY_REPEATS):
                edit(tree, change, forward=index % 2 == 0)
                builds.append(counted(f"edit cost {name} {index + 1}"))
            if LATENCY_REPEATS % 2 and not last:
                edit(tree, change, forward=False)
                session.compile(f"edit cost {name} undone")
            return builds

        body = repeated(BODY_EDIT, "body edit", last=not signature_edit)
        line, call, signature, method = [], [], [], []
        if signature_edit:
            line = repeated(LINE_EDIT, "line edit")
            call = repeated(CALL_EDIT, "call edit")
            edit(tree, SIGNATURE_EDIT)
            signature.append(counted("edit cost signature edit"))
            edit(tree, METHOD_EDIT)
            method.append(counted("edit cost method edit"))
    finally:
        session.stop()
    for build in noop + body + line + call + signature + method:
        report_build(build)
    metrics = {"body_edit_collections": round(sum(build["collections"] for build in body) / len(body), 2),
               "body_edit_collection_ms": round(sum(build["collection_ms"] for build in body) / len(body), 1)}
    if skip is not None:
        print(f"perf-guard: edit instructions skipped: {skip}")
        return metrics
    metrics.update(noop_instructions=median([build["instructions"] for build in noop]),
                   body_edit_instructions=median([build["instructions"] for build in body]))
    if signature:
        metrics["line_edit_instructions"] = median([build["instructions"] for build in line])
        metrics["call_edit_instructions"] = median([build["instructions"] for build in call])
        metrics["signature_edit_instructions"] = signature[0]["instructions"]
        metrics["method_edit_instructions"] = method[0]["instructions"]
    return metrics


# The edit-scaling session's program: the compile-speed benchmark's generator (benchmarks/compile-speed/gen.py, the checkout's: it
# is deterministic, so a checkout measures what its generator writes), at two sizes in units, and its body edit, which changes one
# function's body in the middle unit.
GENERATOR = os.path.join(ROOT, "benchmarks", "compile-speed", "gen.py")
SCALING_UNITS = (300, 1200)


def generated_request(tree, stdlib, verbosity):
    """The request for the generated program at `tree`, from the manifest gen.py writes there, in development mode, the mode
    `haxeon build` asks for."""
    with open(os.path.join(tree, "haxeon.toml"), "rb") as source:
        manifest = tomllib.load(source)
    return cli_request(tree, manifest["package"]["name"], manifest["entry"],
                       [os.path.join(tree, root) for root in manifest["sourceRoots"]], stdlib, "development",
                       [os.path.join(tree, path) for path in manifest["sources"]], verbosity)


def generated_program(units, tree, edit=None):
    """The generated program of `units` units, or its form after `edit` (gen.py's `--edit`), written afresh at `tree`."""
    shutil.rmtree(tree, ignore_errors=True)
    subprocess.run([sys.executable, GENERATOR, "--units", str(units), "--out", tree, "--langs", "haxe"]
                   + (["--edit", edit] if edit else []), check=True, stdout=subprocess.DEVNULL)
    return os.path.join(tree, "haxe")


def edit_changes(tree, edited):
    """The files of the generated program at `tree` that its form at `edited` changes, as (path, before, after)."""
    changed = []
    for directory, _, names in os.walk(os.path.join(tree, "src")):
        for name in names:
            path = os.path.relpath(os.path.join(directory, name), tree)
            with open(os.path.join(tree, path)) as left, open(os.path.join(edited, path)) as right:
                before, after = left.read(), right.read()
            if before != after:
                changed.append((path, before, after))
    return changed


def measure_edit_scaling(hl, server, out):
    """How a body edit's cost grows with the program, which the frozen input, one size, cannot show: main-thread instructions of
    a body edit (the median of LATENCY_REPEATS, made and taken back) in a development-mode session, the mode `haxeon build` asks
    for, on the generated program at each of SCALING_UNITS, and what each unit more adds (the slope between the two). An edit
    retypes and regenerates the same few functions at every size, so the slope is the per-build work over the whole program.

    At the larger size it also takes the bytes the cold build allocates and those of the generator's signature edit, a field
    added to the declaration every unit uses. That edit builds every unit again with no collection on the way, so what it
    allocates is what the server grows by while it answers: the memory the compile-speed benchmark reports for an edit."""
    skip = perf_unavailable()
    if skip is not None:
        print(f"perf-guard: edit scaling skipped: {skip}")
        return {}
    pin, prefix = performance_cores()
    metrics = {}
    for units in SCALING_UNITS:
        tree = generated_program(units, os.path.join(MEASURED, f"scaling-{units}"))
        changed = edit_changes(tree, generated_program(units, os.path.join(MEASURED, f"scaling-{units}-edited"), "body:1"))
        largest = units == SCALING_UNITS[-1]
        declaration = edit_changes(tree, generated_program(
            units, os.path.join(MEASURED, f"scaling-{units}-signature"), "signature:1")) if largest else []
        session = CompileServer(pin + [hl, "--gc-full-only", server], tree, generated_request(tree, measured_stdlib(), REPORTS),
                                os.path.join(out, f"scaling-{units}-server.log"), reports=False)
        body, signature = [], None
        try:
            cold = session.compile(f"scaling {units} cold")
            session.compile(f"scaling {units} first no-op")
            for index in range(LATENCY_REPEATS):
                for path, original, after in changed:
                    with open(os.path.join(tree, path), "w") as target:
                        target.write(after if index % 2 == 0 else original)
                body.append(counted_build(session, f"scaling {units} body edit {index + 1}", prefix, out))
            if largest:
                # The body edit is taken back in the same build, so that the tree is the generator's signature edit.
                for path, original, after in [(path, original, original) for path, original, _ in changed] + declaration:
                    with open(os.path.join(tree, path), "w") as target:
                        target.write(after)
                signature = session.compile(f"scaling {units} signature edit")
        finally:
            session.stop()
        for build in body:
            report_build(build)
        metrics[f"generated_{units}_body_edit_instructions"] = median([build["instructions"] for build in body])
        if signature is not None:
            report_build(signature)
            metrics[f"generated_{units}_cold_allocated_bytes"] = cold["allocated_bytes"]
            metrics[f"generated_{units}_signature_edit_allocated_bytes"] = signature["allocated_bytes"]
    small, large = SCALING_UNITS
    metrics["generated_body_edit_per_unit_instructions"] = round(
        (metrics[f"generated_{large}_body_edit_instructions"] - metrics[f"generated_{small}_body_edit_instructions"])
        / (large - small))
    return metrics


def measure_edit_wall(executable, frozen, out):
    """Wall of a no-op rebuild, a body edit (each the median of LATENCY_REPEATS) and the signature edit on the compile server
    built ahead of time (`executable`, haxeon-aot's `serve`), the server a user's edits run on, with the collector marking as a
    user's does. Reported, never compared: wall varies with the machine's load."""
    tree = copy_frozen(frozen, os.path.join(MEASURED, "edit-wall"))
    session = CompileServer([executable, "serve"], tree, frozen_request(tree), os.path.join(out, "edit-wall-server.log"),
                            reports=False, serial_mark=False)
    try:
        session.compile("aot cold")
        session.compile("aot first no-op")
        noop = [session.compile(f"aot no-op {index + 1}") for index in range(LATENCY_REPEATS)]
        body = []
        for index in range(LATENCY_REPEATS):
            edit(tree, BODY_EDIT, forward=index % 2 == 0)
            body.append(session.compile(f"aot body edit {index + 1}"))
        if LATENCY_REPEATS % 2:
            edit(tree, BODY_EDIT, forward=False)
            session.compile("aot body edit undone")
        edit(tree, SIGNATURE_EDIT)
        signature = session.compile("aot signature edit")
    finally:
        session.stop()
    for build in noop + body + [signature]:
        report_build(build)
    return {"aot_noop_wall_seconds": median([build["wall"] for build in noop]),
            "aot_body_edit_wall_seconds": median([build["wall"] for build in body]),
            "aot_signature_edit_wall_seconds": signature["wall"]}


# The incremental-scenarios part's programs, in units of the compile-speed benchmark's generator. The restart runs the larger one,
# whose mapped store is a fifth of the server's resident set, so that a pause that no longer evicts it shows.
SCENARIO_UNITS = 300
RESTART_UNITS = 1200
# Times are the least of this many edits (and of restarts), which the machine's other work moves less than it moves a median.
SCENARIO_TIMED_EDITS = 5
RESTARTS = 3
# The heap census reads what is kept of deleted modules over MODULE_CYCLES cycles, after MODULE_WARM_CYCLES. The session's live bytes
# rise and fall with a period of six cycles, so the two ends are at the same point of it.
MODULE_WARM_CYCLES = 2
MODULE_CYCLES = 6
# How long the server may take to pause: its ten idle seconds (CompilerServer.PAUSE_SECONDS) and the work it does then.
PAUSE_TIMEOUT_SECONDS = 90


def phase_count(build, name):
    """The count `name` of the build's `compiler phases` report."""
    found = re.search(rf", {re.escape(name)}: (\d+)", build["phases"])
    if found is None:
        raise SystemExit(f"perf-guard: the {build['label']} build reported no {name}")
    return int(found.group(1))


def unit_file(tree, unit):
    """The source of the generated program's unit `unit` (gen.py's packages of 50)."""
    return os.path.join(tree, "src", f"g{unit // 50}", f"U{unit}.hx")


def edit_unit(tree, unit, declaration):
    """Puts `declaration` in place of the `var k = ...;` in the unit's `run`: a body edit of that one file."""
    with open(unit_file(tree, unit)) as source:
        text = source.read()
    edited, found = re.subn(r"\bvar k\b[^;\n]*;", lambda _: declaration, text)
    if found != 1:
        raise SystemExit(f"perf-guard: {unit_file(tree, unit)} no longer declares `k` once (benchmarks/compile-speed/gen.py)")
    with open(unit_file(tree, unit), "w") as target:
        target.write(edited)


def body_literal(unit, edit):
    """The declaration gen.py's `body:EDIT` gives the middle unit."""
    return f"var k = {unit % 97 + edit};"


def scenario_request(tree, target="hl"):
    """The request for the generated program at `tree`, for the compiler's `target`."""
    return [f"--target={target}" if argument == "--target=hl" else argument
            for argument in generated_request(tree, measured_stdlib(), REPORTS)]


def report_scenario(build):
    print(f"perf-guard: {build['label']:32} wall {build['wall'] * 1000:6.0f} ms (not compared), "
          f"allocated {build['worker_allocated_bytes']:>11}, retyped {phase_count(build, 'retyped functions'):>5}, "
          f"stage rewrites {phase_count(build, 'stage rewrites'):>6}")
    return build


def resident_memory(pid):
    """The process's resident set and the part of it backed by files, in bytes."""
    with open(f"/proc/{pid}/status") as status:
        rows = dict(row.split(":", 1) for row in status if ":" in row)
    return int(rows["VmRSS"].split()[0]) * 1024, int(rows["RssFile"].split()[0]) * 1024


def idle_memory(session):
    """The server's resident memory (resident_memory) once it has paused: written its query store, compacted its heap and evicted
    the store's mapped segments (CompilerServer). Any request, a ping too, would put the pause off, so the wait reads the server's
    log, where HAXEON_PEAK_MARKS marks the compaction (`pause-done`); the ping after it is served once the eviction is done."""
    deadline = time.monotonic() + PAUSE_TIMEOUT_SECONDS
    while True:
        with open(session.log_path) as source:
            if "mark pause-done " in source.read():
                break
        if session.process.poll() is not None or time.monotonic() > deadline:
            raise SystemExit(f"perf-guard: the restarted server did not pause; server log: {session.log_path}")
        time.sleep(0.1)
    session.settle()
    return resident_memory(session.process.pid)


def measure_restart(hl, server, logs, times):
    """A compile server restarted from the query store the one before it wrote: its no-op, a body edit and its idle memory; with
    `times`, further restarts for the edit's wall."""
    unit = RESTART_UNITS // 2
    tree = generated_program(RESTART_UNITS, os.path.join(MEASURED, "scenario-restart"))
    request = scenario_request(tree) + ["--build-cache=" + os.path.join(tree, "build", ".haxeon", "queries")]

    def start(index):
        return CompileServer([hl, "--gc-full-only", server], tree, request, os.path.join(logs, f"restart-{index}.log"), reports=False,
                             environment={"HAXEON_PEAK_MARKS": "1"})

    session = start(0)
    try:
        report_scenario(session.compile("restart cold"))
    finally:
        session.stop()
    metrics, walls = {}, []
    for index in range(1, 1 + (RESTARTS if times else 1)):
        session = start(index)
        try:
            noop = report_scenario(session.compile(f"restarted no-op {index}"))
            restored = re.search(r"stored modules restored: (\d+) of (\d+)", noop["phases"])
            if restored is None or restored.group(1) != restored.group(2):
                raise SystemExit("perf-guard: the restarted server did not restore every module from its query store: "
                                 f"{noop['phases'][:400]}; server log: {session.log_path}")
            edit_unit(tree, unit, body_literal(unit, index))
            body = report_scenario(session.compile(f"restarted body edit {index}"))
            walls.append(body["wall"])
            if index == 1:
                before, _ = resident_memory(session.process.pid)
                resident, files = idle_memory(session)
                print(f"perf-guard: restarted server resident {before / 1048576:.0f} MB after the edit, {resident / 1048576:.0f} MB "
                      f"after its idle pause, {files / 1048576:.0f} MB of it files")
                metrics.update(restarted_noop_allocated_bytes=noop["worker_allocated_bytes"],
                               restarted_noop_retyped_functions=phase_count(noop, "retyped functions"),
                               restarted_body_edit_allocated_bytes=body["worker_allocated_bytes"],
                               restarted_body_edit_retyped_functions=phase_count(body, "retyped functions"),
                               restarted_idle_rss_bytes=resident, restarted_idle_file_rss_bytes=files)
        finally:
            session.stop()
    if times:
        metrics["restarted_body_edit_ms"] = round(min(walls) * 1000)
    return metrics


def c_files(directory):
    """The digest of each C source and header in `directory`, by name."""
    digests = {}
    for name in os.listdir(directory):
        if name.endswith((".c", ".h")):
            with open(os.path.join(directory, name), "rb") as source:
                digests[name] = hashlib.sha256(source.read()).hexdigest()
    return digests


def expected_checksum(units, edit):
    """What the generated program prints after its body edit `edit` (gen.py's `expected`)."""
    script = "import runpy, sys; print(runpy.run_path(sys.argv[1])['expected'](int(sys.argv[2]), ('body', int(sys.argv[3]))))"
    return run([sys.executable, "-c", script, GENERATOR, str(units), str(edit)]).strip()


def measure_hlc_edit(hl, server, logs, times):
    """Body edits of the program compiled to C: the C files the settled edit changes, added and removed ones too, and, with
    `times`, the wall from the edit to the linked executable, whose output shows that the edit is in it."""
    unit = SCENARIO_UNITS // 2
    tree = generated_program(SCENARIO_UNITS, os.path.join(MEASURED, "scenario-hlc"))
    sources, binary = os.path.join(tree, "build", "host", "main.hl.c"), os.path.join(tree, "native")
    program = os.path.join(tree, "program")
    environment = dict(os.environ, CCACHE_DISABLE="1")

    def cmake(arguments):
        log_path = os.path.join(logs, "hlc-native.log")
        with open(log_path, "a") as log:
            if subprocess.run(["cmake"] + arguments, cwd=ROOT, env=environment, stdout=log,
                              stderr=subprocess.STDOUT).returncode != 0:
                raise SystemExit(f"perf-guard: building the C of the hlc scenario failed; log: {log_path}")

    session = CompileServer([hl, "--gc-full-only", server], tree, scenario_request(tree, "hlc"), os.path.join(logs, "hlc.log"), reports=False)
    walls = []
    try:
        report_scenario(session.compile("hlc cold"))
        if times:
            pinned = os.path.join(ROOT, ".tools", "ninja", "ninja")
            cmake(["-S", os.path.join(ROOT, "cmake", "aot"), "-B", binary, "-G", "Ninja",
                   f"-DHaxeon_DIR={os.path.join(ROOT, 'out', 'sdk', 'cmake')}", f"-DC_SOURCES={sources}", f"-DOUTPUT={program}",
                   "-DDEVELOPMENT=ON"] + ([f"-DCMAKE_MAKE_PROGRAM={pinned}"] if os.path.exists(pinned) else []))
            cmake(["--build", binary])
        # The first edit also makes what the session has not made yet; the second is a user's next one, and is measured.
        for edit_number in range(1, 1 + (SCENARIO_TIMED_EDITS if times else 2)):
            before = c_files(sources)
            session.settle()
            started = time.monotonic()
            edit_unit(tree, unit, body_literal(unit, edit_number))
            build = session.compile(f"hlc body edit {edit_number}", settle=False)
            if times:
                cmake(["--build", binary])
                walls.append(time.monotonic() - started)
                printed, expected = run([program]).strip(), expected_checksum(SCENARIO_UNITS, edit_number)
                if printed != expected:
                    raise SystemExit(f"perf-guard: the program built after hlc body edit {edit_number} printed {printed!r}, "
                                     f"not {expected}")
            report_scenario(build)
            if edit_number == 2:
                after = c_files(sources)
                changed = sorted(name for name in before.keys() | after.keys() if before.get(name) != after.get(name))
                body = build
    finally:
        session.stop()
    print(f"perf-guard: hlc body edit changed {len(changed)} of {len(after)} C files: {', '.join(changed[:20])}")
    metrics = {"hlc_body_edit_changed_c_files": len(changed), "hlc_body_edit_allocated_bytes": body["worker_allocated_bytes"]}
    if times:
        metrics["hlc_body_edit_compile_ms"] = round(min(walls) * 1000)
    return metrics


def measure_wasm_gc_edit(hl, server, logs, times):
    """Body edits of the program compiled to a Wasm-GC module."""
    unit = SCENARIO_UNITS // 2
    tree = generated_program(SCENARIO_UNITS, os.path.join(MEASURED, "scenario-wasm-gc"))
    session = CompileServer([hl, "--gc-full-only", server], tree, scenario_request(tree, "wasm-gc"), os.path.join(logs, "wasm-gc.log"),
                            reports=False)
    try:
        report_scenario(session.compile("wasm-gc cold"))
        builds = []
        for edit_number in range(1, 1 + (SCENARIO_TIMED_EDITS if times else 2)):
            edit_unit(tree, unit, body_literal(unit, edit_number))
            builds.append(report_scenario(session.compile(f"wasm-gc body edit {edit_number}")))
    finally:
        session.stop()
    metrics = {"wasm_gc_body_edit_retyped_functions": phase_count(builds[1], "retyped functions"),
               "wasm_gc_body_edit_allocated_bytes": builds[1]["worker_allocated_bytes"]}
    if times:
        metrics["wasm_gc_body_edit_ms"] = round(min(build["wall"] for build in builds) * 1000)
    return metrics


class ExtraModule:
    """A module `g0.Extra<n>` the program gains and loses: unit 1 under other names, called by the last unit, a leaf."""

    def __init__(self, tree):
        self.tree, self.caller = tree, unit_file(tree, SCENARIO_UNITS - 1)
        with open(unit_file(tree, 1)) as source:
            self.unit = source.read()
        with open(self.caller) as source:
            self.original = source.read()
        if self.original.count("return acc;") != 1:
            raise SystemExit(f"perf-guard: {self.caller} no longer returns `acc` once (benchmarks/compile-speed/gen.py)")

    def path(self, index):
        return os.path.join(self.tree, "src", "g0", f"Extra{index}.hx")

    def add(self, index):
        text = re.sub(r"\bU1\b", f"Extra{index}", self.unit)
        text = re.sub(r"\b(Shape|Rect|Circle|Expr|Lit|Add|Mul|Neg)1\b", rf"\g<1>Extra{index}", text)
        with open(self.path(index), "w") as target:
            target.write(text)
        with open(self.caller, "w") as target:
            target.write(self.original.replace("return acc;", f"return g0.Extra{index}.run(acc);"))

    def delete(self, index):
        os.remove(self.path(index))
        with open(self.caller, "w") as target:
            target.write(self.original)


def measure_recovery(hl, server, logs):
    """The build after a failed one, for a syntax error and for a type error in a leaf unit, each fixed with a small body change;
    then a module added with a call of it and deleted again."""
    unit = SCENARIO_UNITS - 1
    tree = generated_program(SCENARIO_UNITS, os.path.join(MEASURED, "scenario-recovery"))
    session = CompileServer([hl, "--gc-full-only", server], tree, scenario_request(tree), os.path.join(logs, "recovery.log"), reports=False)
    metrics = {}
    try:
        report_scenario(session.compile("recovery cold"))
        edit_unit(tree, unit, "var k = 1000;")
        report_scenario(session.compile("recovery body edit"))
        for index, (prefix, code, broken) in enumerate((("syntax_error_recovery", "E0002", "var k = ;"),
                                                        ("error_recovery", "E1002", 'var k:Int = "text";'))):
            edit_unit(tree, unit, broken)
            session.refused(prefix, code)
            edit_unit(tree, unit, f"var k = {1001 + index};")
            build = report_scenario(session.compile(prefix.replace("_", " ")))
            metrics[f"{prefix}_retyped_functions"] = phase_count(build, "retyped functions")
            metrics[f"{prefix}_allocated_bytes"] = build["worker_allocated_bytes"]
        extra = ExtraModule(tree)
        extra.add(0)
        added = report_scenario(session.compile("module added"))
        extra.delete(0)
        deleted = report_scenario(session.compile("module deleted"))
    finally:
        session.stop()
    for name, value in (("retyped_functions", lambda build: phase_count(build, "retyped functions")),
                        ("allocated_bytes", lambda build: build["worker_allocated_bytes"])):
        metrics[f"module_add_delete_{name}"] = value(added) + value(deleted)
    return metrics


def measure_module_retention(hl, server, logs):
    """What a session keeps of modules that are gone: the growth of its live data over MODULE_CYCLES cycles that each add a module of
    a new name and delete it, from a heap census once each build's request is done (`request-done`)."""
    tree = generated_program(SCENARIO_UNITS, os.path.join(MEASURED, "scenario-modules"))
    log_path = os.path.join(logs, "modules.log")
    session = CompileServer([hl, "--gc-full-only", server], tree, scenario_request(tree), log_path, reports=False,
                            environment={"HAXEON_PEAK_CENSUS": "request-done", "HL_GC_CENSUS_PAGES_ONLY": "1"})
    kept = []
    try:
        session.compile("modules cold")
        extra = ExtraModule(tree)
        for index in range(MODULE_WARM_CYCLES + MODULE_CYCLES):
            extra.add(index)
            session.compile(f"modules added {index}")
            extra.delete(index)
            session.compile(f"modules deleted {index}")
            session.settle()
            with open(log_path) as source:
                census = re.findall(r"^census request-done total .* live ([\d.]+) MB .* live blocks (\d+)$", source.read(),
                                    re.MULTILINE)
            # One for the cold build and two a cycle.
            if len(census) != 3 + 2 * index:
                raise SystemExit(f"perf-guard: {len(census)} censuses after module cycle {index + 1}; server log: {log_path}")
            kept.append((round(float(census[-1][0]) * 1048576), int(census[-1][1])))
    finally:
        session.stop()
    print("perf-guard: live after each module added and deleted: "
          + ", ".join(f"{size / 1048576:.1f} MB/{blocks}" for size, blocks in kept))
    first, last = kept[MODULE_WARM_CYCLES - 1], kept[-1]
    return {"module_add_delete_live_growth_bytes": last[0] - first[0],
            "module_add_delete_live_growth_blocks": last[1] - first[1]}


def measure_scenarios(hl, compiler, out, times):
    """The incremental-scenarios part; without `times` its times are not measured, nor what only they need."""
    server = build_server(hl, compiler, out)
    logs = os.path.join(out, "incremental-scenarios")
    shutil.rmtree(logs, ignore_errors=True)
    os.makedirs(logs)
    metrics = measure_restart(hl, server, logs, times)
    metrics.update(measure_hlc_edit(hl, server, logs, times))
    metrics.update(measure_wasm_gc_edit(hl, server, logs, times))
    metrics.update(measure_recovery(hl, server, logs))
    metrics.update(measure_module_retention(hl, server, logs))
    return metrics


# The small project's builds run the CLI as a user does, with the compile servers it starts kept in a session directory of the
# guard's. The command runs in a shell that waits for the server to leave after the build (HAXEON_COMPILER_IDLE_SECONDS) so that
# perf, counting the shell and everything it starts, counts the server's work too, and that records the CLI's own wall time and
# which program served the compile. perf puts its own directory on PATH, which the CLI's choice of server program depends on, so
# the shell puts the user's back.
SMALL_PROJECT_SHELL = """export PATH="$PERF_GUARD_PATH"
started=$(date +%s%N)
"$@" > "$PERF_GUARD_LOG" 2>&1
status=$?
echo $(( $(date +%s%N) - started )) > "$PERF_GUARD_WALL"
for state in "$HAXEON_COMPILER_SESSION_DIR"/*.json; do
    pid=$(sed -n 's/.*"pid":\\([0-9]*\\).*/\\1/p' "$state" 2>/dev/null)
    if [ -n "$pid" ]; then
        readlink "/proc/$pid/exe" > "$PERF_GUARD_SERVER"
        tail --pid="$pid" -s 0.05 -f /dev/null
    fi
done
exit $status
"""


def stop_workers(session):
    """Shuts down the compile servers the CLI started with `session` as its session directory, and waits for them to leave."""
    for name in sorted(os.listdir(session)):
        path = os.path.join(session, name)
        if not name.endswith(".json"):
            continue
        try:
            with open(path) as source:
                state = json.load(source)
            server_request(state, {"shutdown": True})
        except (OSError, ValueError, KeyError):
            continue
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            try:
                os.kill(state["pid"], 0)
            except ProcessLookupError:
                break
            time.sleep(0.05)
        else:
            os.kill(state["pid"], signal.SIGKILL)
        if os.path.exists(path):
            os.remove(path)


# Where haxeon-aot waits while the vm mode runs; a guard stopped mid-run leaves it there, and the next run puts it back.
AOT_ASIDE_SUFFIX = ".perf-guard-aside"


def aot_current():
    """Whether the checkout's haxeon-aot is current, as `haxeon doctor` reports it."""
    report = subprocess.run([os.path.join(ROOT, "scripts", "haxeon"), "doctor"], cwd=ROOT, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, text=True).stdout
    return any(line.startswith("ok: CLI and compiler built ahead of time") for line in report.splitlines())


class AotBuild:
    """Builds haxeon-aot when it is not current, beside the parts that measure on the VM (`start`), for those that run it
    (`ready`). Its build is a C compile on every core, which moves no compared metric of the VM's: they count instructions of
    the measured threads, and allocations. `built` says whether it was built here, so that it is removed at the end."""

    def __init__(self, hl, out):
        self.hl, self.out = hl, out
        self.process = self.log = None
        self.started = 0.0
        self.built = False

    def start(self):
        executable = os.path.join(os.path.dirname(self.hl), "haxeon-aot")
        if os.path.exists(executable + AOT_ASIDE_SUFFIX) and not os.path.exists(executable):
            os.rename(executable + AOT_ASIDE_SUFFIX, executable)
        if self.process is not None or self.built or aot_current():
            return
        print("perf-guard: building haxeon-aot (haxeon dev aot) beside the VM's parts, which is not current; removed again at the end")
        self.started = time.monotonic()
        self.log = open(os.path.join(self.out, "aot-build.log"), "w")
        self.process = subprocess.Popen([os.path.join(ROOT, "scripts", "haxeon"), "dev", "aot"], cwd=ROOT, stdout=self.log,
                                        stderr=subprocess.STDOUT)
        self.built = True

    def ready(self):
        """Waits for the build `start` began, if any."""
        self.start()
        process = self.process
        if process is None:
            return
        waited = time.monotonic()
        status = process.wait()
        self.process = None
        self.log.close()
        if status != 0 or not aot_current():
            remove_aot(self.hl)
            raise SystemExit(f"perf-guard: haxeon dev aot failed (exit {status}); log: {self.log.name}")
        print(f"perf-guard: built haxeon-aot in {time.monotonic() - self.started:.0f} s, "
              f"{time.monotonic() - waited:.0f} s of it waited for")

    def stop(self):
        """Ends a build still running and removes what was built here."""
        if self.process is not None:
            self.process.terminate()
            self.process.wait()
            self.log.close()
        if self.built:
            remove_aot(self.hl)


def remove_aot(hl):
    """Removes haxeon-aot and its stamp (build.AotCompiler), leaving the checkout without one."""
    executable = os.path.join(os.path.dirname(hl), "haxeon-aot")
    for path in (executable + ".sources", executable):
        remove_file(path)


def measure_small_project(hl, out):
    """Both modes of the small-project part (the docstring at the top), with haxeon-aot current."""
    executable = os.path.join(os.path.dirname(hl), "haxeon-aot")
    metrics = {}
    aside = os.path.exists(executable)
    if aside:
        os.rename(executable, executable + AOT_ASIDE_SUFFIX)
    try:
        metrics.update(measure_small_project_mode(out, "vm", "hl"))
    finally:
        if aside:
            os.rename(executable + AOT_ASIDE_SUFFIX, executable)
    # A build or the rename above leaves the executable's timestamps recent; the digest store keeps no hash of a file younger
    # than its racy margin (ContentDigestCache.racyMarginSeconds), so the warm-up would not store it and the measured build
    # would hash the whole executable again.
    settle(executable, 3.0)
    metrics.update(measure_small_project_mode(out, "aot", "haxeon-aot"))
    return metrics


def settle(path, margin):
    """Waits until `path`'s modification and change times are more than `margin` seconds old."""
    info = os.stat(path)
    wait = max(info.st_mtime, info.st_ctime) + margin + 0.1 - time.time()
    if wait > 0:
        time.sleep(wait)


def remove_file(path):
    if os.path.exists(path):
        os.remove(path)


def fresh_project(project):
    """A new copy of the small project at `project`: its files are new to the CLI, as a project just made is."""
    shutil.rmtree(project, ignore_errors=True)
    shutil.copytree(SMALL_PROJECT, project)


def measure_small_project_mode(out, mode, expected_server):
    """A cold `haxeon build` and `haxeon check` of tests/perf/small-project, as a user starts one: the CLI, which starts the
    project's compile server, and the compile; returns their metrics, named after `mode`. The server must be `expected_server`:
    the mode measures that program or nothing."""
    work = os.path.join(MEASURED, "small-project", mode)
    # Kept between runs, as a user's is: it holds the server program the CLI builds once for the checkout's compiler.
    session = os.path.join(work, "session")
    project = os.path.join(work, "project")
    # The mode's own digest store, empty until the warm-up fills it.
    store = os.path.join(work, "content-digests")
    os.makedirs(session, exist_ok=True)
    remove_file(store)
    fresh_project(project)
    haxeon = os.path.join(ROOT, "scripts", "haxeon")
    env = dict(os.environ, HAXEON_COMPILER_SESSION_DIR=session, HAXEON_DIGEST_STORE=store, HL_GC_MARK_SERIAL="1",
               HAXEON_IR_THREADS=os.environ.get("HAXEON_IR_THREADS", "4"),
               HAXEON_SECTION_THREADS=os.environ.get("HAXEON_SECTION_THREADS", "4"),
               HAXEON_COMPILER_IDLE_SECONDS="1",
               # In the project, so that `fresh_project` empties them: the store names a build by its project's path, which is the
               # same for every command, and one in the user's cache would answer each from the one before.
               HAXEON_BUILD_CACHE=os.path.join(project, ".haxeon", "queries"),
               HAXEON_UNIT_CACHE=os.path.join(project, ".haxeon", "unit-cache"),
               **({"HAXEON_CLI_AOT": "0"} if mode == "vm" else {}),
               PERF_GUARD_LOG=os.path.join(work, "command.log"), PERF_GUARD_WALL=os.path.join(work, "wall"),
               PERF_GUARD_SERVER=os.path.join(work, "server"), PERF_GUARD_PATH=os.environ.get("PATH", ""))
    stop_workers(session)
    # Unmeasured: builds the server program when the session has none for this compiler yet, warms the file cache and fills the
    # digest store.
    with open(os.path.join(work, "warm-up.log"), "w") as log:
        status = subprocess.run([haxeon, "build", "--project", "haxeon.toml"], cwd=project, env=env, stdout=log,
                                stderr=subprocess.STDOUT).returncode
    stop_workers(session)
    if status != 0:
        raise SystemExit(f"perf-guard: the small project's warm-up build failed (exit {status}); log: {log.name}")
    # The CLI is current now; the measured commands skip bringing it up to date.
    env["HAXEON_NATIVE_READY"] = "1"
    skip = perf_unavailable()
    pin, prefix = performance_cores() if skip is None else ([], "")
    events = {prefix + "instructions/u": "instructions", prefix + "cycles/u": "cycles"}
    metrics = {}
    for command, empty_store in (("build", False), ("check", False), ("build", True)):
        fresh_project(project)
        if empty_store:
            remove_file(store)
        shell = pin + ["sh", "-c", SMALL_PROJECT_SHELL, "sh", haxeon, command, "--project", "haxeon.toml", "-v", "detailed"]
        if skip is None:
            shell = ["perf", "stat", "-x,", "-e", ",".join(events), "--"] + shell
        process = subprocess.run(shell, cwd=project, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        stop_workers(session)
        with open(env["PERF_GUARD_LOG"]) as source:
            log = source.read()
        if process.returncode != 0:
            sys.stderr.write(log[-4000:] + process.stderr[-2000:])
            raise SystemExit(f"perf-guard: the small project's {command} failed (exit {process.returncode}); "
                             f"log: {env['PERF_GUARD_LOG']}")
        # `worker allocations: bytes=B count=C heap=H`, what the server allocated for the request, on the VM and built ahead of
        # time alike.
        line = next((line for line in log.splitlines() if line.startswith("worker allocations: ")), None)
        if line is None:
            raise SystemExit(f"perf-guard: the small project's {mode} {command} reported no worker allocations; "
                             f"log: {env['PERF_GUARD_LOG']}")
        fields = dict(field.split("=", 1) for field in line.split(":", 1)[1].split())
        name = f"{mode}_{command}" + ("_empty_store" if empty_store else "")
        if not empty_store:
            metrics[f"{name}_allocated_bytes"] = int(fields["bytes"])
        counts = {}
        for row in (row.split(",") for row in process.stderr.splitlines()):
            if len(row) > 2 and row[0].isdigit() and row[2] in events:
                counts[events[row[2]]] = int(row[0])
        if "instructions" in counts:
            metrics[f"{name}_instructions"] = counts["instructions"]
        with open(env["PERF_GUARD_WALL"]) as source:
            wall = int(source.read()) / 1e9
        with open(env["PERF_GUARD_SERVER"]) as source:
            server = os.path.basename(source.read().strip())
        if server != expected_server:
            raise SystemExit(f"perf-guard: the small project's {mode} {command} was served by {server or 'nothing'}, "
                             f"not {expected_server}")
        print(f"perf-guard: small project {mode:3} cold {command:5}" + (" (empty digest store)" if empty_store else "")
              + f" wall {wall:5.2f} s"
              + (f", cycles {counts['cycles'] / 1e9:.2f}G" if "cycles" in counts else "") + " (not compared), "
              + (f"instructions {counts['instructions'] / 1e9:.2f}G, " if "instructions" in counts else "")
              + f"served by {server}")
    if skip:
        print(f"perf-guard: small project instructions skipped: {skip}")
    return metrics


# The live part (tests/perf/live-baseline.json): `haxeon run --watch` as a user runs it, on two apps that it patches, timed from the save
# of each edit to the running app's patch-applied event, from the watch-events file (cli.live.WatchEvents) and the reports the build
# prints at the detailed verbosity. Each app takes LIVE_WARM_EDITS unmeasured body edits (the first edits of a session pay for
# what it has not compiled yet), then LIVE_BODY_EDITS body edits, whose median is kept, and one signature edit, which recompiles
# the changed function's callers and patches an adapter in, made LIVE_SIGNATURE_EDITS times (taken back unmeasured in between),
# whose median is kept too. Edits are LIVE_EDIT_GAP_SECONDS apart, as a user's are, so the server's work between requests is over
# before the next one. Its stages, from the save:
#   watch       the watcher noticing the save and waiting for it to settle (rebuild-started)
#   client      the CLI's build up to the compile request, and the server taking it up: the request's first message,
#               `loading N sources` (a server still busy with the last request's work holds it here)
#   compile     the server's compile up to the published patch (`driver phases` stamp=), with the compiler phases in it
#   pickup      from the published stamp to the live host reading the patch (the host's tick)
#   apply       the runtime staging, compiling and committing the patch, and the app's liveRebuild (patch timing apply=)
# and, off the patch's path, `rest`: what the request and the CLI do after the patch is applied, up to build-ok. Every wall time
# varies with the machine's load, so the walls are compared with a wide tolerance, to catch a wait added on the path, and the
# functions each patch carries are compared exactly. A second session per app follows the server's live data
# (measure_live_growth). The CLI and the server are what a user's edits run on: haxeon-aot, which main builds when it is not
# current; the metrics that depend on it are named after it (`aot_`).
#   small   tests/perf/live-project: a host program of three files
#   ui      the app template, as `haxeon create` makes it, a window on haxeon-ui: one file of its own over about 500 of the
#           package's, the size of program a UI edit recompiles. Made and built from the template and packages at the baseline's
#           `ui_input_revision` (frozen_ui_input), so a change to the UI library does not move its metrics. Runs under
#           xvfb-run; skipped, passing, without it.
LIVE_BASELINE = os.path.join(ROOT, "tests", "perf", "live-baseline.json")
LIVE_PROJECT = os.path.join(ROOT, "tests", "perf", "live-project")
LIVE_WARM_EDITS = 2
LIVE_BODY_EDITS = 5
LIVE_SIGNATURE_EDITS = 3
LIVE_EDIT_GAP_SECONDS = 2.0
LIVE_GROWTH_EDITS = 10
LIVE_GROWTH_WARM_EDITS = 4
LIVE_OWNERS = 20
LIVE_STAGES = ("watch", "client", "compile", "pickup", "apply")


class LiveApp:
    """One app of the live part: where its project comes from, the file its edits change, the text its body edits write (`text`:
    the n-th text, the 0th the project's own), its signature edit (an (old, new) pair of text), what runs the watch, and a body
    edit of a package's file (a (path, old, new) triple, the path from the project), which the session makes and takes back
    after the signature edit: timed and printed, not compared, as package code keeps less than the app's own
    (docs/design/SERVER_MEMORY.md, step 4)."""

    def __init__(self, name, prepare, path, text, signature, prefix=(), package=None):
        self.name, self.prepare, self.path, self.text, self.signature, self.prefix = name, prepare, path, text, signature, prefix
        self.package = package

    def body(self, index, start=0):
        """The index-th body edit of a session, as an (old, new) pair of text, whose first one writes the text after `start`."""
        return (self.text(0 if index == 0 else start + index), self.text(start + index + 1))


def live_apps(work):
    def small(project):
        shutil.rmtree(project, ignore_errors=True)
        shutil.copytree(LIVE_PROJECT, project)

    def ui(project):
        prepare_ui_project(project, frozen)

    apps = [LiveApp("small", small, os.path.join("src", "model", "Counter.hx"),
                    lambda index: f"return {index + 1};",
                    (os.path.join("src", "model", "Report.hx"), "static function label(value:Int):String",
                     "static function label(value:Int, ?suffix:String):String"))]
    if shutil.which("xvfb-run"):
        frozen = frozen_ui_input(work)
        theme_rel = os.path.join("..", os.path.basename(frozen), "packages", "ui", "src", "theme", "Theme.hx")
        if not os.path.exists(os.path.join(frozen, "packages", "ui", "src", "theme", "Theme.hx")):
            theme_rel = os.path.join("..", os.path.basename(frozen), "packages", "ui", "src", "haxeon", "ui", "theme",
                                     "Theme.hx")
        apps.append(LiveApp("ui", ui, os.path.join("src", "Main.hx"),
                            lambda index: "times')" if index == 0 else f"times ({index})')",
                            (os.path.join("src", "Main.hx"), "static function options():UiHostOptions",
                             "static function options(?width:Int):UiHostOptions"), ("xvfb-run", "-a"),
                            (theme_rel, "accent = light ? rgba(0.11,",
                             "accent = light ? rgba(0.12,")))
    else:
        print("perf-guard: live ui: skipped (no xvfb-run)")
    return apps


# What the SDK's packages share (`[defaults]`), closureParameters among it: without it their sources do not type-check.
UI_WORKSPACE = "packages/haxeon.workspace.toml"


def ui_input_packages(revision):
    """haxeon-ui and every package it depends on by path at `revision`, as read from their manifests there: the packages the
    ui app compiles, NativeKit's bindings among them, and the workspace file whose defaults those manifests inherit, where the
    revision has one."""
    fetch_revision(ROOT, revision)
    packages, pending = [], ["ui"]
    while pending:
        name = pending.pop()
        if name in packages:
            continue
        packages.append(name)
        toml_check = subprocess.run(["git", "cat-file", "-e", f"{revision}:packages/{name}/haxeon.toml"],
                                    cwd=ROOT, stderr=subprocess.DEVNULL)
        if toml_check.returncode == 0:
            manifest = tomllib.loads(run(["git", "show", f"{revision}:packages/{name}/haxeon.toml"]))
        else:
            manifest = json.loads(run(["git", "show", f"{revision}:packages/{name}/haxeon.json"]))
        pending += [os.path.basename(os.path.normpath(dependency["path"]))
                    for dependency in manifest.get("dependencies", {}).values() if "path" in dependency]
    shared = [UI_WORKSPACE] if subprocess.run(["git", "cat-file", "-e", f"{revision}:{UI_WORKSPACE}"], cwd=ROOT,
                                              stderr=subprocess.DEVNULL).returncode == 0 else []
    return [os.path.join("packages", name) for name in sorted(packages)] + shared


def ui_input_roots(revision):
    """What the ui app is made and built from at `revision`: the app template, its packages (ui_input_packages) and NativeKit,
    with every submodule in them, whose native libraries the app builds. The standard library is the checkout's: the compiler
    is built with it."""
    return [os.path.join("templates", "app")] + ui_input_packages(revision) + [os.path.join("vendor", "nativekit")]


# Bump whenever `ui_input_roots` or `name_as_registry` changes how a frozen UI tree is materialized, so existing
# checkouts re-extract instead of reusing a stale `.complete` directory (e.g. pre-63f5c35bc trees lacking rewritten
# `[package].friends` entries).
UI_INPUT_FORMAT = "3"


def frozen_ui_input(work):
    """The tree of ui_input_roots at the live baseline's `ui_input_revision`, made once per revision, the layout of a checkout's,
    so the packages' paths to each other and to NativeKit hold."""
    with open(LIVE_BASELINE) as source:
        revision = json.load(source)["ui_input_revision"]
    tree = os.path.join(work, "ui-input-" + revision[:12])
    complete = os.path.join(tree, ".complete")
    current_format = open(complete).read().strip() if os.path.exists(complete) else ""
    if current_format != UI_INPUT_FORMAT:
        for name in os.listdir(work):
            if name.startswith("ui-input-"):
                shutil.rmtree(os.path.join(work, name))
        os.makedirs(tree)
        roots = ui_input_roots(revision)
        extract(ROOT, revision, roots, tree)
        extract_submodules(ROOT, "", revision, roots, tree, os.path.join(work, "ui-clones"))
        name_as_registry(tree)
        with open(complete, "w") as stamp:
            stamp.write(UI_INPUT_FORMAT + "\n")
    return tree


def name_as_registry(tree):
    """Names each package of the frozen input, its dependencies, its friends and the packages whose native features it names as
    the checkout's haxeon registry does (its directory's name, project.sources.RegistryPublisher.publishedManifest), so the
    app's [patch.haxeon] can point `ui` at it. The dependencies between them stay paths, within the frozen input."""
    packages = os.path.join(tree, "packages")
    names = sorted(name for name in os.listdir(packages) if os.path.isdir(os.path.join(packages, name)))
    renamed = {}
    for name in names:
        toml_path = os.path.join(packages, name, "haxeon.toml")
        if os.path.exists(toml_path):
            with open(toml_path, "rb") as source:
                manifest = tomllib.load(source)
            # A top-level `name` is short for `[package]` with a name alone.
            pkg_name = manifest.get("package", {}).get("name") or manifest.get("name")
            if pkg_name:
                renamed[pkg_name] = name
            continue
        json_path = os.path.join(packages, name, "haxeon.json")
        if os.path.exists(json_path):
            with open(json_path) as source:
                pkg_name = json.load(source).get("package", {}).get("name")
            if pkg_name:
                renamed[pkg_name] = name
    for name in names:
        toml_path = os.path.join(packages, name, "haxeon.toml")
        if os.path.exists(toml_path):
            with open(toml_path, "rb") as source:
                manifest = tomllib.load(source)
            with open(toml_path) as source:
                lines = source.readlines()
            section = ""
            in_friends = False
            out = []
            for line in lines:
                stripped = line.strip()
                if in_friends:
                    if "]" in stripped:
                        in_friends = False
                    continue
                if stripped.startswith("[") and stripped.endswith("]"):
                    section = stripped[1:-1].strip()
                elif section in ("", "package") and re.match(r'^name\s*=', stripped):
                    line = f'name = "{name}"\n'
                elif section == "package" and re.match(r'^friends\s*=', stripped):
                    if "]" not in stripped:
                        in_friends = True
                    friends = manifest.get("package", {}).get("friends", [])
                    mapped = [renamed.get(friend, friend) for friend in friends]
                    line = "friends = [" + ", ".join(json.dumps(friend) for friend in mapped) + "]\n"
                elif section == "dependencies":
                    match = re.match(r'^(\s*)([A-Za-z0-9_-]+)(\s*=\s*\{[^}]*path\s*=\s*"([^"]+)"[^}]*\}.*\n?)$', line)
                    if match:
                        dep_name = os.path.basename(os.path.normpath(match.group(4)))
                        line = f"{match.group(1)}{dep_name}{match.group(3)}"
                elif section in ("nativeFeatures", "nativeVariants"):
                    match = re.match(r'^(\s*)([A-Za-z0-9_-]+)(\s*=.*\n?)$', line)
                    if match:
                        line = f"{match.group(1)}{renamed.get(match.group(2), match.group(2))}{match.group(3)}"
                out.append(line)
            with open(toml_path, "w") as target:
                target.writelines(out)
            continue
        path = os.path.join(packages, name, "haxeon.json")
        with open(path) as source:
            manifest = json.load(source)
        manifest["package"]["name"] = name
        if "friends" in manifest["package"]:
            manifest["package"]["friends"] = [renamed.get(friend, friend) for friend in manifest["package"]["friends"]]
        manifest["dependencies"] = {os.path.basename(os.path.normpath(value["path"])) if "path" in value else key: value
                                    for key, value in manifest.get("dependencies", {}).items()}
        with open(path, "w") as target:
            json.dump(manifest, target, indent="\t")


def extract_submodules(repository, relative, revision, paths, tree, clones):
    """Writes into `tree` the submodules in `paths` of `repository` (at `relative` in the tree) at `revision`, at the commits it
    pins, and theirs in turn. Each comes from the checkout's clone of it, or where the checkout has none there, as after the
    submodule moved, from one made in `clones` from the address `revision` gives it."""
    listing = subprocess.run(["git", "ls-tree", "-r", "-z", revision, "--"] + paths, cwd=repository, check=True,
                             stdout=subprocess.PIPE, text=True).stdout
    for entry in listing.split("\0"):
        if not entry.startswith("160000 "):
            continue
        commit, path = entry.split(" ", 2)[2].split("\t", 1)
        submodule = os.path.join(relative, path)
        clone = os.path.join(ROOT, submodule)
        if not is_repository(clone):
            clone = os.path.join(clones, submodule)
            if not is_repository(clone):
                subprocess.run(["git", "init", "--quiet", clone], check=True)
                subprocess.run(["git", "remote", "add", "origin", submodule_address(repository, revision, path)], cwd=clone,
                               check=True)
        os.makedirs(os.path.join(tree, submodule), exist_ok=True)
        extract(clone, commit, [], os.path.join(tree, submodule))
        extract_submodules(clone, submodule, commit, [], tree, clones)


def is_repository(path):
    """Whether `path` is the top of a repository: a submodule not checked out is an empty directory within its parent's."""
    top = subprocess.run(["git", "rev-parse", "--show-toplevel"], cwd=path, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                         text=True).stdout.strip() if os.path.isdir(path) else ""
    return top != "" and os.path.realpath(top) == os.path.realpath(path)


def submodule_address(repository, revision, path):
    """The address .gitmodules gives the submodule at `path` of `repository` at `revision`."""
    def modules(*arguments):
        return subprocess.run(["git", "config", "--blob", revision + ":.gitmodules"] + list(arguments), cwd=repository,
                              check=True, stdout=subprocess.PIPE, text=True).stdout
    for line in modules("--get-regexp", r"^submodule\..*\.path$").splitlines():
        key, _, value = line.partition(" ")
        if value == path:
            return modules("--get", key[:-len(".path")] + ".url").strip()
    raise SystemExit(f"perf-guard: {revision} pins the submodule {path} and gives it no address")


def prepare_ui_project(project, frozen):
    """The ui app's project, the template of the frozen input as `haxeon create` makes it, with haxeon-ui patched to the frozen
    input's copy ([patch.haxeon]). Its native build takes minutes: it is kept between runs on one revision, and dropped when the
    revision moves. Each run writes the template's files afresh, leaving the unchanged ones untouched for that build."""
    stamp = project + ".input"
    if not os.path.exists(stamp) or open(stamp).read() != frozen:
        shutil.rmtree(project, ignore_errors=True)
    os.makedirs(project, exist_ok=True)
    with open(stamp, "w") as target:
        target.write(frozen)
    lock = os.path.join(project, "haxeon.lock")
    if os.path.exists(lock):
        os.remove(lock)
    template = os.path.join(frozen, "templates", "app")
    # `haxeon create`'s placeholders (cli.ProjectCreator), for the package the project's directory names, every platform the
    # template has a runner for, and the CLI's version and that of the runner it places beside the project.
    package = os.path.basename(project)
    version = re.match(r"haxeon (\d+\.\d+)\.", run([os.path.join(ROOT, "scripts", "haxeon"), "--version"])).group(1)
    platforms = sorted(name for name in os.listdir(template) if name in APP_PLATFORMS)
    values = {"package": package, "name": " ".join(word[:1].upper() + word[1:] for word in re.split(r"[-_]+", package) if word),
              "id": "com.example." + package.replace("-", "_").lower(), "haxeon_version": version,
              "platforms": "[" + ", ".join(f'"{name}"' for name in platforms) + "]"}
    with open(os.path.join(ROOT, "src", "cli", "AppRunner.hx")) as runner:
        values["runner_version"] = re.search(r"\bRUNNER_VERSION = (\d+);", runner.read()).group(1)
    for directory, _, names in os.walk(template):
        for name in names:
            source = os.path.join(directory, name)
            relative = os.path.relpath(source, template)
            if relative.endswith(".template"):
                relative = relative[:-len(".template")]
            with open(source, "rb") as content:
                data = content.read()
            if not name.endswith(".jar"):
                data = fill_template(data.decode(), values, relative).encode()
            if relative == "haxeon.toml":
                data += ("\n[patch.haxeon]\nui = { path = \"" + os.path.relpath(os.path.join(frozen, "packages", "ui"), project)
                         + "\" }\n").encode()
            write_changed(os.path.join(project, relative), data, os.stat(source).st_mode)


# The platforms an app's runner can be for (project.PackageManifest.AppManifest.PLATFORMS).
APP_PLATFORMS = ("linux", "windows", "macos", "android", "web", "ios")


def fill_template(text, values, path):
    def value(match):
        if match.group(1) not in values:
            raise SystemExit(f"perf-guard: the ui app template's {path} has a placeholder {{{{{match.group(1)}}}}} the guard does "
                             "not fill; add it to prepare_ui_project as cli.ProjectCreator fills it")
        return values[match.group(1)]

    return re.sub(r"\{\{(.*?)\}\}", value, text)


def write_changed(path, data, mode):
    """Writes `data` to `path` unless it holds it already, so a build that is kept sees no change there."""
    if os.path.exists(path):
        with open(path, "rb") as current:
            if current.read() == data:
                return
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as target:
        target.write(data)
    os.chmod(path, mode & 0o777)


def live_project(work, app):
    """Where `app`'s project is built. The directory names the app's package, so it is not a dependency's name."""
    return os.path.join(work, app.name + "-app")


def replace_once(path, old, new):
    with open(path) as source:
        text = source.read()
    if text.count(old) != 1:
        raise SystemExit(f"perf-guard: {path} no longer holds the live edit's anchor {old!r} exactly once; "
                         "choose another in scripts/perf-guard.py and update the live baseline")
    with open(path, "w") as target:
        target.write(text.replace(old, new))


class LiveWatch:
    """`haxeon run --watch` on a project it patches, read through its watch-events file and the live host's log. `prefix` is
    what the watch runs under (xvfb-run, a systemd scope); its own output goes to `<name>-watch.log` in `work`."""

    def __init__(self, name, project, work, env, prefix=()):
        self.project, self.env = project, env
        self.events = os.path.join(project, "build", "host", "main.hl.watch-events.jsonl")
        self.host_log = os.path.join(project, "build", "host", "main.hl.watch.log")
        self.log = open(os.path.join(work, f"{name}-watch.log"), "w")
        self.process = subprocess.Popen(list(prefix) + [os.path.join(ROOT, "scripts", "haxeon"), "run", "--watch", "-v",
                                                        "detailed"],
                                        cwd=project, env=env, stdin=subprocess.DEVNULL, stdout=self.log,
                                        stderr=subprocess.STDOUT, start_new_session=True)
        self.read = 0
        self.seen = []
        self.timings = []

    def poll(self):
        """The events appended since the last call, with the host's `patch timing` lines in order."""
        if self.process.poll() is not None:
            raise SystemExit(f"perf-guard: the live watch exited ({self.process.returncode}); log: {self.log.name}")
        if os.path.exists(self.events):
            with open(self.events) as source:
                # A line still being appended is read once it is whole.
                lines = source.read().split("\n")[:-1]
            # The watch empties the file when it starts.
            if len(lines) < self.read:
                self.read = 0
            for line in lines[self.read:]:
                self.seen.append(json.loads(line))
            self.read = len(lines)
        if os.path.exists(self.host_log):
            with open(self.host_log) as source:
                self.timings = [dict(field.split("=") for field in line.split("ms: ", 1)[1].split())
                                for line in source.read().splitlines() if line.startswith("haxeon: patch timing ms: ")]

    def running(self):
        """Whether the watch has launched the app, after its first build."""
        with open(self.log.name) as source:
            return "haxeon: running " in source.read()

    def wait(self, condition, timeout, what):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self.poll()
            found = condition()
            if found:
                return found
            time.sleep(0.01)
        raise SystemExit(f"perf-guard: the live watch did not {what} within {timeout} s; log: {self.log.name}")

    def edit(self, path, old, new):
        """Saves one edit and waits for the running app to apply its patch; returns the edit's stages."""
        return self.save(lambda: replace_once(os.path.join(self.project, path), old, new), path)

    def save(self, write, path):
        """Saves an edit with `write` (the files it writes, `path` naming them in messages) and waits for the running app to
        apply its patch; returns the edit's stages."""
        start = len(self.seen)
        patched = len(self.timings)
        saved = time.time() * 1000.0
        write()

        def finished():
            events = self.seen[start:]
            ok = next((event for event in events if event["kind"] in ("build-ok", "build-failed")), None)
            if ok is not None and ok["kind"] == "build-failed":
                raise SystemExit(f"perf-guard: a live edit of {path} failed to build; log: {self.log.name}")
            outcome = next((event for event in events if event["kind"] in ("patch-applied", "patch-rejected", "reload")
                            and event["revision"] is not None), None)
            if outcome is not None and outcome["kind"] != "patch-applied":
                raise SystemExit(f"perf-guard: a live edit of {path} did not patch ({outcome['kind']}: {outcome['message']}); "
                                 f"log: {self.log.name}")
            return events if ok is not None and outcome is not None and len(self.timings) > patched else None

        events = self.wait(finished, 120, f"patch the edit of {path}")
        started = next(event for event in events if event["kind"] == "rebuild-started")
        lines = [event for event in events if event["kind"] == "output-line"]
        requested = next(event for event in lines if event["line"].startswith("loading "))
        applied = next(event for event in events if event["kind"] == "patch-applied")
        ok = next(event for event in events if event["kind"] == "build-ok")
        driver = live_report(lines, "driver phases (ms): ")
        phases = live_report(lines, "compiler phases ")
        host = {name: float(value) for name, value in self.timings[patched].items()}
        with open(os.path.join(self.project, "build", "host", "main.hl.live.patch.json")) as source:
            summary = json.load(source)
        if summary["revision"] != applied["revision"]:
            raise SystemExit(f"perf-guard: the live summary is of revision {summary['revision']}, the app applied "
                             f"{applied['revision']}; log: {self.log.name}")
        # The host's tick reads the stamp, then the summary, then the patch, and applies it.
        picked = applied["time"] - host["apply"] - host["read"] - host["description"]
        stage = {"watch": started["time"] - saved, "client": requested["time"] - started["time"],
                 "compile": float(driver["stamp"]), "apply": host["apply"] + host["read"] + host["description"]}
        stage["pickup"] = picked - requested["time"] - stage["compile"]
        stage["total"] = applied["time"] - saved
        stage["rest"] = ok["time"] - applied["time"]
        stage["functions"] = len(summary["changedFunctions"])
        worker = live_report(lines, "worker allocations: ") if any(event["line"].startswith("worker allocations: ")
                                                                   for event in lines) else {}
        stage["heap"] = int(worker.get("heap", "0").replace(",", ""))
        stage["phases"] = {name: float(phases[name]) for name in ("frontend", "typing/lowering", "ir-assembly",
                                                                  "incremental-backend", "patch") if name in phases}
        return stage

    def stop(self):
        try:
            os.killpg(self.process.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            self.process.wait(timeout=30)
        except subprocess.TimeoutExpired:
            os.killpg(self.process.pid, signal.SIGKILL)
            self.process.wait()
        self.log.close()


def live_report(lines, prefix):
    """The `name=value` fields of the build's report line that starts with `prefix`, nested groups flattened."""
    line = next((event["line"] for event in lines if event["line"].startswith(prefix)), None)
    if line is None:
        raise SystemExit(f"perf-guard: the live build printed no {prefix.strip()!r} report")
    fields = {}
    for word in line.replace("(", " ").replace(")", " ").split():
        if "=" in word:
            name, value = word.split("=", 1)
            fields.setdefault(name, value)
    return fields


def measure_live_app(app, work, env, mode, owners=False):
    """The timed session of one app, then the session that follows the server's live data; returns their metrics, named after
    the app and `mode` (the server program)."""
    project = live_project(work, app)
    app.prepare(project)
    # The ui app's build is kept between runs, and with it the live history the last run's server recorded. A session that
    # resumed it would patch on top of that run's edits (its moved signatures among them), so the timed session starts a new
    # module, as a first run does; the growth session after it resumes this run's history.
    history = os.path.join(project, "build", "host", "main.hl.live.state")
    if os.path.exists(history):
        os.remove(history)
    watch = LiveWatch(app.name, project, work, env, app.prefix)
    try:
        # The first build, the native build of the app's packages and the app's start.
        watch.wait(watch.running, 1800, "start the app")
        time.sleep(LIVE_EDIT_GAP_SECONDS)
        edits = []
        for index in range(LIVE_WARM_EDITS + LIVE_BODY_EDITS):
            old, new = app.body(index)
            edits.append(watch.edit(app.path, old, new))
            time.sleep(LIVE_EDIT_GAP_SECONDS)
        body = edits[LIVE_WARM_EDITS:]
        path, old, new = app.signature
        signatures = [watch.edit(path, old, new)]
        for _ in range(LIVE_SIGNATURE_EDITS - 1):
            time.sleep(LIVE_EDIT_GAP_SECONDS)
            watch.edit(path, new, old)
            time.sleep(LIVE_EDIT_GAP_SECONDS)
            signatures.append(watch.edit(path, old, new))
        package = []
        if app.package is not None:
            path, old, new = app.package
            try:
                time.sleep(LIVE_EDIT_GAP_SECONDS)
                package.append(watch.edit(path, old, new))
                time.sleep(LIVE_EDIT_GAP_SECONDS)
                package.append(watch.edit(path, new, old))
            finally:
                # The package is the frozen input's, which later sessions and runs build from.
                with open(os.path.join(project, path)) as source:
                    text = source.read()
                if text.count(new) == 1:
                    replace_once(os.path.join(project, path), new, old)
        server = live_server_memory(os.path.join(work, "session"))
    finally:
        watch.stop()
    for label, stage in [(f"body edit {index + 1}", stage) for index, stage in enumerate(body)] + [
            (f"signature {index + 1}", stage) for index, stage in enumerate(signatures)] + [
            (label, stage) for label, stage in zip(("package edit", "package edit back"), package)]:
        print(f"perf-guard: live {mode} {app.name:5} {label:14} total {stage['total']:6.0f} ms = "
              + " + ".join(f"{name} {stage[name]:.0f}" for name in LIVE_STAGES)
              + f"; rest {stage['rest']:.0f} ms, {stage['functions']} functions; compile phases "
              + " ".join(f"{name}={value:.0f}" for name, value in stage["phases"].items()) + " (ms)")
    print(f"perf-guard: live {mode} {app.name:5} server {server} (not compared); heap after each edit "
          + " ".join(f"{stage['heap'] / 1048576.0:.0f}" for stage in edits + signatures) + " MB")
    middle = sorted(body, key=lambda stage: stage["total"])[len(body) // 2]
    print(f"perf-guard: live {mode} {app.name:5} median body edit {middle['total']:.0f} ms: "
          + ", ".join(f"{name} {median([stage[name] for stage in body]):.0f}" for name in LIVE_STAGES + ("rest",))
          + " (each stage's own median)")
    name = f"{mode}_{app.name}"
    # One slow save (a busy runner's watcher, the host's tick) is no slower edit: the middle time, as of the body edits. The
    # functions are the first edit's, made on code no signature edit has touched.
    signature = sorted(signatures, key=lambda stage: stage["total"])[len(signatures) // 2]
    metrics = {f"{name}_body_edit_ms": round(middle["total"]), f"{name}_signature_edit_ms": round(signature["total"]),
               f"{app.name}_body_edit_functions": middle["functions"],
               f"{app.name}_signature_edit_functions": signatures[0]["functions"]}
    metrics.update(measure_live_growth(app, work, env, mode, owners))
    return metrics


def measure_live_growth(app, work, env, mode, owners=False):
    """The server's live data over LIVE_GROWTH_EDITS body edits, in a session of its own: every build there is followed by a
    heap census (`request-done`, once the build's result and response are gone, which collects first; pages only unless
    `owners`), which would weigh on the timed session's walls. It counts what the session keeps from one edit to the next, not
    what a build holds while it runs.
    The census counts the live blocks, not the pages they leave mapped, so it does not move with the collector's fragmentation
    or the machine. A live session must keep about what a plain one keeps: the history of a revision it can no longer patch
    from is garbage. The session resumes the history the timed session recorded, so its edits write texts that session did not:
    an edit back to a text the history has adds no string, so it leaves the symbol tables it shares with the publications kept
    to take back unchanged (`HlSymbolTable.fork`), and the copy of them each of those holds would be made only after the warm
    edits, as growth. With `owners`, prints the owners of the last census's live data."""
    # A server of its own, started with the census on, and only its log in the session directory.
    session = os.path.join(work, "session")
    stop_workers(session)
    for name in os.listdir(session):
        if name.endswith(".log"):
            os.remove(os.path.join(session, name))
    project = live_project(work, app)
    app.prepare(project)
    census = dict(env, HAXEON_PEAK_CENSUS="request-done")
    if not owners:
        census["HL_GC_CENSUS_PAGES_ONLY"] = "1"
    watch = LiveWatch(app.name, project, work, census, app.prefix)
    try:
        watch.wait(watch.running, 1800, "start the app")
        for index in range(LIVE_GROWTH_EDITS):
            old, new = app.body(index, LIVE_WARM_EDITS + LIVE_BODY_EDITS)
            watch.edit(app.path, old, new)
    finally:
        watch.stop()
        stop_workers(session)
    # The live host's build has a server of its own, which builds once; the app's server logs a census per build.
    logs = {}
    for name in sorted(os.listdir(session)):
        if name.endswith(".log"):
            with open(os.path.join(session, name)) as source:
                logs[name] = source.read().splitlines()
    builds = 1 + LIVE_GROWTH_EDITS
    found = [lines for lines in logs.values()
             if sum(1 for line in lines if line.startswith("census request-done total ")) == builds]
    if len(found) != 1:
        raise SystemExit(f"perf-guard: no single server of the live {app.name} session logged a census for each of its "
                         f"{builds} builds; logs in {session}")
    live, mapped, store = [], [], []
    for line in found[0]:
        # `census request-done total mapped M MB resident R MB live L MB ...`
        if line.startswith("census request-done total "):
            words = line.split()
            live.append(round(float(words[words.index("live") + 1]) * 1048576))
            mapped.append(float(words[words.index("mapped") + 1]))
        # `store request-done mapped M MB`: query store segments, mapped outside the heap the census counts.
        if line.startswith("store request-done mapped "):
            store.append(float(line.split()[3]))
    # The first build and the edits that fill the session are left out: its caches, and the publications it keeps to take back
    # (CompilerPublication.RETRACTABLE), each with a snapshot of the session.
    settled = live[1 + LIVE_GROWTH_WARM_EDITS:]
    print(f"perf-guard: live {mode} {app.name:5} server live data after each edit "
          + " ".join(f"{value / 1048576.0:.1f}" for value in live[1:]) + " MB; mapped pages "
          + " ".join(f"{value:.0f}" for value in mapped[1:]) + " MB; store segments mapped "
          + " ".join(f"{value:.0f}" for value in store[1:]) + " MB (not compared)")
    if owners:
        # The owner lines that follow the last census's total.
        last = max(index for index, line in enumerate(found[0]) if line.startswith("census request-done total "))
        top = [line.split(None, 3)[3] for line in found[0][last:] if line.startswith("census request-done owner ")][:LIVE_OWNERS]
        print(f"perf-guard: live {mode} {app.name:5} live data by owner after the last edit (MB, blocks, owner):\n  "
              + "\n  ".join(top))
    return {f"{mode}_{app.name}_server_live_bytes": settled[-1],
            f"{mode}_{app.name}_server_live_growth_bytes": settled[-1] - settled[0]}


def live_server_memory(session):
    """The program, peak and current resident set of the compile server that compiles the app, as a line: of the session's
    servers (the live host's build has one too), the largest."""
    found = []
    for name in sorted(os.listdir(session)):
        if not name.endswith(".json"):
            continue
        try:
            with open(os.path.join(session, name)) as source:
                pid = json.load(source)["pid"]
            with open(f"/proc/{pid}/status") as source:
                rows = dict(row.split(":", 1) for row in source.read().splitlines() if ":" in row)
            program = os.path.basename(os.readlink(f"/proc/{pid}/exe"))
        except (OSError, ValueError, KeyError):
            continue
        found.append((int(rows["VmHWM"].split()[0]) // 1024, int(rows["VmRSS"].split()[0]) // 1024, program))
    if not found:
        return "not found"
    peak, resident, program = max(found)
    return f"{program}: peak {peak} MB, resident {resident} MB"


def measure_live_edits(out, owners=False):
    """The live part (the comment above LIVE_BASELINE), with haxeon-aot current; with `owners`, the live data by owner too."""
    work = os.path.join(MEASURED, "live")
    # Kept between runs, as a user's is: it holds the server program the CLI builds once for the checkout's compiler.
    session = os.path.join(work, "session")
    os.makedirs(session, exist_ok=True)
    env = dict(os.environ, HAXEON_COMPILER_SESSION_DIR=session)
    # What a user's edits run on: the CLI and the server built ahead of time (main builds haxeon-aot when it is not current).
    mode = "aot"
    metrics = {}
    logs = os.path.join(out, "live")
    os.makedirs(logs, exist_ok=True)
    try:
        for app in live_apps(work):
            stop_workers(session)
            try:
                metrics.update(measure_live_app(app, work, env, mode, owners))
            finally:
                stop_workers(session)
    finally:
        # Written beside the projects they watch; kept with the run's other logs.
        for log in glob.glob(os.path.join(work, "*.log")):
            shutil.copy(log, logs)
    return metrics


# The LSP part (tests/perf/lsp-baseline.json): `editor.lsp.LspMain` over real stdio JSON-RPC (`--no-server --build-cache=off
# --unit-cache=off`), measuring both `.hx` compiler-backed sessions and zero-compiler `.hxon` sessions (`LspHxon`). Each
# workload runs a timed session (cold open diagnostics, warm repeated `didChange` -> diagnostics + hover + completion +
# definition/formatting, peak/steady RSS) and a heap-census session (`HAXEON_PEAK_CENSUS=lsp-analyze-done` / `lsp-hxon-pull-done`,
# `HL_GC_CENSUS_PAGES_ONLY=1`) so live bytes and per-edit live growth are deterministic and machine-independent.
LSP_WARM_EDITS = 2
LSP_EDIT_REPEATS = 10
LSP_UI_WARM_EDITS = 2
LSP_UI_EDIT_REPEATS = 6


def file_uri(path):
    return "file://" + urllib.parse.quote(os.path.abspath(path))


def process_memory(pid):
    """Current and peak resident set (VmRSS, VmHWM) in bytes for `pid`."""
    with open(f"/proc/{pid}/status") as source:
        rows = dict(line.split(":", 1) for line in source.read().splitlines() if ":" in line)
    return int(rows["VmRSS"].split()[0]) * 1024, int(rows["VmHWM"].split()[0]) * 1024


class LspSession:
    """Drives `editor.lsp.LspMain` over stdio JSON-RPC with Content-Length framing."""

    def __init__(self, command, cwd, env, log_path):
        self.log = open(log_path, "w")
        self.process = subprocess.Popen(command, cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=self.log)
        self.next_id = 1
        self.notifications = []

    def _send(self, payload):
        body = json.dumps(payload).encode("utf-8")
        self.process.stdin.write(f"Content-Length: {len(body)}\r\n\r\n".encode("ascii") + body)
        self.process.stdin.flush()

    def _read_one(self):
        length = None
        while True:
            line = self.process.stdout.readline()
            if not line:
                raise SystemExit(f"perf-guard: LSP server closed stdout unexpectedly; log: {self.log.name}")
            if line in (b"\r\n", b"\n"):
                break
            lower = line.decode("ascii", errors="ignore").lower()
            if lower.startswith("content-length:"):
                length = int(lower.split(":", 1)[1].strip())
        if length is None:
            raise SystemExit(f"perf-guard: LSP server sent frame without Content-Length; log: {self.log.name}")
        body = self.process.stdout.read(length)
        if len(body) != length:
            raise SystemExit(f"perf-guard: truncated LSP frame; log: {self.log.name}")
        return json.loads(body.decode("utf-8"))

    def notify(self, method, params):
        self._send({"jsonrpc": "2.0", "method": method, "params": params})

    def request(self, method, params):
        request_id = self.next_id
        self.next_id += 1
        self._send({"jsonrpc": "2.0", "id": request_id, "method": method, "params": params})
        while True:
            message = self._read_one()
            if "id" in message and message["id"] == request_id and "method" not in message:
                if "error" in message:
                    raise SystemExit(f"perf-guard: LSP {method} failed: {message['error']}; log: {self.log.name}")
                return message.get("result")
            if "id" in message and "method" in message:
                # Server-initiated request (e.g. client/registerCapability).
                self._send({"jsonrpc": "2.0", "id": message["id"], "result": None})
            else:
                self.notifications.append(message)

    def initialize(self, root, name):
        root_uri = file_uri(root)
        result = self.request("initialize", {
            "processId": os.getpid(),
            "rootUri": root_uri,
            "workspaceFolders": [{"uri": root_uri, "name": name}],
            "capabilities": {
                "textDocument": {
                    "hover": {"contentFormat": ["markdown", "plaintext"]},
                    "completion": {"completionItem": {"snippetSupport": False}},
                }
            },
        })
        if not result or "capabilities" not in result:
            raise SystemExit(f"perf-guard: LSP initialize returned no capabilities; log: {self.log.name}")
        self.notify("initialized", {})

    def stop(self):
        try:
            if self.process.poll() is None:
                self.request("shutdown", None)
                self.notify("exit", None)
                self.process.stdin.close()
                self.process.wait(timeout=30)
        except (OSError, subprocess.TimeoutExpired, SystemExit):
            self.process.kill()
            self.process.wait()
        self.log.close()


def prepare_lsp_hx_workspace(directory):
    """Realistic multi-file `.hx` workspace: tests/perf/small-project plus 20 cross-referencing inventory modules."""
    shutil.rmtree(directory, ignore_errors=True)
    shutil.copytree(SMALL_PROJECT, directory)
    inventory = os.path.join(directory, "src", "inventory")
    for index in range(20):
        with open(os.path.join(inventory, f"Catalog{index:02d}.hx"), "w") as target:
            target.write(
                f"package inventory;\n\n"
                f"/** Generated benchmark module {index:02d}. */\n"
                f"class Catalog{index:02d} {{\n"
                f"\tpublic final code:Int = {index};\n\n"
                f"\tpublic function new() {{}}\n\n"
                f"\tpublic function score(item:Item, weight:Float):Float\n"
                f"\t\treturn item.value() * weight + code;\n\n"
                f"\tpublic static function summary(stock:Stock):String\n"
                f"\t\treturn Report.money(stock.total());\n"
                f"}}\n"
            )
    main_path = os.path.join(directory, "src", "Main.hx")
    with open(main_path) as source:
        main_text = source.read()
    lines = main_text.splitlines()
    render_line = next(i for i, line in enumerate(lines) if "Report.render(" in line)
    render_col = lines[render_line].index("Report.render(") + len("Report.")
    return main_path, main_text, render_line, render_col


def prepare_lsp_hxon_workspace(directory):
    """Realistic multi-file `.hxon` workspace: schema, 10 imported catalogs (200 walls), and 5 plans with `#ref`s."""
    shutil.rmtree(directory, ignore_errors=True)
    os.makedirs(os.path.join(directory, "schemas"))
    os.makedirs(os.path.join(directory, "plans", "catalog"))
    schema = (
        'schema "Building" {\n'
        '  block "Building" { labels = 1 children = ["wall", "pipe", "space"] }\n'
        '  block "wall" { labels = 1 field "material" { type = "String" default = "brick" } }\n'
        '  block "pipe" {\n'
        '    labels = 1\n'
        '    field "system" { type = "String" values = ["power", "water", "drainage"] default = "power"'
        ' description = "What it carries." }\n'
        '    field "through" { type = "reference:wall" required = false }\n'
        '    field "hidden" { type = "Bool" required = false }\n'
        '  }\n'
        '  block "space" {\n'
        '    labels = 1\n'
        '    field "height" { type = "quantity:length" default = 2400mm }\n'
        '    field "walls" { type = "List<reference:wall>" required = false }\n'
        '  }\n'
        '}\n'
    )
    with open(os.path.join(directory, "schemas", "building.schema.hxon"), "w") as target:
        target.write(schema)
    imports = []
    for catalog in range(10):
        rel = f"catalog/walls_{catalog}.hxon"
        imports.append(f'import "{rel}"')
        walls = [f'wall "Wall {catalog}-{wall}" #wall-{catalog}-{wall} {{ material = "oak" }}' for wall in range(20)]
        with open(os.path.join(directory, "plans", rel), "w") as target:
            target.write("\n".join(walls) + "\n")
    body = [
        'Building "Tower" {',
        '  defaults space { height = 2600mm }',
        '  pipe "Main" #main { system = "power" through = #wall-0-0 }',
        '  space "Hall" #hall { walls = [#wall-0-0, #wall-1-1, #wall-2-2] }',
    ] + [
        f'  space "Room {room}" #room-{room} {{ height = {2400 + room * 10}mm walls = [#wall-{room % 10}-{room % 20}] }}'
        for room in range(30)
    ] + ['}']
    house_text = "\n".join(imports) + "\n\n" + "\n".join(body) + "\n"
    house_path = os.path.join(directory, "plans", "house.hxon")
    with open(house_path, "w") as target:
        target.write(house_text)
    for plan in range(1, 5):
        with open(os.path.join(directory, "plans", f"other_{plan}.hxon"), "w") as target:
            target.write(house_text.replace('Building "Tower"', f'Building "Tower {plan}"'))
    lines = house_text.splitlines()
    pipe_line = next(i for i, line in enumerate(lines) if 'pipe "Main"' in line)
    ref_col = lines[pipe_line].index("#wall-0-0") + 2
    return house_path, house_text, pipe_line, ref_col


def parse_census_live(log_path, mark):
    """The live bytes (in bytes) from every `census <mark> total ... live L MB` line in `log_path`."""
    prefix = f"census {mark} total "
    values = []
    with open(log_path) as source:
        for line in source:
            if line.startswith(prefix):
                words = line.split()
                values.append(round(float(words[words.index("live") + 1]) * 1048576))
    return values


def measure_lsp_hx(command, workspace, out):
    """Timed + RSS session and heap-census session for a multi-file `.hx` LSP workspace."""
    main_path, orig_text, render_line, render_col = prepare_lsp_hx_workspace(workspace)
    main_uri = file_uri(main_path)
    total_edits = LSP_WARM_EDITS + LSP_EDIT_REPEATS

    def edited_text(index):
        return orig_text.replace('stock.remove("pear", 1);', f'stock.remove("pear", {index + 2});')

    # Session 1: timed latency and RSS without heap census.
    timed_log = os.path.join(out, "lsp-hx-timed.log")
    started = time.monotonic()
    session = LspSession(command, workspace, dict(os.environ), timed_log)
    diag_ms, hover_ms, comp_ms, def_ms, rss_samples = [], [], [], [], []
    try:
        session.initialize(workspace, "lsp-hx")
        session.notify("textDocument/didOpen", {
            "textDocument": {"uri": main_uri, "languageId": "haxeon", "version": 1, "text": orig_text}
        })
        cold_diag = session.request("textDocument/diagnostic", {"textDocument": {"uri": main_uri}})
        cold_open_ms = (time.monotonic() - started) * 1000.0
        if cold_diag.get("items"):
            raise SystemExit(f"perf-guard: lsp .hx cold diagnostic had errors: {cold_diag['items'][:2]}")
        cold_rss, _ = process_memory(session.process.pid)
        for index in range(total_edits):
            text = edited_text(index)
            t0 = time.monotonic()
            session.notify("textDocument/didChange", {
                "textDocument": {"uri": main_uri, "version": index + 2},
                "contentChanges": [{"text": text}],
            })
            diag = session.request("textDocument/diagnostic", {"textDocument": {"uri": main_uri}})
            t_diag = (time.monotonic() - t0) * 1000.0
            if diag.get("items"):
                raise SystemExit(f"perf-guard: lsp .hx edit {index + 1} diagnostic had errors: {diag['items'][:2]}")

            t0 = time.monotonic()
            hover = session.request("textDocument/hover", {
                "textDocument": {"uri": main_uri},
                "position": {"line": render_line, "character": render_col + 2},
            })
            t_hover = (time.monotonic() - t0) * 1000.0
            if not hover or "render" not in json.dumps(hover):
                raise SystemExit(f"perf-guard: lsp .hx hover missed Report.render: {hover}")

            t0 = time.monotonic()
            completion = session.request("textDocument/completion", {
                "textDocument": {"uri": main_uri},
                "position": {"line": render_line, "character": render_col},
            })
            t_comp = (time.monotonic() - t0) * 1000.0
            items = completion.get("items", []) if isinstance(completion, dict) else (completion or [])
            if not any(item.get("label") == "render" for item in items):
                raise SystemExit(f"perf-guard: lsp .hx completion missed 'render' ({len(items)} items)")

            t0 = time.monotonic()
            definition = session.request("textDocument/definition", {
                "textDocument": {"uri": main_uri},
                "position": {"line": render_line, "character": render_col + 2},
            })
            t_def = (time.monotonic() - t0) * 1000.0
            target_uri = definition["uri"] if isinstance(definition, dict) else (definition[0]["uri"] if definition else "")
            if not target_uri.endswith("Report.hx"):
                raise SystemExit(f"perf-guard: lsp .hx definition did not resolve to Report.hx: {definition}")

            rss, _ = process_memory(session.process.pid)
            if index >= LSP_WARM_EDITS:
                diag_ms.append(t_diag)
                hover_ms.append(t_hover)
                comp_ms.append(t_comp)
                def_ms.append(t_def)
                rss_samples.append(rss)
        steady_rss, peak_rss = process_memory(session.process.pid)
    finally:
        session.stop()

    # Session 2: deterministic heap census per analysis (`lsp-analyze-done`).
    census_log = os.path.join(out, "lsp-hx-census.log")
    census_env = dict(os.environ, HAXEON_PEAK_CENSUS="lsp-analyze-done", HL_GC_CENSUS_PAGES_ONLY="1",
                      HL_GC_MARK_SERIAL="1")
    census = LspSession(command, workspace, census_env, census_log)
    try:
        census.initialize(workspace, "lsp-hx")
        census.notify("textDocument/didOpen", {
            "textDocument": {"uri": main_uri, "languageId": "haxeon", "version": 1, "text": orig_text}
        })
        census.request("textDocument/diagnostic", {"textDocument": {"uri": main_uri}})
        for index in range(total_edits):
            census.notify("textDocument/didChange", {
                "textDocument": {"uri": main_uri, "version": index + 2},
                "contentChanges": [{"text": edited_text(index)}],
            })
            census.request("textDocument/diagnostic", {"textDocument": {"uri": main_uri}})
    finally:
        census.stop()

    live = parse_census_live(census_log, "lsp-analyze-done")
    expected_samples = 1 + total_edits
    if len(live) < expected_samples:
        raise SystemExit(f"perf-guard: lsp .hx census recorded {len(live)} analyses, expected at least {expected_samples}; "
                         f"log: {census_log}")
    settled = live[1 + LSP_WARM_EDITS:expected_samples]
    rss_growth = max(0, rss_samples[-1] - rss_samples[0])
    print(f"perf-guard: lsp .hx   cold open {cold_open_ms:5.1f} ms (RSS {cold_rss / 1048576.0:.1f} MB), "
          f"warm median diag {median(diag_ms):.2f} ms, hover {median(hover_ms):.2f} ms, "
          f"completion {median(comp_ms):.2f} ms, definition {median(def_ms):.2f} ms; "
          f"steady RSS {steady_rss / 1048576.0:.1f} MB, peak RSS {peak_rss / 1048576.0:.1f} MB, "
          f"RSS delta {rss_growth / 1048576.0:+.1f} MB, live {settled[-1] / 1048576.0:.1f} MB "
          f"(growth {(settled[-1] - settled[0]) / 1048576.0:+.1f} MB)")
    return {
        "lsp_hx_cold_open_ms": round(cold_open_ms, 1),
        "lsp_hx_edit_diagnostics_ms": round(median(diag_ms), 2),
        "lsp_hx_hover_ms": round(median(hover_ms), 2),
        "lsp_hx_completion_ms": round(median(comp_ms), 2),
        "lsp_hx_definition_ms": round(median(def_ms), 2),
        "lsp_hx_peak_rss_bytes": peak_rss,
        "lsp_hx_steady_rss_bytes": steady_rss,
        "lsp_hx_live_bytes": settled[-1],
        "lsp_hx_live_growth_bytes": settled[-1] - settled[0],
    }


def measure_lsp_hxon(command, workspace, out):
    """Timed + RSS session and heap-census session for a multi-file zero-compiler `.hxon` LSP workspace."""
    house_path, orig_text, pipe_line, ref_col = prepare_lsp_hxon_workspace(workspace)
    house_uri = file_uri(house_path)
    total_edits = LSP_WARM_EDITS + LSP_EDIT_REPEATS

    def edited_text(index):
        return orig_text.replace("height = 2600mm", f"height = {2600 + index + 1}mm")

    # Session 1: timed latency and RSS without heap census.
    timed_log = os.path.join(out, "lsp-hxon-timed.log")
    started = time.monotonic()
    session = LspSession(command, workspace, dict(os.environ), timed_log)
    diag_ms, hover_ms, comp_ms, fmt_ms, rss_samples = [], [], [], [], []
    try:
        session.initialize(workspace, "lsp-hxon")
        session.notify("textDocument/didOpen", {
            "textDocument": {"uri": house_uri, "languageId": "hxon", "version": 1, "text": orig_text}
        })
        cold_diag = session.request("textDocument/diagnostic", {"textDocument": {"uri": house_uri}})
        cold_open_ms = (time.monotonic() - started) * 1000.0
        if cold_diag.get("items"):
            raise SystemExit(f"perf-guard: lsp .hxon cold diagnostic had errors: {cold_diag['items'][:2]}")
        cold_rss, _ = process_memory(session.process.pid)
        for index in range(total_edits):
            text = edited_text(index)
            t0 = time.monotonic()
            session.notify("textDocument/didChange", {
                "textDocument": {"uri": house_uri, "version": index + 2},
                "contentChanges": [{"text": text}],
            })
            diag = session.request("textDocument/diagnostic", {"textDocument": {"uri": house_uri}})
            t_diag = (time.monotonic() - t0) * 1000.0
            if diag.get("items"):
                raise SystemExit(f"perf-guard: lsp .hxon edit {index + 1} diagnostic had errors: {diag['items'][:2]}")

            t0 = time.monotonic()
            hover = session.request("textDocument/hover", {
                "textDocument": {"uri": house_uri},
                "position": {"line": pipe_line, "character": ref_col},
            })
            t_hover = (time.monotonic() - t0) * 1000.0
            if not hover or "#wall-0-0" not in json.dumps(hover):
                raise SystemExit(f"perf-guard: lsp .hxon hover missed #wall-0-0: {hover}")

            t0 = time.monotonic()
            completion = session.request("textDocument/completion", {
                "textDocument": {"uri": house_uri},
                "position": {"line": pipe_line, "character": ref_col},
            })
            t_comp = (time.monotonic() - t0) * 1000.0
            items = completion.get("items", []) if isinstance(completion, dict) else (completion or [])
            if len(items) != 200:
                raise SystemExit(f"perf-guard: lsp .hxon completion returned {len(items)} items, expected 200")

            t0 = time.monotonic()
            formatted = session.request("textDocument/formatting", {
                "textDocument": {"uri": house_uri},
                "options": {"tabSize": 2, "insertSpaces": True},
            })
            t_fmt = (time.monotonic() - t0) * 1000.0
            if not isinstance(formatted, list):
                raise SystemExit(f"perf-guard: lsp .hxon formatting returned unexpected result: {formatted}")

            rss, _ = process_memory(session.process.pid)
            if index >= LSP_WARM_EDITS:
                diag_ms.append(t_diag)
                hover_ms.append(t_hover)
                comp_ms.append(t_comp)
                fmt_ms.append(t_fmt)
                rss_samples.append(rss)
        steady_rss, peak_rss = process_memory(session.process.pid)
    finally:
        session.stop()

    # Session 2: deterministic heap census per pull (`lsp-hxon-pull-done`).
    census_log = os.path.join(out, "lsp-hxon-census.log")
    census_env = dict(os.environ, HAXEON_PEAK_CENSUS="lsp-hxon-pull-done", HL_GC_CENSUS_PAGES_ONLY="1",
                      HL_GC_MARK_SERIAL="1")
    census = LspSession(command, workspace, census_env, census_log)
    try:
        census.initialize(workspace, "lsp-hxon")
        census.notify("textDocument/didOpen", {
            "textDocument": {"uri": house_uri, "languageId": "hxon", "version": 1, "text": orig_text}
        })
        census.request("textDocument/diagnostic", {"textDocument": {"uri": house_uri}})
        for index in range(total_edits):
            census.notify("textDocument/didChange", {
                "textDocument": {"uri": house_uri, "version": index + 2},
                "contentChanges": [{"text": edited_text(index)}],
            })
            census.request("textDocument/diagnostic", {"textDocument": {"uri": house_uri}})
    finally:
        census.stop()

    live = parse_census_live(census_log, "lsp-hxon-pull-done")
    expected_samples = 1 + total_edits
    if len(live) != expected_samples:
        raise SystemExit(f"perf-guard: lsp .hxon census recorded {len(live)} pulls, expected {expected_samples}; "
                         f"log: {census_log}")
    settled = live[1 + LSP_WARM_EDITS:]
    rss_growth = max(0, rss_samples[-1] - rss_samples[0])
    print(f"perf-guard: lsp .hxon cold open {cold_open_ms:5.1f} ms (RSS {cold_rss / 1048576.0:.1f} MB), "
          f"warm median diag {median(diag_ms):.2f} ms, hover {median(hover_ms):.2f} ms, "
          f"completion {median(comp_ms):.2f} ms, formatting {median(fmt_ms):.2f} ms; "
          f"steady RSS {steady_rss / 1048576.0:.1f} MB, peak RSS {peak_rss / 1048576.0:.1f} MB, "
          f"RSS delta {rss_growth / 1048576.0:+.1f} MB, live {settled[-1] / 1048576.0:.1f} MB "
          f"(growth {(settled[-1] - settled[0]) / 1048576.0:+.1f} MB)")
    return {
        "lsp_hxon_cold_open_ms": round(cold_open_ms, 1),
        "lsp_hxon_edit_diagnostics_ms": round(median(diag_ms), 2),
        "lsp_hxon_hover_ms": round(median(hover_ms), 2),
        "lsp_hxon_completion_ms": round(median(comp_ms), 2),
        "lsp_hxon_formatting_ms": round(median(fmt_ms), 2),
        "lsp_hxon_peak_rss_bytes": peak_rss,
        "lsp_hxon_steady_rss_bytes": steady_rss,
        "lsp_hxon_live_bytes": settled[-1],
        "lsp_hxon_live_growth_bytes": settled[-1] - settled[0],
    }


def frozen_ui_check_input(work):
    """The app template and `haxeon-ui` package graph at `ui_input_revision`, without NativeKit's native submodules:
    enough for `haxeon check` and `LspMain` check-session delegation without any CMake or native build."""
    with open(LIVE_BASELINE) as source:
        revision = json.load(source)["ui_input_revision"]
    tree = os.path.join(work, "ui-check-input-" + revision[:12])
    complete = os.path.join(tree, ".complete")
    current_format = open(complete).read().strip() if os.path.exists(complete) else ""
    if current_format != UI_INPUT_FORMAT:
        for name in os.listdir(work):
            if name.startswith("ui-check-input-"):
                shutil.rmtree(os.path.join(work, name))
        os.makedirs(tree)
        roots = [os.path.join("templates", "app")] + ui_input_packages(revision)
        extract(ROOT, revision, roots, tree)
        name_as_registry(tree)
        with open(complete, "w") as stamp:
            stamp.write(UI_INPUT_FORMAT + "\n")
    return tree


def measure_lsp_ui_check_session(hl, lsp_command, work, out):
    """Simultaneous `LspMain` + `haxeon check` check-session delegation on the frozen `app` + `haxeon-ui` workspace.

    Runs an isolated `CompilerServer` (in a dedicated `HAXEON_COMPILER_SESSION_DIR`) started by `haxeon check`, opens
    `LspMain` with check-session delegation enabled (no `--no-server`), and interleaves warm editor `didChange` ->
    diagnostics/hover/completion/definition with saved edits + warm `haxeon check`. Asserts 100% check-session
    delegation (same server PID, `reusing compiler session`, 0 functions retyped on matching saved edits, and zero
    `lsp-analyze-done` local fallback analyses in `LspMain`)."""
    frozen = frozen_ui_check_input(work)
    project = os.path.join(work, "ui-app")
    session_dir = os.path.join(work, "ui-session")
    digest_store = os.path.join(work, "ui-content-digests")
    os.makedirs(session_dir, exist_ok=True)
    haxeon = os.path.join(ROOT, "scripts", "haxeon")
    main_path = os.path.join(project, "src", "Main.hx")

    def reset_project():
        prepare_ui_project(project, frozen)
        for subdir in ("build", ".haxeon"):
            shutil.rmtree(os.path.join(project, subdir), ignore_errors=True)
        with open(main_path) as source:
            orig_text = source.read()
        lines = orig_text.splitlines()
        hover_line = next(i for i, line in enumerate(lines) if "Theme.light()" in line)
        hover_col = lines[hover_line].index("Theme.light()") + len("Theme.")
        return orig_text, hover_line, hover_col

    def base_check_env():
        return dict(
            os.environ,
            HAXEON_COMPILER_SESSION_DIR=session_dir,
            HAXEON_DIGEST_STORE=digest_store,
            HAXEON_COMPILER_IDLE_SECONDS="180",
            HAXEON_BUILD_CACHE=os.path.join(project, ".haxeon", "queries"),
            HAXEON_UNIT_CACHE=os.path.join(project, ".haxeon", "unit-cache"),
            HAXEON_IR_THREADS=os.environ.get("HAXEON_IR_THREADS", "4"),
            HAXEON_SECTION_THREADS=os.environ.get("HAXEON_SECTION_THREADS", "4"),
            HAXEON_NATIVE_READY="1",
            HAXEON_CLI_AOT="0",
            HL_GC_MARK_SERIAL="1",
        )

    def load_check_session():
        link_path = os.path.join(project, "build", ".haxeon", "check-session.json")
        if not os.path.exists(link_path):
            raise SystemExit(f"perf-guard: lsp ui check did not write {link_path}")
        with open(link_path) as source:
            link = json.load(source)
        state_path = link["state"]
        if os.path.realpath(os.path.dirname(state_path)) != os.path.realpath(session_dir):
            raise SystemExit(f"perf-guard: lsp ui check-session state {state_path} is outside {session_dir}")
        with open(state_path) as source:
            state = json.load(source)
        server_exe = os.path.basename(os.readlink(f"/proc/{state['pid']}/exe"))
        if server_exe != "hl":
            raise SystemExit(f"perf-guard: lsp ui check-session server is {server_exe!r}, expected 'hl'")
        return state_path, state

    def run_check(env, label, log_path):
        started = time.monotonic()
        result = subprocess.run(
            [haxeon, "check", "--project", "haxeon.toml", "-v", "detailed"],
            cwd=project, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        )
        wall_ms = (time.monotonic() - started) * 1000.0
        with open(log_path, "w") as log:
            log.write(result.stdout)
        if result.returncode != 0:
            sys.stderr.write(result.stdout[-4000:])
            raise SystemExit(f"perf-guard: lsp ui {label} failed (exit {result.returncode}); log: {log_path}")
        if "Compiler session unavailable" in result.stdout:
            raise SystemExit(f"perf-guard: lsp ui {label} fell back to one-shot compilation; log: {log_path}")
        return wall_ms, result.stdout

    def parse_worker_alloc(output, label, log_path):
        line = next((row for row in output.splitlines() if row.startswith("worker allocations: ")), None)
        if line is None:
            raise SystemExit(f"perf-guard: lsp ui {label} reported no worker allocations; log: {log_path}")
        fields = dict(field.split("=", 1) for field in line.split(":", 1)[1].split())
        return int(fields["bytes"])

    def edited_text(orig_text, index):
        return orig_text.replace("times')", f"times ({index + 1})')")

    # Set haxeon-aot aside so the CLI and shared CompilerServer always run on the VM (`hl`), matching `--only=lsp`.
    executable = os.path.join(os.path.dirname(hl), "haxeon-aot")
    aside = os.path.exists(executable)
    if aside:
        os.rename(executable, executable + AOT_ASIDE_SUFFIX)
    total_edits = LSP_UI_WARM_EDITS + LSP_UI_EDIT_REPEATS
    try:
        # Unmeasured warm-up: builds the CompilerServer bytecode once for this session_dir and fills the digest store.
        stop_workers(session_dir)
        reset_project()
        run_check(base_check_env(), "warm-up check", os.path.join(out, "lsp-ui-warmup-check.log"))
        stop_workers(session_dir)

        # Session 1: timed latency, warm check allocations, and RSS (no heap census).
        orig_text, hover_line, hover_col = reset_project()
        main_uri = file_uri(main_path)
        timed_env = base_check_env()
        cold_check_ms, _ = run_check(timed_env, "cold check", os.path.join(out, "lsp-ui-cold-check.log"))
        _, srv_state = load_check_session()
        server_pid = srv_state["pid"]

        timed_lsp_log = os.path.join(out, "lsp-ui-timed.log")
        started = time.monotonic()
        lsp = LspSession(lsp_command, project, dict(os.environ), timed_lsp_log)
        diag_ms, hover_ms, comp_ms, def_ms, check_ms, check_allocs = [], [], [], [], [], []
        try:
            lsp.initialize(project, "ui-app")
            lsp.notify("textDocument/didOpen", {
                "textDocument": {"uri": main_uri, "languageId": "haxeon", "version": 1, "text": orig_text}
            })
            cold_diag = lsp.request("textDocument/diagnostic", {"textDocument": {"uri": main_uri}})
            cold_open_ms = (time.monotonic() - started) * 1000.0
            if cold_diag.get("items"):
                raise SystemExit(f"perf-guard: lsp ui cold diagnostic had errors: {cold_diag['items'][:2]}")

            for index in range(total_edits):
                text = edited_text(orig_text, index)
                t0 = time.monotonic()
                lsp.notify("textDocument/didChange", {
                    "textDocument": {"uri": main_uri, "version": index + 2},
                    "contentChanges": [{"text": text}],
                })
                diag = lsp.request("textDocument/diagnostic", {"textDocument": {"uri": main_uri}})
                t_diag = (time.monotonic() - t0) * 1000.0
                if diag.get("items"):
                    raise SystemExit(f"perf-guard: lsp ui edit {index + 1} diagnostic had errors: {diag['items'][:2]}")

                t0 = time.monotonic()
                hover = lsp.request("textDocument/hover", {
                    "textDocument": {"uri": main_uri},
                    "position": {"line": hover_line, "character": hover_col + 2},
                })
                t_hover = (time.monotonic() - t0) * 1000.0
                if not hover or "light" not in json.dumps(hover):
                    raise SystemExit(f"perf-guard: lsp ui hover missed Theme.light: {hover}")

                t0 = time.monotonic()
                completion = lsp.request("textDocument/completion", {
                    "textDocument": {"uri": main_uri},
                    "position": {"line": hover_line, "character": hover_col},
                })
                t_comp = (time.monotonic() - t0) * 1000.0
                items = completion.get("items", []) if isinstance(completion, dict) else (completion or [])
                if not any(item.get("label") == "light" for item in items):
                    raise SystemExit(f"perf-guard: lsp ui completion missed 'light' ({len(items)} items)")

                t0 = time.monotonic()
                definition = lsp.request("textDocument/definition", {
                    "textDocument": {"uri": main_uri},
                    "position": {"line": hover_line, "character": hover_col + 2},
                })
                t_def = (time.monotonic() - t0) * 1000.0
                target_uri = definition["uri"] if isinstance(definition, dict) else (
                    definition[0]["uri"] if definition else "")
                if not target_uri.endswith("Theme.hx"):
                    raise SystemExit(f"perf-guard: lsp ui definition did not resolve to Theme.hx: {definition}")

                with open(main_path, "w") as target:
                    target.write(text)
                lsp.notify("textDocument/didSave", {"textDocument": {"uri": main_uri}})
                check_log = os.path.join(out, f"lsp-ui-warm-check-{index + 1}.log")
                t_check, check_out = run_check(timed_env, f"warm check {index + 1}", check_log)
                if "reusing compiler session" not in check_out:
                    raise SystemExit(f"perf-guard: lsp ui warm check {index + 1} did not reuse check session; "
                                     f"log: {check_log}")
                if "0 functions retyped" not in check_out:
                    raise SystemExit(f"perf-guard: lsp ui warm check {index + 1} retyped functions after matching "
                                     f"editor overlay (session thrash); log: {check_log}")
                _, current_state = load_check_session()
                if current_state["pid"] != server_pid:
                    raise SystemExit(f"perf-guard: lsp ui check-session server respawned ({server_pid} -> "
                                     f"{current_state['pid']})")
                alloc_bytes = parse_worker_alloc(check_out, f"warm check {index + 1}", check_log)

                if index >= LSP_UI_WARM_EDITS:
                    diag_ms.append(t_diag)
                    hover_ms.append(t_hover)
                    comp_ms.append(t_comp)
                    def_ms.append(t_def)
                    check_ms.append(t_check)
                    check_allocs.append(alloc_bytes)

            lsp_steady_rss, lsp_peak_rss = process_memory(lsp.process.pid)
            srv_steady_rss, srv_peak_rss = process_memory(server_pid)
        finally:
            lsp.stop()
            stop_workers(session_dir)

        # Session 2: deterministic heap census on both CompilerServer (`request-done`) and LspMain (`lsp-analyze-done`).
        for name in os.listdir(session_dir):
            if name.endswith(".log"):
                os.remove(os.path.join(session_dir, name))
        orig_text, hover_line, hover_col = reset_project()
        census_env = dict(base_check_env(), HAXEON_PEAK_CENSUS="request-done", HL_GC_CENSUS_PAGES_ONLY="1")
        run_check(census_env, "census cold check", os.path.join(out, "lsp-ui-census-cold-check.log"))
        state_path, census_state = load_check_session()
        server_log = state_path[:-len(".json")] + ".log"
        lsp_census_log = os.path.join(out, "lsp-ui-census-lsp.log")
        lsp_census_env = dict(os.environ, HAXEON_PEAK_CENSUS="lsp-analyze-done", HL_GC_CENSUS_PAGES_ONLY="1",
                              HL_GC_MARK_SERIAL="1")
        census_lsp = LspSession(lsp_command, project, lsp_census_env, lsp_census_log)
        live_after_edit = []
        try:
            census_lsp.initialize(project, "ui-app")
            census_lsp.notify("textDocument/didOpen", {
                "textDocument": {"uri": main_uri, "languageId": "haxeon", "version": 1, "text": orig_text}
            })
            census_lsp.request("textDocument/diagnostic", {"textDocument": {"uri": main_uri}})
            for index in range(total_edits):
                text = edited_text(orig_text, index)
                census_lsp.notify("textDocument/didChange", {
                    "textDocument": {"uri": main_uri, "version": index + 2},
                    "contentChanges": [{"text": text}],
                })
                census_lsp.request("textDocument/diagnostic", {"textDocument": {"uri": main_uri}})
                census_lsp.request("textDocument/hover", {
                    "textDocument": {"uri": main_uri},
                    "position": {"line": hover_line, "character": hover_col + 2},
                })
                census_lsp.request("textDocument/completion", {
                    "textDocument": {"uri": main_uri},
                    "position": {"line": hover_line, "character": hover_col},
                })
                census_lsp.request("textDocument/definition", {
                    "textDocument": {"uri": main_uri},
                    "position": {"line": hover_line, "character": hover_col + 2},
                })
                with open(main_path, "w") as target:
                    target.write(text)
                census_lsp.notify("textDocument/didSave", {"textDocument": {"uri": main_uri}})
                run_check(census_env, f"census warm check {index + 1}",
                          os.path.join(out, f"lsp-ui-census-check-{index + 1}.log"))
                # Wait until the server finishes its post-check `request-done` census before reading the log.
                server_request(census_state, {"ping": True})
                samples = parse_census_live(server_log, "request-done")
                if not samples:
                    raise SystemExit(f"perf-guard: lsp ui census server recorded no request-done census; log: {server_log}")
                live_after_edit.append(samples[-1])
        finally:
            census_lsp.stop()
            stop_workers(session_dir)

        local_analyses = parse_census_live(lsp_census_log, "lsp-analyze-done")
        if local_analyses:
            raise SystemExit(f"perf-guard: lsp ui fell back to local LanguageService ({len(local_analyses)} analyses) "
                             f"instead of delegating to the check session; log: {lsp_census_log}")
        settled = live_after_edit[LSP_UI_WARM_EDITS:]
        print(f"perf-guard: lsp ui    cold check {cold_check_ms:6.1f} ms, cold open {cold_open_ms:5.1f} ms, "
              f"warm median diag {median(diag_ms):.2f} ms, hover {median(hover_ms):.2f} ms, "
              f"completion {median(comp_ms):.2f} ms, definition {median(def_ms):.2f} ms, "
              f"check {median(check_ms):.1f} ms ({median(check_allocs) / 1048576.0:.1f} MB alloc); "
              f"LSP RSS {lsp_steady_rss / 1048576.0:.1f}/{lsp_peak_rss / 1048576.0:.1f} MB (0 local analyses), "
              f"server RSS {srv_steady_rss / 1048576.0:.1f}/{srv_peak_rss / 1048576.0:.1f} MB, "
              f"server live {settled[-1] / 1048576.0:.1f} MB (growth {(settled[-1] - settled[0]) / 1048576.0:+.1f} MB)")
        return {
            "lsp_ui_cold_check_ms": round(cold_check_ms, 1),
            "lsp_ui_cold_open_ms": round(cold_open_ms, 1),
            "lsp_ui_edit_diagnostics_ms": round(median(diag_ms), 2),
            "lsp_ui_hover_ms": round(median(hover_ms), 2),
            "lsp_ui_completion_ms": round(median(comp_ms), 2),
            "lsp_ui_definition_ms": round(median(def_ms), 2),
            "lsp_ui_warm_check_ms": round(median(check_ms), 1),
            "lsp_ui_warm_check_allocated_bytes": round(median(check_allocs)),
            "lsp_ui_lsp_peak_rss_bytes": lsp_peak_rss,
            "lsp_ui_lsp_steady_rss_bytes": lsp_steady_rss,
            "lsp_ui_server_peak_rss_bytes": srv_peak_rss,
            "lsp_ui_server_steady_rss_bytes": srv_steady_rss,
            "lsp_ui_server_live_bytes": settled[-1],
            "lsp_ui_server_live_growth_bytes": settled[-1] - settled[0],
        }
    finally:
        stop_workers(session_dir)
        if aside:
            os.rename(executable + AOT_ASIDE_SUFFIX, executable)


def measure_lsp(hl, out):
    """Measures `.hx` compiler-backed, `.hxon` zero-compiler, and simultaneous `app`+`haxeon-ui` check-session LSP sessions."""
    stdlib = measured_stdlib()
    shutil.rmtree(stdlib, ignore_errors=True)
    shutil.copytree(os.path.join(ROOT, "stdlib"), stdlib)
    lsp_tool = run([os.path.join(ROOT, "scripts", "haxeon"), "dev", "tool-path", LSP_ENTRY]).strip()
    local_command = [hl, "--gc-full-only", lsp_tool, f"--stdlib={stdlib}", "--no-server", "--build-cache=off", "--unit-cache=off"]
    delegated_command = [hl, "--gc-full-only", lsp_tool, f"--stdlib={stdlib}", "--build-cache=off", "--unit-cache=off"]
    work = os.path.join(MEASURED, "lsp")
    os.makedirs(work, exist_ok=True)
    metrics = {}
    metrics.update(measure_lsp_hx(local_command, os.path.join(work, "hx-workspace"), out))
    metrics.update(measure_lsp_hxon(local_command, os.path.join(work, "hxon-workspace"), out))
    metrics.update(measure_lsp_ui_check_session(hl, delegated_command, work, out))
    return metrics


# The codegen part (tests/perf/codegen-baseline.json): compiles curated strict-null-safe Haxeon workloads in release mode with
# `--ir-census` for both HashLink (`--target=hl`) and Wasm-GC (`--target=wasm-gc`) using relative paths from an isolated work
# directory so serialized bytecode sizes and census counts are bit-for-bit deterministic across checkouts and CI runners.
# Each HL binary is executed to verify its exact deterministic checksum and capture exact single-thread runtime allocations
# (`std.memory.Collector`) plus local median runtime (`_ms`, machine-dependent: guarded locally and excused under
# `--machine-independent`).
CODEGEN_WORKLOADS = (
    ("numeric", -3967659),
    ("trees", 753568),
    ("dispatch", -105309040),
    ("closures", -1035354060),
    ("collections", 2329647),
)
HL_DYN_BOX_OPCODES = ("ToDyn", "SafeCast", "DynGet")
HL_CLOSURE_OPCODES = ("StaticClosure", "InstanceClosure", "CallClosure")
HL_CALL_OPCODES = ("Call0", "Call1", "Call2", "CallN", "CallMethod", "CallClosure")


def parse_emitted_census(log_path, target):
    """Parses `EMITTED_CENSUS` JSON lines for `target` from `log_path`."""
    rows = []
    with open(log_path, encoding="utf-8") as source:
        for line in source:
            if line.startswith("EMITTED_CENSUS "):
                row = json.loads(line[len("EMITTED_CENSUS "):])
                if row.get("target") == target:
                    rows.append(row)
    if not rows:
        raise SystemExit(f"perf-guard: no EMITTED_CENSUS rows for target {target!r} in {log_path}")
    return rows


def measure_codegen(hl, out):
    """Compiles, censuses (HL + Wasm-GC), runs and verifies the curated generated-code benchmark suite."""
    compiler = os.environ.get("HAXEON_COMPILER_HL") or run(
        [os.path.join(ROOT, "scripts", "haxeon"), "dev", "tool-path", ENTRY]).strip()
    work_root = os.path.join(MEASURED, "codegen")
    shutil.rmtree(work_root, ignore_errors=True)
    os.makedirs(work_root, exist_ok=True)
    # Place stdlib next to the workload directories so `--stdlib=../stdlib` is a short, checkout-independent relative path.
    shutil.copytree(os.path.join(ROOT, "stdlib"), os.path.join(work_root, "stdlib"))
    pin, _ = performance_cores()
    run_env = dict(os.environ, HL_GC_MARK_SERIAL="1")
    metrics = {}
    total_hl_bytes = total_hl_opcodes = total_hl_dyn_box_ops = total_wasm_gc_bytes = 0
    for name, expected_checksum in CODEGEN_WORKLOADS:
        src_dir = os.path.join(CODEGEN_DIR, name)
        work = os.path.join(work_root, name)
        shutil.copytree(src_dir, work)

        # 1. Compile for HashLink in release mode with `--ir-census`.
        hl_log = os.path.join(out, f"codegen-{name}-hl-census.log")
        hl_out = os.path.join(work, "main.hl")
        with open(hl_log, "w", encoding="utf-8") as log:
            status = subprocess.run(
                [hl, "--gc-full-only", compiler, "--target=hl", "--build-mode=release", "--ir-census",
                 "--entry=Main", "--root=.", "--stdlib=../stdlib", "--output=main.hl", "Main.hx"],
                cwd=work, env=run_env, stdout=subprocess.DEVNULL, stderr=log).returncode
        if status != 0 or not os.path.isfile(hl_out):
            raise SystemExit(f"perf-guard: codegen {name} HL compile failed (exit {status}); log: {hl_log}")
        hl_fns = parse_emitted_census(hl_log, "hl")
        hist = collections.Counter()
        for fn in hl_fns:
            if "registers" not in fn:
                raise SystemExit(f"perf-guard: codegen {name} HL census missing 'registers'; log: {hl_log}")
            for entry in fn["histogram"]:
                hist[entry["opcode"]] += entry["count"]
        hl_bytes = os.path.getsize(hl_out)
        hl_opcodes = sum(fn["instructions"] for fn in hl_fns)
        hl_registers = sum(fn["registers"] for fn in hl_fns)
        hl_max_bytes = max(fn["bytes"] for fn in hl_fns)
        hl_max_regs = max(fn["registers"] for fn in hl_fns)
        hl_dyn_box_ops = sum(hist[op] for op in HL_DYN_BOX_OPCODES)
        hl_closure_ops = sum(hist[op] for op in HL_CLOSURE_OPCODES)
        hl_call_ops = sum(hist[op] for op in HL_CALL_OPCODES)

        # 2. Execute the HL binary, verify exact deterministic checksum, and read runtime allocations and median ms.
        exec_result = subprocess.run(
            pin + [hl, hl_out], cwd=work, env=run_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        if exec_result.returncode != 0:
            sys.stderr.write(exec_result.stderr[-2000:])
            raise SystemExit(f"perf-guard: codegen {name} execution failed (exit {exec_result.returncode})")
        bench_line = next((line for line in exec_result.stdout.splitlines() if line.startswith(f"BENCH {name} ")), None)
        if bench_line is None:
            raise SystemExit(f"perf-guard: codegen {name} printed no BENCH summary line: {exec_result.stdout!r}")
        fields = dict(token.split("=", 1) for token in bench_line.split()[2:])
        checksum = int(fields["checksum"])
        if checksum != expected_checksum:
            raise SystemExit(f"perf-guard: codegen {name} checksum mismatch: got {checksum}, expected {expected_checksum}")
        allocations = int(fields["allocs"])
        alloc_bytes = int(fields["alloc_bytes"])
        runtime_ms = round(float(fields["median_ms"]), 2)

        # 3. Compile the same workload for Wasm-GC in release mode with `--ir-census`.
        wasm_log = os.path.join(out, f"codegen-{name}-wasm-gc-census.log")
        wasm_out = os.path.join(work, "main.wasm")
        with open(wasm_log, "w", encoding="utf-8") as log:
            status = subprocess.run(
                [hl, "--gc-full-only", compiler, "--target=wasm-gc", "--build-mode=release", "--ir-census",
                 "--entry=Main", "--root=.", "--stdlib=../stdlib", "--output=main.wasm", "Main.hx"],
                cwd=work, env=run_env, stdout=subprocess.DEVNULL, stderr=log).returncode
        if status != 0 or not os.path.isfile(wasm_out):
            raise SystemExit(f"perf-guard: codegen {name} Wasm-GC compile failed (exit {status}); log: {wasm_log}")
        wasm_fns = parse_emitted_census(wasm_log, "wasm-gc")
        if any("locals" not in fn for fn in wasm_fns):
            raise SystemExit(f"perf-guard: codegen {name} Wasm-GC census missing 'locals'; log: {wasm_log}")
        wasm_gc_bytes = os.path.getsize(wasm_out)
        wasm_gc_max_bytes = max(fn["bytes"] for fn in wasm_fns)
        wasm_gc_max_locals = max(fn["locals"] for fn in wasm_fns)

        prefix = f"codegen_{name}"
        metrics.update({
            f"{prefix}_hl_bytes": hl_bytes,
            f"{prefix}_hl_opcodes": hl_opcodes,
            f"{prefix}_hl_registers": hl_registers,
            f"{prefix}_hl_max_bytes": hl_max_bytes,
            f"{prefix}_hl_max_regs": hl_max_regs,
            f"{prefix}_hl_dyn_box_ops": hl_dyn_box_ops,
            f"{prefix}_hl_closure_ops": hl_closure_ops,
            f"{prefix}_hl_call_ops": hl_call_ops,
            f"{prefix}_allocations": allocations,
            f"{prefix}_alloc_bytes": alloc_bytes,
            f"{prefix}_wasm_gc_bytes": wasm_gc_bytes,
            f"{prefix}_wasm_gc_max_bytes": wasm_gc_max_bytes,
            f"{prefix}_wasm_gc_max_locals": wasm_gc_max_locals,
            f"{prefix}_runtime_ms": runtime_ms,
        })
        total_hl_bytes += hl_bytes
        total_hl_opcodes += hl_opcodes
        total_hl_dyn_box_ops += hl_dyn_box_ops
        total_wasm_gc_bytes += wasm_gc_bytes
        print(f"perf-guard: codegen {name:12} hl={hl_bytes:>5}B ({hl_opcodes:>4} ops, {hl_registers:>3} regs, "
              f"max {hl_max_bytes:>4}B/{hl_max_regs:>2}r, dyn/box={hl_dyn_box_ops:>2}, clos={hl_closure_ops:>2}, "
              f"calls={hl_call_ops:>3}) allocs={allocations:>6} ({alloc_bytes:>8}B) "
              f"wasm-gc={wasm_gc_bytes:>5}B (max {wasm_gc_max_bytes:>4}B/{wasm_gc_max_locals:>2}L) "
              f"runtime={runtime_ms:>5.2f}ms")
    metrics.update({
        "codegen_total_hl_bytes": total_hl_bytes,
        "codegen_total_hl_opcodes": total_hl_opcodes,
        "codegen_total_hl_dyn_box_ops": total_hl_dyn_box_ops,
        "codegen_total_wasm_gc_bytes": total_wasm_gc_bytes,
    })
    return metrics


# The metrics the compiler is optimized for, in the order of the priorities, and those that only guard against regressions:
# each is (baseline, metric, label) and appears in the summary the run ends with. A primary metric's row is marked with `*`.
PRIMARY = [(INCREMENTAL_BASELINE, "noop_instructions", "no-op"),
           (INCREMENTAL_BASELINE, "body_edit_instructions", "body edit"),
           (INCREMENTAL_BASELINE, "line_edit_instructions", "line edit"),
           (INCREMENTAL_BASELINE, "call_edit_instructions", "added call"),
           (INCREMENTAL_BASELINE, "signature_edit_instructions", "signature edit"),
           (INCREMENTAL_BASELINE, "method_edit_instructions", "new method"),
           (INCREMENTAL_BASELINE, "generated_body_edit_per_unit_instructions", "body edit per generated unit"),
           (SMALL_PROJECT_BASELINE, "vm_build_instructions", "small-project cold build on the VM"),
           (SMALL_PROJECT_BASELINE, "vm_check_instructions", "check on the VM"),
           (SMALL_PROJECT_BASELINE, "aot_build_instructions", "cold build ahead of time"),
           (SMALL_PROJECT_BASELINE, "aot_check_instructions", "check ahead of time"),
           (INCREMENTAL_BASELINE, "server_live_bytes", "server live")]
REGRESSION_GUARDS = [(BASELINE, "main_thread_instructions", "self-compile"),
                     (BASELINE, "peak_rss_bytes", "self-compile peak"),
                     (SCENARIOS_BASELINE, "restarted_idle_rss_bytes", "restarted server idle"),
                     (SCENARIOS_BASELINE, "hlc_body_edit_changed_c_files", "C files a body edit changes"),
                     (LSP_BASELINE, "lsp_hx_live_bytes", "LSP .hx live"),
                     (LSP_BASELINE, "lsp_hxon_live_bytes", "LSP .hxon live"),
                     (LSP_BASELINE, "lsp_ui_server_live_bytes", "LSP UI check-session live"),
                     (CODEGEN_BASELINE, "codegen_total_hl_bytes", "codegen HL"),
                     (CODEGEN_BASELINE, "codegen_total_hl_opcodes", "codegen HL ops"),
                     (CODEGEN_BASELINE, "codegen_total_hl_dyn_box_ops", "codegen dyn/box"),
                     (CODEGEN_BASELINE, "codegen_total_wasm_gc_bytes", "codegen Wasm-GC")]


def summary(heading, metrics, compared):
    """One line of the metrics in `metrics` that were measured, with their change from the baseline."""
    parts = []
    for path, name, label in metrics:
        if (path, name) in compared:
            value, change = compared[(path, name)]
            if name.endswith("instructions"):
                amount = f"{value / 1e9:.2f}G instructions" if value >= 1e8 else f"{value / 1e6:.2f}M instructions"
            elif name.endswith("_bytes"):
                amount = f"{value / 1048576.0:.0f} MB" if value >= 1048576 else f"{value / 1024.0:.1f} KB"
            else:
                amount = f"{value}"
            parts.append(f"{label} {amount} ({change:+.1f}%)")
    if parts:
        print(f"perf-guard: {heading}: " + ", ".join(parts))


def machine_dependent(name):
    """Whether the metric depends on the machine that measures it as well as on the compiler: instructions (the C library picks
    its routines by CPU, and a runner's CPU is not the baseline's) and times. Allocated and live bytes, collections, peak RSS and
    function and artifact counts do not."""
    return name.endswith("_instructions") or name.endswith("_ms")


def measures_frozen_input(path, name):
    """Whether metric `name` of the baseline at `path` is measured on a frozen input, the compiler's sources (input_revision) or
    the UI library's (ui_input_revision), so a move of that input moves it: the self-compile part, the incremental part but its
    generated programs, and the live part's ui app."""
    if path == BASELINE:
        return True
    if path == INCREMENTAL_BASELINE:
        return not name.startswith("generated_")
    if path == LIVE_BASELINE:
        return name.startswith("ui_") or name.startswith("aot_ui_")
    if path == LSP_BASELINE:
        return name.startswith("lsp_ui_")
    return False


def compare(path, metrics, update, raises, compared, machine_independent=False, repin=None):
    """Compares `metrics` with the baseline at `path` and writes each compared value and its change into `compared`, by (path,
    name). On `update` it writes into the baseline the metrics that improved beyond their tolerance; it writes a metric named in
    `raises` (name to reason) that is higher with its reason. With `machine_independent`, a machine-dependent metric beyond its
    tolerance either way is printed and neither fails nor asks for an update. With `repin` (the reason the frozen inputs moved),
    a metric measured on them (measures_frozen_input) beyond its tolerance either way is written, a higher one with `repin` as
    its reason; one within it stays, so a move cannot ratchet the baseline. Returns (failures, improvements, raised, excused),
    a raised metric not counted as a failure and an excused one a machine-dependent regression that did not fail."""
    with open(path) as source:
        baseline = json.load(source)
    failures, improvements, raised, excused = [], [], [], []
    primary = {name for baseline_path, name, _ in PRIMARY if baseline_path == path}
    for name, entry in baseline["metrics"].items():
        if name not in metrics:
            continue
        value, expected = metrics[name], entry["value"]
        slack = entry["tolerance"] * abs(expected) if "tolerance" in entry else entry["tolerance_abs"]
        change = (value - expected) * 100.0 / expected if expected else 0.0
        verdict = "ok"
        if name in raises and value > expected:
            verdict = "raised: " + raises[name]
            raised.append(name)
            entry["value"], entry["raise_reason"] = value, raises[name]
        elif repin and measures_frozen_input(path, name) and abs(value - expected) > slack:
            verdict = "re-pinned: written"
            raised.append(name)
            entry["value"] = value
            if value > expected:
                entry["raise_reason"] = repin
            else:
                entry.pop("raise_reason", None)
        elif machine_independent and machine_dependent(name) and abs(value - expected) > slack:
            verdict = "beyond tolerance, machine-dependent: not failed"
            if value > expected:
                excused.append(name)
        elif value > expected + slack:
            verdict = "REGRESSION"
            failures.append(name)
        elif value < expected - slack:
            improvements.append(name)
            if update:
                verdict = "improved: written"
                entry["value"] = value
                entry.pop("raise_reason", None)
            else:
                verdict = "improved: update the baseline"
        compared[(path, name)] = (value, change)
        allowed = f"{slack:.0f}" if slack >= 1 else f"{slack:g}"
        print(f"{'*' if name in primary else ' '} {name:38} {value:>16} baseline {expected:>16} {change:+7.2f}% "
              f"(allowed +-{allowed})  {verdict}")
    written = raised + (improvements if update else [])
    if written:
        with open(path, "w") as target:
            json.dump(baseline, target, indent="\t")
            target.write("\n")
        print(f"perf-guard: wrote {', '.join(written)} to {os.path.relpath(path, ROOT)}")
    return failures, improvements, raised, excused


def baseline_metrics():
    """The names of the metrics the baselines hold."""
    names = set()
    for path in (BASELINE, INCREMENTAL_BASELINE, SCENARIOS_BASELINE, SMALL_PROJECT_BASELINE, LIVE_BASELINE, LSP_BASELINE, CODEGEN_BASELINE):
        with open(path) as source:
            names.update(json.load(source)["metrics"])
    return names


def check_inputs(out):
    """Type-checks both frozen inputs with the checkout's compiler and writes nothing: the compiler's sources at the baseline's
    `input_revision`, as the self-compile part compiles them, and the UI library's packages at `ui_input_revision`, both with
    the checkout's standard library. A rule that rejects code they hold, or the removal of a library API they use, leaves the
    self-compile, incremental and live ui parts compiling nothing, so the change that does it moves them (--repin) to a commit
    that follows it. The library cannot be frozen with them: it changes together with the compiler, which rejects an older
    one. Returns the exit status."""
    with open(BASELINE) as source:
        revision = json.load(source)["input_revision"]
    with open(LIVE_BASELINE) as source:
        ui_revision = json.load(source)["ui_input_revision"]
    work = os.path.join(out, "check-inputs")
    shutil.rmtree(work, ignore_errors=True)
    tree, ui_tree = os.path.join(work, "compiler"), os.path.join(work, "ui")
    os.makedirs(tree)
    os.makedirs(ui_tree)
    extract(ROOT, revision, PROGRAM_DIRECTORIES, tree)
    # The packages alone: their Haxe sources and bindings, without the app template or NativeKit's native sources.
    extract(ROOT, ui_revision, ui_input_packages(ui_revision), ui_tree)
    roots = program_roots(tree) + [os.path.join(ROOT, "stdlib")]
    sources = os.path.join(work, "sources.txt")
    with open(sources, "w") as listing:
        for root in roots:
            for directory, _, names in sorted(os.walk(root)):
                listing.writelines(os.path.join(directory, name) + "\n" for name in sorted(names) if name.endswith(".hx"))
    tool = os.environ.get("HAXEON_COMPILER_HL") or run([os.path.join(ROOT, "scripts", "haxeon"), "dev", "tool-path",
                                                        ENTRY]).strip()
    checks = [
        ("compiler", f"the compiler's sources at {revision[:12]}",
         [hashlink(), tool, "--no-output", f"--entry={INPUT_ENTRY}"] + [f"--root={root}" for root in roots]
         + [f"--sources-file={sources}"]),
        ("ui", f"the UI library at {ui_revision[:12]}",
         [os.path.join(ROOT, "scripts", "haxeon"), "check", "--project", os.path.join(ui_tree, "packages", "ui"),
          "--color", "never", "--diagnostic-format", "short"]),
    ]
    status = 0
    for key, name, command in checks:
        log = os.path.join(work, key + ".log")
        with open(log, "w") as output:
            if subprocess.run(command, cwd=ROOT, stdout=output, stderr=subprocess.STDOUT).returncode != 0:
                status = 1
                with open(log) as source:
                    errors = [line.rstrip() for line in source if ": E" in line]
                print("\n".join(errors[:5]), file=sys.stderr)
                print(f"perf-guard: {name}, a frozen input, no longer type-checks ({len(errors)} errors; log: {log})",
                      file=sys.stderr)
    if status != 0:
        print("perf-guard: the frozen inputs must follow the compiler's rules and the standard library. Land the sources' "
              "migration first and move the inputs to it (scripts/perf-guard.py --repin=REV=REASON), or push the change with "
              "SKIP_PERF_INPUTS=1 and repin to it at once", file=sys.stderr)
    else:
        print(f"PASS: the frozen perf inputs ({revision[:12]}, ui {ui_revision[:12]}) type-check with this compiler")
    return status


def main(arguments):
    if "--check-inputs" in arguments:
        if len(arguments) != 1:
            raise SystemExit("perf-guard: --check-inputs takes no other option")
        return check_inputs(os.environ.get("HAXEON_SUITE_OUT") or os.path.join(ROOT, "out", "perf-guard"))
    update = "--update" in arguments
    quick = "--quick" in arguments
    machine_independent = "--machine-independent" in arguments
    owners = "--live-owners" in arguments
    use_cache = "--no-cache" not in arguments
    parts = list(ALL_PARTS)
    if "--only" in arguments[:-1]:
        index = arguments.index("--only")
        arguments = arguments[:index] + ["--only=" + arguments[index + 1]] + arguments[index + 2:]
    raises = {}
    repin = None
    for argument in arguments:
        if argument.startswith("--only=") and argument[len("--only="):] in parts:
            parts = [argument[len("--only="):]]
        elif argument.startswith("--raise="):
            name, _, reason = argument[len("--raise="):].partition("=")
            if name not in baseline_metrics():
                raise SystemExit(f"perf-guard: --raise names {name!r}, which no baseline holds")
            if not reason.strip():
                raise SystemExit(f"perf-guard: --raise={name} needs a reason: --raise={name}=REASON")
            raises[name] = reason.strip()
        elif argument.startswith("--repin="):
            revision, _, reason = argument[len("--repin="):].partition("=")
            if not reason.strip():
                raise SystemExit("perf-guard: --repin=REV needs a reason: --repin=REV=REASON")
            repin = (revision, reason.strip())
        elif argument not in ("--update", "--quick", "--machine-independent", "--live-owners", "--no-cache"):
            raise SystemExit(__doc__)
    if machine_independent and (update or raises or repin):
        raise SystemExit("perf-guard: --machine-independent measures on a machine other than the baselines'; "
                         "--update, --raise and --repin write them from theirs")
    if repin and (quick or len(parts) < len(ALL_PARTS)):
        raise SystemExit("perf-guard: --repin moves the inputs every part measures, so it runs them all: drop --only and --quick")
    if quick:
        parts = ["edit-cost"]
    if platform.system() != "Linux" or platform.machine() != "x86_64":
        print(f"perf-guard: skipped on {platform.system()} {platform.machine()}; the baseline is for Linux x86-64")
        return 0
    out = os.environ.get("HAXEON_SUITE_OUT") or os.path.join(ROOT, "out", "perf-guard")
    os.makedirs(out, exist_ok=True)
    if repin:
        repin = move_frozen_inputs(*repin, out)
    # Every command the guard runs keeps its file digests in a store of the guard's, never the user's (build.execution.DigestStore);
    # the small project's modes each name one of their own.
    global MEASURED
    MEASURED = measured_root(out)
    os.environ["HAXEON_DIGEST_STORE"] = os.path.join(MEASURED, "content-digests")
    hl = hashlink()
    _, uncached = measured_state()
    if uncached:
        print(f"perf-guard: measuring every part: {uncached}")
    # The live part's owners are printed while it measures, which a cached result has not kept.
    cached = {part: entry for part in parts if use_cache and not (part == "live" and owners)
              for entry in [cached_part(part)] if entry is not None}
    aot = AotBuild(hl, out) if any(part in parts and part not in cached for part in ("incremental", "small-project",
                                                                                        "live")) else None
    try:
        return measure_parts(hl, out, parts, update, raises, machine_independent, owners, repin, cached, aot)
    finally:
        if aot is not None:
            aot.stop()


def move_frozen_inputs(revision, reason, out):
    """Moves both frozen inputs to `revision`, which must be on origin/main (a commit a rebase cannot change) and whose inputs
    must type-check (check_inputs), else the baselines are left as they were; returns the reason a metric the move raises is
    written with."""
    full = subprocess.run(["git", "rev-parse", "--verify", revision + "^{commit}"], cwd=ROOT, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, text=True).stdout.strip()
    if not full:
        raise SystemExit(f"perf-guard: --repin names {revision!r}, which is no commit here")
    if subprocess.run(["git", "merge-base", "--is-ancestor", full, "origin/main"], cwd=ROOT).returncode != 0:
        raise SystemExit(f"perf-guard: --repin names {full[:12]}, which origin/main does not hold (fetch, or push it first)")
    originals = {}
    moved = False
    try:
        for path, field in ((BASELINE, "input_revision"), (LIVE_BASELINE, "ui_input_revision")):
            with open(path) as source:
                originals[path] = source.read()
            baseline = json.loads(originals[path])
            baseline[field] = full
            with open(path, "w") as target:
                json.dump(baseline, target, indent="\t")
                target.write("\n")
        moved = check_inputs(out) == 0
    finally:
        if not moved:
            for path, text in originals.items():
                with open(path, "w") as target:
                    target.write(text)
    if not moved:
        raise SystemExit(f"perf-guard: --repin names {full[:12]}, whose inputs do not type-check: the baselines are unchanged")
    print(f"perf-guard: frozen inputs moved to {full[:12]}")
    return f"frozen inputs moved to {full[:12]}: {reason}"


def measure_parts(hl, out, parts, update, raises, machine_independent, owners=False, repin=None, cached=None, aot=None):
    """Measures `parts`, but those `cached` holds, and compares them with the baselines (compare); returns the exit status."""
    failures, improvements, raised, excused, compared = [], [], [], [], {}
    cached = cached or {}

    def timed(part, measure_part):
        """Part `part`'s metrics and what it reports beside them: the cache's, else measured, timed and cached."""
        entry = cached.get(part)
        if entry is not None:
            return entry["metrics"], entry["reported"]
        started = time.monotonic()
        metrics, reported, keep = measure_part()
        print(f"perf-guard: {part} part took {time.monotonic() - started:.0f} s")
        if keep:
            keep_part(part, metrics, reported)
        return metrics, reported

    def gather(found):
        failures.extend(found[0])
        improvements.extend(found[1])
        raised.extend(found[2])
        excused.extend(found[3])

    if any(part in parts and part not in cached for part in ("self-compile", "incremental", "incremental-scenarios",
                                                                 "edit-cost")):
        started = time.monotonic()
        tool = os.environ.get("HAXEON_COMPILER_HL") or run([os.path.join(ROOT, "scripts", "haxeon"), "dev", "tool-path",
                                                            ENTRY]).strip()
        # Started once the tool compiler is built, which haxeon dev aot would otherwise build at the same time.
        if aot is not None:
            aot.start()
        sources = os.path.join(out, "sources.txt")
        list_sources(ROOT, sources)
        frozen = frozen_input(MEASURED)
        compiler = os.path.join(MEASURED, "compiler.hl")
        build_compiler(hl, tool, sources, compiler, ENTRY, os.path.join(out, "build.log"))
        print(f"perf-guard: built the measured compiler in {time.monotonic() - started:.0f} s")
    if "self-compile" in parts:
        def measure_self_compile():
            metrics, skip = measure(hl, compiler, frozen, os.path.join(out, "self-compile.log"))
            metrics.update(measure_live(hl, compiler, frozen, os.path.join(out, "self-compile-census.log")))
            return metrics, {"skip": skip}, skip is None

        metrics, reported = timed("self-compile", measure_self_compile)
        skip = reported.get("skip")
        cycles = metrics.get("main_thread_cycles")
        print(f"perf-guard: self-compile wall {metrics['wall_seconds']} s"
              + (f", main-thread cycles {cycles / 1e9:.2f}G" if cycles else "") + " (not compared)")
        if skip:
            print(f"perf-guard: instructions skipped: {skip}")
        gather(compare(BASELINE, metrics, update, raises, compared, machine_independent, repin))
    if "incremental" in parts:
        metrics, reported = timed("incremental", lambda: measure_incremental(hl, compiler, out, frozen, aot) + (True,))
        print("perf-guard: edit wall ahead of time (not compared): "
              + ", ".join(f"{name} {value:.2f} s" for name, value in reported.items()))
        gather(compare(INCREMENTAL_BASELINE, metrics, update, raises, compared, machine_independent, repin))
    if "edit-cost" in parts:
        started = time.monotonic()
        server = build_server(hl, compiler, out)
        metrics = measure_edit_cost(hl, server, frozen, out, signature_edit=False)
        metrics.update(measure_edit_scaling(hl, server, out))
        print(f"perf-guard: edit-cost builds wall {time.monotonic() - started:.1f} s (not compared)")
        gather(compare(INCREMENTAL_BASELINE, metrics, update, raises, compared, machine_independent, repin))
    if aot is not None:
        aot.ready()
    if "incremental-scenarios" in parts:
        # A run without times is not cached, so that one with them never misses them.
        metrics, _ = timed("incremental-scenarios", lambda: (measure_scenarios(hl, compiler, out, not machine_independent), {},
                                                             not machine_independent))
        if machine_independent:
            metrics = {name: value for name, value in metrics.items() if not machine_dependent(name)}
        gather(compare(SCENARIOS_BASELINE, metrics, update, raises, compared, machine_independent, repin))
    if "small-project" in parts:
        metrics, _ = timed("small-project", lambda: (measure_small_project(hl, out), {}, True))
        gather(compare(SMALL_PROJECT_BASELINE, metrics, update, raises, compared, machine_independent, repin))
    if "live" in parts:
        metrics, _ = timed("live", lambda: (measure_live_edits(out, owners), {}, not owners))
        gather(compare(LIVE_BASELINE, metrics, update, raises, compared, machine_independent, repin))
    if "lsp" in parts:
        metrics, _ = timed("lsp", lambda: (measure_lsp(hl, out), {}, True))
        gather(compare(LSP_BASELINE, metrics, update, raises, compared, machine_independent, repin))
    if "codegen" in parts:
        metrics, _ = timed("codegen", lambda: (measure_codegen(hl, out), {}, True))
        gather(compare(CODEGEN_BASELINE, metrics, update, raises, compared, machine_independent, repin))
    summary("primary", PRIMARY, compared)
    summary("regression guards", REGRESSION_GUARDS, compared)
    unmeasured = sorted(set(raises) - {name for _, name in compared})
    if unmeasured:
        print(f"perf-guard: --raise names {', '.join(unmeasured)}, which this run did not measure")
    not_higher = sorted(set(raises) - set(raised) - set(unmeasured))
    if not_higher:
        print(f"perf-guard: --raise names {', '.join(not_higher)}, which measured no higher than the baseline: not written")
    if excused:
        print(f"perf-guard: machine-dependent metrics above tolerance, not failed (--machine-independent): {', '.join(excused)}; "
              "measure on the baselines' machine to tell a regression from the machine")
    if improvements and not update:
        print("perf-guard: better than the baseline beyond tolerance; lock the gain in with scripts/perf-guard.py --update "
              "and commit the baseline with the change")
    if failures:
        print(f"perf-guard: FAILED: {', '.join(failures)} regressed beyond tolerance (docs/DEVELOPMENT.md, Performance guard); "
              "a cost taken on purpose is written with --raise=METRIC=REASON")
        if cached:
            print(f"perf-guard: {', '.join(sorted(cached))} came from the cache, which keeps a run's times as measured; "
                  "scripts/perf-guard.py --no-cache measures again")
        if not owners and any(name.startswith("aot_") and "_server_live_" in name for name in failures):
            print("perf-guard: scripts/perf-guard.py --only=live --live-owners prints what the live data is by owner")
        return 1
    if unmeasured:
        return 1
    print("perf-guard: passed")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
