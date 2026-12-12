#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
source "$repo_dir/scripts/lib/env.sh"
sdk=${HAXEON_SDK:-$repo_dir/out/sdk}
project_dir=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-native-package.XXXXXX")
trap 'rm -rf -- "$project_dir"' EXIT

cp -R "$repo_dir/tests/fixtures/build/native-package/." "$project_dir/"

run_cli() {
	HAXEON_SDK="$sdk" HAXEON_COMPILER_SOURCE="$repo_dir/src" haxeon_source_cli "$@"
}

# Applies a sed expression to a file in place, in the form GNU and BSD sed both take.
edit_file() {
	sed -i.bak "$1" "$2"
	rm -f "$2.bak"
}

plan_output=$(run_cli build --verbosity normal --project "$project_dir/app/haxeon.toml" --plan --explain --timings)
[[ "$plan_output" == *"foo:NativeSharedLibrary"* ]]
[[ "$plan_output" != *"foo:NativeStaticLibrary"* ]]
[[ "$plan_output" == *"Compile C"* ]]
[[ "$plan_output" == *"Link shared library foo"* ]]
[[ "$plan_output" == *"Compile Haxe package"* ]]
[[ "$plan_output" == *"Build explanation:"* ]]
[[ "$plan_output" == *"inputs:"* && "$plan_output" == *"outputs:"* ]]
[[ "$plan_output" == *"Timings:"* ]]

run_cli build --verbosity normal --project "$project_dir/app/haxeon.toml" --jobs 4
test -s "$project_dir/app/build/host/main.hl"
test -s "$project_dir/app/build/host/native/foo/foo.hdll"
test -s "$project_dir/app/build/host/native/foo/foo.o"
test -s "$project_dir/app/build/host/native/foo/extra.o"
# foo's own FFI import names the library its sources link, not the libfoo a logical name would load.
grep -q '@library("foo.hdll")' "$project_dir/app/build/host/native/foo/ffi/extra/extra.hxi"

set +e
run_cli run --verbosity normal --project "$project_dir/app/haxeon.toml"
run_status=$?
set -e
if [[ $run_status -ne 42 ]]; then
	echo "expected native package program to return 42, got $run_status" >&2
	exit 1
fi

edit_file 's/return Foo.answer()/return Foo.answer() + 1/' "$project_dir/app/src/Main.hx"
haxe_edit_output=$(run_cli build --verbosity normal --project "$project_dir/app/haxeon.toml")
[[ "$haxe_edit_output" == *"native-compile:"*"clean (fingerprint match)"* ]]
[[ "$haxe_edit_output" == *"native-link:"*"clean (fingerprint match)"* ]]

edit_file 's/return FOO_ANSWER/return 41/' "$project_dir/foo/native/foo.c"
native_edit_output=$(run_cli build --verbosity normal --project "$project_dir/app/haxeon.toml")
[[ "$native_edit_output" == *"Compile C"* ]]
[[ "$native_edit_output" == *"native/foo.c] Compile C"* ]]
[[ "$native_edit_output" == *"native/extra.c] clean (fingerprint match)"* ]]
[[ "$native_edit_output" == *"Link shared library foo"* ]]

edit_file 's/return 41/return FOO_ANSWER/' "$project_dir/foo/native/foo.c"
edit_file 's/#define FOO_ANSWER 42/#define FOO_ANSWER 43/' "$project_dir/foo/native/include/foo.h"
header_edit_output=$(run_cli build --verbosity normal --project "$project_dir/app/haxeon.toml")
[[ "$header_edit_output" == *"native/foo.c] Compile C"* ]]
[[ "$header_edit_output" == *"native/extra.c] clean (fingerprint match)"* ]]
[[ "$header_edit_output" == *"Link shared library foo"* ]]

edit_file 's/return FOO_ANSWER/return (/' "$project_dir/foo/native/foo.c"
set +e
native_failure_output=$(run_cli build --verbosity normal --project "$project_dir/app/haxeon.toml" 2>&1)
native_failure_status=$?
set -e
if [[ $native_failure_status -eq 0 ]]; then
	echo "expected an invalid native source to fail the build" >&2
	exit 1
fi
[[ "$native_failure_output" == *"foo.c"* ]]
[[ "$native_failure_output" == *"error:"* ]]

echo "PASS: local Haxe and native package build, run, fingerprints, and compiler diagnostics"
