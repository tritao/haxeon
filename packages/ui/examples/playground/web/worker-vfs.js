"use strict";

// What the LSP and compiler workers share: the Wasm-GC guest (`editor.lsp.WebLspMain`), its byte exchange and virtual
// file system, and the UI SDK archive.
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

let guest = null;
let exp = null;
let uiLoaded = false;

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
  const safeMode =
    nullSafety === "off" || nullSafety === "strict-threaded" ? nullSafety : "strict";
  return [
    "version = 1",
    'entry = "Main"',
    'sourceRoots = ["src"]',
    'target = "wasm32"',
    `nullSafety = "${safeMode}"`,
    "",
  ].join("\n");
}

const workspaceFiles = new Set(["Main.hx"]);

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

const UI_IMPORT = /^\s*(?:import|using)\s+haxeon\.(?:ui|canvas|platform)\b/m;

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

async function readGzippedWithMeta(response) {
  const bytes = new Uint8Array(await response.arrayBuffer());
  // A server that sends Content-Encoding has already inflated it.
  if (bytes[0] !== 0x1f || bytes[1] !== 0x8b) return { bytes, gzipBytes: 0 };
  const stream = new Blob([bytes]).stream().pipeThrough(new DecompressionStream("gzip"));
  return {
    bytes: new Uint8Array(await new Response(stream).arrayBuffer()),
    gzipBytes: bytes.byteLength,
  };
}

async function readGzipped(response) {
  return (await readGzippedWithMeta(response)).bytes;
}

async function fetchUiSdk() {
  const gz = await fetch("./ui-sdk.hxpack.gz");
  if (gz.ok) return readGzipped(gz);
  const raw = await fetch("./ui-sdk.hxpack");
  if (!raw.ok) throw new Error(`Failed to fetch the UI SDK (${raw.status})`);
  return new Uint8Array(await raw.arrayBuffer());
}

/** Loads the UI SDK the first time it is wanted; true when this call did. */
async function ensureUi(msg) {
  if (uiLoaded || !wantsUi(msg)) return false;
  writeInputBytes(await fetchUiSdk());
  if (exp.loadArchive() < 0) throw new Error(`Failed to load the UI SDK: ${readOutputText()}`);
  writeInputText("/ui-sdk/config.json");
  if (exp.enableUi() !== 0) throw new Error(`Failed to enable the UI SDK: ${readOutputText()}`);
  uiLoaded = true;
  return true;
}

/** Instantiates the guest from the module and stdlib pack the page fetched, with a minimal workspace. */
async function bootGuest({ wasmModule, stdlibPack }, label) {
  const alloc = makeAllocator(() => guest);
  const host = await HaxeonWasmHost.instantiate(wasmModule, {
    print: () => {},
    printError: (line) => console.error(`[haxeon-${label}]`, line),
    ...alloc,
  });
  guest = host.exports;
  guest.main();

  exp = {};
  for (const [k, v] of Object.entries(guest)) {
    if (typeof v === "function") {
      exp[k.replace(/^editor\.lsp\.WebLspMain\./, "")] = v;
    }
  }

  writeInputBytes(new Uint8Array(stdlibPack));
  if (exp.loadArchive() < 0) throw new Error(`Failed to load stdlib archive: ${readOutputText()}`);

  writeVirtualFile("/workspace/haxeon.toml", buildManifestToml("strict"));
  writeVirtualFile("/workspace/src/Main.hx", "function main():Void {}\n");
}

function errorText(error) {
  return String(error && error.message || error);
}
