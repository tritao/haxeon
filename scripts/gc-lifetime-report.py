#!/usr/bin/env python3
"""Rank fixed-size allocation sites from a diagnostic HashLink lifetime profile."""
import argparse
from collections import Counter, defaultdict
import json
from pathlib import Path

FIELDS = ("allocated", "first", "second", "live", "mixed_dead", "mixed_live", "mixed_old", "slack")


def snapshots(lines):
    if next(lines, "").rstrip() != "HL-LIFETIME\t1":
        raise ValueError("expected an HL-LIFETIME version 1 profile")
    sites = {}
    pending = {}
    sequence = 1
    for number, line in enumerate(lines, 2):
        tag, *parts = line.rstrip("\n").split("\t")
        if tag == "S" and len(parts) == 5:
            site, kind, size, frame, caller = parts
            if site in sites:
                raise ValueError(f"duplicate site at line {number}")
            sites[site] = (int(kind), int(size), json.loads(frame), json.loads(caller))
        elif tag == "D" and len(parts) == 1 + len(FIELDS) and parts[0] in sites:
            key = sites[parts[0]]
            pending.setdefault(key, Counter()).update(dict(zip(FIELDS, map(int, parts[1:]))))
        elif tag == "C" and parts == [str(sequence)]:
            yield pending
            pending = {}
            sequence += 1
        else:
            raise ValueError(f"invalid lifetime record at line {number}")
    if pending:
        raise ValueError("incomplete collection")


def completed(lines, drop_last):
    previous = None
    for snapshot in snapshots(lines):
        if not drop_last:
            yield snapshot
        elif previous is not None:
            yield previous
        previous = snapshot


def summarize(lines, drop_last=False):
    totals = defaultdict(Counter)
    last_first = {}
    collections = 0
    for snapshot in completed(lines, drop_last):
        collections += 1
        # Include first survivors even when the site disappears at the next mark.
        for key, count in last_first.items():
            totals[key]["eligible"] += count
        last_first = {}
        for key, counts in snapshot.items():
            totals[key].update(counts)
            last_first[key] = counts["first"]
    result = []
    for (kind, size, frame, caller), counts in totals.items():
        counts.setdefault("eligible", 0)
        result.append(dict(kind=kind, size=size, frame=frame, caller=caller,
                           allocated_bytes=counts["allocated"] * size,
                           slack_bytes_mean=counts["slack"] / collections, **counts))
    return dict(collections=collections, sites=result)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", type=Path)
    parser.add_argument("--drop-last", action="store_true", help="omit a known shutdown collection")
    parser.add_argument("--sort", choices=("slack_bytes_mean", "allocated_bytes", "mixed_old", "mixed_dead"),
                        default="slack_bytes_mean")
    parser.add_argument("--top", type=int, default=20)
    parser.add_argument("--json", action="store_true", help="emit all sites")
    args = parser.parse_args()
    with args.profile.open() as handle:
        summary = summarize(handle, args.drop_last)
    rows = summary["sites"]
    rows.sort(key=lambda row: row[args.sort], reverse=True)
    if args.json:
        print(json.dumps(summary, indent=2))
        return
    print(f'{summary["collections"]} collections, {len(rows)} sites')
    print("kind size   allocated  alloc MiB      first     second   eligible  slack MiB  mixed dead   mixed old  site <- caller")
    for r in rows[:args.top]:
        print(f'{r["kind"]:4} {r["size"]:4} {r["allocated"]:11} {r["allocated_bytes"]/2**20:10.2f}'
              f' {r["first"]:10} {r["second"]:10} {r["eligible"]:10} {r["slack_bytes_mean"]/2**20:10.2f}'
              f' {r["mixed_dead"]:11} {r["mixed_old"]:11}  {r["frame"]} <- {r["caller"]}')


if __name__ == "__main__":
    main()
