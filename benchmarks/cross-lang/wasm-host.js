// Runs one benchmark program compiled to Wasm under Node, over the host Haxeon ships for the web:
//   node wasm-host.js HAXEON_HOST_JS MODULE [ARGUMENT...]
// The arguments reach the program as numbers, through the `bench_host` functions run.py binds: a Wasm GC program has no
// Sys.args(). What it prints goes to stdout in blocks (sync-stdout.js).
"use strict";
const fs = require("fs"), vm = require("vm");
const {print, flush: write} = require("./sync-stdout.js");
const [hostPath, modulePath, ...args] = process.argv.slice(2);
vm.runInThisContext(fs.readFileSync(hostPath, "utf8"), {filename: hostPath});

(async () => {
  const module = new WebAssembly.Module(fs.readFileSync(modulePath));
  const {exports, flush} = await HaxeonWasmHost.instantiate(module, {print, emscripten: {
    _argument_count: () => args.length,
    _argument: index => Number(args[index])
  }});
  try {
    exports.main();
  } catch (error) {
    if (!(error instanceof HaxeonWasmHost.HaxeonExit && error.code === 0))
      throw new Error(HaxeonWasmHost.uncaughtText(exports, error) ?? error.stack);
  }
  flush();
  write();
})().catch(error => {
  console.error(error.message);
  process.exitCode = 1;
});
