#!/usr/bin/env bash
set -euo pipefail

root_dir=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root_dir"
source "$root_dir/scripts/lib/env.sh"
out_dir=$haxeon_suite_out # this suite's own directory: every file it writes and reads back goes there
mkdir -p "$out_dir"
source "$root_dir/scripts/lib/haxeon-compiler.sh"
# The programs use Haxe 4 modules (haxe.*, sys.*), which a build enables (ADR 0047).

# The committed C runtime every wasm32 module links must match native/wasm (docs/design/WASM_LINEAR_RUNTIME.md); the check
# says it is skipped without a clang that targets wasm32.
cmake --build "$("$root_dir/scripts/hashlink-path.sh" --build-dir)" --target haxeon-wasm-runtime-check
"$root_dir/scripts/haxeon" dev run --cp tests --cp tests/compiler WasmBackendMain
bash "$root_dir/tests/wasm/test-wasm-shared-memory.sh"
bash "$root_dir/tests/wasm/test-wasm-boundary.sh"
bash "$root_dir/tests/wasm/test-wasm32-gc-reuse.sh"
bash "$root_dir/tests/wasm/test-wasm32-gc-invariants.sh"
bash "$root_dir/tests/wasm/test-wasm-host-output.sh"
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-backend.wasm" --entry=add \
	--root=tests/programs tests/programs/add.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-source-root.wasm" --entry=Main \
	--root=tests/fixtures/source_root tests/fixtures/source_root/Main.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-runtime-source.wasm" --entry=wasm-runtime-source-link \
	--root=tests/programs tests/programs/wasm-runtime-source-link.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-gc-cli-runtime-source.wasm" --entry=wasm-runtime-source-link \
	--root=tests/programs tests/programs/wasm-runtime-source-link.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-typed-std-dependency.wasm" --entry=wasm-typed-std-dependency \
	--root=tests/programs tests/programs/wasm-typed-std-dependency.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-int64-of-int.wasm" --entry=wasm-int64-of-int \
	--root=tests/programs tests/programs/wasm-int64-of-int.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-gc-cli-int64-of-int.wasm" --entry=wasm-int64-of-int \
	--root=tests/programs tests/programs/wasm-int64-of-int.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-float-text.wasm" --entry=wasm-float-text \
	--export=wasm-float-text.stringifyFloat --export=wasm-float-text.fixedFloat --root=tests/programs --root=src \
	tests/programs/wasm-float-text.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-gc-cli-float-text.wasm" --entry=wasm-float-text \
	--root=tests/programs --root=src tests/programs/wasm-float-text.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-std-string-fields.wasm" --entry=wasm-std-string-fields \
	--root=tests/programs tests/programs/wasm-std-string-fields.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-gc-cli-std-string-fields.wasm" --entry=wasm-std-string-fields \
	--root=tests/programs tests/programs/wasm-std-string-fields.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-memory-filesystem.wasm" --entry=wasm-memory-filesystem \
	--root=tests/programs tests/programs/wasm-memory-filesystem.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-gc-cli-memory-filesystem.wasm" --entry=wasm-memory-filesystem \
	--root=tests/programs tests/programs/wasm-memory-filesystem.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-std-fs.wasm" --entry=std-fs \
	--root=tests/programs tests/programs/std-fs.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-gc-cli-std-fs.wasm" --entry=std-fs \
	--root=tests/programs tests/programs/std-fs.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-std-fs-root.wasm" --entry=std-fs-root \
	--root=tests/programs tests/programs/std-fs-root.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-gc-cli-std-fs-root.wasm" --entry=std-fs-root \
	--root=tests/programs tests/programs/std-fs-root.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-std-fs-handle.wasm" --entry=std-fs-handle \
	--root=tests/programs tests/programs/std-fs-handle.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-gc-cli-std-fs-handle.wasm" --entry=std-fs-handle \
	--root=tests/programs tests/programs/std-fs-handle.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-std-fs-watch.wasm" --entry=std-fs-watch \
	--root=tests/programs tests/programs/std-fs-watch.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-gc-cli-std-fs-watch.wasm" --entry=std-fs-watch \
	--root=tests/programs tests/programs/std-fs-watch.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-wire-generic-enum.wasm" --entry=wire-generic-enum \
	--root=tests/programs tests/programs/wire-generic-enum.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-gc-cli-wire-generic-enum.wasm" --entry=wire-generic-enum \
	--root=tests/programs tests/programs/wire-generic-enum.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-dynamic.wasm" --entry=dynamic-equality \
	--root=tests/programs tests/programs/dynamic-equality.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-function-wrapper.wasm" --entry=function-wrapper \
	--root=tests/programs tests/programs/function-wrapper.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-type-test.wasm" --entry=std-is-of-type \
	--root=tests/programs tests/programs/std-is-of-type.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-numeric-promotion.wasm" --entry=numeric-promotion \
	--root=tests/programs tests/programs/numeric-promotion.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-gc-cli-numeric-promotion.wasm" --entry=numeric-promotion \
	--root=tests/programs tests/programs/numeric-promotion.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-array-slice.wasm" --entry=array-slice-index \
	--root=tests/programs tests/programs/array-slice-index.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-array-mutation.wasm" --entry=array-splice \
	--root=tests/programs tests/programs/array-splice.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-array-growth.wasm" --entry=array-growth-wasm \
	--root=tests/programs tests/programs/array-growth-wasm.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-array-iterator.wasm" --entry=array-iterator-wasm \
	--root=tests/programs tests/programs/array-iterator-wasm.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-map-basic.wasm" --entry=map-basic \
	--root=tests/programs tests/programs/map-basic.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-map-int.wasm" --entry=map-int \
	--root=tests/programs tests/programs/map-int.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-map-primitive-types.wasm" --entry=map-primitive-types \
	--root=tests/programs tests/programs/map-primitive-types.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-map-for-in.wasm" --entry=map-for-in \
	--root=tests/programs tests/programs/map-for-in.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-map-key-value-for-in.wasm" --entry=map-key-value-for-in \
	--root=tests/programs tests/programs/map-key-value-for-in.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-map-object.wasm" --entry=map-object \
	--root=tests/programs tests/programs/map-object.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-map-anonymous-enum.wasm" --entry=map-anonymous-enum \
	--root=tests/programs tests/programs/map-anonymous-enum.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-messagepack-enum-map.wasm" --entry=wasm-messagepack-enum-map \
	--root=tests/programs tests/programs/wasm-messagepack-enum-map.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-messagepack-wire.wasm" --entry=wasm-messagepack-wire \
	--root=tests/programs tests/programs/wasm-messagepack-wire.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-gc-cli-messagepack-wire.wasm" --entry=wasm-messagepack-wire \
	--root=tests/programs tests/programs/wasm-messagepack-wire.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-cnative-import.wasm" --entry=wasm-cnative-import \
	--root=tests tests/wasm-cnative-import.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-wasm32-bytes-view.wasm" --entry=wasm32-bytes-view \
	--root=tests/ffi --ffi-interface=tests/ffi/wasm32_bytes_view.hxi tests/ffi/wasm32-bytes-view.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-try-catch.wasm" --entry=try-catch \
	--root=tests/programs tests/programs/try-catch.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-try-nested.wasm" --entry=try-nested \
	--root=tests/programs tests/programs/try-nested.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-try-bounds.wasm" --entry=try-array-bounds \
	--root=tests/programs tests/programs/try-array-bounds.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-hxi-retained.wasm" --entry=wasm-hxi-retained \
	--root=tests --ffi-interface=tests/ffi/retained_struct.hxi tests/wasm-hxi-retained.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-hxi-retained-imported.wasm" --entry=wasm-hxi-retained \
	--wasm-import-memory --root=tests --ffi-interface=tests/ffi/retained_struct.hxi tests/wasm-hxi-retained.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-hxi-value-records.wasm" --entry=wasm32-value-records \
	--root=tests/ffi --ffi-interface=tests/ffi/wasm32_value_records.hxi tests/ffi/wasm32-value-records.hx
for target in wasm32 wasm-gc; do
	haxeon_compile_async \
		--target=$target --output="$out_dir/wasm-cli-host-services-$target.wasm" --entry=wasm-host-services \
		--root=tests/programs tests/programs/wasm-host-services.hx
	haxeon_compile_async \
		--target=$target --output="$out_dir/wasm-cli-host-streams-$target.wasm" --entry=wasm-host-services \
		--wasm-import-memory --root=tests/programs tests/programs/wasm-host-services.hx
	haxeon_compile_async \
		--target=$target --output="$out_dir/wasm-cli-uncaught-$target.wasm" --entry=wasm-uncaught \
		--export=wasm-uncaught.throwException --export=wasm-uncaught.throwString --export=wasm-uncaught.throwInt \
		--root=tests/programs tests/programs/wasm-uncaught.hx
	haxeon_compile_async \
		--target=$target --output="$out_dir/wasm-cli-uncaught-stacks-$target.wasm" --entry=wasm-uncaught --wasm-host-stacks \
		--export=wasm-uncaught.throwException --export=wasm-uncaught.throwString --export=wasm-uncaught.throwInt \
		--root=tests/programs tests/programs/wasm-uncaught.hx
	for inline in 0 1; do
		haxeon_compile_async $( ((inline)) || echo --no-inline ) \
			--target=$target --output="$out_dir/wasm-cli-host-callbacks-inline-$inline-$target.wasm" --entry=wasm-callbacks \
			--root=tests/ffi --ffi-interface=tests/ffi/wasm_callbacks.hxi tests/ffi/wasm-callbacks.hx
	done
