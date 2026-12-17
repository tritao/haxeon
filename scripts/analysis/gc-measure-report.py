#!/usr/bin/env python3
"""Summarises the `GC-MEASURE` lines a program writes under HL_GC_MEASURE (see vendor/hashlink/src/gc_measure.c).

    scripts/analysis/gc-measure-report.py FILE...          one summary per file
    scripts/analysis/gc-measure-report.py --json FILE...   the same as JSON
    scripts/analysis/gc-measure-report.py --drop-last FILE...   omit a known shutdown collection

A file holds one process's major collections. The first collection is left out of the young/old figures, since
every block is young at it, and so is a collection that allocated nothing since the one before (a forced one).
"""
import json
import statistics
import sys


def parse(path):
    rows = []
    with open(path, errors="replace") as handle:
        for line in handle:
            if not line.startswith("GC-MEASURE,"):
                continue
            row = {}
            for field in line.strip().split(",")[1:]:
                key, _, value = field.partition("=")
                if ":" in value:
                    parts = value.split(":")
                    row[key] = parts if key == "sources" else [int(part) for part in parts]
                else:
                    try:
                        row[key] = float(value) if "." in value else int(value)
                    except ValueError:
                        row[key] = value
            rows.append(row)
    return rows


def percentile(values, fraction):
    ordered = sorted(values)
    if not ordered:
        return 0.0
    return ordered[min(len(ordered) - 1, int(fraction * len(ordered)))]


def ratio(top, bottom):
    return top / bottom if bottom else 0.0


def page_utilization(rows):
    # Bucket zero contains only completely empty pages. The next two buckets
    # cover (0, 20%] of usable space. Weight by bytes across all snapshots.
    total = sum(row["page_bytes"] for row in rows)
    empty = sum(row["hist_bytes"][0] for row in rows)
    occupied = total - empty
    live = sum(row["live_bytes"] for row in rows)
    sparse = sum(sum(row["hist_bytes"][1:3]) for row in rows)
    return {
        "empty_page_share": ratio(empty, total),
        "live_share_of_nonempty": ratio(live, occupied),
        "sparse_share_of_nonempty": ratio(sparse, occupied),
        "nonempty_slack_bytes_mean": ratio(occupied - live, len(rows)),
    }


