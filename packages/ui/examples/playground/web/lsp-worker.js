"use strict";

importScripts("./haxeon-host.js");

const enc = new TextEncoder();
const dec = new TextDecoder();

function makeAllocator(getGuest) {
  const PAGE = 65536;
  const free = [];
  const sizes = new Map();
  return {
    allocate(size) {
      const guest = getGuest();
      if (!guest || !guest.memory || size <= 0) return 0;
      size = Math.ceil(size / 8) * 8;
      let index = free.findIndex((b) => b.size >= size);
      if (index < 0) {
        const pages = Math.ceil(size / PAGE);
        let base;
        try {
          base = guest.memory.grow(pages) * PAGE;
        } catch (error) {
          if (error instanceof RangeError) return 0;
          throw error;
        }
        index = free.push({ address: base, size: pages * PAGE }) - 1;
      }
      const block = free[index];
      const address = block.address;
      if (block.size > size) {
        block.address += size;
        block.size -= size;
      } else {
        free.splice(index, 1);
      }
      sizes.set(address, size);
      return address;
    },
    release(address) {
      const size = sizes.get(address);
      if (size === undefined) return;
      sizes.delete(address);
      free.push({ address, size });
      free.sort((a, b) => a.address - b.address);
      for (let i = free.length - 1; i > 0; i--) {
        if (free[i - 1].address + free[i - 1].size === free[i].address) {
          free[i - 1].size += free[i].size;
          free.splice(i, 1);
        }
      }
    },
  };
}

let lspGuest = null;
let exp = null;
let ready = false;
let role = "lsp";
const pendingQueue = [];
let draining = false;
const workspaceFiles = new Set(["Main.hx"]);
let activeNullSafety = "strict";
let activeWarningsAsErrors = false;

function writeInputBytes(buf) {
  exp.inputBegin(buf.length);
  const view = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
  let off = 0;
  for (; off + 4 <= buf.length; off += 4) {
    exp.inputWriteInt32(off, view.getInt32(off, true));
  }
  for (; off < buf.length; off++) {
    exp.inputWriteByte(off, buf[off]);
  }
}

function writeInputText(text) {
  writeInputBytes(enc.encode(text));
}

function readOutputBytes() {
  const len = exp.outputLength();
  const out = new Uint8Array(len);
  const view = new DataView(out.buffer);
  let off = 0;
  for (; off + 4 <= len; off += 4) {
    view.setInt32(off, exp.outputReadInt32(off), true);
  }
  for (; off < len; off++) {
    out[off] = exp.outputReadByte(off);
  }
  return out;
}

function readOutputText() {
  return dec.decode(readOutputBytes());
}

function writeVirtualFile(filePath, content) {
  const pb = enc.encode(filePath);
  const cb = enc.encode(content);
  const buf = new Uint8Array(4 + pb.length + cb.length);
  new DataView(buf.buffer).setInt32(0, pb.length, true);
  buf.set(pb, 4);
  buf.set(cb, 4 + pb.length);
  writeInputBytes(buf);
  const rc = exp.writeFile();
  if (rc !== 0) throw new Error(`writeFile(${filePath}) failed: ${readOutputText()}`);
}

function removeVirtualFile(filePath) {
  if (typeof exp.removeFile !== "function") return;
  writeInputText(filePath);
  exp.removeFile();
}

function buildManifestToml(nullSafety) {
  const safeMode = nullSafety === "off" || nullSafety === "warn" ? nullSafety : "strict";
  return [
    "version = 1",
    'entry = "Main"',
    'sourceRoots = ["src"]',
    'target = "wasm32"',
    `nullSafety = "${safeMode}"`,
    "",
  ].join("\n");
}

function syncWorkspaceFiles(files) {
  if (!Array.isArray(files)) return;
  const nextNames = new Set();
  for (const item of files) {
    if (!item || typeof item.path !== "string") continue;
    nextNames.add(item.path);
    writeVirtualFile(`/workspace/src/${item.path}`, item.text || "");
  }
  for (const oldPath of Array.from(workspaceFiles)) {
    if (!nextNames.has(oldPath)) {
      removeVirtualFile(`/workspace/src/${oldPath}`);
      workspaceFiles.delete(oldPath);
    }
  }
  for (const name of nextNames) workspaceFiles.add(name);
}

