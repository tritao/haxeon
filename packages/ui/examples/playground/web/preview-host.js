// A UI program runs in a worker of its own, with its own native host on an OffscreenCanvas, and the playground draws
// its frames inside its own canvas, under its popups. Where a worker cannot draw with WebGL2, preview-iframe-fallback.js
// is loaded to run it in a frame over the canvas instead. Either way a re-run keeps the old program on screen until the
// new one has a frame.

const POINTER_MOVE = 0;

/**
 * Passes on at most one value a frame. The first goes at once, so a lone event waits for nothing; those that follow
 * within the frame replace each other, and the last goes with the next.
 */
function perFrame(send) {
  let held = null;
  let open = false;
  const tick = () => {
    if (held === null) {
      open = false;
      return;
    }
    const value = held;
    held = null;
    send(value);
    requestAnimationFrame(tick);
  };
  return {
    push(value) {
      if (open) {
        held = value;
        return;
      }
      open = true;
      send(value);
      requestAnimationFrame(tick);
    },
    /** Sends what is held now, ahead of something that must follow it. */
    flush() {
      if (held === null) return;
      const value = held;
      held = null;
      send(value);
    },
    drop() {
      held = null;
    },
  };
}

/**
 * `deliver` takes the messages for the guest, `emscripten` answers the playground's native host, and `copyText` writes
 * the clipboard.
 */
