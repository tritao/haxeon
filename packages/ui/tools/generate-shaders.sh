#!/usr/bin/env bash
set -euo pipefail

module_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
root=$(cd "$module_dir/../.." && pwd)
canvas_dir=${NATIVEKIT_DIR:-"$root/vendor/nativekit"}/modules/canvas
"$("$root/scripts/shader-tool-path.sh")" "$canvas_dir/shaders/shaders.json" "$@"
