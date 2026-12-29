#!/usr/bin/env bash
# The compilation unit cache through `haxeon build`, in compiles of their own (HAXEON_COMPILER_SERVER=0), as CI builds:
# - the program's compile reads the units the package's own compile saved, and later builds with unchanged sources read them all;
# - every build's bytecode is the one HAXEON_UNIT_CACHE=off makes, though the cache served another program before;
# - an SDK with a prebuilt standard library (`haxeon dev build-stdlib-cache`) serves the first build of a project;
# - the cache stays within its limit.
# How many stored modules a compile restored is what `-v detailed` says; the bytes alone would pass with a cache nobody reads.
set -euo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/haxeon-unit-cache-XXXXXX")" && pwd -P)
trap 'rm -rf -- "$work"' EXIT
export HAXEON_COMPILER_SERVER=0
unset HAXEON_UNIT_CACHE_READONLY
cli="$repo_dir/scripts/haxeon"

project() { # NAME: an application of its own on the package
	mkdir -p "$work/$1/src"
	cat > "$work/$1/haxeon.toml" <<TOML
version = 1
entry = "Main"
sourceRoots = ["src"]
target = "host"

[package]
name = "$1"

[dependencies]
shape-kit = { path = "../shapes" }
TOML
}

mkdir -p "$work/shapes/src/shapes"
cat > "$work/shapes/haxeon.toml" <<'TOML'
version = 1
sourceRoots = ["src"]
target = "host"

rootPackage = "shapes"

[package]
name = "shape-kit" # not the package its sources declare, by which the compiler knows the unit
TOML
cat > "$work/shapes/src/shapes/Shape.hx" <<'HX'
package shapes;

import std.regex.Regex;

typedef Corner = {x:Float, y:Float, name:String};

enum Outcome<T> {
	Found(value:T);
	Missing(reason:String);
}

class Shape {
	static final checks:Array<String->Bool> = [isNamed, text -> text.byteLength() < 9];

	public final corners = new Map<String, Corner>();

	public function new() {}

	static function isNamed(text:String):Bool
		return Regex.compile("^[a-z]+$").unwrap().isMatch(text);

	public function add(name:String, x:Float, y:Float):Outcome<Corner> {
		for (check in checks)
			if (!check(name))
				return Missing(name);
		var corner = {x: x, y: y, name: name};
		corners.set(name, corner);
		return Found(corner);
	}

	public function sum(weigh:Corner->Float):Float {
		var sum = 0.0;
		for (name => corner in corners)
			sum += weigh(corner) + name.byteLength();
		return sum;
	}
}
HX
project first
cat > "$work/first/src/Main.hx" <<'HX'
import shapes.Shape;

function flat(corner:Corner):Float
	return corner.x + corner.y;

function main():Int {
	var shape = new Shape();
	shape.add("left", 1, 2);
	var refused = switch shape.add("NOT", 3, 4) {
		case Missing(reason): reason.byteLength();
		case Found(_): 90;
	};
	return shape.sum(flat) + refused == 10 ? 0 : 1;
}
HX
# Reaches other parts of the library and of the package than the first: nothing of the first's may come along.
project second
cat > "$work/second/src/Main.hx" <<'HX'
import shapes.Shape.Outcome;
import std.json.Json;

function describe<T>(outcome:Outcome<T>):String
	return switch outcome {
		case Found(value): 'found $value';
		case Missing(reason): reason;
	};

function main():Int
	return describe(Found(12)) == "found 12" && Json.parse("[1, 2]").isOk() ? 0 : 1;
HX

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

built=0
# build PROJECT CACHE [CLI]: a build of its own into $out, whose program must run; `restored` is what its compiles took from units
build() {
	built=$((built + 1))
	out="$work/build-$built"
	local log="$work/build-$built.log"
	HAXEON_UNIT_CACHE="$2" "${3:-$cli}" build -v detailed --project "$work/$1" --build-dir "$out" > "$log" 2>&1 || {
		tail -n 40 "$log" >&2
		fail "build $built ($1, cache $2) failed"
	}
	out="$out/host/main.hl"
	"$repo_dir/out/sdk/bin/hl" "$out" || fail "the program of build $built ($1, cache $2) exited with $?"
	restored=$(sed -n 's/.*stored modules restored: \([0-9]*\) of.*/\1/p' "$log" | tail -n 1)
	restored=${restored:-0}
}

for name in first second; do
	build "$name" off
	((restored == 0)) || fail "HAXEON_UNIT_CACHE=off restored $restored modules"
	declare "plain_$name=$out"
done

same() { # PROJECT WHAT
	local plain="plain_$1"
	cmp -- "${!plain}" "$out" || fail "$2 differs from the build without units"
	echo "ok: $2: $restored stored modules, byte-identical"
}

cache="$work/units"
build first "$cache"
same first "the build that fills the cache"
for repeat in 1 2; do
	build first "$cache"
	((restored > 0)) || fail "repeated build $repeat read no units"
	grep -q "unit shapes is in the unit cache" "$work/build-$built.log" || fail "repeated build $repeat compiled the package's unit again"
	same first "repeated build $repeat"
done
rm -rf "$cache/shapes" # leaves what the first program saved of the standard library
build second "$cache"
((restored > 0)) || fail "the second program read no units of the first's cache"
same second "the second program's first build"
sed -i.bak 's/3, 4/5, 6/' "$work/first/src/Main.hx"
build first off
plain_first=$out
build first "$cache"
((restored > 0)) || fail "an edited program read no units"
same first "the edited program's build"
size=$(($(du -sk "$cache" | cut -f1) / 1024))
((size <= 512)) || fail "the cache has $size MiB, over its limit of 512"

# An SDK of its own with the standard library built in, which its launcher finds by its own place.
sdk="$work/sdk"
mkdir -p "$sdk"
for entry in "$repo_dir"/out/sdk/*; do
	case ${entry##*/} in
	bin | haxeon-sdk.toml) cp -R "$entry" "$sdk/" ;;
	unit-cache) ;;
	*) ln -s "$entry" "$sdk/" ;;
	esac
done
"$cli" dev build-stdlib-cache --output="$sdk/unit-cache" --target=hl --build-mode=development > "$work/stdlib.log" 2>&1 || {
	tail -n 40 "$work/stdlib.log" >&2
	fail "haxeon dev build-stdlib-cache failed"
}
build second "$work/empty" "$sdk/bin/haxeon"
((restored > 0)) || fail "the first build did not find the SDK's prebuilt standard library"
same second "the first build with a prebuilt standard library"

echo "PASS: unit cache builds"
