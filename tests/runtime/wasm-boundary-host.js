// Host of tests/ffi/wasm-boundary.hx, over the shipped host (stdlib/runtime/wasm/haxeon-host.js).
//   node wasm-boundary-host.js GUEST.wasm           checks every byte that crossed
//   node wasm-boundary-host.js GUEST.wasm --bench   also prints the best time of each kind of crossing
"use strict";
const fs = require("fs"), path = require("path"), vm = require("vm"), assert = require("assert");
vm.runInThisContext(fs.readFileSync(path.join(__dirname, "../../stdlib/runtime/wasm/haxeon-host.js"), "utf8"));

const TABLE = 65536, UNITS = 98304, INPUT = 131072, OUTPUT = 524288;
const texts = ["", "a", "ab", "abc", "abcd", "abcde", "abcdefg", "abcdefgh", "abcdefghi",
  "é", "冰🙂", "\u007f\u0080\u07ff\u0800\uffff\u{10000}\u{10ffff}", "x".repeat(1000), "héllo wörld 🙂 ".repeat(64)];
// A character outside ASCII at every place around the words an ASCII run is read by.
for (let at = 0; at < 18; at++) texts.push("a".repeat(at) + (at % 2 ? "é" : "🙂") + "b".repeat(20 - at));
// The one the benchmarks read.
texts.push("The quick brown fox jumps over the lazy dog. ".repeat(90));

(async () => {
  const [file, mode] = process.argv.slice(2);
  const memory = new WebAssembly.Memory({initial: 64, maximum: 64});
  let lines = [];
  const {exports} = await HaxeonWasmHost.instantiate(new WebAssembly.Module(fs.readFileSync(file)),
    {memory, emscripten: {}, print: line => lines.push(line)});
  const bytes = new Uint8Array(memory.buffer), view = new DataView(memory.buffer), encoder = new TextEncoder();
  const input = bytes.subarray(INPUT, INPUT + 70008);
  for (let index = 0; index < input.length; index++) input[index] = (index * 31 + 7) & 255;
  view.setInt32(TABLE, texts.length, true);
  let cursor = INPUT + 80000;
  texts.forEach((text, index) => {
    // Every alignment, so a length is found from any of them.
    cursor += (index - cursor) & 3;
    const encoded = encoder.encode(text);
    bytes.set(encoded, cursor);
    bytes[cursor + encoded.length] = 0;
    view.setUint32(TABLE + 4 + 4 * index, cursor, true);
    view.setInt32(TABLE + 4 + 4 * (texts.length + index), encoded.length, true);
    cursor += encoded.length + 1;
  });
  assert(cursor < OUTPUT, "the inputs overran the output region");

  assert.strictEqual(exports.main(), 42);
  let output = OUTPUT;
  const copied = (from, length) => {
    assert(Buffer.from(bytes.subarray(output, output + length)).equals(Buffer.from(bytes.subarray(from, from + length))),
      `copy of ${length} bytes from ${from} differs`);
    output += length;
  };
  for (const size of [...Array(41).keys(), 70001]) {
    copied(INPUT + (size & 3), size);
    if (size > 0) copied(INPUT + (size & 3) + 1, size - 1);
  }
  assert.strictEqual(bytes[output], 0, "a copy wrote past its length");
  assert.deepStrictEqual(lines, texts);
  texts.forEach((text, index) => {
    assert.strictEqual(view.getInt32(UNITS + 8 * index, true), Buffer.byteLength(text), `length of C string ${index}`);
    assert.strictEqual(view.getInt32(UNITS + 8 * index + 4, true), Buffer.byteLength(text), `length of byte string ${index}`);
  });

  if (mode !== "--bench") return;
  lines = {push() {}};
  for (const [name, rounds, label] of [["benchBytes", 200, "200 x 64 KiB in and out"],
      ["benchText", 5000, "5000 C strings of 4 KB read"], ["benchPrint", 5000, "5000 lines of 4 KB printed"]]) {
    let best = Infinity;
    for (let sample = 0; sample < 7; sample++) {
      const start = performance.now();
      exports["wasm-boundary." + name](rounds);
      best = Math.min(best, performance.now() - start);
    }
    console.log(`${label}: ${best.toFixed(1)} ms`);
  }
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
