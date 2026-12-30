"use strict";

const assert = require("node:assert/strict");
const path = require("node:path");

function loadLspStatus() {
  try {
    return require(path.join(__dirname, "..", "src", "lspStatus.ts"));
  } catch (tsError) {
    try {
      return require(path.join(__dirname, "..", "dist", "lspStatus.js"));
    } catch {
      throw tsError;
    }
  }
}

const {
  WATCHED_FILE_PATTERNS,
  SLOW_START_WARNING_MS,
  createWatchedFileDeduplicator,
  detectWorkspaceManifests,
  formatServerMessage,
  isTimeoutMessage,
  recordStatusWarning,
  renderStatusBar,
  resolveServerCwd
} = loadLspStatus();

let passed = 0;
function test(name, fn) {
  fn();
  passed += 1;
  console.log(`PASS: ${name}`);
}

test("WATCHED_FILE_PATTERNS covers workspace.toml, haxeon.toml, haxeon.json, .hx, and .hxon", () => {
  for (const required of [
    "**/*.workspace.toml",
    "**/haxeon.toml",
    "**/haxeon.json",
    "**/*.hx",
    "**/*.hxon"
  ]) {
    assert.ok(WATCHED_FILE_PATTERNS.includes(required), `Missing watcher pattern: ${required}`);
  }
  assert.ok(SLOW_START_WARNING_MS >= 1000);
});

test("renderStatusBar formats Starting, Restarting, Ready, Stopped, and Error states with context", () => {
  const base = {
    serverPath: "/opt/homebrew/bin/haxeon",
    serverRealPath: "/opt/homebrew/Cellar/haxeon/0.3.0/bin/haxeon",
    serverArgs: ["lsp"],
    workspaceFolders: ["/Users/alice/monorepo"],
    manifests: ["app.workspace.toml", "haxeon.toml"],
    configuration: "desktop",
    warnings: []
  };

  const starting = renderStatusBar({...base, state: "starting"});
  assert.equal(starting.text, "$(sync~spin) Haxeon: Starting…");
  assert.match(starting.tooltip, /Starting…/);
  assert.match(starting.tooltip, /\/opt\/homebrew\/bin\/haxeon -> \/opt\/homebrew\/Cellar\/haxeon\/0\.3\.0\/bin\/haxeon/);
  assert.match(starting.tooltip, /Args: lsp/);
  assert.match(starting.tooltip, /Workspace: \/Users\/alice\/monorepo/);
  assert.match(starting.tooltip, /Manifests: app\.workspace\.toml, haxeon\.toml/);
  assert.match(starting.tooltip, /Configuration: desktop/);

  const restarting = renderStatusBar({...base, state: "restarting", detail: "manual command"});
  assert.equal(restarting.text, "$(sync~spin) Haxeon: Restarting…");
  assert.match(restarting.tooltip, /Detail: manual command/);

  const ready = renderStatusBar({...base, state: "ready"});
  assert.equal(ready.text, "$(check) Haxeon: Ready");
  assert.match(ready.tooltip, /Ready/);

  const readyWithWarn = renderStatusBar({
    ...base,
    state: "ready",
    warnings: ["Haxe project configuration: missing dependency foo"]
  });
  assert.equal(readyWithWarn.text, "$(warning) Haxeon: Ready");
  assert.match(readyWithWarn.tooltip, /Warnings:/);
  assert.match(readyWithWarn.tooltip, /missing dependency foo/);

  const stopped = renderStatusBar({...base, state: "stopped"});
  assert.equal(stopped.text, "$(circle-slash) Haxeon: Stopped");

  const error = renderStatusBar({...base, state: "error", detail: "spawn ENOENT"});
  assert.equal(error.text, "$(error) Haxeon: Error");
  assert.match(error.tooltip, /Detail: spawn ENOENT/);
  assert.match(error.tooltip, /Click to restart language server\./);
});

test("renderStatusBar explains monorepo workspaces with no root manifest", () => {
  const view = renderStatusBar({
    state: "starting",
    serverPath: "/usr/local/bin/haxeon",
    workspaceFolders: ["/Users/alice/huge-monorepo"],
    manifests: [],
    warnings: []
  });
  assert.match(view.tooltip, /Manifests: \(none at root; server searches subdirectories\)/);
});