function schedulePrewarm(msg) {
  if (role !== "compiler") return;
  clearTimeout(prewarmTimer);
  prewarmTimer = null;
  clearTimeout(backgroundWarmTimer);
  if (!Array.isArray(msg.files) || msg.files.length === 0 || !wantsUi(msg)) return;
  prewarmTimer = setTimeout(() => {
    prewarmTimer = null;
    // A waiting run compiles the program itself.
    if (pendingQueue.some((next) => next && next.type === "run")) return;
    pendingQueue.push({ type: "prewarm", files: msg.files });
    drainQueue();
  }, PREWARM_DELAY_MS);
}

/** Everything a compile's result depends on, the UI SDK being loaded once. */
function compileKey(entry, nullSafety, warningsAsErrors, files) {
  const sources = files.map((f) => [f.path, f.text || ""]).sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0));
  return JSON.stringify([entry, nullSafety, warningsAsErrors, sources]);
}

/** What a message asks to compile: its files and settings, with the worker's own for those it leaves out. */
function compileRequest(msg) {
  return {
    files: Array.isArray(msg.files) && msg.files.length > 0
      ? msg.files
      : [{ path: "Main.hx", text: msg.code || "" }],
    nullSafety: msg.nullSafety || activeNullSafety,
    warningsAsErrors: typeof msg.warningsAsErrors === "boolean" ? msg.warningsAsErrors : activeWarningsAsErrors,
    entry: msg.entry || "Main",
  };
}

/** `recompile` passes over the kept module, for the IR and the warm compiler a prebuilt one comes without. */
function compileUserProgram(msg, recompile = false) {
  const { files, nullSafety, warningsAsErrors, entry } = compileRequest(msg);
  syncWorkspaceFiles(files);
  const key = wantsUi({ ...msg, files }) ? compileKey(entry, nullSafety, warningsAsErrors, files) : null;
  // A kept module answers even before the UI SDK is loaded, which a prebuilt one never needs.
  const ui = key !== null && (uiLoaded || (!recompile && uiCompiled !== null && uiCompiled.key === key));
  // The page takes the module's buffer, so each answer is a copy of the kept one.
  if (!recompile && ui && uiCompiled && uiCompiled.key === key) {
    return { rc: 0, wasm: uiCompiled.wasm.slice(), ir: uiCompiled.ir, ui };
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
    if (ui) uiCompiled = { key, wasm: wasm.slice(), ir };
    return { rc: 0, wasm, ir, ui };
  }
  return { rc, text: readOutputText() };
}

const UI_IMPORT = /^\s*(?:import|using)\s+haxeon\.(?:ui|canvas|platform)\b/m;
let uiLoaded = false;
let lspInitialized = false;

// A cold UI compile takes seconds, so the compiler worker starts one as soon as it is given a UI program, and keeps the
// last module a UI compile made so that running the same program again costs nothing.
const PREWARM_DELAY_MS = 250;
let prewarmTimer = null;
let uiCompiled = null;

/** Whether a message's sources import a UI package, or ask for UI mode. */
function wantsUi(msg) {
  if (msg.uiMode) return true;
  const texts = [msg.code, ...(Array.isArray(msg.files) ? msg.files.map((f) => f && f.text) : [])];
  if (msg.type === "lsp" && msg.message && msg.message.params) {
    const params = msg.message.params;
    texts.push(params.textDocument && params.textDocument.text);
    for (const change of params.contentChanges || []) texts.push(change.text);
  }
  return texts.some((text) => typeof text === "string" && UI_IMPORT.test(text));
}

async function readGzipped(response) {
  const bytes = new Uint8Array(await response.arrayBuffer());
  // A server that sends Content-Encoding has already inflated it.
  if (bytes[0] !== 0x1f || bytes[1] !== 0x8b) return bytes;
  const stream = new Blob([bytes]).stream().pipeThrough(new DecompressionStream("gzip"));
  return new Uint8Array(await new Response(stream).arrayBuffer());
}

