// Runs one benchmark program compiled by `zena build --target zena-js` under Node, without @zena-lang/runtime:
//   node zena-wasm-host.js MODULE [ARGUMENT...]
// The arguments are numbers, passed to the exported `main`. Strings are JavaScript's own (Node's `js-string` builtins
// and imported string constants), so the imports below are all the programs need. Output goes to stdout through
// sync-stdout.js.
"use strict";
const fs = require("fs");
const stdout = require("./sync-stdout.js");
const [modulePath, ...args] = process.argv.slice(2);
let memory;
const imports = {
  console: {log_string: stdout.print},
  // What a number in a template literal becomes.
  "zena:host:number": {String},
  // The programs' own `@external` declarations.
  bench: {
    log_fixed: (value, digits) => stdout.print(value.toFixed(digits)),
    // Bytes of the program's linear memory, written before anything else can change them.
    write: (pointer, length) => stdout.write(new Uint8Array(memory.buffer, pointer, length))
  }
};

(async () => {
  const module = new WebAssembly.Module(fs.readFileSync(modulePath),
    {builtins: ["js-string"], importedStringConstants: "_"});
  const {exports} = await WebAssembly.instantiate(module, imports);
  memory = exports.memory;
  exports.main(...args.map(Number));
  stdout.flush();
})().catch(error => {
  console.error(error.stack ?? String(error));
  process.exitCode = 1;
});
