#!/usr/bin/env bash
set -euo pipefail

module_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$module_dir/tools/ui-sources.sh" "$module_dir"
haxeon_dir=${HAXEON_DIR:-"$(cd "$module_dir/../.." && pwd)"}
materia_dir=${MATERIA_DIR:-"$(dirname "$haxeon_dir")"}
repo_dir=${NATIVEKIT_DIR:-"$haxeon_dir/vendor/nativekit"}
editor_dir=${HAXEON_EDITOR_DIR:-"$haxeon_dir/packages/editor"}
build_dir=${NATIVEKIT_BUILD_DIR:-"$haxeon_dir/out/packages/ui/native"}
artifact="$build_dir/haxeon-ui-virtual-list-benchmark.hl"

cmake --build "$build_dir" --target nativekit_ui
HAXEON_DIR="$haxeon_dir" "$module_dir/tools/update-haxeon-hxi.sh" --check
if [[ -x "$haxeon_dir/scripts/build-runtime.sh" ]]; then
	(cd "$haxeon_dir" && scripts/build-runtime.sh)
elif [[ -x "$haxeon_dir/scripts/build-native.sh" ]]; then
	(cd "$haxeon_dir" && scripts/build-native.sh)
else
	echo "virtual-list benchmark: Haxeon runtime build script not found" >&2
	exit 2
fi

hashlink_runtime="$("$haxeon_dir/scripts/hashlink-path.sh")/hl"
if [[ ! -x "$hashlink_runtime" ]]; then
	echo "virtual-list benchmark: missing HashLink runtime" >&2
	exit 2
fi

(cd "$haxeon_dir" && .tools/haxe/haxe common.hxml --run compiler.tools.HaxeonCompiler \
	--output="$artifact" \
	--entry=VirtualListBenchmark \
	--root="$module_dir/bench" \
	--root="$module_dir/tests/support" \
	"${ui_root_flags[@]}" \
	--root="$editor_dir/src" \
	--root="$haxeon_dir/packages/platform/src" \
	--ffi-interface="$haxeon_dir/packages/platform/bindings/nativekit.hxi" \
	--ffi-projection="$haxeon_dir/packages/platform/bindings/nativekit.hxmap" \
	--ffi-interface="$haxeon_dir/packages/platform/bindings/nativekit-net.hxi" \
	--ffi-projection="$haxeon_dir/packages/platform/bindings/nativekit-net.hxmap" \
	--ffi-interface="$module_dir/bindings/nativekit-ui.hxi" \
	--ffi-projection="$module_dir/bindings/nativekit-ui.hxmap" \
	"$module_dir/bench/VirtualListBenchmark.hx" \
	"${ui_modules[@]}" \
	"$editor_dir/src/haxeon/editor/"*.hx)

font_path=${NKUI_TEST_FONT_PATH:-"$module_dir/native/vendor/skribidi/example/data/IBMPlexSans-Regular.ttf"}
runtime_library_path="$build_dir:$build_dir/nativekit/modules/gpu:$build_dir/nativekit:$haxeon_dir/out:$("$haxeon_dir/scripts/hashlink-path.sh")"
if [[ -n "${LD_LIBRARY_PATH:-}" ]]; then
	runtime_library_path="$runtime_library_path:$LD_LIBRARY_PATH"
fi

(cd "$haxeon_dir/out" && \
	NKUI_TEST_FONT_PATH="$font_path" \
	LD_LIBRARY_PATH="$runtime_library_path" \
	"$hashlink_runtime" "$artifact")
