"use strict";

// Runs one UI program the playground compiled, against the same native host (`host/`) the playground itself runs on,
// drawing to an OffscreenCanvas. The page draws the frames inside its own canvas and sends the input back, so a program
// that loops or crashes takes only this worker with it.
importScripts("./haxeon-host.js");

const fail = (error) => {
  console.error("[preview]", error);
  self.postMessage({ type: "failed", message: String((error && error.message) || error) });
};
self.addEventListener("error", (event) => fail(event.error || event.message));
self.addEventListener("unhandledrejection", (event) => fail(event.reason));

// Input that arrives before the host has installed its hooks. Only the latest size matters.
let size = null;
let focused = false;
let input = null;
let booted = false;

function applyInput(event) {
  switch (event.input) {
    case "pointer":
      input.pointer(event.kind, event.x, event.y, event.button, 0, event.mods);
      break;
    case "wheel":
      input.wheel(event.x, event.y, event.dx, event.dy, 0, event.mods);
      break;
    case "key":
      input.key(event.down, event.code, event.location, event.mods, event.repeat);
      break;
    case "text":
      input.text(event.text);
      break;
    case "focus":
      input.focus(event.focused ? 1 : 0);
      break;
  }
}

async function boot(wasmBytes) {
  // Probed on a canvas of its own: the host's first getContext on the real one decides its attributes.
  if (!new OffscreenCanvas(1, 1).getContext("webgl2")) {
    self.postMessage({ type: "unsupported", message: "WebGL2 is unavailable in a worker" });
    return;
  }
  const canvas = new OffscreenCanvas(size.width, size.height);
  const module = await WebAssembly.compile(wasmBytes);
  let presented = 0;
  await HaxeonWasmHost.mountApp(module, canvas, {
    onHost(host) {
      host.nkOnCursor = (cursor) => self.postMessage({ type: "cursor", cursor });
      host.nkOnClipboard = (text) => self.postMessage({ type: "clipboard", text });
    },
    onFrame(exports) {
      const count = exports["haxeon.platform.app.BrowserHost.frameCount"]?.(true);
      if (count === presented) return;
      presented = count;
      const bitmap = canvas.transferToImageBitmap();
      self.postMessage({ type: "frame", bitmap }, [bitmap]);
    },
    onStopped() { fail("The program quit"); },
    onError: fail,
  });
  input = self.Module.nkInput;
  if (!input) throw new Error("The native host has no worker input");
  input.resize(size.width, size.height, size.scale);
  input.focus(focused ? 1 : 0);
}

self.onmessage = (event) => {
  const message = event.data;
  if (message.type === "boot") {
    size = message.size;
    if (booted) return;
    booted = true;
    boot(message.wasmBytes).catch(fail);
  } else if (message.type === "resize") {
    size = message.size;
    input?.resize(size.width, size.height, size.scale);
  } else if (message.type === "input") {
    if (message.event.input === "focus") focused = message.event.focused;
    if (input) applyInput(message.event);
  }
};