done
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-cli-gc-hxi-value-records.wasm" --entry=wasm32-value-records \
	--root=tests/ffi --ffi-interface=tests/ffi/wasm32_value_records.hxi tests/ffi/wasm32-value-records.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-cli-gc-objects.wasm" --entry=wasm-gc-objects \
	--root=tests/programs tests/programs/wasm-gc-objects.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-cli-gc-arrays.wasm" --entry=wasm-gc-arrays \
	--root=tests/programs tests/programs/wasm-gc-arrays.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-cli-gc-enums.wasm" --entry=wasm-gc-enums \
	--root=tests/programs tests/programs/wasm-gc-enums.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-cli-gc-closures.wasm" --entry=wasm-gc-closures \
	--root=tests/programs tests/programs/wasm-gc-closures.hx
for target in wasm32 wasm-gc; do
	haxeon_compile_async \
		--target="$target" --output="$out_dir/wasm-cli-object-map-$target.wasm" --entry=wasm-object-map \
		--root=tests/programs tests/programs/wasm-object-map.hx
done
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-cli-gc-dynamic.wasm" --entry=wasm-gc-dynamic \
	--root=tests/programs tests/programs/wasm-gc-dynamic.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-cli-gc-unconstructed-owned.wasm" --entry=Main \
	--root=tests/fixtures/wasm-gc-unconstructed-owned \
	--ffi-interface=tests/fixtures/wasm-gc-unconstructed-owned/unconstructed_owned.hxi \
	tests/fixtures/wasm-gc-unconstructed-owned/Main.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-cli-gc-exceptions.wasm" --entry=wasm-gc-exceptions \
	--root=tests/programs tests/programs/wasm-gc-exceptions.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-cli-gc-strings.wasm" --entry=wasm-gc-strings \
	--root=tests/programs tests/programs/wasm-gc-strings.hx
haxeon_compile_async \
	--target=wasm32 --output="$out_dir/wasm-cli-string-split.wasm" --entry=wasm-string-split \
	--root=tests/programs tests/programs/wasm-string-split.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-cli-gc-bytes.wasm" --entry=wasm-gc-bytes \
	--root=tests/programs tests/programs/wasm-gc-bytes.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-cli-gc-ffi-bytes.wasm" --entry=wasm-gc-ffi-bytes \
	--root=tests/ffi --ffi-interface=tests/ffi/gc_bytes.hxi tests/ffi/wasm-gc-ffi-bytes.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-cli-gc-ffi-short-struct.wasm" --entry=wasm-gc-ffi-short-struct \
	--root=tests/ffi --ffi-interface=tests/ffi/gc_bytes.hxi tests/ffi/wasm-gc-ffi-short-struct.hx
for target in wasm32 wasm-gc; do
	haxeon_compile_async --target="$target" --output="$out_dir/wasm-utf8-result-$target.wasm" \
		--entry=wasm-utf8-result --root=tests/ffi --ffi-interface=tests/ffi/utf8_result.hxi tests/ffi/wasm-utf8-result.hx
done
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-cli-gc-ffi-borrowed-array.wasm" --entry=wasm-gc-ffi-borrowed-array \
	--root=tests/ffi --ffi-interface=tests/ffi/gc_bytes.hxi tests/ffi/wasm-gc-ffi-borrowed-array.hx
haxeon_compile_async \
	--target=wasm-gc --output="$out_dir/wasm-cli-gc-ffi-nested-array.wasm" --entry=wasm-gc-ffi-nested-array \
	--root=tests/ffi --ffi-interface=tests/ffi/gc_nested.hxi tests/ffi/wasm-gc-ffi-nested-array.hx
haxeon_compile_async \
	--target=wasm-gc --wasm-import-memory --output="$out_dir/wasm-cli-arena.wasm" --entry=wasm-arena \
	--root=tests/programs tests/programs/wasm-arena.hx
haxeon_compile_wait
(cd "$root_dir" && node tests/runtime/wasm-arena-host.js "$out_dir/wasm-cli-arena.wasm")

