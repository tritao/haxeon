#!/usr/bin/env bash
# Compiles the browser WebAssembly LSP/compiler worker (`editor.lsp.WebLspMain`) to `wasm-gc` release
# and asserts that the gzipped artifact stays under 6 MiB.
# Note: WebLspMain.hx itself uses no Haxe 4 compat APIs, but src/compiler/** still requires --compat=haxe.
set -euo pipefail
source "$(dirname "$0")/../../scripts/lib/env.sh"
haxeon_require_hashlink
haxeon_export_library_path

work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-web-lsp-XXXXXX")
trap 'rm -rf "$work"' EXIT

compiler=${HAXEON_COMPILER_HL:-$("$haxeon_root/scripts/haxeon" dev tool-path compiler.driver.CompilerMain)}
wasm_out="$work/haxeon-lsp.wasm"
gz_out="$work/haxeon-lsp.wasm.gz"
max_gz_bytes=$((6 * 1024 * 1024))

cd "$haxeon_root"
started=$SECONDS
"$haxeon_hl" "$compiler" \
	--target=wasm-gc \
	--build-mode=release \
	--entry=editor.lsp.WebLspMain \
	--compat=haxe \
	--root=src \
	--stdlib=stdlib \
	--output="$wasm_out" \
	src/editor/lsp/WebLspMain.hx

raw_bytes=$(wc -c < "$wasm_out" | tr -d ' ')
gzip -9 -c "$wasm_out" > "$gz_out"
gz_bytes=$(wc -c < "$gz_out" | tr -d ' ')

echo "WebLspMain wasm-gc release: raw=${raw_bytes} bytes, gz=${gz_bytes} bytes (limit=${max_gz_bytes}) in $((SECONDS - started)) s"
if [[ "$gz_bytes" -ge "$max_gz_bytes" ]]; then
	echo "FAIL: gzipped WebLspMain (${gz_bytes} bytes) reached or exceeded 6 MiB limit (${max_gz_bytes} bytes)" >&2
	exit 1
fi
echo "PASS: WebLspMain builds cleanly to wasm-gc under 6 MiB gzipped"
