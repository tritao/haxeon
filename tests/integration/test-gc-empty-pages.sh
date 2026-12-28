#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
source "$root/scripts/lib/env.sh"
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-gc-empty.XXXXXX")
trap 'rm -rf "$work"' EXIT
library=$("$root/scripts/hashlink-path.sh" --lib-dir)
guards=$(haxeon_native_test gc_empty_pages)
for mode in 0 1; do
 HL_GC_KEEP_EMPTY=$mode HL_GC_EMPTY_BUDGET=4194304 PATH="$library:$PATH" LD_LIBRARY_PATH="$library${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$guards" "$mode"
done
HL_GC_KEEP_EMPTY=1 HL_GC_EMPTY_BUDGET=0 PATH="$library:$PATH" LD_LIBRARY_PATH="$library${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$guards" 0
# Sweep synchronously so the explicit major follows a completed automatic sweep.
if [[ $(uname -s) == Linux && $(uname -m) == x86_64 ]]; then
 HL_GC_SWEEPER=0 HL_GC_MIN_TRIGGER=1048576 HL_GC_KEEP_EMPTY=1 HL_GC_EMPTY_BUDGET=4194304 "$guards" 2
 # With the sweeper, the pages keep their memory until the program has gone a while without a collection.
 HL_GC_IDLE_SECONDS=2 HL_GC_MIN_TRIGGER=1048576 HL_GC_KEEP_EMPTY=1 HL_GC_EMPTY_BUDGET=4194304 "$guards" 5
 HL_GC_SWEEPER=0 HL_GC_YOUNG=1 HL_GC_YOUNG_TRIGGER=1048576 HL_GC_MIN_TRIGGER=67108864 \
  HL_GC_YOUNG_LOG="$work/young" HL_GC_KEEP_EMPTY=1 HL_GC_EMPTY_BUDGET=4194304 "$guards" 3
 grep -q '^GC-YOUNG,n=1,full=0' "$work/young"
 grep -q '^GC-YOUNG,n=2,full=0' "$work/young"
 for threads in 1 4; do
  HL_GC_SWEEPER=0 HL_GC_YOUNG=1 HL_GC_YOUNG_AGE=2 HL_GC_YOUNG_VERIFY=2 HL_GC_THREADS=$threads \
   HL_GC_YOUNG_LOG="$work/age-$threads" "$guards" 4
  # The worker drops 2 MiB after one survival. Only the live children and their parent promote.
  awk -F '[,=]' '
   /^GC-YOUNG-AGE,/ {
    round++
    if (round == 1) parent = $5 - 3145728
    if (round == 1 && (parent <= 0 || parent > 64 || $7 != 0)) bad = 1
    if (round == 2 && ($5 != 524288 || $7 != 1048576 + parent)) bad = 1
    if (round == 3 && ($5 != 0 || $7 != 524288)) bad = 1
   }
   END { exit (bad || round != 3) }
  ' "$work/age-$threads" || { cat "$work/age-$threads" >&2; exit 1; }
 done
fi
