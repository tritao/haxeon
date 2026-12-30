#!/usr/bin/env bash
# Programs the JIT compiles may turn young collections on without being asked (docs/design/GENERATIONAL_NURSERY_GC.md), and
# lose no block to them: every young collection is checked against a full mark (HL_GC_YOUNG_VERIFY=2 stops at the first live
# block the young one missed) while they switch on and off throughout.
#
#   - Stores of new values into old blocks in every way the language has (tests/fixtures/gc-card-stores).
#   - The same by functions patched while the program runs, into objects older than the patch
#     (tests/runtime/YoungPatchedStoresMain.hx). The card checker must see those stores when their barrier is left out, or the
#     program would test nothing.
#   - A program may keep them on itself (tests/runtime/KeptYoungMain.hx).
#   - A program may move between every collector policy while it runs (tests/runtime/CollectorPolicyMain.hx), in
#     processes started to allow young collections, with HL_GC_YOUNG=1 and =0, and with --gc-full-only.
#   - They stay off with HL_GC_YOUNG=0, and with hl --gc-full-only, which the compiler's own processes run with.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
source "$root/scripts/lib/env.sh"
haxeon_require_hashlink
case $(uname -s) in
Linux | Darwin) ;;
*)
	echo "SKIP: the JIT leaves young collections to HL_GC_YOUNG on this system"
	exit 0
	;;
esac
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-gc-young-jit.XXXXXX")
trap 'rm -rf "$work"' EXIT
fail() {
	echo "FAIL: $1" >&2
	grep -hE '^GC-(YOUNG|CARDS)-(MISS|REFERRER)' "$work/log" 2>/dev/null | head -n 20 >&2 || true
	tail -n 40 "$work/out" "$work/err" >&2
	exit 1
}
count() { grep -c "$1" "$work/log" || true; }

"$root/scripts/haxeon" -cp "$root/tests/fixtures/gc-card-stores" -main Main -hl "$work/stores.hl" >"$work/out" 2>"$work/err" ||
	fail "the stores do not compile"
patched=$("$root/scripts/haxeon" dev tool-path --cp "$root/tests/runtime" --cp "$root/tests" YoungPatchedStoresMain) ||
	{ echo "FAIL: YoungPatchedStoresMain does not compile" >&2; exit 1; }
kept=$("$root/scripts/haxeon" dev tool-path --cp "$root/tests/runtime" --cp "$root/tests" KeptYoungMain) ||
	{ echo "FAIL: KeptYoungMain does not compile" >&2; exit 1; }
policies=$("$root/scripts/haxeon" dev tool-path --cp "$root/tests/runtime" --cp "$root/tests" CollectorPolicyMain) ||
	{ echo "FAIL: CollectorPolicyMain does not compile" >&2; exit 1; }

# run PASS-LINE [VARIABLE=VALUE...] -- [VM-OPTION...] PROGRAM
run() {
	local expected=$1 settings=()
	shift
	while [ "$1" != -- ]; do
		settings+=("$1")
		shift
	done
	shift
	: >"$work/log"
	(cd "$root" && env ${settings[@]+"${settings[@]}"} "$haxeon_hl" "$@") >"$work/out" 2>"$work/err" &&
		grep -q "$expected" "$work/out"
}
switching=(HL_GC_YOUNG_AUTO_TEST=1 HL_GC_YOUNG_VERIFY=2 HL_GC_YOUNG_LOG="$work/log")

for threads in 1 4; do
	for trigger in 262144 16384; do
		run '^stores checked ' "${switching[@]}" HL_GC_THREADS=$threads HL_GC_YOUNG_TRIGGER=$trigger \
			HL_GC_MIN_TRIGGER=524288 -- "$work/stores.hl" || fail "stores ($threads mark threads, trigger $trigger)"
		[ "$(count '^GC-YOUNG-AUTO,on=1')" -ge 1 ] && [ "$(count '^GC-YOUNG,.*full=0')" -ge 3 ] ||
			fail "young collections stayed off by default ($threads mark threads, trigger $trigger)"
	done
	run '^PASS: ' "${switching[@]}" HL_GC_THREADS=$threads HL_GC_YOUNG_TRIGGER=1048576 HL_GC_MIN_TRIGGER=4194304 \
		-- "$patched" || fail "patched code ($threads mark threads)"
	[ "$(count '^GC-YOUNG-AUTO,on=1')" -ge 1 ] && [ "$(count '^GC-YOUNG,.*full=0')" -ge 10 ] ||
		fail "young collections stayed off while patched code ran ($threads mark threads)"
done

for family in none OSetField OSetArray OSetRef; do
	run '^PASS: ' HL_GC_CARDS_TEST_DROP=$family HL_GC_CARDS_VERIFY=1 HL_GC_CARDS_FILE="$work/log" HL_GC_MIN_TRIGGER=2097152 \
		-- "$patched" || fail "patched code under the card checker (dropping $family)"
	missed=$(count '^GC-CARDS-MISS')
	if { [ $family = none ] && [ "$missed" != 0 ]; } || { [ $family != none ] && [ "$missed" = 0 ]; }; then
		fail "patched code, dropping the barrier of $family, gave $missed misses"
	fi
done

# A process may ask for them to stay on (Collector.keepYoungCollections), whatever their cost says.
run '^PASS: kept young collections' HL_GC_YOUNG_VERIFY=2 HL_GC_YOUNG_LOG="$work/log" -- "$kept" ||
	fail "a process that keeps young collections on"
grep -q '^young kept' "$work/out" && [ "$(count '^GC-YOUNG,.*full=0')" -ge 24 ] ||
	fail "young collections did not stay on when the program asked"
run '^PASS: kept young collections' HL_GC_YOUNG=0 HL_GC_YOUNG_LOG="$work/log" -- "$kept" &&
	grep -q '^young refused' "$work/out" || fail "a program turned young collections on against HL_GC_YOUNG=0"

checked=(HL_GC_YOUNG_VERIFY=2 HL_GC_CONCURRENT_VERIFY=2 HL_GC_YOUNG_LOG="$work/log" HL_GC_MIN_TRIGGER=4194304)
for threads in 1 4; do
	run '^PASS: every collector policy' "${checked[@]}" HL_GC_THREADS=$threads -- "$policies" default ||
		fail "moving between policies ($threads mark threads)"
	run '^PASS: every collector policy' "${checked[@]}" HL_GC_THREADS=$threads HL_GC_YOUNG=1 -- "$policies" static ||
		fail "moving between policies with HL_GC_YOUNG=1 ($threads mark threads)"
done
run '^PASS: every collector policy' "${checked[@]}" HL_GC_YOUNG=0 -- "$policies" off ||
	fail "moving between policies with HL_GC_YOUNG=0"
run '^PASS: every collector policy' "${checked[@]}" -- --gc-full-only "$policies" barred ||
	fail "moving between policies with --gc-full-only"

for off in environment option; do
	settings=("${switching[@]}" HL_GC_YOUNG_TRIGGER=262144 HL_GC_MIN_TRIGGER=524288)
	options=()
	if [ $off = environment ]; then settings+=(HL_GC_YOUNG=0); else options=(--gc-full-only); fi
	run '^stores checked ' "${settings[@]}" -- ${options[@]+"${options[@]}"} "$work/stores.hl" || fail "stores ($off off)"
	[ "$(count '^GC-YOUNG,.*full=0')" = 0 ] || fail "young collections ran though turned off ($off)"
done
echo "PASS: the JIT's programs turn young collections on by themselves and lose no block to them, in patched code too"
