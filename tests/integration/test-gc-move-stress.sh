#!/usr/bin/env bash
# Moving collections (HL_GC_MOVE_STRESS) keep maps, arrays, dynamic objects, closures and pins intact, with and without
# young collections. Each runs many times on four mark threads: the evacuating mark allocates the copies' destinations
# while the other mark threads mark them, and a race between the two showed in a few runs only.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-gc-move-stress.XXXXXX")
trap 'rm -rf "$work"' EXIT
library=${HAXEON_HL_LIB_DIR:-$("$root/scripts/hashlink-path.sh" --lib-dir)}
"${CC:-cc}" -I"$root/vendor/hashlink/src" "$root/tests/native/gc_move_stress.c" \
    -L"$library" -lhl -lm -ldl -lpthread -o "$work/move_stress"
for young in 0 1; do
    for run in $(seq 1 40); do
        if ! HL_GC_MOVE_STRESS=1 HL_GC_YOUNG=$young HL_GC_THREADS=4 \
            LD_LIBRARY_PATH="$library${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
            DYLD_LIBRARY_PATH="$library${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}" "$work/move_stress" >"$work/out" 2>&1; then
            cat "$work/out" >&2
            echo "FAIL: moving collections (young collections $young, run $run of 40)" >&2
            exit 1
        fi
    done
    cat "$work/out"
done
