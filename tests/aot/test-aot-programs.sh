#!/usr/bin/env bash
# The C backend's parity test (docs/design/AOT_BACKEND.md): each program of tests/programs/expected-exits.tsv (or named on the
# command line) is compiled for `hl` and for `hlc`, both are run, and their exit codes, stdout and stderr must match. A compile
# the C backend stops with "C backend:" counts as unsupported, not as a failure. tests/aot/skips.tsv lists what is left out, and why.
#   tests/aot/test-aot-programs.sh [-v] [--filter REGEX] [--sanitize] [--aot-compiler] [NAME...]
# NAME is a tests/programs file without .hx, or a path to a .hx file. --filter (or --test, as the test driver calls it) keeps the
# programs whose name matches the extended regular expression, in any case.
# --sanitize builds the C with AddressSanitizer and UndefinedBehaviorSanitizer, and the check of a float converted out of its
# target's range, which `undefined` leaves out (gcc or clang); a report stops the program, so it fails the comparison.
# The C is built with the SDK's CMake package (HAXEON_SDK, default out/sdk), all programs in one build (tests/aot/CMakeLists.txt).
# TEST_JOBS compiles, C compiles or programs run at once (default 4); TOOLCHAIN is the C compiler CMake builds with (gcc, clang,
# clang-cl, cl, or a path; default CMake's choice, CC); HLC_BUILD_MODE is the hlc build's mode (default development, whose frames
# are exact; release inlines).
# --aot-compiler does the hlc compiles with the compiler built ahead of time from this checkout (`haxeon dev aot --no-publish`,
# built first and left in out/aot, so later suites keep the VM's), instead of the compiler on the VM: Haxeon built it, so the C
# backend's own code runs as Haxeon compiles it.
# What a program does on HashLink depends on neither the build mode nor the sanitizers, so runs share it: out/aot-reference keeps
# each program's HashLink result by the content of everything it comes from. A difference from a kept result is judged against a
# new run.
set -uo pipefail
root_dir=$(cd "$(dirname "$0")/../.." && pwd)
# The program checks its struct and global offsets against the runtime's at its start, which a release leaves out.
export HAXEON_AOT_CHECK_LAYOUTS=1
source "$root_dir/scripts/lib/env.sh"
source "$root_dir/scripts/lib/haxeon-compiler.sh"
# Many of the programs use Haxe 4 modules (ADR 0047), as the test driver compiles them.
verbose=0
sanitize=0
aot_compiler=0
filter=
programs=()
while (($# > 0)); do
	case $1 in
	-v) verbose=1 ;;
	--sanitize) sanitize=1 ;;
	--aot-compiler) aot_compiler=1 ;;
	--filter | --test)
		if (($# < 2)); then
			echo "$1 needs a regular expression" >&2
			exit 2
		fi
		filter=$2
		shift
		;;
	--filter=* | --test=*) filter=${1#*=} ;;
	-*)
		echo "unknown option: $1" >&2
		exit 2
		;;
	*) programs+=("$1") ;;
	esac
	shift
