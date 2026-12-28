#!/usr/bin/env bash
# Compile the actual example entry points: fixture snapshots do not cover these callers.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
ui="$root/packages/ui"
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-showcase-builds.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
compiler=${HAXEON_COMPILER_HL:-$("$root/scripts/haxeon" dev tool-path compiler.driver.CompilerMain)}
hl="$("$root/scripts/hashlink-path.sh")/hl"
export LD_LIBRARY_PATH="$root/out:$("$root/scripts/hashlink-path.sh")${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
cat > "$work/memory.json" <<'JSON'
{"name":"nativekit-haxeon-linear-memory","version":1,"address_model":"wasm32","page_size":65536,"host_base":0,"host_limit":134217728,"guest_base":134217728,"guest_limit":268435456,"memory_size":268435456}
JSON
# Each package's src, under the root package its manifest names.
package_roots=()
for name in ui editor platform-core platform gpu canvas; do
    directory="$root/packages/$name"
    root_package=$(sed -n 's/^rootPackage = "\(.*\)"$/\1/p' "$directory/haxeon.toml")
    [[ -n $root_package ]] || { echo "$directory/haxeon.toml names no rootPackage" >&2; exit 1; }
    package_roots+=(--root="$directory/src" --package-root="$root_package=$directory/src")
done
cd "$root"
for target in hl wasm32 wasm-gc; do
    entry=Main
    options=(--target="$target" --ffi-interface="$root/packages/gpu/bindings/nativekit-gpu.hxi"
        --ffi-projection="$root/packages/gpu/bindings/nativekit-gpu.hxmap")
    if [[ $target != hl ]]; then
        options+=(--wasm-import-memory --wasm-memory-contract="$work/memory.json")
        for symbol in configure caretOffset caretAffinity caretDirection; do
            options+=(--export="ShowcaseWeb.$symbol")
        done
        for symbol in tick step stop; do
            options+=(--export="haxeon.platform.app.BrowserHost.$symbol")
        done
    fi
    artifact="$work/showcase-$target"
    if ! "$hl" "$compiler" "${options[@]}" --entry="$entry" --output="$artifact" \
            --root="$ui/examples/ui_showcase" "${package_roots[@]}" \
            --ffi-interface="$root/packages/platform-core/bindings/nativekit.hxi" \
            --ffi-projection="$root/packages/platform-core/bindings/nativekit.hxmap" \
            --ffi-interface="$root/packages/platform-core/bindings/nativekit-net.hxi" \
            --ffi-projection="$root/packages/platform-core/bindings/nativekit-net.hxmap" \
            --ffi-interface="$root/packages/platform/bindings/nativekit-window.hxi" \
            --ffi-projection="$root/packages/platform/bindings/nativekit-window.hxmap" \
            --ffi-interface="$root/packages/canvas/bindings/nativekit-canvas.hxi" \
            --ffi-projection="$root/packages/canvas/bindings/nativekit-canvas.hxmap" \
            --ffi-interface="$ui/bindings/nativekit-ui.hxi" --ffi-projection="$ui/bindings/nativekit-ui.hxmap" \
            --ffi-interface="$ui/examples/ui_showcase/bindings/nativekit-ui-showcase.hxi" \
            --ffi-projection="$ui/examples/ui_showcase/bindings/nativekit-ui-showcase.hxmap" \
            "$ui/examples/ui_showcase/$entry.hx" > "$work/$target.log" 2>&1; then
        cat "$work/$target.log" >&2
        exit 1
    fi
    if [[ $target != hl ]]; then
        node - "$artifact" <<'JS'
const fs = require("fs");
const wasmModule = new WebAssembly.Module(fs.readFileSync(process.argv[2]));
if (!WebAssembly.Module.exports(wasmModule).some(entry => entry.name === "main"))
  throw new Error("Showcase guest has no main export");
JS
    fi
    echo "PASS: Showcase builds on $target ($entry)"
done
