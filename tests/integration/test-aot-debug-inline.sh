#!/usr/bin/env bash
# The calls the Haxe compiler inlines in an AOT build are frames (ADR 0026, decision 4): a helper of another file, inlined into
# another, both inlined twice into one function, is in the program's stack traces in every build mode, each copy with the line of
# its own call, and in the backtraces of gdb (haxeon_gdb.py) and lldb (haxeon_lldb.py's haxeon-bt) where installed, release
# builds included, which have no symbol table.
set -euo pipefail

root_dir="$(cd "$(dirname "$0")/../.." && pwd)"
source "$root_dir/scripts/lib/env.sh"
if [[ $(uname -s) != Linux ]]; then
	echo "SKIP: aot inline frames: needs Linux"
	exit 0
fi
sources="$root_dir/tests/fixtures/aot-debug-inline"
out_dir="$haxeon_suite_out/aot-debug-inline"
rm -rf "$out_dir"
mkdir -p "$out_dir"
fail() { echo "FAIL: aot inline frames: $1" >&2; exit 1; }

# What the program prints, with the directories of its sources left out.
cat > "$out_dir/expected.txt" <<'TRACES'
large: check:Checks.hx:5 < twice:Checks.hx:10 < step:Main.hx:8 < attempt:Main.hx:23 < main:Main.hx:30
large: check:Checks.hx:5 < twice:Checks.hx:10 < step:Main.hx:9 < attempt:Main.hx:23 < main:Main.hx:31
sum 14
TRACES
for mode in development release optimized-debug; do
	"$root_dir/scripts/haxeon" dev aot --entry=Main "--output=$out_dir/$mode/main" "--$mode" "--root=$sources" "$sources/Main.hx"
	"$out_dir/$mode/main" 2>&1 | sed -E 's#:[^ :]*/(Checks|Main)\.hx:#:\1.hx:#g' | diff -u "$out_dir/expected.txt" - ||
		fail "the stack traces of a $mode build (- expected, + printed)"
done
# The rows of the table are the evidence that the calls above were inlined, not left to the C compiler.
for mode in release optimized-debug; do
	grep -q 'hlc_inline_table' "$out_dir/$mode"/main.c/image.c || fail "a $mode build has no inline table"
done
! grep -q 'hx_Checks_[a-z]*(v' "$out_dir"/release/main.c/Main*.c || fail "the IR did not inline the calls of Checks"
echo "PASS: AOT stack traces show IR-inlined frames, in development, release and optimized-debug builds"

# The lines a debugger's backtrace at Checks.hx:5 has, for the copy called at Main.hx:$2, in output $1: gdb numbers the first
# of the lines of one frame only.
frames_of() {
	local frame='^(#[0-9]+ +)?(0x[0-9a-f]+ in )?'
	grep -qE "${frame}Checks\.check \(\) at .*Checks\.hx:5\$" "$1" || { cat "$1" >&2; fail "no frame of check"; }
	grep -qE "${frame}Checks\.twice \(\) at .*Checks\.hx:10\$" "$1" || { cat "$1" >&2; fail "no frame of twice"; }
	grep -qE "${frame}hx_Main_step .*Main\.hx:$2\$" "$1" || { cat "$1" >&2; fail "step is not at line $2"; }
}

if command -v gdb > /dev/null && gdb -q -batch -nx -ex 'python print("python")' 2> /dev/null | grep -qx python; then
	script="$root_dir/tools/debug/haxeon_gdb.py"
	# gdb binds a line to one of its two copies in step, the first.
	for mode in release optimized-debug; do
		output="$out_dir/gdb-$mode.txt"
		haxeon_timeout 120 gdb -q -batch -nx -ex "source $script" -ex 'set print thread-events off' -ex 'break Checks.hx:5' -ex run \
			-ex bt "$out_dir/$mode/main" > "$output" 2>&1 || { cat "$output" >&2; fail "gdb failed"; }
		frames_of "$output" 8
		! grep -qE 'Traceback|Python Exception|Error occurred in Python' "$output" || { cat "$output" >&2; fail "a gdb script failed"; }
	done
	# From the second throw, whose frames are at their calls: the other copy.
	output="$out_dir/gdb-throw.txt"
	haxeon_timeout 120 gdb -q -batch -nx -ex "source $script" -ex 'set print thread-events off' -ex 'set breakpoint pending on' \
		-ex 'break hl_throw' -ex run -ex 'continue' -ex bt -ex 'echo == unfiltered\n' -ex 'bt -no-filters' \
		"$out_dir/optimized-debug/main" > "$output" 2>&1 || { cat "$output" >&2; fail "gdb failed"; }
	sed -n '1,/^== unfiltered/p' "$output" > "$output.filtered"
	frames_of "$output.filtered" 9
	! sed -n '/^== unfiltered/,$p' "$output" | grep -q 'Checks\.check' ||
		{ cat "$output" >&2; fail "bt -no-filters shows inlined frames"; }
	echo "PASS: gdb shows IR-inlined frames"
else
	echo "SKIP: aot inline frames in gdb: needs gdb with Python"
fi

if command -v lldb > /dev/null; then
	# The first copy by its line, in a release build; each copy from its throw, in a build that has the symbol `hl_throw`.
	output="$out_dir/lldb-release.txt"
	haxeon_timeout 120 lldb --batch --no-lldbinit -o "command script import $root_dir/tools/debug/haxeon_lldb.py" \
		-o "breakpoint set --file Checks.hx --line 5" -o run -o haxeon-bt "$out_dir/release/main" > "$output" 2>&1 ||
		{ cat "$output" >&2; fail "lldb failed"; }
	throws="$out_dir/lldb-throw.txt"
	haxeon_timeout 120 lldb --batch --no-lldbinit -o "command script import $root_dir/tools/debug/haxeon_lldb.py" \
		-o "breakpoint set --name hl_throw" -o run -o haxeon-bt -o continue -o haxeon-bt "$out_dir/optimized-debug/main" \
		> "$throws" 2>&1 || { cat "$throws" >&2; fail "lldb failed"; }
	for expected in "$output:8" "$throws:8" "$throws:9"; do
		file=${expected%:*}
		for line in 'Checks\.check \[inlined by Haxe\] at Checks\.hx:5' 'Checks\.twice \[inlined by Haxe\] at Checks\.hx:10' \
			"hx_Main_step at Main\\.hx:${expected##*:}\$"; do
			grep -qE "$line" "$file" || { cat "$file" >&2; fail "lldb shows no line matching $line"; }
		done
	done
	echo "PASS: lldb shows IR-inlined frames"
else
	echo "SKIP: aot inline frames in lldb: needs lldb"
fi
