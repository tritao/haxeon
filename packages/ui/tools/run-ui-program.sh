#!/usr/bin/env bash
# Builds one of the native UI tree's Haxeon programs and runs it: tools/run-ui-program.sh TARGET [arguments...]
#
# TARGET is a program the native CMakeLists.txt declares with nkui_haxeon_program (nativekit_ui_framework_tests,
# nativekit_ui_tree_hover_tests, ...), built into NATIVEKIT_BUILD_DIR, which must be configured already; this runs it
# as its ctest does: the checkout's VM, the tree's libraries, the test fonts, and on Linux a virtual X server.
set -euo pipefail

module_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
haxeon_dir=${HAXEON_DIR:-"$(cd "$module_dir/../.." && pwd)"}
repo_dir=${NATIVEKIT_DIR:-"$haxeon_dir/vendor/nativekit"}
build_dir=${NATIVEKIT_BUILD_DIR:-"$haxeon_dir/out/packages/ui/native"}
if [[ $# -lt 1 ]]; then
    echo "usage: tools/run-ui-program.sh TARGET [arguments...]" >&2
    exit 2
fi
target=$1
shift
if [[ ! -f "$build_dir/CMakeCache.txt" ]]; then
    echo "run-ui-program: $build_dir is not a configured build directory (cmake -S packages/ui/native -B $build_dir)" >&2
    exit 1
fi

(cd "$haxeon_dir" && scripts/build-native.sh)
# The library first: a target every tree has, whose build regenerates the tree when CMakeLists.txt changed, so a
# program it now declares is known to the build tool.
cmake --build "$build_dir" --target nativekit_ui
cmake --build "$build_dir" --target "$target"

hashlink_dir=$("$haxeon_dir/scripts/hashlink-path.sh")
library_path="$build_dir:$build_dir/nativekit:$build_dir/nativekit/modules/gpu:$haxeon_dir/out:$hashlink_dir"
library_variable=LD_LIBRARY_PATH
[[ "$(uname -s)" != Darwin ]] || library_variable=DYLD_LIBRARY_PATH
if [[ -n "${!library_variable:-}" ]]; then
    library_path="$library_path:${!library_variable}"
fi
fonts="$module_dir/native/vendor/skribidi/example/data"
export "$library_variable=$library_path"
export NKUI_TEST_FONT_PATH=${NKUI_TEST_FONT_PATH:-"$fonts/IBMPlexSans-Regular.ttf"}
export NKUI_TEST_EMOJI_FONT_PATH=${NKUI_TEST_EMOJI_FONT_PATH:-"$fonts/NotoEmoji-Regular.ttf"}
export NKUI_COLOR_FONT_PATH=${NKUI_COLOR_FONT_PATH:-"$fonts/NotoColorEmoji-Regular.ttf"}
export NKUI_TEST_IMAGE_PATH=${NKUI_TEST_IMAGE_PATH:-"$repo_dir/vendor/sokol/assets/logo_s_small.png"}
export NKUI_SHOWCASE_IMAGE_PATH=${NKUI_SHOWCASE_IMAGE_PATH:-"$repo_dir/vendor/sokol/assets/logo_s_large.png"}

launcher=()
if [[ "$(uname -s)" == Linux ]] && command -v xvfb-run >/dev/null; then
    launcher=(xvfb-run -a)
    export LIBGL_ALWAYS_SOFTWARE=${LIBGL_ALWAYS_SOFTWARE:-1}
fi
cd "$haxeon_dir/out"
exec ${launcher[@]+"${launcher[@]}"} "$hashlink_dir/hl" "$build_dir/$target.hl" "$@"
