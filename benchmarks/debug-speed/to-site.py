#!/usr/bin/env python3
"""Turns one run's out/debug-speed.json into the data file for the website's benchmarks page
(site/src/data/debug-speed.json): each debugger's medians, the metrics it answered wrongly with a short reason, what failed
or was skipped, and the machine, date, load and versions.

  ./benchmarks/debug-speed/to-site.py --label "GitHub-hosted runner (ubuntu-24.04)" --url RUN_PAGE
  ./benchmarks/debug-speed/to-site.py RUN --label "Intel Core i5-13600K desktop" --note "A preliminary local run."
  ./benchmarks/debug-speed/to-site.py RUN --label "..." --reason "c-lldb=lldb-dap crashed"

With --torture it turns out/debug-torture.json into site/src/data/debug-torture.json: each debugger's scenario outcomes,
pass count, request accounting and notes.

  ./benchmarks/debug-speed/to-site.py --torture --label "..." --note "..."

Publish only a real run, and label it with the machine it ran on."""
import argparse, json, re
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
METRICS = ["cold_stop_ms", "step_over_ms", "step_over_p95_ms", "inspect_ms", "inspect_p95_ms", "bp_hit_ms", "bp_hit_p95_ms",
           "peak_rss_mib"]
TORTURE_SUMMARY = ["passed", "total", "sent_requests", "received_responses", "hanging_ids", "aborted_on_exit"]


def short_reason(text, limit=200):
    """The first line of a failure, without the run's directories."""
    line = (text.strip().splitlines() or [""])[0]
    line = re.sub(r"(?<![\w.])(file://)?/(tmp|home|var|Users|opt|usr)/[^\s'\":,)]*/", "", line)
    return line if len(line) <= limit else line[:limit - 1].rstrip() + "…"


def common(run, label, note, url, rows):
    used = {r["entry"] for r in rows}
    return dict(label=label, note=note, url=url, date=run["date"], machine=run["machine"],
                load=[run["load_start"], run.get("load_end")],
                versions={k: v for k, v in run["versions"].items() if k in used})


def speed_data(run, label, note=None, url=None, given=None):
    given = given or {}
    rows, failed, skipped = [], [], []
    for r in run["results"]:
        entry = r["entry"]
        if r["status"] == "skip":
            skipped.append(dict(entry=entry, reason=given.get(entry, short_reason(r["detail"]))))
        elif r["status"] == "fail":
            failed.append(dict(entry=entry, reason=given.get(entry, short_reason(r["detail"]))))
        else:
            metrics = r["metrics"]
            row = dict(entry=entry, language=r["language"], **{m: metrics[m] for m in METRICS},
                       missing={m: short_reason(reason) for m, reason in r["reasons"].items()}, notes=r["notes"])
            if "live_launch_ms" in metrics:
                row["live_launch_ms"] = metrics["live_launch_ms"]
            rows.append(row)
    rows.sort(key=lambda r: (r["step_over_ms"] is None, r["step_over_ms"] or 0, r["entry"]))
    return dict(common(run, label, note, url, rows + failed), runs=run["runs"], steps=run["steps"], bp_hits=run["bp_hits"],
                rows=rows, failed=failed, skipped=skipped)


def torture_data(run, label, note=None, url=None):
    rows = []
    for r in run["results"]:
        if r["status"] == "skip":
            continue
        scenarios = {}
        for sid, s in r["scenarios"].items():
            reason = s["errors"][0] if s["errors"] else None
            scenarios[sid] = dict(status=s["status"], **(dict(reason=short_reason(reason)) if reason else {}),
                                  **(dict(notes=s["notes"]) if s.get("notes") else {}))
        rows.append(dict(entry=r["entry"], language=r["language"], scenarios=scenarios,
                         **{k: r["summary"][k] for k in TORTURE_SUMMARY}))
    rows.sort(key=lambda r: (r["total"] - r["passed"], r["entry"]))
    return dict(common(run, label, note, url, rows), config=run["config"], rows=rows,
                skipped=[dict(entry=r["entry"], reason=short_reason(r["detail"])) for r in run["results"]
                         if r["status"] == "skip"])


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("run", nargs="?", help="default out/debug-speed.json, or out/debug-torture.json with --torture")
    ap.add_argument("--torture", action="store_true", help="convert a torture scorecard")
    ap.add_argument("--label", required=True, help="the machine, as the page names it")
    ap.add_argument("--note", help="a caveat the page shows above the results, such as a run on a loaded machine")
    ap.add_argument("--url", help="where the run can be seen, such as its CI run's page")
    ap.add_argument("--reason", action="append", default=[], metavar="ENTRY=TEXT",
                    help="the reason the page gives for a debugger that failed or was skipped, instead of the run's")
    ap.add_argument("--out", help="default site/src/data/debug-speed.json, or debug-torture.json with --torture")
    a = ap.parse_args(argv)
    name = "debug-torture.json" if a.torture else "debug-speed.json"
    a.run = a.run or str(ROOT / "out" / name)
    a.out = a.out or str(ROOT / "site" / "src" / "data" / name)
    run = json.loads(Path(a.run).read_text())
    if (run.get("mode") == "torture") != a.torture:
        ap.error(f"{a.run} is {'' if run.get('mode') == 'torture' else 'not '}a torture scorecard")
    if a.torture:
        if a.reason:
            ap.error("--reason is for the speed run")
        data = torture_data(run, a.label, a.note, a.url)
    else:
        data = speed_data(run, a.label, a.note, a.url, dict(item.split("=", 1) for item in a.reason))
    Path(a.out).parent.mkdir(parents=True, exist_ok=True)
    Path(a.out).write_text(json.dumps(data, indent=2) + "\n")
    print(f"wrote {a.out}: {len(data['rows'])} rows, {len(data.get('failed', []))} failed, {len(data['skipped'])} skipped")


if __name__ == "__main__":
    main()
