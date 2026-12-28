#!/usr/bin/env bash
# The credentials test against a Secret Service of its own: a gnome-keyring daemon on a private session bus, with an empty keyring
# in a temporary directory, so the test needs no desktop session and never touches the caller's keyring. Linux only; the arguments
# go to `haxeon test`. Without the daemon it is skipped, except where HAXEON_REQUIRE_KEYRING=1 says it must run (CI).
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
if [[ $(uname -s) != Linux ]]; then
	echo "SKIP: the private keyring is a Linux Secret Service"
	exit 0
fi
for tool in gnome-keyring-daemon dbus-run-session; do
	if ! command -v "$tool" >/dev/null; then
		if [[ ${HAXEON_REQUIRE_KEYRING:-} == 1 ]]; then
			echo "missing $tool; install gnome-keyring, libsecret-1-0 and dbus" >&2
			exit 1
		fi
		echo "SKIP: no $tool"
		exit 0
	fi
done
if [[ ${HAXEON_PRIVATE_KEYRING:-} != 1 ]]; then
	export HAXEON_PRIVATE_KEYRING=1
	exec dbus-run-session --config-file="$root/tests/dbus-session.conf" -- "$0" "$@"
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-keyring.XXXXXX")
daemon=
cleanup() {
	if [[ -n $daemon ]]; then
		kill "$daemon" 2>/dev/null || true
		wait "$daemon" 2>/dev/null || true
	fi
	rm -rf -- "$work"
}
trap cleanup EXIT
mkdir -m 700 "$work/data" "$work/runtime"
# --unlock reads the login keyring's password from standard input and makes that keyring with it.
printf 'test\n' | XDG_DATA_HOME="$work/data" XDG_RUNTIME_DIR="$work/runtime" gnome-keyring-daemon --foreground --unlock \
	--components=secrets --control-directory="$work/runtime" >"$work/daemon.log" 2>&1 &
daemon=$!
for _ in {1..100}; do
	if dbus-send --session --print-reply --dest=org.freedesktop.DBus / org.freedesktop.DBus.NameHasOwner \
		string:org.freedesktop.secrets 2>/dev/null | grep -q 'boolean true'; then
		"$root/scripts/haxeon" test --project "$root/packages/credentials" "$@"
		exit
	fi
	kill -0 "$daemon" 2>/dev/null || break
	sleep 0.1
done
cat "$work/daemon.log" >&2
echo "the private keyring daemon did not offer org.freedesktop.secrets" >&2
exit 1
