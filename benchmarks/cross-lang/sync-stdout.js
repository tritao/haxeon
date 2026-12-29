// Standard output for the Wasm hosts, written synchronously: a guest never yields, so process.stdout.write to a pipe
// would keep the whole output in memory until it returned, which the run's peak RSS would then count.
"use strict";
const fs = require("fs");

const idle = new Int32Array(new SharedArrayBuffer(4));
let pending = "";

const writeBytes = bytes => {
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
// Writes what print has collected.
const flush = () => {
  const bytes = Buffer.from(pending);
  pending = "";
  writeBytes(bytes);
};

module.exports = {
  flush,
  // Collects lines into blocks.
  print: line => {
    pending += line + "\n";
    if (pending.length >= 65536) flush();
  },
  // Bytes the program writes itself, after any lines it printed before them.
  write: bytes => {
    if (pending.length) flush();
    writeBytes(bytes);
  }
};
