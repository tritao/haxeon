#!/usr/bin/env bash
# The runtime's float formatting and parsing (float_text.c) against the C library's strtod and printf.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
library=$("$root/scripts/hashlink-path.sh" --lib-dir)
source "$root/scripts/lib/env.sh"
PATH="$library:$PATH" LD_LIBRARY_PATH="$library${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
	DYLD_LIBRARY_PATH="$library${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}" "$(haxeon_native_test float_text)"
