"""Render a full runtime benchmark job and reject missing measurements."""
import json
import sys
from pathlib import Path

from run import LANGS, PROBLEMS


def report(data):
    labels = LANGS.copy()
    baseline = data.get("baseline")
    if baseline:
        labels += ["base-haxeon", "base-haxeon-aot"]
    rows = {(r["problem"], r["lang"]): r for r in data["results"]}
    print("## Runtime speed")
    for title, build in [("Candidate", data), ("Baseline", baseline)]:
        if build:
            print(f"\n{title} `{build['revision']}` with HashLink `{build['vm_revision']}`")
    print(f"\n{data['runs']} samples per target, size {data['size']}, CPU {data['pinned_cpu']}. "
          f"Load went from {data['load_before']:.2f} to {data['load_after']:.2f} on {data['cpus']} CPUs.")
    errors = []
    if data["pinned_cpu"] is None:
        errors.append("CPU pinning unavailable")
    for problem in PROBLEMS:
        for label in labels:
            row = rows.get((problem, label), {})
            if row.get("status") != "ok" or len(row.get("times", [])) != data["runs"]:
                errors.append(f"{problem}/{label} {row.get('status', 'missing or incomplete')}")
    if errors:
        print("\n### Incomplete run\n")
        for error in errors:
            print("-", error)
        return 1

    def table(title, format_cell):
        print(f"\n### {title}\n")
        print("| Problem | Haxeon JIT | Haxeon AOT | Haxe/HL | C# | Dart AOT |")
        print("|---|---:|---:|---:|---:|---:|")
        for p in PROBLEMS:
            cells = [format_cell(rows[p, lang], rows[p, "haxeon"]) for lang in LANGS]
            print("|", p, "|", " | ".join(cells), "|")

    table("Median time (ms)", lambda r, _: f"{1000*r['median']:.2f}")
    table("Time relative to Haxeon JIT (lower is faster)", lambda r, jit: f"{r['median']/jit['median']:.2f}×")
    if baseline:
        print("\n### Change in median time\n")
        print("Negative values are faster. Changes of at least 5% are highlighted for review.\n")
        print("| Problem | Backend | Baseline ms | Candidate ms | Change |")
        print("|---|---|---:|---:|---:|")
        for p in PROBLEMS:
            for lang, name in [("haxeon", "JIT"), ("haxeon-aot", "AOT")]:
                old = rows[p, "base-" + lang]["median"]
                new = rows[p, lang]["median"]
                delta = (new / old - 1) * 100
                change = f"{delta:+.1f}%"
                if abs(delta) >= 5:
                    change = f"**{change}**"
                print(f"| {p} | {name} | {old*1000:.2f} | {new*1000:.2f} | {change} |")
    table("Peak RSS (MiB)", lambda r, _: f"{r['rss_mib']:.1f}")
    table("Median absolute deviation (% of median)", lambda r, _: f"{100*r['mad']/r['median']:.1f}%")
    return 0


if __name__ == "__main__":
    sys.exit(report(json.loads(Path(sys.argv[1]).read_text())))
