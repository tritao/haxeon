"use strict";

// The language server's worker: LSP requests, workspace sync and stdlib reads. Compiling is `compiler-worker.js`'s, so
// a run never stalls typing.
importScripts("./worker-vfs.js");

let ready = false;
const pendingQueue = [];
let draining = false;
let activeNullSafety = "strict";
let lspInitialized = false;

function initServer(failure) {
  writeInputText("/stdlib");
  if (exp.init() !== 0) throw new Error(`${failure}: ${readOutputText()}`);
}

/** Loads the UI SDK when first wanted; true when the page has to initialize the new server again. */
async function ensureLspUi(msg) {
  if (!(await ensureUi(msg))) return false;
  initServer("LSP re-init failed");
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

  try {
    if (await ensureLspUi(msg) && msg.type === "lsp") {
      // The new server takes nothing before `initialize`; the reopened documents carry this text.
      if (msg.message.id !== undefined) {
        self.postMessage({ type: "lsp", message: { jsonrpc: "2.0", id: msg.message.id, result: null } });
      }
      return;
    }
  } catch (error) {
    self.postMessage({ type: "workerError", message: errorText(error) });
  }

  if (msg.type === "syncFiles") {
    try {
      syncWorkspaceFiles(msg.files || []);
    } catch (error) {
      self.postMessage({ type: "workerError", message: errorText(error) });
    }
    return;
  }

  if (msg.type === "setConfig") {
    try {
      const nextNs = msg.nullSafety || "strict";
      const nsChanged = nextNs !== activeNullSafety;
      activeNullSafety = nextNs;
      if (Array.isArray(msg.files)) syncWorkspaceFiles(msg.files);
      if (nsChanged) {
        writeVirtualFile("/workspace/haxeon.toml", buildManifestToml(activeNullSafety));
        initServer("LSP re-init failed");
        self.postMessage({ type: "workerReinitialized", nullSafety: activeNullSafety });
      }
    } catch (error) {
      self.postMessage({ type: "workerError", message: errorText(error) });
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
      self.postMessage({ type: "toast", text: errorText(error) });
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
      self.postMessage({ type: "workerError", message: errorText(error) });
    }
    return;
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
    await bootGuest(config, "lsp");
    initServer("LSP init failed");
    ready = true;
    self.postMessage({ type: "workerReady" });
    drainQueue();
  } catch (error) {
    self.postMessage({ type: "workerError", message: errorText(error) });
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
