#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
source "$repo_dir/scripts/lib/env.sh"
sdk=${HAXEON_SDK:-$repo_dir/out/sdk}
project_dir=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-cmake-package.XXXXXX")
trap 'rm -rf -- "$project_dir"' EXIT

mkdir -p "$project_dir/app/src" "$project_dir/foo/src" "$project_dir/foo/native"
printf '%s\n' '{"version":1,"package":{"name":"foo"},"sourceRoots":["src"],"native":{"cmake":{"source":"native","target":"foo"}}}' > "$project_dir/foo/haxeon.json"
printf '%s\n' 'cmake_minimum_required(VERSION 3.16)' 'project(foo C)' 'add_library(foo SHARED foo.c)' 'set_target_properties(foo PROPERTIES PREFIX "" OUTPUT_NAME "foo" SUFFIX ".hdll" LIBRARY_OUTPUT_DIRECTORY "${HAXEON_NATIVE_OUTPUT_DIR}" RUNTIME_OUTPUT_DIRECTORY "${HAXEON_NATIVE_OUTPUT_DIR}")' > "$project_dir/foo/native/CMakeLists.txt"
printf '%s\n' 'int foo_value(void) {' '    return 42;' '}' > "$project_dir/foo/native/foo.c"
printf '%s\n' '{"version":1,"package":{"name":"app"},"entry":"Main","sourceRoots":["src"],"dependencies":{"foo":{"path":"../foo"}}}' > "$project_dir/app/haxeon.json"
printf '%s\n' 'package app;' '' 'function main():Int' '    return 0;' > "$project_dir/app/src/Main.hx"

# Package build trees live in the native cache, not under the project's build directory; a cache of its own keeps this run's trees findable and its own.
export HAXEON_NATIVE_CACHE="$project_dir/native-cache"

run_cli() {
	HAXEON_SDK="$sdk" HAXEON_COMPILER_SOURCE="$repo_dir/src" haxeon_source_cli "$@"
}

plan_output=$(run_cli build --verbosity normal --project "$project_dir/app/haxeon.json" --plan)
[[ "$plan_output" == *"Configure CMake package foo"* ]]
[[ "$plan_output" == *"Build CMake target foo"* ]]
[[ "$plan_output" == *"foo:NativeSharedLibrary"* ]]
first_output=$(run_cli build --verbosity normal --project "$project_dir/app/haxeon.json" 2>&1)
printf '%s\n' "$first_output"
test -s "$project_dir/app/build/host/native/foo/foo.hdll"
# The project reads HAXEON_NATIVE_OUTPUT_DIR but not HAXEON_TARGET; the configure does not warn about the one it leaves.
[[ "$first_output" == *"Configuring done"* ]]
[[ "$first_output" != *"Manually-specified variables were not used"* ]]
second_output=$(run_cli build --verbosity normal --project "$project_dir/app/haxeon.json")
[[ "$second_output" == *"native-cmake-configure:foo"*"clean (fingerprint match)"* ]]
grep -Eq '^\[native-cmake-build:[^]]+\] Build CMake target foo -> ' <<<"$second_output"
if grep -Eq '^\[native-cmake-build:[^]]+\] clean \(fingerprint match\)$' <<<"$second_output"; then
	echo "expected the delegated CMake build to run on each build" >&2
	exit 1
fi
[[ "$second_output" == *"compile-project:"*"clean (fingerprint match)"* ]]
# CMake owns implementation/header dependencies, even without native.cmake.inputs.
printf '%s\n' '#define VALUE 43' > "$project_dir/foo/native/value.h"
printf '%s\n' '#include "value.h"' 'int foo_value(void) { return VALUE; }' > "$project_dir/foo/native/foo.c"
changed_output=$(run_cli build --verbosity normal --project "$project_dir/app/haxeon.json")
[[ "$changed_output" == *"compile-project:"*"clean (fingerprint match)"* ]]
python3 - "$project_dir/app/build/host/native/foo/foo.hdll" <<'PYTEST'
import ctypes, sys
assert ctypes.CDLL(sys.argv[1]).foo_value() == 43
PYTEST
printf '%s\n' '#define VALUE 47' > "$project_dir/foo/native/value.h"
run_cli build --verbosity normal --project "$project_dir/app/haxeon.json"
python3 - "$project_dir/app/build/host/native/foo/foo.hdll" <<'PYTEST'
import ctypes, sys
assert ctypes.CDLL(sys.argv[1]).foo_value() == 47
PYTEST
rm "$project_dir/app/build/host/native/foo/foo.hdll"
run_cli build --verbosity normal --project "$project_dir/app/haxeon.json"
test -s "$project_dir/app/build/host/native/foo/foo.hdll"

# A package whose CMake source moves keeps its build directory, and CMake rejects the cache the old source generated.
mv "$project_dir/foo/native" "$project_dir/foo/cmake"
printf '%s\n' '{"version":1,"package":{"name":"foo"},"sourceRoots":["src"],"native":{"cmake":{"source":"cmake","target":"foo"}}}' > "$project_dir/foo/haxeon.json"
rm "$project_dir/app/build/host/native/foo/foo.hdll"
run_cli build --verbosity normal --project "$project_dir/app/haxeon.json"
test -s "$project_dir/app/build/host/native/foo/foo.hdll"

# Native compiles go through ccache when it is installed, keyed by paths relative to the project root, and not with HAXEON_CCACHE=0.
cache_of() {
	local cache
	cache=$(find "$1" -name CMakeCache.txt -path '*foo*' | head -1)
	[[ -n $cache ]] || { echo "no CMakeCache.txt for foo under $1" >&2; return 1; }
	grep -h '^CMAKE_CXX_COMPILER_LAUNCHER:' "$cache" || true
}
if command -v ccache >/dev/null 2>&1; then
	[[ "$(cache_of "$HAXEON_NATIVE_CACHE")" == *ccache* ]]
fi
off_dir=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-cmake-no-ccache.XXXXXX")
trap 'rm -rf -- "$project_dir" "$off_dir"' EXIT
cp -r "$project_dir/app" "$project_dir/foo" "$off_dir/"
rm -rf "$off_dir/app/build"
HAXEON_NATIVE_CACHE="$off_dir/native-cache" HAXEON_CCACHE=0 run_cli build --verbosity normal --project "$off_dir/app/haxeon.json"
test -s "$off_dir/app/build/host/native/foo/foo.hdll"
[[ -n "$(find "$off_dir/native-cache" -name CMakeCache.txt -path '*foo*')" && -z "$(cache_of "$off_dir/native-cache")" ]]

echo "PASS: CMake native provider configures and builds a coarse package target"
