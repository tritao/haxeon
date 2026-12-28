#!/usr/bin/env bash
set -euo pipefail

package_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
haxeon_dir=${HAXEON_DIR:-"$(cd "$package_dir/../.." && pwd)"}
nativekit_dir=${NATIVEKIT_DIR:-"$haxeon_dir/vendor/nativekit"}
platform_dir="$haxeon_dir/packages/platform"
gpu_dir="$haxeon_dir/packages/gpu"
output="$platform_dir/bindings/nativekit-vulkan.hxi"
destination=$output

if [[ ${1:-} == "--check" ]]; then
    destination=$(mktemp)
    trap 'rm -f -- "$destination"' EXIT
elif [[ $# -ne 0 ]]; then
    echo "usage: tools/update-haxeon-vulkan-hxi.sh [--check]" >&2
    exit 2
fi

cd "$platform_dir"
"$haxeon_dir/scripts/haxeon" ffi audit \
    --target=x86_64-linux-gnu \
    --target=x86_64-w64-windows-gnu \
    --target=x86_64-apple-darwin \
    --target=arm64-apple-darwin \
    --profile=portable-abi64 \
    --library=nativekit \
    --interface=NativeKitVulkan \
    --depends=NativeKit \
    --depends=NativeKitWindow \
    --dependency-hxi="$haxeon_dir/packages/platform-core/bindings/nativekit.hxi" \
    --dependency-hxi="$haxeon_dir/packages/platform/bindings/nativekit-window.hxi" \
    --include="$nativekit_dir/include" \
    --source-label=include/nativekit_vulkan.h \
    --output="$destination" \
    "$nativekit_dir/include/nativekit_vulkan.h"

if [[ ${1:-} == "--check" ]] && ! cmp -s "$output" "$destination"; then
    echo "Haxeon Vulkan binding is stale; run tools/update-haxeon-vulkan-hxi.sh" >&2
    diff -u "$output" "$destination" || true
    exit 1
fi
