#!/usr/bin/env python3
"""Run Haxeon's allocation benchmarks once each with GC diagnostics on (runtime-speed.yml's `trace_gc`).

run.py builds in a temporary directory that it removes, so this builds its own copies the same way. Each program runs once
with HL_GC_TRACE=1, HL_GC_PROFILE=1 (a line block per major collection on stdout) and HL_GC_TIMELINE (the start and end of
every stop-the-world pause). The output and timelines go to --log, and a table of them to stdout. Times come from a single
instrumented, unpinned run: they explain a measurement, they are not one.
"""
import argparse, os, re, subprocess, sys, tempfile, time
from pathlib import Path

import run

PROBLEMS = ["binarytrees", "merkletrees"]
LANGS = ["haxeon-aot", "haxeon-jit"]
TRACE_ENV = dict(HL_GC_TRACE="1", HL_GC_PROFILE="1")


def pauses_ms(timeline):
    """Lengths of the pauses in an HL_GC_TIMELINE file: `S <ticks> 0 0` begins one and `s <ticks> 0 0` ends it."""
    frequency = re.search(r"frequency=(\d+)", timeline)
    if not frequency:
        return []
    pauses, start = [], None
    for kind, ticks in re.findall(r"^([Ss]) (\d+) ", timeline, re.MULTILINE):
        if kind == "S":
            start = int(ticks)
        elif start is not None:
            pauses.append((int(ticks) - start) * 1000 / int(frequency[1]))
            start = None
    return pauses


def major_collections(output):
    """The number of the last major collection HL_GC_PROFILE reported."""
    return max((int(n) for n in re.findall(r"GC-PROFILE (\d+)$", output, re.MULTILINE)), default=0)


def trace(problem, lang, size, work, log):
    spec = run.PROBLEMS[problem]
    args = spec["bench"][size]
    cmd, env = run.build(lang, problem, spec, work / f"{problem}-{lang}")
    timeline = work / f"{problem}-{lang}.timeline"
    env = dict(env or os.environ, **TRACE_ENV, HL_GC_TIMELINE=str(timeline))
    started = time.perf_counter()
    result = subprocess.run([*cmd, *args.split()], env=env, capture_output=True, text=True, errors="replace")
    seconds = time.perf_counter() - started
    events = timeline.read_text(errors="replace") if timeline.is_file() else ""
    log.write(f"==== {problem} {lang} {args} (exit {result.returncode}) ====\n"
              f"---- stdout ----\n{result.stdout}\n---- stderr ----\n{result.stderr}\n---- timeline ----\n{events}\n")
    if result.returncode:
        raise RuntimeError(f"exit status {result.returncode}")
    pauses = pauses_ms(events)
    return [problem, run.TITLES[lang], args, f"{seconds:.2f}", str(major_collections(result.stdout)),
            str(len(pauses)), f"{sum(pauses):.1f}", f"{max(pauses, default=0):.2f}"]


def main():
    ap = argparse.ArgumentParser(description=__doc__.partition("\n")[0])
    ap.add_argument("--size", type=int, default=0, choices=[0, 1])
    ap.add_argument("--log", type=Path, default=run.ROOT / "out" / "gc-trace.log")
    a = ap.parse_args()
    a.log.parent.mkdir(parents=True, exist_ok=True)
    header = ["Problem", "Target", "Input", "Wall s", "Major GCs", "Pauses", "Total pause ms", "Max pause ms"]
    print("### GC trace (one instrumented run each)\n")
    print("| " + " | ".join(header) + " |\n|---|---|" + "---:|" * (len(header) - 2))
    failed = []
    with tempfile.TemporaryDirectory(prefix="gc-trace-") as tmp, a.log.open("w") as log:
        for problem in PROBLEMS:
            for lang in LANGS:
                try:
                    print("| " + " | ".join(trace(problem, lang, a.size, Path(tmp), log)) + " |", flush=True)
                except (run.Skip, RuntimeError, OSError) as e:
                    log.write(f"==== {problem} {lang} failed ====\n{getattr(e, 'output', e)}\n")
                    failed.append(f"{problem}/{lang}")
    if failed:
        print(f"\nFailed: {', '.join(failed)} (see {a.log.name})")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
