#!/usr/bin/env bash
# haxeon doc (docs/reference/cli/build-run.md): a library package with no entry is described, its internal declarations
# marked so, but not its dependency, though the types its API refers to are in the description; --output chooses the file.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
haxeon=$root/scripts/haxeon
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-doc.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
export HAXEON_COMPILER_SERVER=0

mkdir -p "$work/shapes/src/shapes" "$work/library/src/library/internal"
cat > "$work/shapes/haxeon.toml" <<'TOML'
version = 1
sourceRoots = ["src"]

[package]
name = "shapes"
TOML
cat > "$work/shapes/src/shapes/Size.hx" <<'HAXE'
package shapes;

typedef Size = {
	var width:Int;
	var height:Int;
}
HAXE
cat > "$work/library/haxeon.toml" <<'TOML'
version = 1
sourceRoots = ["src"]

[package]
name = "library"

[dependencies]
shapes = { path = "../shapes" }
TOML
cat > "$work/library/src/library/Panel.hx" <<'HAXE'
package library;

import library.internal.Layout;
import shapes.Size;

/** A panel of a fixed size. */
class Panel {
	public final size:Size;

	public function new(size:Size) {
		this.size = size;
	}

	public function area():Int {
		return Layout.area(size);
	}
}
HAXE
cat > "$work/library/src/library/internal/Layout.hx" <<'HAXE'
package library.internal;

internal class Layout {
	public static function area(size:shapes.Size):Int {
		return size.width * size.height;
	}
}
HAXE

cd "$work/library"
"$haxeon" doc
"$haxeon" doc --output "$work/api.json"
cmp build/api.json "$work/api.json"
python3 - "$work/api.json" <<'PY'
import json
import sys

model = json.load(open(sys.argv[1]))
assert model["described"] == ["library.Panel", "library.internal.Layout"], model["described"]
types = {entry["path"]: entry for entry in model["types"]}
assert "shapes.Size" in types, "the dependency type the API names is missing"
assert types["library.internal.Layout"]["source"]["visibility"] == "internal", types["library.internal.Layout"]["source"]
panel = types["library.Panel"]
constructor = next(member for member in panel["members"] if member["kind"] == "constructor")
assert constructor["arguments"][0]["type"] == {"kind": "named", "path": "shapes.Size", "arguments": []}, constructor
assert panel["source"]["documentation"]["markdown"] == "A panel of a fixed size."
# Each source belongs to its package, at a path relative to the package's root: nothing names this machine's directories.
assert (panel["package"], panel["source"]["position"]["file"]) == ("library", "src/library/Panel.hx"), panel["source"]
assert (types["shapes.Size"]["package"], types["shapes.Size"]["source"]["position"]["file"]) == ("shapes", "src/shapes/Size.hx")
assert '"/' not in open(sys.argv[1]).read().replace('"/"', ""), "an absolute path is in the description"
PY

# A package that requires its documentation fails check and doc on each undocumented declaration of its own API: not on
# its dependency's, nor its internal ones, nor a member that inherits the comment of the one it implements.
mkdir -p "$work/measured/src/measured"
cat > "$work/measured/haxeon.toml" <<'TOML'
version = 1
sourceRoots = ["src"]

[package]
name = "measured"
documentation = "required"

[dependencies]
shapes = { path = "../shapes" }
TOML
cat > "$work/measured/src/measured/Measured.hx" <<'HAXE'
package measured;

/** Something with an area. */
interface Measured {
	/** The area, in square units. */
	function area():Int;
}
HAXE
cat > "$work/measured/src/measured/Box.hx" <<'HAXE'
package measured;

import shapes.Size;

/** A box of a fixed size. */
class Box implements Measured {
	public final size:Size;

	/** A box of `size`. */
	public function new(size:Size) {
		this.size = size;
	}

	public function area():Int {
		return Corner.count() * size.width * size.height;
	}

	public static function unit():Box {
		return new Box({width: 1, height: 1});
	}
}

internal class Corner {
	public static function count():Int {
		return 1;
	}
}
HAXE
cd "$work/measured"
for command in check doc; do
	if "$haxeon" "$command" --color=never --diagnostic-format=short > "$work/$command.log" 2>&1; then
		cat "$work/$command.log" >&2
		echo "FAIL: haxeon $command passed a package that requires documentation with undocumented declarations" >&2
		exit 1
	fi
	reported=$(grep -oE 'E1032: Public [a-z]+ "[A-Za-z.]+"' "$work/$command.log" | sort | tr '\n' ';')
	if [[ "$reported" != 'E1032: Public field "Box.size";E1032: Public method "Box.unit";' ]]; then
		cat "$work/$command.log" >&2
		echo "FAIL: haxeon $command reported \"$reported\", not Box.size and Box.unit" >&2
		exit 1
	fi
