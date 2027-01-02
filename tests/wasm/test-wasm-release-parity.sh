#!/usr/bin/env bash
# Release builds on both Wasm backends against release HashLink: the passes only a release build runs (checks proven by a loop,
# unreachable functions and types dropped and the rest renumbered) change no exit code and no line printed. A few programs,
# each for what such a pass can break; tests/wasm/test-wasm-parity.sh runs every program in development mode, then this.
#
#   tests/wasm/test-wasm-release-parity.sh
set -euo pipefail
root_dir=$(cd "$(dirname "$0")/../.." && pwd)
source "$root_dir/scripts/lib/env.sh"
output_dir=${HAXEON_WASM_PARITY_OUTPUT_DIR:-$haxeon_suite_out}/wasm-release-parity
mkdir -p "$output_dir"
source "$root_dir/scripts/lib/haxeon-compiler.sh"
haxeon_compile_options=(--build-mode=release)
haxeon_export_library_path

# Each prints what it checks (the `printed` ones) or exits as tests/programs/expected-exits.tsv says.
printed=(wasm-release-parity wasm-gc-header-elision wasm-gc-array-storage wasm-quiet-functions)
# Those of them also built for wasm32 with a collection on every allocation.
stressed=(wasm-quiet-functions)
programs=(
	counted-array-loops
	proven-view-checks
	std-bytes-view
	std-memory-arena
	closure-signature-adapters
	async-generics
	enum-concrete-payloads
	catch-enum
	closed-enum-tag-checked
	exception-structured
	dispatch-entry-null-receiver
	interface-value-dispatch-table
	typed-dispatch-single-field-struct
	dynamic-array-typed-cast
	map-key-value-iterator
)
for name in "${printed[@]}" "${programs[@]}"; do
	source_root=tests/programs
	if [[ " ${printed[*]} " == *" $name "* ]]; then source_root=tests/fixtures/wasm-release-parity; fi
	for target in hl wasm32 wasm-gc; do
		extension=wasm
		if [[ $target == hl ]]; then extension=hl; fi
		rm -f "$output_dir/$target-$name.$extension"
		haxeon_compile_async --target="$target" --output="$output_dir/$target-$name.$extension" \
			--entry="$name" --root="$source_root" "$source_root/$name.hx"
	done
done
for name in "${stressed[@]}"; do
	rm -f "$output_dir/wasm32-stress-$name.wasm"
	haxeon_compile_async --target=wasm32 --wasm-gc-stress --output="$output_dir/wasm32-stress-$name.wasm" \
		--entry="$name" --root=tests/fixtures/wasm-release-parity "tests/fixtures/wasm-release-parity/$name.hx"
done
haxeon_compile_wait

for name in "${printed[@]}" "${programs[@]}"; do
	status=0
	"$haxeon_hl" "$output_dir/hl-$name.hl" > "$output_dir/$name.stdout" || status=$?
	echo "$status" > "$output_dir/$name.status"
done

node - "$root_dir" "$output_dir" "${printed[*]}" "${stressed[*]}" "${programs[@]}" <<'JS'
const fs = require("fs");
const path = require("path");
const vm = require("vm");
const [root, outputDir, printedNames, stressedNames, ...programs] = process.argv.slice(2);
const printed = printedNames.split(" "), stressed = stressedNames.split(" ");
const context = vm.createContext({WebAssembly, TextDecoder, TextEncoder, Uint8Array, Date, performance, console});
vm.runInContext(fs.readFileSync(path.join(root, "stdlib/runtime/wasm/haxeon-host.js"), "utf8")
  + "\nglobalThis.adapter = HaxeonWasmHost;", context);
const manifest = new Map(fs.readFileSync(path.join(root, "tests/programs/expected-exits.tsv"), "utf8").split("\n")
  .filter(line => line.trim() !== "" && !line.startsWith("#")).map(line => line.split("\t")));
const read = file => fs.readFileSync(path.join(outputDir, file), "utf8");
const lines = text => text.split("\n").filter(line => line !== "");

(async () => {
  const failures = [];
  for (const name of [...printed, ...programs]) {
    const expected = printed.includes(name) ? 42 : Number(manifest.get(name));
    const hlStatus = Number(read(`${name}.status`)), hlLines = lines(read(`${name}.stdout`));
    if (hlStatus !== expected) failures.push(`${name} on HL: exit ${hlStatus}, expected ${expected}`);
    if (printed.includes(name) && hlLines.length === 0) failures.push(`${name} printed nothing on HL`);
    for (const target of ["wasm32", "wasm-gc", ...(stressed.includes(name) ? ["wasm32-stress"] : [])]) {
      const output = [];
      let status;
      try {
        const module = new WebAssembly.Module(fs.readFileSync(path.join(outputDir, `${target}-${name}.wasm`)));
        const guest = await context.adapter.instantiate(module, {print: line => output.push(line)});
        try {
          status = guest.exports.main() ?? 0;
        } catch (error) {
          if (!(error instanceof context.adapter.HaxeonExit)) throw error;
          status = error.code;
        }
        guest.flush();
      } catch (error) {
        failures.push(`${name} on ${target}: ${error.stack ?? error}`);
        continue;
      }
      // HL and the Wasm host both split what is printed into lines.
      if ((status & 255) !== hlStatus || JSON.stringify(lines(output.join("\n"))) !== JSON.stringify(hlLines))
        failures.push(`${name} on ${target}: exit ${status}, printed ${JSON.stringify(output)}; `
          + `HL exit ${hlStatus}, printed ${JSON.stringify(hlLines)}`);
    }
  }
  if (failures.length !== 0) throw new Error(`Wasm release parity failures:\n  ${failures.join("\n  ")}`);
  console.log(`PASS: ${programs.length + printed.length} release builds on Wasm32 and Wasm GC exit and print as on HL`);
})().catch(error => {
  console.error(error.stack ?? error);
  process.exitCode = 1;
});
JS
