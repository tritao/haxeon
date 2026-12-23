#!/usr/bin/env bash
# haxeon workspace test (docs/reference/cli/build-run.md#workspace): --tag and --exclude-tag choose the projects, repeated or with
# commas; a project that does not compile or fails its tests fails the run, which says what became of each project; and
# --fail-fast starts nothing after a failure, where the default goes on.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
haxeon=$root/scripts/haxeon
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-tags.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
export HAXEON_COMPILER_SERVER=0 HAXEON_UNIT_CACHE=off

# project NAME BODY: a project whose program runs BODY.
project() {
	mkdir -p "$work/$1/src"
	printf 'version = 1\nentry = "Main"\n\n[package]\nname = "%s"\n' "$1" > "$work/$1/haxeon.toml"
	printf 'function main():Int {\n\t%s\n}\n' "$2" > "$work/$1/src/Main.hx"
}
project plain 'println("plain ran"); return 0;'
project solid 'println("solid ran"); return 0;'
project vision 'println("vision ran"); return 0;'
project both 'println("both ran"); return 0;'
project failing 'println("failing ran"); return 3;'
project uncompiled 'return "text";'
cat > "$work/tags.workspace.toml" <<'TOML'
version = 1
buildDir = "build/workspace"

[[projects]]
path = "plain/haxeon.toml"
name = "plain"

[[projects]]
path = "solid/haxeon.toml"
name = "solid"
tags = ["cadkit"]

[[projects]]
path = "vision/haxeon.toml"
name = "vision"
tags = ["opencv"]

[[projects]]
path = "both/haxeon.toml"
name = "both"
tags = ["cadkit", "opencv"]

[[projects]]
path = "failing/haxeon.toml"
name = "failing"
tags = ["bad", "fails"]

[[projects]]
path = "uncompiled/haxeon.toml"
name = "uncompiled"
tags = ["bad"]
TOML
cd "$work"

fail() {
	printf '%s\n' "$output" >&2
	echo "FAIL: $1" >&2
	exit 1
}

# expect pass|fail "PROJECT=OUTCOME ..." ARGUMENTS: whether `workspace test ARGUMENTS` succeeds, and its Projects: lines.
expect() {
	local status=pass wanted=$1 projects=$2 reported
	shift 2
	output=$("$haxeon" workspace test "$@" 2>&1) || status=fail
	[[ $status == "$wanted" ]] || fail "workspace test $* did not $wanted"
	reported=$(sed -n '/^Projects:$/,$p' <<< "$output" \
		| sed -nE 's/^  (pass|pass \(cached\)|FAIL|not run)  ([a-z]+)  ([0-9]+m )?[0-9.]+s.*$/\2=\1/p' | sed 's/ (cached)//' | paste -sd' ' -)
	[[ "$reported" == "$projects" ]] || fail "workspace test $* reported \"$reported\", not \"$projects\""
}

expect pass "solid=pass both=pass" --tag cadkit
expect pass "solid=pass vision=pass both=pass" --tag cadkit,opencv --jobs 2
[[ "$output" == *"3 passed, 0 failed"* ]] || fail "the run did not count its projects"
expect pass "solid=pass vision=pass both=pass" --tag=cadkit --tag opencv -j 2
expect pass "plain=pass" --exclude-tag cadkit,opencv,bad --workspace "$work/tags.workspace.toml"
expect pass "plain=pass" --exclude-tag cadkit --exclude-tag=opencv --skip-tag bad
expect pass "vision=pass" --tag opencv --exclude-tag cadkit
expect pass "solid=pass" --tag cadkit,opencv --only solid

# With the default, or --keep-going, every project ends, whatever fails before it.
expect fail "plain=pass solid=pass vision=pass both=pass failing=FAIL uncompiled=FAIL" --jobs 2 --no-test-cache
[[ "$output" == *"failing"*"(tests failed: failing)"* && "$output" == *"uncompiled"*"(does not compile)"* ]] || fail "the failures have no reasons"
[[ "$output" == *"4 passed, 2 failed"* ]] || fail "the run did not count its failures"
expect fail "vision=pass both=pass failing=FAIL" --tag opencv,fails --keep-going -j 1
expect fail "uncompiled=FAIL" --only uncompiled

# With --fail-fast, one job at a time, the first failure is the last action.
status=0
output=$("$haxeon" workspace test --fail-fast --jobs 1 --no-test-cache 2>&1) || status=$?
[[ $status != 0 && "$output" == *"not run  "* && "$output" == *" not run"* ]] || fail "--fail-fast ran everything, or passed"
[[ "$(grep -c '^  FAIL  ' <<< "$(sed -n '/^Projects:$/,$p' <<< "$output")")" == 1 ]] || fail "--fail-fast went on after a failure"

# What it cannot mean is an error, not a run of something else.
for bad in "--tag" "--tag a,,b" "--exclude-tag=" "--jobs 0" "-j none" "--tags cadkit" "--tag nothing-has-this"; do
	# shellcheck disable=SC2086
	if output=$("$haxeon" workspace test $bad 2>&1); then
		fail "workspace test $bad passed"
	fi
done
echo "PASS: workspace test chooses projects by tag, reports each, and stops or goes on after a failure"
