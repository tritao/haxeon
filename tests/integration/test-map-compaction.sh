#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
source "$root/scripts/lib/env.sh"
"$(haxeon_native_test array_reserve)"
program=$(haxeon_native_test map_compaction)
"$program"
HL_GC_YOUNG=1 HL_GC_YOUNG_VERIFY=1 "$program"
