#!/usr/bin/env bash
# The HLDI and profiler clients of tests/profiler, each against a live target started here on a free port: authentication, the
# client and session, allocation and GC telemetry, back-pressure across a hot reload, sample-rate calibration, the language
# server's profiler commands (also across a hot reload), and short runs of the two benchmarks.
#
# A client that starts profiling gets its target under --diagnostics-wait, which holds the program until then.
set -euo pipefail

repo_dir=$(cd "$(dirname "$0")/../.." && pwd)
source "$repo_dir/scripts/lib/env.sh"
cd "$repo_dir"
scratch=$(mktemp -d)
pids=()
cleanup() {
	local pid
	for pid in ${pids[@]+"${pids[@]}"}; do
		kill "$pid" 2>/dev/null || true
		wait "$pid" 2>/dev/null || true
	done
	rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# The LSP clients import the language server, whose std.document, std.expression and std.schema packages an .hxml file cannot
# name, so the compiler builds them with its package arguments.
compiler=${HAXEON_COMPILER_HL:-$(scripts/haxeon dev tool-path compiler.driver.CompilerMain)}
mode=$(scripts/haxeon dev tool-build-mode)
hl="$("$repo_dir/scripts/hashlink-path.sh")/hl"
haxeon_export_library_path

# One-shot builds: a compile server would stay running after the script.
export HAXEON_COMPILER_SERVER=0
compiled=()
compile() { # NAME COMMAND...: in the background, with its log kept for a failure
	local name=$1
	shift
	"$@" >"$scratch/$name.build.log" 2>&1 &
	pids+=("$!")
	compiled+=("$name:$!")
}
for hxml in hldi-auth-test.hxml hldi-client-test.hxml profiler-allocation-target.hxml profiler-allocation-test.hxml \
	profiler-allocation-benchmark.hxml profiler-backpressure-test.hxml profiler-calibration-test.hxml \
	profiler-hot-reload-target.hxml profiler-protocol-benchmark.hxml; do
	compile "${hxml%.hxml}" scripts/haxeon "tests/hxml/$hxml" --hl "$scratch/${hxml%.hxml}.hl"
done
for main in ProfilerLspMain ProfilerHotReloadLspMain; do
	compile "$main" "$hl" "$compiler" "--build-mode=$mode" "--entry=$main" --root=src --root=stdlib --root=tests \
		--root=tests/profiler "${haxeon_package_arguments[@]}" "tests/profiler/$main.hx" "--output=$scratch/$main.hl"
done
for entry in "${compiled[@]}"; do
	wait "${entry#*:}" || {
		cat "$scratch/${entry%:*}.build.log" >&2
		echo "FAIL: ${entry%:*} does not compile" >&2
		exit 1
	}
done
pids=()

# start_target NAME [VM OPTION...] -- [PROGRAM ARGUMENT...]: runs $scratch/NAME.hl with diagnostics on a free port; sets port and
# target. It returns when the port accepts connections.
start_target() {
	local name=$1 options=() attempt
	shift
	while [[ $1 != -- ]]; do
		options+=("$1")
		shift
	done
	shift
	port=$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
	target_log="$scratch/$name.$port.target.log"
	"$hl" --diagnostics "$port" ${options[@]+"${options[@]}"} "$scratch/$name.hl" "$@" >"$target_log" 2>&1 &
	target=$!
	pids+=("$target")
	for ((attempt = 0; attempt < 200; attempt++)); do
		kill -0 "$target" 2>/dev/null || break
		if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
			return
		fi
		sleep 0.05
	done
	cat "$target_log" >&2
	echo "FAIL: $name did not listen on port $port" >&2
	exit 1
}

stop_target() { # PID
	kill "$1" 2>/dev/null || true
	wait "$1" 2>/dev/null || true
}

report() { # NAME STATUS TARGET_LOG
	if (($2 != 0)); then
		cat "$scratch/$1.log" "$3" >&2
		echo "FAIL: $1 (status $2)" >&2
		exit 1
	fi
	cat "$scratch/$1.log"
}

client() { # NAME ARGUMENT...: runs $scratch/NAME.hl against the last target
	local name=$1 status=0
	shift
	HAXEON_SUITE_OUT="$scratch" haxeon_timeout 60s "$hl" "$scratch/$name.hl" "$@" >"$scratch/$name.log" 2>&1 || status=$?
	report "$name" "$status" "$target_log"
}

# background NAME ARGUMENT...: like client, but beside what follows, until finish_background.
backgrounds=()
background() {
	local name=$1
	shift
	HAXEON_SUITE_OUT="$scratch" haxeon_timeout 60s "$hl" "$scratch/$name.hl" "$@" >"$scratch/$name.log" 2>&1 &
	pids+=("$!")
	backgrounds+=("$name $! $target $target_log")
}

finish_background() {
	local entry name pid server log status
	for entry in "${backgrounds[@]}"; do
		read -r name pid server log <<<"$entry"
		status=0
		wait "$pid" || status=$?
		report "$name" "$status" "$log"
		stop_target "$server"
	done
}

# These mostly sleep, so they run beside the others. Back-pressure's target patches itself 5 s in, while the client is not
# reading its session, and runs until stopped. The benchmarks only have to run: a few polls and a second per rate, enough for
# the GC counters (one a second) and the messages their own checks need.
start_target profiler-hot-reload-target --diagnostics-wait -- 3 60
background profiler-backpressure-test "$port"
start_target profiler-allocation-target --diagnostics-wait --
background profiler-allocation-benchmark "$port" 12
start_target profiler-allocation-target --diagnostics-wait --
background profiler-protocol-benchmark "$port" 1
start_target profiler-hot-reload-target --diagnostics-wait -- 1 60
background ProfilerHotReloadLspMain "$port"

token=profiler-clients-token
HL_DIAGNOSTICS_TOKEN=$token start_target profiler-allocation-target --
client hldi-auth-test "$port" "$token"
stop_target "$target"

# The client samples for under half a second: the hot-reload target is busy from its start, compiling.
start_target profiler-hot-reload-target --diagnostics-wait -- 30 0
client hldi-client-test "$port"
stop_target "$target"

for name in profiler-allocation-test profiler-calibration-test ProfilerLspMain; do
	start_target profiler-allocation-target --diagnostics-wait --
	client "$name" "$port"
	stop_target "$target"
done

finish_background
pids=()
echo "PASS: the HLDI and profiler clients"
