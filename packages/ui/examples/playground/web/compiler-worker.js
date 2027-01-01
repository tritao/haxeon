"use strict";

// The compiler's worker: one job at a time, `run`, `warm` (compile for the IR tab) or `prewarm` (compile ahead of a
// run). Each carries its whole program, so the page can replace this worker to abandon a compile nobody waits for.
importScripts("./worker-vfs.js");

/** The last UI compile, so running the same program again costs nothing. */
let uiCompiled = null;
let sampleManifest = null;

async function computeGzipByteLength(bytes) {
  if (!(bytes instanceof Uint8Array) || bytes.byteLength === 0) return 0;
  if (typeof CompressionStream !== "function") return 0;
  try {
    const stream = new Blob([bytes]).stream().pipeThrough(new CompressionStream("gzip"));
    const compressed = await new Response(stream).arrayBuffer();
    return compressed.byteLength;
  } catch (_) {
    return 0;
  }
}

async function ensureGzipBytes(compiled) {
  if (compiled.gzipBytes > 0) return compiled.gzipBytes;
  const gzipBytes = await computeGzipByteLength(compiled.wasm);
  compiled.gzipBytes = gzipBytes;
  if (compiled.ui && uiCompiled && uiCompiled.key === compiled.key) {
    uiCompiled.gzipBytes = gzipBytes;
  }
  return gzipBytes;
}

/** Everything a compile's result depends on, the UI SDK being loaded once. */
function compileKey(entry, nullSafety, warningsAsErrors, files) {
  const sources = files.map((f) => [f.path, f.text || ""]).sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0));
  return JSON.stringify([entry, nullSafety, warningsAsErrors, sources]);
}

/** `recompile` passes over the kept module, for the IR and the warm compiler a prebuilt one comes without. */
function compileUserProgram(job, recompile = false) {
  const { files, nullSafety, warningsAsErrors, entry } = job;
  syncWorkspaceFiles(files);
  const key = wantsUi(job) ? compileKey(entry, nullSafety, warningsAsErrors, files) : null;
  // A kept module answers even before the UI SDK is loaded, which a prebuilt one never needs.
  const ui = key !== null && (uiLoaded || (!recompile && uiCompiled !== null && uiCompiled.key === key));
  // The page takes the module's buffer, so each answer is a copy of the kept one.
  if (!recompile && ui && uiCompiled && uiCompiled.key === key) {
    return { rc: 0, wasm: uiCompiled.wasm.slice(), gzipBytes: uiCompiled.gzipBytes || 0, ir: uiCompiled.ir, ui, key };
  }
  writeInputText(JSON.stringify({ entry, target: "wasm32", nullSafety, warningsAsErrors, files, ui }));
  const rc = exp.compileWasm();
  if (rc === 0) {
    const wasm = readOutputBytes();
    let ir = "";
    if (typeof exp.lastIr === "function") {
      exp.lastIr();
      ir = readOutputText();
    }
    if (ui) uiCompiled = { key, wasm: wasm.slice(), gzipBytes: 0, ir };
    return { rc: 0, wasm, gzipBytes: 0, ir, ui, key };
  }
  return { rc, text: readOutputText() };
}

// The built-in UI samples come compiled (`site/scripts/build-playground-samples.mjs`), so running one unchanged answers
// at once.
function loadSampleManifest() {
  sampleManifest ||= fetch("./samples/manifest.json")
    .then((response) => (response.ok ? response.json() : {}))
    .catch(() => ({}));
  return sampleManifest;
}

