#!/usr/bin/env bash
# The UI's web builds: the C API example and NativeKit's browser tests (this tree's CMake project, with Emscripten), and the
# showcase, a web app (examples/ui_showcase_web) that `haxeon build --target wasm32` or wasm-gc builds with its page, native
# host and fonts into examples/ui_showcase_web/build/web/TARGET/.
set -euo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
haxeon_dir=${HAXEON_DIR:-"$(cd "$repo_dir/../.." && pwd)"}
nativekit_dir=${NATIVEKIT_DIR:-"$haxeon_dir/vendor/nativekit"}
emsdk_dir="$nativekit_dir/.tools/emsdk"
build_dir=${NATIVEKIT_WEB_BUILD_DIR:-"$repo_dir/build-web"}
build_type=${CMAKE_BUILD_TYPE:-Release}
haxeon_target=${NKUI_HAXEON_TARGET:-wasm32}
haxeon_build_mode=${NKUI_HAXEON_BUILD_MODE:-development}
haxeon=${HAXEON:-"$haxeon_dir/scripts/haxeon"}

if [[ ! -f "$emsdk_dir/emsdk_env.sh" ]]; then
    echo "Emscripten is not installed. Run $nativekit_dir/tools/setup-web.sh first." >&2
    exit 1
fi
source "$emsdk_dir/emsdk_env.sh" >/dev/null

emcmake cmake -S "$repo_dir/native" -B "$build_dir" -G Ninja \
    -DCMAKE_BUILD_TYPE="$build_type" \
    -DNK_BUILD_SHARED=OFF \
    -DNK_BUILD_TESTS=ON \
    -DNK_BUILD_EXAMPLES=ON \
    -DNKUI_NATIVEKIT_DIR="$nativekit_dir" \
    -DNKUI_HAXEON_DIR="$haxeon_dir" \
    -DNK_SOKOL_BACKEND=gles3
cmake --build "$build_dir" --target \
    nativekit_ui_c_api \
    nativekit_platform_parity \
    nativekit_web_accessibility \
    nativekit_web_system_equivalents

"$haxeon" build --project "$repo_dir/examples/ui_showcase_web" --target "$haxeon_target" \
    --build-mode="$haxeon_build_mode"

echo
echo "Web build complete:"
echo "  $build_dir/nativekit_ui_c_api.html"
echo "  $repo_dir/examples/ui_showcase_web/build/web/$haxeon_target/index.html"
echo "  $build_dir/nativekit/tests/nativekit_platform_parity.html"
echo "  $build_dir/nativekit/tests/nativekit_web_accessibility.html"
echo "  $build_dir/nativekit/tests/nativekit_web_system_equivalents.html"
echo
echo "Serve a directory over HTTP (required for the external font assets and browser tests), for example:"
echo "  python3 -m http.server --directory \"$repo_dir/examples/ui_showcase_web/build/web/$haxeon_target\" 8080"