async function fetchUiSdk() {
  const gz = await fetch("./ui-sdk.hxpack.gz");
  if (gz.ok) return readGzipped(gz);
  const raw = await fetch("./ui-sdk.hxpack");
  if (!raw.ok) throw new Error(`Failed to fetch the UI SDK (${raw.status})`);
  return new Uint8Array(await raw.arrayBuffer());
}

// The built-in UI samples come compiled (`site/scripts/build-playground-samples.mjs`), so running one unchanged answers
// at once. The compiler is warmed on it afterwards, as a compile under way holds back every run behind it: soon after a run,
// once its preview has booted; much later otherwise, as an autorun comes only when the language server is ready.
const WARM_AFTER_RUN_MS = 2000;
const WARM_BEFORE_RUN_MS = 15000;
let backgroundWarmTimer = null;
let sampleManifest = null;

function loadSampleManifest() {
  sampleManifest ||= fetch("./samples/manifest.json")
    .then((response) => (response.ok ? response.json() : {}))
    .catch(() => ({}));
  return sampleManifest;
}

/** Keeps the prebuilt module of `msg`'s program as the last UI compile; false when there is none for it. */
async function usePrebuilt(msg) {
  if (!Array.isArray(msg.files) || !wantsUi(msg)) return false;
  const { files, nullSafety, warningsAsErrors, entry } = compileRequest(msg);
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
    uiCompiled = { key, wasm: await readGzipped(response), ir: "", prebuilt: true };
    return true;
  } catch (error) {
    console.warn("[haxeon-compiler] prebuilt sample unavailable", error);
    return false;
  }
}

/** Compiles a program that was answered from its prebuilt module, so the next edit of it compiles warm. */
function scheduleBackgroundWarm(msg, delay) {
  clearTimeout(backgroundWarmTimer);
  backgroundWarmTimer = setTimeout(() => {
    pendingQueue.push({ ...msg, type: "backgroundWarm" });
    drainQueue();
  }, delay);
}

/** Loads the UI SDK the first time it is wanted; true when it did, so the language server was initialized anew. */
async function ensureUi(msg) {
  if (uiLoaded || !wantsUi(msg)) return false;
  writeInputBytes(await fetchUiSdk());
  if (exp.loadArchive() < 0) throw new Error(`Failed to load the UI SDK: ${readOutputText()}`);
  writeInputText("/ui-sdk/config.json");
  if (exp.enableUi() !== 0) throw new Error(`Failed to enable the UI SDK: ${readOutputText()}`);
  uiLoaded = true;
  if (role !== "lsp") return false;
  writeInputText("/stdlib");
  if (exp.init() !== 0) throw new Error(`LSP re-init failed: ${readOutputText()}`);
  // The page answers by initializing again and reopening its documents.
  // Before the page's first `initialize`, that request meets the new server and nothing needs repeating.
  if (!lspInitialized) return false;
  lspInitialized = false;
  self.postMessage({ type: "workerReinitialized", nullSafety: activeNullSafety });
  return true;
}

function uriToPath(uri) {
  if (typeof uri !== "string") return "";
  if (uri.startsWith("file://")) return decodeURIComponent(uri.slice("file://".length));
  return uri;
}