node - "$root_dir" "$out_dir" <<'JS'
const fs = require("fs");
const root = process.argv[2], out = process.argv[3];
// The shipped host's scalar runtime services (haxeon-host.js), which every case is given.
const scalarHost = (() => {
  const vm = require("vm"), context = vm.createContext({WebAssembly, TextDecoder, TextEncoder, Uint8Array, performance});
  vm.runInContext(fs.readFileSync(`${root}/stdlib/runtime/wasm/haxeon-host.js`, "utf8")
    + "\nglobalThis.host = HaxeonWasmHost;", context);
  return context.host;
})();
const cases = [
  ["wasm-utf8-result-wasm32.wasm", 42],
  ["wasm-utf8-result-wasm-gc.wasm", 42],
  ["wasm-backend-test.wasm", 42],
  ["wasm-gc-raw-pointer.wasm", 42],
  ["wasm-backend-branch.wasm", 42],
  ["wasm-backend-loop.wasm", 6],
  ["wasm-backend-object.wasm", 42],
  ["wasm-backend-array.wasm", 42],
  ["wasm-backend-float-array.wasm", 42],
  ["wasm-backend-array-ops.wasm", 42],
  ["wasm-backend-array-mutation.wasm", 42],
  ["wasm-backend-string.wasm", 6],
  ["wasm-backend-string-ops.wasm", 42],
  ["wasm-backend-std-string.wasm", 42],
  ["wasm-backend-std-string-i64.wasm", 42],
	["wasm-cli-std-string-fields.wasm", 42],
	["wasm-gc-cli-std-string-fields.wasm", 42],
	["wasm-cli-memory-filesystem.wasm", 42],
	["wasm-gc-cli-memory-filesystem.wasm", 42],
	["wasm-cli-std-fs.wasm", 42],
	["wasm-gc-cli-std-fs.wasm", 42],
	["wasm-cli-std-fs-root.wasm", 42],
	["wasm-gc-cli-std-fs-root.wasm", 42],
	["wasm-cli-std-fs-handle.wasm", 42],
	["wasm-gc-cli-std-fs-handle.wasm", 42],
	["wasm-cli-std-fs-watch.wasm", 42],
	["wasm-gc-cli-std-fs-watch.wasm", 42],
	["wasm-cli-wire-generic-enum.wasm", 42],
	["wasm-gc-cli-wire-generic-enum.wasm", 42],
  ["wasm-backend-method.wasm", 42],
  ["wasm-backend-global.wasm", 42],
  ["wasm-backend-float-global.wasm", 42],
  ["wasm-backend-enum.wasm", 42],
  ["wasm-backend-float-enum.wasm", 42],
  ["wasm-backend-inherited-field.wasm", 42],
  ["wasm-backend-large-array.wasm", 20000],
  ["wasm-cli-backend.wasm", 42],
  ["wasm-cli-source-root.wasm", 42],
  ["wasm-cli-runtime-source.wasm", 42],
  ["wasm-gc-cli-runtime-source.wasm", 42],
  ["wasm-cli-typed-std-dependency.wasm", 42],
  ["wasm-cli-int64-of-int.wasm", 42],
  ["wasm-gc-cli-int64-of-int.wasm", 42],
  ["wasm-cli-float-text.wasm", 42],
  ["wasm-gc-cli-float-text.wasm", 42],
  ["wasm-cli-dynamic.wasm", 42],
  ["wasm-cli-function-wrapper.wasm", 42],
  ["wasm-cli-type-test.wasm", 42],
  ["wasm-cli-numeric-promotion.wasm", 42],
  ["wasm-gc-cli-numeric-promotion.wasm", 42],
  ["wasm-cli-array-slice.wasm", 42],
  ["wasm-cli-array-mutation.wasm", 42],
  ["wasm-cli-array-growth.wasm", 42],
  ["wasm-cli-array-iterator.wasm", 42],
  ["wasm-cli-map-basic.wasm", 42],
  ["wasm-cli-map-int.wasm", 42],
  ["wasm-cli-map-primitive-types.wasm", 42],
	["wasm-cli-map-for-in.wasm", 52],
	["wasm-cli-map-key-value-for-in.wasm", 42],
	["wasm-cli-map-object.wasm", 42],
	["wasm-cli-map-anonymous-enum.wasm", 42],
	["wasm-cli-messagepack-enum-map.wasm", 42],
	["wasm-cli-messagepack-wire.wasm", 42],
	["wasm-gc-cli-messagepack-wire.wasm", 42],
	["wasm-cli-cnative-import.wasm", 42],
	["wasm-cli-wasm32-bytes-view.wasm", 42],
	["wasm-cli-hxi-retained.wasm", 42],
	["wasm-cli-hxi-retained-imported.wasm", 42],
	["wasm-cli-hxi-value-records.wasm", 42],
	["wasm-cli-gc-hxi-value-records.wasm", 42],
	["wasm-cli-host-services-wasm32.wasm", 42],
	["wasm-cli-host-services-wasm-gc.wasm", 42],
	["wasm-cli-host-callbacks-inline-0-wasm32.wasm", 42],
	["wasm-cli-host-callbacks-inline-1-wasm32.wasm", 42],
	["wasm-cli-host-callbacks-inline-0-wasm-gc.wasm", 42],
	["wasm-cli-host-callbacks-inline-1-wasm-gc.wasm", 42],
	["wasm-cli-try-catch.wasm", 42],
	["wasm-cli-try-nested.wasm", 42],
	["wasm-cli-try-bounds.wasm", 42],
  ["wasm-backend-closure.wasm", 42],
  ["wasm-backend-instance-closure.wasm", 42],
  ["wasm-backend-virtual.wasm", 42],
	["wasm-gc-model.wasm", 42],
	["wasm-gc-type-plan.wasm", 42],
	["wasm-gc-objects.wasm", 42],
	["wasm-cli-gc-objects.wasm", 42],
	["wasm-gc-arrays.wasm", 42],
	["wasm-cli-gc-arrays.wasm", 42],
	["wasm-gc-enums.wasm", 42],
	["wasm-cli-gc-enums.wasm", 42],
	["wasm-gc-closures.wasm", 42],
	["wasm-cli-gc-closures.wasm", 42],
	["wasm-cli-object-map-wasm32.wasm", 42],
	["wasm-cli-object-map-wasm-gc.wasm", 42],
	["wasm-gc-dynamic.wasm", 42],
	["wasm-cli-gc-dynamic.wasm", 42],
	["wasm-gc-native-pointer-reflect.wasm", 42],
	// A dynamic call keeps only constructed classes' methods: the module must import no native destroy function (no imports at all).
	["wasm-cli-gc-unconstructed-owned.wasm", 42],
	["wasm-gc-exceptions.wasm", 42],
	["wasm-cli-gc-exceptions.wasm", 42],
	["wasm-gc-strings.wasm", 42],
	["wasm-cli-gc-strings.wasm", 42],
	["wasm-cli-string-split.wasm", 42],
	["wasm-cli-gc-bytes.wasm", 42],
	["wasm-cli-gc-ffi-bytes.wasm", 42],
	["wasm-cli-gc-ffi-short-struct.wasm", 42],
	["wasm-cli-gc-ffi-borrowed-array.wasm", 42],
	["wasm-cli-gc-ffi-nested-array.wasm", 42]
];
(async () => {
  for (const [relative, expected] of cases) {
    const bytes = fs.readFileSync(`${out}/${relative}`);
    const importedMemory = relative.endsWith("hxi-retained-imported.wasm");
    const memory = importedMemory ? new WebAssembly.Memory({initial: 3}) : null;
    let moduleInstance = null;
	let ownedBytesReleased = false;
	let ownedPointerReleases = [];
	let byteViewCalls = 0;
    let shortStructImportCalled = false;
    let hostServicesCheck = null;
    const imports = {};
    if (relative.endsWith("wasm-gc-raw-pointer.wasm"))
      imports.fixture = {inspect_raw_pointer: pointer => pointer};
    if (relative.includes("wasm-utf8-result-")) {
      let pointer = 0;
      const bytes = new TextEncoder().encode("é🙂\0");
      const write = () => { pointer = moduleInstance.exports.memory.buffer.byteLength - 256; new Uint8Array(moduleInstance.exports.memory.buffer, pointer, bytes.length).set(bytes); return pointer; };
      imports.utf8_result = {borrowed_text: write, optional_text: enabled => enabled ? write() : 0,
        overwrite_text: () => new Uint8Array(moduleInstance.exports.memory.buffer, pointer, bytes.length).fill(120),
        byte_length: text => new Uint8Array(moduleInstance.exports.memory.buffer).indexOf(0, text) - text};
    }
    if (relative.endsWith("cnative-import.wasm"))
      imports.fixture = {fixture_add: (left, right) => left + right};
    if (relative.endsWith("wasm32-bytes-view.wasm")) {
      imports.wasm32_bytes_view = {inspect_bytes: (pointer, length) => {
        byteViewCalls++;
        const expected = [115, 108, 105, 99, 101];
        const actual = new Uint8Array(moduleInstance.exports.memory.buffer, pointer, length);
        return length === expected.length && expected.every((value, index) => actual[index] === value) ? 42 : 0;
      }};
    }
    // The host provides text, date, and monotonic clock services on both backends.
    if (relative.includes("wasm-cli-host-services-")) {
      const unexpected = WebAssembly.Module.imports(new WebAssembly.Module(bytes)).filter(entry => entry.module !== "haxeon_host"
        && !(entry.module === "haxeon_runtime" && entry.name === "__sys_monotonic_time")
        && !(entry.module === "std" && entry.name === "sys_time"));
      if (unexpected.length !== 0)
        throw new Error(`${relative}: unexpected imports ${unexpected.map(entry => entry.module + "." + entry.name).join(", ")}`);
      let printed = "", errors = "", flushes = [];
      // Output bytes may split a character between two writes.
      const decoders = [new TextDecoder(), new TextDecoder()];
      const hostArguments = ["--page=controls", "λ 雪"];
      imports.haxeon_runtime = {__sys_monotonic_time: () => performance.now() / 1000};
      // std.time.Clock reads the wall clock, as haxeon-host.js gives it.
      imports.std = {sys_time: () => Date.now() / 1000};
      imports.haxeon_host = {
        print: pointer => {
          const bytes = new Uint8Array(moduleInstance.exports.memory.buffer);
          let end = pointer;
          while (bytes[end] !== 0) end++;
          printed += new TextDecoder().decode(bytes.subarray(pointer, end));
        },
        write_bytes: (pointer, length, error) => {
          const bytes = new Uint8Array(moduleInstance.exports.memory.buffer, pointer, length);
          const text = decoders[error].decode(bytes, {stream: true});
          if (error) errors += text; else printed += text;
        },
        flush_output: error => flushes.push(error),
        // The arguments as NUL-terminated UTF-8 at the end of memory, which this program's heap does not reach.
        argument_count: () => hostArguments.length,
        argument: index => {
          const buffer = moduleInstance.exports.memory.buffer;
          let pointer = buffer.byteLength - 256;
          for (let i = 0; i < index; i++) pointer += new TextEncoder().encode(hostArguments[i]).length + 1;
          const bytes = new TextEncoder().encode(hostArguments[index] + "\0");
          new Uint8Array(buffer, pointer, bytes.length).set(bytes);
          return pointer;
        }
      };
      hostServicesCheck = () => {
        if (printed !== "wasm-host-services.hx:7: host trace\nhost println\nstdout λ" || errors !== "stderr 雪" || JSON.stringify(flushes) !== "[0,1]")
          throw new Error(`${relative}: host printed ${JSON.stringify(printed)}`);
      };
    }
    // The host calls callbacks through the exported entry named at creation, with the closure id first.
    if (relative.includes("wasm-cli-host-callbacks-")) {
      const callbacks = new Map();
      let nextCallback = 1;
      const cString = pointer => {
        const bytes = new Uint8Array(moduleInstance.exports.memory.buffer);
        let end = pointer;
        while (bytes[end] !== 0) end++;
        return new TextDecoder().decode(bytes.subarray(pointer, end));
      };
      const callEntry = (index, ...args) => {
        const entry = callbacks.get(index);
        if (!entry) throw new Error(`${relative}: call to closed callback ${index}`);
        return moduleInstance.exports[entry.entry](entry.id, ...args);
      };
      imports.haxeon_host = {
        callback_create: (entry, signature, id) => {
          const index = nextCallback++;
          callbacks.set(index, {entry: cString(entry), signature: cString(signature), id});
          return index;
        },
        callback_close: index => callbacks.delete(index)
      };
      imports.wasm_callbacks = {
        apply_combine: (callback, value) => {
          if (callbacks.get(callback).signature !== "iidi")
            throw new Error(`${relative}: combine callback signature ${callbacks.get(callback).signature}`);
          return callEntry(callback, value, 5.0, 0);
        },
        // The record result comes back through the leading pointer, which the callback writes too.
        apply_measure: (result, callback, limits) => {
          if (callbacks.get(callback).signature !== "viiii")
            throw new Error(`${relative}: measure callback signature ${callbacks.get(callback).signature}`);
          return callEntry(callback, result, 5, limits, 0);
        }
      };
      hostServicesCheck = () => {
        if (callbacks.size !== 0)
          throw new Error(`${relative}: ${callbacks.size} callbacks were not closed`);
      };
    }
    // Both backends call these records through the same Wasm32 C ABI.
    if (relative.endsWith("wasm-cli-hxi-value-records.wasm") || relative.endsWith("wasm-cli-gc-hxi-value-records.wasm"))
      imports.wasm32_value_records = {
        read_point: pointer => {
          if (pointer % 4 !== 0)
            throw new Error("const fixed-layout pointer is not four-byte aligned");
          const view = new DataView(moduleInstance.exports.memory.buffer);
          return view.getInt32(pointer, true) + view.getInt32(pointer + 4, true);
        },
        write_point: pointer => {
          const view = new DataView(moduleInstance.exports.memory.buffer);
          if (view.getInt32(pointer, true) !== 0 || view.getInt32(pointer + 4, true) !== 0)
            throw new Error("linear @out aggregate was not zero-initialized");
          view.setInt32(pointer, 17, true);
          view.setInt32(pointer + 4, 25, true);
        },
        update_point: pointer => {
          const view = new DataView(moduleInstance.exports.memory.buffer);
          view.setInt32(pointer, view.getInt32(pointer, true) + 1, true);
          view.setInt32(pointer + 4, view.getInt32(pointer + 4, true) + 2, true);
        },
        sum_point: pointer => {
          const view = new DataView(moduleInstance.exports.memory.buffer);
          return view.getInt32(pointer, true) + view.getInt32(pointer + 4, true);
        },
        // Record results other than a single scalar are written through a leading result pointer.
        make_point: (pointer, seed) => {
          const view = new DataView(moduleInstance.exports.memory.buffer);
          view.setInt32(pointer, seed, true);
          view.setInt32(pointer + 4, seed + 2, true);
        },
        sum_gapped: pointer => {
          const view = new DataView(moduleInstance.exports.memory.buffer);
          const bytes = new Uint8Array(moduleInstance.exports.memory.buffer, pointer, 12);
          for (let index = 1; index < 8; index++)
            if (bytes[index] !== 0)
              return 0;
          return view.getInt8(pointer) + view.getInt32(pointer + 8, true);
        },
        make_gapped: (pointer, seed) => {
          const view = new DataView(moduleInstance.exports.memory.buffer);
          new Uint8Array(moduleInstance.exports.memory.buffer, pointer, 12).fill(0);
          view.setInt8(pointer, 3);
          view.setInt32(pointer + 8, seed, true);
        },
        next_id: value => {
          if (typeof value !== "bigint")
            throw new Error("a single-u64 record must travel as an i64");
          return value + 1n;
        },
        half: value => {
          if (typeof value !== "number")
            throw new Error("a single-f64 record must travel as an f64");
          return value / 2;
        },
        scale_f32: (value, factor) => {
          if (value === 0.1 || value !== Math.fround(0.1) || factor !== 4)
            throw new Error("C float arguments must travel as f32");
          return value * factor;
        }
      };

    // Math.floor, Math.ceil and Math.round are Wasm instructions on both backends, not host imports.
    if (relative.endsWith("numeric-promotion.wasm")) {
      const imported = WebAssembly.Module.imports(new WebAssembly.Module(bytes));
      if (imported.length !== 0)
        throw new Error(`${relative}: unexpected imports ${imported.map(entry => entry.module + "." + entry.name).join(", ")}`);
    }
    if (relative.endsWith("wasm-cli-gc-ffi-bytes.wasm"))
      imports.gc_bytes = {
        inspect_bytes: (pointer, length) => {
          const expected = [103, 99, 32, 98, 121, 116, 101, 115];
          const actual = new Uint8Array(moduleInstance.exports.memory.buffer, pointer, length);
          if (length === expected.length && expected.every((value, index) => actual[index] === value))
            return 42;
          return length === 70000 && actual[0] === 0 && actual[1] === 1 && actual[255] === 255 && actual[256] === 0 && actual[69999] === 111 ? 42 : 0;
        },
        mutate_bytes: (pointer, length) => {
          const actual = new Uint8Array(moduleInstance.exports.memory.buffer, pointer, length);
          if (length !== 8)
            return 0;
          actual[0] = 84;
          actual[7] = 33;
          return 17;
        },
        store_values: (valuePointer, countPointer) => {
          if (valuePointer % 8 !== 0 || countPointer % 8 !== 0)
            throw new Error("scalar output scratch slots are not eight-byte aligned");
          const view = new DataView(moduleInstance.exports.memory.buffer);
          if (view.getUint32(valuePointer, true) !== 0 || view.getUint32(countPointer, true) !== 0)
            throw new Error("scalar @out scratch slots were not zero-initialized");
          view.setUint32(valuePointer, 11, true);
          view.setUint32(countPointer, 0x12345678, true);
        },
        modify_i32: pointer => {
          const view = new DataView(moduleInstance.exports.memory.buffer);
          view.setInt32(pointer, view.getInt32(pointer, true) + 5, true);
          return 9;
        },
        store_point: pointer => {
          if (pointer % 8 !== 0)
            throw new Error("eight-byte-aligned aggregate scratch slot is not eight-byte aligned");
          const view = new DataView(moduleInstance.exports.memory.buffer);
          if (view.getInt32(pointer, true) !== 0 || view.getInt32(pointer + 4, true) !== 0
              || view.getUint32(pointer + 8, true) !== 0 || view.getUint32(pointer + 12, true) !== 0)
            throw new Error("aggregate @out scratch slot was not zero-initialized");
          view.setInt32(pointer, 17, true);
          view.setInt32(pointer + 4, 25, true);
        },
        shift_point: pointer => {
          const view = new DataView(moduleInstance.exports.memory.buffer);
          view.setInt32(pointer, view.getInt32(pointer, true) + 1, true);
          view.setInt32(pointer + 4, view.getInt32(pointer + 4, true) + 2, true);
        },
        optional_points: (read, written) => {
          const view = new DataView(moduleInstance.exports.memory.buffer);
          const sum = read === 0 ? 0 : view.getInt32(read, true) + view.getInt32(read + 4, true);
          if (read !== 0) view.setInt32(read, -1, true);
          if (written !== 0) view.setInt32(written, 7, true);
          return sum + (written === 0 ? 0 : 100);
        },
        read_point: pointer => {
          if (pointer % 4 !== 0)
            throw new Error("fixed pointer input scratch slot is not four-byte aligned");
          const view = new DataView(moduleInstance.exports.memory.buffer);
          return view.getInt32(pointer, true) + view.getInt32(pointer + 4, true);
        },
        sum_point: pointer => {
          if (pointer % 4 !== 0)
            throw new Error("by-value aggregate scratch slot is not four-byte aligned");
          const view = new DataView(moduleInstance.exports.memory.buffer);
          return view.getInt32(pointer, true) + view.getInt32(pointer + 4, true);
        },
        // A record result is written through the leading result pointer, as clang's Wasm32 C ABI returns it.
        make_point: (pointer, seed) => {
          if (pointer % 4 !== 0)
            throw new Error("record result pointer is not four-byte aligned");
          const view = new DataView(moduleInstance.exports.memory.buffer);
          view.setInt32(pointer, seed, true);
          view.setInt32(pointer + 4, seed + 2, true);
        },
        borrowed_context: () => 0x1234,
        owned_context: () => 0x5678,
        nullable_owned_context: value => value === 0 ? 0 : 0x2345,
        inspect_context: pointer => [0x1234, 0x5678, 0x2345, 0x3456].includes(pointer) ? 42 : 0,
        store_context: pointer => {
          if (pointer % 4 !== 0)
            throw new Error("opaque pointer output slot is not four-byte aligned");
          new DataView(moduleInstance.exports.memory.buffer).setUint32(pointer, 0x1234, true);
        },
        store_null_context: pointer => {
          new DataView(moduleInstance.exports.memory.buffer).setUint32(pointer, 0, true);
        },
        store_owned_context: pointer => {
          new DataView(moduleInstance.exports.memory.buffer).setUint32(pointer, 0x3456, true);
        },
        store_null_owned_context: pointer => {
          new DataView(moduleInstance.exports.memory.buffer).setUint32(pointer, 0, true);
        },
        release_context: pointer => {
          if (![0x5678, 0x2345, 0x3456].includes(pointer))
            throw new Error("owned opaque pointer released the wrong native handle");
          ownedPointerReleases.push(pointer);
        },
        read_bytes: (seed, pointer, sizePointer) => {
          const memory = moduleInstance.exports.memory;
          const view = new DataView(memory.buffer);
          if (pointer === 0) {
            view.setUint32(sizePointer, 8, true);
            return 0;
          }
          if (seed !== 7 || view.getUint32(sizePointer, true) < 5)
            return 0;
          new Uint8Array(memory.buffer, pointer, 5).set([104, 101, 108, 108, 111]);
          view.setUint32(sizePointer, 5, true);
          return 9;
        },
        fetch_bytes: () => {
          const pointer = 128;
          new Uint8Array(moduleInstance.exports.memory.buffer, pointer, 8).set([70, 70, 73, 32, 98, 121, 116, 33]);
          return pointer;
        },
        fetch_size: () => 8,
        optional_bytes: () => 0,
        optional_size: () => { throw new Error("nullable native pointer must skip its length import"); },
        fetch_owned_bytes: () => {
          const pointer = 192;
          new Uint8Array(moduleInstance.exports.memory.buffer, pointer, 4).set([79, 87, 78, 33]);
          return pointer;
        },
        owned_size: () => 4,
        release_bytes: pointer => {
          if (pointer !== 192)
            throw new Error("owned byte result released the wrong pointer");
          ownedBytesReleased = true;
          new Uint8Array(moduleInstance.exports.memory.buffer, pointer, 4).fill(0);
        }
      };
    if (relative.endsWith("wasm-cli-gc-ffi-short-struct.wasm"))
      imports.gc_bytes = {shift_point: () => { shortStructImportCalled = true; }};
    if (relative.endsWith("wasm-cli-gc-ffi-borrowed-array.wasm")) {
      const view = () => new DataView(moduleInstance.exports.memory.buffer);
      imports.gc_bytes = {
        // Writes through a non-const record pointer, which the caller must see.
        fill_point: pointer => {
          view().setInt32(pointer, 7, true);
          view().setInt32(pointer + 4, 9, true);
        },
        // Follows the record's borrowed array to the second point's y.
        second_y: pointer => view().getUint32(pointer + 4, true) === 2 ? view().getInt32(view().getUint32(pointer, true) + 12, true) : -1
      };
    }
    if (relative.endsWith("wasm-cli-gc-ffi-nested-array.wasm")) {
      const view = () => new DataView(moduleInstance.exports.memory.buffer);
      imports.gc_nested = {
        // Sums every byte reachable from an array of lists of blobs; -1 when a pointer is not a real address.
        sum_blobs: (lists, count) => {
          const memory = view();
          let sum = 0;
          for (let list = 0; list < count; list++) {
            const blobs = memory.getUint32(lists + list * 8, true), blobCount = memory.getUint32(lists + list * 8 + 4, true);
            if (blobs + blobCount * 8 > memory.byteLength)
              return -1;
            for (let blob = 0; blob < blobCount; blob++) {
              const data = memory.getUint32(blobs + blob * 8, true), size = memory.getUint32(blobs + blob * 8 + 4, true);
              if (data + size > memory.byteLength)
                return -1;
              for (let offset = 0; offset < size; offset++)
                sum += memory.getUint8(data + offset);
            }
          }
          return sum;
        }
      };
    }
    if (relative.includes("hxi-retained")) {
      const retainedMemory = () => memory == null ? moduleInstance.exports.memory : memory;
      const validOptions = pointer => {
        const buffer = retainedMemory().buffer;
        const view = new DataView(buffer);
        const bytes = new Uint8Array(buffer);
        const text = address => {
          if (address === 0)
            return null;
          let end = address;
          while (bytes[end] !== 0)
            end++;
          return new TextDecoder().decode(bytes.subarray(address, end));
        };
        const points = view.getUint32(pointer, true);
        const pointCount = view.getUint32(pointer + 4, true);
        const paths = view.getUint32(pointer + 8, true);
        const pathCount = view.getUint32(pointer + 12, true);
        const data = view.getUint32(pointer + 16, true);
        const size = view.getUint32(pointer + 20, true);
        return pointCount === 2
          && points !== 0
          && view.getInt32(points, true) === 10
          && view.getInt32(points + 4, true) === 11
          && view.getInt32(points + 8, true) === 20
          && view.getInt32(points + 12, true) === 21
          && pathCount === 2
          && paths !== 0
          && text(view.getUint32(paths, true)) === "alpha"
          && text(view.getUint32(paths + 4, true)) === "βeta"
          && size === 7
          && data !== 0
          && new TextDecoder().decode(bytes.subarray(data, data + size)) === "payload";
      };
      imports.retained = {
        retained_check: pointer => {
          const view = new DataView(retainedMemory().buffer);
          return view.getInt32(pointer, true) + view.getInt32(pointer + 4, true);
        },
        retained_check_label: pointer => {
          const buffer = retainedMemory().buffer;
          const view = new DataView(buffer);
          const bytes = new Uint8Array(buffer);
          const address = view.getUint32(pointer, true);
          let end = address;
          while (bytes[end] !== 0)
            end++;
          return new TextDecoder().decode(bytes.subarray(address, end)) === "retained-42" ? 42 : 0;
        },
        retained_check_options: pointer => validOptions(pointer) ? 42 : 0,
        retained_check_paths: (paths, count) => {
          const buffer = retainedMemory().buffer;
          const view = new DataView(buffer);
          const bytes = new Uint8Array(buffer);
          const text = address => {
            if (address === 0)
              return null;
            let end = address;
            while (bytes[end] !== 0)
              end++;
            return new TextDecoder().decode(bytes.subarray(address, end));
          };
          return count === 2
            && text(view.getUint32(paths, true)) === "alpha"
            && text(view.getUint32(paths + 4, true)) === "βeta" ? 42 : 0;
        },
        retained_check_container: (pointer, extracted) => {
          const view = new DataView(retainedMemory().buffer);
          const options = view.getUint32(pointer + 24, true);
          const count = view.getUint32(pointer + 28, true);
          return count === 1 && options !== 0 && validOptions(pointer) && validOptions(options) && validOptions(extracted) ? 42 : 0;
        }
      };
    }
    if (importedMemory)
      imports.env = {memory};
    if (relative.includes("gc-") || relative.endsWith("utf8-result-wasm-gc.wasm")) {
      const compiled = new WebAssembly.Module(bytes);
      const ffiBytes = relative.endsWith("wasm-cli-gc-ffi-bytes.wasm");
      const utf8Results = relative.endsWith("utf8-result-wasm-gc.wasm");
      const shortStruct = relative.endsWith("wasm-cli-gc-ffi-short-struct.wasm");
      const borrowedArray = relative.endsWith("wasm-cli-gc-ffi-borrowed-array.wasm");
      const nestedArray = relative.endsWith("wasm-cli-gc-ffi-nested-array.wasm");
      const rawPointer = relative.endsWith("wasm-gc-raw-pointer.wasm");
      // The value-record fixture's natives need the scratch bridge, so it has memory and imports of its own.
      const valueRecords = relative.endsWith("wasm-cli-gc-hxi-value-records.wasm");
      const hasMemory = WebAssembly.Module.exports(compiled).some(entry => entry.name === "memory");
      // The runtime's scalar services (math, the clock) are the host's in any program; anything else must be the case's own.
      const scalar = scalarHost.scalarRuntime();
      const foreignImports = WebAssembly.Module.imports(compiled)
        .filter(entry => !(entry.module === "haxeon_runtime" && entry.name in scalar));
      if ((!ffiBytes && !shortStruct && !valueRecords && !utf8Results && !borrowedArray && !nestedArray && !rawPointer && foreignImports.length !== 0)
          || (rawPointer && WebAssembly.Module.imports(compiled).length !== 1)
          || (!ffiBytes && !shortStruct && !valueRecords && !utf8Results && !borrowedArray && !nestedArray && hasMemory)
          || (utf8Results && (!hasMemory || WebAssembly.Module.imports(compiled).length !== 4))
          || (borrowedArray && (WebAssembly.Module.imports(compiled).length !== 2 || !hasMemory))
          || (nestedArray && (WebAssembly.Module.imports(compiled).length !== 1 || !hasMemory))
          || (valueRecords && !hasMemory)
          || (ffiBytes && (WebAssembly.Module.imports(compiled).length !== 27 || !hasMemory))
          || (shortStruct && (WebAssembly.Module.imports(compiled).length !== 1 || !hasMemory))
          || WebAssembly.Module.customSections(compiled, "haxeon.gc.roots").length !== 0)
        throw new Error(`${relative}: Wasm GC object module has unexpected imports, linear memory or custom root metadata (imports: ${WebAssembly.Module.imports(compiled).map(entry => entry.module + "." + entry.name).join(", ") || "none"}, memory: ${hasMemory})`);
      imports.haxeon_runtime = Object.assign(scalarHost.scalarRuntime(), imports.haxeon_runtime || {});
      moduleInstance = new WebAssembly.Instance(compiled, imports);
    } else {
      // Every guest gets the runtime's scalar services as the shipped host gives them, beside a case's own imports.
      imports.haxeon_runtime = Object.assign(scalarHost.scalarRuntime(), imports.haxeon_runtime || {});
      moduleInstance = (await WebAssembly.instantiate(bytes, imports)).instance;
    }
    const instance = moduleInstance;
    if (relative.includes("closure") && !(instance.exports.table instanceof WebAssembly.Table))
      throw new Error(`${relative}: stable Wasm function table was not exported`);
    if (relative.endsWith("wasm-cli-gc-ffi-short-struct.wasm")) {
      let trapped = false;
      try {
        instance.exports.main();
      } catch (error) {
        trapped = error instanceof WebAssembly.RuntimeError;
      }
      if (!trapped || shortStructImportCalled)
        throw new Error("wrong-sized fixed-layout structure reached the native import instead of trapping");
      continue;
    }
    const value = relative.endsWith("wasm-gc-raw-pointer.wasm") ? instance.exports.main(42) : instance.exports.main();
    if (value !== expected)
      throw new Error(`${relative}: expected ${expected}, got ${value}`);
    if (hostServicesCheck)
      hostServicesCheck();
    if (relative.endsWith("wasm32-bytes-view.wasm") && byteViewCalls !== 2)
      throw new Error(`expected both direct and generated byte-slice calls, got ${byteViewCalls}`);
    if (relative.endsWith("wasm-cli-gc-ffi-bytes.wasm") && !ownedBytesReleased)
      throw new Error("owned byte result was not released after copying");
    if (relative.endsWith("wasm-cli-gc-ffi-bytes.wasm")
        && (ownedPointerReleases.length !== 3
          || ![0x2345, 0x3456, 0x5678].every(pointer => ownedPointerReleases.includes(pointer))))
      throw new Error("owned opaque pointer direct results and output slots were not released exactly once");
  }
  const int64Module = (await WebAssembly.instantiate(
    fs.readFileSync(`${out}/wasm-backend-std-string-i64.wasm`))).instance;
  const int64Cases = [
    [0, 0, "0"],
    [0, 42, "42"],
    [-1, -42, "-42"],
    [0x00200000, 1, "9007199254740993"],
    [0x7fffffff, -1, "9223372036854775807"],
    [-2147483648, 0, "-9223372036854775808"]
  ];
  const view = new DataView(int64Module.exports.memory.buffer);
  for (const [high, low, expected] of int64Cases) {
    const pointer = int64Module.exports.stringifyInt64(high, low) >>> 0;
    const length = view.getUint32(pointer + 8, true);
    const actual = new TextDecoder().decode(new Uint8Array(view.buffer, pointer + 16, length));
    if (actual !== expected)
      throw new Error(`Std.string(Int64(${high}, ${low})): expected ${expected}, got ${actual}`);
  }
  const floatModule = (await WebAssembly.instantiate(
    fs.readFileSync(`${out}/wasm-cli-float-text.wasm`))).instance;
  const floatCases = [
    [0, "0"], [40.5, "40.5"], [-42.25, "-42.25"], [0.1, "0.1"], [-0, "0"],
    [1e-6, "0.000001"], [1e-7, "1e-7"], [1e20, "100000000000000000000"], [1e21, "1e+21"],
    [Number.MIN_VALUE, "5e-324"], [Number.MAX_VALUE, "1.7976931348623157e+308"],
    [Infinity, "Infinity"], [-Infinity, "-Infinity"], [NaN, "NaN"]
  ];
  for (const [value, expected] of floatCases) {
    const pointer = floatModule.exports["wasm-float-text.stringifyFloat"](value) >>> 0;
    const view = new DataView(floatModule.exports.memory.buffer);
    const length = view.getUint32(pointer + 8, true);
    const actual = new TextDecoder().decode(new Uint8Array(view.buffer, pointer + 16, length));
    if (actual !== expected)
      throw new Error(`Std.string(Float(${value})): expected ${expected}, got ${actual}`);
  }
  let floatBits = 0x9e3779b97f4a7c15n;
  const floatMask = (1n << 64n) - 1n;
  const floatRaw = new ArrayBuffer(8);
  const floatBitView = new DataView(floatRaw);
  // JavaScript prints a number as Haxe does: the closest of the shortest digits that read back, with the same layout.
  for (let index = 0; index < 200000; index++) {
    floatBits ^= floatBits << 13n;
    floatBits ^= floatBits >> 7n;
    floatBits ^= floatBits << 17n;
    floatBits &= floatMask;
    floatBitView.setBigUint64(0, floatBits, true);
    const value = floatBitView.getFloat64(0, true);
    const pointer = floatModule.exports["wasm-float-text.stringifyFloat"](value) >>> 0;
    const view = new DataView(floatModule.exports.memory.buffer);
    const length = view.getUint32(pointer + 8, true);
    const actual = new TextDecoder().decode(new Uint8Array(view.buffer, pointer + 16, length));
    const expected = Object.is(value, -0) ? "0" : String(value);
    if (actual !== expected)
      throw new Error(`Std.string(Float bits 0x${floatBits.toString(16)}): expected ${expected}, got ${actual}`);
  }
  // JavaScript's toFixed rounds the exact binary value to the nearest, the larger on a tie, as Numbers.fixed does on its
  // magnitude; a value that rounds to zero has no sign in Numbers.fixed.
  for (let index = 0; index < 100000; index++) {
    floatBits ^= floatBits << 13n;
    floatBits ^= floatBits >> 7n;
    floatBits ^= floatBits << 17n;
    floatBits &= floatMask;
    const scale = Number(floatBits & 0xffn) % 47 - 24, digits = Number((floatBits >> 8n) & 0xffn) % 21;
    const value = (Number(floatBits >> 11n) / 2 ** 53 - 0.5) * 10 ** scale;
    const tie = index % 4 === 0 ? Math.round(value * 2 ** 10) / 2 ** 10 : value;
    const pointer = floatModule.exports["wasm-float-text.fixedFloat"](tie, digits) >>> 0;
    const view = new DataView(floatModule.exports.memory.buffer);
    const length = view.getUint32(pointer + 8, true);
    const actual = new TextDecoder().decode(new Uint8Array(view.buffer, pointer + 16, length));
    const expected = tie.toFixed(digits).replace(/^-(0(\.0*)?)$/, "$1");
    if (actual !== expected)
      throw new Error(`Numbers.fixed(${tie}, ${digits}): expected ${expected}, got ${actual}`);
  }
  // Exercise the shipped browser adapter, including partial-line flush and separated streams.
  const vm = require("vm"), path = require("path");
  const adapterSource = fs.readFileSync(path.join(root, "stdlib/runtime/wasm/haxeon-host.js"), "utf8");
  const context = vm.createContext({WebAssembly, TextDecoder, TextEncoder, Uint8Array, Date, performance, console});
  vm.runInContext(adapterSource + "\nglobalThis.adapter = HaxeonWasmHost;", context);
  for (const target of ["wasm32", "wasm-gc"]) {
    const module = new WebAssembly.Module(fs.readFileSync(path.join(out, `wasm-cli-host-streams-${target}.wasm`)));
    const memory = new WebAssembly.Memory({initial: 256, maximum: 4096});
    const output = [], errors = [];
    // The arguments go at the top of the shared memory, which the guest's heap does not reach.
    let top = memory.buffer.byteLength;
    const guest = await context.adapter.instantiate(module, {memory, emscripten: {},
      print: line => output.push(line), printError: line => errors.push(line),
      args: ["--page=controls", "λ 雪"], allocate: size => (top -= size), release: () => {}});
    const result = guest.exports.main();
    if (result !== 42 || JSON.stringify(output) !== JSON.stringify(["wasm-host-services.hx:7: host trace", "host println", "stdout λ"])
        || JSON.stringify(errors) !== JSON.stringify(["stderr 雪"]) || guest.unavailable.length)
      throw new Error(`${target}: host stream routing/flush failed: ${JSON.stringify({result, output, errors})}`);
  }
  console.log("PASS: Wasm browser host stdout/stderr and partial-line flush");
  for (const target of ["wasm32", "wasm-gc"]) {
    const module = new WebAssembly.Module(fs.readFileSync(path.join(out, `wasm-cli-uncaught-${target}.wasm`)));
    const {exports} = await context.adapter.instantiate(module, {});
    for (const [name, expected] of [["throwException", "Uncaught exception: the message, λ"],
        ["throwString", "Uncaught exception: a thrown string"], ["throwInt", "Uncaught exception"]]) {
      let text = null;
      try {
        exports[`wasm-uncaught.${name}`]();
      } catch (error) {
        text = context.adapter.uncaughtText(exports, error);
      }
      if (text !== expected)
        throw new Error(`${target}: ${name} escaped as ${JSON.stringify(text)}, expected ${JSON.stringify(expected)}`);
    }
  }
  // With --wasm-host-stacks the host names the stack when the exception is made, and the report gives its frames; without
  // it the module imports nothing for stacks.
  for (const target of ["wasm32", "wasm-gc"]) {
    const plain = new WebAssembly.Module(fs.readFileSync(path.join(out, `wasm-cli-uncaught-${target}.wasm`)));
    if (WebAssembly.Module.imports(plain).some(entry => entry.name.startsWith("stack_")))
      throw new Error(`${target}: a module without host stacks imports a stack function`);
    const module = new WebAssembly.Module(fs.readFileSync(path.join(out, `wasm-cli-uncaught-stacks-${target}.wasm`)));
    const {exports} = await context.adapter.instantiate(module, {});
    const reports = {};
    for (const name of ["throwException", "throwString"]) {
      try {
        exports[`wasm-uncaught.${name}`]();
      } catch (error) {
        reports[name] = context.adapter.uncaughtText(exports, error);
      }
    }
    if (reports.throwException !== "Uncaught exception: the message, λ\n  at wasm-uncaught.throwException"
        || reports.throwString !== "Uncaught exception: a thrown string\n  at wasm-uncaught.throwString")
      throw new Error(`${target}: host stacks reported ${JSON.stringify(reports)}`);
  }
  console.log("PASS: Wasm hosts report an exception that escapes the guest with its message");
  console.log("PASS: Wasm modules validate and execute");
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
JS

# The opt-in WAMR profile keeps the default module's exception behavior available while adding the exact scalar
# fuel import. The Script-owned AOT consumer performs the production WAMR load/run gate separately.
haxeon_compile \
	--target=wasm32 --wasm-runtime-neutral --wasm-gc-stress \
	--output="$out_dir/wasm-cli-runtime-neutral.wasm" --entry=wasm-runtime-neutral \
	--export=RuntimeNeutralProbe.fuelLoop --export=RuntimeNeutralProbe.fuelTrapCatch --export=RuntimeNeutralProbe.uncaught \
	--root=tests/programs tests/programs/wasm-runtime-neutral.hx
haxeon_compile \
	--target=wasm32 --wasm-gc-stress \
	--output="$out_dir/wasm-cli-runtime-neutral-default.wasm" --entry=wasm-runtime-neutral \
	--export=RuntimeNeutralProbe.fuelLoop --export=RuntimeNeutralProbe.fuelTrapCatch --export=RuntimeNeutralProbe.uncaught \
	--root=tests/programs tests/programs/wasm-runtime-neutral.hx
haxeon_compile \
	--target=wasm32 --wasm-runtime-neutral \
	--output="$out_dir/wasm-cli-runtime-neutral-sha256.wasm" --entry=sha256 \
	--root=tests/programs tests/programs/sha256.hx
node - "$root_dir" "$out_dir" <<'JS'
const fs = require("fs"), path = require("path");
const root = process.argv[2], out = process.argv[3];
function readU32(bytes, cursor) {
  let value = 0, shift = 0, byte;
  do { byte = bytes[cursor.offset++]; value |= (byte & 0x7f) << shift; shift += 7; } while (byte & 0x80);
  return value >>> 0;
}
function readName(bytes, cursor) {
  const length = readU32(bytes, cursor), name = bytes.toString("utf8", cursor.offset, cursor.offset + length);
  cursor.offset += length;
  return name;
}
function parse(bytes) {
  const sections = new Map(), customs = new Map();
  for (let offset = 8; offset < bytes.length;) {
    const id = bytes[offset++], cursor = {offset}, length = readU32(bytes, cursor), end = cursor.offset + length;
    if (id === 0) {
      const name = readName(bytes, cursor);
      customs.set(name, bytes.subarray(cursor.offset, end));
    } else {
      sections.set(id, bytes.subarray(cursor.offset, end));
    }
    offset = end;
  }
  const types = [];
  if (sections.has(1)) {
    const cursor = {offset: 0}, section = sections.get(1), count = readU32(section, cursor);
    for (let index = 0; index < count; index++) {
      if (section[cursor.offset++] !== 0x60) throw new Error("expected a function type");
      const parameterCount = readU32(section, cursor), parameters = Array.from(section.subarray(cursor.offset, cursor.offset + parameterCount));
      cursor.offset += parameterCount;
      const resultCount = readU32(section, cursor), results = Array.from(section.subarray(cursor.offset, cursor.offset + resultCount));
      cursor.offset += resultCount;
      types.push({parameters, results});
    }
  }
  const imports = [];
  if (sections.has(2)) {
    const cursor = {offset: 0}, section = sections.get(2), count = readU32(section, cursor);
    for (let index = 0; index < count; index++) {
      const module = readName(section, cursor), name = readName(section, cursor), kind = section[cursor.offset++];
      if (kind !== 0) throw new Error(`unexpected import kind ${kind} for ${module}.${name}`);
      imports.push({module, name, type: types[readU32(section, cursor)]});
    }
  }
  return {sections, customs, imports};
}
function hasSection(module, id) { return module.sections.has(id); }
const profileBytes = fs.readFileSync(path.join(out, "wasm-cli-runtime-neutral.wasm"));
const profile = parse(profileBytes), profileId = profile.customs.get("haxeon.runtime.profile");
if (hasSection(profile, 13) || !profile.customs.has("haxeon.gc.roots") || !profileId)
  throw new Error("runtime-neutral module retained Wasm EH or omitted profile/precise-root metadata");
if (profile.imports.length !== 1 || profile.imports[0].module !== "haxeon_host" || profile.imports[0].name !== "fuel_charge"
    || profile.imports[0].type.parameters.length !== 0 || JSON.stringify(profile.imports[0].type.results) !== JSON.stringify([0x7f]))
  throw new Error(`wrong runtime-neutral import surface/signature: ${JSON.stringify(profile.imports)}`);
const identity = profileId.toString("utf8");
if (!identity.includes('"profile":"haxeon.wasm.runtime-neutral"')
    || !identity.includes('"protocol":"pending-global-v1"')
    || !identity.includes('"charges":["function-entry","loop-backedge"]')
    || !identity.includes('"pending":"haxeon.exception.pending"'))
  throw new Error(`incomplete profile identity: ${identity}`);

let remaining = 20_000_000, charges = 0;
const imports = {haxeon_host: {fuel_charge(...args) {
  if (args.length !== 0) throw new Error("fuel_charge received unexpected parameters");
  charges++;
  if (remaining <= 0) return 0;
  remaining--;
  return 1;
}}};
const module = new WebAssembly.Module(profileBytes);
const instance = new WebAssembly.Instance(module, imports);
if (instance.exports.main() !== 42 || charges < 1000)
  throw new Error(`runtime-neutral main/fuel regression: charges=${charges}`);
remaining = 20_000_000;
let before = charges;
const cryptoBytes = fs.readFileSync(path.join(out, "wasm-cli-runtime-neutral-sha256.wasm"));
const cryptoModule = new WebAssembly.Module(cryptoBytes), cryptoImports = WebAssembly.Module.imports(cryptoModule);
if (cryptoImports.length !== 1 || cryptoImports[0].module !== "haxeon_host" || cryptoImports[0].name !== "fuel_charge")
  throw new Error(`runtime-neutral crypto exposed an unexpected import surface: ${JSON.stringify(cryptoImports)}`);
const cryptoInstance = new WebAssembly.Instance(cryptoModule, imports);
// Loop back edges charge, not block transitions; the bound shows the linked runtime's loops are metered.
if (cryptoInstance.exports.main() !== 42 || charges - before < 5_000_000)
  throw new Error(`runtime-neutral crypto/linked-loop fuel regression: charges=${charges - before}`);
if (hasSection(parse(cryptoBytes), 13) || !cryptoBytes.toString("latin1").includes("haxeon.runtime.profile"))
  throw new Error("runtime-neutral crypto omitted its profile identity or retained Wasm EH");
remaining = 20_000_000;
before = charges;
if (instance.exports["RuntimeNeutralProbe.fuelLoop"](0) !== 0)
  throw new Error("zero-iteration loop changed its result");
const zeroLoopCharges = charges - before;
remaining = 20_000_000;
before = charges;
if (instance.exports["RuntimeNeutralProbe.fuelTrapCatch"](0) !== 42)
  throw new Error("catchable path changed its result with sufficient fuel");
const catchZeroLoopCharges = charges - before;
// After a trap the host tells an exception nothing handled (pending 1) from a fuel refusal or a fault (pending 0).
const pending = () => instance.exports["haxeon.exception.pending"]();
function expectTrap(name, action, expectedPending = 0) {
  let trapped = false;
  try { action(); } catch (error) {
    if (!(error instanceof WebAssembly.RuntimeError)) throw error;
    trapped = true;
  }
  if (!trapped) throw new Error(`${name} returned instead of trapping`);
  if (pending() !== expectedPending)
    throw new Error(`${name} left the pending exception state at ${pending()}, not ${expectedPending}`);
}
expectTrap("exception nothing handled", () => instance.exports["RuntimeNeutralProbe.uncaught"](7), 1);
if (instance.exports["RuntimeNeutralProbe.uncaught"](0) !== 0 || pending() !== 0)
  throw new Error("an export did not clear the pending exception a previous trap left");
remaining = 0;
expectTrap("function-entry exhaustion", () => instance.exports["RuntimeNeutralProbe.fuelLoop"](0));
remaining = zeroLoopCharges;
expectTrap("loop-backedge exhaustion", () => instance.exports["RuntimeNeutralProbe.fuelLoop"](3));
remaining = catchZeroLoopCharges;
expectTrap("Haxe catch of fuel exhaustion", () => instance.exports["RuntimeNeutralProbe.fuelTrapCatch"](3));
remaining = 20_000_000;
if (instance.exports["RuntimeNeutralProbe.fuelLoop"](0) !== 0)
  throw new Error("Wasm module did not recover after a fuel trap");
remaining = 0;
expectTrap("initialization fuel exhaustion", () => new WebAssembly.Instance(module, imports));

const defaultBytes = fs.readFileSync(path.join(out, "wasm-cli-runtime-neutral-default.wasm"));
const defaultModule = parse(defaultBytes);
if (!hasSection(defaultModule, 13) || defaultModule.customs.has("haxeon.runtime.profile")
    || defaultModule.imports.some(entry => entry.name === "fuel_charge"))
  throw new Error("default wasm32 output was changed by opting out of the runtime-neutral profile");
console.log(`PASS: WAMR profile driver, precise exceptions/roots, entry/back-edge/start fuel (${charges} accepted charges)`);
JS

# haxeon-host.js throws runtime.wasm.HostError into a guest that calls an import it cannot provide.
for target in wasm32 wasm-gc; do
	haxeon_compile_async \
		--target="$target" --output="$out_dir/wasm-host-error-$target.wasm" --entry=wasm-host-error --wasm-import-memory \
		--root=tests/ffi --ffi-interface=tests/ffi/host_error.hxi tests/ffi/wasm-host-error.hx
done
haxeon_compile_wait
node - "$root_dir" "$out_dir" <<'JS'
const fs = require("fs"), path = require("path"), vm = require("vm");
const root = process.argv[2], out = process.argv[3];
vm.runInThisContext(fs.readFileSync(path.join(root, "stdlib/runtime/wasm/haxeon-host.js"), "utf8"));
(async () => {
  for (const target of ["wasm32", "wasm-gc"]) {
    const module = new WebAssembly.Module(fs.readFileSync(path.join(out, `wasm-host-error-${target}.wasm`)));
    const minimum = WebAssembly.Module.imports(module).some(entry => entry.kind === "memory") ? 64 : 0;
    const memory = new WebAssembly.Memory({initial: minimum});
    // Messages go to the top page, above anything the guest uses.
    const scratch = () => memory.buffer.byteLength - 4096;
    const {exports, unavailable} = await HaxeonWasmHost.instantiate(module, {
      emscripten: {}, memory, allocate: scratch, release: () => {}});
    if (!unavailable.includes("missing_lib"))
      throw new Error(`${target}: missing_lib was not reported unavailable`);
    const result = exports.main();
    if (result !== 42)
      throw new Error(`${target}: the guest did not catch the HostError (exit ${result})`);
  }
  console.log("PASS: haxeon-host.js throws HostError into wasm32 and wasm-gc guests");
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
JS

# Host-managed wasm-gc FFI scratch allocator: warm 64 KiB chunk reuse, >64 KiB spill + immediate free,
# re-entrant callback spill preserving outer arguments, and fixed-aggregate copy-before-free (poison-on-free).
cat > "$out_dir/HostScratch.hxi" <<'HXI'
interface HostScratch @target("portable-abi32") @library("host_scratch") {
  struct pair_val { a: i32; b: i32; }
  extern fn sum_bytes(data: ptr<const<u8>> @in_array("len"), len: u32) -> i32;
  extern fn reenter_with_bytes(data: ptr<const<u8>> @in_array("len"), len: u32) -> i32;
  extern fn make_pair_after_bytes(data: ptr<const<u8>> @in_array("len"), len: u32) -> pair_val;
}
HXI
cat > "$out_dir/host-scratch-test.hx" <<'HX'
import HostScratch;
import std.bytes.Bytes;
function onReenter():Int {
  var big = Bytes.alloc(131072);
  big.set(0, 7);
  big.set(131071, 8);
  return HostScratch.sum_bytes(big);
}
function main():Int {
  var small = Bytes.alloc(16);
  small.set(0, 1);
  small.set(15, 2);
  if (HostScratch.sum_bytes(small) != 3) return 1;
  if (HostScratch.sum_bytes(small) != 3) return 2;
  var large = Bytes.alloc(131072);
  large.set(0, 10);
  large.set(131071, 20);
  if (HostScratch.sum_bytes(large) != 30) return 3;
  // Re-entrant callback spills a >64 KiB chunk while outer small bytes remain live.
  if (HostScratch.reenter_with_bytes(small) != 18) return 4;
  // Fixed aggregate returned by value after a >64 KiB argument spilled a chunk: must be copied before chunk free.
  var pair = HostScratch.make_pair_after_bytes(large);
  if (pair.get_a() != 30 || pair.get_b() != 12) return 5;
  return 42;
}
HX
cat > "$out_dir/contract-v2.json" <<'JSON'
{"name":"nativekit-haxeon-linear-memory","version":2,"address_model":"wasm32","page_size":65536,"host_base":0,"host_limit":0,"guest_base":0,"guest_limit":0,"memory_size":0}
JSON
haxeon_compile_async \
  --target=wasm-gc --output="$out_dir/wasm-gc-host-scratch.wasm" --entry=host-scratch-test \
  --export=host-scratch-test.onReenter --wasm-import-memory --wasm-memory-contract="$out_dir/contract-v2.json" \
  --root="$out_dir" --ffi-interface="$out_dir/HostScratch.hxi" "$out_dir/host-scratch-test.hx"
haxeon_compile_wait
node - "$root_dir" "$out_dir" <<'JS'
const fs = require("fs"), path = require("path"), vm = require("vm");
const root = process.argv[2], out = process.argv[3];
vm.runInThisContext(fs.readFileSync(path.join(root, "stdlib/runtime/wasm/haxeon-host.js"), "utf8"));
(async () => {
  const memory = new WebAssembly.Memory({initial: 16});
  const live = new Map();
  let cursor = 65536, totalAllocs = 0, totalFrees = 0;
  const allocate = size => {
    const aligned = (size + 15) & ~15;
    while (cursor + aligned > memory.buffer.byteLength) memory.grow(16);
    const ptr = cursor;
    cursor += aligned;
    live.set(ptr, aligned);
    totalAllocs++;
    return ptr;
  };
  const release = ptr => {
    const size = live.get(ptr);
    if (size === undefined) throw new Error(`invalid or double free at ${ptr}`);
    // Poison freed memory immediately to catch any use-after-free (e.g. fixed-struct return or outer arg).
    new Uint8Array(memory.buffer, ptr, size).fill(0xdd);
    live.delete(ptr);
    totalFrees++;
  };
  let exports;
  const emscripten = {
    _sum_bytes: (ptr, len) => {
      const bytes = new Uint8Array(memory.buffer, ptr >>> 0, len >>> 0);
      let sum = 0;
      for (let i = 0; i < bytes.length; i++) sum += bytes[i];
      return sum;
    },
    _reenter_with_bytes: (ptr, len) => {
      const before = emscripten._sum_bytes(ptr, len);
      const inner = exports["host-scratch-test.onReenter"]();
      const after = emscripten._sum_bytes(ptr, len);
      if (before !== after) throw new Error(`outer scratch corrupted across re-entrant spill (${before} vs ${after})`);
      return after + inner;
    },
    _make_pair_after_bytes: (outPtr, dataPtr, len) => {
      const sum = emscripten._sum_bytes(dataPtr, len);
      const view = new DataView(memory.buffer);
      view.setInt32(outPtr >>> 0, sum, true);
      view.setInt32((outPtr >>> 0) + 4, 12, true);
    }
  };
  const contract = {version: 2, pageSize: 65536, hostBase: 0, hostLimit: 0, guestBase: 0, guestLimit: 0, memorySize: 0};
  const mod = new WebAssembly.Module(fs.readFileSync(path.join(out, "wasm-gc-host-scratch.wasm")));
  const started = await HaxeonWasmHost.instantiate(mod, {emscripten, memory, contract, allocate, release});
  exports = started.exports;
  const result = exports.main();
  if (result !== 42) throw new Error(`wasm-gc host scratch test failed with ${result}`);
  // Only the single reusable 64 KiB warm slab remains live; all 3 spilled >64 KiB chunks were freed!
  if (live.size !== 1 || totalFrees !== 3 || totalAllocs !== 4)
    throw new Error(`unexpected scratch allocator stats: allocs=${totalAllocs}, frees=${totalFrees}, live=${live.size}`);
  console.log("PASS: wasm-gc host-managed FFI scratch chunk reuse, spill/free, re-entrancy, and poison-on-free fixed return");
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
JS
