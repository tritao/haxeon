// Runs one benchmark program compiled by `dart compile wasm` under Node, over the JavaScript glue the compiler writes
// beside the module:
//   node dart-wasm-host.js GLUE_MJS MODULE [ARGUMENT...]
// What it prints, and the bytes it writes through the `benchWrite` function run.py's stand-in for dart:io binds, go to
// stdout (sync-stdout.js).
"use strict";
const fs = require("fs"), {pathToFileURL} = require("url");
const stdout = require("./sync-stdout.js");
const [gluePath, modulePath, ...args] = process.argv.slice(2);
globalThis.dartPrint = stdout.print;
globalThis.benchWrite = stdout.write;

(async () => {
  const {compile} = await import(pathToFileURL(gluePath).href);
  const app = await (await compile(fs.readFileSync(modulePath))).instantiate({});
  app.invokeMain(...args);
  stdout.flush();
})().catch(error => {
  console.error(error.stack ?? String(error));
  process.exitCode = 1;
});
