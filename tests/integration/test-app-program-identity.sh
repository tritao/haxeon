#!/usr/bin/env bash
# An app knows the build id of the program it runs (std.process.ProgramIdentity.current): the build keeps the id
# beside the module the VM runs, where the program reads it, and links it into the executable a release build is, which
# knows it without the file. A development and a release build each report the id their own build wrote.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-app-program-identity.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
cp -R "$root/tests/fixtures/identity-app" "$work/project"

check() {
	local mode=$1 written
	"$root/scripts/haxeon" build --project "$work/project" --build-mode "$mode" --quiet
	if [[ $mode == release ]]; then
		written=$(<"$work/project/build/host/main.build-id")
		find "$work/project/build" -name '*.build-id' -delete
	else
		written=$(<"$work/project/build/host/main.hl.build-id")
	fi
	local reported
	reported=$("$work/project/build/linux/app/identity_probe")
	if [[ $reported != "identity $written" ]]; then
		echo "FAIL: the $mode app reported '$reported'; its build wrote $written" >&2
		exit 1
	fi
	echo "PASS: the $mode app knows the build id of the program it runs"
}

if [[ $(uname -s) != Linux ]]; then
	echo "SKIP: the app fixture's runner is for Linux"
	exit 0
fi
check development
check release
