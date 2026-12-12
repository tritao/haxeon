#!/usr/bin/env python3
"""Compare field representations in fresh, CPU-pinned Linux processes."""
import argparse
import json
import os
from pathlib import Path
import platform
import statistics
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
LAYOUTS = {"native": [], "offset": ["-DSHIFT=0"], "scaled": ["-DSHIFT=3"]}
PHASES = ["build", "visit", "trace", "native_call", "chase"]


def run(binary, depth, cpu, rss_file):
    result = subprocess.run(["taskset", "-c", str(cpu), "/usr/bin/time", "-o", rss_file,
                             "-f", "%M", binary, str(depth)], stdout=subprocess.PIPE,
                            text=True, check=True)
    count, width, reserve, *times = map(int, result.stdout.split())
    if count != (2 << depth) - 1 or len(times) != len(PHASES):
        raise ValueError(f"unexpected probe output {result.stdout!r}")
    return dict(nodes=count, node_bytes=width, reserved_bytes=reserve,
                peak_mib=int(rss_file.read_text()) / 1024, ns=dict(zip(PHASES, times)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--depth", type=int, default=19, choices=range(1, 25))
    parser.add_argument("--runs", type=int, default=9)
    parser.add_argument("--cpu", type=int, default=min(os.sched_getaffinity(0)))
    parser.add_argument("--cc", default=os.environ.get("CC", "cc"))
    parser.add_argument("--sanitize", action="store_true")
    parser.add_argument("--json", type=Path, default=HERE.parents[1] / "out/pointer-compression.json")
    args = parser.parse_args()
    if args.runs < 1 or args.cpu not in os.sched_getaffinity(0):
        parser.error("choose a positive run count and an available CPU")
    flags = ["-std=c11", "-Wall", "-Wextra", "-Werror", "-fno-lto", "-O2"]
    if args.sanitize:
        flags.extend(["-fsanitize=address,undefined", "-fno-sanitize-recover=all", "-fno-omit-frame-pointer"])
    model = next((line.split(":", 1)[1].strip() for line in Path("/proc/cpuinfo").read_text().splitlines()
                  if line.startswith("model name")), platform.machine())
    results = {}
    report = dict(machine=model, system=platform.platform(), cpu=args.cpu, depth=args.depth, runs=args.runs,
                  compiler=subprocess.check_output([args.cc, "--version"], text=True).splitlines()[0],
                  flags=flags, load_before=os.getloadavg()[0], results=results)
    print("shape layout bytes peak_MiB", *[p + "_ms" for p in PHASES], flush=True)
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        for shape, defines in [("binary", []), ("merkle", ["-DMERKLE"])]:
            samples = results[shape] = {key: [] for key in LAYOUTS}
            for key, layout in LAYOUTS.items():
                subprocess.run([args.cc, *flags, *defines, *layout, HERE / "probe.c",
                                HERE / "native.c", "-o", work / key], check=True)
            keys = list(samples)
            for i in range(-1, args.runs):
                start = i % len(keys)
                for key in keys[start:] + keys[:start]:
                    row = run(work / key, args.depth, args.cpu, work / "rss")
                    if i >= 0:
                        samples[key].append(row)
            for key, rows in samples.items():
                medians = [statistics.median(r["ns"][p] for r in rows) / 1e6 for p in PHASES]
                print(shape, key, rows[0]["node_bytes"], round(max(r["peak_mib"] for r in rows), 2),
                      *[round(t, 3) for t in medians], flush=True)
    report["load_after"] = os.getloadavg()[0]
    args.json.parent.mkdir(parents=True, exist_ok=True)
    args.json.write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    main()
