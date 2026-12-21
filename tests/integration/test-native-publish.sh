#!/usr/bin/env bash
set -euo pipefail

root_dir=$(cd "$(dirname "$0")/../.." && pwd)
fixture=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-native-publish.XXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
mkdir -p "$fixture/from" "$fixture/to"

printf 'first\n' > "$fixture/from/libfirst.so"
ln -s libfirst.so "$fixture/from/libfirst.so.1"
printf 'unrelated\n' > "$fixture/to/foreign.hdll"
cmake -DFROM="$fixture/from" -DTO="$fixture/to" -P "$root_dir/cmake/haxeon-publish.cmake"
test "$(cat "$fixture/to/libfirst.so")" = first
test -L "$fixture/to/libfirst.so.1"
test "$(readlink "$fixture/to/libfirst.so.1")" = libfirst.so

rm "$fixture/from/libfirst.so"
rm "$fixture/from/libfirst.so.1"
printf 'second\n' > "$fixture/from/libsecond.so"
cmake -DFROM="$fixture/from" -DTO="$fixture/to" -P "$root_dir/cmake/haxeon-publish.cmake"
test ! -e "$fixture/to/libfirst.so"
test "$(cat "$fixture/to/libsecond.so")" = second
test "$(cat "$fixture/to/.haxeon-published")" = libsecond.so
test "$(cat "$fixture/to/foreign.hdll")" = unrelated

# With -DLINK=1 on POSIX, regular libraries are symlinked into FROM, relative soname links stay relative,
# stale cmake-ninja/ and cmake/ build trees containing CMakeCache.txt are pruned, and shipping from the linked
# directory without -DLINK=1 dereferences absolute symlinks into regular copied files.
if [[ $(uname -s) != *MINGW* && $(uname -s) != *CYGWIN* && $(uname -s) != *MSYS* ]]; then
  mkdir -p "$fixture/linked/cmake-ninja" "$fixture/linked/cmake" "$fixture/linked/keep" "$fixture/shipped"
  printf 'CMAKE_HOME_DIRECTORY:INTERNAL=/old\n' > "$fixture/linked/cmake-ninja/CMakeCache.txt"
  printf 'CMAKE_HOME_DIRECTORY:INTERNAL=/old\n' > "$fixture/linked/cmake/CMakeCache.txt"
  printf 'keep\n' > "$fixture/linked/keep/note.txt"
  ln -s libsecond.so "$fixture/from/libsecond.so.1"

  cmake -DFROM="$fixture/from" -DTO="$fixture/linked" -DLINK=1 -P "$root_dir/cmake/haxeon-publish.cmake"
  test -L "$fixture/linked/libsecond.so"
  test "$(readlink "$fixture/linked/libsecond.so")" = "$fixture/from/libsecond.so"
  test -L "$fixture/linked/libsecond.so.1"
  test "$(readlink "$fixture/linked/libsecond.so.1")" = libsecond.so
  test ! -e "$fixture/linked/cmake-ninja"
  test ! -e "$fixture/linked/cmake"
  test "$(cat "$fixture/linked/keep/note.txt")" = keep

  cmake -DFROM="$fixture/linked" -DTO="$fixture/shipped" -P "$root_dir/cmake/haxeon-publish.cmake"
  test ! -L "$fixture/shipped/libsecond.so"
  test "$(cat "$fixture/shipped/libsecond.so")" = second
  test -L "$fixture/shipped/libsecond.so.1"
  test "$(readlink "$fixture/shipped/libsecond.so.1")" = libsecond.so
fi
echo 'PASS: native publication replaces its own libraries and preserves other files'
