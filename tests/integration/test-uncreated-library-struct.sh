#!/usr/bin/env bash
# A library struct that implements an interface but that the app never creates: demand typing leaves its methods untyped,
# so nothing may ask for its interface box. A type test of it and a cast to it check its own type alone, and the
# interface's casts leave it out (IrValueInterfaceBoxes; IrProgram.createdClasses). Only a package build shows it: a
# program's own modules are typed in full. A Wasm build walks without pruning, which is the case the site's circuit-run
# build over haxeon-ui first hit ("Missing implementation of Scrollbar.body").
set -euo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/haxeon-uncreated-XXXXXX")" && pwd -P)
trap 'rm -rf -- "$work"' EXIT
cli="$repo_dir/scripts/haxeon"

mkdir -p "$work/shapes/src/shapes" "$work/app/src"
cat > "$work/shapes/haxeon.json" <<'JSON'
{
  "version": 1,
  "package": {
    "name": "shapes"
  },
  "sourceRoots": [
    "src"
  ],
  "scopeSourceRoots": false,
  "target": "host"
}
JSON
cat > "$work/shapes/src/shapes/Shape.hx" <<'HX'
package shapes;

/** Compared by value through the interface, as the UI's ValueView is. */
interface Shape extends Equatable {
	function area():Int;

	function same(other:Shape):Bool
		return other == this;
}

/** Created by no app here: its methods are typed only when something creates it. */
struct Square implements Shape {
	final side:Int;

	public function new(side:Int)
		this.side = side;

	public function area():Int
		return side * side;
}
HX
cat > "$work/app/haxeon.json" <<'JSON'
{
  "version": 1,
  "package": {
    "name": "uncreated-app"
  },
  "entry": "Main",
  "sourceRoots": [
    "src"
  ],
  "scopeSourceRoots": false,
  "dependencies": {
    "shapes": {
      "path": "../shapes"
    }
  },
  "target": "host"
}
JSON
cat > "$work/app/src/Main.hx" <<'HX'
import shapes.Shape;

struct Strip implements Shape {
	final width:Int;

	public function new(width:Int)
		this.width = width;

	public function area():Int
		return width * 6;
}

function main():Int {
	var dynamic:Dynamic = new Strip(7);
	var shape:Shape = cast dynamic;
	if (!shape.same(new Strip(7)))
		return 2;
	// Equality of two Dynamic values dispatches over every struct that can exist (IrValueDynamicDispatch).
	var other:Dynamic = new Strip(7);
	if (dynamic != other)
		return 3;
	return shape.area();
}
HX

(
	cd "$work/app"
	"$cli" build --target wasm32
	test -f build/wasm32/main.wasm
)
set +e
"$cli" run --project "$work/app"
status=$?
set -e
if [[ $status -ne 42 ]]; then
	echo "FAIL: the app over an uncreated library struct returned $status, not 42" >&2
	exit 1
fi
echo "PASS: an app over a library struct it never creates builds for wasm32 and runs on the host"
