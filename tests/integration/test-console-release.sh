#!/usr/bin/env bash
# A console program's release build (`ConsoleProgram`): an executable in build/<os>/bin/ with the shared libraries of its
# native packages beside it, which runs started directly and after the directory is copied elsewhere; a build with no
# change leaves it alone, and the libraries of a dropped package are removed.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
haxeon=$root/scripts/haxeon
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-console-release.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
case "$(uname -s)" in
	MINGW* | MSYS* | CYGWIN*) os=windows suffix=.exe ;;
	Darwin) os=macos suffix= ;;
	*) os=linux suffix= ;;
esac

# Runs the executable $1 with no library path from the environment, from directory $2.
run_alone() {
	(cd "$2" && env -u LD_LIBRARY_PATH -u DYLD_LIBRARY_PATH "$1" "${@:3}")
}

export HAXEON_COMPILER_SERVER=0
cd "$work"
"$haxeon" create tool --template console
cd tool
bin=build/$os/bin
executable=$bin/tool$suffix

"$haxeon" build --build-mode release --plan > "$work/plan.log"
for step in program-configure program-build program-ship; do
	grep -F "$step:" "$work/plan.log"
done
"$haxeon" build --build-mode release
[[ $(run_alone "$work/tool/$executable" /) == "Hello from tool" ]]
[[ ! -e build/host/main.hl ]]

stamp=$(cksum < "$executable")
"$haxeon" build --build-mode release
[[ $(cksum < "$executable") == "$stamp" ]] || { echo "an unchanged build rebuilt the executable" >&2; exit 1; }

cat > src/Main.hx <<'HAXE'
import std.process.Environment;

function main():Int {
	println(Environment.arguments().join("|"));
	return 0;
}
HAXE
[[ $("$haxeon" run --build-mode release --quiet -- "two words" three) == "two words|three" ]]
[[ $(run_alone "$work/tool/$executable" / changed) == "changed" ]]

if "$haxeon" run --build-mode release --watch > "$work/watch.log" 2>&1; then
	echo "release watch unexpectedly succeeded" >&2
	exit 1
fi
grep -F 'cannot be watched or patched live' "$work/watch.log"

# A program that uses a package with native code ships that package's libraries beside it.
cat >> haxeon.toml <<TOML

[dependencies]
haxeon-credentials = { path = "$root/packages/credentials" }
TOML
cat > src/Main.hx <<'HAXE'
import haxeon.credentials.Credentials;

// Looking up a missing secret runs the module; a machine without a credential store answers an error, which ran it too.
function main():Int {
	println("found " + switch Credentials.get("haxeon-console-release", "nobody") {
		case Ok(found): found == null;
		case Err(_): true;
	});
	return 0;
}
HAXE
"$haxeon" build --build-mode release
ls "$bin" | grep -E 'nativekit_credentials' > /dev/null || { echo "the credentials package's library was not shipped" >&2; ls -A "$bin" >&2; exit 1; }
[[ $(run_alone "$work/tool/$executable" "$work/tool") == "found true" ]]
cp -R "$bin" "$work/shipped"
[[ $(run_alone "$work/shipped/tool$suffix" "$work/tool") == "found true" ]]

# Without the package, the next build removes what it shipped.
sed -i.bak '/^\[dependencies\]/,$d' haxeon.toml
cat > src/Main.hx <<'HAXE'
function main():Int {
	println("plain");
	return 0;
}
HAXE
"$haxeon" build --build-mode release
if ls "$bin" | grep -E 'nativekit' > /dev/null; then
	echo "libraries of a dropped package stayed in $bin; what the last publish recorded:" >&2
	ls -lA "$bin" >&2
	cat "$bin/.haxeon-published" >&2
	exit 1
fi
[[ $(run_alone "$work/tool/$executable" /) == "plain" ]]
plain_size=$(wc -c < "$executable")

# A HashLink library finds the VM's functions by name in the executable, which has all of them then, whether the program uses
# them or not: this one allocates with the collector, which the program above has, and matches with the regular expressions it lacks.
mkdir -p "$work/shout/src" "$work/shout/native"
cat > "$work/shout/haxeon.toml" <<'TOML'
version = 1
sourceRoots = ["src"]

[package]
name = "shout"
namespace = "shout"

[native]
sources = ["native/shout.c"]
TOML
cat > "$work/shout/src/Shout.hx" <<'HAXE'
package shout;

@:hlNative("shout", "digits")
extern function digits(text:runtime.RawBytes, length:Int):Int;
HAXE
cat > "$work/shout/native/shout.c" <<'C'
#define HL_NAME(n) shout_##n
#include <hl.h>

typedef struct _ereg ereg;
HL_API ereg *hl_regexp_new_options( vbyte *text, vbyte *options );
HL_API bool hl_regexp_match( ereg *e, vbyte *text, int pos, int len );
HL_API int hl_regexp_matched_pos( ereg *e, int m, int *len );

/* The length of the first run of digits in the Latin-1 `text`. */
HL_PRIM int HL_NAME(digits)( vbyte *text, int length ) {
	uchar *wide = (uchar*)hl_gc_alloc_noptr((length + 1) * (int)sizeof(uchar));
	for( int i = 0; i < length; i++ ) wide[i] = text[i];
	wide[length] = 0;
	ereg *e = hl_regexp_new_options((vbyte*)USTR("[0-9]+"), (vbyte*)USTR(""));
	int found = 0;
	if( hl_regexp_match(e, (vbyte*)wide, 0, length) ) hl_regexp_matched_pos(e, 0, &found);
	return found;
}
DEFINE_PRIM(_I32, digits, _BYTES _I32);
C
cat >> haxeon.toml <<TOML

[dependencies]
shout = { path = "$work/shout" }
TOML
cat > src/Main.hx <<'HAXE'
import shout.Shout;
import std.bytes.Bytes;

function main():Int {
	final text = Bytes.ofString("ab1234c");
	println("digits " + Shout.digits(text.getData(), text.length));
	return 0;
}
HAXE
"$haxeon" build --build-mode release
[[ $(run_alone "$work/tool/$executable" "$work/tool") == "digits 4" ]] || { echo "a HashLink library did not find the VM in the release executable" >&2; exit 1; }
loading_size=$(wc -c < "$executable")

# So does one that opens libraries by names it has at run time (std.ffi), which may be HashLink libraries.
sed -i.bak '/^\[dependencies\]/,$d' haxeon.toml
cat > src/Main.hx <<'HAXE'
import std.ffi.Library;

function main():Int {
	println(switch Library.open("no-such-library") {
		case Ok(_): "opened";
		case Err(_): "missing";
	});
	return 0;
}
HAXE
"$haxeon" build --build-mode release
[[ $(run_alone "$work/tool/$executable" /) == "missing" ]]
if [[ $os == linux ]]; then
	exported=$(nm -D --defined-only "$executable")
	grep -q ' hl_regexp_match$' <<< "$exported" || { echo "a program that opens libraries does not export the VM" >&2; exit 1; }
	# But not what debugs another process, which only a program that uses runtime.ProcessDebug has.
	if nm -D "$executable" | grep -E ' (ptrace|(hlp|hx)___debug_[a-z_]+|hlp?_debug_start)(@|$)' >&2; then
		echo "a program that debugs no process has the functions that do" >&2
		exit 1
	fi
	# A program that loads none has only what it uses.
	((plain_size * 2 < loading_size)) || { echo "a plain program of $plain_size bytes has the VM it does not use ($loading_size with a library)" >&2; exit 1; }
fi

echo 'PASS: a console release runs on its own with its native libraries, and an unchanged build leaves it alone'
