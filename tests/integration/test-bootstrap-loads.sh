#!/usr/bin/env bash
# The checked-in compiler (bootstrap/compiler.hl) is what `haxeon build --self-hosted` runs and what `haxeon dev bootstrap` refreshes
# the next one from. Whether it is still the compiler's fixed point is not checked here (that holds only until the next compiler
# change; `haxeon dev bootstrap --self` checks it). That it can still do both is: it loads on this checkout's VM, compiles a program
# that runs, and builds the compiler from these sources into one that does too. A runtime native the VM no longer has fails the
# first; a standard library that needs a newer compiler fails the second. Refresh it with `scripts/haxeon dev bootstrap`.
set -euo pipefail

repo_dir="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
source "$repo_dir/scripts/lib/env.sh"
haxeon_require_hashlink

# compiles_add COMPILER LABEL [EXTRA_ARGS...]: COMPILER builds tests/programs/add.hx, which exits with 42.
compiles_add() {
	local compiler="$1"
	local label="$2"
	shift 2
	if ! "$haxeon_hl" "$compiler" --entry=add --root="$repo_dir/tests/programs" "$@" --output="$work/add.hl" \
		"$repo_dir/tests/programs/add.hx" > "$work/compile.log" 2>&1; then
		cat "$work/compile.log" >&2
		echo "FAIL: $label does not load or compile on this VM; refresh it with scripts/haxeon dev bootstrap" >&2
		exit 1
	fi
	local status=0
	"$haxeon_hl" "$work/add.hl" > "$work/run.log" 2>&1 || status=$?
	if [[ "$status" != 42 ]]; then
		cat "$work/run.log" >&2
		echo "FAIL: the program $label compiled exited with $status, not 42; refresh it with scripts/haxeon dev bootstrap" >&2
		exit 1
	fi
}

compiles_add "$repo_dir/bootstrap/compiler.hl" "bootstrap/compiler.hl" --root="$repo_dir/stdlib/compat"
(cd "$repo_dir" && find src lib stdlib -name '*.hx' | LC_ALL=C sort) > "$work/sources.txt"
if ! (cd "$repo_dir" && "$haxeon_hl" bootstrap/compiler.hl --build-mode=release --compat=haxe --entry=compiler.driver.CompilerMain \
	--root=src --root=stdlib --root=stdlib/compat --sources-file="$work/sources.txt" --output="$work/compiler.hl") > "$work/build.log" 2>&1; then
	tail -n 40 "$work/build.log" >&2
	echo "FAIL: bootstrap/compiler.hl does not build the compiler from these sources; refresh it with scripts/haxeon dev bootstrap" >&2
	exit 1
fi
compiles_add "$work/compiler.hl" "the compiler bootstrap/compiler.hl built from these sources"
echo "PASS: bootstrap/compiler.hl loads on this VM, compiles a program that runs, and builds the compiler from these sources"
