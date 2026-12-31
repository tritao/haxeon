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

  const runWaiting = () => Array.from(compilerJobs.values()).some((job) => job.type === "run");

  function postJob(type, request, recompile = false) {
    const id = ++nextJobId;
    compilerJobs.set(id, {
      type, request, recompile, intent: compileIntent, key: programKey(request), ui: wantsUi(request),
    });
    compilerWorker.postMessage({ ...request, type, id, recompile });
  }

  /** Abandons a UI compile of another program, unless a run is waiting on the worker. */
  function cancelStaleCompile(request) {
    const jobs = Array.from(compilerJobs.values());
    const key = programKey(request);
    if (runWaiting() || !jobs.some((job) => job.ui && job.key !== key)) return;
    compilerWorker.terminate();
    compilerJobs.clear();
    spawnCompiler();
    // The guest waits for an answer to each `warm` it sent.
    if (jobs.some((job) => job.type === "warm")) {
      deliver({ type: "warmResult", ok: false, compileMs: 0, ir: "" });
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
    cancelStaleCompile(request);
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
    compileIntent++;
    clearTimeout(prewarmTimer);
    cancelStaleCompile(request);
    if (wantsUi(request)) scheduleCompile(request, PREWARM_DELAY_MS, false);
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
      onUiProgram(data.wasmBytes);
      deliver({
        type: "runResult", ok: true, preview: true, stdout: ["Running in the live preview."], stderr: [],
        compileMs: data.compileMs, runMs: 0, ir: data.ir,
      });
      return;
    }
    if (data.type === "runResult" && data.ok) onRunSucceeded();
    deliver(data);
  }

  function spawnCompiler() {
    compilerWorker = new Worker("./compiler-worker.js");
    compilerWorker.onmessage = (event) => handleCompilerMessage(event.data);
    compilerWorker.onerror = (event) => {
      compilerJobs.clear();
      deliver({ type: "runResult", ok: false, error: event.message || "Compiler worker failed" });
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
  };
}
