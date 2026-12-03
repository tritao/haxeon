#!/usr/bin/env bash
# hl_gc_free_block hands a block out again without a collection, and HL_GC_FREE_VERIFY reports a freed block the next full
# mark still reaches.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-gc-free.XXXXXX")
trap 'rm -rf "$work"' EXIT
library=$("$root/scripts/hashlink-path.sh" --lib-dir)
source "$root/scripts/lib/env.sh"
run() {
	PATH="$library:$PATH" LD_LIBRARY_PATH="$library${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" DYLD_LIBRARY_PATH="$library${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}" "$@"
}
test=$(haxeon_native_test gc_free_block)
for mode in 0 1; do
	HL_GC_ALLOC_FAST=$mode run "$test" reuse
done
# The kept block is reported; of the dropped ones, at most a stale word or two in registers may reach any.
HL_GC_FREE_VERIFY=1 run "$test" reached >"$work/reached.out" 2>"$work/reached.err"
kept=$(sed -n 's/^kept=//p' "$work/reached.out")
reports=$(grep -c '^GC-FREE-REACHED,' "$work/reached.err" || true)
if [ -z "$kept" ] || ! grep -q "^GC-FREE-REACHED,block=$kept," "$work/reached.err" || [ "$reports" -gt 4 ]; then
	echo "FAIL: expected the kept block $kept reported and at most three dropped ones, saw $reports reports" >&2
	cat "$work/reached.err" >&2
	exit 1
fi
if HL_GC_FREE_VERIFY=2 run "$test" reached >/dev/null 2>"$work/fatal.err"; then
	echo "FAIL: HL_GC_FREE_VERIFY=2 did not stop at a reached freed block" >&2
	exit 1
fi
for verify in 0 1; do
	if HL_GC_FREE_VERIFY=$verify run "$test" twice >"$work/twice.err" 2>&1; then
		echo "FAIL: freeing a block twice was not fatal (verify $verify)" >&2
		exit 1
	fi
	grep -q 'the block is free already' "$work/twice.err" || { cat "$work/twice.err" >&2; exit 1; }
done
printf '%s\n' 'PASS: freed blocks are reused without a collection, and the verify mode reports freed blocks still reached'
