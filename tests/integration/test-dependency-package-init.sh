#!/usr/bin/env bash
# A two-package project whose dependency package defines `static function __init__()` on:
# - a static-only utility class (`dep.Memos`) that initializes a Mutex and Map and is never instantiated;
# - an imported-only self-registering feature class (`dep.BlockFeature`) that registers a factory closure;
# - ordered classes (`dep.OrderedA` depending on `dep.OrderedB`) verifying dependency order despite alphabetical order.
# Verifies all dependency `__init__()` methods run before dependent static field initializers and `main()`,
# both with the unit cache disabled and across cold/warm `.hxcu` unit-cache runs, and compiles cleanly to wasm32.
set -euo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/haxeon-dep-init-XXXXXX")" && pwd -P)
trap 'rm -rf -- "$work"' EXIT
cli="$repo_dir/scripts/haxeon"

mkdir -p "$work/dep/src/dep" "$work/app/src/app"
cat > "$work/dep/haxeon.toml" <<'TOML'
version = 1
sourceRoots = ["src"]
target = "host"

[package]
name = "dep"
TOML

cat > "$work/dep/src/dep/Registry.hx" <<'HX'
package dep;

class Registry {
	static var factories:Null<Map<String, () -> String>>;

	public static function register(name:String, factory:() -> String):Void {
		if (factories == null)
			factories = new Map<String, () -> String>();
		factories.set(name, factory);
	}

	public static function create(name:String):String {
		var map = factories;
		if (map == null)
			return "NO_FACTORIES";
		var fn = map.get(name);
		return fn == null ? "MISSING:" + name : fn();
	}
}
HX

cat > "$work/dep/src/dep/Memos.hx" <<'HX'
package dep;

import std.thread.Mutex;

class Memos {
	static var lock:Null<Mutex>;
	static var table:Null<Map<String, Int>>;

	static function __init__():Void {
		lock = new Mutex();
		table = new Map<String, Int>();
		table.set("answer", 42);
	}

	public static function lookup(key:String):Int {
		var m = lock;
		var t = table;
		if (m == null || t == null)
			throw "dep.Memos.__init__ did not run";
		m.acquire();
		var result = t.get(key) ?? -1;
		m.release();
		return result;
	}
}
HX

cat > "$work/dep/src/dep/BlockFeature.hx" <<'HX'
package dep;

class BlockFeature {
	static function __init__():Void {
		Registry.register("block", () -> new BlockFeature().tag());
	}

	public function new() {}

	public function tag():String
		return "block:ok";
}
HX

cat > "$work/dep/src/dep/OrderedB.hx" <<'HX'
package dep;

class OrderedB {
	public static var baseValue:Null<Int>;

	static function __init__():Void {
		baseValue = 10;
	}

	public static function get():Int
		return baseValue ?? -100;
}
HX

cat > "$work/dep/src/dep/OrderedA.hx" <<'HX'
package dep;

class OrderedA {
	public static var derivedValue:Null<Int>;

	static function __init__():Void {
		derivedValue = OrderedB.get() + 5;
	}

	public static function get():Int
		return derivedValue ?? -200;
}
HX

cat > "$work/app/haxeon.toml" <<'TOML'
version = 1
entry = "app.Main"
sourceRoots = ["src"]
target = "host"
outputDir = "build"

[package]
name = "dep-init-app"

[dependencies]
dep = { path = "../dep" }
TOML

cat > "$work/app/src/app/Main.hx" <<'HX'
package app;

import dep.BlockFeature;
import dep.Memos;
import dep.OrderedA;
import dep.Registry;

class Main {
	// Static field initializer in the dependent package must run AFTER all dependency __init__() methods.
	static final bootSum:Int = Memos.lookup("answer") + OrderedA.get();

	public static function main():Int {
		if (Memos.lookup("answer") != 42) {
			println("FAIL: Memos.lookup returned " + Memos.lookup("answer"));
			return 2;
		}
		if (OrderedA.get() != 15) {
			println("FAIL: OrderedA.get returned " + OrderedA.get());
			return 3;
		}
		if (bootSum != 57) {
			println("FAIL: bootSum was " + bootSum + ", expected 57");
			return 4;
		}
		var created = Registry.create("block");
		if (created != "block:ok") {
			println("FAIL: Registry.create(\"block\") returned " + created);
			return 5;
		}
		return 0;
	}
}
HX

run_check() {
	local label="$1"
	local cache_setting="$2"
	local status=0
	set +e
	HAXEON_COMPILER_SERVER=0 HAXEON_UNIT_CACHE="$cache_setting" "$cli" run --project "$work/app"
	status=$?
	set -e
	if [[ $status -ne 0 ]]; then
		echo "FAIL ($label): two-package dependency __init__ app exited with status $status" >&2
		exit 1
	fi
}

run_check "unit-cache=off" "off"
run_check "unit-cache=cold" "$work/unit-cache"
run_check "unit-cache=warm" "$work/unit-cache"

(
	cd "$work/app"
	HAXEON_COMPILER_SERVER=0 HAXEON_UNIT_CACHE=off "$cli" build --target wasm32 --compiler-only
	test -f build/wasm32/main.wasm
)

echo "PASS: dependency package __init__() runs before dependent static initializers and main() (unit-cache off/cold/warm + wasm32)"
