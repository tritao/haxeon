#!/usr/bin/env bash
# Installs the competitor toolchains the compile-speed benchmark uses into .tools/ (git-ignored), next to the
# ones benchmarks/cross-lang already expects there. Each one is skipped when present; pass names to install a
# subset: go dotnet dart kotlin swift typescript. Rust and Java come from the system.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
tools=$root/.tools
mkdir -p "$tools"
want=${*:-go dotnet dart kotlin swift typescript}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for name in $want; do
	case $name in
	go)
		[[ -x $tools/go/bin/go ]] && continue
		version=$(curl -fsSL 'https://go.dev/dl/?mode=json' | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["version"])')
		curl -fsSL "https://go.dev/dl/$version.linux-amd64.tar.gz" -o "$tmp/go.tar.gz"
		tar -xzf "$tmp/go.tar.gz" -C "$tools"
		;;
	dotnet)
		[[ -x $tools/dotnet/dotnet ]] && continue
		curl -fsSL https://dot.net/v1/dotnet-install.sh -o "$tmp/dotnet-install.sh"
		bash "$tmp/dotnet-install.sh" --channel 9.0 --install-dir "$tools/dotnet" --no-path
		;;
	dart)
		[[ -x $tools/dart-sdk/bin/dart ]] && continue
		curl -fsSL https://storage.googleapis.com/dart-archive/channels/stable/release/latest/sdk/dartsdk-linux-x64-release.zip -o "$tmp/dart.zip"
		unzip -q "$tmp/dart.zip" -d "$tools"
		;;
	kotlin)
		[[ -x $tools/kotlinc/bin/kotlinc ]] && continue
		tag=$(curl -fsSLI -o /dev/null -w '%{url_effective}' https://github.com/JetBrains/kotlin/releases/latest | sed 's#.*/tag/v##')
		curl -fsSL "https://github.com/JetBrains/kotlin/releases/download/v$tag/kotlin-compiler-$tag.zip" -o "$tmp/kotlin.zip"
		unzip -q "$tmp/kotlin.zip" -d "$tools"
		;;
	swift)
		[[ -x $tools/swift/usr/bin/swiftc ]] && continue
		version=$(curl -fsSL https://www.swift.org/api/v1/install/releases.json | python3 -c 'import json,sys; print(json.load(sys.stdin)[-1]["name"])')
		base=https://download.swift.org/swift-$version-release/ubuntu2404/swift-$version-RELEASE
		curl -fsSL "$base/swift-$version-RELEASE-ubuntu24.04.tar.gz" -o "$tmp/swift.tar.gz"
		mkdir -p "$tools/swift"
		tar -xzf "$tmp/swift.tar.gz" -C "$tools/swift" --strip-components=1
		;;
	typescript)
		[[ -d $tools/typescript/node_modules/typescript6 ]] && continue
		# TypeScript 7 is the native (Go) compiler; 6 is the last one written in JavaScript.
		npm install --silent --prefix "$tools/typescript" typescript@7 typescript6@npm:typescript@6
		;;
	*) echo "unknown toolchain: $name" >&2; exit 1 ;;
	esac
	echo "installed $name"
done
