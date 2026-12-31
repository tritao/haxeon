#!/usr/bin/env bash
# The host's output paths under Node give the same bytes: whole lines to a print callback, and the guest's own bytes to
# process.stdout and process.stderr without one, or to the write and writeError sinks. The bytes need not be text: a
# character split between two writes and a NUL arrive whole, and a byte that is not UTF-8 arrives as it is (lines decode
# it as U+FFFD). The program also checks Bytes get and set at both ends.
set -euo pipefail

root_dir=$(cd "$(dirname "$0")/../.." && pwd)
source "$root_dir/scripts/lib/env.sh"
out_dir=$haxeon_suite_out # this suite's own directory: every file it writes and reads back goes there

source "$root_dir/scripts/lib/haxeon-compiler.sh"

mkdir -p "$out_dir/wasm-host-output"
cat > "$out_dir/wasm-host-output/Main.hx" <<'HX'
import std.bytes.Bytes;
import std.io.Stdio;

function outside(bytes:Bytes, position:Int):Bool {
	try {
		bytes.set(position, 1);
		return false;
	} catch (e:Dynamic) {
		return true;
	}
}

function main():Int {
	var bytes = Bytes.alloc(3);
	bytes.set(0, 104);
	bytes.set(1, 105);
	bytes.set(2, 10);
	if (!outside(bytes, -1) || !outside(bytes, 3) || bytes.get(0) != 104 || bytes.get(2) != 10)
		return 1;
	var out = Stdio.stdout(), err = Stdio.stderr();
	out.write(bytes, 0, 3).unwrap();
	out.writeText("partial é").unwrap();
	err.writeText("warning\nunterminated").unwrap();
	out.writeText(" line\n\ntail").unwrap();
	// "é", NUL, "x": written in two ranges that split the character, then overwritten, which the host must not see.
	var split = Bytes.alloc(4);
	split.set(0, 0xC3);
	split.set(1, 0xA9);
	split.set(3, 120);
	out.write(split, 0, 1).unwrap();
	out.write(split, 1, 3).unwrap();
	out.write(split, 4, 0).unwrap();
	split.set(0, 0xFF);
	err.write(split, 0, 1).unwrap();
	split.set(0, 33);
	out.flush().unwrap();
	out.flush().unwrap();
	err.flush().unwrap();
	return 0;
}
HX
for target in wasm32 wasm-gc; do
	haxeon_compile --target="$target" --output="$out_dir/wasm-host-output/$target.wasm" --entry=Main \
		--root="$out_dir/wasm-host-output" "$out_dir/wasm-host-output/Main.hx"
done

node - "$root_dir/stdlib/runtime/wasm/haxeon-host.js" "$out_dir/wasm-host-output" <<'JS'
const assert = require("assert"), childProcess = require("child_process"), fs = require("fs");
const [hostPath, directory] = process.argv.slice(2);
const runner = `
const fs = require("fs"), vm = require("vm");
const [hostPath, modulePath, mode] = process.argv.slice(1);
vm.runInThisContext(fs.readFileSync(hostPath, "utf8"), {filename: hostPath});
const options = mode === "lines" ? {print: line => process.stdout.write(line + "\\n"),
  printError: line => process.stderr.write(line + "\\n")}
  : mode === "sink" ? {print: () => { throw new Error("a byte sink takes the place of print"); },
    write: bytes => fs.writeSync(1, bytes), writeError: bytes => fs.writeSync(2, bytes)} : {};
HaxeonWasmHost.instantiate(new WebAssembly.Module(fs.readFileSync(modulePath)), options).then(({exports, flush}) => {
  process.exitCode = exports.main();
  flush();
});
`;
for (const target of ["wasm32", "wasm-gc"])
  for (const mode of ["lines", "bytes", "sink"]) {
    const run = childProcess.spawnSync(process.execPath,
      ["-e", runner, hostPath, `${directory}/${target}.wasm`, mode]);
    assert.strictEqual(run.status, 0, `${target} ${mode}: ${run.stderr}`);
    assert.strictEqual(run.stdout.toString("hex"), Buffer.from("hi\npartial é line\n\ntailé\0x\n").toString("hex"),
      `${target} ${mode} stdout`);
    const invalid = mode === "lines" ? Buffer.from("\uFFFD") : Buffer.from([0xFF]);
    assert.strictEqual(run.stderr.toString("hex"),
      Buffer.concat([Buffer.from("warning\nunterminated"), invalid, Buffer.from("\n")]).toString("hex"),
      `${target} ${mode} stderr`);
  }
console.log("PASS: Wasm host line and byte output agree");
JS
