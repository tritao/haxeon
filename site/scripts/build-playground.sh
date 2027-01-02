#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
nativekit="$root/vendor/nativekit"
app="$root/packages/ui/examples/playground"
# Lives under public/playground/app/ so it does not collide with Astro's /playground/ page (dist/playground/index.html).
destination="$root/site/public/playground/app"
lsp_work="$root/out/web-lsp"

# 1. Build the WebGL2 Haxeon UI playground app (uses Emscripten via build-web-sdk.sh and haxeon build).
if [[ ! -f "$nativekit/.tools/emsdk/emsdk_env.sh" ]]; then
    "$nativekit/tools/setup-web.sh"
fi
"$root/scripts/build-web-sdk.sh"
"$root/scripts/haxeon" build --project "$app" --target wasm32 --build-mode=release --jobs "${BUILD_JOBS:-2}"

# 2. Build the Haxeon LSP + Wasm compiler worker (`editor.lsp.WebLspMain`) to wasm-gc
# (uses the browser engine's generational GC: ~4x faster LSP latency than wasm32 linear-memory GC).
# Passing only the entry source file lets the compiler resolve reachable modules lazily from `--root=src`,
# avoiding a brittle manual exclusion list of desktop/CLI-only files.
mkdir -p "$lsp_work"
if [[ "${SKIP_LSP:-0}" != "1" || ! -f "$lsp_work/haxeon-lsp.wasm" ]]; then
(
    cd "$root"
    LD_LIBRARY_PATH="$root/out/sdk/lib:$root/out/sdk/bin${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
        "$root/out/sdk/bin/hl" "$root/bootstrap/compiler.hl" \
        --target=wasm-gc \
        --build-mode=release \
        --entry=editor.lsp.WebLspMain \
        --root=src \
        --stdlib=stdlib \
        --output="$lsp_work/haxeon-lsp.wasm" \
        src/editor/lsp/WebLspMain.hx
)
fi

# 3. Pack stdlib into a binary archive for MemoryFileSystem in the worker.
# Note: bundling the full 366-module stdlib `.hxcu` adds ~1 MiB gzipped and ~600 ms on cold didOpen
# (hashing all 407 stdlib files + deserializing ~340 unused modules vs lazily loading ~25 reachable ones).
node "$root/site/scripts/pack-stdlib.mjs" "$root/stdlib" "$lsp_work/stdlib.hxpack"
# The UI packages, which the worker fetches only for a program that imports them; their memory contract is the host's.
node "$root/site/scripts/pack-ui-sdk.mjs" "$root" "$app/build/web/wasm32/host/haxeon_memory_contract.json" \
    "$lsp_work/ui-sdk.hxpack"

# 4. Stage everything into site/public/playground/app/ for Astro (pre-gzipped so every asset stays < 6 MiB).
rm -rf "$destination"
mkdir -p "$destination/host/fonts"
cp -R "$app/build/web/wasm32/." "$destination/"
# `haxeon build` emits a tree-shaken `haxeon-host.js` tailored only to the editor shell's `main.wasm`.
# The playground also instantiates `haxeon-lsp.wasm` and arbitrary user-compiled console/UI modules
# against the same `haxeon-host.js`, so stage the full universal host runtime instead.
cp "$root/stdlib/runtime/wasm/haxeon-host.js" "$destination/haxeon-host.js"
rm -f "$destination/exports.txt"
font_src="$nativekit/modules/canvas/vendor/skribidi/example/data"
for font in IBMPlexSans-Regular.ttf IBMPlexSans-Bold.ttf IBMPlexMono-Regular.ttf IBMPlexMono-Bold.ttf; do
    cp "$font_src/$font" "$destination/host/fonts/$font"
done
for script in worker-vfs.js lsp-worker.js compiler-worker.js preview-worker.js \
    playground-app.js share-codec.js worker-coordinator.js preview-host.js preview-iframe-fallback.js; do
    cp "$app/web/$script" "$destination/$script"
done
cp "$app/web/preview.html" "$destination/preview.html"
gzip -9 -c "$lsp_work/haxeon-lsp.wasm" > "$destination/haxeon-lsp.wasm.gz"
gzip -9 -c "$lsp_work/stdlib.hxpack" > "$destination/stdlib.hxpack.gz"
gzip -9 -c "$lsp_work/ui-sdk.hxpack" > "$destination/ui-sdk.hxpack.gz"
# The built-in UI samples, already compiled, so running one unchanged costs no compile in the browser.
node "$root/site/scripts/build-playground-samples.mjs" "$root" "$lsp_work/ui-sdk.hxpack" "$destination"

echo "Staged Haxeon Playground -> $destination"
