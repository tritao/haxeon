#!/usr/bin/env bash
# Compaction (hl_gc_compact) gives back the pages survivors lie scattered over and keeps what it moves, with and without
# young collections and concurrent marking, and moves nothing once an object was hashed by its address. Many runs on four mark threads, as a race
# between the threads that copy shows in a few runs only.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-gc-compact.XXXXXX")
trap 'rm -rf "$work"' EXIT
library=${HAXEON_HL_LIB_DIR:-$("$root/scripts/hashlink-path.sh" --lib-dir)}
"${CC:-cc}" -O1 -I"$root/vendor/hashlink/src" "$root/tests/native/gc_compact.c" \
    -L"$library" -lhl -lm -ldl -lpthread -o "$work/compact"
export LD_LIBRARY_PATH="$library${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export DYLD_LIBRARY_PATH="$library${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
for young in 0 1; do
    for run in $(seq 1 20); do
        if ! HL_GC_YOUNG=$young HL_GC_THREADS=4 "$work/compact" >"$work/out" 2>&1; then
            cat "$work/out" >&2
            echo "FAIL: compaction (young collections $young, run $run of 20)" >&2
            exit 1
        fi
    done
    cat "$work/out"
done
HL_GC_CONCURRENT_MARK=1 HL_GC_CONCURRENT_VERIFY=2 "$work/compact"
"$work/compact" refuse