async function handleMessage(msg) {
  if (!msg || typeof msg !== "object") return;

  // The compiler worker loads the UI SDK only for a compile it has to make, which a prebuilt sample is not.
  let prebuilt = false;
  if (role === "compiler" && (msg.type === "run" || msg.type === "warm" || msg.type === "prewarm")) {
    prebuilt = await usePrebuilt(msg);
  }
  const needsSdk = !prebuilt && !(role === "compiler" && (msg.type === "syncFiles" || msg.type === "setConfig"));

  try {
    if (needsSdk && await ensureUi(msg) && msg.type === "lsp") {
      // The new server takes nothing before `initialize`; the reopened documents carry this text.
      if (msg.message.id !== undefined) {
        self.postMessage({ type: "lsp", message: { jsonrpc: "2.0", id: msg.message.id, result: null } });
      }
      return;
    }
  } catch (error) {
    self.postMessage({ type: "workerError", message: String(error && error.message || error) });
  }

  if (msg.type === "syncFiles") {
    try {
      syncWorkspaceFiles(msg.files || []);
      schedulePrewarm(msg);
    } catch (error) {
      self.postMessage({ type: "workerError", message: String(error && error.message || error) });
    }
    return;
  }

  if (msg.type === "setConfig") {
    try {
      const nextNs = msg.nullSafety || "strict";
      const nextWerror = !!msg.warningsAsErrors;
      const nsChanged = nextNs !== activeNullSafety;
      activeNullSafety = nextNs;
      activeWarningsAsErrors = nextWerror;
      if (Array.isArray(msg.files)) syncWorkspaceFiles(msg.files);
      if (nsChanged && role === "lsp") {
        writeVirtualFile("/workspace/haxeon.toml", buildManifestToml(activeNullSafety));
        writeInputText("/stdlib");
        if (exp.init() !== 0) {
          throw new Error(`LSP re-init failed: ${readOutputText()}`);
        }
        self.postMessage({ type: "workerReinitialized", nullSafety: activeNullSafety });
      }
      schedulePrewarm(msg);
    } catch (error) {
      self.postMessage({ type: "workerError", message: String(error && error.message || error) });
    }
    return;
  }

  if (msg.type === "readFile") {
    try {
      const filePath = uriToPath(msg.uri || msg.path || "");
      writeInputText(filePath);
      const rc = exp.readFile();
      if (rc !== 0) {
        self.postMessage({ type: "toast", text: `Could not open ${filePath}` });
        return;
      }
      const text = readOutputText();
      const shortPath = filePath.startsWith("/stdlib/")
        ? filePath.slice("/stdlib/".length)
        : filePath;
      self.postMessage({
        type: "stdlibFile",
        uri: msg.uri || `file://${filePath}`,
        path: shortPath,
        text,
        line: typeof msg.line === "number" ? msg.line : 0,
        character: typeof msg.character === "number" ? msg.character : 0,
      });
    } catch (error) {
      self.postMessage({ type: "toast", text: String(error && error.message || error) });
    }
    return;
  }

  if (msg.type === "lsp") {
    if (msg.message && msg.message.method === "initialize") lspInitialized = true;
    try {
      writeInputText(JSON.stringify(msg.message));
      const count = exp.handleLsp();
      if (count < 0) {
        self.postMessage({ type: "workerError", message: readOutputText() });
        return;
      }
      const responses = JSON.parse(readOutputText());
      for (const raw of responses) {
        self.postMessage({ type: "lsp", message: JSON.parse(raw) });
      }
    } catch (error) {
      self.postMessage({ type: "workerError", message: String(error && error.message || error) });
    }
    return;
  }

  if (msg.type === "prewarm") {
    if (prebuilt) {
      scheduleBackgroundWarm(msg, WARM_BEFORE_RUN_MS);
      return;
    }
    try {
      // A program that does not compile is reported when it is run.
      compileUserProgram(msg);
    } catch (error) {
      console.warn("[haxeon-compiler] pre-warm failed", error);
    }
    return;
  }

  if (msg.type === "backgroundWarm") {
    // A waiting run goes first; it schedules the warm-up again if it needs one.
    if (pendingQueue.some((next) => next && next.type === "run")) return;
    try {
      const tCompile = performance.now();
      const compiled = compileUserProgram(msg, true);
      if (compiled.rc === 0) {
        const compileMs = Math.round(performance.now() - tCompile);
        self.postMessage({ type: "warmResult", ok: true, compileMs, ir: compiled.ir });
      }
    } catch (error) {
      console.warn("[haxeon-compiler] background warm-up failed", error);
    }
    return;
  }

  if (msg.type === "warm") {
    // A prebuilt module has no IR: it follows once the background compile has made it.
    if (prebuilt) {
      self.postMessage({ type: "warmResult", ok: true, compileMs: 0, ir: "" });
      scheduleBackgroundWarm(msg, WARM_AFTER_RUN_MS);
      return;
    }
    const tCompile = performance.now();
    try {
      const compiled = compileUserProgram(msg);
      const compileMs = Math.round(performance.now() - tCompile);
      if (compiled.rc === 0) {
        self.postMessage({ type: "warmResult", ok: true, compileMs, ir: compiled.ir });
      } else {
        self.postMessage({ type: "warmResult", ok: false, compileMs });
      }
    } catch (_) {
      self.postMessage({ type: "warmResult", ok: false, compileMs: Math.round(performance.now() - tCompile) });
    }
    return;
  }

  if (msg.type === "run") {
    clearTimeout(prewarmTimer);
    prewarmTimer = null;
    clearTimeout(backgroundWarmTimer);
    const tCompile = performance.now();
    try {
      const compiled = compileUserProgram(msg);
      const compileMs = Math.round(performance.now() - tCompile);
      if (compiled.rc === 1) {
        const parsed = JSON.parse(compiled.text);
        self.postMessage({
          type: "runResult",
          ok: false,
          compileMs,
          diagnostics: parsed.diagnostics || [],
        });
        return;
      }
      if (compiled.rc !== 0) {
        self.postMessage({
          type: "runResult",
          ok: false,
          compileMs,
          error: compiled.text,
        });
        return;
      }

      if (compiled.ui) {
        // A UI program needs a canvas and the native host: the page boots it in its preview frame.
        const wasmBytes = compiled.wasm.buffer;
        self.postMessage({ type: "run-ui", wasmBytes, compileMs, ir: compiled.ir }, [wasmBytes]);
        if (prebuilt) scheduleBackgroundWarm(msg, WARM_AFTER_RUN_MS);
        return;
      }

      const stdout = [];
      const stderr = [];
      let userGuest = null;
      const userAlloc = makeAllocator(() => userGuest);
      const tRun = performance.now();
      const userModule = await WebAssembly.compile(compiled.wasm);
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
      const runMs = Math.round(performance.now() - tRun);
      self.postMessage({ type: "runResult", ok, stdout, stderr, compileMs, runMs, ir: compiled.ir });
    } catch (error) {
      self.postMessage({
        type: "runResult",
        ok: false,
        compileMs: Math.round(performance.now() - tCompile),
        error: String(error && error.message || error),
      });
    }
  }
}

