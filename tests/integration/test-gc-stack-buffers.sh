#!/usr/bin/env bash
# The runtime's stack buffers hold no unwritten bytes for the collector's conservative scan to find.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
library=$("$root/scripts/hashlink-path.sh" --lib-dir)
source "$root/scripts/lib/env.sh"
test=$(haxeon_native_test stack_buffers)
PATH="$library:$PATH" LD_LIBRARY_PATH="$library${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" DYLD_LIBRARY_PATH="$library${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}" "$test"
