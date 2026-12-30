#!/usr/bin/env python3
"""Measure how one cold compile scales with the compiler's worker threads (docs/design/PARALLEL_FRONTEND.md).

Runs one compiler on one program once per thread count and round, in an order that reverses every round, and prints the median
wall time, CPU time, peak RSS, stop-the-world GC pauses and phases of each. Fails when any two outputs differ: the output must not
depend on the thread count. `--compiler` is a compiler.hl (run on `--vm`) or an executable built ahead of time (`haxeon-aot`).

    benchmarks/compile-speed/gen.py --units 1000 --out /tmp/cs1000
    benchmarks/compile-speed/thread-scaling.py --compiler out/aot/haxeon-aot --program /tmp/cs1000/haxe
    benchmarks/compile-speed/thread-scaling.py --compiler /tmp/compiler.hl --program self --threads 1,8
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
from statistics import median
import subprocess as sp
import sys
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[2]
# Phase name -> how the `--verbosity=detailed` report spells it.
PHASES = {
    "prepare": r"prepare=([\d.]+)", "parse": r"\(graph=[\d.]+ parse=([\d.]+)", "dependencies": r" dependencies=([\d.]+)",
    "canonicalize": r"canonicalization=([\d.]+)", "contributions": r"contribution-rebuild=([\d.]+)",
    "declarations": r"analysis=([\d.]+)", "typer-metadata": r" metadata=([\d.]+) class", "class-bodies": r"class-bodies=([\d.]+)",
    "function-bodies": r"function-bodies=([\d.]+)", "generated": r" generated=([\d.]+)", "ir-generation": r"ir-generation=([\d.]+)\)",
    "ir-assembly": r"ir-assembly=([\d.]+)", "abi": r" abi=([\d.]+)", "backend": r"incremental-backend=([\d.]+)",
    "patch": r" patch=([\d.]+)", "compile": r" compile=([\d.]+)",
}


def pauses(path):
    start, total = None, 0
    for line in path.read_text().splitlines():
        if line.startswith("S ") and start is None:
            start = int(line.split()[1])
        elif line.startswith("s ") and start is not None:
            total += int(line.split()[1]) - start
            start = None
    return total / 1e6


def sources(program, work):
    if program == "self":
        files = sorted(str(p.relative_to(ROOT)) for d in ("src", "stdlib") for p in (ROOT / d).rglob("*.hx"))
        entry, roots = "compiler.driver.CompilerMain", ["src"]
    else:
        base = Path(program).resolve() / "src"
        files = sorted(str(p) for p in base.rglob("*.hx"))
        entry, roots = "Main", [str(base)]
    listing = work / "sources.txt"
    listing.write_text("\n".join(files) + "\n")
    # The compiler's own sources still import the haxe compatibility layer; a generated program does not.
    compat = ["--compat=haxe"] if program == "self" else []
    if compat:
        roots = [*roots, "stdlib", "stdlib/compat"]
    else:
        roots = [*roots, "stdlib"]
    return [f"--entry={entry}", *compat, *[f"--root={r}" for r in roots], f"--sources-file={listing}"]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--compiler", required=True, type=Path)
    parser.add_argument("--vm", type=Path, default=ROOT / "out/sdk/bin/hl")
    parser.add_argument("--program", default="self", help="a generated haxe directory, or `self` for the compiler")
    parser.add_argument("--target", default="hl", choices=("hl", "hlc"))
    parser.add_argument("--threads", default="1,2,4,8")
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--cpus", help="pin to this taskset list, such as the performance cores")
    parser.add_argument("--json", type=Path)
    options = parser.parse_args()
    counts = [int(n) for n in options.threads.split(",")]
    command = [str(options.compiler.resolve())]
    if options.compiler.suffix == ".hl":
        command.insert(0, str(options.vm))
    if options.cpus:
        command = ["taskset", "-c", options.cpus, *command]
    rows, digests = {n: [] for n in counts}, {}
    with TemporaryDirectory() as name:
        work = Path(name)
        arguments = [f"--target={options.target}", "--build-mode=release", "--verbosity=detailed",
                     *sources(options.program, work)]
        for run in range(options.runs):
            for threads in counts if run % 2 == 0 else reversed(counts):
                # One output path for every run: the module names its descriptor sidecar.
                output, gc, clock = work / "out.hl", work / "gc", work / "time"
                environment = {**os.environ, "HAXEON_IR_THREADS": str(threads), "HL_GC_TIMELINE": str(gc)}
                done = sp.run(["/usr/bin/time", "-f", "%e %U %S %M", "-o", clock, *command, f"--output={output}", *arguments],
                              cwd=ROOT, env=environment, text=True, stdout=sp.PIPE, stderr=sp.STDOUT, timeout=120)
                if done.returncode:
                    sys.exit(done.stdout)
                files = [output] if options.target == "hl" else sorted((work / "out.hl.c").iterdir())
                digest = hashlib.sha256(b"".join(f.name.encode() + f.read_bytes() for f in files)).hexdigest()
                digests.setdefault(digest, []).append(threads)
                wall, user, system, rss = map(float, clock.read_text().split())
                row = {"wall": wall * 1000, "cpu": (user + system) * 1000, "sys": system * 1000, "rss_mib": rss / 1024,
                       "gc_pause": pauses(gc)}
                for phase, pattern in PHASES.items():
                    found = re.search(pattern, done.stdout)
                    row[phase] = float(found[1]) if found else 0
                rows[threads].append(row)
    table = {n: {key: median(row[key] for row in rows[n]) for key in rows[n][0]} for n in counts}
    print(f"{'median ms':16}" + "".join(f"{str(n) + 'T':>10}" for n in counts) + f"{'speedup':>10}")
    for key in table[counts[0]]:
        first, last = table[counts[0]][key], table[counts[-1]][key]
        print(f"{key:16}" + "".join(f"{table[n][key]:10.0f}" for n in counts) + (f"{first / last:9.2f}x" if last else ""))
    for digest, threads in digests.items():
        print(f"sha256 {digest} threads {sorted(threads)}")
    if options.json:
        options.json.write_text(json.dumps({"samples": rows, "medians": table, "outputs": digests}, indent=2) + "\n")
    if len(digests) != 1:
        sys.exit("FAIL: the output depends on the thread count or the run")


main()
