#!/usr/bin/env python3
"""Turns one run's out/http-server.json into the data file the website's benchmarks page renders
(site/src/data/http-server.json): each target's medians for each workload, what failed or was skipped with a short reason,
and the machine, date, load, settings and versions.

  ./benchmarks/http-server/to-site.py --label "GitHub ubuntu-24.04 runner" --url RUN_PAGE
  ./benchmarks/http-server/to-site.py RUN --label "Intel Core i5-13600K desktop" --note "A preliminary local run."
  ./benchmarks/http-server/to-site.py RUN --label "..." --reason "zig@sse_mixed=a watcher got no event"

Publish only a real run, and label it with the machine it ran on.
"""
import argparse, json, re
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
LOAD = ("plaintext", "json", "sse_mixed")
# The idle connections `sse_mixed` opens (driver.cpp's SSE argument, from run.py).
WATCHERS = 500


def metrics(workload, entry):
    """The page's numbers of one target's workload: the medians over its rounds."""
    median, rounds = entry["median"], entry["rounds"]
    if workload in LOAD:
        row = dict(rps=round(median["rps"]), rps_min=round(min(r["rps"] for r in rounds)),
                   rps_max=round(max(r["rps"] for r in rounds)), p50_ms=round(median["p50_us"] / 1000, 3),
                   p99_ms=round(median["p99_us"] / 1000, 3), cpu_us=round(median["cpu_us_per_request"], 2),
                   rss_mib=round(median["rss_live_kib"] / 1024, 1))
        if workload == "sse_mixed":
            row["sse_kib"] = round((median["rss_watchers_kib"] - median["rss_before_kib"]) / WATCHERS, 1)
        return row
    row = dict(rss_mib=round(median["peak_kib"] / 1024, 1))
    if workload == "upload":
        return dict(mib_s=round(median["mib_per_second"]), **row)
    return dict(mib_s=round(median["full_mib_per_second"]), range_mib_s=round(median["range_mib_per_second"]), **row)


def reason(entry, workload, detail, given):
    """The page's short reason: the one given for it, or the first error line of the run's."""
    key = f"{entry}@{workload}" if workload else entry
    if key in given:
        return given[key]
    lines = [line.strip() for line in detail.splitlines() if line.strip()]
    found = next((line for line in lines if re.search(r"error", line, re.I)), lines[0] if lines else "failed")
    # Drop the runner's paths.
    return re.sub(r"(?<![\w.])/\S*/", "", found)[:200]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("run", nargs="?", default=str(ROOT / "out" / "http-server.json"))
    ap.add_argument("--label", required=True, help="the machine, as the page names it")
    ap.add_argument("--note", help="a caveat the page shows above the results, such as a run on a loaded machine")
    ap.add_argument("--url", help="where the run can be seen, such as its CI run's page")
    ap.add_argument("--date", help="the day the run is dated, instead of the one it recorded")
    ap.add_argument("--reason", action="append", default=[], metavar="TARGET[@WORKLOAD]=TEXT",
                    help="the reason the page gives for something failed or skipped, instead of the run's")
    ap.add_argument("--out", default=str(ROOT / "site" / "src" / "data" / "http-server.json"))
    a = ap.parse_args()
    run = json.loads(Path(a.run).read_text())
    given = dict(item.split("=", 1) for item in a.reason)
    rows, failed = [], []
    for workload, targets in run["workloads"].items():
        for name, entry in targets.items():
            failures = entry.get("failures", [])
            if "median" in entry:
                rows.append(dict(workload=workload, entry=name, rounds=len(entry["rounds"]), failed_rounds=len(failures),
                                 **metrics(workload, entry)))
            if failures:
                failed.append(dict(entry=name, workload=workload, reason=reason(name, workload, failures[0], given)))
    failed += [dict(entry=name, workload=None, reason=reason(name, None, detail, given))
               for name, detail in run["failed"].items()]
    skipped = [dict(entry=name, reason=reason(name, None, detail, given)) for name, detail in run["skipped"].items()]
    data = dict(label=a.label, note=a.note, url=a.url, date=a.date or run["date"], machine=run["machine"],
                load=[run["load_start"], run.get("load_end")], settings=run["settings"], versions=run["versions"],
                workloads=list(run["workloads"]), targets=run["targets"], rows=rows, failed=failed, skipped=skipped)
    Path(a.out).parent.mkdir(parents=True, exist_ok=True)
    Path(a.out).write_text(json.dumps(data, indent=2) + "\n")
    print(f"wrote {a.out}: {len(rows)} rows, {len(failed)} failed, {len(skipped)} skipped")


if __name__ == "__main__":
    main()
