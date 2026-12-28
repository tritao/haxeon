#!/usr/bin/env bash
# haxeon_glob (cmake/haxeon-glob.cmake): a build sees a file added, removed or renamed, in a directory that is new too, and one
# after which nothing changed does not start CMake. The project's directory has brackets in its name, which a glob would read as a pattern.
set -euo pipefail
root_dir=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-glob.XXXXXX")
trap 'rm -rf "$work"' EXIT
project="$work/project [work]"
mkdir -p "$project/src/deep" "$project/packages/one"
touch "$project/src/a.hx" "$project/src/deep/b.hx" "$project/packages/one/haxeon.toml"
cat > "$project/CMakeLists.txt" <<CMAKE
cmake_minimum_required(VERSION 3.24)
project(glob LANGUAGES NONE)
include("$root_dir/cmake/haxeon-glob.cmake")
haxeon_glob(sources RECURSE RELATIVE "\${CMAKE_SOURCE_DIR}" "\${CMAKE_SOURCE_DIR}/src/*.hx")
haxeon_glob(manifests RELATIVE "\${CMAKE_SOURCE_DIR}" "\${CMAKE_SOURCE_DIR}/packages/*/haxeon.toml")
file(WRITE "\${CMAKE_BINARY_DIR}/found.txt" "\${sources};\${manifests}")
CMAKE
cmake -G Ninja -S "$project" -B "$work/build" > /dev/null

expect() {
	local what=$1 expected=$2 found
	cmake --build "$work/build" > "$work/log"
	found=$(<"$work/build/found.txt")
	if [[ $found != "$expected" ]]; then
		printf 'FAIL: %s: expected %s, got %s\n' "$what" "$expected" "$found" >&2
		exit 1
	fi
	cmake --build "$work/build" > "$work/log"
	if grep -qi "cmake\|glob" "$work/log"; then
		echo "FAIL: $what: a build with nothing changed starts CMake" >&2
		cat "$work/log" >&2
		exit 1
	fi
}

cd "$project"
expect "the first build" "src/a.hx;src/deep/b.hx;packages/one/haxeon.toml"
touch src/deep/c.hx
expect "an added file" "src/a.hx;src/deep/b.hx;src/deep/c.hx;packages/one/haxeon.toml"
mkdir src/new
expect "a new directory" "src/a.hx;src/deep/b.hx;src/deep/c.hx;packages/one/haxeon.toml"
touch src/new/d.hx
expect "a file in the new directory" "src/a.hx;src/deep/b.hx;src/deep/c.hx;src/new/d.hx;packages/one/haxeon.toml"
mv src/a.hx src/e.hx
expect "a renamed file" "src/deep/b.hx;src/deep/c.hx;src/e.hx;src/new/d.hx;packages/one/haxeon.toml"
rm -r src/deep
expect "a removed directory" "src/e.hx;src/new/d.hx;packages/one/haxeon.toml"
mkdir packages/two
touch packages/two/haxeon.toml
expect "a new package" "src/e.hx;src/new/d.hx;packages/one/haxeon.toml;packages/two/haxeon.toml"
echo "PASS: haxeon_glob's lists follow the files, and an unchanged tree starts no CMake"
