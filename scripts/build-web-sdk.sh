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

write_fragment() {
    local out_dir=$1
    shift
    local pkgs=("$@")
    mkdir -p "$out_dir"
    {
        echo "# Written by scripts/build-web-sdk.sh: the SDK's web host, as haxeon build writes an app's fragment."
        echo "set(Haxeon_DIR \"$root/cmake/sdk\")"
        echo "set(HAXEON_WEB_EXPORTS \"$out_dir/host-exports.json\")"
        echo "set(HAXEON_PACKAGES ${pkgs[*]})"
        for package in "${pkgs[@]}"; do
            source=$(cd "$root/packages/$package" && pwd)
            case $package in
                nativekit) target=haxeon_nativekit libraries="nativekit nativekit_gpu" ;;
                canvas) source="$source/native" target=nativekit_canvas libraries=nativekit_canvas ;;
                ui) source="$source/native" target=nativekit_ui libraries=nativekit_ui ;;
                audio) source="$source/native" target=nativekit_audio libraries=nativekit_audio ;;
            esac
            echo "set(HAXEON_PACKAGE_${package}_SOURCE \"$source\")"
            echo "set(HAXEON_PACKAGE_${package}_TARGET $target)"
            echo "set(HAXEON_PACKAGE_${package}_LIBRARIES $libraries)"
        done
    } >"$out_dir/haxeon.cmake.new"
    cmp -s "$out_dir/haxeon.cmake.new" "$out_dir/haxeon.cmake" 2>/dev/null \
        || mv "$out_dir/haxeon.cmake.new" "$out_dir/haxeon.cmake"
    rm -f "$out_dir/haxeon.cmake.new"

    local interfaces=(
        "$root/packages/platform-core/bindings/nativekit.hxi"
        "$root/packages/platform-core/bindings/nativekit-net.hxi"
        "$root/packages/platform/bindings/nativekit-window.hxi"
        "$root/packages/gpu/bindings/nativekit-gpu.hxi"
        "$root/packages/canvas/bindings/nativekit-canvas.hxi"
        "$root/packages/ui/bindings/nativekit-ui.hxi"
    )
    for package in "${pkgs[@]}"; do
        if [[ "$package" == "audio" ]]; then
            interfaces+=("$root/packages/audio/bindings/nativekit-audio.hxi")
        fi
    done
    {
        printf '%s\n' _malloc _free
        sed -nE 's/^[[:space:]]*extern fn ([A-Za-z0-9_]+)\(.*/_\1/p' "${interfaces[@]}"
    } | sort -u | sed 's/.*/"&"/' | paste -sd, - | sed 's/.*/[&]/' >"$out_dir/host-exports.json.new"
    cmp -s "$out_dir/host-exports.json.new" "$out_dir/host-exports.json" 2>/dev/null \
        || mv "$out_dir/host-exports.json.new" "$out_dir/host-exports.json"
    rm -f "$out_dir/host-exports.json.new"
}

generated="$build/generated"
generated_ui="$build/generated-ui"
write_fragment "$generated" nativekit canvas ui audio
write_fragment "$generated_ui" nativekit canvas ui

if [[ -f "$nativekit/.tools/emsdk/emsdk_env.sh" ]]; then
    EMSDK_QUIET=1 source "$nativekit/.tools/emsdk/emsdk_env.sh"
elif [[ -n "${EMSDK:-}" && -f "$EMSDK/emsdk_env.sh" ]]; then
    EMSDK_QUIET=1 source "$EMSDK/emsdk_env.sh"
elif ! command -v emcmake >/dev/null 2>&1; then
    echo "Emscripten not found: install vendor/nativekit/.tools/emsdk or set EMSDK" >&2
    exit 1
fi
mkdir -p "$destination/.."
cp "$root/stdlib/runtime/wasm/haxeon-host.js" "$destination/../"

build_profile() {
    local profile=$1
    local dest=$2
    local gen=$3
    shift 3
    local pbuild="$build/$profile"
    if [[ -f "$pbuild/CMakeCache.txt" ]] \
        && ! grep -qxF "CMAKE_HOME_DIRECTORY:INTERNAL=$runner" "$pbuild/CMakeCache.txt"; then
        rm -rf "$pbuild"
    fi
    emcmake cmake -S "$runner" -B "$pbuild" -G Ninja -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_C_FLAGS_RELEASE="-Oz -DNDEBUG" \
        -DCMAKE_CXX_FLAGS_RELEASE="-Oz -DNDEBUG" \
        -DHAXEON_GENERATED_DIR="$gen" "$@"
    cmake --build "$pbuild" --parallel "${CMAKE_BUILD_PARALLEL_LEVEL:-2}"
    mkdir -p "$dest"
    cp "$pbuild"/host/{host.js,host.wasm,haxeon_memory_contract.json} "$dest/"
}

# Partitioned (v1, bounded dlmalloc arena) hosts for wasm32.
build_profile canvas "$destination" "$generated" \
    -DHAXEON_WEB_MEMORY_MODE=partitioned -DNKCANVAS_WEB_CANVAS_TEXT=ON -DNKCANVAS_EMBED_DEFAULT_FONT=OFF
build_profile ui "$destination-ui" "$generated_ui" \
    -DHAXEON_WEB_MEMORY_MODE=partitioned -DNKCANVAS_WEB_CANVAS_TEXT=ON -DNKCANVAS_EMBED_DEFAULT_FONT=OFF
build_profile skribidi "$destination-skribidi" "$generated" \
    -DHAXEON_WEB_MEMORY_MODE=partitioned -DNKCANVAS_WEB_CANVAS_TEXT=OFF -DNKCANVAS_EMBED_DEFAULT_FONT=ON

# Host-managed (v2, Emscripten native allocator with ALLOW_MEMORY_GROWTH=1) hosts for wasm-gc.
build_profile canvas-gc "$destination-gc" "$generated" \
    -DHAXEON_WEB_MEMORY_MODE=host-managed -DNKCANVAS_WEB_CANVAS_TEXT=ON -DNKCANVAS_EMBED_DEFAULT_FONT=OFF
build_profile ui-gc "$destination-gc-ui" "$generated_ui" \
    -DHAXEON_WEB_MEMORY_MODE=host-managed -DNKCANVAS_WEB_CANVAS_TEXT=ON -DNKCANVAS_EMBED_DEFAULT_FONT=OFF
build_profile skribidi-gc "$destination-gc-skribidi" "$generated" \
    -DHAXEON_WEB_MEMORY_MODE=host-managed -DNKCANVAS_WEB_CANVAS_TEXT=OFF -DNKCANVAS_EMBED_DEFAULT_FONT=ON
