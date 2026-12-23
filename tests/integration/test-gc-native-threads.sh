#!/usr/bin/env bash
# Natives storing into old containers from four threads at once (tests/fixtures/gc-native-threads), under young collections
# with their verifier, with and without stress collections, on one and four mark threads, and under the default collector
# with stress collections: a native store that skips the write barrier is reported as a miss, or frees a value the program
# then reads wrong.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
source "$root/scripts/lib/env.sh"
haxeon_require_hashlink
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-gc-native-threads.XXXXXX")
trap 'rm -rf "$work"' EXIT
"$root/scripts/haxeon" -cp "$root/tests/fixtures/gc-native-threads" -main Main -hl "$work/main.hl" >"$work/compile.log" 2>&1 || { cat "$work/compile.log" >&2; exit 1; }
run() {
	"$haxeon_hl" "$work/main.hl" >"$work/out" 2>"$work/err"
}
for stress in 0 997; do
	for threads in 1 4; do
		status=0
		rm -f "$work/log"
		HL_GC_YOUNG=1 HL_GC_YOUNG_VERIFY=2 HL_GC_YOUNG_TRIGGER=262144 HL_GC_MIN_TRIGGER=4194304 HL_GC_STRESS=$stress \
			HL_GC_THREADS=$threads HL_GC_YOUNG_LOG="$work/log" run || status=$?
		if [ "$status" != 0 ] || ! grep -q '^natives checked ' "$work/out" || grep -q '^GC-YOUNG-MISS' "$work/log"; then
			echo "FAIL: natives on four threads under young collections (stress $stress, $threads mark threads) exit $status" >&2
			grep -E '^GC-YOUNG-(MISS|REFERRER)' "$work/log" >&2 || true
			cat "$work/out" "$work/err" >&2
			exit 1
		fi
		if ! grep -q '^GC-YOUNG,' "$work/log"; then
			echo "FAIL: no young collection ran (stress $stress, $threads mark threads)" >&2
			exit 1
		fi
	done
done
# The card barrier's checker sees every store of a young value into an old block; with the barrier dropped it must report.
status=0
HL_GC_CARDS_VERIFY=2 HL_GC_CARDS_FILE="$work/cards" HL_GC_STRESS=997 HL_GC_THREADS=4 run || status=$?
if [ "$status" != 0 ] || grep -q '^GC-CARDS-MISS' "$work/cards" || ! grep -q '^GC-CARDS,.*checked=[1-9]' "$work/cards"; then
	echo "FAIL: stores went round the barrier, or the checker looked at none (exit $status)" >&2
	grep '^GC-CARDS-MISS' "$work/cards" >&2 || cat "$work/err" >&2
	exit 1
fi
status=0
HL_GC_CARDS_TEST_DROP=all HL_GC_CARDS_VERIFY=1 HL_GC_CARDS_FILE="$work/dropped" HL_GC_STRESS=997 HL_GC_THREADS=4 run || status=$?
if [ "$status" != 0 ] || ! grep -q '^GC-CARDS-MISS' "$work/dropped"; then
	echo "FAIL: with the barrier dropped the checker reported no miss (exit $status)" >&2
	exit 1
fi
status=0
HL_GC_STRESS=997 HL_GC_THREADS=4 run || status=$?
if [ "$status" != 0 ] || ! grep -q '^natives checked ' "$work/out"; then
	echo "FAIL: natives on four threads under the default collector's stress collections exit $status" >&2
	cat "$work/out" "$work/err" >&2
	exit 1
fi
printf '%s\n' 'PASS: natives storing into old containers from four threads lose nothing under young collections and their verifier, with and without stress collections, and under the default collector, and the card checker catches a dropped barrier'
