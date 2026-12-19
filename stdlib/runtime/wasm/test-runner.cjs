// Runs a console Wasm module under Node with the shipped host (haxeon-host.js), as `haxeon test --target wasm32|wasm-gc`
// does: `node test-runner.cjs MODULE.wasm`. It prints what the module prints and exits with main's status, Sys.exit's, or
// 1 when an exception escapes, which it reports as HashLink does. The functions of native libraries the module imports are
// not available here: calling one throws runtime.wasm.HostError into the module, which fails the test that called it.
"use strict";

const fs = require("fs");
const path = require("path");
const vm = require("vm");

vm.runInThisContext(fs.readFileSync(path.join(__dirname, "haxeon-host.js"), "utf8"), {filename: "haxeon-host.js"});

// The host writes HostError messages and the program's arguments into the module's memory. With no native allocator
// here, blocks come from pages added past the module's memory; released blocks return to a free list, merged with their
// neighbours, so later blocks reuse them.
const PAGE = 65536;
let guest = null;
const free = [], sizes = new Map();
const allocate = size => {
  if (!guest || !guest.memory || size <= 0) return 0;
  size = Math.ceil(size / 8) * 8;
  let index = free.findIndex(block => block.size >= size);
  if (index < 0) {
    const pages = Math.ceil(size / PAGE);
    let base;
    try {
      base = guest.memory.grow(pages) * PAGE;
    } catch (error) {
      if (error instanceof RangeError) return 0;
      throw error;
    }
    index = free.push({address: base, size: pages * PAGE}) - 1;
  }
  const block = free[index], address = block.address;
  if (block.size > size) {
    block.address += size;
    block.size -= size;
  } else
    free.splice(index, 1);
  sizes.set(address, size);
  return address;
};
const release = address => {
  const size = sizes.get(address);
  if (size === undefined) return;
  sizes.delete(address);
  free.push({address, size});
  free.sort((left, right) => left.address - right.address);
  for (let index = free.length - 1; index > 0; index--)
    if (free[index - 1].address + free[index - 1].size === free[index].address) {
      free[index - 1].size += free[index].size;
      free.splice(index, 1);
    }
};

(async () => {
  const module = new WebAssembly.Module(fs.readFileSync(process.argv[2]));
  const host = await HaxeonWasmHost.instantiate(module, {
    print: line => process.stdout.write(line + "\n"),
    printError: line => process.stderr.write(line + "\n"),
    allocate,
    release
  });
  guest = host.exports;
  try {
    process.exitCode = guest.main();
    host.flush();
  } catch (error) {
    host.flush();
    if (error instanceof HaxeonWasmHost.HaxeonExit)
      process.exitCode = error.code;
    else if (error instanceof WebAssembly.Exception) {
      process.stderr.write((HaxeonWasmHost.uncaughtText(guest, error) ?? "An exception escaped the module's main") + "\n");
      process.exitCode = 1;
    } else
      throw error;
  }
})().catch(error => {
  process.stderr.write(`${error && error.stack || error}\n`);
  process.exitCode = 1;
});
