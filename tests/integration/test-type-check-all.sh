#!/usr/bin/env bash
# Every module of src/ and lib/portable/ type-checks, not only the ones an entry point reaches, and so does every test main of
# tests/compiler, with the class paths the test driver builds them with (tests/driver/TestRunner.hx, compileMains). A switch over an
# IR enum in a module only tests compile (IrInterpreter) once broke the wave, and a main that imports a type a change deleted or
# renamed fails here in seconds rather than in the test driver. The compiler built from these sources checks them; stock Haxe is not
# involved, so this passes code that only Haxeon accepts. The pre-push hook runs it when a push changes the compiler's sources.
#
# tests/compiler/packageroot is left out: a test compiles its files itself, with a class path of their own.
set -euo pipefail
source "$(dirname "$0")/../../scripts/lib/env.sh"
haxeon_require_hashlink
haxeon_export_library_path

work="$haxeon_suite_out/type-check-all"
mkdir -p "$work"
compiler=${HAXEON_COMPILER_HL:-$("$haxeon_root/scripts/haxeon" dev tool-path compiler.driver.CompilerMain)}
cd "$haxeon_root"
{
	find src lib/portable stdlib tests/compiler -name '*.hx' -not -path 'tests/compiler/packageroot/*'
	find tests -maxdepth 1 -name '*.hx'
} | LC_ALL=C sort > "$work/sources.txt"

started=$SECONDS
if ! "$haxeon_hl" "$compiler" --no-output --compat=haxe --root=src --root=lib/portable --root=stdlib --root=stdlib/compat \
	--root=tests --root=tests/compiler --root=tests/runtime --root=tests/tooling "${haxeon_package_arguments[@]}" \
	--check-root=src --check-root=lib/portable --check-root=tests/compiler "--sources-file=$work/sources.txt" \
	> "$work/check.log" 2>&1; then
	# The errors without the warnings, or all of it when the check itself broke.
	grep -E ': E[0-9]+: ' "$work/check.log" >&2 || tail -n 40 "$work/check.log" >&2
	echo "FAIL: a module of the compiler or a tests/compiler main does not type-check; log: $work/check.log" >&2
	exit 1
fi
modules=$(sed -n 's/^checking \([0-9]*\) modules$/\1/p' "$work/check.log")
[[ ${modules:-0} -gt 1000 ]] || { echo "FAIL: only ${modules:-no} modules were checked; log: $work/check.log" >&2; exit 1; }
echo "PASS: all $modules modules of src/, lib/portable/ and tests/compiler type-check in $((SECONDS - started)) s"
