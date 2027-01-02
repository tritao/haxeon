// Boots the playground's guest on the Emscripten native host, and carries its messages to the workers, the preview and
// the page around it.
import { module as guestUrl } from "./haxeon-build.js";
import { copyToClipboard, decodeQueryCode, decodeSharedHash, encodeProgram } from "./share-codec.js";
import { startWorkers } from "./worker-coordinator.js";
import { createPreview } from "./preview-host.js";

const canvas = document.querySelector("#canvas");
const status = document.querySelector("#status");
const enc = new TextEncoder();
const dec = new TextDecoder();

const query = new URLSearchParams(location.search);
const hasShellOverlay = query.get("shell") === "1";

const announce = (state) => {
  if (window.parent !== window && location.origin !== "null") {
    window.parent.postMessage({ type: "haxeon-app", state }, location.origin);
  }
};

const fail = (error) => {
  console.error("[playground fatal]", error, window.__lastHostStderr || "");
  if (!hasShellOverlay) {
    status.hidden = false;
    status.textContent = error && error.message ? error.message : String(error);
  }
  announce("failed");
};

const embedParam = query.get("embed");
const isEmbed = embedParam === "1" || embedParam === "true";
const autorunParam = query.get("autorun");
const hasAutorunParam = autorunParam !== null;
const isAutorun = autorunParam === "1" || autorunParam === "true";
const isAutoRunEnabled = autorunParam === "0" || autorunParam === "false" ? false : true;
const sampleParam = query.get("sample") || "";
const titleParam = query.get("title") || "";
const queryCodePromise = decodeQueryCode(query.get("code"), sampleParam);
const sharedInitialPromise = decodeSharedHash(location.hash);

const earlyMessages = [];
let guestExports = null;
let hostEmscripten = null;
let pendingInput = null;
let lastSnapshot = null;
let lastDownload = null;
let lastCopied = null;

function deliverToGuest(payload) {
  if (!guestExports) {
    earlyMessages.push(payload);
    return;
  }
  pendingInput = enc.encode(JSON.stringify(payload));
  try {
    guestExports["Main.bridgeDeliver"](pendingInput.length);
  } finally {
    pendingInput = null;
  }
  hostEmscripten?.haxeonWake?.();
}

const preview = createPreview({
  deliver: deliverToGuest,
  emscripten: () => hostEmscripten,
  copyText: copyToClipboard,
});
const workers = startWorkers({
  deliver: deliverToGuest,
  onUiProgram: (wasmBytes) => preview.run(wasmBytes),
  onRunSucceeded: () => preview.close(),
});

async function share(msg) {
  try {
    const hash = "#code=" + await encodeProgram(msg);
    history.replaceState(null, "", hash);
    let shareUrl = location.href;
    if (window.parent !== window && location.origin !== "null") {
      window.parent.postMessage({ type: "haxeon-hash", hash }, location.origin);
      try {
        const parentUrl = new URL(window.parent.location.href);
        parentUrl.hash = hash;
        shareUrl = parentUrl.href;
      } catch (_) {}
    }
    const copied = await copyToClipboard(shareUrl);
    deliverToGuest({ type: "toast", text: copied ? "Share link copied to clipboard" : "Share link saved in URL" });
  } catch (error) {
    deliverToGuest({ type: "toast", text: "Could not create share link" });
    console.error("[playground share]", error);
  }
}

async function openFull(msg) {
  try {
    const target = new URL("/playground/", location.origin);
    target.hash = "#code=" + await encodeProgram(msg);
    window.open(target.href, "_blank", "noopener");
  } catch (error) {
    console.error("[playground openFull]", error);
  }
}

async function copyCode(msg) {
  const text = String(msg.text || "");
  const label = typeof msg.label === "string" && msg.label.length > 0 ? msg.label : "code";
  lastCopied = { label, text };
  const copied = await copyToClipboard(text);
  deliverToGuest({ type: "toast", text: copied ? `Copied ${label} to clipboard` : "Clipboard copy unavailable" });
}

function sanitizeWasmFilename(raw) {
  const base = String(raw || "program")
    .replace(/\.wasm$/i, "")
    .replace(/[^a-zA-Z0-9._-]+/g, "-")
    .replace(/^-+|-+$/g, "");
  return `${base || "program"}.wasm`;
}

function downloadWasm(msg) {
  const bytes = workers.latestWasm();
  if (!bytes || bytes.byteLength === 0) {
    deliverToGuest({ type: "toast", text: "Compile or run first to download .wasm" });
    return;
  }
  const filename = sanitizeWasmFilename(msg.filename || msg.sampleId || "program");
  const blob = new Blob([bytes], { type: "application/wasm" });
  const url = URL.createObjectURL(blob);
  try {
    const link = document.createElement("a");
    link.href = url;
    link.download = filename;
    link.style.display = "none";
    document.body.appendChild(link);
    link.click();
    link.remove();
  } finally {
    setTimeout(() => URL.revokeObjectURL(url), 1000);
  }
  lastDownload = { filename, bytes: bytes.byteLength, gzipBytes: workers.latestWasmGzipBytes() };
  deliverToGuest({ type: "toast", text: `Downloaded ${filename}` });
}

