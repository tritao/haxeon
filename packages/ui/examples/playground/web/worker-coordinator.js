// The language server and the compiler, each in a worker: typing, completion and hover never wait for a compile, and
// both share one compiled WebAssembly.Module, fetched and compiled once.

// A compile blocks the compiler worker until it ends, seconds for a cold UI program. So the page schedules the
// compiles nobody asked for, and replaces the worker when one is in the way of a different program.
const UI_IMPORT = /^\s*(?:import|using)\s+haxeon\.(?:ui|canvas|platform)\b/m;
const PREWARM_DELAY_MS = 250;
// A prebuilt sample is compiled afterwards, so that its next edit compiles warm: soon after a run, once its preview
// has booted; much later otherwise, as an autorun comes only when the language server is ready.
const WARM_AFTER_RUN_MS = 2000;
const WARM_BEFORE_RUN_MS = 15000;

async function fetchMaybeGzipped(gzUrl, rawUrl) {
  const gzResp = await fetch(gzUrl);
  if (gzResp.ok) {
    const buf = await gzResp.arrayBuffer();
    const head = new Uint8Array(buf, 0, Math.min(3, buf.byteLength));
    if (head.length === 3 && head[0] === 0x1f && head[1] === 0x8b && head[2] === 0x08) {
      if (typeof DecompressionStream !== "function") {
        throw new Error(`Browser does not support DecompressionStream("gzip") for ${gzUrl}`);
      }
      return await new Response(
        new Blob([buf]).stream().pipeThrough(new DecompressionStream("gzip"))
      ).arrayBuffer();
    }
    return buf;
  }
  const rawResp = await fetch(rawUrl);
  if (!rawResp.ok) throw new Error(`Failed to fetch ${rawUrl} (${rawResp.status})`);
  return await rawResp.arrayBuffer();
}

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

/** A message's program in full: its files and settings, with `settings` for those it leaves out. */
function compileRequest(msg, settings) {
  return {
    files: Array.isArray(msg.files) && msg.files.length > 0
      ? msg.files
      : [{ path: "Main.hx", text: msg.code || "" }],
    nullSafety: msg.nullSafety || settings.nullSafety,
    warningsAsErrors: typeof msg.warningsAsErrors === "boolean" ? msg.warningsAsErrors : settings.warningsAsErrors,
    entry: msg.entry || "Main",
    uiMode: !!msg.uiMode,
    auto: !!msg.auto,
    runSeq: typeof msg.runSeq === "number" ? msg.runSeq : 0,
  };
}

function programKey({ entry, nullSafety, warningsAsErrors, files }) {
  const sources = files.map((f) => [f.path, f.text || ""]).sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0));
  return JSON.stringify([entry, nullSafety, warningsAsErrors, sources]);
}

function wantsUi(request) {
  return request.uiMode || request.files.some((f) => UI_IMPORT.test(f.text || ""));
}

/**
 * Boots both workers. `deliver` takes the messages for the guest, `onUiProgram` a compiled UI program's bytes, and
 * `onRunSucceeded` hears of a run that needs no preview. `send` takes the guest's messages for the workers.
 */
