#!/usr/bin/env bash
# A development build ahead of time is debugged by a native debugger (ADR 0026): gdb stops at Haxe lines and reads Haxe locals,
# reassigned ones too, and object fields by name. A release build keeps line tables only and gets no such locals.
set -euo pipefail

root_dir="$(cd "$(dirname "$0")/../.." && pwd)"
source "$root_dir/scripts/lib/env.sh"
if [[ $(uname -s) != Linux ]] || ! command -v gdb > /dev/null; then
	echo "SKIP: needs gdb on Linux"
	exit 0
fi
sources="$root_dir/tests/fixtures/aot-debug-locals"
out_dir="$haxeon_suite_out/aot-debug-locals"
rm -rf "$out_dir"
mkdir -p "$out_dir"

build() {
	"$root_dir/scripts/haxeon" dev aot --entry=Main "--output=$out_dir/$1/main" "--$1" "--root=$sources" "$sources/Main.hx"
}
line_of() {
	local line
	line=$(grep -n "// $1\$" "$sources/Main.hx" | cut -d: -f1)
	[[ -n $line ]] || { echo "FAIL: Main.hx has no line marked $1" >&2; exit 1; }
	echo "$line"
}

build development

# One gdb session: each stop prints what it is asked for as `CHECK name value`.
commands="$out_dir/commands.gdb"
{
	echo "set pagination off"
	echo "set print thread-events off"
	for marker in BP_FIRST BP_BEFORE BP_BETWEEN BP_AFTER BP_LOOP BP_DONE BP_AWKWARD BP_OBJECT BP_METHOD; do
		echo "break Main.hx:$(line_of "$marker")"
	done
	echo "run"
} > "$commands"
show() {
	local expression
	for expression in "$@"; do
		printf 'echo CHECK %s =\noutput %s\necho \\n\n' "$expression" "$expression" >> "$commands"
	done
}
next_stop() { echo "continue" >> "$commands"; }
show start; next_stop
show count start; next_stop
show count; next_stop
show count start; next_stop
show i square acc; next_stop
show i square acc; next_stop
show i square acc; next_stop
show i square acc; next_stop
show acc; next_stop
show seed v0_1 s1_1 memcpy_1 my_hl_value register_1 total my_hl my_hl_1; next_stop
show 'point->x' 'point->y' 'point->int_1' 'point->t_1' 'point->errno_1' 'point->NULL_1' 'point->_count' \
	'point->label->f1' 'other->x' name; next_stop
show total scale 'this->y'
echo "info locals" >> "$commands"

output="$out_dir/gdb.txt"
haxeon_timeout 120 gdb -q -batch -nx -x "$commands" "$out_dir/development/main" > "$output" 2>&1 || {
	cat "$output" >&2
	echo "FAIL: gdb failed" >&2
	exit 1
}

# What the stops print, in order, without the space after `=`.
expected="$out_dir/expected.txt"
cat > "$expected" <<'VALUES'
CHECK start =4
CHECK count =5
CHECK start =4
CHECK count =50
CHECK count =52
CHECK start =104
CHECK i =0
CHECK square =0
CHECK acc =0
CHECK i =1
CHECK square =0
CHECK acc =0
CHECK i =2
CHECK square =1
CHECK acc =1
CHECK i =3
CHECK square =4
CHECK acc =5
CHECK acc =14
CHECK seed =20
CHECK v0_1 =21
CHECK s1_1 =22
CHECK memcpy_1 =23
CHECK my_hl_value =24
CHECK register_1 =25
CHECK total =115
CHECK my_hl =25
CHECK my_hl_1 =26
CHECK point->x =3
CHECK point->y =4
CHECK point->int_1 =11
CHECK point->t_1 =12
CHECK point->errno_1 =13
CHECK point->NULL_1 =14
CHECK point->_count =15
CHECK point->label->f1 =5
CHECK other->x =3
CHECK total =14
CHECK scale =2
CHECK this->y =4
VALUES
# `name` is a String, which gdb prints as its struct; it only has to be there.
if ! grep '^CHECK ' "$output" | grep -v '^CHECK name =' | diff -u "$expected" -; then
	cat "$output" >&2
	echo "FAIL: gdb printed other values (- expected, + printed)" >&2
	exit 1
fi
grep -q '^CHECK name =(hlc_obj_String \*) 0x[0-9a-f]*[1-9a-f]' "$output" || {
	cat "$output" >&2
	echo "FAIL: gdb shows no String local" >&2
	exit 1
}

# A release build: optimized, line tables only, and no locals made for a debugger.
build release
ninja_file="$out_dir/release/main.build/build.ninja"
grep -q -- ' -O2 -g1 ' "$ninja_file" || { echo "FAIL: a release build is not -O2 -g1" >&2; exit 1; }
if grep -qE '^	int (count|square) = 0;' "$out_dir"/release/main.c/Main*.c; then
	echo "FAIL: a release build declares locals for a debugger" >&2
	exit 1
fi
grep -qE '^	int (count|square) = 0;' "$out_dir"/development/main.c/Main*.c || {
	echo "FAIL: a development build declares no locals for a debugger" >&2
	exit 1
}
grep -q -- ' -O0 -g ' "$out_dir/development/main.build/build.ninja" || { echo "FAIL: a development build is not -O0 -g" >&2; exit 1; }
[[ $("$out_dir/release/main" 2>&1) == $("$out_dir/development/main" 2>&1) ]] || {
	echo "FAIL: the release and development builds print different results" >&2
	exit 1
}
echo "PASS: gdb reads Haxe locals and fields of a development build by name"
