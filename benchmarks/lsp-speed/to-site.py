#!/usr/bin/env python3
"""Turns one run's out/lsp-speed.json into the data file the website's benchmarks page renders
(site/src/data/lsp-speed.json): each server's medians, the scenarios it failed with a short reason, and the machine, date,
load and versions. Servers the run skipped (not installed) are left out.

  ./benchmarks/lsp-speed/to-site.py --label "GitHub-hosted runner (ubuntu-24.04)" --url RUN_PAGE
  ./benchmarks/lsp-speed/to-site.py RUN --label "Intel Core i5-13600K desktop" --note "A preliminary local run."
  ./benchmarks/lsp-speed/to-site.py RUN --label "..." --reason "swift@1000=SourceKit-LSP crashed"

Publish only a real run, and label it with the machine it ran on.
"""
import argparse, json
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
METRICS = ["cold_tokens", "cold_ready", "body_tokens", "body_diag", "error_edit_tokens", "completion", "definition", "hover",
           "signature_diag", "peak_mib", "resident_mib"]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("run", nargs="?", default=str(ROOT / "out" / "lsp-speed.json"))
    ap.add_argument("--label", required=True, help="the machine, as the page names it")
    ap.add_argument("--note", help="a caveat the page shows above the results, such as a run on a loaded machine")
    ap.add_argument("--url", help="where the run can be seen, such as its CI run's page")
    ap.add_argument("--reason", action="append", default=[], metavar="ENTRY@UNITS=TEXT",
                    help="the reason the page gives for a server that failed, instead of the run's")
    ap.add_argument("--out", default=str(ROOT / "site" / "src" / "data" / "lsp-speed.json"))
    a = ap.parse_args()
    run = json.loads(Path(a.run).read_text())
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
    Path(a.out).parent.mkdir(parents=True, exist_ok=True)
    Path(a.out).write_text(json.dumps(data, indent=2) + "\n")
    print(f"wrote {a.out}: {len(rows)} rows, {len(failed)} failed")


if __name__ == "__main__":
    main()
