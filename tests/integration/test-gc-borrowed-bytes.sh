#!/usr/bin/env bash
# Moving collections (HL_GC_MOVE_STRESS) leave the bytes a C structure's pointer fields borrow where the fields point
# (tests/ffi/borrowed-bytes.hx), on the VM.
set -euo pipefail
root_dir=$(cd "$(dirname "$0")/../.." && pwd)
source "$root_dir/scripts/lib/env.sh"
source "$root_dir/scripts/lib/haxeon-compiler.sh"
"$root_dir/scripts/build-native.sh"
work=$haxeon_suite_out/gc-borrowed-bytes
rm -rf "$work"
mkdir -p "$work"
haxeon_compile --output="$work/borrowed-bytes.hl" --entry=borrowed-bytes --root=tests/ffi --root=stdlib \
	--ffi-interface=tests/ffi/borrowed_bytes.hxi tests/ffi/borrowed-bytes.hx
for young in 0 1; do
	status=0
	HL_GC_MOVE_STRESS=1 HL_GC_YOUNG=$young LD_LIBRARY_PATH="$root_dir/out:$hashlink_dir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
		DYLD_LIBRARY_PATH="$root_dir/out:$hashlink_dir${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}" \
		"$haxeon_hl" "$work/borrowed-bytes.hl" >"$work/out" 2>&1 || status=$?
	cat "$work/out"
	if [[ $status -ne 42 ]]; then
		echo "FAIL: borrowed structure bytes after moving collections (young collections $young) exited with $status" >&2
		exit 1
	fi
done
