#!/usr/bin/env bash
# Line pages (vendor/hashlink/src/allocator_lines.c, the HL_GC_LINES build option) until they replace the size classes: builds
# the VM with them in a tree of its own and, with HL_GC_LINES_VERIFY checking every page each sweep, runs a program that
# keeps and drops medium pointer-free blocks of every size a line page holds (with the default collector, young collections
# and stress collections), the stores program, and the self-compile, whose output must be that of the default VM.
# Young collections run checked against a full mark, which on line pages also evacuates and so changes the page lists
# under the check, and without evacuation, which leaves unswept pages around for stale words to revive dead blocks on:
# the mark must check that a block starts where a typed slot of such a block points.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
source "$root/scripts/lib/env.sh"
haxeon_export_library_path
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-gc-lines.XXXXXX")
trap 'rm -rf "$work"' EXIT
cmake --preset release -S "$root" -B "$work/build" -DHL_GC_LINES=ON >"$work/build.log" 2>&1 &&
	cmake --build "$work/build" --target hl >>"$work/build.log" 2>&1 || { cat "$work/build.log" >&2; exit 1; }
hl=$work/build/hashlink-staging/hl
for program in gc-lines gc-card-stores; do
	"$root/scripts/haxeon" -cp "$root/tests/fixtures/$program" -main Main -hl "$work/$program.hl" >"$work/compile.log" 2>&1 ||
		{ cat "$work/compile.log" >&2; exit 1; }
done
run() {
	local label=$1 program=$2 expect=$3
	shift 3
	local status=0
	env HL_GC_LINES_VERIFY=1 HL_GC_MIN_TRIGGER=4000000 "$@" "$hl" "$work/$program.hl" >"$work/out" 2>"$work/err" || status=$?
	if [ "$status" != 0 ] || ! grep -q "^$expect " "$work/out"; then
		echo "FAIL: $program on line pages ($label) exit $status" >&2
		cat "$work/out" "$work/err" >&2
		exit 1
	fi
}
run default gc-lines "blocks checked"
run young gc-lines "blocks checked" HL_GC_YOUNG=1 HL_GC_YOUNG_VERIFY=2 HL_GC_YOUNG_TRIGGER=262144
run "young, no evacuation" gc-lines "blocks checked" HL_GC_YOUNG=1 HL_GC_YOUNG_TRIGGER=262144 HL_GC_EVAC=0
run stress gc-lines "blocks checked" HL_GC_STRESS=89
run young gc-card-stores "stores checked" HL_GC_YOUNG=1 HL_GC_YOUNG_VERIFY=2 HL_GC_YOUNG_TRIGGER=262144
HL_GC_LINES_VERIFY=1 HL_JIT_TEST_VM="$hl" bash "$root/tests/integration/test-jit-inline-allocation.sh" >"$work/jit-inline.log" 2>&1 ||
	{ cat "$work/jit-inline.log" >&2; echo "FAIL: JIT inline allocation on line pages" >&2; exit 1; }
HL_GC_LINES_VERIFY=1 HL_JIT_TEST_VM="$hl" bash "$root/tests/integration/test-jit-boxed-allocation.sh" >"$work/jit-box.log" 2>&1 ||
	{ cat "$work/jit-box.log" >&2; echo "FAIL: JIT boxed allocation on line pages" >&2; exit 1; }
compiler=$("$root/scripts/haxeon" dev tool-path compiler.driver.CompilerMain)
mode=$("$root/scripts/haxeon" dev tool-build-mode)
(cd "$root" && find src lib/portable stdlib -name '*.hx' | LC_ALL=C sort) >"$work/sources.txt"
for vm in lines default; do
	vm_path=$hl
	[ $vm = default ] && vm_path="$("$root/scripts/hashlink-path.sh")/hl"
	(cd "$root" && env HL_GC_LINES_VERIFY=1 "$vm_path" "$compiler" "--build-mode=$mode" --compat=haxe --entry=cli.CompilerExecutable \
		--root=src --root=lib/portable --root=stdlib --root=stdlib/compat "${haxeon_package_arguments[@]}" "--sources-file=$work/sources.txt" "--output=$work/compiler-$vm.hl") \
		>"$work/self-$vm.log" 2>&1 || { tail -20 "$work/self-$vm.log" >&2; echo "FAIL: the self-compile on the $vm VM" >&2; exit 1; }
done
cmp -s "$work/compiler-lines.hl" "$work/compiler-default.hl" ||
	{ echo "FAIL: the self-compile on line pages differs from the default VM's" >&2; exit 1; }
printf '%s\n' 'PASS: medium blocks on line pages keep their contents with the default collector, young collections and stress collections, every sweep checked, and the self-compile on them gives the default VM'"'"'s output'
