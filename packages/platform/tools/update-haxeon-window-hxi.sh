#!/usr/bin/env bash
set -euo pipefail

package_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
haxeon_dir=${HAXEON_DIR:-"$(cd "$package_dir/../.." && pwd)"}
nativekit_dir=${NATIVEKIT_DIR:-"$haxeon_dir/vendor/nativekit"}
platform_dir="$haxeon_dir/packages/platform"
output="$platform_dir/bindings/nativekit-window.hxi"
destination=$output

if [[ ${1:-} == "--check" ]]; then
    destination=$(mktemp)
    trap 'rm -f -- "$destination"' EXIT
elif [[ $# -ne 0 ]]; then
    echo "usage: tools/update-haxeon-window-hxi.sh [--check]" >&2
    exit 2
fi

# What `NativeKit`, the headless core, declares of these headers is left to it.
cd "$platform_dir"
"$haxeon_dir/scripts/haxeon" ffi audit \
    --target=x86_64-linux-gnu \
    --target=x86_64-w64-windows-gnu \
    --target=x86_64-apple-darwin \
    --target=arm64-apple-darwin \
    --target=wasm32-unknown-wasi \
    --target=wasm32-unknown-emscripten \
    --profile=portable \
    --library=nativekit \
    --interface=NativeKitWindow \
    --depends=NativeKit \
    --dependency-hxi="$haxeon_dir/packages/platform-core/bindings/nativekit.hxi" \
    --include="$nativekit_dir/include" \
    --source-label=bindings/nativekit_window_import.h \
    --output="$destination" \
    "$platform_dir/bindings/nativekit_window_import.h"

if [[ ${1:-} == "--check" ]] && ! cmp -s "$output" "$destination"; then
    echo "Haxeon window binding is stale; run tools/update-haxeon-window-hxi.sh" >&2
    diff -u "$output" "$destination" || true
    exit 1
fi
