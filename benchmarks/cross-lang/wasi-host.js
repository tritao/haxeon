// Runs one benchmark program compiled to wasm32-wasip1 under Node's WASI:
//   node wasi-host.js MODULE [ARGUMENT...]
// WASI writes straight to the file descriptor, so nothing is buffered here.
"use strict";
const fs = require("fs"), {WASI} = require("wasi");
const [modulePath, ...args] = process.argv.slice(2);
const wasi = new WASI({version: "preview1", args: [modulePath, ...args], env: {}});

(async () => {
  const module = new WebAssembly.Module(fs.readFileSync(modulePath));
  process.exitCode = wasi.start(await WebAssembly.instantiate(module, wasi.getImportObject()));
})().catch(error => {
  console.error(error.stack ?? String(error));
  process.exitCode = 1;
});
