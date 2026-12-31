#!/usr/bin/env bash
# Installs competitor toolchains for compile-speed and cross-lang into .tools/ (git-ignored).
# Each one is skipped when present. Pass names to install a
# subset: go dotnet dart kotlin swift typescript tsrs blood zig nim porffor zena luajit bun. Rust and Java come from the system. Nim
# compiles through C, with the system's gcc; Porffor compiles through C, with clang or cc; LuaJIT is built with make and cc.
# tsrs, blood and luajit have no fixed release to follow, so each is pinned to a commit and installed again when its pin changes;
# --pins prints the pins as name=commit (or, for Zig, Nim, Porffor, Zena and Bun, name=version) lines, which the workflows key their caches by.
set -euo pipefail

# Zig, Nim, Porffor, Zena and Bun are pinned releases, checked against their published SHA-256.
zig_version=0.17.1
zig_sha256=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
nim_version=2.4.4
nim_sha256=8b6b8f7c633d2dd90051dbf22ab3b7cbac24a59d33dcf9a6426dceac2ac4ecd2
porffor_version=alpha-31
porffor_linux_x64_sha256=38ddfb49bd26735e923c2e39e93d2b894d257c887abfb9ebbe084f0ffb399377
porffor_linux_arm64_sha256=6e61afe32b49184a8b0a1bd49f20ec081a3f79bc4b4c1d064d8c25a53723ed20
porffor_darwin_arm64_sha256=92c88aa5e30a4551e5ee235c04b39f7af8659aa314ba7a3ba7db8f05dc6973ab
porffor_darwin_x64_sha256=9295250745469582252348e7e5d1c77344f21e3cd508c84c7363190156e19f5f
zena_version=0.0.2-preview.2
zena_linux_x64_sha256=8fea63f4cad62c9adccd9eed6fd0cc16c722f7cb3ca9c3ed46a59e7e7530872e
zena_linux_arm64_sha256=0a7bba0cb3983b659ee0dbae7df243fbfc07abe1082fd7e172f1e740b3971337
zena_darwin_arm64_sha256=0c8f1a04aebca108cd8f8120da2ba7f6d87d12f9396f5f9c1b4f40acf52e7c56
bun_version=1.5.0
bun_linux_x64_sha256=a88270d43012c3dd0bf41f1977af753851c383b179c889ae1dba822c43533b8e
bun_linux_arm64_sha256=24f0230bcb70747cf48920197a22ba4e057d67636381a3a764b6a77f7062f159
bun_darwin_arm64_sha256=f194c2c97c18cf3b1e55b5be86bcc6f31d8fb614e196da266986df44027e6e67
bun_darwin_x64_sha256=02fc11bf84ae4fc0ff8b63e744f4e25599a277109e144f65b0e2f491bc9e29d5

# oxc-project/tsrs v7.1.0, built with cargo; its rust-toolchain.toml names the Rust version, which rustup installs.
tsrs_commit=a65767fabed748f84e7293abfa4c853a02f560be
# jkindrix/blood, main on 2026-12-12. Blood's compiler is written in Blood, and its repository carries the compiler
# built from these sources (bootstrap/seed) with the runtime its programs link. Those two files are the toolchain: the
# Rust compiler in src/bootstrap is a legacy fallback with known miscompiles, and rebuilding the seed peaks above 20 GB.
blood_commit=3ceccbd2d0a57d43bf6d45a197fdc90d553eddf2
blood_seed_sha256=ad7067b6cb3024abcdb5f7c6b1dd121839690b82f2645e1a1051a260145ca822
blood_runtime_sha256=b46bfbc68f268cec4dd4fd26ea4fe9772cf435adc4cfe4d52c75d0a9ffe91ae0
# LuaJIT/LuaJIT, the rolling v2.1 branch on 2026-12-31. It has no releases, so it is built from source.
luajit_commit=b82d612fe6d4d9901e63cb9fb9d7ddd201b03180
if [[ ${1:-} == --pins ]]; then
	printf 'tsrs=%s\nblood=%s\nzig=%s\nnim=%s\nporffor=%s\nzena=%s\nluajit=%s\nbun=%s\n' "$tsrs_commit" "$blood_commit" "$zig_version" "$nim_version" "$porffor_version" "$zena_version" "$luajit_commit" "$bun_version"
	exit 0
