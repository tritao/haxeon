// Runs a web app's program on its bundled native host under Node, as the page does (HaxeonWasmHost.mountApp) without the
// canvas: `node web-native-host.cjs BUNDLE`. It loads BUNDLE/host/host.js, checks the host's memory contract, instantiates
// BUNDLE/main.wasm on the host's memory and prints what the program's Main.counterStep export returns for 41
// (tests/integration/test-web-native-packages.hx).
"use strict";

const fs = require("fs");
const path = require("path");
const vm = require("vm");

const bundle = process.argv[2];
const mode = process.argv[3] || "";
const overrideModulePath = process.argv[4] || null;
vm.runInThisContext(fs.readFileSync(path.join(bundle, "haxeon-host.js"), "utf8"), {filename: "haxeon-host.js"});

(async () => {
  let memory;
  const host = await new Promise((resolve, reject) => {
    globalThis.Module = {
      instantiateWasm(imports, receiveInstance) {
        WebAssembly.instantiate(fs.readFileSync(path.join(bundle, "host", "host.wasm")), imports).then(({instance}) => {
          memory = Object.values(instance.exports).find(value => value instanceof WebAssembly.Memory)
            || (imports && imports.env && imports.env.memory instanceof WebAssembly.Memory ? imports.env.memory : null);
          receiveInstance(instance);
        }, reject);
        return {};
      },
      onRuntimeInitialized() { resolve(globalThis.Module); },
      onAbort: reason => reject(new Error(String(reason)))
    };
    // A classic script, as the page loads it: in global scope, where it finds Module. Under Node it reads its files itself.
    globalThis.window ??= globalThis;
    globalThis.document ??= {querySelector: () => null, body: {}};
    globalThis.require = require;
    globalThis.__dirname = path.resolve(bundle, "host");
    globalThis.__filename = path.join(globalThis.__dirname, "host.js");
    vm.runInThisContext(fs.readFileSync(globalThis.__filename, "utf8"), {filename: globalThis.__filename});
  });
  const contract = HaxeonWasmHost.emscriptenContract(host, memory);
  if (mode === "wasm-gc") {
    if (contract.version !== 2)
      throw new Error(`expected wasm-gc host contract v2, got v${contract.version}`);
    if (memory.buffer.byteLength >= 268435456)
      throw new Error(`wasm-gc host unexpectedly reserved a fixed 256 MiB memory (${memory.buffer.byteLength})`);
  } else if (mode === "wasm32") {
    if (contract.version !== 1)
      throw new Error(`expected wasm32 host contract v1, got v${contract.version}`);
  }
  const program = new WebAssembly.Module(fs.readFileSync(overrideModulePath || path.join(bundle, "main.wasm")));
  if (mode === "expect-reject") {
    let rejected = false;
    try {
      await HaxeonWasmHost.instantiate(program, {emscripten: host, memory, contract});
    } catch (error) {
      if (!String(error.message).includes("contract v1")) throw error;
      rejected = true;
    }
    if (!rejected) throw new Error("expected v1 guest on v2 host to be rejected");
    console.log("REJECTED v1 on v2");
    return;
  }
  const {exports, unavailable} = await HaxeonWasmHost.instantiate(program, {emscripten: host, memory, contract});
  if (unavailable.includes("counter_native"))
    throw new Error("the host does not give the program counter_native");
  console.log(`counterStep(41) = ${exports["Main.counterStep"](41)}`);
  if (typeof exports["Main.counterSumLarge"] === "function")
    console.log(`counterSumLarge() = ${exports["Main.counterSumLarge"]()}`);
})().catch(error => {
  process.stderr.write(`${error && error.stack || error}\n`);
  process.exitCode = 1;
});
