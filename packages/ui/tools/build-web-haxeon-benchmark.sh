#!/usr/bin/env bash
# The showcase's wasm32 web app with its allocator's statistics, for tools/benchmark-web-haxeon.sh
# (NATIVEKIT_WEB_ARTIFACT_DIR=build-web-haxeon-profile): a copy of the app's bundle whose program is compiled with them.
set -euo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
haxeon_dir=${HAXEON_DIR:-"$(cd "$repo_dir/../.." && pwd)"}
build_dir=${NATIVEKIT_WEB_PROFILE_BUILD_DIR:-"$repo_dir/build-web-haxeon-profile"}
bundle="$repo_dir/examples/ui_showcase_web/build/web/wasm32"

"${HAXEON:-"$haxeon_dir/scripts/haxeon"}" build --project "$repo_dir/examples/ui_showcase_web" --target wasm32
rm -rf "$build_dir"
cp -R "$bundle" "$build_dir"
HAXEON_DIR="$haxeon_dir" NATIVEKIT_WASM_BUILD_DIR="$build_dir" NATIVEKIT_HAXEON_MEMORY_STATS=1 \
    "$repo_dir/tools/showcase-wasm.sh"
