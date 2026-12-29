#!/usr/bin/env bash
# The host boundary of both Wasm backends (tests/ffi/wasm-boundary.hx): the same module at 1 and 8 parse threads, and every
# byte across. HAXEON_WASM_BOUNDARY_BENCH=1 also times the crossings.
set -euo pipefail
root_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root_dir"
source "$root_dir/scripts/lib/env.sh"
hashlink_dir=$("$root_dir/scripts/hashlink-path.sh")
build_dir=$(mktemp -d)
trap 'rm -rf -- "$build_dir"' EXIT
compiler=${HAXEON_COMPILER_HL:-$("$root_dir/scripts/haxeon" dev tool-path compiler.driver.CompilerMain)}
cat > "$build_dir/contract.json" <<'JSON'
{"name":"nativekit-haxeon-linear-memory","version":1,"address_model":"wasm32","page_size":65536,"host_base":0,"host_limit":1048576,"guest_base":1048576,"guest_limit":4194304,"memory_size":4194304}
JSON
haxeon_export_library_path
for target in wasm32 wasm-gc; do
	for threads in 1 8; do
		"$hashlink_dir/hl" "$compiler" --compat=haxe --target="$target" --parse-threads="$threads" --entry=wasm-boundary \
			--output="$build_dir/$target-$threads.wasm" --wasm-import-memory \
			--wasm-memory-contract="$build_dir/contract.json" --root=tests/ffi --export=wasm-boundary.benchBytes \
			--export=wasm-boundary.benchText --export=wasm-boundary.benchPrint tests/ffi/wasm-boundary.hx
	done
	cmp "$build_dir/$target-1.wasm" "$build_dir/$target-8.wasm"
	node tests/runtime/wasm-boundary-host.js "$build_dir/$target-1.wasm" ${HAXEON_WASM_BOUNDARY_BENCH:+--bench}
	echo "PASS: $target host boundary, $(wc -c < "$build_dir/$target-1.wasm") bytes, identical at 1 and 8 parse threads"
done
