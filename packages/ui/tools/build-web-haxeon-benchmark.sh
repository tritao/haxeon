#!/usr/bin/env bash
# The showcase's wasm32 web app with its allocator's statistics (`haxeon build --wasm-memory-stats`), for
# tools/benchmark-web-haxeon.sh (NATIVEKIT_WEB_ARTIFACT_DIR=build-web-haxeon-profile/web/wasm32). It builds in a directory
# of its own, so the app's ordinary bundle stays uninstrumented.
set -euo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
haxeon_dir=${HAXEON_DIR:-"$(cd "$repo_dir/../.." && pwd)"}
build_dir=${NATIVEKIT_WEB_PROFILE_BUILD_DIR:-"$repo_dir/build-web-haxeon-profile"}

"${HAXEON:-"$haxeon_dir/scripts/haxeon"}" build --project "$repo_dir/examples/ui_showcase_web" --target wasm32 \
    --wasm-memory-stats --build-dir "$build_dir"
