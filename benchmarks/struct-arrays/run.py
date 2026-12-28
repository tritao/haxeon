#!/usr/bin/env python3
"""Times struct arrays against their boxed and hand-flattened twins, on the JIT and ahead of time.

  benchmarks/struct-arrays/run.py [--samples 5] [--rounds 20] [--before DIR] [--json FILE] [--no-build]

--before names a directory with an earlier compiler's `main.hl` and `struct-arrays` (this program, built there), which join
the same rotation. Each sample is a process of its own, pinned to one CPU; ms is the median of a round after setup.
"""
import argparse, json, os, re, shutil, statistics, subprocess
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
CASES = ["vec3/struct", "vec3/class", "vec3/float", "bbox/struct", "bbox/class", "ui/struct", "ui/class",
         "forin/struct", "forin/class", "pairs/struct", "pairs/class", "guarded/struct", "guarded/class",
         "refs/struct", "refs/class"]


def build():
    # Compiled bytecode is `--compiler-only`'s; the second build goes on to C and leaves the bytecode there.
    for extra in (["--compiler-only"], []):
        subprocess.run([str(ROOT / "scripts/haxeon"), "build", *extra, "--build-mode", "release"], cwd=HERE, check=True,
                       stdout=subprocess.DEVNULL)


def sample(command, case, rounds, cpu, env):
    pin = ["taskset", "-c", str(cpu)] if shutil.which("taskset") else []
    run = subprocess.run(["/usr/bin/time", "-f", "%M", *pin, *command, *case.split("/"), str(rounds)], env=env,
                         capture_output=True, text=True, timeout=60, check=True)
    row = {key: float(value) for key, value in re.findall(r"(\w+)=(\S+)", run.stdout)}
    row["rssMiB"] = int(run.stderr.split()[-1]) / 1024
    return row


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--samples", type=int, default=5)
    parser.add_argument("--rounds", type=int, default=20)
    parser.add_argument("--cpu", type=int, default=max(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else 0)
    parser.add_argument("--before", type=Path)
    parser.add_argument("--json", type=Path)
    parser.add_argument("--no-build", action="store_true")
    args = parser.parse_args()
    if not args.no_build:
        build()
    vm = ROOT / "out/sdk/bin/hl"
    env = dict(os.environ, LD_LIBRARY_PATH=f"{vm.parent}:{ROOT / 'out'}")
    targets = {("aot", "now"): [HERE / "build/linux/bin/struct-arrays"], ("jit", "now"): [vm, HERE / "build/host/main.hl"]}
    if args.before:
        targets["aot", "before"] = [args.before / "struct-arrays"]
        targets["jit", "before"] = [vm, args.before / "main.hl"]
    rows = {}
    for _ in range(args.samples):
        for case in CASES:
            for target, command in targets.items():
                rows.setdefault((case, *target), []).append(sample([str(part) for part in command], case, args.rounds,
                                                                   args.cpu, env))
    for workload in dict.fromkeys(case.split("/")[0] for case in CASES):
        sums = {row["checksum"] for key, samples in rows.items() if key[0].startswith(workload + "/") for row in samples}
        if len(sums) != 1:
            raise SystemExit(f"{workload}: the layouts and targets disagree: {sums}")
    result = []
    print(f"{'case':12} {'target':6} {'build':7} {'ms':>9} {'min':>9} {'RSS MiB':>8} {'data MiB':>9} {'allocs':>7}")
    for (case, target, build_name), samples in sorted(rows.items()):
        times = [row["ms"] for row in samples]
        entry = dict(case=case, target=target, build=build_name, ms=statistics.median(times), min=min(times),
                     rssMiB=max(row["rssMiB"] for row in samples), dataMiB=samples[0]["setupBytes"] / 1048576,
                     allocations=int(samples[0]["allocations"]))
        result.append(entry)
        print(f"{case:12} {target:6} {build_name:7} {entry['ms']:9.3f} {entry['min']:9.3f} {entry['rssMiB']:8.1f} "
              f"{entry['dataMiB']:9.1f} {entry['allocations']:7d}")
    if args.json:
        args.json.write_text(json.dumps(result, indent=1) + "\n")


if __name__ == "__main__":
    main()