export function startWorkers({ deliver, onUiProgram, onRunSucceeded }) {
  const lspWorker = new Worker("./lsp-worker.js");
  let compilerWorker = null;
  let compilerBoot = null;
  const compilerJobs = new Map();
  const compileSettings = { nullSafety: "strict", warningsAsErrors: false };
  let compilerAnnounced = false;
  let nextJobId = 0;
  /** Counts what the page has asked for, so a late answer does not schedule work for a superseded program. */
  let compileIntent = 0;
  let prewarmTimer = null;
  let latestWasm = null;
  let latestWasmGzipBytes = 0;
  let latestWasmKey = null;
  let wasmEpoch = 0;
  let deliverChain = Promise.resolve();

  const runWaiting = () => Array.from(compilerJobs.values()).some((job) => job.type === "run");
  const manualRunWaiting = () => Array.from(compilerJobs.values()).some((job) => job.type === "run" && !job.auto);

  function queueDeliver(task) {
    deliverChain = deliverChain.then(task).catch((error) => {
      console.error("[playground coordinator]", error);
    });
  }

  function clearLatestWasmIfChanged(key) {
    if (latestWasmKey !== null && latestWasmKey !== key) {
      latestWasm = null;
      latestWasmGzipBytes = 0;
      latestWasmKey = null;
      wasmEpoch++;
    }
  }

  function postJob(type, request, recompile = false) {
    const id = ++nextJobId;
    compilerJobs.set(id, {
      type,
      request,
      recompile,
      auto: !!request.auto,
      intent: compileIntent,
      key: programKey(request),
      ui: wantsUi(request),
    });
    compilerWorker.postMessage({ ...request, type, id, recompile });
  }

  /**
   * Abandons a stale compile of another program when no manual run is waiting on the worker.
   * Cancels stale UI compiles and stale auto-runs so typing and fresh runs never wait behind old work.
   */
  function cancelStaleCompile(request, replacingRun = false) {
    const jobs = Array.from(compilerJobs.values());
    const key = programKey(request);
    if (manualRunWaiting()) return;
    const hasStaleUi = jobs.some((job) => job.ui && job.key !== key);
    const hasStaleAuto = jobs.some((job) => job.type === "run" && job.auto && job.key !== key);
    if (!hasStaleUi && !hasStaleAuto) return;
    compilerWorker.terminate();
    compilerJobs.clear();
    spawnCompiler();
    // The guest waits for an answer to each `warm` it sent.
    if (jobs.some((job) => job.type === "warm")) {
      queueDeliver(() => deliver({ type: "warmResult", ok: false, compileMs: 0, ir: "" }));
    }
    if (!replacingRun && jobs.some((job) => job.type === "run")) {
      queueDeliver(() => deliver({ type: "runCancelled" }));
    }
  }

  function scheduleCompile(request, delay, recompile) {
    clearTimeout(prewarmTimer);
    prewarmTimer = setTimeout(() => {
      // A waiting run compiles the program itself.
      if (!runWaiting()) postJob("prewarm", request, recompile);
    }, delay);
  }

  function requestCompile(msg) {
    const request = compileRequest(msg, compileSettings);
    compileIntent++;
    clearTimeout(prewarmTimer);
    cancelStaleCompile(request, msg.type === "run");
    postJob(msg.type, request);
  }

  /** The workspace or its settings changed: a UI program is compiled ahead of its run. */
  function schedulePrewarm(msg) {
    if (msg.type === "setConfig") {
      compileSettings.nullSafety = msg.nullSafety || "strict";
      compileSettings.warningsAsErrors = !!msg.warningsAsErrors;
    }
    if (!Array.isArray(msg.files) || msg.files.length === 0) return;
    const request = compileRequest(msg, compileSettings);
    clearLatestWasmIfChanged(programKey(request));
    compileIntent++;
    clearTimeout(prewarmTimer);
    cancelStaleCompile(request, false);
    if (wantsUi(request)) scheduleCompile(request, PREWARM_DELAY_MS, false);
  }

  async function recordWasm(wasmBuffer, precomputedGzipBytes, key) {
    if (!(wasmBuffer instanceof ArrayBuffer) || wasmBuffer.byteLength === 0) {
      return { wasmBytes: 0, wasmGzipBytes: 0 };
    }
    const bytes = new Uint8Array(wasmBuffer);
    const epoch = ++wasmEpoch;
    const gzipBytes =
      typeof precomputedGzipBytes === "number" && precomputedGzipBytes > 0
        ? precomputedGzipBytes
        : await computeGzipByteLength(bytes);
    if (epoch === wasmEpoch) {
      latestWasm = bytes;
      latestWasmGzipBytes = gzipBytes;
      latestWasmKey = key;
    }
    return { wasmBytes: bytes.byteLength, wasmGzipBytes: gzipBytes };
  }

  function activeJobKey() {
    const first = compilerJobs.values().next().value;
    return first ? first.key : null;
  }

  function handleCompilerMessage(data) {
    if (data.type === "jobDone") {
      const job = compilerJobs.get(data.id);
      compilerJobs.delete(data.id);
      if (job && data.prebuilt && job.intent === compileIntent) {
        scheduleCompile(job.request, job.type === "prewarm" ? WARM_BEFORE_RUN_MS : WARM_AFTER_RUN_MS, true);
      }
      return;
    }
    if (data.type === "compilerReady") {
      // A replacement worker is no news to the guest.
      if (compilerAnnounced) return;
      compilerAnnounced = true;
    }
    if (data.type === "run-ui") {
      const jobKey = activeJobKey();
      const rawBuffer = data.wasmBytes;
      // Boot the preview immediately so gzip sizing never delays the first frame.
      onUiProgram(rawBuffer);
      queueDeliver(async () => {
        const sizes = await recordWasm(rawBuffer, data.wasmGzipBytes, jobKey);
        deliver({
          type: "runResult",
          ok: true,
          preview: true,
          auto: !!data.auto,
          runSeq: data.runSeq || 0,
          stdout: ["Running in the live preview."],
          stderr: [],
          compileMs: data.compileMs,
          runMs: 0,
          ir: data.ir,
          ...sizes,
        });
      });
      return;
    }
    if (data.type === "runResult") {
      const jobKey = activeJobKey();
      const { wasmBytes: rawBuffer, wasmGzipBytes: precomputedGzip, ...rest } = data;
      queueDeliver(async () => {
        if (rest.ok) onRunSucceeded();
        const sizes = rawBuffer instanceof ArrayBuffer
          ? await recordWasm(rawBuffer, precomputedGzip, jobKey)
          : { wasmBytes: 0, wasmGzipBytes: 0 };
        deliver(sizes.wasmBytes > 0 ? { ...rest, ...sizes } : rest);
      });
      return;
    }
    if (data.type === "warmResult") {
      const jobKey = activeJobKey();
      const { wasmBytes: rawBuffer, wasmGzipBytes: precomputedGzip, ...rest } = data;
      queueDeliver(async () => {
        const sizes = rawBuffer instanceof ArrayBuffer
          ? await recordWasm(rawBuffer, precomputedGzip, jobKey)
          : { wasmBytes: 0, wasmGzipBytes: 0 };
        deliver(sizes.wasmBytes > 0 ? { ...rest, ...sizes } : rest);
      });
      return;
    }
    queueDeliver(() => deliver(data));
  }

  function spawnCompiler() {
    compilerWorker = new Worker("./compiler-worker.js");
    compilerWorker.onmessage = (event) => handleCompilerMessage(event.data);
    compilerWorker.onerror = (event) => {
      compilerJobs.clear();
      queueDeliver(() => deliver({ type: "runResult", ok: false, error: event.message || "Compiler worker failed" }));
    };
    // Not yet fetched for the first worker, which is booted when it is.
    if (compilerBoot) compilerWorker.postMessage(compilerBoot);
  }

  spawnCompiler();
  lspWorker.onmessage = (event) => deliver(event.data);
  lspWorker.onerror = (event) => deliver({ type: "workerError", message: event.message || "LSP worker failed" });

  (async () => {
    try {
      const [wasmBuf, packBuf] = await Promise.all([
        fetchMaybeGzipped("./haxeon-lsp.wasm.gz", "./haxeon-lsp.wasm"),
        fetchMaybeGzipped("./stdlib.hxpack.gz", "./stdlib.hxpack"),
      ]);
      const wasmModule = await WebAssembly.compile(wasmBuf);
      const boot = { type: "boot", wasmModule, stdlibPack: packBuf };
      lspWorker.postMessage(boot);
      compilerBoot = boot;
      compilerWorker.postMessage(boot);
    } catch (error) {
      deliver({ type: "workerError", message: String(error && error.message || error) });
    }
  })();

  return {
    send(msg) {
      if (msg.type === "run" || msg.type === "warm") {
        requestCompile(msg);
        return;
      }
      lspWorker.postMessage(msg);
      if (msg.type === "syncFiles" || msg.type === "setConfig") schedulePrewarm(msg);
    },
    latestWasm() {
      return latestWasm;
    },
    latestWasmGzipBytes() {
      return latestWasmGzipBytes;
    },
  };
}