function handleOutboundBridge(msg) {
  if (!msg || typeof msg !== "object") return;
  switch (msg.type) {
    case "previewLayout":
      preview.layout(msg);
      break;
    case "previewRestart":
      preview.restart();
      break;
    case "previewClose":
      preview.close();
      break;
    case "previewInput": {
      const { type, ...event } = msg;
      preview.input(event);
      break;
    }
    case "share":
      share(msg);
      break;
    case "openFull":
      openFull(msg);
      break;
    case "copyCode":
      copyCode(msg);
      break;
    case "downloadWasm":
      downloadWasm(msg);
      break;
    default:
      workers.send(msg);
  }
}

window.addEventListener("message", (event) => {
  if (event.origin !== location.origin) return;
  if (event.data && event.data.type === "haxeon-theme" && guestExports) {
    const isLight = event.data.theme === "light";
    preview.applyTheme(isLight ? "light" : "dark");
    guestExports["Main.setTheme"](isLight ? 1 : 0);
    hostEmscripten?.haxeonWake?.();
  }
});

window.haxeonPlayground = {
  snapshot() {
    if (!guestExports || typeof guestExports["Main.snapshot"] !== "function") return null;
    lastSnapshot = null;
    guestExports["Main.snapshot"]();
    return lastSnapshot;
  },
  controlBounds() {
    if (!guestExports || typeof guestExports["Main.controlBounds"] !== "function") return null;
    lastSnapshot = null;
    guestExports["Main.controlBounds"]();
    return lastSnapshot;
  },
  bounds(styleId) {
    if (typeof styleId !== "string" || styleId.length === 0) return null;
    const all = this.controlBounds();
    return all && Object.prototype.hasOwnProperty.call(all, styleId) ? all[styleId] : null;
  },
  sendWorkerMessage(msg) {
    handleOutboundBridge(msg);
  },
  previewStats() {
    return preview.stats();
  },
  wasmInfo() {
    const bytes = workers.latestWasm();
    return {
      bytes: bytes ? bytes.byteLength : 0,
      gzipBytes: workers.latestWasmGzipBytes(),
    };
  },
  lastDownload() {
    return lastDownload;
  },
  lastCopied() {
    return lastCopied;
  },
};

try {
  const hostUrl = new URL("./host/host.js", document.baseURI);
  let memory;
  const emscripten = await new Promise((resolve, reject) => {
    window.Module = {
      canvas,
      printErr(line) {
        console.error("[native host stderr]", line);
        window.__lastHostStderr = (window.__lastHostStderr ? window.__lastHostStderr + "\n" : "") + line;
      },
      instantiateWasm(imports, receiveInstance) {
        HaxeonWasmHost.instantiateEmscripten(new URL("host.wasm", hostUrl), imports)
          .then((result) => {
            memory = result.memory;
            receiveInstance(result.instance);
          })
          .catch(reject);
        return {};
      },
      onRuntimeInitialized() { resolve(window.Module); },
      onAbort(reason) {
        console.error("[native host abort]", reason, window.__lastHostStderr || "");
        reject(new Error(reason));
      },
    };
    const script = document.createElement("script");
    script.src = hostUrl;
    script.onerror = () => reject(new Error(`Could not load native host (${hostUrl})`));
    document.head.append(script);
  });
  hostEmscripten = emscripten;

  // PlaygroundHost.hxi borrows each buffer for one call. Memory can grow between calls.
  const readJson = (ptr, length) => JSON.parse(dec.decode(new Uint8Array(memory.buffer, ptr, length)));
  emscripten._playground_receive = (ptr, length) => {
    if (pendingInput?.length !== length) throw new Error("Invalid playground input length");
    new Uint8Array(memory.buffer, ptr, length).set(pendingInput);
  };
  emscripten._playground_send = (ptr, length) => {
    const message = readJson(ptr, length);
    // A handler may deliver a reply. Let the current guest call return first.
    queueMicrotask(() => handleOutboundBridge(message));
  };
  emscripten._playground_snapshot = (ptr, length) => {
    lastSnapshot = readJson(ptr, length);
  };

  const contract = HaxeonWasmHost.emscriptenContract(emscripten, memory);
  const guest = await HaxeonWasmHost.instantiate(guestUrl, {
    emscripten,
    memory,
    contract,
    args: HaxeonWasmHost.queryArguments(),
    print: (line) => console.log(line),
    printError(line) {
      console.error("[playground]", line);
    },
  });
  guestExports = guest.exports;
  guest.exports.main();
  deliverToGuest({ type: "previewMode", canvas: preview.inCanvas });

  const sharedInitial = await sharedInitialPromise;
  const queryCode = await queryCodePromise;
  const initialCode = sharedInitial || queryCode;
  if (isEmbed || hasAutorunParam || sampleParam || titleParam || initialCode) {
    const configMsg = {
      type: "configure",
      embed: isEmbed,
      autorun: isAutorun,
      autoRunEnabled: isAutoRunEnabled,
    };
    if (sampleParam) configMsg.sample = sampleParam;
    if (titleParam) configMsg.title = titleParam;
    if (initialCode && initialCode.files.length > 0) {
      configMsg.sampleId = initialCode.sampleId;
      configMsg.files = initialCode.files;
    }
    deliverToGuest(configMsg);
  }

  while (earlyMessages.length > 0) {
    deliverToGuest(earlyMessages.shift());
  }

  HaxeonWasmHost.runApp(
    guest.exports,
    {
      wakeOnDemand: true,
      onPresented() {
        canvas.dataset.ready = "1";
        status.hidden = true;
        announce("ready");
      },
      onError: fail,
    },
    emscripten
  );
} catch (error) {
  fail(error);
}
