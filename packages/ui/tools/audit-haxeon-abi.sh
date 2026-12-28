#!/usr/bin/env bash
set -euo pipefail

module_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
haxeon_dir=${HAXEON_DIR:-"$(cd "$module_dir/../.." && pwd)"}
repo_dir=${NATIVEKIT_DIR:-"$haxeon_dir/vendor/nativekit"}
editor_dir=${HAXEON_EDITOR_DIR:-"$haxeon_dir/packages/editor"}

cd "$repo_dir"

"$haxeon_dir/scripts/haxeon" ffi audit \
    --target=x86_64-linux-gnu \
    --target=x86_64-w64-windows-gnu \
    --target=x86_64-apple-darwin \
    --target=arm64-apple-darwin \
    --target=wasm32-unknown-wasi \
    --target=wasm32-unknown-emscripten \
    --profile=portable \
    --library=nativekit_ui \
    --interface=NativeKitUI \
    --depends=NativeKit \
    --depends=NativeKitWindow \
    --dependency-hxi="$haxeon_dir/packages/platform-core/bindings/nativekit.hxi" \
    --dependency-hxi="$haxeon_dir/packages/platform/bindings/nativekit-window.hxi" \
    --include="$module_dir/native/include" \
    --include="$module_dir/bindings" \
    --include="$repo_dir/include" \
    --source-label=bindings/nativekit_ui_import.h \
    "$@" \
    "$module_dir/bindings/nativekit_ui_import.h"
