#!/usr/bin/env bash
# The card barrier's checker (HL_GC_CARDS_VERIFY, vendor/hashlink/src/gc_cards.c) finds no store that went round the
# write barrier in a program that stores new values into old blocks every way the language can, with collections at
# their natural points and with one every few hundred allocations; and it does find them when the barrier, or one
# family of it, records nothing, so a pass means something.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
source "$root/scripts/lib/env.sh"
haxeon_require_hashlink
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-gc-cards.XXXXXX")
trap 'rm -rf "$work"' EXIT
"$root/scripts/haxeon" -cp "$root/tests/fixtures/gc-card-stores" -main Main -hl "$work/main.hl" >"$work/compile.log" 2>&1 || { cat "$work/compile.log" >&2; exit 1; }
run() {
	"$haxeon_hl" "$work/main.hl" >"$work/out" 2>"$work/err" || return $?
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
# The negative controls: with the barrier recording nothing, or one family of it (gc_write.h), the checker must report
# misses, so the program reaches each family. Not in the list: OSetThis and OSetEnumField, which Haxeon does not emit;
# OSetMem and OSetGlobal, which store no pointer into the heap (flat values hold none); the natives that store only an
# older value into a block they just allocated (boxing, closures); those that fill a block they allocated while
# allocating what goes in it (environment, directory listings, enum parameters, stack frames, call arguments), which only
# a collection inside the native would show; and those no Haxeon program reaches but through them:
# std/{buffer,bytes,cast,error,fun,sys,thread,types}, runtime/{bytes,iterators,native_call,strings,system}.
for family in all OSetField OSetArray OSetRef std/array std/maps std/obj runtime/arrays runtime/value_arrays; do
	status=0
	HL_GC_CARDS_TEST_DROP=$family HL_GC_CARDS_VERIFY=1 HL_GC_CARDS_FILE="$work/dropped" HL_GC_STRESS=89 run || status=$?
	if [ "$status" != 0 ] || ! grep -q '^GC-CARDS-MISS' "$work/dropped"; then
		echo "FAIL: with the barrier of $family dropped the checker reported no miss (exit $status)" >&2
		exit 1
	fi
done
# Compiled ahead of time, the program's stores take the barrier too, as the family `aot`.
root_dir=$root
source "$root/scripts/lib/haxeon-compiler.sh"
ninja=ninja
for pinned in "$root/.tools/ninja/ninja" "$root/.tools/ninja/ninja.exe"; do
	if [[ -x $pinned ]]; then ninja=$pinned; fi
done
# Haxe 4 compatibility, as the VM build above has it: the fixture sets runtime-named fields with Reflect.setField, a store
# through natives that std has no equivalent of.
(cd "$root" && haxeon_compile --compat=haxe --target=hlc --build-mode=release --output="$work/aot/main" --entry=Main \
	--root=tests/fixtures/gc-card-stores --root=stdlib tests/fixtures/gc-card-stores/Main.hx) >"$work/aot.log" 2>&1 &&
	cmake -S "$root/cmake/aot" -B "$work/aot/build" -G Ninja -DCMAKE_MAKE_PROGRAM="$ninja" \
		-DHaxeon_DIR="${HAXEON_SDK:-$root/out/sdk}/cmake" -DC_SOURCES="$work/aot/main.c" -DOUTPUT="$work/aot/main" \
		-DDEVELOPMENT=OFF >>"$work/aot.log" 2>&1 && cmake --build "$work/aot/build" >>"$work/aot.log" 2>&1 ||
	{ cat "$work/aot.log" >&2; exit 1; }
for family in none aot; do
	status=0
	HL_GC_CARDS_TEST_DROP=$family HL_GC_CARDS_VERIFY=1 HL_GC_CARDS_FILE="$work/aot-cards" HL_GC_STRESS=89 \
		"$work/aot/main" >"$work/out" 2>"$work/err" || status=$?
	if [ "$status" != 0 ] || ! grep -q '^stores checked ' "$work/out"; then
		echo "FAIL: the program compiled ahead of time (dropping $family) exit $status" >&2
		cat "$work/out" "$work/err" >&2
		exit 1
	fi
	missed=$(grep -c '^GC-CARDS-MISS' "$work/aot-cards" || true)
	if { [ $family = none ] && [ "$missed" != 0 ]; } || { [ $family = aot ] && [ "$missed" = 0 ]; }; then
		echo "FAIL: compiled ahead of time, dropping $family gave $missed misses" >&2
		grep '^GC-CARDS-MISS' "$work/aot-cards" >&2 || true
		exit 1
	fi
done
printf '%s\n' 'PASS: every store of a young value into an old block went through the card barrier, with and without stress collections, and dropping the barrier, or any one family of it, is caught, compiled ahead of time too'
