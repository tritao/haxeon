// Export the linked guest imports, plus the functions called directly by the browser shell. The memory contract's
// functions are the SDK host's own exports (cmake/sdk/haxeon_web_host.c).
const fs = require("fs");
const [guestPath, outputPath] = process.argv.slice(2);
if (!guestPath || !outputPath) throw new Error("usage: guest-host-exports.js GUEST_WASM OUTPUT_JSON");
const linked = new Set(["nativekit", "nativekit_gpu", "nativekit_ui"]);
const names = new Set([
  "_malloc", "_free", "_nk_last_error", "_nkgpu_last_error",
  "_nkui_showcase_diagnostic_message", "_nkui_showcase_diagnostic_breadcrumbs", "_nkui_showcase_diagnostic_stack"
]);
const guest = new WebAssembly.Module(fs.readFileSync(guestPath));
for (const entry of WebAssembly.Module.imports(guest))
  if (entry.kind === "function" && linked.has(entry.module)) names.add("_" + entry.name);
fs.writeFileSync(outputPath, JSON.stringify([...names].sort()) + "\n");
