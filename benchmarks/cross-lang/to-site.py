#!/usr/bin/env python3
"""Turns one run's out/cross-lang.json into the data file the website's benchmarks page renders
(site/src/data/runtime-speed.json): for each comparison group, every problem's median time, peak memory and time
relative to the group's first target; startup and program size from `hello`; each target that failed with a short reason;
and the machine, date, load, revisions and versions. Targets the run skipped (a toolchain not installed) and a
baseline checkout's are left out.

  ./benchmarks/cross-lang/to-site.py --label "Intel Core Ultra 9 285H laptop" --date 2026-12-28
  ./benchmarks/cross-lang/to-site.py out/ci/cross-lang.json --label "GitHub ubuntu-24.04 runner" --date 2026-12-28 --url RUN_PAGE

The run does not record its date, processor or toolchain versions. The Runtime speed workflow writes the last two to
runtime-host.txt, in the same artifact; it is read from beside the run unless --host names another file.

Publish only a real run, and label it with the machine it ran on.
"""
import argparse, json, re
from pathlib import Path

from run import GROUPS, ROOT, STARTUP, TITLES, canonical

# The lines of runtime-host.txt whose names or versions need picking out; of any other, the first word is the name.
HOST = [
    ("Haxe", r"Haxe (\S+)"), (".NET SDK", r"\.NET (\S+)"), ("Dart", r"Dart SDK version: (\S+)"),
    ("Go", r"go version go(\S+)"), ("Rust", r"rustc (\S+)"),
    ("C compiler", r"(cc .*)"), ("Clang", r".*clang version (\S+)"),
]


def host(path):
    """The processor and the toolchain versions in runtime-host.txt."""
    cpu, versions = None, {}
    for line in path.read_text().splitlines():
        if line.startswith("model name"):
            cpu = line.partition(":")[2].strip()
            continue
        for name, pattern in HOST:
            if found := re.fullmatch(pattern + r"(?: .*)?", line.strip()):
                versions[name] = found[1]
                break
        else:
            name, _, version = line.strip().partition(" ")
            if version:
                versions[name] = version
    return cpu, versions


def ms(seconds):
    return round(1000 * seconds, 3)


def measured(row, first):
    return dict(entry=row["lang"], median_ms=ms(row["median"]), mad_ms=ms(row["mad"]), p95_ms=ms(row["p95"]),
                rss_mib=round(row["rss_mib"], 1), ratio=round(row["median"] / first["median"], 3) if first else None)


def footprint(row):
    return dict(exe_bytes=row["exe_bytes"], shipped_bytes=row["shipped_bytes"], runtime_bytes=row.get("runtime_bytes"),
                build_s=round(row["build_s"], 3))


def convert(run, label, date, note=None, url=None, cpu=None, versions=None):
    if run["test_only"]:
        raise ValueError("a --test-only run has no timings")
    langs = canonical(run["langs"])
    rows = {(row["problem"], row["lang"]): row for row in run["results"]}
    ok = {key: row for key, row in rows.items() if row["status"] == "ok"}
    groups = []
    for (title, members), kind in zip(GROUPS, ("aot", "jit", "wasm")):
        entries = [lang for lang in members if lang in langs and
                   any(rows.get((problem, lang), {}).get("status", "skip") != "skip" for problem in run["problems"])]
        if not entries:
            continue

        def results(problem):
            # Relative to the group's first target, as the job summary's ratios are.
            first = ok.get((problem, members[0]))
            return [(ok[problem, lang], measured(ok[problem, lang], first)) for lang in entries if (problem, lang) in ok]

        problems = [dict(problem=problem, input=found[0][0]["input"], results=[result for _, result in found])
                    for problem in run["problems"] if problem != STARTUP and (found := results(problem))]
        groups.append(dict(kind=kind, title=title, entries=[dict(entry=lang, title=TITLES[lang]) for lang in entries],
                           problems=problems,
                           startup=[dict(result, **footprint(row)) for row, result in results(STARTUP)]))
    failed = [dict(entry=row["lang"], problem=row["problem"],
                   reason=(row.get("detail") or row["status"]).strip().partition("\n")[0])
              for row in run["results"] if row["status"] in ("fail", "build-fail") and row["lang"] in TITLES]
    return dict(label=label, note=note, url=url, date=date, revision=run["revision"], vm_revision=run["vm_revision"],
                machine=dict(cpu=cpu, cores=run["cpus"], system=run["system"]), pinned_cpu=run["pinned_cpu"],
                load=[run["load_before"], run["load_after"]], runs=run["runs"], startup_runs=run["startup_runs"],
                versions=versions or {}, groups=groups, failed=failed)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("run", nargs="?", type=Path, default=ROOT / "out" / "cross-lang.json")
    ap.add_argument("--label", required=True, help="the machine, as the page names it")
    ap.add_argument("--date", required=True, help="the day of the run, YYYY-MM-DD")
    ap.add_argument("--host", type=Path, help="processor and versions (default: runtime-host.txt beside the run)")
    ap.add_argument("--note", help="a caveat the page shows above the results, such as a run on a loaded machine")
    ap.add_argument("--url", help="where the run can be seen, such as its CI run's page")
    ap.add_argument("--out", type=Path, default=ROOT / "site" / "src" / "data" / "runtime-speed.json")
    a = ap.parse_args()
    path = a.host or a.run.with_name("runtime-host.txt")
    if a.host and not path.is_file():
        ap.error(f"no such file: {path}")
    cpu, versions = host(path) if path.is_file() else (None, {})
    try:
        data = convert(json.loads(a.run.read_text()), a.label, a.date, a.note, a.url, cpu, versions)
    except ValueError as e:
        ap.error(str(e))
    a.out.parent.mkdir(parents=True, exist_ok=True)
    a.out.write_text(json.dumps(data, indent=2) + "\n")
    print(f"wrote {a.out}: {sum(len(g['entries']) for g in data['groups'])} targets, "
          f"{len({p['problem'] for g in data['groups'] for p in g['problems']})} problems, {len(data['failed'])} failed")


if __name__ == "__main__":
    main()
