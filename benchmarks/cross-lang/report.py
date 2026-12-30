"""Render a full runtime benchmark job and reject missing measurements."""
import argparse
import json
import sys
from pathlib import Path

from run import (ALIASES, BASELINE_LANGS, GROUPS, LANGS, PROBLEMS, STARTUP, TITLES,
                 canonical, footprint_tables, is_haxeon_target)


def supports_cpu_pinning(system):
    """Linux runners pin timed runs with taskset; macOS and Windows have no taskset."""
    return not str(system or "").startswith(("macOS", "Darwin", "Windows"))


def report(data, allow_skip=False, allow_unpinned=False):
    # A file from before the targets were split has the old names.
    langs = canonical(data.get("langs", LANGS))
    groups = [(title, [lang for lang in group if lang in langs]) for title, group in GROUPS]
    groups = [(title, group) for title, group in groups if group]
    # Files from before `hello` do not name their problems.
    requested = data.get("problems", [p for p in PROBLEMS if p != STARTUP])
    problems = [p for p in PROBLEMS if p in requested and p != STARTUP]
    baseline = data.get("baseline")
    compared = [lang for lang in BASELINE_LANGS if lang in langs] if baseline else []
    labels = langs + ["base-" + lang for lang in compared]
    rows = {(r["problem"], ALIASES.get(r["lang"], r["lang"])): r for r in data["results"]}
    print("## Runtime speed")
    for title, build in [("Candidate", data), ("Baseline", baseline)]:
        if build:
            print(f"\n{title} `{build['revision']}` with HashLink `{build['vm_revision']}`")
    startup = f" ({data['startup_runs']} for `{STARTUP}`)" if STARTUP in requested else ""
    pin = f"CPU {data['pinned_cpu']}" if data["pinned_cpu"] is not None else "unpinned"
    print(f"\n{data['runs']} samples per target{startup}, size {data['size']}, {pin}. "
          f"Load went from {data['load_before']:.2f} to {data['load_after']:.2f} on {data['cpus']} CPUs.")
    errors = []
    skipped = []
    if data["pinned_cpu"] is None and not allow_unpinned and supports_cpu_pinning(data.get("system")):
        errors.append("CPU pinning unavailable")
    for problem in requested:
        runs = data["startup_runs"] if problem == STARTUP else data["runs"]
        for label in labels:
            row = rows.get((problem, label), {})
            if allow_skip and row.get("status") == "skip" and not is_haxeon_target(label):
                if label not in skipped:
                    skipped.append(label)
                continue
            if row.get("status") != "ok" or len(row.get("times", [])) != runs:
                reason = row.get("status", "missing or incomplete")
                if row.get("detail"):
                    reason += ": " + row["detail"].partition("\n")[0]
                errors.append(f"{problem}/{label} {reason}")
    if errors:
        print("\n### Incomplete run\n")
        for error in errors:
            print("-", error)
        return 1

    active_groups = [
        (title, [lang for lang in group if any(rows.get((p, lang), {}).get("status") == "ok" for p in problems)])
        for title, group in groups
    ]
    active_groups = [(title, group) for title, group in active_groups if group]

    def table(title, group, format_cell):
        print(f"\n### {title}\n")
        print("| Problem |", " | ".join(TITLES[lang] for lang in group), "|")
        print("|---|" + "---:|" * len(group))
        for p in problems:
            first = rows.get((p, group[0]))
            if first and first.get("status") != "ok":
                first = None
            cells = [
                format_cell(rows[p, lang], first) if rows.get((p, lang), {}).get("status") == "ok" else "–"
                for lang in group
            ]
            print("|", p, "|", " | ".join(cells), "|")

    def format_median(r, first):
        ms = f"{1000 * r['median']:.2f}"
        return f"{ms} ({r['median'] / first['median']:.2f}×)" if first else ms

    if problems:
        print("\nMedian milliseconds, with the time relative to the first column in parentheses. Lower is faster.")
        for title, group in active_groups:
            table(title, group, format_median)
        if compared:
            print("\n### Change in median time\n")
            print("Negative values are faster. Changes of at least 5% are highlighted for review.\n")
            print("| Problem | Target | Baseline ms | Candidate ms | Change |")
            print("|---|---|---:|---:|---:|")
            for p in problems:
                for lang in compared:
                    old = rows[p, "base-" + lang]["median"]
                    new = rows[p, lang]["median"]
                    delta = (new / old - 1) * 100
                    change = f"{delta:+.1f}%"
                    if abs(delta) >= 5:
                        change = f"**{change}**"
                    print(f"| {p} | {TITLES[lang]} | {old*1000:.2f} | {new*1000:.2f} | {change} |")
        for title, group in active_groups:
            table(f"Peak RSS (MiB): {title}", group, lambda r, _: f"{r['rss_mib']:.1f}")
        for title, group in active_groups:
            table(f"Median absolute deviation (% of median): {title}", group, lambda r, _: f"{100*r['mad']/r['median']:.1f}%")
    if any("build_s" in row for row in data["results"]):
        print(footprint_tables(data["results"]))
    if skipped:
        print("\nSkipped optional targets: " + ", ".join(f"`{label}`" for label in skipped) + ".")
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("path", type=Path, help="benchmark results JSON produced by run.py")
    ap.add_argument("--allow-skip", action="store_true",
                    help="allow skipped non-Haxeon comparison targets (Haxeon targets and all failures still fail)")
    ap.add_argument("--allow-unpinned", action="store_true",
                    help="allow runs without CPU pinning even on platforms that support it")
    args = ap.parse_args(argv)
    return report(json.loads(args.path.read_text()), allow_skip=args.allow_skip, allow_unpinned=args.allow_unpinned)


if __name__ == "__main__":
    sys.exit(main())
