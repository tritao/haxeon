#!/usr/bin/env bash
# The debugger scripts (tools/debug, docs/adr/0026 decision 5): a program compiled ahead of time with -g and without inlining
# stops in gdb with haxeon_gdb.py sourced, which must print its Strings, Bytes, arrays, map, enums, Null<T> and Dynamic boxes,
# closure and objects as Haxe values, print nothing for memory that is no value, and give a backtrace through a runtime
# native. It also tests the scripts' decoding against mock memory, and haxeon_lldb.py against mock values
# (test-aot-debug-printers.py). Skipped where gdb has no Python.
set -euo pipefail
root_dir=$(cd "$(dirname "$0")/../.." && pwd)
source "$root_dir/scripts/lib/env.sh"

# The scripts themselves, which need no debugger.
python3 -B "$root_dir/tests/integration/test-aot-debug-printers.py"

if [[ $(uname -s) != Linux ]] || ! command -v gdb > /dev/null ||
	! gdb -q -batch -nx -ex 'python print("python")' 2> /dev/null | grep -qx python; then
	echo "SKIP: aot debug printers: needs gdb with Python on Linux"
	exit 0
fi

"$root_dir/scripts/build-native.sh"
source "$root_dir/scripts/lib/haxeon-compiler.sh"
work=$haxeon_suite_out/aot-debug-printers
rm -rf "$work"
mkdir -p "$work/c"

haxeon_compile --target=hlc --no-inline --entry=AotDebugPrinters --root=tests/aot/debug-printers --root=stdlib \
	--output="$work/c/probe" tests/aot/debug-printers/AotDebugPrinters.hx
cmake -S "$root_dir/tests/aot/debug-printers" -B "$work/build" -DHaxeon_DIR="$root_dir/out/sdk/cmake" \
	-DSOURCES_DIR="$work/c/probe.c" > "$work/cmake.log" 2>&1 || { cat "$work/cmake.log"; exit 1; }
cmake --build "$work/build" > "$work/build.log" 2>&1 || { cat "$work/build.log"; exit 1; }

cat > "$work/commands.gdb" <<EOF
set pagination off
set confirm off
source $root_dir/out/sdk/share/debug/haxeon_gdb.py
source $root_dir/out/sdk/share/debug/haxeon_gdb.py
break hx_AotDebugPrinters_stop
run
echo == values\n
print v0
print v1
print v2
print v3
print v4
print v5
print v6
print v7
print v8
print v9
print v10
print v11
print v12
print v13
echo == raw\n
print /r v0
echo == not values\n
print (varray *) 0x10
print (hlc_obj_String *) v11
print (vdynamic *) 0
echo == native\n
break hx___bytes_of_string
continue
backtrace
EOF
# A failure to run or a Python error leaves its message in the output, which the assertions read.
LC_ALL=C.UTF-8 gdb -q -batch -nx -x "$work/commands.gdb" "$work/build/probe" > "$work/gdb.out" 2>&1 ||
	{ cat "$work/gdb.out"; echo "FAIL: gdb failed" >&2; exit 1; }

# In a C locale, which cannot write non-ASCII text, it is escaped rather than a Python error.
printf 'source %s\nbreak hx_AotDebugPrinters_stop\nrun\nprint v1\n' "$root_dir/out/sdk/share/debug/haxeon_gdb.py" > "$work/c-locale.gdb"
LC_ALL=C gdb -q -batch -nx -x "$work/c-locale.gdb" "$work/build/probe" > "$work/c-locale.out" 2>&1
if ! grep -qF '$1 = "h\xe9llo \u2713 \U0001f600"' "$work/c-locale.out"; then
	cat "$work/c-locale.out"
	echo "FAIL: aot debug printers: non-ASCII text in a C locale" >&2
	exit 1
fi

failed=0
expect() {
	if ! grep -qE -- "$1" "$work/gdb.out"; then
		echo "FAIL: aot debug printers: no line matches: $1" >&2
		failed=1
	fi
}
# The values, in the order printed.
expect '^\$1 = "hello"$'
expect '^\$2 = "héllo ✓ 😀"$'
expect '^\$3 = Bytes\(length=4\) 41 42 00 ff \|AB\.\.\| = \{65 .A., 66 .B.,'
expect '^\$4 = Array<Int>\(length=3\) = \{1, 2, 3\}$'
expect '^\$5 = Array<String>\(length=2\) = \{"alpha", "beta"\}$'
expect '^\$6 = Shape\.Empty$'
expect '^\$7 = Shape\.Pair\(7, Shape\.Circle\(2\.5, "c"\)\) = \{7, Shape\.Circle\(2\.5, "c"\) = \{2\.5, "c"\}\}$'
expect '^\$8 = 99$'
expect '^\$9 = "dyn text"$'
expect '^\$10 = Shape\.Circle\(4\.0, "d"\) = \{4, "d"\}$'
# Array<Null<Int>> is stored as an unboxed value array (`hx_value_array_type`, present flag + int).
expect '^\$11 = Array<struct>\(length=3\)$'
# A Null<Int> field is stored as a flag and a value, which read as one.
expect '^\$12 = Item = \{.*count = 42.*\}$'
expect '^\$12 = Item = \{.*missing = null.*\}$'
expect '^\$12 = Item = \{.*id = 5.*label = "five".*\}$'
expect '^\$13 = HashMap<String,Int>\(size=5\) = \{\["k0"\] = 0, \["k1"\] = 1, \["k3"\] = 3, \["k4"\] = 4, \["k5"\] = 5\}$'
expect '^\$14 = closure .*lambda.* bound=.*offset: 10'
# print /r shows the C value, and memory that is no value is left to gdb.
expect '^\$15 = \(hlc_obj_String \*\) 0x'
expect '^\$16 = \(varray \*\) 0x10$'
expect '^\$17 = \(hlc_obj_String \*\) 0x'
expect '^\$18 = null$'
# The backtrace: the runtime's native, then the Haxe frames (the standard library's, then the program's) with their values,
# out to main.
expect '^#0 .*hx___bytes_of_string'
expect '^#1 .*hx_std_bytes_Bytes_ofString \(v0="héllo ✓ 😀", v1=1\) at .*Bytes\.hx:[0-9]+'
expect '^#2 .*hx_AotDebugPrinters_stop \(v0="hello", v1="héllo ✓ 😀", v2=Bytes\(length=4\).* at .*AotDebugPrinters\.hx:[0-9]+'
expect '^#3 .*hx_AotDebugPrinters_main \(\) at .*AotDebugPrinters\.hx:[0-9]+'
expect ' in main \('
if grep -qE 'Traceback|Python Exception|Error occurred in Python|Cannot access memory' "$work/gdb.out"; then
	echo "FAIL: aot debug printers: a printer failed" >&2
	failed=1
fi
if ((failed)); then
	cat "$work/gdb.out"
	exit 1
fi
sed -n '/^== values/,$p' "$work/gdb.out"
echo "aot debug printers: gdb prints Haxe values"
