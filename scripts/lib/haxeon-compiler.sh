# Sourced by the Wasm test scripts; expects `root_dir`.
#
# `haxe --run compiler.driver.CompilerMain` re-interprets the whole compiler for every
# fixture (about 2.5 s each). The compiler is built to HashLink bytecode instead, once per
# content of its sources (`haxeon dev tool-path`). HAXEON_COMPILER_HL, when set, pins a specific
# compiler build instead.
#
# Starting it costs the VM about a second of compiling the compiler, more than a fixture's compile,
# so the compiles started in the background are queued and `haxeon_compile_wait` runs them in a few
# processes, each compiling its share one after the other (`CompilerMain --batch`).

hashlink_dir=$("$root_dir/scripts/hashlink-path.sh")
haxeon_hl="$hashlink_dir/hl"
if [[ ! -x "$haxeon_hl" ]]; then
	echo "Missing checkout-built HashLink: $haxeon_hl; run scripts/build-native.sh first" >&2
	return 1
fi
haxeon_max_jobs=${TEST_JOBS:-$(nproc 2>/dev/null || echo 4)}
# The queued compiles, dealt in turn to one batch file per process; the directory is made for the first.
haxeon_queue=
haxeon_queued=0
# Options every compile of the sourcing script takes, before its own (a script whose programs use Haxe 4 modules sets
# --compat=haxe, ADR 0047).
haxeon_compile_options=()

if [[ -z ${HAXEON_COMPILER_HL:-} || ! -f $HAXEON_COMPILER_HL ]]; then
	export HAXEON_COMPILER_HL
	HAXEON_COMPILER_HL=$("$root_dir/scripts/haxeon" dev tool-path compiler.driver.CompilerMain) || return 1
fi

# Run the prebuilt compiler with exactly ARGS; paths are relative to the repository root.
haxeon_run_compiler() {
	(
		cd "$root_dir"
		LD_LIBRARY_PATH="$root_dir/out:$hashlink_dir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
			DYLD_LIBRARY_PATH="$root_dir/out:$hashlink_dir${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}" \
			"$haxeon_hl" --gc-full-only "$HAXEON_COMPILER_HL" "$@"
	)
}

# Compile with the prebuilt compiler and the script's `haxeon_compile_options`.
haxeon_compile() {
	haxeon_run_compiler ${haxeon_compile_options[@]+"${haxeon_compile_options[@]}"} "$@"
}

# Queue a request: haxeon_queue_request LOG ARGS..., with LOG empty for one whose output is printed.
haxeon_queue_request() {
	local log=$1
	shift
	set -- ${haxeon_compile_options[@]+"${haxeon_compile_options[@]}"} "$@"
	if [[ -n $log && $log != /* ]]; then
		log=$PWD/$log
	fi
	if [[ -z $haxeon_queue ]]; then
		haxeon_queue=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-compiles.XXXXXX") || return 1
	fi
	printf '%s\n' "$log" "$#" "$@" >> "$haxeon_queue/$((haxeon_queued % haxeon_max_jobs))"
	haxeon_queued=$((haxeon_queued + 1))
}

# Queue a compile, which `haxeon_compile_wait` runs; its output is printed and its failure fails the wait.
haxeon_compile_async() {
	haxeon_queue_request "" "$@"
}

# Queue a compile whose failure the caller reports itself: haxeon_compile_logged_async LOG ARGS...
haxeon_compile_logged_async() {
	haxeon_queue_request "$@"
}

# Run every queued compile; fails when any compile without a log failed.
haxeon_compile_wait() {
	local batch pids=() failed=0
	if [[ -z $haxeon_queue ]]; then
		return 0
	fi
	for batch in "$haxeon_queue"/*; do
		haxeon_run_compiler --batch "$batch" &
		pids+=($!)
	done
	for pid in "${pids[@]}"; do
		wait "$pid" || failed=1
	done
	rm -f "$haxeon_queue"/*
	rmdir "$haxeon_queue"
	haxeon_queue=
	haxeon_queued=0
	if ((failed != 0)); then
		echo "one or more Wasm fixture compilations failed" >&2
		return 1
	fi
}
