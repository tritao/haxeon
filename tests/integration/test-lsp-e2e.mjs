#!/usr/bin/env node
/**
 * Cross-platform end-to-end test for `haxeon lsp` over real stdio JSON-RPC.
 *
 * Exercises the exact wire protocol and URI conventions VS Code uses on Linux,
 * macOS, and Windows (including percent-encoded lowercase drive letters like
 * `file:///c%3A/...` and CRLF line endings):
 *   1. `initialize` / `initialized` + server capabilities
 *   2. `textDocument/didOpen` with a type error + unused import (CRLF)
 *   3. `textDocument/publishDiagnostics` (compiler error + `haxeon-lint` hint)
 *   4. `textDocument/hover` on a cross-module call (`Helper.greet`)
 *   5. `textDocument/definition` resolving to `src/Helper.hx`
 *   6. `textDocument/completion` after `Helper.`
 *   7. `textDocument/codeAction` returning a `quickfix` for `unused-imports`
 *   8. `textDocument/formatting`
 *   9. `textDocument/didChange` clearing the type error -> 0 error diagnostics
 *  10. `shutdown` + `exit` -> clean exit code 0
 *
 * Usage:
 *   node tests/integration/test-lsp-e2e.mjs [--haxeon <path>]
 */

import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, "..", "..");

function parseHaxeonBin() {
  const idx = process.argv.indexOf("--haxeon");
  if (idx >= 0 && process.argv[idx + 1]) return path.resolve(process.argv[idx + 1]);
  if (process.env.HAXEON_BIN) return path.resolve(process.env.HAXEON_BIN);
  if (process.platform === "win32") {
    const candidates = [
      path.join(repoRoot, "out", "sdk", "bin", "haxeon.exe"),
      path.join(repoRoot, "out", "cmake", "windows-msvc", "haxeon.exe"),
      path.join(repoRoot, "scripts", "haxeon.cmd"),
    ];
    for (const c of candidates) {
      if (fs.existsSync(c)) return c;
    }
    return "haxeon.exe";
  }
  const native = path.join(repoRoot, "out", "sdk", "bin", "haxeon");
  if (fs.existsSync(native)) return native;
  return path.join(repoRoot, "scripts", "haxeon");
}

/**
 * Formats a filesystem path as a VS Code-style `file:` URI.
 * On Windows, VS Code encodes `C:\foo\bar.hx` as `file:///c%3A/foo/bar.hx`.
 */
function toVsCodeFileUri(fsPath) {
  const url = pathToFileURL(fsPath).toString();
  if (process.platform !== "win32") return url;
  return url.replace(/^file:\/\/\/([A-Za-z]):/, (_, drive) => `file:///${drive.toLowerCase()}%3A`);
}

function normalizeUriForCompare(uri) {
  try {
    const decoded = decodeURIComponent(uri);
    return process.platform === "win32" ? decoded.toLowerCase() : decoded;
  } catch {
    return process.platform === "win32" ? uri.toLowerCase() : uri;
  }
}

class LspClient {
  constructor(command, args, cwd) {
    const needsShell = process.platform === "win32" && /\.(cmd|bat)$/i.test(command);
    const spawnCmd = needsShell && /\s/.test(command) && !/^".*"$/.test(command) ? `"${command}"` : command;
    this.child = spawn(spawnCmd, args, {
      cwd,
      stdio: ["pipe", "pipe", "pipe"],
      shell: needsShell,
      windowsHide: true,
      env: process.env,
    });
    this.buffer = Buffer.alloc(0);
    this.nextId = 1;
    this.pending = new Map();
    this.notifications = [];
    this.notificationWaiters = [];
    this.stderrChunks = [];
    this.exitPromise = new Promise((resolve, reject) => {
      this.child.on("error", reject);
      this.child.on("exit", (code, signal) => resolve({ code, signal }));
    });
    this.child.stderr.on("data", chunk => {
      this.stderrChunks.push(chunk.toString("utf8"));
    });
    this.child.stdout.on("data", chunk => this.#onData(chunk));
  }

  stderr() {
    return this.stderrChunks.join("");
  }

  #onData(chunk) {
    this.buffer = Buffer.concat([this.buffer, chunk]);
    while (true) {
      const headerEnd = this.buffer.indexOf("\r\n\r\n");
      if (headerEnd < 0) return;
      const headerText = this.buffer.subarray(0, headerEnd).toString("ascii");
      const match = /content-length:\s*(\d+)/i.exec(headerText);
      if (!match) {
        this.buffer = this.buffer.subarray(headerEnd + 4);
        continue;
      }
      const length = Number.parseInt(match[1], 10);
      const bodyStart = headerEnd + 4;
      if (this.buffer.length < bodyStart + length) return;
      const bodyText = this.buffer.subarray(bodyStart, bodyStart + length).toString("utf8");
      this.buffer = this.buffer.subarray(bodyStart + length);
      const message = JSON.parse(bodyText);
      this.#dispatch(message);
    }
  }

