"""Render a full runtime benchmark job and reject missing measurements."""
import json
import sys
from pathlib import Path

from run import ALIASES, BASELINE_LANGS, GROUPS, LANGS, PROBLEMS, STARTUP, TITLES, canonical, footprint_tables


def report(data):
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
    print(f"\n{data['runs']} samples per target{startup}, size {data['size']}, CPU {data['pinned_cpu']}. "
          f"Load went from {data['load_before']:.2f} to {data['load_after']:.2f} on {data['cpus']} CPUs.")
    errors = []
    if data["pinned_cpu"] is None:
        errors.append("CPU pinning unavailable")
    for problem in requested:
        runs = data["startup_runs"] if problem == STARTUP else data["runs"]
        for label in labels:
            row = rows.get((problem, label), {})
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

    def table(title, group, format_cell):
        print(f"\n### {title}\n")
        print("| Problem |", " | ".join(TITLES[lang] for lang in group), "|")
        print("|---|" + "---:|" * len(group))
        for p in problems:
            cells = [format_cell(rows[p, lang], rows[p, group[0]]) for lang in group]
            print("|", p, "|", " | ".join(cells), "|")

    if problems:
        print("\nMedian milliseconds, with the time relative to the first column in parentheses. Lower is faster.")
        for title, group in groups:
            table(title, group, lambda r, first: f"{1000*r['median']:.2f} ({r['median']/first['median']:.2f}×)")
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
        for title, group in groups:
            table(f"Peak RSS (MiB): {title}", group, lambda r, _: f"{r['rss_mib']:.1f}")
        for title, group in groups:
            table(f"Median absolute deviation (% of median): {title}", group, lambda r, _: f"{100*r['mad']/r['median']:.1f}%")
    if any("build_s" in row for row in data["results"]):
        print(footprint_tables(data["results"]))
    return 0


if __name__ == "__main__":
    sys.exit(report(json.loads(Path(sys.argv[1]).read_text())))
