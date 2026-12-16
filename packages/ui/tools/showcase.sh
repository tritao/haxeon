#!/usr/bin/env bash
# Builds and runs the desktop showcase: tools/showcase.sh [--build-only] [showcase arguments...]
#
# The showcase compiles as the native tree's nativekit_ui_showcase target (the Haxeon CLI, from the showcase's
# manifest), the same module the native ctests run. The script configures only its own build directory; one a caller
# passes in NATIVEKIT_BUILD_DIR must already be configured with NK_BUILD_EXAMPLES, and keeps its configuration.
set -euo pipefail

module_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
haxeon_dir=${HAXEON_DIR:-"$(cd "$module_dir/../.." && pwd)"}
repo_dir=${NATIVEKIT_DIR:-"$haxeon_dir/vendor/nativekit"}
build_dir=${NATIVEKIT_BUILD_DIR:-"$haxeon_dir/out/packages/ui/native"}
artifact="$build_dir/nativekit_ui_showcase.hl"
build_only=false
program_args=()

for arg in "$@"; do
    if [[ "$arg" == "--build-only" ]]; then
        build_only=true
    else
        program_args+=("$arg")
    fi
done

if [[ ! -x "$haxeon_dir/scripts/haxeon" ]]; then
    echo "showcase: no Haxeon checkout at $haxeon_dir; set HAXEON_DIR to one" >&2
    exit 1
fi

cache="$build_dir/CMakeCache.txt"
if [[ -z "${NATIVEKIT_BUILD_DIR:-}" ]]; then
    # The showcase's own build is optimised with symbols, as an app's native code is built, so what it measures is
    # what an app pays. CMAKE_BUILD_TYPE chooses another.
    configure=(-DNKUI_NATIVEKIT_DIR="$repo_dir" -DNK_BUILD_EXAMPLES=ON)
    if [[ -n "${CMAKE_BUILD_TYPE:-}" ]]; then
        configure+=(-DCMAKE_BUILD_TYPE="$CMAKE_BUILD_TYPE")
    elif ! grep -qE '^CMAKE_BUILD_TYPE:[A-Z]+=.+' "$cache" 2>/dev/null; then
        configure+=(-DCMAKE_BUILD_TYPE=RelWithDebInfo)
    fi
    cmake -S "$module_dir/native" -B "$build_dir" "${configure[@]}"
elif [[ ! -f "$cache" ]]; then
    echo "showcase: $build_dir is not a configured build directory" >&2
    exit 1
elif ! grep -qE '^NK_BUILD_EXAMPLES:BOOL=(ON|TRUE|1)$' "$cache"; then
    echo "showcase: $build_dir is configured without NK_BUILD_EXAMPLES, which the showcase needs" >&2
    exit 1
fi

(cd "$haxeon_dir" && scripts/build-native.sh)
HAXEON_DIR="$haxeon_dir" "$module_dir/tools/update-haxeon-hxi.sh" --check
cmake --build "$build_dir" --target nativekit_ui_showcase

echo "showcase: built $artifact"
if [[ "$build_only" == true ]]; then
    exit 0
fi

font_path=${NKUI_TEST_FONT_PATH:-"$repo_dir/modules/canvas/vendor/skribidi/example/data/IBMPlexSans-Regular.ttf"}
emoji_path=${NKUI_COLOR_FONT_PATH:-"$repo_dir/modules/canvas/vendor/skribidi/example/data/NotoColorEmoji-Regular.ttf"}
hashlink_dir=$("$haxeon_dir/scripts/hashlink-path.sh")
library_path="$build_dir:$build_dir/nativekit/modules/canvas:$build_dir/nativekit/modules/gpu:$build_dir/nativekit:$haxeon_dir/out:$hashlink_dir"
library_variable=LD_LIBRARY_PATH
[[ "$(uname -s)" != Darwin ]] || library_variable=DYLD_LIBRARY_PATH
if [[ -n "${!library_variable:-}" ]]; then
    library_path="$library_path:${!library_variable}"
fi

cd "$haxeon_dir/out"
export NKUI_TEST_FONT_PATH="$font_path" NKUI_COLOR_FONT_PATH="$emoji_path"
export NKUI_SHOWCASE_IMAGE_PATH="${NKUI_SHOWCASE_IMAGE_PATH:-$repo_dir/vendor/sokol/assets/logo_s_large.png}"
export "$library_variable=$library_path"
exec "$hashlink_dir/hl" "$artifact" ${program_args[@]+"${program_args[@]}"}
