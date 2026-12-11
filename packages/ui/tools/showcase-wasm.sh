#!/usr/bin/env bash
# Recompiles the showcase web app's program (examples/ui_showcase_web, which tools/build-web.sh builds with
# `haxeon build --target wasm32` or wasm-gc) with what `haxeon build` has no option for: allocator statistics, Wasm GC
# allocation counts, the other exception encoding, a timed or profiled compiler. By default it writes over the bundle's
# main.wasm, against the memory contract of the bundle's host.
set -euo pipefail

module_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$module_dir/tools/ui-sources.sh" "$module_dir"
haxeon_dir=${HAXEON_DIR:-"$(cd "$module_dir/../.." && pwd)"}
repo_dir=${NATIVEKIT_DIR:-"$haxeon_dir/vendor/nativekit"}
editor_dir=${HAXEON_EDITOR_DIR:-"$haxeon_dir/packages/editor"}
compiler_module=${NATIVEKIT_HAXEON_COMPILER_MODULE:-"$haxeon_dir/bootstrap/compiler.hl"}
haxe_bin=${NATIVEKIT_HAXE_BIN:-"$haxeon_dir/.tools/haxe/haxe"}
wasm_target=${NATIVEKIT_HAXEON_TARGET:-wasm32}
app_dir="$module_dir/examples/ui_showcase_web"
build_dir=${NATIVEKIT_WASM_BUILD_DIR:-"$app_dir/build/web/$wasm_target"}
entry=${NATIVEKIT_UI_WASM_ENTRY:-ShowcaseWeb}
artifact=${NATIVEKIT_UI_WASM_ARTIFACT:-"$build_dir/main.wasm"}
memory_contract=${NATIVEKIT_HAXEON_MEMORY_CONTRACT:-"$app_dir/build/web/$wasm_target/host/haxeon_memory_contract.json"}
# As `haxeon build` compiles a web app: wasm-gc with the legacy exception encoding, wasm32 with try_table.
default_exception_mode=try-table
[[ $wasm_target != wasm-gc ]] || default_exception_mode=legacy
exception_mode=${NATIVEKIT_HAXEON_EXCEPTION_MODE:-$default_exception_mode}
# development keeps what live editing patches through (haxeon.patch, gc.roots); a published build is release.
build_mode=${NATIVEKIT_HAXEON_BUILD_MODE:-development}