done
perl -pi -e 's|^	public final size:Size;|	/** The size it was made with. */\n	public final size:Size;|; s|^	public static function unit|	/** A box of one by one. */\n	public static function unit|' src/measured/Box.hx
"$haxeon" check
"$haxeon" doc
python3 - build/api.json <<'PY'
import json
import sys

model = json.load(open(sys.argv[1]))
box = next(entry for entry in model["types"] if entry["path"] == "measured.Box")
area = next(member for member in box["members"] if member["name"] == "area")
assert area["source"]["documentation"] is None, area
assert area["overrides"] == "measured.Measured", area
assert area["inherited"]["from"] == "measured.Measured", area
assert area["inherited"]["documentation"]["markdown"] == "The area, in square units.", area
PY
# A flat-layout library package (dotted name, no entry, no rootPackage, default scopeSourceRoots = true) scopes its own
# source roots so cross-file imports resolve under its package name.
mkdir -p "$work/flatlib/src"
cat > "$work/flatlib/haxeon.toml" <<'TOML'
version = 1
sourceRoots = ["src"]

[package]
name = "foo.bar"
TOML
cat > "$work/flatlib/src/Types.hx" <<'HAXE'
package foo.bar;

/** A two-dimensional point. */
struct Point {
	public final x:Float;
	public final y:Float;
}
HAXE
cat > "$work/flatlib/src/Api.hx" <<'HAXE'
package foo.bar;

import foo.bar.Types.Point;

/** Operations over points. */
class Api {
	/** Returns the origin point. */
	public static function origin():Point {
		return new Point(0.0, 0.0);
	}
}
HAXE
cd "$work/flatlib"
"$haxeon" doc --output "$work/flatlib-api.json"
python3 - "$work/flatlib-api.json" <<'PY'
import json
import sys

model = json.load(open(sys.argv[1]))
assert model["described"] == ["foo.bar.Api", "foo.bar.Types"], model["described"]
types = {entry["path"]: entry for entry in model["types"]}
assert "foo.bar.Api" in types, types.keys()
assert "foo.bar.Types.Point" in types or "foo.bar.Point" in types, types.keys()
api = types["foo.bar.Api"]
assert (api["package"], api["source"]["position"]["file"]) == ("foo.bar", "src/Api.hx"), api["source"]
PY

# --output-dir describes many packages from one compiler process, each exactly as haxeon doc describes it alone.
sed -i.bak 's/^	public final size/	\/** Its size. *\/\n	public final size/' "$work/library/src/library/Panel.hx" && rm "$work/library/src/library/Panel.hx.bak"
mkdir -p "$work/program/src" "$work/checks/src" "$work/alone"
printf 'version = 1\nentry = "Main"\n\n[package]\nname = "program"\n\n[dependencies]\nlibrary = { path = "../library" }\n' > "$work/program/haxeon.toml"
printf 'import library.Panel;\n\nfunction main():Void\n\tprintln(new Panel({width: 2, height: 3}).area());\n' > "$work/program/src/Main.hx"
printf 'version = 1\n\n[package]\nname = "checks"\n\n[dependencies]\nmeasured = { path = "../measured" }\n' > "$work/checks/haxeon.toml"
printf 'import measured.Box;\n\n@:test function unit():Void\n\tstd.test.Expect.equal(Box.unit().area(), 1);\n' > "$work/checks/src/BoxTests.hx"
cat > "$work/all.workspace.toml" <<'TOML'
version = 1
buildDir = "build/workspace"

[dependencies]
"foo.bar" = { path = "flatlib" }

[[projects]]
path = "program/haxeon.toml"
name = "program"

[[projects]]
path = "checks/haxeon.toml"
name = "checks"
TOML
for package in shapes library measured flatlib; do
	"$haxeon" doc --project "$work/$package/haxeon.toml" --output "$work/alone/$package.json" > /dev/null
done
mv "$work/alone/flatlib.json" "$work/alone/foo.bar.json"

# The descriptions in directory $1 are of the packages named after it, and those of haxeon doc.
expect_described() {
	local directory=$1 package
	shift
	if [[ "$(ls "$directory")" != "$(printf '%s.json\n' "$@" | sort)" ]]; then
		echo "FAIL: described $(ls "$directory" | tr '\n' ' '), not $*" >&2
		exit 1
	fi
	for package in "$@"; do
		cmp "$directory/$package.json" "$work/alone/$package.json"
	done
}