/** Keeps the prebuilt module of `msg`'s program as the last UI compile; false when there is none for it. */
async function usePrebuilt(msg) {
  if (!wantsUi(msg)) return false;
  const { files, nullSafety, warningsAsErrors, entry } = msg;
  const key = compileKey(entry, nullSafety, warningsAsErrors, files);
  if (uiCompiled && uiCompiled.key === key) return uiCompiled.prebuilt === true;
  try {
    const candidates = Object.values(await loadSampleManifest()).filter((sample) =>
      sample.entry === entry && sample.nullSafety === nullSafety && sample.warningsAsErrors === warningsAsErrors);
    if (candidates.length === 0) return false;
    // As `build-playground-samples.mjs` hashes a sample's files.
    const digest = await crypto.subtle.digest("SHA-256", enc.encode(JSON.stringify(JSON.parse(key)[3])));
    const sha256 = Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join("");
    const sample = candidates.find((candidate) => candidate.sha256 === sha256);
    if (!sample) return false;
    const response = await fetch(`./${sample.file}`);
    if (!response.ok) return false;
    const loaded = await readGzippedWithMeta(response);
    uiCompiled = { key, wasm: loaded.bytes, gzipBytes: loaded.gzipBytes, ir: "", prebuilt: true };
    return true;
  } catch (error) {
    console.warn("[haxeon-compiler] prebuilt sample unavailable", error);
    return false;
  }
}

/** Runs a console program's module and collects what it prints. */
async function runConsole(wasm) {
  const stdout = [];
  const stderr = [];
  let userGuest = null;
  const userAlloc = makeAllocator(() => userGuest);
  const tRun = performance.now();
  const userModule = await WebAssembly.compile(wasm);
  const userHost = await HaxeonWasmHost.instantiate(userModule, {
    print: (line) => {
      if (stdout.length < 500) stdout.push(line);
    },
    printError: (line) => {
      if (stderr.length < 200) stderr.push(line);
    },
    ...userAlloc,
  });
  userGuest = userHost.exports;
  let ok = true;
  try {
    userGuest.main();
    userHost.flush();
  } catch (error) {
    userHost.flush();
    if (error instanceof HaxeonWasmHost.HaxeonExit) {
      if (error.code !== 0) {
        ok = false;
        stderr.push(`Exited with status ${error.code}`);
      }
    } else if (error instanceof WebAssembly.Exception) {
      ok = false;
      stderr.push(HaxeonWasmHost.uncaughtText(userGuest, error) ?? "Uncaught exception");
    } else {
      ok = false;
      stderr.push(String(error && error.message || error));
    }
  }
  return { ok, stdout, stderr, runMs: Math.round(performance.now() - tRun) };
}

async function run(job) {
  const tCompile = performance.now();
  const meta = { runSeq: job.runSeq || 0, auto: !!job.auto };
  try {
    const compiled = compileUserProgram(job);
    const compileMs = Math.round(performance.now() - tCompile);
    if (compiled.rc === 1) {
      const parsed = JSON.parse(compiled.text);
      self.postMessage({ type: "runResult", ...meta, ok: false, compileMs, diagnostics: parsed.diagnostics || [] });
    } else if (compiled.rc !== 0) {
      self.postMessage({ type: "runResult", ...meta, ok: false, compileMs, error: compiled.text });
    } else if (compiled.ui) {
      // A UI program needs a canvas and the native host: the page boots it in its preview frame.
      const wasmGzipBytes = await ensureGzipBytes(compiled);
      const wasmBytes = compiled.wasm.buffer;
      self.postMessage(
        {
          type: "run-ui",
          ...meta,
          wasmBytes,
          wasmGzipBytes,
          compileMs,
          ir: compiled.ir,
        },
        [wasmBytes]
      );
    } else {
      const [result, wasmGzipBytes] = await Promise.all([
        runConsole(compiled.wasm),
        ensureGzipBytes(compiled),
      ]);
      const wasmBytes = compiled.wasm.buffer;
      self.postMessage(
        {
          type: "runResult",
          ...meta,
          ...result,
          compileMs,
          ir: compiled.ir,
          wasmBytes,
          wasmGzipBytes,
        },
        [wasmBytes]
      );
    }
  } catch (error) {
    self.postMessage({
      type: "runResult",
      ...meta,
      ok: false,
      compileMs: Math.round(performance.now() - tCompile),
      error: errorText(error),
    });
  }
}

