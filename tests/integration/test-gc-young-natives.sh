#!/usr/bin/env bash
# Young collections and the natives Haxeon's own programs run (docs/design/GENERATIONAL_NURSERY_GC.md, "Natives"). Every young
# collection is checked against a full mark (HL_GC_YOUNG_VERIFY=2 stops at the first live block the young one missed).
#
#   - The runtime's natives (native/runtime) that allocate while they fill a block: a collection inside one makes the block
#     old, so a store that skips the write barrier loses what it stored. Directory listings did.
#   - A program over haxeon-http, haxeon-platform and a package with a .hdll of its own, compiled ahead of time and on the JIT:
#     young collections turn on by themselves with those libraries loaded, and stay off when the .hdll does not declare that
#     its stores take the barrier.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
source "$root/scripts/lib/env.sh"
haxeon_require_hashlink
if [[ $(uname -sm) != "Linux x86_64" ]]; then
	echo "SKIP: young collections turn themselves on for programs compiled ahead of time on Linux x86-64 only"
	exit 0
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-gc-young-natives.XXXXXX")
trap 'rm -rf "$work"' EXIT
fail() {
	echo "FAIL: $1" >&2
	shift
	for file in "$@"; do [ ! -s "$file" ] || tail -n 40 "$file" >&2; done
	exit 1
}
count() { grep -c "$1" "$2" || true; }

"$root/scripts/haxeon" -cp "$root/tests/fixtures/gc-runtime-stores" -main Main -hl "$work/stores.hl" >"$work/compile.log" 2>&1 ||
	fail "the runtime's stores do not compile" "$work/compile.log"
for stress in 0 89 7; do
	for threads in 1 4; do
		rm -rf "$work/listed"
		mkdir "$work/listed"
		HL_GC_YOUNG=1 HL_GC_YOUNG_VERIFY=2 HL_GC_YOUNG_TRIGGER=65536 HL_GC_MIN_TRIGGER=262144 HL_GC_STRESS=$stress \
			HL_GC_THREADS=$threads HL_GC_YOUNG_LOG="$work/log" haxeon_timeout 60 "$haxeon_hl" "$work/stores.hl" "$work/listed" \
			>"$work/out" 2>"$work/err" && grep -q '^runtime stores checked ' "$work/out" ||
			fail "the runtime's stores (stress $stress, $threads mark threads)" "$work/out" "$work/err"
		young=$(count '^GC-YOUNG,.*full=0' "$work/log")
		[ "$young" -ge 3 ] || fail "expected young collections (stress $stress), saw $young"
	done
done

fixture=$root/tests/fixtures/gc-young-packages
mkdir -p "$work/app/src"
cp "$fixture/app/Main.hx" "$work/app/src/"
cp -R "$fixture/cells" "$work/cells"
cat >"$work/app/haxeon.toml" <<TOML
version = 1
entry = "Main"
sourceRoots = ["src"]
target = "host"
outputDir = "build"

[package]
name = "gc-young-packages"

[dependencies]
haxeon-http = { path = "$root/packages/http" }
haxeon-platform = { path = "$root/packages/platform" }
cells = { path = "../cells" }
TOML
build() {
	"$root/scripts/haxeon" build --build-mode=release --project "$work/app/haxeon.toml" "$@" >"$work/build.log" 2>&1 ||
		fail "the program over the packages does not build" "$work/build.log"
}
build
cp -R "$work/app/build/linux/bin" "$work/declared"
build --compiler-only
cp "$work/app/build/host/main.hl" "$work/main.hl"
cp -R "$work/declared" "$work/undeclared"
rm "$work/undeclared/cells.hdll"
"${CC:-cc}" -shared -fPIC -DCELLS_UNDECLARED -I "${HAXEON_SDK:-$root/out/sdk}/include" "$work/cells/native/cells.c" \
	-o "$work/undeclared/cells.hdll"

# The program on BACKEND with the libraries of DIRECTORY, switching young collections on and off throughout.
run() {
	local backend=$1 directory=$2 command=("$work/$2/gc-young-packages") young=
	if [ "$backend" = jit ]; then
		command=("$haxeon_hl" "$work/main.hl")
		young=auto
	fi
	: >"$work/log"
	LD_LIBRARY_PATH="$work/$directory:$(dirname "$haxeon_hl"):$root/out" HL_GC_YOUNG=$young HL_GC_YOUNG_AUTO_TEST=1 \
		HL_GC_YOUNG_VERIFY=2 HL_GC_YOUNG_TRIGGER=262144 HL_GC_MIN_TRIGGER=524288 HL_GC_YOUNG_LOG="$work/log" \
		haxeon_timeout 60 "${command[@]}" >"$work/out" 2>"$work/err" && grep -q '^packages checked ' "$work/out" ||
		fail "the program over the packages ($backend, $directory)" "$work/out" "$work/err"
	switched=$(count '^GC-YOUNG-AUTO,on=1' "$work/log")
	collected=$(count '^GC-YOUNG,.*full=0' "$work/log")
}
for backend in aot jit; do
	run $backend declared
	[ "$switched" -ge 1 ] && [ "$collected" -ge 10 ] ||
		fail "young collections stayed off with the packages' libraries loaded ($backend: on $switched times, $collected young)"
	run $backend undeclared
	[ "$collected" = 0 ] || fail "a library that does not declare its stores left young collections on ($backend: $collected)"
done
echo "PASS: the runtime's natives lost no block to a young collection, and young collections turn on with the packages' libraries"