cd "$work"
# Neither the program nor the tests are described, but what they depend on is; and the packages were typed together.
"$haxeon" doc --workspace all.workspace.toml --output-dir "$work/shared" --verbosity=detailed > "$work/shared.log" 2>&1 || { cat "$work/shared.log" >&2; exit 1; }
expect_described "$work/shared" foo.bar library measured shapes
grep -q 'for 4 descriptions together' "$work/shared.log" || { cat "$work/shared.log" >&2; echo "FAIL: the packages were not typed together" >&2; exit 1; }
"$haxeon" doc --output-dir "$work/found" > /dev/null
expect_described "$work/found" foo.bar library measured shapes
"$haxeon" doc --from-project program --output-dir "$work/reached" > /dev/null
expect_described "$work/reached" library shapes
"$haxeon" doc --project flatlib --project=measured/haxeon.toml --output-dir "$work/named" > /dev/null
expect_described "$work/named" foo.bar measured
[[ -z "$(find "$work" -name 'batch-*')" ]] || { echo "FAIL: haxeon doc left its batch files behind" >&2; exit 1; }

# Runs haxeon doc with the arguments after $1, which must fail and say $1.
expect_failure() {
	local message=$1
	shift
	if "$haxeon" doc "$@" --color=never > "$work/failure.log" 2>&1; then
		echo "FAIL: haxeon doc $* passed" >&2
		exit 1
	fi
	grep -qF -- "$message" "$work/failure.log" || { cat "$work/failure.log" >&2; echo "FAIL: haxeon doc $* did not say: $message" >&2; exit 1; }
}

# A package that does not type, or lacks documentation it requires, fails as it does alone, which writes the description of the
# second all the same; the others are described.
mkdir -p "$work/broken/src/broken" "$work/bare/src/bare"
printf 'version = 1\n\n[package]\nname = "broken"\n' > "$work/broken/haxeon.toml"
printf 'package broken;\n\nfunction wrong():Int\n\treturn "text";\n' > "$work/broken/src/broken/Wrong.hx"
printf 'version = 1\n\n[package]\nname = "bare"\ndocumentation = "required"\n' > "$work/bare/haxeon.toml"
printf 'package bare;\n\nfunction plain():Int\n\treturn 1;\n' > "$work/bare/src/bare/Plain.hx"
expect_failure "2 of 4 packages failed: bare, broken" --project broken --project bare --project library --project shapes --output-dir "$work/partial"
grep -q 'broken/src/broken/Wrong.hx:4' "$work/failure.log"
grep -q 'E1032' "$work/failure.log"
if "$haxeon" doc --project bare --output "$work/alone/bare.json" > /dev/null 2>&1; then
	echo "FAIL: haxeon doc passed a package without the documentation it requires" >&2
	exit 1
fi
expect_described "$work/partial" bare library shapes

mkdir -p "$work/twin/src/shapes"
sed 's/^name = .*/name = "shapes"/' "$work/shapes/haxeon.toml" > "$work/twin/haxeon.toml"
cp "$work/shapes/src/shapes/Size.hx" "$work/twin/src/shapes/"
expect_failure 'Two packages are named "shapes"' --project shapes --project twin --output-dir "$work/twins"
expect_failure 'requires "--output-dir DIR"' --workspace all.workspace.toml
expect_failure '"--output" names one description' --workspace all.workspace.toml --output-dir "$work/x" --output "$work/y.json"
expect_failure 'takes no "--output-dir"' --standard-library --project shapes --output-dir "$work/x"

# --standard-library describes each module of the standard library for the target, with no project, each source relative to
# the directory the standard library is in; the Wasm host's interface is not the host target's. The standard library requires
# its documentation, on every target: the description of each fails on an undocumented declaration.
mkdir -p "$work/anywhere"
cd "$work/anywhere"
if "$haxeon" doc --standard-library --project "$work/library" > "$work/standard-project.log" 2>&1; then
	echo "FAIL: haxeon doc took --standard-library with --project" >&2
	exit 1
fi
"$haxeon" doc --standard-library
python3 - build/api.json "$root" <<'PY'
import json
import sys

model = json.load(open(sys.argv[1]))
described = set(model["described"])
for module in ["StringTools", "haxe.io.Bytes", "std.reactive.Signal", "portable.toml.TomlParser"]:
    assert module in described, module
assert not [module for module in described if module.startswith("runtime.wasm.")], "the Wasm host interface was described"
types = {entry["path"]: entry for entry in model["types"]}
assert (types["StringTools"]["package"], types["StringTools"]["source"]["position"]["file"]) == (None, "stdlib/compat/StringTools.hx")
assert types["portable.toml.TomlParser"]["source"]["position"]["file"] == "lib/portable/portable/toml/TomlParser.hx"
assert sys.argv[2] not in open(sys.argv[1]).read(), "this machine's path is in the description"
PY
for target in wasm32 wasm-gc; do
	"$haxeon" doc --standard-library --target "$target" --output "$work/standard-$target.json"
	python3 - "$work/standard-$target.json" <<'PY'
import json
import sys

assert "runtime.wasm.Callbacks" in json.load(open(sys.argv[1]))["described"], "a Wasm target's description lacks its host interface"
PY
done
echo "PASS: haxeon doc describes a library's own public modules, without an entry, a package can require its documentation, the standard library is described, and many packages are described at once as each is alone"
