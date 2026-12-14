#!/usr/bin/env bash
# Every module of the standard library and of each first-party package type-checks, not only what a test, an example or the
# site reaches: `haxeon doc` types a library's own modules without an entry, as the site's API build does. Widgets nothing else
# compiled once stayed broken on main until that build ran. The standard library's `std` package type-checks under strict null
# safety on both host and wasm32, as packages do by default (`haxeon doc --standard-library` states that rule; Haxe's
# compatibility modules beside it are not checked). Packages type-check for the host: most packages bind NativeKit,
# which has no Wasm build of its own. Each example with a web page (a web/ directory) also type-checks for wasm32, as the
# site builds it: code that only desktop has (std.process) otherwise breaks only the site's build. The pre-push hook runs it
# too (scripts/hooks/pre-push).
set -euo pipefail
source "$(dirname "$0")/../../scripts/lib/env.sh"

work="$haxeon_suite_out/package-modules"
mkdir -p "$work"
status=0
checked=0

check() {
	local name=$1
	shift
	if "$haxeon_root/scripts/haxeon" doc "$@" --diagnostic-format short --output "$work/$name.json" > "$work/$name.log" 2>&1; then
		checked=$((checked + 1))
	else
		cat "$work/$name.log" >&2
		echo "FAIL: a module of $name does not type-check; log: $work/$name.log" >&2
		status=1
	fi
}

check standard-library --standard-library
check standard-library-wasm32 --standard-library --target wasm32
for manifest in "$haxeon_root"/packages/*/haxeon.json "$haxeon_root"/packages/*/haxeon.toml; do
	[[ -f $manifest ]] || continue
	package=$(dirname "$manifest")
	# A package whose Haxe sources are all tests or examples has no modules of its own to check.
	find "$package" -name '*.hx' -not -path '*/tests/*' -not -path '*/examples/*' -print -quit | grep -q . || continue
	check "$(basename "$package")" --project "$manifest"
done

web=0
for page in "$haxeon_root"/packages/*/examples/*/web; do
	example=$(dirname "$page")
	name=$(basename "$example")
	if "$haxeon_root/scripts/haxeon" check --project "$example" --target wasm32 --diagnostic-format short \
		> "$work/$name-wasm32.log" 2>&1; then
		web=$((web + 1))
	else
		cat "$work/$name-wasm32.log" >&2
		echo "FAIL: web example $name does not type-check for wasm32; log: $work/$name-wasm32.log" >&2
		status=1
	fi
done

[[ $status == 0 ]] && echo "PASS: every module of the standard library (std under strict null safety, host + wasm32) and of $((checked - 2)) packages type-checks, and $web web examples for wasm32"
exit "$status"