  #dispatch(message) {
    if (message.id !== undefined && this.pending.has(message.id)) {
      const { resolve, reject, timer } = this.pending.get(message.id);
      this.pending.delete(message.id);
      clearTimeout(timer);
      if (message.error) {
        reject(new Error(`LSP error (${message.error.code}): ${message.error.message}`));
      } else {
        resolve(message.result);
      }
      return;
    }
    if (message.method) {
      this.notifications.push(message);
      for (let i = this.notificationWaiters.length - 1; i >= 0; i--) {
        const waiter = this.notificationWaiters[i];
        if (waiter.predicate(message)) {
          clearTimeout(waiter.timer);
          this.notificationWaiters.splice(i, 1);
          waiter.resolve(message);
        }
      }
    }
  }

  #send(payload) {
    const body = Buffer.from(JSON.stringify(payload), "utf8");
    const header = Buffer.from(`Content-Length: ${body.length}\r\n\r\n`, "ascii");
    this.child.stdin.write(Buffer.concat([header, body]));
  }

  request(method, params, timeoutMs = 60000) {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`Timed out waiting for response to ${method} (id=${id}).\nstderr:\n${this.stderr()}`));
      }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      this.#send({ jsonrpc: "2.0", id, method, params });
    });
  }

  notify(method, params) {
    this.#send({ jsonrpc: "2.0", method, params });
  }

  waitForNotification(predicate, description, timeoutMs = 60000, fromIndex = 0) {
    for (let i = fromIndex; i < this.notifications.length; i++) {
      if (predicate(this.notifications[i])) {
        return Promise.resolve(this.notifications[i]);
      }
    }
    return new Promise((resolve, reject) => {
      const waiter = {
        predicate,
        resolve,
        timer: setTimeout(() => {
          const idx = this.notificationWaiters.indexOf(waiter);
          if (idx >= 0) this.notificationWaiters.splice(idx, 1);
          reject(new Error(`Timed out waiting for ${description}.\nstderr:\n${this.stderr()}`));
        }, timeoutMs),
      };
      this.notificationWaiters.push(waiter);
    });
  }

  async close() {
    try {
      await this.request("shutdown", null, 15000);
      this.notify("exit", null);
      this.child.stdin.end();
    } catch (err) {
      this.child.kill();
      throw err;
    }
    const result = await Promise.race([
      this.exitPromise,
      new Promise((_, reject) =>
        setTimeout(() => {
          this.child.kill();
          reject(new Error(`haxeon lsp did not exit after shutdown/exit.\nstderr:\n${this.stderr()}`));
        }, 15000),
      ),
    ]);
    assert.equal(result.code, 0, `Expected haxeon lsp exit code 0, got ${result.code} (signal ${result.signal}).\nstderr:\n${this.stderr()}`);
  }
}

