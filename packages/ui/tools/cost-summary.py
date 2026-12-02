#!/usr/bin/env python3
"""Medians of the cost lines a showcase run prints (HAXEON_UI_LAYOUT_COST=1, HAXEON_UI_RENDER_COST=1).

Usage: HAXEON_UI_LAYOUT_COST=1 HAXEON_UI_RENDER_COST=1 tools/showcase.sh --ui-scroll-measure-large 2>&1 \\
           | tools/cost-summary.py [--skip N]

Prints, per cost line and field, the median over the frames after the first N (default 5), in milliseconds for
times and as counts for counts. The lines that decide what native work to do next are `render-cost executor`
(execution), `render-cost frontend layout_plan` (plan compilation) and `layout-cost native scene` (the paint scene).
"""
import re
import statistics
import sys

# Fields that count things rather than time them.
COUNTS = {"nodes", "laidOut", "commands", "primitives", "passes", "solves", "success", "segments_compiled",
          "segments_reused", "meshes_compiled", "meshes_reused", "mesh_cache_bytes", "reused", "updated", "removed",
          "parents", "pass", "id"}
SKIPPED = {"started"}


def main() -> int:
    skip = 5
    if len(sys.argv) == 3 and sys.argv[1] == "--skip":
        skip = int(sys.argv[2])
    elif len(sys.argv) != 1:
        print(__doc__, file=sys.stderr)
        return 2
    values: dict[str, list[float]] = {}
    seen: dict[str, int] = {}
    for line in sys.stdin:
        match = re.match(r"^(layout-cost|render-cost) (\w+) ", line)
        if not match:
            continue
        key = match.group(1) + " " + match.group(2)
        seen[key] = seen.get(key, 0) + 1
        if seen[key] <= skip:
            continue
        for field, value in re.findall(r"(\w+)=([-0-9.e]+)", line):
            if field in SKIPPED:
                continue
            try:
                values.setdefault(key + " " + field, []).append(float(value))
            except ValueError:
                pass
    for name in sorted(values):
        median = statistics.median(values[name])
        field = name.rsplit(" ", 1)[1]
        shown = f"{median:.0f}" if field in COUNTS else f"{median * 1000.0:.3f} ms"
        print(f"{name:48} {shown:>14}  (n={len(values[name])})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
