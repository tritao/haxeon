#!/usr/bin/env bash
# `haxeon run --launch-plan --diagnostics-port` plans a launch that holds the program before its entry point until
# hlprof-live attaches: the VM's options for a console program, the runner's --vm-diagnostics-port for an app. The plan
# also lists where the program loads its libraries: the library path's directories, then an app's own directory (its
# rpath).
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
client="$("$root/scripts/hashlink-path.sh")/hlprof-live"
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-launch-plan-diagnostics.XXXXXX")
pid=
cleanup() {
	if [[ -n "$pid" ]]; then
		kill "$pid" 2>/dev/null || true
		wait "$pid" 2>/dev/null || true
	fi
	rm -rf -- "$work"
}
trap cleanup EXIT
cp -R "$root/tests/fixtures/debug-project" "$work/project"

free_port() {
	python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}

# Runs the plan's command with its environment, from its directory, writing the program's output to $1.
launch_plan() {
	python3 - "$work/plan.json" "$1" <<'PYTHON'
import json, os, sys
plan = json.load(open(sys.argv[1]))
os.environ.update(plan["environment"])
os.chdir(plan["cwd"])
output = os.open(sys.argv[2], os.O_WRONLY | os.O_CREAT | os.O_TRUNC)
os.dup2(output, 1)
os.dup2(output, 2)
os.execv(plan["command"], [plan["command"], *plan["arguments"]])
PYTHON
}

check() {
	local kind=$1 option=$2 port
	port=$(free_port)
	"$root/scripts/haxeon" run --project "$work/project" --launch-plan "$work/plan.json" --diagnostics-port "$port" \
		--quiet -- 41
	if ! python3 -c 'import json, sys; plan = json.load(open(sys.argv[1])); sys.exit(not any(a.startswith(sys.argv[2]) for a in plan["arguments"]))' \
		"$work/plan.json" "$option"; then
		cat "$work/plan.json" >&2
		echo "FAIL: the $kind launch plan does not hold for the profiler with $option" >&2
		exit 1
	fi
	if ! python3 - "$work/plan.json" "$kind" <<'PYTHON'
import json, os, sys
plan, kind = json.load(open(sys.argv[1])), sys.argv[2]
directories = plan["libraryDirectories"]
searched = set(plan["environment"].get("LD_LIBRARY_PATH", plan["environment"].get("DYLD_LIBRARY_PATH", "")).split(":"))
if kind == "app":
    if directories[-1] != os.path.dirname(plan["command"]):
        sys.exit(1)
    directories = directories[:-1]
sys.exit(not directories or any(directory not in searched for directory in directories))
PYTHON
	then
		cat "$work/plan.json" >&2
		echo "FAIL: the $kind launch plan does not list where the program loads its libraries" >&2
		exit 1
	fi
	launch_plan "$work/$kind.log" &
	pid=$!
	sleep 0.5
	if ! kill -0 "$pid" 2>/dev/null || grep -q '^84$' "$work/$kind.log"; then
		cat "$work/$kind.log" >&2
		echo "FAIL: the $kind program ran before the profiler attached" >&2
		exit 1
	fi
	"$client" --connect-timeout 5 --rate 100 --duration 1 --interval 0 --output "$work/$kind.hlpc" "$port" >/dev/null
	wait "$pid"
	pid=
	if ! grep -q '^84$' "$work/$kind.log" || [[ ! -s "$work/$kind.hlpc" ]]; then
		cat "$work/$kind.log" >&2
		echo "FAIL: the $kind program did not run to its end under the profiler" >&2
		exit 1
	fi
	echo "PASS: the $kind launch plan holds the program until hlprof-live attaches"
}

check console --diagnostics-wait

# `--aot` is a native debugger's launch, which the HashLink debugger's and profiler's options are no part of.
refused() {
	local message=$1
	shift
	if "$root/scripts/haxeon" "$@" --project "$work/project" >"$work/refused.log" 2>&1 ||
		! grep -qF -- "$message" "$work/refused.log"; then
		cat "$work/refused.log" >&2
		echo "FAIL: haxeon $* was not refused with: $message" >&2
		exit 1
	fi
}
refused '"--aot" takes no' run --aot --debug-port 6112
refused '"--aot" takes no' run --aot --watch
refused '"--aot" is only valid with' check --aot
refused '"--aot" is only available for host projects' build --aot --target wasm32
printf '\n[app]\nname = "debug-probe"\nid = "org.example.debugprobe"\nversion = "1.0.0"\nplatforms = ["linux"]\n' \
	>> "$work/project/haxeon.toml"
refused '"--aot" is only available for console programs' build --aot
if [[ $(uname -s) == Linux ]]; then
	check app "--vm-diagnostics-port="
fi