function coalesceQueue() {
  const latestByMethod = new Map();
  const latestFullChangeByUri = new Map();
  for (let i = 0; i < pendingQueue.length; i++) {
    const msg = pendingQueue[i];
    if (!msg || msg.type !== "lsp" || !msg.message) continue;
    const m = msg.message.method;
    if (msg.message.id !== undefined) {
      if (
        m === "textDocument/hover" ||
        m === "textDocument/semanticTokens/full" ||
        m === "textDocument/completion" ||
        m === "textDocument/signatureHelp" ||
        m === "textDocument/inlayHint" ||
        m === "textDocument/codeLens"
      ) {
        latestByMethod.set(m, i);
      }
    } else if (m === "textDocument/didChange") {
      const params = msg.message.params;
      const uri = params && params.textDocument && params.textDocument.uri;
      const changes = params && params.contentChanges;
      if (
        typeof uri === "string" &&
        Array.isArray(changes) &&
        changes.length === 1 &&
        changes[0] &&
        changes[0].range === undefined
      ) {
        latestFullChangeByUri.set(uri, i);
      } else if (typeof uri === "string") {
        // Incremental change cannot simply overwrite earlier edits.
        latestFullChangeByUri.delete(uri);
      }
    } else if (m === "textDocument/didOpen" || m === "textDocument/didClose") {
      const uri = msg.message.params && msg.message.params.textDocument && msg.message.params.textDocument.uri;
      if (typeof uri === "string") latestFullChangeByUri.delete(uri);
    }
  }
  for (let i = pendingQueue.length - 1; i >= 0; i--) {
    const msg = pendingQueue[i];
    if (!msg || msg.type !== "lsp" || !msg.message) continue;
    const m = msg.message.method;
    if (msg.message.id !== undefined) {
      const uri = msg.message.params && msg.message.params.textDocument && msg.message.params.textDocument.uri;
      const supersededByMethod = latestByMethod.has(m) && latestByMethod.get(m) !== i;
      const supersededByEdit =
        typeof uri === "string" &&
        latestFullChangeByUri.has(uri) &&
        latestFullChangeByUri.get(uri) > i &&
        (m === "textDocument/hover" ||
          m === "textDocument/semanticTokens/full" ||
          m === "textDocument/completion" ||
          m === "textDocument/signatureHelp" ||
          m === "textDocument/inlayHint" ||
          m === "textDocument/codeLens");
      if (supersededByMethod || supersededByEdit) {
        self.postMessage({ type: "lsp", message: { jsonrpc: "2.0", id: msg.message.id, result: null } });
        pendingQueue.splice(i, 1);
      }
    } else if (m === "textDocument/didChange") {
      const uri = msg.message.params && msg.message.params.textDocument && msg.message.params.textDocument.uri;
      if (typeof uri === "string" && latestFullChangeByUri.has(uri) && latestFullChangeByUri.get(uri) > i) {
        pendingQueue.splice(i, 1);
      }
    }
  }
}