done
if ((${#programs[@]} == 0)); then
	while IFS= read -r program; do programs+=("$program"); done \
		< <(grep -v '^#' "$root_dir/tests/programs/expected-exits.tsv" | cut -f1 | tr -d '\r' | sed '/^$/d')
fi
if [[ -n $filter ]]; then
	selected=()
	while IFS= read -r program; do selected+=("$program"); done < <(printf '%s\n' "${programs[@]}" | grep -iE -- "$filter")
	programs=(${selected[@]+"${selected[@]}"})
fi
if ((${#programs[@]} == 0)); then
	echo "no program matches" >&2
	exit 1
fi
out_dir=${HAXEON_AOT_OUTPUT_DIR:-$haxeon_suite_out/aot-tests}
sdk=${HAXEON_SDK:-$root_dir/out/sdk}
toolchain=${TOOLCHAIN:-}
build_mode=${HLC_BUILD_MODE:-development}
jobs=${TEST_JOBS:-4}
haxeon_max_jobs=$jobs
ninja=ninja
for pinned in "$root_dir/.tools/ninja/ninja" "$root_dir/.tools/ninja/ninja.exe"; do
	if [[ -x $pinned ]]; then ninja=$pinned; fi
done
development=$([[ $build_mode == development ]] && echo ON || echo OFF)
optimized_debug=$([[ $build_mode == optimized-debug ]] && echo ON || echo OFF)
sanitizer_flags=()
if ((sanitize)); then
	sanitizers="-fsanitize=address,undefined,float-cast-overflow -fno-sanitize-recover=all -fno-omit-frame-pointer"
	sanitizer_flags=(-DCMAKE_C_FLAGS="$sanitizers" -DCMAKE_EXE_LINKER_FLAGS="$sanitizers")
	# The collector scans the native stack for references: a frame AddressSanitizer moved to the heap would hide them.
	export ASAN_OPTIONS=detect_leaks=0:detect_stack_use_after_return=0
	export UBSAN_OPTIONS=print_stacktrace=1
fi
export TZ=Asia/Kolkata
mkdir -p "$out_dir"
out_dir=$(cd "$out_dir" && pwd)
# CMake's file names, which have a drive letter in a Windows shell.
native_path() { if command -v cygpath > /dev/null; then cygpath -m "$1"; else printf '%s\n' "$1"; fi; }

phase_started=$SECONDS
phase() {
	echo "TIMING: aot programs $1: $((SECONDS - phase_started))s"
	phase_started=$SECONDS
}

# Why this run leaves program NAME out, or nothing (tests/aot/skips.tsv). HAXEON_AOT_NO_MACOS_SKIPS=1 runs what macOS leaves out.
macos=0
if [[ $(uname -s) == Darwin && ${HAXEON_AOT_NO_MACOS_SKIPS:-0} != 1 ]]; then macos=1; fi
skip_reason() {
	awk -F '\t' -v name="$1" -v sanitized="$sanitize" -v macos="$macos" \
		'$1 == name && ($2 == "all" || ($2 == "sanitized" && sanitized == 1) || ($2 == "macos" && macos == 1)) { sub(/\r$/, "", $3); print $3 }' "$root_dir/tests/aot/skips.tsv"
}
while IFS= read -r stale; do
	echo "FAIL: tests/aot/skips.tsv names $stale, which expected-exits.tsv does not"
	exit 1
done < <(awk -F '\t' '/^#/ || $1 == "" { next } FNR == NR { known[$1] = 1; next } !($1 in known) { print $1 }' \
	"$root_dir/tests/programs/expected-exits.tsv" "$root_dir/tests/aot/skips.tsv")

# Everything a program's HashLink result comes from: the compiler, the VM with its libraries, and the sources and data
# programs read.
digest() { if command -v sha256sum > /dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }
export -f digest
reference_key() {
	(
		cd "$root_dir" || exit 1
		{
			echo "$TZ ${haxeon_compile_options[*]-}"
			digest "$HAXEON_COMPILER_HL" out/sdk/bin/* 2> /dev/null | cut -d' ' -f1
			find stdlib tests/programs tests/fixtures -type f -print0 | LC_ALL=C sort -z | xargs -0 bash -c 'digest "$@"' digest
		} | digest | cut -c1-32
	)
}
reference_root=$root_dir/out/aot-reference
reference_dir=$reference_root/$(reference_key)
mkdir -p "$reference_dir"
touch "$reference_dir"
# Results of other sources, unused for a day.
find "$reference_root" -mindepth 1 -maxdepth 1 -type d -mtime +0 ! -path "$reference_dir" -exec rm -rf {} +

# A program's name, its directory under the output directory and its verdict's file, a name no program's output takes (the program
# named result builds the executable WORK/result). The verdict is ok, FAIL ..., UNSUPPORTED ... or SKIP ...
names=() sources=() roots=()
for program in "${programs[@]}"; do
	if [[ $program == *.hx ]]; then
		sources+=("$program")
		roots+=("$(dirname "$program")")
	else
		sources+=("tests/programs/$program.hx")
		roots+=(tests/programs)
	fi
	names+=("$(basename "$program" .hx)")
done
verdict() { echo "$2" > "$out_dir/$1/.verdict"; }
judged() { [[ -f $out_dir/$1/.verdict ]]; }

if ((aot_compiler)); then
	if ! "$root_dir/scripts/haxeon" dev aot --no-publish > "$out_dir/aot-build.log" 2>&1; then
		cat "$out_dir/aot-build.log"
		echo "FAIL: the compiler built ahead of time does not build" >&2
		exit 1
	fi
	aot_executable=$root_dir/out/aot/haxeon-aot
	if [[ -f $aot_executable.exe ]]; then aot_executable+=.exe; fi
	phase "build of the compiler ahead of time"
fi

# Each program's compiles, queued for a few compiler processes (scripts/lib/haxeon-compiler.sh). A compile succeeded when it wrote its
# output, which the emptied directory did not have. One without a log never ran, as its process died in it or before it:
# it runs again alone, so that a crash is its own program's.
compile_arguments() {
	local target=$1 index=$2 name=${names[$2]}
	arguments=(--entry="$name" --root="${roots[$index]}" --root=stdlib)
	# The third column of the manifest names a source root the program imports from besides its own directory.
	local extra_root
	extra_root=$(awk -F'\t' -v name="$name" '$1 == name { sub(/\r$/, "", $3); print $3 }' tests/programs/expected-exits.tsv)
	if [[ -n $extra_root ]]; then arguments+=(--root="$extra_root"); fi
	if [[ $target == hl ]]; then
		arguments+=(--output="$out_dir/$name/$name.hl")
	else
		if [[ $name == jit-inline-allocation || $build_mode != development ]]; then
			arguments+=(--inline-allocation)
		fi
		arguments+=(--target=hlc --build-mode="$build_mode" --output="$out_dir/$name/$name")
	fi
	# These check every frame of a stack. The HashLink VM shows none for a call the IR inlined, so its build inlines nothing; an
	# AOT build restores those frames from its inline table (ADR 0026), and the ones the C compiler inlined from its own.
	if [[ $target == hl ]]; then
		case $name in nested-call-stack | uncaught-inlined-stack) arguments+=(--no-inline) ;; esac
	fi
	arguments+=("${sources[$index]}")
}
compile_programs() {
	local target=$1 index
	shift
	for index in "$@"; do
		compile_arguments "$target" "$index"
		haxeon_compile_logged_async "$out_dir/${names[$index]}/$target.log" "${arguments[@]}"
	done
	haxeon_compile_wait 2> "$out_dir/$target-batch.log"
	for index in "$@"; do
		if [[ ! -f $out_dir/${names[$index]}/$target.log ]]; then
			compile_arguments "$target" "$index"
			haxeon_compile "${arguments[@]}" > "$out_dir/${names[$index]}/$target.log" 2>&1
		fi
	done
}

# macOS has no timeout(1): there a bare `timeout` failed both runs alike, which matched, so no program ran.
limit=haxeon_timeout
if command -v timeout > /dev/null; then limit=timeout; fi
run_program() {
	local work=$1 prefix=$2
	shift 2
	(cd "$root_dir" && "$limit" 60 "$@" > "$work/$prefix.out" 2> "$work/$prefix.err")
	echo $? > "$work/$prefix.exit"
}
matches_reference() {
	cmp -s "$1/hl.exit" "$1/hlc.exit" && cmp -s "$1/hl.out" "$1/hlc.out" && cmp -s "$1/hl.err" "$1/hlc.err"
}
# Keeps the HashLink result in WORK for later runs. `mkdir` claims the entry, as runs in other modes may be making the same one;
# `complete` is written last, and an entry without it is not read.
keep_reference() {
	local work=$1 entry=$reference_dir/$2
	if [[ $(cat "$work/hl.exit") != 124 ]] && mkdir "$entry" 2> /dev/null; then
		cp "$work/$2.hl" "$work/hl.exit" "$work/hl.out" "$work/hl.err" "$entry" && : > "$entry/complete"
	fi
}
# Runs a program's two builds, one after the other, as they may write the same files, and compares them.
check_program() {
	local index=$1 name=${names[$1]} work=$out_dir/${names[$1]} kept=0
	if [[ -f $work/kept ]]; then
		kept=1
	else
		run_program "$work" hl "$haxeon_hl" "$work/$name.hl"
		if [[ ${sources[$index]} == tests/programs/* ]]; then keep_reference "$work" "$name"; fi
	fi
	run_program "$work" hlc "$work/$name"
	if ((kept)) && ! matches_reference "$work"; then
		rm -rf "${reference_dir:?}/$name"
		run_program "$work" hl "$haxeon_hl" "$work/$name.hl"
	fi
	if matches_reference "$work"; then
		verdict "$name" "ok $name"
	else
		verdict "$name" "FAIL $name (exit $(cat "$work/hl.exit") vs $(cat "$work/hlc.exit"); $work)"
	fi
}

all=() missing=()
for index in "${!names[@]}"; do
	name=${names[$index]}
	work=$out_dir/$name
	rm -rf "$work"
	mkdir -p "$work"
	if [[ ! -f $root_dir/${sources[$index]} && ! -f ${sources[$index]} ]]; then
		verdict "$name" "FAIL $name (no ${sources[$index]})"
		continue
	fi
	reason=$(skip_reason "$name")
	if [[ -n $reason ]]; then
		verdict "$name" "SKIP $name ($reason)"
		continue
	fi
	all+=("$index")
	if [[ ${sources[$index]} == tests/programs/* && -f $reference_dir/$name/complete ]]; then
		cp "$reference_dir/$name"/{"$name.hl",hl.exit,hl.out,hl.err} "$work"
		: > "$work/kept"
	else
		missing+=("$index")
	fi
done

compile_programs hl ${missing[@]+"${missing[@]}"}
for index in ${missing[@]+"${missing[@]}"}; do
	name=${names[$index]}
	work=$out_dir/$name
	if [[ ! -f $work/$name.hl ]]; then
		verdict "$name" "FAIL $name (hl compile: $(grep -m1 'E[0-9]\{4\}\|Uncaught\|failed\|error' "$work/hl.log" | cut -c1-160))"
	fi
done
phase "HashLink compiles (${#missing[@]} of ${#all[@]}, the rest kept)"

building=()
for index in ${all[@]+"${all[@]}"}; do
	if ! judged "${names[$index]}"; then building+=("$index"); fi
done
if ((aot_compiler)); then
	haxeon_run_compiler() { (cd "$root_dir" && "$aot_executable" "$@"); }
fi
compile_programs hlc ${building[@]+"${building[@]}"}
: > "$out_dir/programs.list"
runnable=()
for index in ${building[@]+"${building[@]}"}; do
	name=${names[$index]}
	work=$out_dir/$name
	if grep -q "^wrote [0-9]* C sources" "$work/hlc.log" && [[ -f $work/$name.c/natives.txt ]]; then
		echo "$name|$(native_path "$work")" >> "$out_dir/programs.list"
		runnable+=("$index")
	elif grep -q "C backend:" "$work/hlc.log"; then
		verdict "$name" "UNSUPPORTED $name: $(grep -o 'C backend: .*' "$work/hlc.log" | head -1 | cut -c1-160)"
	else
		verdict "$name" "FAIL $name (hlc compile: $(grep -m1 'E[0-9]\{4\}\|Uncaught\|failed\|error' "$work/hlc.log" | cut -c1-160))"
	fi
done
phase "C backend compiles"

# One build of every executable. What does not build is built again alone, for a log of its own.
if ((${#runnable[@]} > 0)); then
	build=$out_dir/build
	rm -rf "$build"
	if ! cmake -S "$root_dir/tests/aot" -B "$build" -G Ninja -DCMAKE_MAKE_PROGRAM="$ninja" -DHaxeon_DIR="$sdk/cmake" \
		-DPROGRAMS="$(native_path "$out_dir/programs.list")" -DDEVELOPMENT="$development" -DOPTIMIZED_DEBUG="$optimized_debug" ${toolchain:+-DCMAKE_C_COMPILER="$toolchain"} \
		${sanitizer_flags[@]+"${sanitizer_flags[@]}"} > "$out_dir/c-build.log" 2>&1; then
		tail -40 "$out_dir/c-build.log"
		echo "FAIL: the C build does not configure ($out_dir/c-build.log)" >&2
		exit 1
	fi
	phase "C build configuration"
	if ! "$ninja" -C "$build" -j "$jobs" -k 0 >> "$out_dir/c-build.log" 2>&1; then
		for index in "${runnable[@]}"; do
			name=${names[$index]}
			work=$out_dir/$name
			if ! "$ninja" -C "$build" -j "$jobs" "program-$name" > "$work/c-build.log" 2>&1; then
				verdict "$name" "FAIL $name (C build: $(grep -m1 'error' "$work/c-build.log" | cut -c1-160); $work/c-build.log)"
			fi
		done
	fi
	phase "C build"
fi

# Each runner takes the next program no other has (`mkdir` claims it), so a slow one holds up only its own runner.
run_programs() {
	local index
	for index in ${runnable[@]+"${runnable[@]}"}; do
		if ! judged "${names[$index]}" && mkdir "$out_dir/${names[$index]}/.claimed" 2> /dev/null; then
			check_program "$index"
		fi
	done
}
for ((runner = 0; runner < jobs; runner++)); do
	run_programs &
done
wait
phase "runs"

passed=0 failed=0 unsupported=0 skipped=0
for name in "${names[@]}"; do
	result=$(cat "$out_dir/$name/.verdict" 2>/dev/null || echo "FAIL $name (no result)")
	case $result in
	ok*) passed=$((passed + 1)); ((verbose)) && echo "$result" ;;
	UNSUPPORTED*) unsupported=$((unsupported + 1)); ((verbose)) && echo "$result" ;;
	SKIP*) skipped=$((skipped + 1)); echo "$result" ;;
	*) failed=$((failed + 1)); echo "$result" ;;
	esac
done
echo "aot programs: $passed passed, $failed failed, $unsupported unsupported, $skipped skipped"
((failed == 0))