test("detectWorkspaceManifests finds root TOML/JSON project and workspace manifests", () => {
  const tree = new Map([
    ["/repo-a", ["README.md", "haxeon.toml", "studio.workspace.toml", "src"]],
    ["/repo-b", ["haxeon.json", "legacy.workspace.json", "package.json"]]
  ]);
  const readDir = dir => {
    if (!tree.has(dir)) throw new Error("ENOENT");
    return tree.get(dir);
  };

  assert.deepEqual(
    detectWorkspaceManifests(["/repo-a"], readDir),
    ["haxeon.toml", "studio.workspace.toml"]
  );
  assert.deepEqual(
    detectWorkspaceManifests(["/repo-a", "/repo-b"], readDir),
    ["repo-a/haxeon.toml", "repo-a/studio.workspace.toml", "repo-b/haxeon.json", "repo-b/legacy.workspace.json"]
  );
  assert.deepEqual(detectWorkspaceManifests(["/missing"], readDir), []);
});

test("recordStatusWarning deduplicates, normalizes whitespace, and bounds list length", () => {
  let warnings = [];
  warnings = recordStatusWarning(warnings, "first\n  warning");
  warnings = recordStatusWarning(warnings, "second warning");
  warnings = recordStatusWarning(warnings, "first   warning");
  assert.deepEqual(warnings, ["second warning", "first warning"]);

  for (let i = 0; i < 6; i++) {
    warnings = recordStatusWarning(warnings, `msg-${i}`, 5);
  }
  assert.equal(warnings.length, 5);
  assert.deepEqual(warnings, ["msg-1", "msg-2", "msg-3", "msg-4", "msg-5"]);

  const long = recordStatusWarning([], "x".repeat(400));
  assert.equal(long[0].length, 240);
  assert.ok(long[0].endsWith("…"));
});

test("formatServerMessage maps LSP MessageType for showMessage and logMessage", () => {
  assert.deepEqual(
    formatServerMessage("showMessage", 1, "bad manifest"),
    {severity: "error", logLine: "[server error] bad manifest", recordAsWarning: true}
  );
  assert.deepEqual(
    formatServerMessage("showMessage", 2, "slow scan"),
    {severity: "warn", logLine: "[server warn] slow scan", recordAsWarning: true}
  );
  assert.deepEqual(
    formatServerMessage("logMessage", 1, "stack trace"),
    {severity: "error", logLine: "[lsp error] stack trace", recordAsWarning: true}
  );
  assert.deepEqual(
    formatServerMessage("logMessage", 3, "indexed 42 modules"),
    {severity: "info", logLine: "[lsp info] indexed 42 modules", recordAsWarning: false}
  );
  assert.deepEqual(
    formatServerMessage("logMessage", 5, "trace detail"),
    {severity: "debug", logLine: "[lsp debug] trace detail", recordAsWarning: false}
  );
});

test("createWatchedFileDeduplicator drops burst duplicates but allows later edits", () => {
  const shouldForward = createWatchedFileDeduplicator(50);
  const uri = "file:///Users/alice/monorepo/main.workspace.toml";
  assert.equal(shouldForward(uri, 2, 1000), true);
  assert.equal(shouldForward(uri, 2, 1010), false);
  assert.equal(shouldForward(uri, 1, 1010), true); // different event type
  assert.equal(shouldForward(uri, 2, 1060), true); // outside 50ms burst window
});

test("isTimeoutMessage detects timeout strings cleanly", () => {
  assert.equal(isTimeoutMessage("Request initialize timed out after 30000ms"), true);
  assert.equal(isTimeoutMessage("Initialization timeout"), true);
  assert.equal(isTimeoutMessage("spawn ENOENT"), false);
});

test("resolveServerCwd picks first workspace folder and undefined when empty", () => {
  assert.equal(resolveServerCwd(["/Users/alice/monorepo", "/Users/alice/other"]), "/Users/alice/monorepo");
  assert.equal(resolveServerCwd([]), undefined);
});

console.log(`All ${passed} tests passed.`);
