// The preview for browsers whose workers cannot draw with WebGL2: the program runs in preview.html, a frame the page
// keeps over the canvas where the guest's `previewLayout` places it. preview-host.js imports this only when it needs it.

export function createIframePreview({ section, deliver, status, theme, program }) {
  let current = null;
  let pending = null;

  function handleMessage(source, data) {
    const isPending = pending && source === pending.contentWindow;
    const isCurrent = current && source === current.contentWindow;
    if (!isPending && !isCurrent) return;
    if (data.state === "listening" && isPending) {
      pending.contentWindow.postMessage({ type: "boot-ui", wasmBytes: program(), theme: theme() }, location.origin);
    } else if (data.state === "ready" && isPending) {
      const old = current;
      current = pending;
      pending = null;
      current.dataset.ready = "1";
      old?.remove();
      status("Live preview");
    } else if (data.state === "failed") {
      if (isPending) {
        pending.remove();
        pending = null;
      }
      const message = data.message || "The UI program failed";
      status(message);
      deliver({ type: "toast", text: message });
    }
  }

  window.addEventListener("message", (event) => {
    if (event.origin === location.origin && event.data?.type === "ui-preview") {
      handleMessage(event.source, event.data);
    }
  });

  return {
    applyTheme(next) {
      current?.contentWindow?.postMessage({ type: "preview-theme", theme: next }, location.origin);
      pending?.contentWindow?.postMessage({ type: "preview-theme", theme: next }, location.origin);
    },
    layout(msg) {
      if (typeof msg.width === "number") {
        section.style.left = `${msg.x}px`;
        section.style.top = `${msg.y}px`;
        section.style.width = `${msg.width}px`;
        section.style.height = `${msg.height}px`;
      }
      section.dataset.visible = msg.visible ? "1" : "0";
    },
    boot() {
      pending?.remove();
      const frame = document.createElement("iframe");
      frame.title = "Running UI program";
      frame.sandbox = "allow-scripts allow-same-origin";
      frame.src = `./preview.html?theme=${theme()}`;
      pending = frame;
      status(current ? "Restarting preview…" : "Starting preview…");
      section.append(frame);
    },
    close() {
      section.dataset.visible = "0";
      pending?.remove();
      pending = null;
      current?.remove();
      current = null;
    },
  };
}
