#!/usr/bin/env bash
# Direct C calls (docs/adr/0017-typed-native-calls.md, step 2): tests/ffi/direct-calls.hx calls a C function of every scalar shape
# through tests/ffi/direct_calls.hxi, on the VM and compiled ahead of time (hlc); each shape must give C's values and allocate
# nothing, and a plain call must run in the GC's blocking mode and a `@nonBlocking` one outside it. The fixture library is found by
# its name, as a package's library is; tests/ffi/missing_calls.hxi names one that is not there, which only a call to it may fail
# on.
set -euo pipefail
root_dir=$(cd "$(dirname "$0")/../.." && pwd)
source "$root_dir/scripts/lib/env.sh"
source "$root_dir/scripts/lib/haxeon-compiler.sh"
"$root_dir/scripts/build-native.sh"
work=$haxeon_suite_out/direct-c-calls
rm -rf "$work"
mkdir -p "$work"
case "$(uname -s)" in
	Darwin) cc -dynamiclib "$root_dir/tests/native/direct_call_fixture.c" -o "$work/libdirect_call_fixture.dylib" ;;
	MINGW* | MSYS* | CYGWIN*) cc -shared "$root_dir/tests/native/direct_call_fixture.c" -o "$work/direct_call_fixture.dll" ;;
	*) cc -shared -fPIC -O2 "$root_dir/tests/native/direct_call_fixture.c" -o "$work/libdirect_call_fixture.so" ;;
esac
export LD_LIBRARY_PATH="$work${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export DYLD_LIBRARY_PATH="$work${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
export PATH="$work:$PATH"
sources=(--entry=direct-calls --root=tests/ffi --root=stdlib --ffi-interface=tests/ffi/direct_calls.hxi
	--ffi-interface=tests/ffi/missing_calls.hxi tests/ffi/direct-calls.hx)

# Runs a build of the program; it exits with 42 when every shape passed.
check() {
	local label=$1 status=0
	shift
	"$@" > "$work/$label.out" 2>&1 || status=$?
	cat "$work/$label.out"
	if [[ $status -ne 42 ]]; then
		echo "FAIL: direct C calls on $label exited with $status" >&2
		exit 1
	fi
}

haxeon_compile --output="$work/direct-calls.hl" "${sources[@]}"
check hl "$haxeon_hl" "$work/direct-calls.hl"

ninja=ninja
for pinned in "$root_dir/.tools/ninja/ninja" "$root_dir/.tools/ninja/ninja.exe"; do
	if [[ -x $pinned ]]; then ninja=$pinned; fi
done
haxeon_compile --target=hlc --build-mode=release --output="$work/hlc/direct-calls" "${sources[@]}"
# EXPORTS, as the fixture asks the VM in the executable whether the thread is blocking.
cmake -S "$root_dir/cmake/aot" -B "$work/hlc/build" -G Ninja -DCMAKE_MAKE_PROGRAM="$ninja" \
	-DHaxeon_DIR="${HAXEON_SDK:-$root_dir/out/sdk}/cmake" -DC_SOURCES="$work/hlc/direct-calls.c" \
	-DOUTPUT="$work/hlc/direct-calls" -DDEVELOPMENT=OFF -DEXPORTS=ON > "$work/hlc-build.log" 2>&1
cmake --build "$work/hlc/build" >> "$work/hlc-build.log" 2>&1 || { cat "$work/hlc-build.log"; exit 1; }
check hlc "$work/hlc/direct-calls"
echo "direct C calls: every shape on hl and hlc"
