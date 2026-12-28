#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
source "$repo_dir/scripts/lib/env.sh"
fixture=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-cmake-libraries.XXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
mkdir -p "$fixture/tiny/native" "$fixture/tiny/ffi" "$fixture/tiny/src" "$fixture/app/src"

cat > "$fixture/tiny/haxeon.toml" <<'TOML'
version = 1
sourceRoots = ["src"]
target = "host"

[package]
name = "tiny"

[ffi]
interfaces = ["ffi/alpha.hxi", "ffi/beta.hxi"]

[native.cmake]
source = "native"
target = "tiny_native"
libraries = ["tiny_alpha", "tiny_beta"]
inputs = ["native/CMakeLists.txt", "native/alpha.c", "native/beta.c"]
TOML
cat > "$fixture/tiny/native/CMakeLists.txt" <<'CMAKE'
cmake_minimum_required(VERSION 3.21)
project(tiny_native LANGUAGES C)
add_library(tiny_alpha SHARED alpha.c)
set_target_properties(tiny_alpha PROPERTIES VERSION 1.0 SOVERSION 1)
add_library(tiny_beta SHARED beta.c)
target_link_libraries(tiny_beta PRIVATE tiny_alpha)
add_custom_target(tiny_native DEPENDS tiny_alpha tiny_beta)
CMAKE
echo 'int tiny_alpha(void) { static int calls = 0; return ++calls; }' > "$fixture/tiny/native/alpha.c"
echo 'extern int tiny_alpha(void); int tiny_beta(void) { return 40 + tiny_alpha(); }' > "$fixture/tiny/native/beta.c"
cat > "$fixture/tiny/ffi/alpha.hxi" <<'HXI'
interface TinyAlpha @target("portable-abi64") @library("tiny_alpha") {
  extern fn tiny_alpha() -> i32;
}
HXI
cat > "$fixture/tiny/ffi/beta.hxi" <<'HXI'
interface TinyBeta @target("portable-abi64") @library("tiny_beta") {
  extern fn tiny_beta() -> i32;
}
HXI
cat > "$fixture/app/haxeon.toml" <<'TOML'
version = 1
entry = "Main"
sourceRoots = ["src"]
target = "host"

[package]
name = "tiny-app"

[dependencies]
tiny = { path = "../tiny" }
TOML
cat > "$fixture/app/src/Main.hx" <<'HX'
class Main {
  static function main():Int {
    var first = TinyAlpha.tiny_alpha();
    return first + TinyBeta.tiny_beta();
  }
}
HX

run_expected() {
  local expected=$1
  set +e
  "$repo_dir/scripts/haxeon" run --verbosity=normal --project="$fixture/app/haxeon.toml" >"$fixture/run.log" 2>&1
  local status=$?
  set -e
  if [[ $status -ne $expected ]]; then
    cat "$fixture/run.log" >&2
    echo "expected aggregate library call to return $expected, got $status" >&2
    exit 1
  fi
}

run_expected 43
output="$fixture/app/build/host/native/tiny"
test -s "$output/$(haxeon_shared_library tiny_alpha)"
test -s "$output/$(haxeon_shared_library tiny_beta)"
test ! -e "$output/tiny.hdll"
"$repo_dir/scripts/haxeon" build --verbosity=normal --project="$fixture/app/haxeon.toml" >"$fixture/rebuild.log" 2>&1
if ! grep -q 'native-cmake-configure:tiny.*clean (fingerprint match)' "$fixture/rebuild.log" ||
    ! grep -q 'compile-project:tiny-app.*clean (fingerprint match)' "$fixture/rebuild.log"; then
  cat "$fixture/rebuild.log" >&2
  exit 1
fi

# CMake must recreate a missing secondary output; bytecode does not need recompilation.
rm -- "$output/$(haxeon_shared_library tiny_beta)"
run_expected 43
test -s "$output/$(haxeon_shared_library tiny_beta)"
grep -q 'compile-project:tiny-app.*clean (fingerprint match)' "$fixture/run.log"

# Delegation must still notice changes in CMake's own dependency graph.
echo 'extern int tiny_alpha(void); int tiny_beta(void) { return 41 + tiny_alpha(); }' > "$fixture/tiny/native/beta.c"
run_expected 44
grep -q 'compile-project:tiny-app.*clean (fingerprint match)' "$fixture/run.log"

