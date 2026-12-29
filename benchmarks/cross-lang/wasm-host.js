// Runs one benchmark program compiled to Wasm under Node, over the host Haxeon ships for the web:
//   node wasm-host.js HAXEON_HOST_JS MODULE [ARGUMENT...]
// The arguments reach the program as numbers, through the `bench_host` functions run.py binds: a Wasm GC program has no
// Sys.args(). What it prints goes to stdout in blocks.
"use strict";
const fs = require("fs"), vm = require("vm");
const [hostPath, modulePath, ...args] = process.argv.slice(2);
vm.runInThisContext(fs.readFileSync(hostPath, "utf8"), {filename: hostPath});

// Written synchronously: the guest never yields, so process.stdout.write to a pipe would keep the whole output in memory
// until it returned, which the run's peak RSS would then count.
const idle = new Int32Array(new SharedArrayBuffer(4));
let pending = "";
const write = () => {
  const bytes = Buffer.from(pending);
  pending = "";
  for (let done = 0; done < bytes.length;) {
    try {
      done += fs.writeSync(1, bytes, done);
    } catch (error) {
      // A pipe whose other end set it non-blocking is full: wait a millisecond for the reader.
      if (error.code !== "EAGAIN") throw error;
      Atomics.wait(idle, 0, 0, 1);
    }
  }
};
const print = line => {
  pending += line + "\n";
  if (pending.length >= 65536) write();
};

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
