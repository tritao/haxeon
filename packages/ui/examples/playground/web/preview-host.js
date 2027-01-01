// A UI program runs in a worker of its own, with its own native host on an OffscreenCanvas, and the playground draws
// its frames inside its own canvas, under its popups. Where a worker cannot draw with WebGL2, preview-iframe-fallback.js
// is loaded to run it in a frame over the canvas instead. Either way a re-run keeps the old program on screen until the
// new one has a frame.

const POINTER_MOVE = 0;
const CONTROL_KEYS = new Set([
  "Backspace",
  "Delete",
  "Enter",
  "Tab",
  "Escape",
  "ArrowLeft",
  "ArrowRight",
  "ArrowUp",
  "ArrowDown",
  "Home",
  "End",
  "PageUp",
  "PageDown",
]);
const PLAYGROUND_FN_KEYS = new Set(["f2", "f12"]);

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
  let rect = null;
  let visible = false;
  let focused = false;
  /** Visually hidden input bridged to the focused preview for mobile virtual keyboards & IME composition. */
  let imeInput = null;
  let composing = false;
  let ignorePostCompositionInput = false;
  let lastCommittedText = "";
  let forwardingToCanvas = false;
  /** The latest frame not yet handed to the playground. */
  let bitmap = null;
  let delivery = 0;
  /** Which of the playground's two images the last frame went to. */
  let slot = 1;
  const stats = { bootMs: 0, frames: 0, delivered: 0, textInputs: 0, lastText: "" };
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

  function positionImeInput(x, y) {
    if (!imeInput) return;
    const maxLeft = Math.max(0, (window.innerWidth || 1) - 2);
    const maxTop = Math.max(0, (window.innerHeight || 1) - 2);
    imeInput.style.left = `${Math.min(maxLeft, Math.max(0, Math.round(x)))}px`;
    imeInput.style.top = `${Math.min(maxTop, Math.max(0, Math.round(y)))}px`;
  }

  function sendSyntheticKey(code) {
    input({ input: "key", down: 1, code, location: 0, mods: 0, repeat: 0 });
    input({ input: "key", down: 0, code, location: 0, mods: 0, repeat: 0 });
  }

  function ensureImeInput() {
    if (imeInput || typeof document === "undefined" || !document.body) return imeInput;
    const el = document.createElement("input");
    el.type = "text";
    el.setAttribute("aria-label", "Live UI preview keyboard input");
    el.setAttribute("aria-hidden", "true");
    el.setAttribute("autocomplete", "off");
    el.setAttribute("autocorrect", "off");
    el.setAttribute("autocapitalize", "off");
    el.setAttribute("spellcheck", "false");
    el.autocomplete = "off";
    el.autocapitalize = "off";
    el.spellcheck = false;
    el.tabIndex = -1;
    el.dataset.previewIme = "1";
    el.style.position = "fixed";
    el.style.left = "0px";
    el.style.top = "0px";
    el.style.width = "1px";
    el.style.height = "1px";
    el.style.opacity = "0";
    el.style.pointerEvents = "none";
    el.style.border = "0";
    el.style.padding = "0";
    el.style.margin = "0";
    el.style.outline = "none";
    el.style.zIndex = "-1";
    el.style.fontSize = "16px";

    el.addEventListener("compositionstart", () => {
      composing = true;
      ignorePostCompositionInput = false;
    });
    el.addEventListener("compositionupdate", () => {
      composing = true;
    });
    el.addEventListener("compositionend", (event) => {
      composing = false;
      const text = event.data || el.value;
      el.value = "";
      if (!focused || !worker || !text) return;
      lastCommittedText = text;
      ignorePostCompositionInput = true;
      queueMicrotask(() => {
        ignorePostCompositionInput = false;
      });
      input({ input: "text", text });
    });
    el.addEventListener("beforeinput", (event) => {
      if (!focused || !worker || composing || event.isComposing) return;
      if (event.inputType === "deleteContentBackward") {
        event.preventDefault();
        sendSyntheticKey(8);
      } else if (event.inputType === "deleteContentForward") {
        event.preventDefault();
        sendSyntheticKey(46);
      } else if (event.inputType === "insertLineBreak" || event.inputType === "insertParagraph") {
        event.preventDefault();
        sendSyntheticKey(13);
      }
    });
    el.addEventListener("input", (event) => {
      if (composing || event.isComposing || event.inputType === "insertCompositionText") return;
      if (ignorePostCompositionInput) {
        ignorePostCompositionInput = false;
        if (
          event.inputType === "insertFromComposition" ||
          (typeof event.data === "string" && event.data === lastCommittedText) ||
          el.value === lastCommittedText ||
          el.value === ""
        ) {
          el.value = "";
          return;
        }
      }
      const text = typeof event.data === "string" ? event.data : el.value;
      el.value = "";
      if (!focused || !worker) return;
      if (event.inputType === "deleteContentBackward") {
        sendSyntheticKey(8);
        return;
      }
      if (event.inputType === "deleteContentForward") {
        sendSyntheticKey(46);
        return;
      }
      if (event.inputType === "insertLineBreak" || event.inputType === "insertParagraph") {
        sendSyntheticKey(13);
        return;
      }
      if (text) input({ input: "text", text });
    });
    el.addEventListener("blur", (event) => {
      if (!focused || !inCanvas || !visible || (!worker && !pendingWorker)) return;
      const next = event.relatedTarget;
      // The host canvas's accessibility bridge focuses the preview surface's projected node
      // after each frame; keep DOM focus on the preview IME input while the preview owns focus.
      if (next && typeof next.closest === "function" && next.closest('[id^="__nativekit_accessibility_"]')) {
        queueMicrotask(() => {
          if (focused && inCanvas && visible && (worker || pendingWorker) && document.activeElement !== el) {
            el.focus({ preventScroll: true });
          }
        });
      }
    });

    document.body.appendChild(el);
    imeInput = el;
    if (rect) positionImeInput(rect.x, rect.y);
    return imeInput;
  }

  function focusPreview(next) {
    focused = !!next;
    if (focused && inCanvas && visible && (worker || pendingWorker)) {
      const el = ensureImeInput();
      if (!el) return;
      if (rect) positionImeInput(rect.x, rect.y);
      el.removeAttribute("aria-hidden");
      if (document.activeElement !== el) el.focus({ preventScroll: true });
    } else if (imeInput) {
      composing = false;
      ignorePostCompositionInput = false;
      imeInput.value = "";
      imeInput.setAttribute("aria-hidden", "true");
      if (document.activeElement === imeInput) {
        imeInput.blur();
        const canvas = document.querySelector("#canvas");
        if (canvas) canvas.focus({ preventScroll: true });
      }
    }
  }

  function close() {
    pendingWorker?.terminate();
    pendingWorker = null;
    worker?.terminate();
    worker = null;
    focusPreview(false);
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
    if (event.input === "focus") focusPreview(event.focused);
    if (event.input === "text" && event.text) {
      stats.textInputs++;
      stats.lastText = event.text;
    }
    if (event.input === "pointer" && event.kind === POINTER_MOVE) {
      moves.push(event);
      return;
    }
    moves.flush();
    // A program still starting gets the focus too, so that it has it when it takes over.
    if (event.input === "focus") pendingWorker?.postMessage({ type: "input", event });
    worker?.postMessage({ type: "input", event });
  }

  function pointInPreview(event) {
    if (!inCanvas || !visible || (!worker && !pendingWorker) || !rect) return null;
    const canvas = document.querySelector("#canvas");
    if (!canvas || event.target !== canvas) return null;
    const bounds = canvas.getBoundingClientRect();
    const x = event.clientX - bounds.left;
    const y = event.clientY - bounds.top;
    if (x < rect.x || x > rect.x + rect.width || y < rect.y || y > rect.y + rect.height) return null;
    return { x: event.clientX, y: event.clientY };
  }

  window.addEventListener("pointerdown", (event) => {
    const hit = pointInPreview(event);
    if (!hit) return;
    const el = ensureImeInput();
    if (!el) return;
    positionImeInput(hit.x, hit.y);
    // Focus synchronously inside a touch/pen gesture so mobile Safari and Chrome open the virtual keyboard.
    if (event.pointerType === "touch" || event.pointerType === "pen") {
      el.removeAttribute("aria-hidden");
      if (document.activeElement !== el) el.focus({ preventScroll: true });
    }
  });
  window.addEventListener("pointerup", (event) => {
    const hit = pointInPreview(event);
    if (!hit || !focused) return;
    const el = ensureImeInput();
    if (!el) return;
    positionImeInput(hit.x, hit.y);
    // Clicking again inside an already-focused preview lets mousedown focus #canvas; restore the IME bridge.
    el.removeAttribute("aria-hidden");
    if (document.activeElement !== el) el.focus({ preventScroll: true });
  });

  // The keys of a focused preview go to its program as the browser reports them. The playground keeps its shortcuts.
  function forwardKey(event, down) {
    if (forwardingToCanvas) return;
    if (!focused || !worker || event.isComposing || event.keyCode === 229 || composing) return;
    if (down) ignorePostCompositionInput = false;
    const shortcut = event.ctrlKey || event.metaKey;
    const key = event.key.toLowerCase();
    const isPreviewShortcut = shortcut && "acvxyz".includes(key);
    const isPlaygroundShortcut = (shortcut && !isPreviewShortcut) || PLAYGROUND_FN_KEYS.has(key);
    if (isPlaygroundShortcut) {
      // The hidden IME input is a sibling of #canvas, so release preview focus and forward playground shortcuts to #canvas.
      if (imeInput && event.target === imeInput) {
        const canvas = document.querySelector("#canvas");
        if (canvas) {
          if (down) {
            event.preventDefault();
            focusPreview(false);
            worker?.postMessage({ type: "input", event: { input: "focus", focused: false } });
          }
          event.stopPropagation();
          forwardingToCanvas = true;
          try {
            canvas.dispatchEvent(new KeyboardEvent(event.type, {
              key: event.key,
              code: event.code,
              keyCode: event.keyCode,
              which: event.which || event.keyCode,
              location: event.location,
              ctrlKey: event.ctrlKey,
              shiftKey: event.shiftKey,
              altKey: event.altKey,
              metaKey: event.metaKey,
              repeat: event.repeat,
              bubbles: true,
              cancelable: true,
            }));
          } finally {
            forwardingToCanvas = false;
          }
        }
      }
      return;
    }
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
    if (imeInput && event.target === imeInput) {
      if (down && (shortcut || CONTROL_KEYS.has(event.key))) event.preventDefault();
      // Printable text on the focused IME input arrives via `input` / `compositionend` without duplicating keydown.
      return;
    }
    if (down && !shortcut && Array.from(event.key).length === 1) input({ input: "text", text: event.key });
  }
  window.addEventListener("keydown", (event) => forwardKey(event, true), true);
  window.addEventListener("keyup", (event) => forwardKey(event, false), true);
  window.addEventListener("paste", (event) => {
    if (!focused) return;
    const text = event.clipboardData?.getData("text/plain");
    if (!text) return;
    event.preventDefault();
    if (imeInput) imeInput.value = "";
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
      if (typeof msg.x === "number" && typeof msg.y === "number" &&
          typeof msg.width === "number" && typeof msg.height === "number") {
        rect = { x: msg.x, y: msg.y, width: msg.width, height: msg.height };
        positionImeInput(rect.x, rect.y);
      }
      if (!visible) focusPreview(false);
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
      return {
        inCanvas,
        visible,
        running: !!worker,
        focused,
        imeActive: !!imeInput && document.activeElement === imeInput,
        imeComposing: composing,
        rect: rect ? { ...rect } : null,
        ...stats,
      };
    },
  };
}
