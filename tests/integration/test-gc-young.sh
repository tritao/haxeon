#!/usr/bin/env bash
# Young collections (HL_GC_YOUNG, vendor/hashlink/src/gc_young.c) free no live block: every young collection is checked
# against a full mark from scratch (HL_GC_YOUNG_VERIFY=2 stops at the first block the full mark reaches and the young
# one did not), with small triggers so most collections are young, with a collection every few hundred allocations,
# and with one and four mark threads. The program stores new values into old blocks every way the language can.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
source "$root/scripts/lib/env.sh"
haxeon_require_hashlink
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-gc-young.XXXXXX")
trap 'rm -rf "$work"' EXIT
"$root/scripts/haxeon" -cp "$root/tests/fixtures/gc-card-stores" -main Main -hl "$work/main.hl" >"$work/compile.log" 2>&1 || { cat "$work/compile.log" >&2; exit 1; }
for stress in 0 997 89; do
	for threads in 1 4; do
		status=0
		HL_GC_YOUNG=1 HL_GC_YOUNG_VERIFY=2 HL_GC_YOUNG_TRIGGER=262144 HL_GC_MIN_TRIGGER=4194304 HL_GC_STRESS=$stress \
			HL_GC_THREADS=$threads HL_GC_YOUNG_LOG="$work/log" "$haxeon_hl" "$work/main.hl" >"$work/out" 2>"$work/err" || status=$?
		if [ "$status" != 0 ] || ! grep -q '^stores checked ' "$work/out"; then
			echo "FAIL: young collections (stress $stress, $threads mark threads) exit $status" >&2
			grep -E '^GC-YOUNG-(MISS|REFERRER)' "$work/log" >&2 || true
			cat "$work/out" "$work/err" >&2
			exit 1
		fi
		young=$(grep -c '^GC-YOUNG,.*full=0' "$work/log" || true)
		full=$(grep -c '^GC-YOUNG,.*full=1' "$work/log" || true)
		if [ "$young" -lt 3 ] || [ "$full" -lt 1 ]; then
			echo "FAIL: expected young and full collections (stress $stress), saw $young young and $full full" >&2
			exit 1
		fi
	done
done
# The check itself reports no garbage: a block an allocation buffer reserved and never handed out keeps its old words.
reserved=$(haxeon_native_test gc_young_reserved)
for thread in running ended; do
	for threads in 1 4; do
		HL_GC_YOUNG=1 HL_GC_YOUNG_VERIFY=2 HL_GC_THREADS=$threads "$reserved" $thread >"$work/out" 2>&1 || {
			echo "FAIL: the young check reported what only a block reserved by a $thread thread reaches ($threads mark threads)" >&2
			cat "$work/out" >&2
			exit 1
		}
	done
done
# A native library that does not declare its stores go through the write barrier turns young collections off, saying so
# once; one that declares it keeps them on.
for variant in Plain Marked; do
	"$root/scripts/haxeon" -cp "$root/tests/fixtures/gc-native-library" -main $variant -hl "$work/$variant.hl" >"$work/compile.log" 2>&1 ||
		{ cat "$work/compile.log" >&2; exit 1; }
	status=0
	LD_LIBRARY_PATH="$root/out${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" HL_GC_YOUNG=1 HL_GC_YOUNG_TRIGGER=262144 \
		HL_GC_YOUNG_LOG="$work/log" "$haxeon_hl" "$work/$variant.hl" >"$work/out" 2>"$work/err" || status=$?
	if [ "$status" != 0 ] || ! grep -q '^calls checked ' "$work/out"; then
		echo "FAIL: the program calling a native library ($variant) exit $status" >&2
		cat "$work/out" "$work/err" >&2
		exit 1
	fi
	notices=$(grep -c 'young collections are off: the native library gc_library_plain' "$work/err" || true)
	young=$(grep -c '^GC-YOUNG,.*full=0' "$work/log" || true)
	if [ $variant = Plain ] && { [ "$notices" != 1 ] || [ "$young" != 0 ]; }; then
		echo "FAIL: a library that does not declare its stores left young collections on ($young young, $notices notices)" >&2
		exit 1
	fi
	if [ $variant = Marked ] && { [ -s "$work/err" ] || [ "$young" -lt 3 ]; }; then
		echo "FAIL: a library that declares its stores turned young collections off ($young young)" >&2
		cat "$work/err" >&2
		exit 1
	fi
done
printf '%s\n' 'PASS: young collections kept every block a full mark reaches, with and without stress collections, on one and four mark threads, and a native library that does not declare its stores turns them off'
