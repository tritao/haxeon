#!/usr/bin/env python3
"""Compare GC policies on Linux. See README.md for workload definitions and measurement limits."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import statistics
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE.parent / "compile-speed"))
import gen

CASES = ("transient", "persistent", "mixed", "requests", "frames", "compiler")


def expected(case):
    # Every complete 256-cell cycle contains the same values in a different order.
    cycle = sum(range(256))
    total = 0
    for i in range(4096):
        total = (total + 16 * cycle) % 1000000007
        if case == "requests" and i >= 256:
            total += cycle
    retained = {"persistent": 2048, "mixed": 4096, "requests": 256, "frames": 256}
    return total + retained.get(case, 0) * cycle


def pauses(path):
    frequency, start, samples = None, None, []
    for line in path.read_text().splitlines():
        if line.startswith("# hashlink gc timeline"):
            frequency = int(line.split("frequency=")[1])
        elif line.startswith("S "):
            if start is not None:
                raise ValueError("nested stop in GC timeline")
            start = int(line.split()[1])
        elif line.startswith("s "):
            end = int(line.split()[1])
            if not frequency or start is None or end < start:
                raise ValueError("invalid GC timeline")
            samples.append((end - start) * 1000 / frequency)
            start = None
    if not frequency or start is not None:
        raise ValueError("incomplete GC timeline")
    return samples


def command(args, env):
    proc = subprocess.run(args, cwd=ROOT, env=env, text=True, capture_output=True, timeout=300)
    if proc.returncode or "young collections are off:" in proc.stderr:
        raise RuntimeError(f"{args} exited {proc.returncode}\n{proc.stderr[-1500:]}")
    return proc.stdout.strip()


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def young_stages(lines):
    """Sum young-only stage durations across the process, excluding full marks."""
    totals = {}
    for line in lines:
        if line.startswith("GC-YOUNG-STAGES,"):
            for field in line.split(",")[1:]:
                key, value = field.split("=")
                if key.endswith("_ms"):
                    totals[key] = totals.get(key, 0.0) + float(value)
    return totals


def measure(vm, compiler, case, settings, tmp, cpu, env, units):
    timeline, report, log = (tmp / name for name in ("timeline", "time", "young"))
    for path in (timeline, report, log):
        path.unlink(missing_ok=True)
    child = dict(env, **settings, HL_GC_TIMELINE=str(timeline))
    if "HL_GC_YOUNG" in settings:
        child["HL_GC_YOUNG_LOG"] = str(log)
    if case == "compiler":
        artifact = tmp / "app.hl"
        artifact.unlink(missing_ok=True)
        args = [compiler, f"--output={artifact}", "--entry=Main", f"--root={tmp}/src",
                "--root=stdlib", tmp / "src/Main.hx"]
    else:
        args = [tmp / "work.hl", case]
    out = command(["/usr/bin/time", "-o", report, "-f", "%e %U %S %M %R",
                   "taskset", "-c", str(cpu), vm, *args], child)
    wall, user, system, rss, faults = map(float, report.read_text().split())
    if case == "compiler":
        out = command([vm, artifact], env)  # outside the compile timer
        want = gen.expected(units)
    else:
        want = expected(case)
    if out != str(want):
        raise ValueError(f"{case}: got {out!r}, expected {want}")
    stops = pauses(timeline)
    lines = log.read_text().splitlines() if log.exists() else []
    young = sum(line.startswith("GC-YOUNG,") and ",full=0," in line for line in lines)
    limits = [int(line.split("limit=")[1]) for line in lines if line.startswith("GC-YOUNG-PACING,")]
    age = [dict(pair.split("=") for pair in line.split(",")[1:])
           for line in lines if line.startswith("GC-YOUNG-AGE,")]
    if "HL_GC_YOUNG_AGE" in settings and len(age) != young:
        raise ValueError("VM did not report delayed promotion")
    if "HL_GC_YOUNG" in settings and not any(line.startswith("GC-YOUNG,") for line in lines):
        raise ValueError("no young collector log")
    if case != "compiler" and "HL_GC_YOUNG" in settings and not young:
        raise ValueError("no young collections")
    if case == "transient" and "HL_GC_YOUNG_TARGET_PCT" in settings and not limits:
        raise ValueError("VM did not report adaptive pacing")
    return dict(wall_s=wall, cpu_s=user + system, rss_mib=rss / 1024, minor_faults=int(faults),
                young=young, stops=len(stops), total_pause_ms=sum(stops), worst_pause_ms=max(stops, default=0),
                pauses_ms=stops, young_stages=young_stages(lines), limits=limits, checksum=want,
                age=[{k: int(v) for k, v in entry.items()} for entry in age])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--cpu", type=int, default=min(os.sched_getaffinity(0)))
    parser.add_argument("--units", type=int, default=300)
    parser.add_argument("--vm", type=Path, default=ROOT / "out/sdk/bin/hl")
    parser.add_argument("--baseline-vm", type=Path, help="another VM to compare")
    parser.add_argument("--baseline-mode", choices=("young", "age-two"), help="policy for --baseline-vm (default young)")
    parser.add_argument("--verify", action="store_true", help="check young collections against full marks before timing")
    parser.add_argument("--compiler", type=Path, help="compiler bytecode, otherwise use the checkout's development tool")
    parser.add_argument("--json", type=Path, default=ROOT / "out/gc.json")
    args = parser.parse_args()
    if args.baseline_mode and not args.baseline_vm:
        parser.error("--baseline-mode requires --baseline-vm")
    if args.runs < 1 or args.units < 1 or args.cpu not in os.sched_getaffinity(0):
        parser.error("runs and units must be positive, cpu must be allowed")
    env = {k: v for k, v in os.environ.items() if not k.startswith(("HL_GC_", "HAXEON_GC_"))}
    compiler = (args.compiler or Path(command(["scripts/haxeon", "dev", "tool-path",
                                               "compiler.driver.HaxeonCompiler"], env))).resolve()
    vm = args.vm.resolve()
    young = {"HL_GC_YOUNG": "1"}
    modes = {"default": (vm, {}), "young": (vm, young),
             "age-two": (vm, dict(young, HL_GC_YOUNG_AGE="2")),
             "adaptive": (vm, dict(young, HL_GC_YOUNG_TARGET_PCT="10"))}
    if args.baseline_vm:
        policy = args.baseline_mode or "young"
        modes[f"previous-{policy}"] = (args.baseline_vm.resolve(), modes[policy][1])
    results = dict(system=platform.platform(), cpu=args.cpu, runs=args.runs, units=args.units, verify=args.verify,
                   compiler_sha256=digest(compiler), load_before=os.getloadavg()[0], cases={},
                   modes={k: dict(vm_sha256=digest(v), env=e) for k, (v, e) in modes.items()})
    print("workload     mode             wall s   CPU s  MiB   faults   pause ms   worst ms")
    with tempfile.TemporaryDirectory(prefix="gc-bench-") as directory:
        tmp = Path(directory)
        command([vm, compiler, f"--output={tmp}/work.hl", "--entry=Workloads",
                 "--root=benchmarks/gc", "--root=stdlib", "benchmarks/gc/Workloads.hx"], env)
        results["workload_sha256"] = digest(tmp / "work.hl")
        gen.gen_haxe(args.units, tmp)
        for case in CASES:
            rows = results["cases"][case] = {key: [] for key in modes}
            keys = list(modes)
            if args.verify:
                for executable, settings in modes.values():
                    if "HL_GC_YOUNG" in settings:
                        measure(executable, compiler, case, dict(settings, HL_GC_YOUNG_VERIFY="2"),
                                tmp, args.cpu, env, args.units)
            for i in range(-1, args.runs):
                offset = i % len(keys)
                for key in keys[offset:] + keys[:offset]:
                    executable, settings = modes[key]
                    row = measure(executable, compiler, case, settings, tmp, args.cpu, env, args.units)
                    if i >= 0:
                        rows[key].append(row)
            for key, samples in rows.items():
                def med(field):
                    return statistics.median(x[field] for x in samples)
                print(f"{case:12} {key:16} {med('wall_s'):6.2f} {med('cpu_s'):7.2f}"
                      f" {max(x['rss_mib'] for x in samples):5.1f} {med('minor_faults'):8.0f}"
                      f" {med('total_pause_ms'):10.2f} {med('worst_pause_ms'):10.2f}", flush=True)
    results["load_after"] = os.getloadavg()[0]
    args.json.parent.mkdir(parents=True, exist_ok=True)
    args.json.write_text(json.dumps(results, indent=2) + "\n")


if __name__ == "__main__":
    main()