# A variant is another build of the same libraries, which only the root project picks.
mkdir -p "$fixture/tiny/small"
sed 's/tiny_native/tiny_small/' "$fixture/tiny/native/CMakeLists.txt" > "$fixture/tiny/small/CMakeLists.txt"
cp "$fixture/tiny/native/alpha.c" "$fixture/tiny/small/alpha.c"
echo 'extern int tiny_alpha(void); int tiny_beta(void) { return 60 + tiny_alpha(); }' > "$fixture/tiny/small/beta.c"
cat >> "$fixture/tiny/haxeon.toml" <<'TOML'

[native.variants.small.cmake]
source = "small"
target = "tiny_small"
libraries = ["tiny_alpha", "tiny_beta"]
TOML
run_expected 44
cp "$fixture/app/haxeon.toml" "$fixture/app/plain.toml"
printf '\n[nativeVariants]\ntiny = "small"\n' >> "$fixture/app/haxeon.toml"
run_expected 63
expect_refused() {
  cp "$fixture/app/plain.toml" "$fixture/app/haxeon.toml"
  printf '\n[nativeVariants]\n%s\n' "$1" >> "$fixture/app/haxeon.toml"
  if "$repo_dir/scripts/haxeon" build --project="$fixture/app/haxeon.toml" >"$fixture/variant.log" 2>&1; then
    echo "expected nativeVariants $1 to be refused" >&2
    exit 1
  fi
  if ! grep -q "$2" "$fixture/variant.log"; then
    cat "$fixture/variant.log" >&2
    exit 1
  fi
}
expect_refused 'tiny = "large"' 'large'
expect_refused 'absent = "small"' 'absent'
cp "$fixture/app/plain.toml" "$fixture/app/haxeon.toml"
run_expected 44

# Packages say what they use of the libraries, and the smallest variant that has all of it is built.
cp "$fixture/tiny/haxeon.toml" "$fixture/tiny/plain.toml"
perl -0pi -e 's/\[native\.cmake\]/[native]\nfeatures = ["io", "ui"]\n\n[native.cmake]/; s/\[native\.variants\.small\.cmake\]/[native.variants.small]\nfeatures = ["io"]\n\n[native.variants.small.cmake]/' \
  "$fixture/tiny/haxeon.toml"
run_expected 44
mkdir -p "$fixture/server/src" "$fixture/window/src"
for name in server window; do
  feature=io
  [[ $name == server ]] || feature=ui
  printf 'version = 1\nsourceRoots = ["src"]\ntarget = "host"\n\n[package]\nname = "%s"\n\n[dependencies]\ntiny = { path = "../tiny" }\n\n[nativeFeatures]\ntiny = ["%s"]\n' \
    "$name" "$feature" > "$fixture/$name/haxeon.toml"
done
depend_on() {
  sed '/^tiny = /d' "$fixture/app/plain.toml" > "$fixture/app/haxeon.toml"
  for name in "$@"; do echo "$name = { path = \"../$name\" }" >> "$fixture/app/haxeon.toml"; done
}
depend_on server
run_expected 63
depend_on server window
run_expected 44
depend_on server tiny
run_expected 44
depend_on server
printf '\n[nativeFeatures]\ntiny = ["sound"]\n' >> "$fixture/app/haxeon.toml"
if "$repo_dir/scripts/haxeon" build --project="$fixture/app/haxeon.toml" >"$fixture/feature.log" 2>&1; then
  echo "expected an unknown native feature to be refused" >&2
  exit 1
fi
grep -q 'sound' "$fixture/feature.log" || { cat "$fixture/feature.log" >&2; exit 1; }
cp "$fixture/tiny/plain.toml" "$fixture/tiny/haxeon.toml"
cp "$fixture/app/plain.toml" "$fixture/app/haxeon.toml"

# A target that succeeds without producing a promised library is a failed build.
# perl, not sed -i: macOS's sed takes the next argument as a backup suffix.
perl -pi -e 's/"tiny_alpha", "tiny_beta"/"tiny_alpha", "tiny_beta", "never_built"/' "$fixture/tiny/haxeon.toml"
if "$repo_dir/scripts/haxeon" build --verbosity=normal --project="$fixture/app/haxeon.toml" >"$fixture/missing.log" 2>&1; then
  echo "expected a missing declared library to fail the build" >&2
  exit 1
fi
grep -q "did not produce required output .*$(haxeon_shared_library never_built)" "$fixture/missing.log"
echo "PASS: aggregate CMake targets share linked library state, repair outputs, have variants, and reject incomplete builds"