if [[ $# -ne 0 ]]; then
    echo "usage: tools/showcase-wasm.sh" >&2
    exit 2
fi
if [[ $wasm_target != wasm32 && $wasm_target != wasm-gc ]]; then
	echo "showcase-wasm: unsupported target $wasm_target (expected wasm32 or wasm-gc)" >&2
	exit 2
fi
if [[ $wasm_target == wasm-gc && ${NATIVEKIT_HAXEON_MEMORY_STATS:-0} == 1 ]]; then
	echo "showcase-wasm: allocator statistics are currently available only for wasm32" >&2
	exit 2
fi
if [[ ${NATIVEKIT_HAXEON_WASM_GC_ALLOCATION_COUNT:-0} == 1 && $wasm_target != wasm-gc ]]; then
	echo "showcase-wasm: Wasm GC allocation counting requires wasm-gc" >&2
	exit 2
fi
if [[ $build_mode != development && $build_mode != release ]]; then
	echo "showcase-wasm: unsupported build mode $build_mode (expected development or release)" >&2
	exit 2
fi
if [[ $exception_mode != legacy && $exception_mode != try-table ]]; then
	echo "showcase-wasm: unsupported exception mode $exception_mode (expected legacy or try-table)" >&2
	exit 2
fi

if [[ ${NATIVEKIT_HAXEON_SELF_HOSTED:-0} == 1 ]]; then
	if [[ ! -x "$("$haxeon_dir/scripts/hashlink-path.sh")/hl" || ! -f "$compiler_module" ]]; then
		echo "showcase-wasm: self-hosted Haxeon compiler not found at $haxeon_dir" >&2
		exit 1
	fi
else
	if [[ ! -x "$haxe_bin" ]]; then
		echo "showcase-wasm: Haxeon toolchain not found at $haxeon_dir" >&2
		echo "showcase-wasm: set HAXEON_DIR and/or NATIVEKIT_HAXE_BIN to a compiler checkout and Haxe binary" >&2
		exit 1
	fi
fi
if [[ -n ${NATIVEKIT_HAXEON_DIAGNOSTICS_PORT:-} && ${NATIVEKIT_HAXEON_SELF_HOSTED:-0} != 1 ]]; then
	echo "showcase-wasm: diagnostics profiling requires NATIVEKIT_HAXEON_SELF_HOSTED=1" >&2
	exit 2
fi

if [[ ! -f "$memory_contract" ]]; then
    echo "showcase-wasm: memory contract not found at $memory_contract; build the web app first (tools/build-web.sh)" >&2
    exit 1
fi

node - "$memory_contract" <<'NODE'
const fs = require('fs');
const path = process.argv[2];
const contract = JSON.parse(fs.readFileSync(path, 'utf8'));
const fields = ["version", "page_size", "host_base", "host_limit", "guest_base", "guest_limit", "memory_size"];
for (const field of fields) {
  if (!Number.isSafeInteger(contract[field]) || contract[field] < 0)
    throw new Error(`invalid integer field ${field}`);
}
if (contract.name !== "nativekit-haxeon-linear-memory" || contract.address_model !== "wasm32")
  throw new Error("invalid memory contract identity");
if (contract.page_size !== 65536 || contract.host_base !== 0 ||
    contract.host_limit !== contract.guest_base ||
    contract.guest_base >= contract.guest_limit ||
    contract.guest_limit !== contract.memory_size ||
    contract.memory_size % contract.page_size !== 0)
  throw new Error("invalid memory contract partition");
if (contract.version !== 1)
  throw new Error(`unsupported memory contract version ${contract.version}`);
console.log(`showcase-wasm: validated memory contract version ${contract.version}`);
NODE

mkdir -p "$build_dir"
if [[ ${NATIVEKIT_HAXEON_SKIP_HXI_CHECK:-0} == 1 ]]; then
	echo "showcase-wasm: skipped standalone HXI freshness audits"
else
	HAXEON_DIR="$haxeon_dir" "$haxeon_dir/packages/platform/tools/update-haxeon-hxi.sh" --check
	HAXEON_DIR="$haxeon_dir" "$haxeon_dir/packages/platform/tools/update-haxeon-net-hxi.sh" --check
	HAXEON_DIR="$haxeon_dir" "$module_dir/tools/update-haxeon-hxi.sh" --check
fi

# The checkout's compiler, compiled once per source revision and cached (scripts/haxeon dev tool-path), rather than
# interpreted from source by stock Haxe on every build.
compiler=("$("$haxeon_dir/scripts/hashlink-path.sh")/hl" "$("$haxeon_dir/scripts/haxeon" dev tool-path compiler.tools.HaxeonCompiler)")
export LD_LIBRARY_PATH="$haxeon_dir/out:$("$haxeon_dir/scripts/hashlink-path.sh")${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
if [[ ${NATIVEKIT_HAXEON_SELF_HOSTED:-0} == 1 ]]; then
	compiler=("$("$haxeon_dir/scripts/hashlink-path.sh")/hl")
	if [[ -n ${NATIVEKIT_HAXEON_DIAGNOSTICS_PORT:-} ]]; then
		compiler+=(--diagnostics "$NATIVEKIT_HAXEON_DIAGNOSTICS_PORT" --diagnostics-wait)
	fi
	compiler+=("$compiler_module")
fi

compiler_args=(
	--target="$wasm_target"
	--build-mode="$build_mode"
	--output="$artifact"
	--entry="$entry"
	--wasm-import-memory
	--wasm-memory-contract="$memory_contract"
	--root="$module_dir/examples/ui_showcase"
	"${ui_root_flags[@]}"
	--root="$editor_dir/src"
	--root="$haxeon_dir/packages/platform/src"
	--root="$haxeon_dir/packages/gpu/src"
	--ffi-interface="$haxeon_dir/packages/gpu/bindings/nativekit-gpu.hxi"
	--ffi-projection="$haxeon_dir/packages/gpu/bindings/nativekit-gpu.hxmap"
	--ffi-interface="$haxeon_dir/packages/platform/bindings/nativekit.hxi"
	--ffi-projection="$haxeon_dir/packages/platform/bindings/nativekit.hxmap"
	--ffi-interface="$haxeon_dir/packages/platform/bindings/nativekit-net.hxi"
	--ffi-projection="$haxeon_dir/packages/platform/bindings/nativekit-net.hxmap"
	--ffi-interface="$module_dir/bindings/nativekit-ui.hxi"
	--ffi-interface="$module_dir/bindings/nativekit-ui-browser.hxi"
	--ffi-projection="$module_dir/bindings/nativekit-ui.hxmap"
	--ffi-projection="$module_dir/bindings/nativekit-ui-browser.hxmap"
	--ffi-interface="$module_dir/examples/ui_showcase/bindings/nativekit-ui-showcase.hxi"
	--ffi-projection="$module_dir/examples/ui_showcase/bindings/nativekit-ui-showcase.hxmap"
	"$module_dir/examples/ui_showcase/Showcase.hx"
	"$module_dir/examples/ui_showcase/ShowcaseWeb.hx"
	"$module_dir/examples/ui_showcase/UiExplorer.hx"
	"$module_dir/examples/ui_showcase/ShowcaseCube.hx"
	"${ui_modules[@]}"
	"$editor_dir/src/haxeon/editor/"*.hx
	"$haxeon_dir/packages/platform/src/haxeon/platform/GraphicsImageRef.hx"
	"$haxeon_dir/packages/platform/src/haxeon/platform/event/NativeEvent.hx"
	"$haxeon_dir/packages/platform/src/haxeon/platform/event/EventPump.hx"
	"$haxeon_dir/packages/platform/src/haxeon/platform/event/PlatformEvent.hx"
	"$haxeon_dir/packages/platform/src/haxeon/platform/event/EventSnapshot.hx"
	"$haxeon_dir/packages/platform/src/haxeon/platform/event/EventBytes.hx"
	"$haxeon_dir/packages/platform/src/haxeon/platform/event/WindowEventDecoder.hx"
	"$haxeon_dir/packages/platform/src/haxeon/platform/event/InputEventDecoder.hx"
	"$haxeon_dir/packages/platform/src/haxeon/platform/event/ServiceEventDecoder.hx"
	"$haxeon_dir/packages/platform/src/haxeon/platform/event/ResourceEventDecoder.hx"
	"$haxeon_dir/packages/platform/src/haxeon/platform/async/Requests.hx"
	"$haxeon_dir/packages/platform/src/haxeon/platform/Window.hx"
	"$haxeon_dir/packages/platform/src/haxeon/platform/WebView.hx"
)

# The app's exports (its web/exports.txt) and the one `haxeon build` adds for every web app.
compiler_args+=(--export=haxeon.platform.BrowserHost.tick)
while read -r symbol; do
	[[ -n $symbol ]] && compiler_args+=("--export=$symbol")
done < "$app_dir/web/exports.txt"


# Current browsers run the standardized try_table encoding; the legacy try/catch
# form is kept for runtimes without it.
if [[ $exception_mode == legacy ]]; then
	compiler_args+=(--wasm-legacy-exceptions)
	echo "showcase-wasm: using legacy Wasm exceptions"
fi
if [[ ${NATIVEKIT_HAXEON_MEMORY_STATS:-0} == 1 ]]; then
	compiler_args+=(--wasm-memory-stats)
fi
if [[ ${NATIVEKIT_HAXEON_WASM_GC_ALLOCATION_COUNT:-0} == 1 ]]; then
	compiler_args+=(--wasm-gc-allocation-count)
fi

if [[ -n ${NATIVEKIT_HAXEON_TIME_FILE:-} ]]; then
	(cd "$haxeon_dir" && /usr/bin/time -f 'wall=%e user=%U sys=%S maxrss_kb=%M' \
		-o "$NATIVEKIT_HAXEON_TIME_FILE" "${compiler[@]}" "${compiler_args[@]}")
else
	(cd "$haxeon_dir" && "${compiler[@]}" "${compiler_args[@]}")
fi

node - "$artifact" <<'NODE'
const fs = require('fs');
const path = process.argv[2];
const module = new WebAssembly.Module(fs.readFileSync(path));
const imports = WebAssembly.Module.imports(module);
const exports = WebAssembly.Module.exports(module).map(value => value.name);
const importsMemory = imports.some(value => value.kind === 'memory' && value.module === 'env' && value.name === 'memory');
if (!exports.includes('main') || (!exports.includes('memory') && !importsMemory))
    throw new Error('Showcase wasm is missing the main export or memory contract');
if (process.env.NATIVEKIT_HAXEON_TARGET === 'wasm-gc' && exports.includes('memory'))
    throw new Error('Wasm GC Showcase unexpectedly exported its imported memory');
if (process.env.NATIVEKIT_HAXEON_MEMORY_STATS === '1') {
  for (const name of ['haxeon.memory.heap_base', 'haxeon.memory.heap_top',
      'haxeon.memory.root_base', 'haxeon.memory.root_top', 'haxeon.memory.root_limit',
      'haxeon.memory.metadata_base', 'haxeon.memory.metadata_top',
      'haxeon.memory.allocation_count', 'haxeon.memory.allocated_bytes', 'haxeon.memory.largest_allocation_bytes',
      'haxeon.memory.collection_count'])
    if (!exports.includes(name)) throw new Error(`Showcase wasm is missing allocator diagnostic ${name}`);
}
if (process.env.NATIVEKIT_HAXEON_WASM_GC_ALLOCATION_COUNT === '1' && !exports.includes('__allocation_count'))
  throw new Error('Showcase wasm is missing the Wasm GC allocation counter');
if (process.env.NATIVEKIT_HAXEON_WASM_GC_ALLOCATION_COUNT !== '1' && exports.includes('__allocation_count'))
  throw new Error('Showcase wasm unexpectedly contains the Wasm GC allocation counter');
console.log(`showcase-wasm: built ${process.env.NATIVEKIT_HAXEON_TARGET || 'wasm32'} artifact ${path} (${imports.length} imports; exports ${exports.join(', ')})`);
NODE
