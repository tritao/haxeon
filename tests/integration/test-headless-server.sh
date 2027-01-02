#!/usr/bin/env bash
# A server over haxeon-http says nothing about windows in its manifest, and gets none: NativeKit's headless build is chosen for
# it, neither the types of windows nor their raw C bindings are in its scope, and its release is one executable that runs alone in an empty directory
# (docs/reference/NET.md, "Programs without windows").
set -euo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
# The manifest has it as a Windows path there.
package_dir=$repo_dir
suffix=
case $(uname -s) in
	MINGW* | MSYS* | CYGWIN*) package_dir=$(cygpath -m "$repo_dir") suffix=.exe ;;
esac
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-headless.XXXXXX")
server=
# Windows removes neither a running program nor its directory, so the server has to be gone first.
trap 'if [[ -n $server ]]; then kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true; fi; rm -rf -- "$work"' EXIT
fail() {
	echo "FAIL: $1" >&2
	[[ -z ${2:-} ]] || cat "$2" >&2
	exit 1
}

mkdir -p "$work/app/src" "$work/alone"
cat > "$work/app/haxeon.toml" <<TOML
version = 1
entry = "Main"
target = "host"

[package]
name = "hello-server"

[dependencies]
haxeon-http = { path = "$package_dir/packages/http" }
TOML
cat > "$work/app/src/Main.hx" <<'HX'
import haxeon.http.HttpServer;
import haxeon.platform.core.Runtime;
import std.io.Stdio;

function main():Void {
	scoped var runtime = Runtime.startHeadless();
	final server = switch HttpServer.start(runtime.events) {
		case Ok(started): started;
		case Err(error): throw new Exception(error.describe());
	}
	server.onRequest(request -> _ = request.respondText(200, "alone"));
	println('PORT ${server.port}');
	_ = Stdio.stdout().flush();
	while (true) {
		runtime.events.wait(Math.POSITIVE_INFINITY);
		while (runtime.events.poll()) {}
	}
}
HX

"$repo_dir/scripts/haxeon" build --project "$work/app" --build-mode release > "$work/build.log" 2>&1 ||
	fail "the server does not build" "$work/build.log"

mkdir -p "$work/gui"
cp -R "$work/app/haxeon.toml" "$work/app/src" "$work/gui/"
for type in window.Window window.WebView app.App system.Notification; do
	printf 'import haxeon.platform.%s;\nfunction main():Void {}\n' "$type" > "$work/gui/src/Main.hx"
	if "$repo_dir/scripts/haxeon" check --project "$work/gui" > "$work/gui.log" 2>&1; then
		fail "haxeon.platform.$type is in a server's scope"
	fi
	grep -q "$type" "$work/gui.log" || fail "haxeon.platform.$type fails for another reason" "$work/gui.log"
done

# The raw C bindings are split the same way: the server has those of sockets and files, and not those of windows.
check_ffi() {
	printf 'import nativekit.ffi.%s;\nfunction main():Void { %s }\n' "$1" "$2" > "$work/gui/src/Main.hx"
	"$repo_dir/scripts/haxeon" check --project "$work/gui" > "$work/gui.log" 2>&1
}
check_ffi NativeKit '_ = NativeKit.nk_api_version();' || fail "the core's raw bindings are not in scope" "$work/gui.log"
for module in NativeKitWindow NativeKitWindowTypes NativeKitVulkan; do
	! check_ffi "$module" '' || fail "nativekit.ffi.$module is in a server's scope"
	grep -q "$module" "$work/gui.log" || fail "nativekit.ffi.$module fails for another reason" "$work/gui.log"
done
for name in nk_window_create nk_webview_create nk_clipboard_read_text nk_notification_show nk_tray_create \
	nk_dialog_message; do
	! check_ffi NativeKit "_ = NativeKit.$name;" || fail "NativeKit.$name is in a server's scope"
	grep -q "$name" "$work/gui.log" || fail "NativeKit.$name fails for another reason" "$work/gui.log"
done

case $(uname -s) in
	Linux) bin="$work/app/build/linux/bin" ;;
	Darwin) bin="$work/app/build/macos/bin" ;;
	*) bin="$work/app/build/windows/bin" ;;
esac
# With MSVC the PDB is beside it, and on macOS the dSYM bundle is beside it, for stack traces.
shipped=$(ls "$bin" | grep -Evx 'hello-server\.(pdb|dSYM)')
[[ $shipped == "hello-server$suffix" ]] || fail "the release is not one file: $shipped"
cp "$bin/hello-server$suffix" "$work/alone/"
if [[ $(uname -s) == Linux ]]; then
	ldd "$work/alone/hello-server" > "$work/ldd.log"
	if grep -Ev 'linux-vdso|ld-linux|lib(c|m|dl|rt|pthread)\.so' "$work/ldd.log"; then
		fail "the executable needs more than the C library" "$work/ldd.log"
	fi
	cat "$work/ldd.log"
fi
# Windows' sockets need SystemRoot.
(cd "$work/alone" && exec env -i ${SYSTEMROOT:+"SYSTEMROOT=$SYSTEMROOT"} "./hello-server$suffix") > "$work/server.log" 2>&1 &
server=$!
for _ in $(seq 50); do
	grep -q '^PORT ' "$work/server.log" && break
	sleep 0.1
done
port=$(tr -d '\r' < "$work/server.log" | sed -n 's/^PORT //p')
[[ -n $port ]] || fail "the server did not start" "$work/server.log"
answer=$(curl -fsS --max-time 10 "http://127.0.0.1:$port/")
[[ $answer == alone ]] || fail "the server answered '$answer'" "$work/server.log"
if [[ -r /proc/$server/maps ]] && grep -E 'libnativekit|libgtk|libgdk|libwebkit|libX11|libwayland|libuv' "/proc/$server/maps"; then
	fail "the server loaded a library it should not have"
fi
# It has only what it uses of the VM, NativeKit and the C++ library: 1.2 MB on x86-64, where all of them were 4.7 MB
# (docs/design/AOT_BACKEND.md, "What an executable links").
size=$(wc -c < "$bin/hello-server$suffix")
[[ $(uname -s) != Linux ]] || ((size < 2000000)) || fail "the executable is $size bytes, more than it needs"
echo "PASS: a server without windows is one executable of $size bytes, which answers from an empty directory"