fi

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
tools=$root/.tools
mkdir -p "$tools"
want=${*:-go dotnet dart kotlin swift typescript tsrs blood zig nim porffor zena luajit bun}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Whether the tool in .tools/$1 is the one built from commit (or, for a release, of version) $2.
pinned() { [[ -f $tools/$1/COMMIT && $(<"$tools/$1/COMMIT") == "$2" ]]; }
check_sha256() {
	local actual
	if command -v sha256sum >/dev/null; then
		actual=$(sha256sum "$2" | awk '{print $1}')
	else
		actual=$(shasum -a 256 "$2" | awk '{print $1}')
	fi
	[[ $actual == "$1" ]] || { echo "sha256 mismatch for $2: got $actual, expected $1" >&2; return 1; }
}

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
	tsrs)
		pinned tsrs "$tsrs_commit" && continue
		git init -q "$tmp/tsrs"
		git -C "$tmp/tsrs" fetch -q --depth 1 https://github.com/oxc-project/tsrs "$tsrs_commit"
		git -C "$tmp/tsrs" checkout -q FETCH_HEAD
		(cd "$tmp/tsrs" && CARGO_TARGET_DIR="$tmp/tsrs/target" cargo build -q --release --locked -p tsrs_cli)
		mkdir -p "$tools/tsrs/bin"
		install -m 0755 "$tmp/tsrs/target/release/tsrs" "$tools/tsrs/bin/tsrs"
		echo "$tsrs_commit" > "$tools/tsrs/COMMIT"
		;;
	blood)
		# It runs LLVM 18's llc and clang on every build; Ubuntu 24.04 packages both.
		for llvm in llc-18 clang-18; do
			command -v "$llvm" >/dev/null || { echo "blood needs $llvm (on Ubuntu 24.04: apt install llvm-18 clang-18)" >&2; exit 1; }
		done
		pinned blood "$blood_commit" && continue
		base=https://raw.githubusercontent.com/jkindrix/blood/$blood_commit/bootstrap
		curl -fsSL "$base/seed" -o "$tmp/blood"
		curl -fsSL "$base/libblood_runtime_blood.a" -o "$tmp/libblood_runtime.a"
		printf '%s  %s\n' "$blood_seed_sha256" "$tmp/blood" "$blood_runtime_sha256" "$tmp/libblood_runtime.a" | sha256sum -c --quiet
		# The compiler looks for the runtime beside itself, under this name.
		mkdir -p "$tools/blood/bin"
		install -m 0755 "$tmp/blood" "$tools/blood/bin/blood"
		install -m 0644 "$tmp/libblood_runtime.a" "$tools/blood/bin/libblood_runtime.a"
		echo "$blood_commit" > "$tools/blood/COMMIT"
		;;
	zig)
		pinned zig "$zig_version" && continue
		curl -fsSL "https://ziglang.org/download/$zig_version/zig-x86_64-linux-$zig_version.tar.xz" -o "$tmp/zig.tar.xz"
		echo "$zig_sha256  $tmp/zig.tar.xz" | sha256sum -c --quiet
		rm -rf "$tools/zig"
		mkdir -p "$tools/zig"
		tar -xJf "$tmp/zig.tar.xz" -C "$tools/zig" --strip-components=1
		echo "$zig_version" > "$tools/zig/COMMIT"
		;;
	nim)
		pinned nim "$nim_version" && continue
		curl -fsSL "https://nim-lang.org/download/nim-$nim_version-linux_x64.tar.xz" -o "$tmp/nim.tar.xz"
		echo "$nim_sha256  $tmp/nim.tar.xz" | sha256sum -c --quiet
		rm -rf "$tools/nim"
		mkdir -p "$tools/nim"
		tar -xJf "$tmp/nim.tar.xz" -C "$tools/nim" --strip-components=1
		echo "$nim_version" > "$tools/nim/COMMIT"
		;;
	porffor)
		pinned porffor "$porffor_version" && continue
		case "$(uname -s)-$(uname -m)" in
		Linux-x86_64)  porffor_target=linux-x64;    porffor_sha256=$porffor_linux_x64_sha256 ;;
		Linux-aarch64) porffor_target=linux-arm64;  porffor_sha256=$porffor_linux_arm64_sha256 ;;
		Darwin-arm64)  porffor_target=darwin-arm64; porffor_sha256=$porffor_darwin_arm64_sha256 ;;
		Darwin-x86_64) porffor_target=darwin-x64;   porffor_sha256=$porffor_darwin_x64_sha256 ;;
		*) echo "unsupported platform for porffor: $(uname -s)-$(uname -m)" >&2; exit 1 ;;
		esac
		curl -fsSL "https://github.com/CanadaHonk/porffor/releases/download/$porffor_version/porffor-$porffor_target.tar.gz" -o "$tmp/porffor.tar.gz"
		check_sha256 "$porffor_sha256" "$tmp/porffor.tar.gz"
		rm -rf "$tools/porffor"
		mkdir -p "$tools/porffor/bin"
		tar -xzf "$tmp/porffor.tar.gz" -C "$tools/porffor/bin"
		chmod 0755 "$tools/porffor/bin/porf"
		echo "$porffor_version" > "$tools/porffor/COMMIT"
		;;
	zena)
		pinned zena "$zena_version" && continue
		case "$(uname -s)-$(uname -m)" in
		Linux-x86_64)  zena_target=x86_64-unknown-linux-gnu;  zena_sha256=$zena_linux_x64_sha256 ;;
		Linux-aarch64) zena_target=aarch64-unknown-linux-gnu; zena_sha256=$zena_linux_arm64_sha256 ;;
		Darwin-arm64)  zena_target=aarch64-apple-darwin;      zena_sha256=$zena_darwin_arm64_sha256 ;;
		*) echo "unsupported platform for zena: $(uname -s)-$(uname -m)" >&2; exit 1 ;;
		esac
		curl -fsSL "https://github.com/elematic/zena/releases/download/v$zena_version/zena-v$zena_version-$zena_target.tar.gz" -o "$tmp/zena.tar.gz"
		check_sha256 "$zena_sha256" "$tmp/zena.tar.gz"
		rm -rf "$tools/zena"
		mkdir -p "$tools/zena"
		tar -xzf "$tmp/zena.tar.gz" -C "$tools/zena"
		echo "$zena_version" > "$tools/zena/COMMIT"
		;;
	luajit)
		pinned luajit "$luajit_commit" && continue
		git init -q "$tmp/luajit"
		git -C "$tmp/luajit" fetch -q --depth 1 https://github.com/LuaJIT/LuaJIT "$luajit_commit"
		git -C "$tmp/luajit" checkout -q FETCH_HEAD
		# macOS builds must name their deployment target. GC64 lifts the 2 GB limit of the older object layout.
		if [[ $(uname -s) == Darwin ]]; then export MACOSX_DEPLOYMENT_TARGET=${MACOSX_DEPLOYMENT_TARGET:-$(sw_vers -productVersion)}; fi
		make -s -C "$tmp/luajit" -j"$(getconf _NPROCESSORS_ONLN)" XCFLAGS=-DLUAJIT_ENABLE_GC64
		# The interpreter links LuaJIT statically, and the benchmarks load none of its Lua modules.
		rm -rf "$tools/luajit"
		mkdir -p "$tools/luajit/bin"
		install -m 0755 "$tmp/luajit/src/luajit" "$tools/luajit/bin/luajit"
		echo "$luajit_commit" > "$tools/luajit/COMMIT"
		;;
	bun)
		pinned bun "$bun_version" && continue
		case "$(uname -s)-$(uname -m)" in
		Linux-x86_64)  bun_target=linux-x64;      bun_sha256=$bun_linux_x64_sha256 ;;
		Linux-aarch64) bun_target=linux-aarch64;  bun_sha256=$bun_linux_arm64_sha256 ;;
		Darwin-arm64)  bun_target=darwin-aarch64; bun_sha256=$bun_darwin_arm64_sha256 ;;
		Darwin-x86_64) bun_target=darwin-x64;     bun_sha256=$bun_darwin_x64_sha256 ;;
		*) echo "unsupported platform for bun: $(uname -s)-$(uname -m)" >&2; exit 1 ;;
		esac
		curl -fsSL "https://github.com/oven-sh/bun/releases/download/bun-v$bun_version/bun-$bun_target.zip" -o "$tmp/bun.zip"
		check_sha256 "$bun_sha256" "$tmp/bun.zip"
		unzip -q "$tmp/bun.zip" -d "$tmp/bun"
		rm -rf "$tools/bun"
		mkdir -p "$tools/bun/bin"
		install -m 0755 "$tmp/bun/bun-$bun_target/bun" "$tools/bun/bin/bun"
		echo "$bun_version" > "$tools/bun/COMMIT"
		;;
	*) echo "unknown toolchain: $name" >&2; exit 1 ;;
	esac
	echo "installed $name"
done
