#!/usr/bin/env bash
# Installs the language servers for lsp-speed into .tools/ (git-ignored), on the toolchains that
# benchmarks/compile-speed/install-toolchains.sh installs: run that first, with at least go dotnet dart swift typescript.
# Each one is skipped when present. Pass names to install a subset: tsgo gopls rust-analyzer dart csharp swift tsc6 haxe.
# tsgo, dart and swift are part of their toolchains, so they are only looked for. rust-analyzer goes into the active rustup
# toolchain (RUSTUP_HOME). A server whose toolchain is missing is reported, and the others are still installed.
set -euo pipefail

# The last csharp-ls that runs on the .NET 9 install-toolchains.sh installs; later ones need .NET 10.
csharp_ls_version=0.20.0
# haxe-language-server has no package of its own: it ships in the VS Code extension vshaxe, taken from Open VSX.
vshaxe_version=2.34.2
vshaxe_sha256=104d785e3f7b57a7f3debf520d9751f7e7abf3a7e78d203db1a8ff3dc7ca30e2

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
tools=$root/.tools
lsp=$tools/lsp
mkdir -p "$lsp"
want=${*:-tsgo gopls rust-analyzer dart csharp swift tsc6 haxe}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
missing=0

# The program $1 when it is there, else the one named $2 on the PATH.
find_tool() { if [[ -x $1 ]]; then echo "$1"; else command -v "$2"; fi; }

lacks() {
	echo "$1: $2" >&2
	missing=1
}

for name in $want; do
	case $name in
	tsgo)
		# TypeScript 7's compiler serves the protocol itself (tsc --lsp); the preview package calls it tsgo.
		if ! [[ -x $tools/ts7/node_modules/.bin/tsgo || -x $tools/ts7/tsgo || -x $tools/typescript/node_modules/.bin/tsc ]] \
			&& ! command -v tsgo >/dev/null; then
			lacks tsgo "run install-toolchains.sh typescript"
			continue
		fi
		;;
	gopls)
		if [[ ! -x $lsp/bin/gopls ]]; then
			go=$(find_tool "$tools/go/bin/go" go) || { lacks gopls "run install-toolchains.sh go"; continue; }
			GOBIN=$lsp/bin GOPATH=$tmp/go GOFLAGS=-modcacherw "$go" install golang.org/x/tools/gopls@latest
		fi
		;;
	rust-analyzer)
		# rustup's proxy is there without the component, so ask it for its version. It reads the standard library's sources.
		if ! rust-analyzer --version >/dev/null 2>&1 || [[ ! -d $(rustc --print sysroot)/lib/rustlib/src/rust/library ]]; then
			command -v rustup >/dev/null || { lacks rust-analyzer "needs rustup"; continue; }
			rustup component add rust-analyzer rust-src
		fi
		;;
	dart)
		find_tool "$tools/dart-sdk/bin/dart" dart >/dev/null || { lacks dart "run install-toolchains.sh dart"; continue; }
		;;
	csharp)
		if [[ ! -x $lsp/csharp-ls/csharp-ls ]]; then
			dotnet=$(find_tool "$tools/dotnet/dotnet" dotnet) || { lacks csharp "run install-toolchains.sh dotnet"; continue; }
			DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 DOTNET_CLI_HOME=$tmp/dotnet NUGET_PACKAGES=$tools/nuget \
				"$dotnet" tool install csharp-ls --version "$csharp_ls_version" --tool-path "$lsp/csharp-ls"
		fi
		;;
	swift)
		find_tool "$tools/swift/usr/bin/sourcekit-lsp" sourcekit-lsp >/dev/null || { lacks swift "run install-toolchains.sh swift"; continue; }
		;;
	tsc6)
		[[ -d $lsp/typescript-language-server/node_modules/typescript-language-server ]] \
			|| npm install --silent --prefix "$lsp/typescript-language-server" typescript-language-server typescript@6
		;;
	haxe)
		if [[ ! -f $lsp/vshaxe/extension/bin/server.js ]]; then
			curl -fsSL "https://open-vsx.org/api/nadako/vshaxe/$vshaxe_version/file/nadako.vshaxe-$vshaxe_version.vsix" -o "$tmp/vshaxe.zip"
			echo "$vshaxe_sha256  $tmp/vshaxe.zip" | sha256sum -c --quiet
			mkdir -p "$lsp/vshaxe"
			unzip -q "$tmp/vshaxe.zip" -d "$lsp/vshaxe"
		fi
		;;
	*) echo "unknown server: $name" >&2; exit 1 ;;
	esac
	echo "$name is ready"
done
exit "$missing"
