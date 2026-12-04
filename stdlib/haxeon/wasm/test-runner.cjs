// Runs a console Wasm module under Node with the shipped host (haxeon-host.js), as `haxeon test --target wasm32|wasm-gc`
// does: `node test-runner.cjs MODULE.wasm`. It prints what the module prints and exits with main's status, Sys.exit's, or
// 1 when an exception escapes, which it reports as HashLink does. The functions of native libraries the module imports are
// not available here: calling one throws haxeon.wasm.HostError into the module, which fails the test that called it.
"use strict";

const fs = require("fs");
const path = require("path");
const vm = require("vm");

vm.runInThisContext(fs.readFileSync(path.join(__dirname, "haxeon-host.js"), "utf8"), {filename: "haxeon-host.js"});

// The host writes a HostError's message into the module's memory, where the module copies it at once. With no native
// allocator here, each message gets a page added past the module's memory, which is the module's once released.
let guest = null, scratch = 0;
const allocate = size => {
  const page = 65536;
  if (size > page) return 0;
  if (!scratch) scratch = guest.memory.grow(1) * page;
  return scratch;
};

(async () => {
  const module = new WebAssembly.Module(fs.readFileSync(process.argv[2]));
  ({exports: guest} = await HaxeonWasmHost.instantiate(module, {
    print: line => process.stdout.write(line + "\n"),
    printError: line => process.stderr.write(line + "\n"),
    allocate,
    release: () => { scratch = 0; }
  }));
  try {
    process.exitCode = guest.main();
  } catch (error) {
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
