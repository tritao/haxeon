#!/usr/bin/env bash
# Mixed-mode samples (Linux and macOS): a sample taken in native code, or in Haxe code that native code called back,
# holds the native frames between the Haxe ones, in order. The sampler follows the frame-pointer chain, which Haxeon
# keeps in the native packages it builds. A function that is not exported is named from the image's symbol table, and
# the frames of HashLink's launcher above the program are left out. Sampling a sleeping thread does not wake it early.
set -euo pipefail

case "$(uname -s)" in
	Linux | Darwin) ;;
	*)
		echo "SKIP: Windows samples are walked with unwind data, covered by test-profiler-native-instrument.sh"
		exit 0
		;;
esac

repo_dir=$(cd "$(dirname "$0")/../.." && pwd)
source "$repo_dir/scripts/lib/env.sh"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/hpms-XXXXXX")
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/app/src/app" "$scratch/mixed/src/mixed" "$scratch/mixed/native"

cat > "$scratch/mixed/haxeon.toml" <<'TOML'
version = 1
sourceRoots = ["src"]

[package]
name = "mixed"

[native]
sources = ["native/mixed.c"]
TOML
cat > "$scratch/mixed/native/mixed.c" <<'C'
#define HL_NAME(n) mixed_##n
#include <hl.h>
#include <time.h>

static volatile int mixed_sink;

static double mixed_now( void ) {
	struct timespec now;
	clock_gettime(CLOCK_MONOTONIC, &now);
	return now.tv_sec + now.tv_nsec / 1e9;
}

/* Spins in native code, so samples stop here. */
__attribute__((noinline)) int mixed_spin_leaf( double seconds ) {
	double end = mixed_now() + seconds;
	while( mixed_now() < end )
		for( int i = 0; i < 1000; i++ ) mixed_sink += i;
	return mixed_sink;
}

/* Not exported: dladdr has no name for it, so the exporter names it from the symbol table. */
static __attribute__((noinline)) void mixed_inner( vclosure *callback ) {
	if( callback->hasValue ) ((void (*)(void*))callback->fun)(callback->value);
	else ((void (*)(void))callback->fun)();
	mixed_sink++; /* keeps the call from becoming a tail call */
}

__attribute__((noinline)) void mixed_outer( vclosure *callback ) {
	mixed_inner(callback);
	mixed_sink++;
}

HL_PRIM void HL_NAME(through)( vclosure *callback ) { mixed_outer(callback); mixed_sink++; }
HL_PRIM int HL_NAME(spin)( double seconds ) { return mixed_spin_leaf(seconds) + 1; }

/* Sleeps in the kernel, in slices so a sample interrupting one only shortens that slice. */
__attribute__((noinline)) void mixed_wait_leaf( double seconds ) {
	double end = mixed_now() + seconds;
	while( mixed_now() < end ) {
		struct timespec slice = {0, 20000000};
		nanosleep(&slice, NULL);
	}
}

HL_PRIM void HL_NAME(wait)( double seconds ) { mixed_wait_leaf(seconds); }

DEFINE_PRIM_WITH_NAME(_VOID, through, _FUN(_VOID, _NO_ARG), mixed_through);
DEFINE_PRIM_WITH_NAME(_I32, spin, _F64, mixed_spin);
DEFINE_PRIM_WITH_NAME(_VOID, wait, _F64, mixed_wait);
C
cat > "$scratch/mixed/src/mixed/Mixed.hx" <<'HAXE'
package mixed;

@:hlNative("mixed", "mixed_through")
extern function through(callback:Void->Void):Void;

@:hlNative("mixed", "mixed_spin")
extern function spin(seconds:Float):Int;

@:hlNative("mixed", "mixed_wait")
extern function wait(seconds:Float):Void;
HAXE

cat > "$scratch/app/haxeon.toml" <<'TOML'
version = 1
entry = "app.Main"
sourceRoots = ["src"]
target = "host"
outputDir = "build"

[package]
name = "app"

[dependencies]
mixed = { path = "../mixed" }
TOML
cat > "$scratch/app/src/app/Main.hx" <<'HAXE'
package app;

import std.time.Clock;
import std.time.Instant;

class Main {
	static var total = 0;

	static function spinInHaxe():Void {
		var end = Instant.now().after(0.4);
		while (Instant.now().isBefore(end))
			for (i in 0...1000)
				total += i;
	}

	static function main():Void {
		// A Haxe thread asleep while main works: each sample interrupts its sleep, which must still last its full time.
		var start = Instant.now(), sleptFor = 0.0;
		var sleeper = std.thread.Thread.spawn("test.sleeper", () -> {
			Clock.sleep(1.0);
			sleptFor = start.elapsed();
		});
		mixed.Mixed.through(spinInHaxe);
		total += mixed.Mixed.spin(0.4);
		// Native code that only sleeps: its samples are waiting in a system call, not running.
		mixed.Mixed.wait(0.4);
		sleeper.join();
		println("slept for " + Math.round(sleptFor * 1000) + " ms");
		println("mixed stack test " + (total != 0));
	}
}
HAXE