async function main() {
  const haxeonBin = parseHaxeonBin();
  console.log(`Testing LSP E2E with: ${haxeonBin} (platform=${process.platform})`);

  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "haxeon-lsp-e2e-"));
  const srcDir = path.join(tmpRoot, "src");
  fs.mkdirSync(srcDir, { recursive: true });

  const tomlPath = path.join(tmpRoot, "haxeon.toml");
  const helperPath = path.join(srcDir, "Helper.hx");
  const mainPath = path.join(srcDir, "Main.hx");

  // Use CRLF line endings everywhere to verify Windows CRLF handling on all platforms.
  const eol = "\r\n";
  fs.writeFileSync(
    tomlPath,
    ['[package]', 'name = "lsp-e2e"', 'version = "0.1.0"', ""].join(eol),
    "utf8",
  );

  const helperSource = [
    "class Helper {",
    "\t/** Returns a friendly greeting. */",
    "\tpublic static function greet(name:String):String {",
    '\t\treturn "Hello, " + name;',
    "\t}",
    "}",
    "",
  ].join(eol);
  fs.writeFileSync(helperPath, helperSource, "utf8");

  const mainSourceWithErrors = [
    "import std.text.StringBuilder;",
    "",
    "class Main {",
    "\tstatic function main():Void {",
    '\t\tfinal msg = Helper.greet("world");',
    '\t\tfinal bad:Int = "oops";',
    "\t\ttrace(msg);",
    "\t}",
    "}",
    "",
  ].join(eol);
  fs.writeFileSync(mainPath, mainSourceWithErrors, "utf8");

  const rootUri = toVsCodeFileUri(tmpRoot);
  const mainUri = toVsCodeFileUri(mainPath);
  const helperUri = toVsCodeFileUri(helperPath);
  const normMainUri = normalizeUriForCompare(mainUri);
  const normHelperUri = normalizeUriForCompare(helperUri);

  const client = new LspClient(haxeonBin, ["lsp", "--no-server"], tmpRoot);
  try {
    // 1. initialize / initialized
    const init = await client.request("initialize", {
      processId: process.pid,
      rootUri,
      workspaceFolders: [{ uri: rootUri, name: "lsp-e2e" }],
      capabilities: {
        textDocument: {
          hover: { contentFormat: ["markdown", "plaintext"] },
          completion: { completionItem: { snippetSupport: true } },
          publishDiagnostics: {},
          codeAction: {
            codeActionLiteralSupport: {
              codeActionKind: { valueSet: ["quickfix", "source", "refactor"] },
            },
          },
        },
      },
    });
    assert.ok(init && init.capabilities, "initialize must return capabilities");
    assert.ok(init.capabilities.hoverProvider, "hoverProvider capability missing");
    assert.ok(init.capabilities.completionProvider, "completionProvider capability missing");
    assert.ok(init.capabilities.definitionProvider, "definitionProvider capability missing");
    assert.ok(init.capabilities.codeActionProvider, "codeActionProvider capability missing");
    client.notify("initialized", {});
    console.log("PASS: initialize + capabilities");

    // 2. didOpen + publishDiagnostics (type error + unused-imports lint)
    const diagStartIdx = client.notifications.length;
    client.notify("textDocument/didOpen", {
      textDocument: {
        uri: mainUri,
        languageId: "haxeon",
        version: 1,
        text: mainSourceWithErrors,
      },
    });

    const diagNotif = await client.waitForNotification(
      n =>
        n.method === "textDocument/publishDiagnostics" &&
        normalizeUriForCompare(n.params?.uri ?? "") === normMainUri &&
        Array.isArray(n.params?.diagnostics) &&
        n.params.diagnostics.length > 0,
      "publishDiagnostics for Main.hx",
      60000,
      diagStartIdx,
    );
    const diagnostics = diagNotif.params.diagnostics;
    const typeError = diagnostics.find(d => d.severity === 1);
    assert.ok(typeError, `Expected a compiler error diagnostic, got: ${JSON.stringify(diagnostics)}`);
    assert.equal(typeError.range.start.line, 5, `Expected type error on line 5, got ${JSON.stringify(typeError.range)}`);
    const unusedImport = diagnostics.find(d => d.source === "haxeon-lint" && d.code === "unused-imports");
    assert.ok(unusedImport, `Expected unused-imports lint diagnostic, got: ${JSON.stringify(diagnostics)}`);
    console.log("PASS: publishDiagnostics (compiler error + haxeon-lint)");

    // 3. hover on Helper.greet (line 4, col 21 -> "greet")
    const hover = await client.request("textDocument/hover", {
      textDocument: { uri: mainUri },
      position: { line: 4, character: 21 },
    });
    assert.ok(hover && hover.contents, `Expected hover on Helper.greet, got: ${JSON.stringify(hover)}`);
    const hoverText = typeof hover.contents === "string"
      ? hover.contents
      : Array.isArray(hover.contents)
        ? hover.contents.map(c => (typeof c === "string" ? c : c.value)).join("\n")
        : hover.contents.value ?? "";
    assert.ok(hoverText.includes("String"), `Expected hover text to mention String, got: ${hoverText}`);
    console.log("PASS: textDocument/hover");

    // 4. definition on Helper.greet -> Helper.hx
    const definition = await client.request("textDocument/definition", {
      textDocument: { uri: mainUri },
      position: { line: 4, character: 21 },
    });
    const locations = Array.isArray(definition) ? definition : definition ? [definition] : [];
    assert.ok(locations.length > 0, `Expected definition location for Helper.greet, got: ${JSON.stringify(definition)}`);
    const targetUri = locations[0].uri ?? locations[0].targetUri ?? "";
    assert.equal(
      normalizeUriForCompare(targetUri),
      normHelperUri,
      `Expected definition URI ${normHelperUri}, got ${targetUri}`,
    );
    console.log("PASS: textDocument/definition");

    // 5. completion after `Helper.` (line 4, col 21 is right after `Helper.` if we check at col 21)
    const completion = await client.request("textDocument/completion", {
      textDocument: { uri: mainUri },
      position: { line: 4, character: 21 },
    });
    const items = Array.isArray(completion) ? completion : completion?.items ?? [];
    assert.ok(
      items.some(item => item.label === "greet"),
      `Expected completion list to include "greet", got: ${items.map(i => i.label).slice(0, 20).join(", ")}`,
    );
    console.log("PASS: textDocument/completion");

    // 6. codeAction quickfix for unused-imports
    const actions = await client.request("textDocument/codeAction", {
      textDocument: { uri: mainUri },
      range: unusedImport.range,
      context: { diagnostics: [unusedImport], only: ["quickfix"] },
    });
    assert.ok(Array.isArray(actions) && actions.length > 0, `Expected quickfix codeAction, got: ${JSON.stringify(actions)}`);
    const fix = actions.find(a => a.kind === "quickfix" && a.edit);
    assert.ok(fix, `Expected quickfix with workspace edit, got: ${JSON.stringify(actions)}`);
    console.log("PASS: textDocument/codeAction (lint quickfix)");

    // 7. formatting
    const formatEdits = await client.request("textDocument/formatting", {
      textDocument: { uri: mainUri },
      options: { tabSize: 4, insertSpaces: false },
    });
    assert.ok(formatEdits === null || Array.isArray(formatEdits), `Expected formatting edits array or null, got: ${JSON.stringify(formatEdits)}`);
    console.log("PASS: textDocument/formatting");

    // 8. didChange fixing both type error and unused import -> 0 diagnostics
    const cleanSource = [
      "class Main {",
      "\tstatic function main():Void {",
      '\t\tfinal msg = Helper.greet("world");',
      "\t\ttrace(msg);",
      "\t}",
      "}",
      "",
    ].join(eol);
    const cleanStartIdx = client.notifications.length;
    client.notify("textDocument/didChange", {
      textDocument: { uri: mainUri, version: 2 },
      contentChanges: [{ text: cleanSource }],
    });

    const cleanDiag = await client.waitForNotification(
      n =>
        n.method === "textDocument/publishDiagnostics" &&
        normalizeUriForCompare(n.params?.uri ?? "") === normMainUri &&
        Array.isArray(n.params?.diagnostics) &&
        n.params.diagnostics.length === 0,
      "clean publishDiagnostics after didChange",
      60000,
      cleanStartIdx,
    );
    assert.equal(cleanDiag.params.diagnostics.length, 0);
    console.log("PASS: didChange clears diagnostics");

    // 9. shutdown + exit
    await client.close();
    console.log("PASS: shutdown + exit (code 0)");
    console.log("ALL LSP E2E CHECKS PASSED");
  } finally {
    try {
      fs.rmSync(tmpRoot, { recursive: true, force: true });
    } catch {
      // Best-effort temp cleanup on Windows.
    }
  }
}

main().catch(err => {
  console.error("FAIL:", err);
  process.exit(1);
});
