#!/usr/bin/env bash
# The SDK's prebuilt web host (out/sdk/platforms/web/host): the native host a web app's page loads when every native package
# it depends on is one of NativeKit's, the UI's and audio's, so such an app builds without Emscripten. It is the host an app's web
# runner would build (templates/app/web/CMakeLists.txt, cmake/sdk/HaxeonWebHost.cmake), from a fragment written here as
# `haxeon build` writes an app's, exporting every function the packages' bindings declare rather than one program's imports.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
nativekit="$root/vendor/nativekit"
build="$root/out/web-sdk"
destination="$root/out/sdk/platforms/web/host"
runner="$root/templates/app/web"

# A build directory configured from another source tree cannot be reused; the host has been built from other projects before.
if [[ -f "$build/CMakeCache.txt" ]] \
    && ! grep -qxF "CMAKE_HOME_DIRECTORY:INTERNAL=$runner" "$build/CMakeCache.txt"; then
    rm -rf "$build"
fi

generated="$build/generated"
mkdir -p "$generated"
packages=(nativekit ui audio)
{
    echo "# Written by scripts/build-web-sdk.sh: the SDK's web host, as haxeon build writes an app's fragment."
    echo "set(Haxeon_DIR \"$root/cmake/sdk\")"
    echo "set(HAXEON_WEB_EXPORTS \"$generated/host-exports.json\")"
    echo "set(HAXEON_PACKAGES ${packages[*]})"
    for package in "${packages[@]}"; do
        source=$(cd "$root/packages/$package" && pwd)
        case $package in
            nativekit) target=haxeon_nativekit libraries="nativekit nativekit_gpu" ;;
            ui) source="$source/native" target=nativekit_ui libraries=nativekit_ui ;;
            audio) source="$source/native" target=nativekit_audio libraries=nativekit_audio ;;
        esac
        echo "set(HAXEON_PACKAGE_${package}_SOURCE \"$source\")"
        echo "set(HAXEON_PACKAGE_${package}_TARGET $target)"
        echo "set(HAXEON_PACKAGE_${package}_LIBRARIES $libraries)"
    done
} >"$generated/haxeon.cmake.new"
cmp -s "$generated/haxeon.cmake.new" "$generated/haxeon.cmake" 2>/dev/null \
    || mv "$generated/haxeon.cmake.new" "$generated/haxeon.cmake"
rm -f "$generated/haxeon.cmake.new"

# The functions the bindings of those packages declare, which a program may import, and the allocator haxeon-host.js uses.
interfaces=(
    "$root/packages/platform/bindings/nativekit.hxi"
    "$root/packages/platform/bindings/nativekit-net.hxi"
    "$root/packages/gpu/bindings/nativekit-gpu.hxi"
    "$root/packages/audio/bindings/nativekit-audio.hxi"
    "$root/packages/ui/bindings/nativekit-ui.hxi"
    "$root/packages/ui/bindings/nativekit-ui-browser.hxi"
)
{
    printf '%s\n' _malloc _free
    sed -nE 's/^[[:space:]]*extern fn ([A-Za-z0-9_]+)\(.*/_\1/p' "${interfaces[@]}"
} | sort -u | sed 's/.*/"&"/' | paste -sd, - | sed 's/.*/[&]/' >"$generated/host-exports.json.new"
cmp -s "$generated/host-exports.json.new" "$generated/host-exports.json" 2>/dev/null \
    || mv "$generated/host-exports.json.new" "$generated/host-exports.json"
rm -f "$generated/host-exports.json.new"

EMSDK_QUIET=1 source "$nativekit/.tools/emsdk/emsdk_env.sh"
mkdir -p "$destination/.."
cp "$root/stdlib/haxeon/wasm/haxeon-host.js" "$destination/../"

build_profile() {
    local profile=$1
    local dest=$2
    shift 2
    local pbuild="$build/$profile"
    if [[ -f "$pbuild/CMakeCache.txt" ]] \
        && ! grep -qxF "CMAKE_HOME_DIRECTORY:INTERNAL=$runner" "$pbuild/CMakeCache.txt"; then
        rm -rf "$pbuild"
    fi
    emcmake cmake -S "$runner" -B "$pbuild" -G Ninja -DCMAKE_BUILD_TYPE=Release \
        -DHAXEON_GENERATED_DIR="$generated" "$@"
    cmake --build "$pbuild" --parallel "${CMAKE_BUILD_PARALLEL_LEVEL:-2}"
    mkdir -p "$dest"
    cp "$pbuild"/host/{host.js,host.wasm,haxeon_memory_contract.json} "$dest/"
}

build_profile canvas "$destination" -DNKUI_WEB_CANVAS_TEXT=ON -DNKUI_EMBED_DEFAULT_FONT=OFF
build_profile skribidi "$destination-skribidi" -DNKUI_WEB_CANVAS_TEXT=OFF -DNKUI_EMBED_DEFAULT_FONT=ON
