#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
source "$root/scripts/lib/env.sh"
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-gc-allocation.XXXXXX")
trap 'rm -rf "$work"' EXIT
if command -v cygpath >/dev/null 2>&1; then
	work=$(cygpath -m "$work")
fi
library=$("$root/scripts/hashlink-path.sh" --lib-dir)
guards=$(haxeon_native_test gc_allocation_paths)
for mode in 0 1; do
	HL_GC_ALLOC_FAST=$mode PATH="$library:$PATH" LD_LIBRARY_PATH="$library${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" DYLD_LIBRARY_PATH="$library${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}" \
		"$guards" "$work/census-$mode.json"
	python3 - "$work/census-$mode.json" <<'PY'
import json,sys
with open(sys.argv[1]) as file:
    data=json.load(file)
assert data['allocations']==128, data
PY
done
printf '%s\n' 'PASS: allocation guards and census count with the fast entry disabled and enabled'
trigger=$(haxeon_native_test gc_trigger)
(
	unset HL_GC_MIN_TRIGGER HL_GC_MARK_THRESHOLD HL_GC_STRESS HL_GC_CARDS HL_GC_MEASURE HL_GC_YOUNG_TRIGGER HL_GC_YOUNG_TARGET_PCT
	export HL_GC_YOUNG=0 HL_GC_CONCURRENT_MARK=0
	"$trigger"
	HL_GC_MIN_TRIGGER=33554432 "$trigger" 32
	HL_GC_MIN_TRIGGER=67108864 "$trigger" 64
	HL_GC_YOUNG=1 HL_GC_YOUNG_TRIGGER=0 "$trigger" 64
	HL_GC_CONCURRENT_MARK=1 "$trigger" 64
	export HL_GC_YOUNG=1 HL_GC_MIN_TRIGGER=4194304 HL_GC_YOUNG_TARGET_PCT=10
	HL_GC_YOUNG_LOG="$work/feedback" "$trigger" feedback
	HL_GC_YOUNG_LOG="$work/fixed" HL_GC_YOUNG_TRIGGER=1048576 "$trigger" feedback
	HL_GC_YOUNG_LOG="$work/invalid" HL_GC_YOUNG_TARGET_PCT=100 "$trigger" feedback
	python3 - "$work" <<'PY'
from pathlib import Path
import sys
def samples(name):
    for line in (Path(sys.argv[1]) / name).read_text().splitlines():
        if line.startswith("GC-YOUNG-PACING,"):
            yield dict(pair.split("=") for pair in line.split(",")[1:])
rows = list(samples("feedback"))
assert rows and not list(samples("fixed")) and not list(samples("invalid"))
for row in rows:
    floor = max(int(row["allocated"]) // 2, 2 * int(row["survived"]), 65536)
    assert min(floor, 4194304) <= int(row["limit"]) <= 4194304, row
PY
)
echo 'PASS: default collection pacing, heap growth, explicit floors and other collector policies'
