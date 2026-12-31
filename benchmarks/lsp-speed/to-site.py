#!/usr/bin/env python3
"""Turns one run's out/lsp-speed.json into the data file the website's benchmarks page renders
(site/src/data/lsp-speed.json): each server's medians, the scenarios it failed with a short reason, and the machine, date,
load and versions. Servers the run skipped (not installed) are left out.

  ./benchmarks/lsp-speed/to-site.py --label "GitHub-hosted runner (ubuntu-24.04)" --url RUN_PAGE
  ./benchmarks/lsp-speed/to-site.py RUN --label "Intel Core i5-13600K desktop" --note "A preliminary local run."
  ./benchmarks/lsp-speed/to-site.py RUN --label "..." --reason "swift@1000=SourceKit-LSP crashed"

With --torture it turns out/lsp-torture.json, from torture.py, into site/src/data/lsp-torture.json: each server's
S1-S6 outcomes, pass count, key latencies, memory growth and crash, hang and internal error counts.

  ./benchmarks/lsp-speed/to-site.py --torture --label "..." --note "..."

Publish only a real run, and label it with the machine it ran on.
"""
import argparse, json, re
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
METRICS = ["cold_tokens", "cold_ready", "body_tokens", "body_diag", "error_edit_tokens", "completion", "definition", "hover",
           "signature_diag", "peak_mib", "resident_mib"]


TORTURE_SUMMARY = ["passed", "total", "not_applicable", "sent_requests", "received_responses", "hanging_ids",
                   "internal_errors_32603", "crashes", "storm_hover_p95_ms", "preempted_hover_p95_ms",
                   "preempted_hover_max_ms", "recovery_ms", "soak_hover_p50_ms", "soak_hover_p95_ms", "rss_20_mib",
                   "rss_200_mib", "rss_growth_mib", "rss_peak_mib"]


def short_reason(text, limit=200):
    """The first line of a failure, without the run's temporary directories."""
    line = (text.strip().splitlines() or [""])[0]
    line = re.sub(r"(file://)?/(tmp|home|var|Users)/[^\s'\":,)]*/", "", line)
    return line if len(line) <= limit else line[:limit - 1].rstrip() + "…"


def torture_data(run, label, note=None, url=None):
    """The website's data for one torture run. Servers the run skipped are left out."""
    order = run["config"]["scenarios"]
    rows = []
    for r in run["results"]:
        if r["status"] == "skip":
            continue
        scenarios = {}
        for sid in order:
            if (s := r["scenarios"].get(sid)) is None:
                continue
            reason = s.get("reason") or (s["errors"][0] if s["errors"] else None)
            scenarios[sid] = dict(status=s["status"], **(dict(reason=short_reason(reason)) if reason else {}))
        capabilities = r.get("capabilities") or {}
        rows.append(dict(entry=r["entry"], units=r["units"], lines=r["lines"], scenarios=scenarios,
                         **{k: r["summary"].get(k) for k in TORTURE_SUMMARY},
                         diagnostics=capabilities.get("diagnostics"), unchecked=r.get("unchecked", []), notes=r["notes"]))
    rows.sort(key=lambda r: (r["units"], r["total"] - r["passed"], -r["passed"], r["entry"]))
    used = {r["entry"] for r in rows}
    return dict(label=label, note=note, url=url, date=run["date"], machine=run["machine"],
                load=[run["load_start"], run.get("load_end")], config=run["config"],
                versions={k: v for k, v in run["versions"].items() if k in used},
                sizes=sorted({r["units"] for r in rows}), rows=rows)


def write(path, data):
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    Path(path).write_text(json.dumps(data, indent=2) + "\n")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("run", nargs="?", help="default out/lsp-speed.json, or out/lsp-torture.json with --torture")
    ap.add_argument("--torture", action="store_true", help="convert a torture.py scorecard")
    ap.add_argument("--label", required=True, help="the machine, as the page names it")
    ap.add_argument("--note", help="a caveat the page shows above the results, such as a run on a loaded machine")
    ap.add_argument("--url", help="where the run can be seen, such as its CI run's page")
    ap.add_argument("--reason", action="append", default=[], metavar="ENTRY@UNITS=TEXT",
                    help="the reason the page gives for a server that failed, instead of the run's")
    ap.add_argument("--out", help="default site/src/data/lsp-speed.json, or lsp-torture.json with --torture")
    a = ap.parse_args(argv)
    name = "lsp-torture.json" if a.torture else "lsp-speed.json"
    a.run = a.run or str(ROOT / "out" / name)
    a.out = a.out or str(ROOT / "site" / "src" / "data" / name)
    run = json.loads(Path(a.run).read_text())
    if (run.get("mode") == "torture") != a.torture:
        ap.error(f"{a.run} is {'' if run.get('mode') == 'torture' else 'not '}a torture.py scorecard")
    if a.torture:
        if a.reason:
            ap.error("--reason is for the speed run")
        data = torture_data(run, a.label, a.note, a.url)
        write(a.out, data)
        print(f"wrote {a.out}: {len(data['rows'])} rows")
        return
    given = dict(item.split("=", 1) for item in a.reason)
    rows, failed = [], []
    for r in run["results"]:
        key = f"{r['entry']}@{r['units']}"
        if r["status"] == "fail" or (r["status"] == "partial" and all(r["metrics"][m] is None for m in METRICS)):
            detail = r.get("detail") or next(iter(r["reasons"].values()))
            failed.append(dict(entry=r["entry"], units=r["units"], reason=given.get(key, detail.strip().splitlines()[0])))
        elif r["status"] in ("ok", "partial"):
            metrics = {m: round(v) if (v := r["metrics"][m]) is not None and m.endswith("_mib") else v for m in METRICS}
            # A scenario without a number: "n/a" where the server does not offer the feature, else what went wrong.
            missing = {m: "n/a" if reason.startswith("unsupported") else reason for m, reason in r["reasons"].items()}
            rows.append(dict(entry=r["entry"], units=r["units"], lines=r["lines"], **metrics, missing=missing,
                             diagnostics=r["how"]["diagnostics"], cold_partial=r["how"].get("cold_partial"), notes=r["notes"]))
    used = {r["entry"] for r in rows + failed}
    data = dict(label=a.label, note=a.note, url=a.url, date=run["date"], machine=run["machine"],
                load=[run["load_start"], run.get("load_end")], runs=run["runs"], edits=run["edits"],
                versions={k: v for k, v in run["versions"].items() if k in used},
                sizes=sorted({r["units"] for r in rows + failed}),
                rows=sorted(rows, key=lambda r: (r["units"], r["body_tokens"] is None, r["body_tokens"] or r["body_diag"] or 0)),
                failed=failed)
    write(a.out, data)
    print(f"wrote {a.out}: {len(rows)} rows, {len(failed)} failed")


if __name__ == "__main__":
    main()
