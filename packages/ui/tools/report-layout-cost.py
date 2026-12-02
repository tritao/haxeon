#!/usr/bin/env python3
"""Summarize opt-in layout submit diagnostics from profile-editor launch logs."""

import argparse
from pathlib import Path
import statistics

from ui_cost_report import frame_index, read_frames


# A submission's records, in the order they are printed: Haxe's solve, native's parse and paint-scene update, then
# Haxe's encode, which closes it.
PHASES = {"solve": ("solve", "text"), "native": ("parse", "scene"), "haxe": ("encode", "started")}
COLUMNS = ("encode", "parse", "scene", "solve", "text")


def read_submissions(path):
    pending = {}
    submissions = []
    for line in path.read_text().splitlines():
        if not line.startswith("layout-cost "):
            continue
        _, phase, *fields = line.split()
        if phase not in PHASES:
            continue
        values = dict(field.split("=", 1) for field in fields)
        nodes = int(values["nodes"])
        if phase == "solve":
            if pending:
                raise ValueError(f"{path}: incomplete submission before a solve record")
            pending["nodes"] = nodes
        elif not pending or pending["nodes"] != nodes:
            raise ValueError(f"{path}: unmatched {phase} record")
        pending.update({key: float(values[key]) for key in PHASES[phase]})
        if phase == "haxe":
            if set(pending) != {"nodes", *[key for keys in PHASES.values() for key in keys]}:
                raise ValueError(f"{path}: incomplete submission: {pending}")
            submissions.append(pending)
            pending = {}
    if not submissions:
        raise ValueError(f"{path}: missing layout diagnostics")
    return submissions


def frame_costs(path, submissions):
    frames, starts, measured = read_frames(path)
    grouped = {}
    for row in submissions:
        index = frame_index(path, starts, row["started"])
        if row["started"] > starts[index] + frames[index]["frameSeconds"] + 0.00001:
            raise ValueError(f"{path}: submission is outside the recorded frame")
        if index not in measured:
            continue
        if index not in grouped:
            grouped[index] = {key: 0 for key in row}
            grouped[index]["passes"] = 0
        total = grouped[index]
        total["passes"] += 1
        total["nodes"] = max(total["nodes"], row["nodes"])
        for key in COLUMNS:
            total[key] += row[key]
    return list(grouped.values())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("logs", nargs="+", type=Path)
    args = parser.parse_args()
    print("| capture | active frames | passes/frame | nodes (min–max) | " + " | ".join(f"{key} ms" for key in COLUMNS) + " |")
    print("|---|---:|---:|---:|" + "---:|" * len(COLUMNS))
    for path in args.logs:
        rows = frame_costs(path, read_submissions(path))
        if not rows:
            parser.error(f"{path}: no active frames after warmup")
        counts = [row["nodes"] for row in rows]
        times = [f"{statistics.median(row[key] for row in rows) * 1000:.3f}"
                 for key in COLUMNS]
        passes = statistics.median(row["passes"] for row in rows)
        print(f"| {path.parent.name} | {len(rows)} | {passes:g} | {min(counts)}–{max(counts)} | " + " | ".join(times) + " |")


if __name__ == "__main__":
    main()
