#!/usr/bin/env bash
# A UTF-8 String type (three fields) keeps the hash string maps compute for it.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
library=$("$root/scripts/hashlink-path.sh" --lib-dir)
source "$root/scripts/lib/env.sh"
PATH="$library:$PATH" LD_LIBRARY_PATH="$library${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
	DYLD_LIBRARY_PATH="$library${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}" "$(haxeon_native_test string_map_hash)"
