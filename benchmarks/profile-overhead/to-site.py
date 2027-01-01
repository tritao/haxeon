#!/usr/bin/env python3
"""Turns one run's out/profile-overhead.json into the data file for the website (site/src/data/profile-overhead.json):
each target's medians for each profiling mode, what is unsupported, failed or was skipped with a short reason, and the
machine, date, load, workload, versions and profiler flags. The individual samples are left out.

  ./benchmarks/profile-overhead/to-site.py --label "GitHub ubuntu-24.04 runner" --url RUN_PAGE
  ./benchmarks/profile-overhead/to-site.py RUN --label "Intel Core i5-13600K desktop" --note "A preliminary local run."
  ./benchmarks/profile-overhead/to-site.py RUN --label "..." --reason "rust@cpu=perf found no samples"

Publish only a real run, and label it with the machine it ran on.
"""
import argparse, json, re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def reason(target, mode, detail, given):
    """The page's short reason: the one given for it, or the first error line of the run's."""
    key = f"{target}@{mode}" if mode else target
    if key in given:
        return given[key]
    lines = [line.strip() for line in detail.splitlines() if line.strip()]
    found = next((line for line in lines if re.search(r"error|invalid", line, re.I)), lines[0] if lines else "failed")
    # Drop the runner's paths.
    return re.sub(r"(?<![\w.])/\S*/", "", found)[:200]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("run", nargs="?", default=str(ROOT / "out" / "profile-overhead.json"))
    ap.add_argument("--label", required=True, help="the machine, as the page names it")
    ap.add_argument("--note", help="a caveat the page shows above the results, such as a run on a loaded machine")
    ap.add_argument("--url", help="where the run can be seen, such as its CI run's page")
    ap.add_argument("--date", help="the day the run is dated, instead of the one it recorded")
    ap.add_argument("--reason", action="append", default=[], metavar="TARGET[@MODE]=TEXT",
                    help="the reason the page gives for something failed or skipped, instead of the run's")
    ap.add_argument("--out", default=str(ROOT / "site" / "src" / "data" / "profile-overhead.json"))
    a = ap.parse_args()
    run = json.loads(Path(a.run).read_text())
    if not run["rows"]:
        ap.error("the run measured nothing")
    given = dict(item.split("=", 1) for item in a.reason)
    failed = [dict(entry, reason=reason(entry["target"], entry["mode"], entry["reason"], given))
              for entry in run["failed"]]
    skipped = [dict(target=name, reason=reason(name, None, detail, given)) for name, detail in run["skipped"].items()]
    data = dict(label=a.label, note=a.note, url=a.url, date=a.date or run["date"], machine=run["machine"],
                load=[run["load_start"], run["load_end"]], settings=run["settings"], workload=run["workload"],
                versions=run["versions"], profilers=run["profilers"], targets=run["targets"], modes=run["modes"],
                rows=run["rows"], unsupported=run["unsupported"], failed=failed, skipped=skipped)
    Path(a.out).parent.mkdir(parents=True, exist_ok=True)
    Path(a.out).write_text(json.dumps(data, indent=2) + "\n")
    print(f"wrote {a.out}: {len(data['rows'])} rows, {len(failed)} failed, {len(skipped)} skipped")


if __name__ == "__main__":
    main()
