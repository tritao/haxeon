#!/usr/bin/env python3
"""Turns one run's out/compile-speed.json into the data file the website's benchmarks page renders
(site/src/data/compile-speed.json): the medians of the builds that passed, each build that failed with a short reason,
and the machine, date, load and versions. Entries the run skipped (a toolchain not installed, or a program above the
size the entry is measured at) are left out.

  ./benchmarks/compile-speed/to-site.py --label "Intel Core Ultra 9 285H laptop"
  ./benchmarks/compile-speed/to-site.py out/ci/compile-speed.json --label "GitHub ubuntu-24.04 runner"
  ./benchmarks/compile-speed/to-site.py RUN --label "..." --note "A preliminary run on a loaded machine."
  ./benchmarks/compile-speed/to-site.py RUN --label "..." --url RUN_PAGE --reason "tsc6@3000=TypeScript 6 crashed"

Publish only a real run, and label it with the machine it ran on.
"""
import argparse, json, re
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent


def rounded(value, digits=3):
    return None if value is None else round(value, digits)


def edit_build(build):
    out = dict(wall=rounded(build["wall"]), cpu=rounded(build["cpu"]))
    if "instructions" in build:
        out["instructions"] = build["instructions"]
    return out


def reason(row, given):
    """The page's short reason for a failed row: the one given for it, or the first error line of its output."""
    key = f"{row['entry']}@{row['units']}"
    if key in given:
        return given[key]
    lines = [line.strip() for line in row.get("detail", "").splitlines()]
    found = next((line for line in lines if re.search(r"error", line, re.I)), lines[0] if lines else "failed")
    # Drop the runner's paths: `/abs/file.c(12) : FATAL ERROR : text` reads as `FATAL ERROR : text`.
    return re.sub(r"^\S*/\S*\s*:\s*", "", found)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("run", nargs="?", default=str(ROOT / "out" / "compile-speed.json"))
    ap.add_argument("--label", required=True, help="the machine, as the page names it")
    ap.add_argument("--note", help="a caveat the page shows above the results, such as a run on a loaded machine")
    ap.add_argument("--url", help="where the run can be seen, such as its CI run's page")
    ap.add_argument("--reason", action="append", default=[], metavar="ENTRY@UNITS=TEXT",
                    help="the reason the page gives for a failed row, instead of the first error line of its output")
    ap.add_argument("--out", default=str(ROOT / "site" / "src" / "data" / "compile-speed.json"))
    a = ap.parse_args()
    run = json.loads(Path(a.run).read_text())
    given = dict(item.split("=", 1) for item in a.reason)
    cold = [dict(entry=r["entry"], units=r["units"], lines=r["lines"], mode=r["mode"], wall=rounded(r["wall"]),
                 cpu=rounded(r["cpu"]), anon_mib=round(r["peak_anon_mib"]))
            for r in run["results"] if r["status"] == "ok"]
    edits = []
    for r in run.get("edits", []):
        if r["status"] != "ok":
            continue
        builds = [r[name] for name in ("noop", "body", "signature") if r[name]]
        edits.append(dict(entry=r["entry"], units=r["units"], lines=r["lines"], kind=r["kind"], stops_at=r["stops_at"],
                          servers=r["servers"], first=rounded(r["first"]["wall"]),
                          # A live mode has no no-op: a save that changes nothing starts no build.
                          **{name: edit_build(r[name]) if r[name] else None for name in ("noop", "body", "signature")},
                          peak_mib=round(max(s["peak_anon_mib"] for b in builds for s in b["samples"])),
                          resident_mib=round(r["signature"]["samples"][-1]["resident_anon_mib"])))
    failed = [dict(entry=r["entry"], units=r["units"], table=table, reason=reason(r, given))
              for table, rows in (("cold", run["results"]), ("edits", run.get("edits", [])))
              for r in rows if r["status"] == "fail"]
    used = {r["entry"] for r in cold + edits + failed}
    data = dict(label=a.label, note=a.note, url=a.url, date=run.get("date"), machine=run["machine"], load=[run["load_start"], run.get("load_end")],
                runs=run["runs"], versions={k: v for k, v in run["versions"].items() if k in used},
                cold=sorted(cold, key=lambda r: (r["units"], r["wall"])),
                edits=sorted(edits, key=lambda r: (r["units"], r["body"]["wall"])), failed=failed)
    Path(a.out).parent.mkdir(parents=True, exist_ok=True)
    Path(a.out).write_text(json.dumps(data, indent=2) + "\n")
    print(f"wrote {a.out}: {len(cold)} cold rows, {len(edits)} edit rows, {len(failed)} failed")


if __name__ == "__main__":
    main()
