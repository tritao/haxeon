#!/usr/bin/env bash
# Recording controls: --profile-start=manual opens the session paused, std.profile.ProfileRecording starts, pauses and
# resumes it, and the capture holds only the calls made while recording.
set -euo pipefail

repo_dir=$(cd "$(dirname "$0")/../.." && pwd)
source "$repo_dir/scripts/lib/env.sh"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/src"

cat > "$scratch/haxeon.toml" <<'TOML'
version = 1
entry = "Main"
sourceRoots = ["src"]
target = "host"
outputDir = "build"

[package]
name = "rec"
TOML
cat > "$scratch/src/Main.hx" <<'HAXE'
import std.time.Clock;

class Main {
	static function work(n:Int):Int {
		var x = 0;
		for (i in 0...n)
			x += i % 7;
		return x;
	}

	static function frames(count:Int):Int {
		var total = 0;
		for (i in 0...count) {
			std.profile.ProfileFrame.mark();
			total += work(20000);
			Clock.sleep(0.005);
		}
		return total;
	}

	static function main():Void {
		var total = frames(20);
		var started = std.profile.ProfileRecording.start();
		total += frames(25);
		var paused = std.profile.ProfileRecording.pause();
		total += frames(20);
		var resumed = std.profile.ProfileRecording.toggle();
		total += frames(20);
		std.profile.ProfileFrame.idle();
		println('recording test $total $started $paused $resumed ${std.profile.ProfileRecording.recording()}');
	}
}
HAXE

haxeon_timeout 600s "$repo_dir/scripts/haxeon" run --project "$scratch/haxeon.toml" --profile-start=manual \
	--profile-output "$scratch/capture/profile.hlpc" > "$scratch/run.log" 2>&1 || {
	cat "$scratch/run.log" >&2
	exit 1
}
grep -q "recording test [0-9]* true true true true" "$scratch/run.log" || {
	cat "$scratch/run.log" >&2
	exit 1
}
"$("$repo_dir/scripts/hashlink-path.sh")/hlprof-live" export --format perfetto --output "$scratch/trace.json" "$scratch/capture/profile.hlpc"
python3 - "$scratch/trace.json" <<'PY'
import collections
import json
import sys

events = json.load(open(sys.argv[1], encoding="utf-8"))
events = events["traceEvents"] if isinstance(events, dict) else events
counts = collections.Counter(e["name"] for e in events if e.get("ph") == "B")
# 25 frames before the pause and 20 after the resume; the 20 before start and the 20 while paused are not recorded.
assert counts["Main.work"] == 45, counts.most_common(12)
assert counts["Main.frames"] == 2, counts.most_common(12)
PY
echo "PASS: a manual-start session records only while the program has recording on"
