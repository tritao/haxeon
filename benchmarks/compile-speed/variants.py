#!/usr/bin/env python3
"""Where Haxeon's compile time goes compared with stock Haxe: builds variants of the Haxe benchmark program with one
feature at a time replaced by plain code (same checksum), or with several units per module, and times Haxeon and
stock Haxe on each the way run.py does. Haxeon's own phase timings (`--timings`) are reported next to each variant.

  ./benchmarks/compile-speed/variants.py                    # 1000 units, every variant, 2 runs
  ./benchmarks/compile-speed/variants.py --units 500 --variants full,plain
"""
import argparse, json, re, shutil, statistics, sys, tempfile
from pathlib import Path

import gen
import run

VARIANTS = {"full": ((), 1)}
VARIANTS.update({f"-{f}": ((f,), 1) for f in gen.FEATURES})
VARIANTS["plain"] = (tuple(gen.FEATURES), 1)
VARIANTS["full/10"] = ((), 10)
VARIANTS["full/50"] = ((), 50)
VARIANTS["plain/50"] = (tuple(gen.FEATURES), 50)

PHASES = ["frontend", "typing/lowering", "ir-assembly", "incremental-backend", "output-backend"]


def phases(log):
    text = log.read_text(errors="replace")
    out = {}
    line = next((l for l in text.splitlines() if l.startswith("compiler phases")), "")
    # Top-level phases only: drop the parenthesised breakdowns first.
    flat = line
    while "(" in flat:
        flat = re.sub(r"\([^()]*\)", "", flat)
    for name in PHASES:
        m = re.search(rf"(?<![\w-]){re.escape(name)}=([0-9.]+)", flat)
        if m:
            out[name] = float(m.group(1)) / 1000
    m = re.search(r"worker allocations: bytes=([0-9.eE+-]+)", text)
    if m:
        out["alloc_gb"] = float(m.group(1)) / 1e9
    m = re.search(r"compiler: ([0-9]+) ms", text)
    if m:
        out["compiler"] = int(m.group(1)) / 1000
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--units", type=int, default=1000)
    ap.add_argument("--variants", default=",".join(VARIANTS))
    ap.add_argument("--runs", type=int, default=2)
    ap.add_argument("--warmup", type=int, default=1)
    ap.add_argument("--json", default=str(run.ROOT / "out" / "compile-speed-variants.json"))
    a = ap.parse_args()
    entries = [run.Haxeon(), run.Haxe("hl", "build")]
    work_root = Path(tempfile.mkdtemp(prefix="compile-variants-"))
    results = []
    print(f"{a.units} units, load {run.os.getloadavg()[0]:.1f}")
    head = "".join(f"{p.split('/')[0][:9]:>10}" for p in PHASES)
    print(f"{'variant':10}{'lines':>7}{'haxeon s':>10}{'haxe s':>8}{'ratio':>7}{'compiler':>9}{'hxn MiB':>9}{'haxe MiB':>9}"
          f"{'alloc GB':>9}{head}")
    try:
        for name in a.variants.split(","):
            without, per_file = VARIANTS[name]
            src = work_root / "gen"
            lines = gen.generate(a.units, src, ["haxe"], without, per_file)["haxe"]
            want = str(gen.expected(a.units))
            row = dict(variant=name, without=list(without), units_per_file=per_file, lines=lines)
            for entry in entries:
                work = work_root / entry.name
                shutil.rmtree(work, ignore_errors=True)
                shutil.copytree(src / "haxe", work)
                entry.setup(work)
                samples = []
                for i in range(a.warmup + a.runs):
                    entry.clean(work)
                    sample = run.measure(entry.command(work), work, entry.env(work), 1800)
                    if isinstance(entry, run.Haxeon):
                        sample.update(phases(work / ".bench-log"))
                    if i >= a.warmup:
                        samples.append(sample)
                run.verify(entry, work, want)
                row[entry.name] = {k: statistics.median(s[k] for s in samples) for k in samples[0]}
            hx, st = row["haxeon"], row["haxe-hl"]
            cols = "".join(f"{hx.get(p, float('nan')):>10.2f}" for p in PHASES)
            print(f"{name:10}{lines:>7}{hx['wall']:>10.2f}{st['wall']:>8.2f}{hx['wall'] / st['wall']:>7.1f}{hx.get('compiler', 0):>9.2f}"
                  f"{hx['peak_anon_mib']:>9.0f}{st['peak_anon_mib']:>9.0f}{hx.get('alloc_gb', 0):>9.2f}{cols}", flush=True)
            results.append(row)
    finally:
        Path(a.json).parent.mkdir(parents=True, exist_ok=True)
        Path(a.json).write_text(json.dumps(dict(units=a.units, runs=a.runs, results=results), indent=2) + "\n")
        shutil.rmtree(work_root, ignore_errors=True)
    print(f"\nwrote {a.json}")


if __name__ == "__main__":
    main()
