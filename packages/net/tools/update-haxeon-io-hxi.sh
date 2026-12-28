#!/usr/bin/env bash
set -euo pipefail

package_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
haxeon_dir=${HAXEON_DIR:-"$(cd "$package_dir/../.." && pwd)"}
nativekit_dir=${NATIVEKIT_DIR:-"$haxeon_dir/vendor/nativekit"}
platform_dir="$haxeon_dir/packages/platform-core"
output="$package_dir/bindings/nativekit-io.hxi"

if [[ $# -gt 1 ]]; then
    echo "usage: tools/update-haxeon-io-hxi.sh [--check | --output=PATH]" >&2
    exit 2
elif [[ ${1:-} == "--check" ]]; then
    destination=$(mktemp)
    trap 'rm -f -- "$destination"' EXIT
elif [[ ${1:-} == --output=?* ]]; then
    destination=${1#--output=}
elif [[ $# -ne 0 ]]; then
    echo "usage: tools/update-haxeon-io-hxi.sh [--check | --output=PATH]" >&2
    exit 2
else
    destination="$output"
fi

"$haxeon_dir/scripts/haxeon" ffi audit \
    --target=x86_64-linux-gnu \
    --target=x86_64-w64-windows-gnu \
    --target=x86_64-apple-darwin \
    --target=arm64-apple-darwin \
    --target=wasm32-unknown-wasi \
    --target=wasm32-unknown-emscripten \
    --profile=portable \
    --library=nativekit \
    --interface=NativeKitIo \
    --depends=NativeKit \
    --dependency-hxi="$platform_dir/bindings/nativekit.hxi" \
    --include="$nativekit_dir/include" \
    --exclude-header="$nativekit_dir/include/nativekit.h" \
    --source-label=bindings/haxe/nativekit_io_import.h \
    --output="$destination" \
    "$package_dir/bindings/nativekit_io_import.h"

if [[ ${1:-} == "--check" ]] && ! cmp -s "$output" "$destination"; then
    echo "Haxeon I/O binding is stale; run tools/update-haxeon-io-hxi.sh" >&2
    diff -u "$output" "$destination" || true
    exit 1
fi

echo "update-haxeon-io-hxi: wrote $destination"
