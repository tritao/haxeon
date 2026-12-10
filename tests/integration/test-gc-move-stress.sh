#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-gc-move-stress.XXXXXX")
trap 'rm -rf "$work"' EXIT
library=${HAXEON_HL_LIB_DIR:-$("$root/scripts/hashlink-path.sh" --lib-dir)}
"${CC:-cc}" -I"$root/vendor/hashlink/src" "$root/tests/native/gc_move_stress.c" \
    -L"$library" -lhl -lm -ldl -lpthread -o "$work/move_stress"
for young in 0 1; do
    HL_GC_MOVE_STRESS=1 HL_GC_YOUNG=$young LD_LIBRARY_PATH="$library${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
        DYLD_LIBRARY_PATH="$library${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}" "$work/move_stress"
done
