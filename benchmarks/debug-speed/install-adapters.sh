#!/usr/bin/env bash
# Installs the debug adapters debug-speed needs that are no system package: Delve, debugpy and netcoredbg, at pinned
# versions, into .tools/debug (or DEBUG_SPEED_TOOLS). Each one is skipped when present. Pass names to install a subset:
# dlv debugpy netcoredbg. The rest comes from elsewhere: gdb, lldb-dap and rustc from the system, and Go, .NET and Zig
# from benchmarks/compile-speed/install-toolchains.sh go dotnet zig.
set -euo pipefail

dlv_version=1.28.0
dlv_sha256=e73b870f10846ac04b96539f81a51f3ff7e55afd24b0488ee9ffc3d82d5dc420
debugpy_version=1.8.23
netcoredbg_version=3.2.0-1092
netcoredbg_sha256=080eb3b2d2152465f599d3b33d1ee6e747794e11cc0a3773ec689f5e5f2c5afa

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
tools=${DEBUG_SPEED_TOOLS:-$root/.tools/debug}
want=${*:-dlv debugpy netcoredbg}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tools/bin"

# Downloads $1 into $2 and checks its SHA-256 $3.
fetch() {
	curl -fsSL --retry 3 --retry-delay 2 -o "$2" "$1"
	echo "$3  $2" | sha256sum -c --quiet
}

[[ $(uname -sm) == "Linux x86_64" ]] || { echo "only Linux x86_64 is supported" >&2; exit 1; }

for name in $want; do
	case $name in
	dlv)
		[[ -x $tools/bin/dlv ]] && continue
		fetch "https://github.com/go-delve/delve/releases/download/v$dlv_version/dlv_${dlv_version}_linux_amd64.tar.gz" \
			"$tmp/dlv.tar.gz" "$dlv_sha256"
		mkdir -p "$tmp/dlv"
		tar -xzf "$tmp/dlv.tar.gz" -C "$tmp/dlv"
		install -m 0755 "$(find "$tmp/dlv" -type f -name dlv)" "$tools/bin/dlv"
		;;
	debugpy)
		[[ -f $tools/debugpy/debugpy/__init__.py ]] && continue
		# Into a directory of its own, which run.py puts on PYTHONPATH: nothing of the system's Python changes.
		python3 -m pip install --quiet --break-system-packages --target "$tools/debugpy" "debugpy==$debugpy_version"
		;;
	netcoredbg)
		[[ -x $tools/netcoredbg/netcoredbg ]] && continue
		fetch "https://github.com/Samsung/netcoredbg/releases/download/$netcoredbg_version/netcoredbg-linux-amd64.tar.gz" \
			"$tmp/netcoredbg.tar.gz" "$netcoredbg_sha256"
		rm -rf "$tools/netcoredbg"
		tar -xzf "$tmp/netcoredbg.tar.gz" -C "$tools"
		;;
	*)
		echo "unknown adapter $name" >&2
		exit 1
		;;
	esac
done