def summarise(rows):
    out = {"collections": len(rows)}
    if not rows:
        return out
    stages = ["stop_ms", "prepare_ms", "roots_ms", "mark_ms", "finalizers_ms", "empty_ms", "resume_ms"]
    pauses = [row["pause_ms"] for row in rows]
    out["pause_ms"] = {
        "median": statistics.median(pauses),
        "p99": percentile(pauses, 0.99),
        "max": max(pauses),
        "total": sum(pauses),
    }
    total = sum(pauses)
    out["stage_share"] = {stage: ratio(sum(row[stage] for row in rows), total) for stage in stages}
    out["stage_share"]["release_ms (inside empty_ms)"] = ratio(sum(row["release_ms"] for row in rows), total)
    out["after_pause_ms_total"] = {
        "live_sweep_ms": sum(row.get("live_sweep_ms", 0) for row in rows),
        "lazy_flush_ms": sum(row["lazy_flush_ms"] for row in rows),
    }
    checked = [row for row in rows if "marked_bytes" in row]
    if checked:
        out["marked_bytes_differs_from_walk"] = sum(1 for row in checked if row["marked_bytes"] != row["live_bytes"])
    out["threads_max"] = max(row["threads"] for row in rows)
    out["stack_bytes_median"] = statistics.median(row["stack_bytes"] for row in rows)

    last = rows[-1]
    steady = [row for row in rows[1:] if row["allocated"] > 0 and row["live_bytes"] > 0]
    out["steady_collections"] = len(steady)
    out["live_bytes"] = {"median": statistics.median(row["live_bytes"] for row in rows), "max": max(row["live_bytes"] for row in rows)}
    out["live_blocks_median"] = statistics.median(row["live_blocks"] for row in rows)
    out["page_bytes_median"] = statistics.median(row["page_bytes"] for row in rows)
    if steady:
        allocated = sum(row["allocated"] for row in steady)
        young = sum(row["young_bytes"] for row in steady)
        live = sum(row["live_bytes"] for row in steady)
        out["allocated_per_collection_median"] = statistics.median(row["allocated"] for row in steady)
        out["young_survival"] = ratio(young, allocated)
        out["young_bytes_over_live_bytes"] = ratio(young, live)
        out["young_blocks_over_live_blocks"] = ratio(sum(row["young_blocks"] for row in steady), sum(row["live_blocks"] for row in steady))
        if "stores_single" in last:
            stores = sum(row["stores_single"] + row["stores_range"] for row in steady)
            out["stores"] = {
                "per_collection_median": statistics.median(row["stores_single"] + row["stores_range"] for row in steady),
                "per_allocated_kb": ratio(stores, allocated / 1024),
                "range_share": ratio(sum(row["stores_range"] for row in steady), stores),
                "outside_heap_share": ratio(sum(row["stores_outside"] for row in steady), stores),
                "into_old_share": ratio(sum(row["stores_old"] for row in steady), stores),
            }
            out["rescan_over_live"] = {
                "cards_512": ratio(sum(row["rescan_card_bytes"] for row in steady), live),
                "cards_512_with_any_store": ratio(sum(row.get("rescan_card_any_bytes", 0) for row in steady), live),
                "pages_with_an_old_store": ratio(sum(row["rescan_old_bytes"] for row in steady), live),
                "pages_with_any_store": ratio(sum(row["rescan_any_bytes"] for row in steady), live),
            }
            # What a collection of the young blocks alone would look at, against what a full mark looks at.
            out["young_collection_work_over_live"] = {
                "cards_512": ratio(young + sum(row["rescan_card_bytes"] for row in steady), live),
                "cards_512_with_any_store": ratio(young + sum(row.get("rescan_card_any_bytes", 0) for row in steady), live),
                "pages_with_an_old_store": ratio(young + sum(row["rescan_old_bytes"] for row in steady), live),
                "pages_with_any_store": ratio(young + sum(row["rescan_any_bytes"] for row in steady), live),
            }
            out["dirty_per_collection_median"] = {
                "cards_512": statistics.median(row["dirty_cards"] for row in steady),
                "pages_with_an_old_store": statistics.median(row["dirty_old_pages"] for row in steady),
                "pages_with_any_store": statistics.median(row["dirty_any_pages"] for row in steady),
                "pages": statistics.median(row["pages"] for row in steady),
            }

    sources = last["sources"]
    live_bytes = sum(row["live_bytes"] for row in rows)
    live_blocks = sum(row["live_blocks"] for row in rows)
    out["scanned_bytes_share"] = {
        "by_layout": ratio(sum(row["layout_bytes"] for row in rows), live_bytes),
        "not_scanned": ratio(sum(row["noptr_bytes"] for row in rows), live_bytes),
    }
    for index, source in enumerate(sources):
        share = ratio(sum(row["scan_bytes"][index] for row in rows), live_bytes)
        if share:
            out["scanned_bytes_share"]["word_by_word:" + source] = share
    out["pinned"] = {
        "blocks_share": ratio(sum(row["pinned_blocks"] for row in rows), live_blocks),
        "bytes_share": ratio(sum(row["pinned_bytes"] for row in rows), live_bytes),
        "from_stack_or_pinned_list_blocks_share": ratio(sum(row["pinned_fixed_blocks"] for row in rows), live_blocks),
        "from_stack_or_pinned_list_bytes_share": ratio(sum(row["pinned_fixed_bytes"] for row in rows), live_bytes),
    }
    out["pinned_by_source"] = {}
    for index, source in enumerate(sources):
        has = sum(row["has_blocks"][index] for row in rows)
        if not has:
            continue
        out["pinned_by_source"][source] = {
            "blocks_share": ratio(has, live_blocks),
            "only_this_source_blocks_share": ratio(sum(row["only_blocks"][index] for row in rows), live_blocks),
            "bytes_share": ratio(sum(row["has_bytes"][index] for row in rows), live_bytes),
            "only_this_source_bytes_share": ratio(sum(row["only_bytes"][index] for row in rows), live_bytes),
        }
    kinds = {}
    for index in range(32):
        size = sum(row["dyn_kind_bytes"][index] for row in rows)
        if size:
            kinds[str(index)] = ratio(size, live_bytes)
    out["word_by_word_other_kinds_bytes_share"] = kinds
    page_bytes = sum(sum(row["hist_bytes"]) for row in rows)
    out["page_utilization"] = page_utilization(rows)
    out["page_space_by_live_tenth"] = [ratio(sum(row["hist_bytes"][bucket] for row in rows), page_bytes) for bucket in range(11)]
    return out


def show(value, indent=0):
    pad = "  " * indent
    for key, item in value.items():
        if isinstance(item, dict):
            print(f"{pad}{key}:")
            show(item, indent + 1)
        elif isinstance(item, list):
            print(f"{pad}{key}: " + " ".join(f"{part:.3f}" for part in item))
        elif isinstance(item, float):
            print(f"{pad}{key}: {item:.4f}")
        else:
            print(f"{pad}{key}: {item}")


def main():
    arguments = sys.argv[1:]
    as_json = "--json" in arguments
    paths = [argument for argument in arguments if not argument.startswith("--")]
    if not paths:
        print(__doc__)
        return 2
    summaries = {}
    for path in paths:
        rows = parse(path)
        if "--drop-last" in arguments:
            rows = rows[:-1]
        summaries[path] = summarise(rows)
    if as_json:
        json.dump(summaries, sys.stdout, indent=2)
        print()
        return 0
    for path, summary in summaries.items():
        print(f"== {path}")
        show(summary, 1)
    return 0


if __name__ == "__main__":
    sys.exit(main())