haxeon_timeout 600s "$repo_dir/scripts/haxeon" run --project "$scratch/app/haxeon.toml" --profile=sampling \
	--profile-output "$scratch/capture/profile.hlpc" > "$scratch/run.log" 2>&1 || {
	cat "$scratch/run.log" >&2
	exit 1
}
grep -q "mixed stack test true" "$scratch/run.log"
slept=$(sed -n 's/^slept for \([0-9]*\) ms$/\1/p' "$scratch/run.log")
if [[ -z "$slept" || "$slept" -lt 990 ]]; then
	echo "FAIL: Clock.sleep(1.0) under sampling returned after ${slept:-?} ms" >&2
	exit 1
fi
"$("$repo_dir/scripts/hashlink-path.sh")/hlprof-live" export --format folded "$scratch/capture/profile.hlpc" > "$scratch/folded.txt"
python3 - "$scratch/folded.txt" <<'PY'
import re
import sys

stacks = []
for line in open(sys.argv[1], encoding="utf-8"):
    stack, _, count = line.rstrip("\n").rpartition(" ")
    stacks.append((stack.split(";"), int(count)))


def samples(predicate):
    return sum(count for frames, count in stacks if predicate(frames))


def ordered(frames, patterns):
    """True when frames hold a frame matching each pattern, root to leaf, in this order."""
    position = 0
    for pattern in patterns:
        while position < len(frames) and not re.search(pattern, frames[position]):
            position += 1
        if position == len(frames):
            return False
        position += 1
    return True


total = sum(count for _, count in stacks)
assert total > 0, "no samples"
# The launcher's frames above the program are left out. A sample taken before the program's first frame (the main
# thread entering hl_dyn_call) has none of the program's, and nothing above it to leave out.
launcher = [f for f, _ in stacks
            if any(x.startswith("app.") for x in f)
            and re.match(r"(hl|libhl\.[^+]*|hl_dyn_call\w*|hl_call_method)\+0x", f[0])]
assert not launcher, "stacks start in HashLink's launcher: " + ";".join(launcher[0])
# Haxe calls native code that calls back into Haxe: the native frames sit between the Haxe ones, the static one named
# like the exported ones.
callback = samples(lambda f: ordered(f, [r"app\.Main\.main", r"mixed_outer", r"^mixed_inner\+0x", r"app\.Main\.spinInHaxe"]))
# Native code that does the work itself: the native leaf under the Haxe call into it.
native = samples(lambda f: ordered(f, [r"app\.Main\.main", r"mixed_spin_leaf"]))
in_callback = samples(lambda f: any("spinInHaxe" in x for x in f))
in_native = samples(lambda f: any("mixed_spin_leaf" in x for x in f))
report = f"{total} samples: {in_callback} in the callback ({callback} with its native frames), {in_native} in native code ({native} under main)"
assert in_callback > 10 and in_native > 10, report
# Allow a few samples taken while a frame was being set up or torn down.
assert callback >= in_callback * 0.9, report + "\n" + "\n".join(";".join(f) for f, _ in stacks if any("spinInHaxe" in x for x in f))[:4000]
assert native >= in_native * 0.9, report
print(report)
PY
# The sampler flags samples taken in a system call: the sleeping thread's are waiting, the spinning ones are not.
"$("$repo_dir/scripts/hashlink-path.sh")/hlprof-live" export --format perfetto --output "$scratch/trace.json" "$scratch/capture/profile.hlpc"
python3 - "$scratch/trace.json" <<'PY'
import json, sys
events = json.load(open(sys.argv[1]))
events = events["traceEvents"] if isinstance(events, dict) else events
samples = [e for e in events if e.get("cat") == "hl.sample"]
def flagged(word):
    chosen = [e for e in samples if word in e["args"]["stack"]]
    return chosen, sum(1 for e in chosen if e["args"].get("waiting"))
sleeping, sleeping_waiting = flagged("mixed_wait_leaf")
spinning, spinning_waiting = flagged("mixed_spin_leaf")
haxe_sleeping, haxe_sleeping_waiting = flagged("hl_sys_sleep")
counts = (f"native wait {sleeping_waiting}/{len(sleeping)} waiting, native spin {spinning_waiting}/{len(spinning)} waiting, "
          f"Clock.sleep {haxe_sleeping_waiting}/{len(haxe_sleeping)} waiting")
assert len(sleeping) > 10 and sleeping_waiting >= len(sleeping) * 0.9, counts
# The sleeping thread is sampled for the whole second, not once before the first sample wakes it.
assert len(haxe_sleeping) > 100 and haxe_sleeping_waiting >= len(haxe_sleeping) * 0.9, counts
assert spinning_waiting <= len(spinning) * 0.1, counts
print(counts)
PY
# The report ranks the native leaf where the time went, and counts what was waiting apart.
"$("$repo_dir/scripts/hashlink-path.sh")/hlprof-live" report "$scratch/capture/profile.hlpc" > "$scratch/report.txt"
grep -Eq '^samples=[0-9]+ on_cpu=[1-9][0-9]* waiting=[1-9]' "$scratch/report.txt"
grep -q '\[native\] mixed_spin_leaf' "$scratch/report.txt"
echo "PASS: samples hold the native frames between Haxe frames, in order, and tell running from waiting"
