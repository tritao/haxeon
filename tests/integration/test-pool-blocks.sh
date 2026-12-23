#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-pool-blocks.XXXXXX")
trap 'rm -rf "$work"' EXIT
library=$("$root/scripts/hashlink-path.sh" --lib-dir)
"${CC:-cc}" -I"$root/vendor/hashlink/src" "$root/tests/native/pool_blocks.c" -L"$library" -lhl -lm -ldl -o "$work/pools"
LD_LIBRARY_PATH="$library${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    DYLD_LIBRARY_PATH="$library${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}" "$work/pools"
