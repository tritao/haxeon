#!/usr/bin/env bash
# The SDK's prebuilt web host (out/sdk/platforms/web/host): the native host a web app's page loads when every native package
# it depends on is one of NativeKit's, the UI's and audio's, so such an app builds without Emscripten. It is the host an app's web
# runner would build (templates/app/web/CMakeLists.txt, cmake/sdk/HaxeonWebHost.cmake), from a fragment written here as
# `haxeon build` writes an app's, exporting every function the packages' bindings declare rather than one program's imports.
#
# There are six: for each of wasm32 and wasm-gc, with the browser's text engine, with that and no audio, and with Skribidi's.
# Only the text engine changes what is compiled, so the packages are built twice and each host is a link (cmake/web-sdk).
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
nativekit="$root/vendor/nativekit"
build="$root/out/web-sdk"
destination="$root/out/sdk/platforms/web/host"
runner="$root/cmake/web-sdk"

# Earlier versions of this script configured a build in out/web-sdk itself, or one in each host's directory.
if [[ -f "$build/CMakeCache.txt" ]]; then
    rm -rf "$build"
fi
for profile in canvas ui skribidi canvas-gc ui-gc skribidi-gc; do
    if [[ -f "$build/$profile/CMakeCache.txt" ]]; then
        rm -rf "${build:?}/$profile"
    fi
done

write_fragment() {
    local out_dir=$1
    shift
    local pkgs=("$@")
    mkdir -p "$out_dir"
    {
        echo "# Written by scripts/build-web-sdk.sh: the SDK's web host, as haxeon build writes an app's fragment."
        echo "set(Haxeon_DIR \"$root/cmake/sdk\")"
        echo "set(HAXEON_WEB_EXPORTS \"$out_dir/host-exports.json\")"
        echo "set(HAXEON_WEB_EXPORTS_NO_AUDIO \"$out_dir/host-exports-no-audio.json\")"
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
    write_exports "$out_dir/host-exports-no-audio.json" "${interfaces[@]}"
    write_exports "$out_dir/host-exports.json" "${interfaces[@]}" "$root/packages/audio/bindings/nativekit-audio.hxi"
}

# The list of every function the bindings given declare, for a host to export.
write_exports() {
    local file=$1
    shift
    {
        printf '%s\n' _malloc _free
        sed -nE 's/^[[:space:]]*extern fn ([A-Za-z0-9_]+)\(.*/_\1/p' "$@"
    } | sort -u | sed 's/.*/"&"/' | paste -sd, - | sed 's/.*/[&]/' >"$file.new"
    cmp -s "$file.new" "$file" 2>/dev/null || mv "$file.new" "$file"
    rm -f "$file.new"
}

generated="$build/generated"
write_fragment "$generated" nativekit canvas ui audio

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

# Builds the packages with one text engine, then every host of theirs, each into out/web-sdk/<name>/host.
#   build_hosts TREE HOSTS CMAKE_OPTION...
build_hosts() {
    local tree="$build/libraries-$1"
    local hosts=$2
    shift 2
    # A build directory configured from another source tree cannot be reused.
    if [[ -f "$tree/CMakeCache.txt" ]] \
        && ! grep -qxF "CMAKE_HOME_DIRECTORY:INTERNAL=$runner" "$tree/CMakeCache.txt"; then
        rm -rf "$tree"
    fi
    emcmake cmake -S "$runner" -B "$tree" -G Ninja -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_C_FLAGS_RELEASE="-Oz -DNDEBUG" \
        -DCMAKE_CXX_FLAGS_RELEASE="-Oz -DNDEBUG" \
        -DHAXEON_GENERATED_DIR="$generated" \
        -DHAXEON_WEB_SDK_HOSTS="$hosts" -DHAXEON_WEB_SDK_OUTPUT="$build" "$@"
    cmake --build "$tree" --parallel "${CMAKE_BUILD_PARALLEL_LEVEL:-2}"
}

install_host() {
    local source="$build/$1/host"
    local dest=$2
    mkdir -p "$dest"
    cp "$source"/{host.js,host.wasm,haxeon_memory_contract.json} "$dest/"
}

# Partitioned (v1, bounded dlmalloc arena) hosts are for wasm32; host-managed ones (v2, Emscripten's native allocator with
# ALLOW_MEMORY_GROWTH=1) for wasm-gc.
build_hosts web-text \
    "canvas:partitioned:audio;ui:partitioned:no-audio;canvas-gc:host-managed:audio;ui-gc:host-managed:no-audio" \
    -DNKCANVAS_WEB_CANVAS_TEXT=ON -DNKCANVAS_EMBED_DEFAULT_FONT=OFF
build_hosts skribidi "skribidi:partitioned:audio;skribidi-gc:host-managed:audio" \
    -DNKCANVAS_WEB_CANVAS_TEXT=OFF -DNKCANVAS_EMBED_DEFAULT_FONT=ON

install_host canvas "$destination"
install_host ui "$destination-ui"
install_host skribidi "$destination-skribidi"
install_host canvas-gc "$destination-gc"
install_host ui-gc "$destination-gc-ui"
install_host skribidi-gc "$destination-gc-skribidi"