async function drainQueue() {
  if (draining || !ready) return;
  draining = true;
  try {
    while (pendingQueue.length > 0) {
      coalesceQueue();
      const next = pendingQueue.shift();
      if (next) await handleMessage(next);
      if (pendingQueue.length > 0) {
        await new Promise((resolve) => setTimeout(resolve, 0));
      }
    }
  } finally {
    draining = false;
    if (ready && pendingQueue.length > 0) drainQueue();
  }
}

async function bootWorker(config) {
  try {
    role = config && config.role ? config.role : "lsp";
    let wasmModule = config && config.wasmModule ? config.wasmModule : null;
    let packBytes = config && config.stdlibPack ? new Uint8Array(config.stdlibPack) : null;

    if (!wasmModule || !packBytes) {
      const [wasmResp, packResp] = await Promise.all([
        fetch("./haxeon-lsp.wasm"),
        fetch("./stdlib.hxpack"),
      ]);
      if (!wasmResp.ok) throw new Error(`Failed to fetch haxeon-lsp.wasm (${wasmResp.status})`);
      if (!packResp.ok) throw new Error(`Failed to fetch stdlib.hxpack (${packResp.status})`);
      const [wasmBuf, packBuf] = await Promise.all([
        wasmResp.arrayBuffer(),
        packResp.arrayBuffer(),
      ]);
      wasmModule = await WebAssembly.compile(wasmBuf);
      packBytes = new Uint8Array(packBuf);
    }

    const alloc = makeAllocator(() => lspGuest);
    const host = await HaxeonWasmHost.instantiate(wasmModule, {
      print: () => {},
      printError: (line) => console.error(`[haxeon-${role}]`, line),
      ...alloc,
    });
    lspGuest = host.exports;
    lspGuest.main();

    exp = {};
    for (const [k, v] of Object.entries(lspGuest)) {
      if (typeof v === "function") {
        exp[k.replace(/^editor\.lsp\.WebLspMain\./, "")] = v;
      }
    }

    writeInputBytes(packBytes);
    const loaded = exp.loadArchive();
    if (loaded < 0) throw new Error(`Failed to load stdlib archive: ${readOutputText()}`);

    writeVirtualFile("/workspace/haxeon.toml", buildManifestToml(activeNullSafety));
    writeVirtualFile("/workspace/src/Main.hx", "function main():Void {}\n");

    if (role === "lsp") {
      writeInputText("/stdlib");
      if (exp.init() !== 0) throw new Error(`LSP init failed: ${readOutputText()}`);
    }

    if (role === "compiler") loadSampleManifest();
    ready = true;
    self.postMessage({ type: role === "lsp" ? "workerReady" : "compilerReady" });
    drainQueue();
  } catch (error) {
    self.postMessage({
      type: "workerError",
      message: String(error && error.message || error),
    });
  }
}

self.onmessage = (event) => {
  const msg = event.data;
  if (msg && msg.type === "boot") {
    bootWorker(msg);
    return;
  }
  pendingQueue.push(msg);
  if (ready) drainQueue();
};