export function createPreview({ deliver, emscripten, copyText }) {
  let inCanvas = typeof OffscreenCanvas === "function" && "transferToImageBitmap" in OffscreenCanvas.prototype;
  /** The fallback's module, once something needs it; calls chain on it, so they keep their order. */
  let fallback = null;
  let programWasm = null;
  let worker = null;
  let pendingWorker = null;
  let size = { width: 480, height: 360, scale: window.devicePixelRatio || 1 };
  let visible = false;
  let focused = false;
  /** The latest frame not yet handed to the playground. */
  let bitmap = null;
  let delivery = 0;
  /** Which of the playground's two images the last frame went to. */
  let slot = 1;
  const stats = { bootMs: 0, frames: 0, delivered: 0 };
  let bootStarted = 0;

  const status = (text) => deliver({ type: "previewStatus", text });
  const theme = () => (document.documentElement.dataset.theme === "light" ? "light" : "dark");

  const moves = perFrame((event) => worker?.postMessage({ type: "input", event }));
  const resizes = perFrame((next) => {
    worker?.postMessage({ type: "resize", size: next });
    pendingWorker?.postMessage({ type: "resize", size: next });
  });

  function withFallback(use) {
    fallback ??= import("./preview-iframe-fallback.js").then((module) => module.createIframePreview({
      section: document.querySelector("#preview"),
      deliver,
      status,
      theme,
      program: () => programWasm,
    }));
    fallback.then(use).catch((error) => {
      console.error("[preview]", error);
      deliver({ type: "toast", text: "Could not load the preview" });
    });
  }

  function applyTheme(next) {
    document.documentElement.dataset.theme = next;
    if (fallback) withFallback((frames) => frames.applyTheme(next));
  }

  function resize(width, height) {
    const next = {
      width: Math.max(1, Math.round(width)),
      height: Math.max(1, Math.round(height)),
      scale: window.devicePixelRatio || 1,
    };
    if (next.width === size.width && next.height === size.height && next.scale === size.scale) return;
    size = next;
    resizes.push(next);
  }

  window.addEventListener("resize", () => resize(size.width, size.height));

  function scheduleFrame() {
    if (delivery || !bitmap || !visible) return;
    delivery = requestAnimationFrame(() => {
      delivery = 0;
      if (!bitmap || !visible) return;
      slot = 1 - slot;
      // The native canvas uploads from here (nkcanvas_image_create_web_source). A source stays until the next frame
      // for its image replaces it, as the canvas may have to upload it again.
      const host = emscripten();
      const sources = host.nkImageSources || (host.nkImageSources = {});
      sources[slot + 1]?.close();
      sources[slot + 1] = bitmap;
      const { width, height } = bitmap;
      bitmap = null;
      stats.delivered++;
      deliver({ type: "previewFrame", slot, width, height });
    });
  }

  function releaseBitmaps() {
    bitmap?.close();
    bitmap = null;
    const sources = emscripten()?.nkImageSources;
    for (const source in sources) {
      sources[source].close();
      delete sources[source];
    }
  }

  function close() {
    pendingWorker?.terminate();
    pendingWorker = null;
    worker?.terminate();
    worker = null;
    focused = false;
    moves.drop();
    releaseBitmaps();
    if (fallback) withFallback((frames) => frames.close());
  }

  function handleWorker(source, data) {
    if (source !== worker && source !== pendingWorker) {
      data.bitmap?.close();
      return;
    }
    if (data.type === "frame") {
      if (source === pendingWorker) {
        worker?.terminate();
        worker = source;
        pendingWorker = null;
        stats.bootMs = performance.now() - bootStarted;
        status("Live preview");
      }
      stats.frames++;
      bitmap?.close();
      bitmap = data.bitmap;
      scheduleFrame();
    } else if (data.type === "cursor") {
      deliver({ type: "previewCursor", cursor: data.cursor });
    } else if (data.type === "clipboard") {
      copyText(data.text);
    } else if (data.type === "failed") {
      if (source === pendingWorker) {
        pendingWorker.terminate();
        pendingWorker = null;
      }
      status(data.message);
      deliver({ type: "toast", text: data.message });
    } else if (data.type === "unsupported") {
      console.warn("[preview]", data.message);
      close();
      inCanvas = false;
      deliver({ type: "previewMode", canvas: false });
      boot();
    }
  }

  function boot() {
    if (!inCanvas) {
      withFallback((frames) => frames.boot());
      return;
    }
    pendingWorker?.terminate();
    status(worker ? "Restarting preview…" : "Starting preview…");
    // The query is the program's arguments (haxeon-host.js, queryArguments).
    const next = new Worker(`./preview-worker.js?theme=${theme()}`);
    pendingWorker = next;
    bootStarted = performance.now();
    next.onmessage = (event) => handleWorker(next, event.data);
    next.onerror = (event) =>
      handleWorker(next, { type: "failed", message: event.message || "The UI program failed" });
    next.postMessage({ type: "boot", wasmBytes: programWasm, size });
  }

  function input(event) {
    if (event.input === "focus") focused = !!event.focused;
    if (event.input === "pointer" && event.kind === POINTER_MOVE) {
      moves.push(event);
      return;
    }
    moves.flush();
    // A program still starting gets the focus too, so that it has it when it takes over.
    if (event.input === "focus") pendingWorker?.postMessage({ type: "input", event });
    worker?.postMessage({ type: "input", event });
  }

  // The keys of a focused preview go to its program as the browser reports them. The playground keeps its shortcuts.
  function forwardKey(event, down) {
    if (!focused || !worker || event.isComposing || event.keyCode === 229) return;
    const shortcut = event.ctrlKey || event.metaKey;
    const key = event.key.toLowerCase();
    if (shortcut && !"acvxyz".includes(key)) return;
    if (shortcut && key === "v") {
      // Keeps the playground's host from cancelling the browser's own paste.
      event.stopPropagation();
      return;
    }
    input({
      input: "key",
      down: down ? 1 : 0,
      code: event.keyCode,
      location: event.location,
      mods: (event.shiftKey ? 1 : 0) | (event.ctrlKey ? 2 : 0) | (event.altKey ? 4 : 0) | (event.metaKey ? 8 : 0),
      repeat: event.repeat ? 1 : 0,
    });
    if (down && !shortcut && Array.from(event.key).length === 1) input({ input: "text", text: event.key });
  }
  window.addEventListener("keydown", (event) => forwardKey(event, true), true);
  window.addEventListener("keyup", (event) => forwardKey(event, false), true);
  window.addEventListener("paste", (event) => {
    if (!focused) return;
    const text = event.clipboardData?.getData("text/plain");
    if (!text) return;
    event.preventDefault();
    input({ input: "text", text });
  }, true);

  return {
    get inCanvas() {
      return inCanvas;
    },
    applyTheme,
    /** A `previewLayout` message. The guest's units are CSS pixels. */
    layout(msg) {
      const next = msg.light ? "light" : "dark";
      if (theme() !== next) applyTheme(next);
      if (!inCanvas) {
        withFallback((frames) => frames.layout(msg));
        return;
      }
      visible = !!msg.visible;
      if (!visible) focused = false;
      if (typeof msg.width === "number") resize(msg.width, msg.height);
      scheduleFrame();
    },
    /** Runs a newly compiled program. */
    run(wasmBytes) {
      programWasm = wasmBytes;
      boot();
    },
    restart: boot,
    close,
    input,
    /** For browser checks: how the in-canvas preview is doing. */
    stats() {
      return { inCanvas, visible, running: !!worker, ...stats };
    },
  };
}
