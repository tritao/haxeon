#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
runtime="$("$root/scripts/hashlink-path.sh")/hl"
client="$("$root/scripts/hashlink-path.sh")/hlprof-live"
target="$root/out/profiler-disconnect-target.hl"
temp_dir=$(mktemp -d /tmp/haxeon-profiler-disconnect-XXXXXX)
runtime_pid=
client_pid=
client_timeout_pid=
cleanup() {
	if [[ -n "$client_timeout_pid" ]]; then
		kill "$client_timeout_pid" 2>/dev/null || true
		wait "$client_timeout_pid" 2>/dev/null || true
	fi
	if [[ -n "$client_pid" ]]; then
		kill "$client_pid" 2>/dev/null || true
		wait "$client_pid" 2>/dev/null || true
	fi
	if [[ -n "$runtime_pid" ]]; then
		kill "$runtime_pid" 2>/dev/null || true
		wait "$runtime_pid" 2>/dev/null || true
	fi
	rm -r -- "$temp_dir"
}
trap cleanup EXIT

port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
if [[ "$(uname -s)" == "Darwin" ]]; then
	export DYLD_LIBRARY_PATH="$root/out:$("$root/scripts/hashlink-path.sh")${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
else
	export LD_LIBRARY_PATH="$root/out:$("$root/scripts/hashlink-path.sh")${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi
"$root/scripts/haxeon" "$root/tests/hxml/profiler-disconnect-target.hxml" --hl "$root/out/profiler-disconnect-target.hl"

"$client" --connect-timeout 5 --rate 100 --interval 10000 --output "$temp_dir/capture.hlpc" "$port" \
	>"$temp_dir/client.log" 2>&1 &
client_pid=$!
(
	sleep 15
	kill "$client_pid" 2>/dev/null || true
) &
client_timeout_pid=$!
sleep 0.2
"$runtime" --diagnostics "$port" --diagnostics-wait "$target" >"$temp_dir/runtime.log" 2>&1 &
runtime_pid=$!

wait "$runtime_pid"
runtime_pid=
kill "$client_timeout_pid" 2>/dev/null || true
wait "$client_timeout_pid" 2>/dev/null || true
client_timeout_pid=
wait "$client_pid"
client_pid=
rg --crlf -q '^started$' "$temp_dir/runtime.log"
# The runtime ends the session with a final frame when the target exits, so the capture is complete rather than partial.
rg --crlf -q '^recorded .* frames$' "$temp_dir/client.log"
if rg -q 'partial|disconnected' "$temp_dir/client.log"; then
	cat "$temp_dir/client.log" >&2
	echo "profiler capture was partial after the target exited" >&2
	exit 1
fi
"$client" report "$temp_dir/capture.hlpc" >"$temp_dir/report.log" 2>"$temp_dir/report.err"
if [[ -s "$temp_dir/report.err" ]]; then
	cat "$temp_dir/report.err" >&2
	echo "profiler capture was not finalized cleanly" >&2
	exit 1
fi
# The report written above: piped into rg -q under pipefail, the report could fail with SIGPIPE.
if ! rg -q 'samples=[1-9]' "$temp_dir/report.log"; then
	echo "profiler capture holds no samples" >&2
	exit 1
fi
# A longer target, recorded twice: Ctrl-C on the recorder ends the session properly (complete, status 0), and a target
# killed mid-capture leaves a partial but readable one (status 3).
long_target="$root/out/profiler-restart-target.hl"
"$root/scripts/haxeon" "$root/tests/hxml/profiler-restart-target.hxml" --hl "$long_target"

record_long_target() { # name
	port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
	"$runtime" --diagnostics "$port" --diagnostics-wait "$long_target" >"$temp_dir/$1-runtime.log" 2>&1 &
	runtime_pid=$!
	"$client" --connect-timeout 5 --rate 500 --interval 200 --output "$temp_dir/$1.hlpc" "$port" \
		>"$temp_dir/$1-client.log" 2>&1 &
	client_pid=$!
	# The second progress line: samples have arrived.
	for _ in $(seq 100); do
		[[ $(grep -c '^recorded ' "$temp_dir/$1-client.log" || true) -ge 2 ]] && return 0
		sleep 0.05
	done
	cat "$temp_dir/$1-client.log" >&2
	echo "profiler recorded nothing from the $1 target" >&2
	return 1
}

finish_recording() { # name expected-status
	local status=0
	wait "$client_pid" || status=$?
	client_pid=
	if [[ $status != "$2" ]]; then
		cat "$temp_dir/$1-client.log" >&2
		echo "recorder of the $1 target exited $status, expected $2" >&2
		exit 1
	fi
	"$client" report "$temp_dir/$1.hlpc" >"$temp_dir/$1-report.log" 2>"$temp_dir/$1-report.err"
	if ! rg -q 'samples=[1-9]' "$temp_dir/$1-report.log"; then
		echo "capture of the $1 target holds no samples" >&2
		exit 1
	fi
}

# Windows has no SIGINT to send a background process.
if [[ "$(uname -s)" == "Linux" || "$(uname -s)" == "Darwin" ]]; then
	record_long_target interrupted
	kill -INT "$client_pid"
	finish_recording interrupted 0
	if rg -q 'partial|disconnected' "$temp_dir/interrupted-client.log" "$temp_dir/interrupted-report.err"; then
		cat "$temp_dir/interrupted-client.log" >&2
		echo "capture stopped with Ctrl-C was partial" >&2
		exit 1
	fi
	kill "$runtime_pid" 2>/dev/null || true
	wait "$runtime_pid" 2>/dev/null || true
	runtime_pid=
fi

record_long_target killed
kill -9 "$runtime_pid"
wait "$runtime_pid" 2>/dev/null || true
runtime_pid=
finish_recording killed 3
rg --crlf -q 'the capture is partial$' "$temp_dir/killed-client.log"
rg -q 'partial capture' "$temp_dir/killed-report.err"
echo "PASS: profiler retries startup connection, finalizes a complete capture when the target exits or on Ctrl-C, and reports a killed target's capture as partial"