async function warm(job, prebuilt) {
  // A prebuilt module has no IR yet, but already has `.wasm` bytes and compressed size for download/badge.
  if (prebuilt) {
    if (uiCompiled && uiCompiled.wasm) {
      const wasmGzipBytes = uiCompiled.gzipBytes > 0
        ? uiCompiled.gzipBytes
        : (uiCompiled.gzipBytes = await computeGzipByteLength(uiCompiled.wasm));
      const wasmBytes = uiCompiled.wasm.slice().buffer;
      self.postMessage(
        {
          type: "warmResult",
          ok: true,
          compileMs: 0,
          ir: "",
          wasmBytes,
          wasmGzipBytes,
        },
        [wasmBytes]
      );
    } else {
      self.postMessage({ type: "warmResult", ok: true, compileMs: 0, ir: "" });
    }
    return;
  }
  const tCompile = performance.now();
  let compiled = null;
  try {
    compiled = compileUserProgram(job);
  } catch (error) {
    console.warn("[haxeon-compiler] warm-up failed", error);
  }
  const compileMs = Math.round(performance.now() - tCompile);
  if (compiled && compiled.rc === 0) {
    const wasmGzipBytes = await ensureGzipBytes(compiled);
    const wasmBytes = compiled.wasm.buffer;
    self.postMessage(
      {
        type: "warmResult",
        ok: true,
        compileMs,
        ir: compiled.ir,
        wasmBytes,
        wasmGzipBytes,
      },
      [wasmBytes]
    );
  } else {
    self.postMessage({ type: "warmResult", ok: false, compileMs });
  }
}

async function prewarm(job, prebuilt) {
  if (prebuilt) return;
  try {
    const tCompile = performance.now();
    // A program that does not compile is reported when it is run.
    const compiled = compileUserProgram(job, job.recompile);
    // A recompile fills in the IR that the prebuilt answer came without.
    if (compiled && compiled.rc === 0) {
      if (job.recompile) {
        const compileMs = Math.round(performance.now() - tCompile);
        const wasmGzipBytes = await ensureGzipBytes(compiled);
        const wasmBytes = compiled.wasm.buffer;
        self.postMessage(
          {
            type: "warmResult",
            ok: true,
            compileMs,
            ir: compiled.ir,
            wasmBytes,
            wasmGzipBytes,
          },
          [wasmBytes]
        );
      } else if (compiled.ui) {
        await ensureGzipBytes(compiled);
      }
    }
  } catch (error) {
    console.warn("[haxeon-compiler] pre-warm failed", error);
  }
}

async function handleJob(job) {
  // The UI SDK is loaded only for a compile that has to be made, which a prebuilt sample is not.
  const prebuilt = !job.recompile && await usePrebuilt(job);
  try {
    if (!prebuilt) await ensureUi(job);
  } catch (error) {
    self.postMessage({ type: "workerError", message: errorText(error) });
  }
  if (job.type === "run") await run(job);
  else if (job.type === "warm") await warm(job, prebuilt);
  else if (job.type === "prewarm") await prewarm(job, prebuilt);
  self.postMessage({ type: "jobDone", id: job.id, prebuilt });
}

let booted;
/** Jobs run in arrival order, the first of them once the guest is up. */
let queue = new Promise((resolve) => { booted = resolve; });

self.onmessage = (event) => {
  const msg = event.data;
  if (msg.type !== "boot") {
    queue = queue.then(() => handleJob(msg)).catch((error) => {
      self.postMessage({ type: "workerError", message: errorText(error) });
    });
    return;
  }
  bootGuest(msg, "compiler").then(() => {
    loadSampleManifest();
    self.postMessage({ type: "compilerReady" });
    booted();
  }).catch((error) => {
    self.postMessage({ type: "workerError", message: errorText(error) });
  });
};
