#!/usr/bin/env bash
# Concurrent marking (HL_GC_CONCURRENT_MARK=1): four threads moving a fixed population of nodes between the places that
# hold them while marks run (tests/fixtures/gc-concurrent-mark), with the verifier checking every remark against a mark
# from scratch: on one, two and four mark workers and one and four stop-the-world mark threads, with explicit collections
# marking with the world stopped, and compiled ahead of time. A store whose barrier misses what it overwrote is reported
# as a miss, or frees a node the program then finds lost or corrupt; with the barrier dropped the verifier and the
# program must notice. The same program turns concurrent marking on and off while it runs (Collector.setConcurrentMark),
# exercising code compiled before the first concurrent mark.
# The natives of tests/fixtures/gc-native-threads run under the verifier too. Last, the longest
# stop-the-world pause of a concurrent run must be shorter than the default collector's on the same program.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
source "$root/scripts/lib/env.sh"
haxeon_require_hashlink
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-gc-concurrent-mark.XXXXXX")
trap 'rm -rf "$work"' EXIT
for fixture in gc-concurrent-mark gc-native-threads; do
	"$root/scripts/haxeon" -cp "$root/tests/fixtures/$fixture" -main Main -hl "$work/$fixture.hl" >"$work/compile.log" 2>&1 ||
		{ cat "$work/compile.log" >&2; exit 1; }
done
# Compiled ahead of time, the program's stores take the barrier through gc_write.h's helpers.
root_dir=$root
source "$root/scripts/lib/haxeon-compiler.sh"
ninja=ninja
for pinned in "$root/.tools/ninja/ninja" "$root/.tools/ninja/ninja.exe"; do
	if [[ -x $pinned ]]; then ninja=$pinned; fi
done
(cd "$root" && haxeon_compile --target=hlc --build-mode=release --output="$work/aot/main" --entry=Main \
	--root=tests/fixtures/gc-concurrent-mark --root=stdlib tests/fixtures/gc-concurrent-mark/Main.hx) >"$work/aot.log" 2>&1 &&
	cmake -S "$root/cmake/aot" -B "$work/aot/build" -G Ninja -DCMAKE_MAKE_PROGRAM="$ninja" \
		-DHaxeon_DIR="${HAXEON_SDK:-$root/out/sdk}/cmake" -DC_SOURCES="$work/aot/main.c" -DOUTPUT="$work/aot/main" \
		-DDEVELOPMENT=OFF >>"$work/aot.log" 2>&1 && cmake --build "$work/aot/build" >>"$work/aot.log" 2>&1 ||
	{ cat "$work/aot.log" >&2; exit 1; }
run() {
	local fixture=$1
	shift
	local program=("$haxeon_hl" "$work/$fixture.hl")
	[ "$fixture" = aot ] && program=("$work/aot/main")
	env HL_GC_MIN_TRIGGER=4194304 "$@" "${program[@]}" >"$work/out" 2>"$work/err"
}
# The longest pause in an HL_GC_TIMELINE file, in microseconds.
max_pause() {
	awk '$1 == "S" { s = $2 } $1 == "s" && s != "" { d = $2 - s; if( d > m ) m = d; s = "" } END { printf "%d\n", m / 1000 }' "$1"
}
check() {
	local what=$1 fixture=$2 expect=$3
	shift 3
	local status=0
	rm -f "$work/log"
	run "$fixture" HL_GC_CONCURRENT_MARK=1 HL_GC_CONCURRENT_VERIFY=2 HL_GC_CONCURRENT_LOG="$work/log" "$@" || status=$?
	if [ "$status" != 0 ] || ! grep -q "$expect" "$work/out" || grep -q '^GC-CM-MISS' "$work/err"; then
		echo "FAIL: $what exit $status" >&2
		cat "$work/out" "$work/err" >&2
		exit 1
	fi
	if ! grep -q '^GC-CM-REMARK,' "$work/log" || ! grep -q '^GC-CM-VERIFY,.*misses=0' "$work/log"; then
		echo "FAIL: $what: no concurrent mark ran, or none was verified" >&2
		exit 1
	fi
}
nodes='^concurrent mark: 16016 nodes held once each'
for workers in 1 2 4; do
	for threads in 1 4; do
		check "nodes moved by four threads ($workers mark workers, $threads stop-the-world mark threads)" gc-concurrent-mark \
			"$nodes" HL_GC_CONCURRENT_THREADS=$workers HL_GC_THREADS=$threads
	done
done
check "nodes moved by four threads, explicit collections stopping the world" gc-concurrent-mark "$nodes" \
	HL_GC_CONCURRENT_EXPLICIT=0
check "nodes moved by four threads, compiled ahead of time" aot "$nodes"
check "nodes moved by four threads, concurrent marking turned on and off at run time" gc-concurrent-mark "$nodes" \
	HL_GC_CONCURRENT_MARK=0 GC_CM_TOGGLE=1
check "enum payloads moved into fresh boxes after enabling marking" gc-concurrent-mark '^verified replacement boxes' \
	HL_GC_CONCURRENT_MARK=0 GC_CM_REBOX=1 HL_GC_CONCURRENT_THREADS=1
check "natives storing into old containers from four threads" gc-native-threads '^natives checked '
# Without the barrier the verifier reports misses, and the program loses nodes or finds them corrupt: exercise both
# startup and runtime activation.
dropped() {
	local what=$1 status=0
	shift
	run gc-concurrent-mark HL_GC_CONCURRENT_VERIFY=1 HL_GC_CONCURRENT_TEST_DROP=1 "$@" || status=$?
	if ! grep -q '^GC-CM-MISS' "$work/err"; then
		echo "FAIL: with the barrier dropped $what the verifier reported no miss (exit $status)" >&2
		exit 1
	fi
	if [ "$status" = 0 ] && grep -q "$nodes" "$work/out"; then
		echo "FAIL: with the barrier dropped $what the program lost no node" >&2
		exit 1
	fi
}
dropped "from the start" HL_GC_CONCURRENT_MARK=1
dropped "after turning concurrent marking on at run time" GC_CM_TOGGLE=1
# The longest pause of a run, the shortest of three per collector: a loaded machine can delay any one pause, the
# stop of the world most of all, as long as it likes.
longest() {
	local what=$1 best=
	shift
	for attempt in 1 2 3; do
		rm -f "$work/timeline"
		run gc-concurrent-mark HL_GC_TIMELINE="$work/timeline" "$@"
		grep -q "$nodes" "$work/out" || { echo "FAIL: $what lost nodes" >&2; cat "$work/out" "$work/err" >&2; exit 1; }
		local us
		us=$(max_pause "$work/timeline")
		if [ -z "$best" ] || [ "$us" -lt "$best" ]; then best=$us; fi
	done
	echo "$best"
}
default_us=$(longest "the default collector")
concurrent_us=$(longest "concurrent marking" HL_GC_CONCURRENT_MARK=1)
if [ "$concurrent_us" -ge "$default_us" ]; then
	echo "FAIL: the longest concurrent-marking pause (${concurrent_us} us) is not shorter than the default's (${default_us} us)" >&2
	exit 1
fi
printf '%s\n' "PASS: four threads moving nodes lose none under concurrent marking and its verifier on 1, 2 and 4 mark workers, ahead of time, turned on and off at run time and natives too, a dropped barrier is caught, and the longest pause is ${concurrent_us} us against ${default_us} us by default"
