#!/usr/bin/env bash
# Installs the language servers for lsp-speed into .tools/ (git-ignored), on the toolchains that
# benchmarks/compile-speed/install-toolchains.sh installs: run that first, with at least go dotnet dart swift typescript tsrs zig nim zena.
# Each one is skipped when present. Pass names to install a subset: tsgo tsrs gopls rust-analyzer dart csharp swift tsc6 haxe zls nimlangserver cmake-josetr zena.
# tsgo, tsrs, dart, swift and zena are part of their toolchains, so they are only looked for. rust-analyzer goes into the active rustup
# toolchain (RUSTUP_HOME). A server whose toolchain is missing is reported, and the others are still installed.
set -euo pipefail

# The last csharp-ls that runs on the .NET 9 install-toolchains.sh installs; later ones need .NET 10.
csharp_ls_version=0.20.0
# haxe-language-server has no package of its own: it ships in the VS Code extension vshaxe, taken from Open VSX.
vshaxe_version=2.34.2
# ZLS follows Zig's release (install-toolchains.sh's zig_version); nimlangserver runs nim's own nimsuggest.
zls_version=0.17.1
zls_sha256=ea33f60cf1dc01bffd8c3894ebbef1979268b4e3377851fa1beb5366d369c183
nimlangserver_version=1.18.0
nimlangserver_sha256=5101ae277f9f391d02e9b8416ae7060f8e1478d848b9f916175159dc6032b398
vshaxe_sha256=104d785e3f7b57a7f3debf520d9751f7e7abf3a7e78d203db1a8ff3dc7ca30e2

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
tools=$root/.tools
lsp=$tools/lsp
mkdir -p "$lsp"
want=${*:-tsgo tsrs gopls rust-analyzer dart csharp swift tsc6 haxe zls nimlangserver cmake-josetr zena}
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
	tsrs)
		# Built by install-toolchains.sh at its pinned commit; the npm package of the same name has it prebuilt. Serves tsrs-fast too.
		if ! [[ -x $tools/tsrs/bin/tsrs || -x $tools/tsrs/node_modules/.bin/tsrs ]] && ! command -v tsrs >/dev/null; then
			lacks tsrs "run install-toolchains.sh tsrs"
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
	zls)
		find_tool "$tools/zig/zig" zig >/dev/null || { lacks zls "run install-toolchains.sh zig"; continue; }
		if [[ ! -x $lsp/zls-$zls_version/zls ]]; then
			curl -fsSL "https://github.com/zigtools/zls/releases/download/$zls_version/zls-x86_64-linux.tar.xz" -o "$tmp/zls.tar.xz"
			echo "$zls_sha256  $tmp/zls.tar.xz" | sha256sum -c --quiet
			mkdir -p "$lsp/zls-$zls_version"
			tar -xJf "$tmp/zls.tar.xz" -C "$lsp/zls-$zls_version" zls
		fi
		;;
	nimlangserver)
		find_tool "$tools/nim/bin/nimsuggest" nimsuggest >/dev/null || { lacks nimlangserver "run install-toolchains.sh nim"; continue; }
		if [[ ! -x $lsp/nimlangserver-$nimlangserver_version/nimlangserver ]]; then
			curl -fsSL "https://github.com/nim-lang/langserver/releases/download/v$nimlangserver_version/nimlangserver-linux-amd64.tar.gz" \
				-o "$tmp/nimlangserver.tar.gz"
			echo "$nimlangserver_sha256  $tmp/nimlangserver.tar.gz" | sha256sum -c --quiet
			mkdir -p "$tmp/nimlangserver" "$lsp/nimlangserver-$nimlangserver_version"
			tar -xzf "$tmp/nimlangserver.tar.gz" -C "$tmp/nimlangserver"
			install -m 0755 "$(find "$tmp/nimlangserver" -type f -name nimlangserver | head -1)" "$lsp/nimlangserver-$nimlangserver_version/nimlangserver"
		fi
		;;
	cmake-josetr)
		find_tool "$tools/dotnet/dotnet" dotnet >/dev/null || { lacks cmake-josetr "run install-toolchains.sh dotnet"; continue; }
		if [[ ! -f $tools/cmake-josetr/extension/LSP/CMake.LSP.dll ]]; then
			curl -fsSL --compressed \
				"https://marketplace.visualstudio.com/_apis/public/gallery/publishers/josetr/vsextensions/cmake-language-support-vscode/latest/vspackage" \
				-o "$tmp/cmake-josetr.vsix"
			mkdir -p "$tools/cmake-josetr"
			unzip -oq "$tmp/cmake-josetr.vsix" -d "$tools/cmake-josetr"
		fi
		;;
	zena)
		# The zena CLI serves the protocol itself (zena lsp).
		if ! [[ -x $tools/zena/zena || -x $tools/zena/bin/zena ]] && ! command -v zena >/dev/null; then
			lacks zena "run install-toolchains.sh zena"
			continue
		fi
		;;
	*) echo "unknown server: $name" >&2; exit 1 ;;
	esac
	echo "$name is ready"
done
exit "$missing"
