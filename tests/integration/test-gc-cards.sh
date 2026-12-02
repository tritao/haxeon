#!/usr/bin/env bash
# The card barrier's checker (HL_GC_CARDS_VERIFY, vendor/hashlink/src/gc_cards.c) finds no store that went round the
# write barrier in a program that stores new values into old blocks every way the language can, with collections at
# their natural points and with one every few hundred allocations; and it does find them when the barrier records
# nothing, so a pass means something.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-gc-cards.XXXXXX")
trap 'rm -rf "$work"' EXIT
"$root/scripts/haxeon" -cp "$root/tests/fixtures/gc-card-stores" -main Main -hl "$work/main.hl" >"$work/compile.log" 2>&1 || { cat "$work/compile.log" >&2; exit 1; }
run() {
	"$root/scripts/hl" "$work/main.hl" >"$work/out" 2>"$work/err" || return $?
	grep -q '^stores checked ' "$work/out" || { cat "$work/out" "$work/err" >&2; return 1; }
}
for stress in 0 997 89; do
	for threads in 1 4; do
		if ! HL_GC_CARDS_VERIFY=2 HL_GC_CARDS_FILE="$work/cards" HL_GC_STRESS=$stress HL_GC_THREADS=$threads run; then
			echo "FAIL: stores went round the barrier (stress $stress, $threads mark threads)" >&2
			grep '^GC-CARDS-MISS' "$work/cards" >&2 || cat "$work/err" >&2
			exit 1
		fi
		if ! grep -q '^GC-CARDS,.*checked=[1-9]' "$work/cards"; then
			echo "FAIL: the checker looked at no old block's pointer to a young one (stress $stress)" >&2
			exit 1
		fi
	done
done
# The negative control: with the barrier recording nothing, the checker must report misses.
status=0
HL_GC_CARDS_TEST_DROP=1 HL_GC_CARDS_VERIFY=1 HL_GC_CARDS_FILE="$work/dropped" run || status=$?
if [ "$status" != 0 ] || ! grep -q '^GC-CARDS-MISS' "$work/dropped"; then
	echo "FAIL: with the barrier dropped the checker reported no miss (exit $status)" >&2
	exit 1
fi
printf '%s\n' 'PASS: every store of a young value into an old block went through the card barrier, with and without stress collections, and dropping the barrier is caught'
