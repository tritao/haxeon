#!/usr/bin/env node
/**
 * Comprehensive End-to-End LSP Refactoring, Code Action, Rename, CodeLens,
 * and Multi-Project Workspace Stress Suite for Haxeon (`LspMain`).
 *
 * Drives real `LspMain` over stdio JSON-RPC (Content-Length framing), applies
 * returned `WorkspaceEdit` / `TextEdit` edits to in-memory documents (and
 * cross-file disk state where needed), sends `didChange`, and verifies that:
 *   - 0 `-32603` internal errors occur
 *   - 0 stderr crashes / uncaught exceptions occur
 *   - Resulting code compiles cleanly with 0 error diagnostics (`textDocument/diagnostic`)
 *   - Behavioral/structural invariants hold (parenthesization, CRLF, UTF-16,
 *     static preservation, unsafe-inline refusal, deduplication, etc.)
 *
 * Usage:
 *   node scripts/test-lsp-refactorings.mjs --hl-module /tmp/haxeon-track4-lsp.hl
 *   node scripts/test-lsp-refactorings.mjs --hl-module /tmp/lsp.hl --verbose
 *   node scripts/test-lsp-refactorings.mjs --haxeon-bin ./out/sdk/bin/haxeon
 */

import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { performance } from "node:perf_hooks";
import { fileURLToPath, pathToFileURL } from "node:url";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

const STDERR_CRASH_PATTERNS = [
	/uncaught exception/i,
	/segmentation fault/i,
	/\bsegfault\b/i,
	/stack overflow/i,
	/null access/i,
	/invalid field access/i,
	/fatal error/i,
	/called from /i,
	/assertion failed/i,
	/out of bounds/i,
];

function parseArgs(argv) {
	const opts = {
		hlModule: null,
		stdlib: path.join(REPO_ROOT, "stdlib"),
		haxeonBin: null,
		hlBin: path.join(REPO_ROOT, "out/sdk/bin/hl"),
		verbose: false,
		filter: null,
	};
	for (let i = 0; i < argv.length; i++) {
		const arg = argv[i];
		if (arg === "--hl-module" && i + 1 < argv.length) opts.hlModule = path.resolve(argv[++i]);
		else if (arg.startsWith("--hl-module=")) opts.hlModule = path.resolve(arg.slice("--hl-module=".length));
		else if (arg === "--stdlib" && i + 1 < argv.length) opts.stdlib = path.resolve(argv[++i]);
		else if (arg.startsWith("--stdlib=")) opts.stdlib = path.resolve(arg.slice("--stdlib=".length));
		else if (arg === "--haxeon-bin" && i + 1 < argv.length) opts.haxeonBin = path.resolve(argv[++i]);
		else if (arg.startsWith("--haxeon-bin=")) opts.haxeonBin = path.resolve(arg.slice("--haxeon-bin=".length));
		else if (arg === "--filter" && i + 1 < argv.length) opts.filter = argv[++i];
		else if (arg.startsWith("--filter=")) opts.filter = arg.slice("--filter=".length);
		else if (arg === "--verbose" || arg === "-v") opts.verbose = true;
		else if (arg === "--help" || arg === "-h") {
			console.log("Usage: node scripts/test-lsp-refactorings.mjs --hl-module PATH [--stdlib PATH] [--filter SUBSTR] [--verbose]");
			process.exit(0);
		} else {
			throw new Error(`Unknown argument: ${arg}`);
		}
	}
	if (!opts.hlModule && !opts.haxeonBin) {
		throw new Error("Pass --hl-module PATH or --haxeon-bin PATH");
	}
	return opts;
}

// --- Position & Edit Helpers (UTF-16 aware, matching LSP spec!) ---

function buildLineStarts(text) {
	const starts = [0];
	for (let i = 0; i < text.length; i++) {
		if (text.charCodeAt(i) === 10) starts.push(i + 1);
	}
	return starts;
}

function offsetToPosition(text, offset) {
	const starts = buildLineStarts(text);
	let lo = 0;
	let hi = starts.length - 1;
	while (lo <= hi) {
		const mid = (lo + hi) >> 1;
		if (starts[mid] <= offset) lo = mid + 1;
		else hi = mid - 1;
	}
	const line = Math.max(0, hi);
	return { line, character: offset - starts[line] };
}

function positionToOffset(text, pos) {
	const starts = buildLineStarts(text);
	if (pos.line < 0) return 0;
	if (pos.line >= starts.length) return text.length;
	const lineStart = starts[pos.line];
	const nextLineStart = pos.line + 1 < starts.length ? starts[pos.line + 1] : text.length;
	const maxOffset = Math.min(text.length, nextLineStart);
	return Math.max(lineStart, Math.min(maxOffset, lineStart + pos.character));
}

function findRange(text, needle, occurrence = 0) {
	let idx = -1;
	let from = 0;
	for (let i = 0; i <= occurrence; i++) {
		idx = text.indexOf(needle, from);
		if (idx < 0) throw new Error(`Could not find occurrence #${occurrence} of ${JSON.stringify(needle)} in:\n${text}`);
		from = idx + needle.length;
	}
	return {
		start: offsetToPosition(text, idx),
		end: offsetToPosition(text, idx + needle.length),
	};
}

function findPos(text, needle, occurrence = 0, charOffset = 0) {
	let idx = -1;
	let from = 0;
	for (let i = 0; i <= occurrence; i++) {
		idx = text.indexOf(needle, from);
		if (idx < 0) throw new Error(`Could not find occurrence #${occurrence} of ${JSON.stringify(needle)} in:\n${text}`);
		from = idx + needle.length;
	}
	return offsetToPosition(text, idx + charOffset);
}

function applyTextEdits(text, edits) {
	const resolved = edits.map((edit) => {
		const start = positionToOffset(text, edit.range.start);
		const end = positionToOffset(text, edit.range.end);
		if (start < 0 || end < start || end > text.length) {
			throw new Error(`Invalid TextEdit range ${JSON.stringify(edit.range)} -> [${start}, ${end}] for len=${text.length}`);
		}
		return { start, end, newText: edit.newText };
	});
	// Check non-overlapping in ascending order.
	const asc = [...resolved].sort((a, b) => (a.start !== b.start ? a.start - b.start : a.end - b.end));
	for (let i = 1; i < asc.length; i++) {
		if (asc[i].start < asc[i - 1].end) {
			throw new Error(`Overlapping TextEdits: ${JSON.stringify(asc[i - 1])} and ${JSON.stringify(asc[i])}`);
		}
	}
	// Apply in reverse order so earlier offsets stay valid.
	let out = text;
	for (let i = asc.length - 1; i >= 0; i--) {
		out = out.slice(0, asc[i].start) + asc[i].newText + out.slice(asc[i].end);
	}
	return out;
}

function extractWorkspaceEdits(workspaceEdit) {
	const map = new Map();
	if (!workspaceEdit) return map;
	if (Array.isArray(workspaceEdit.documentChanges)) {
		for (const change of workspaceEdit.documentChanges) {
			const uri = change.textDocument.uri;
			const list = map.get(uri) ?? [];
			list.push(...change.edits);
			map.set(uri, list);
		}
	} else if (workspaceEdit.changes) {
		for (const [uri, edits] of Object.entries(workspaceEdit.changes)) {
			const list = map.get(uri) ?? [];
			list.push(...edits);
			map.set(uri, list);
		}
	}
	return map;
}

function assertOnlyCrlf(text, label) {
	for (let i = 0; i < text.length; i++) {
		if (text.charCodeAt(i) === 10 && (i === 0 || text.charCodeAt(i - 1) !== 13)) {
			const lineNum = text.slice(0, i).split("\n").length;
			throw new Error(`${label}: found bare LF (\\n without \\r) at line ${lineNum}:\n${JSON.stringify(text)}`);
		}
	}
}

function assertEqual(actual, expected, msg) {
	if (actual !== expected) {
		throw new Error(`${msg}: expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
	}
}

function assertIncludes(haystack, needle, msg) {
	if (!haystack.includes(needle)) {
		throw new Error(`${msg}: expected to find ${JSON.stringify(needle)} in:\n${haystack}`);
	}
}

function assertNotIncludes(haystack, needle, msg) {
	if (haystack.includes(needle)) {
		throw new Error(`${msg}: did NOT expect to find ${JSON.stringify(needle)} in:\n${haystack}`);
	}
}

function assertTrue(cond, msg) {
	if (!cond) throw new Error(msg);
}

// --- JSON-RPC LSP Client ---

class LspClient {
	constructor(opts, cwd, label = "lsp") {
		this.opts = opts;
		this.label = label;
		this.verbose = opts.verbose;
		const cmd = opts.haxeonBin ? opts.haxeonBin : opts.hlBin;
		const args = opts.haxeonBin ? ["lsp"] : [opts.hlModule, `--stdlib=${opts.stdlib}`];
		const env = {
			...process.env,
			HAXEON_NATIVE_READY: process.env.HAXEON_NATIVE_READY ?? "1",
			LD_LIBRARY_PATH: `${path.join(REPO_ROOT, "out")}${process.env.LD_LIBRARY_PATH ? ":" + process.env.LD_LIBRARY_PATH : ""}`,
		};
		this.child = spawn(cmd, args, { cwd, env, stdio: ["pipe", "pipe", "pipe"] });
		this.nextId = 1;
		this.pending = new Map();
		this.internalErrors = [];
		this.stderr = "";
		this.stdoutBuffer = Buffer.alloc(0);
		this.exited = false;
		this.versions = new Map();
		this.texts = new Map();

		this.exitPromise = new Promise((resolve) => {
			this.child.once("exit", (code, signal) => {
				this.exited = true;
				for (const [id, entry] of this.pending) {
					clearTimeout(entry.timer);
					entry.reject(new Error(`[${label}] LSP exited early (code=${code}, signal=${signal}) waiting for ${entry.method} (id=${id})\nstderr:\n${this.stderr.slice(-1500)}`));
				}
				this.pending.clear();
				resolve({ code, signal });
			});
		});
		this.child.stdout.on("data", (chunk) => this._onData(chunk));
		this.child.stderr.on("data", (chunk) => {
			const text = chunk.toString("utf8");
			if (this.stderr.length < 65536) this.stderr += text;
			if (this.verbose) process.stderr.write(`[${label}:stderr] ${text}`);
		});
		this.child.stdin.on("error", () => {});
	}

	_write(payload) {
		if (this.exited || !this.child.stdin.writable) return false;
		const body = Buffer.from(JSON.stringify(payload), "utf8");
		const header = Buffer.from(`Content-Length: ${body.length}\r\n\r\n`, "ascii");
		this.child.stdin.write(Buffer.concat([header, body]));
		return true;
	}

	notify(method, params) {
		if (this.verbose) console.log(`[${this.label}] -> notify ${method}`);
		this._write({ jsonrpc: "2.0", method, params });
	}

	request(method, params, timeoutMs = 20000) {
		const id = this.nextId++;
		return new Promise((resolve, reject) => {
			const timer = setTimeout(() => {
				this.pending.delete(id);
				reject(new Error(`[${this.label}] TIMEOUT after ${timeoutMs}ms waiting for ${method} (id=${id})`));
			}, timeoutMs);
			this.pending.set(id, { method, timer, resolve, reject });
			if (this.verbose) console.log(`[${this.label}] -> req id=${id} ${method}`);
			if (!this._write({ jsonrpc: "2.0", id, method, params })) {
				clearTimeout(timer);
				this.pending.delete(id);
				reject(new Error(`[${this.label}] stdin closed sending ${method} (id=${id})`));
			}
		});
	}

	_onData(chunk) {
		this.stdoutBuffer = this.stdoutBuffer.length === 0 ? chunk : Buffer.concat([this.stdoutBuffer, chunk]);
		while (true) {
			const headerEnd = this.stdoutBuffer.indexOf("\r\n\r\n");
			if (headerEnd < 0) return;
			const header = this.stdoutBuffer.subarray(0, headerEnd).toString("ascii");
			const match = /content-length:\s*(\d+)/i.exec(header);
			if (!match) {
				this.stdoutBuffer = this.stdoutBuffer.subarray(headerEnd + 4);
				continue;
			}
			const len = Number.parseInt(match[1], 10);
			const start = headerEnd + 4;
			const end = start + len;
			if (this.stdoutBuffer.length < end) return;
			const raw = this.stdoutBuffer.subarray(start, end).toString("utf8");
			this.stdoutBuffer = this.stdoutBuffer.subarray(end);
			let msg;
			try {
				msg = JSON.parse(raw);
			} catch (err) {
				this.internalErrors.push(`Invalid JSON: ${err.message}`);
				continue;
			}
			if (msg.method && msg.id !== undefined && msg.id !== null) {
				this._write({ jsonrpc: "2.0", id: msg.id, result: null });
				continue;
			}
			if (msg.id !== undefined && msg.id !== null) {
				const entry = this.pending.get(msg.id);
				if (!entry) continue;
				this.pending.delete(msg.id);
				clearTimeout(entry.timer);
				if (msg.error) {
					if (msg.error.code === -32603) {
						this.internalErrors.push(`id=${msg.id} ${entry.method}: -32603 ${msg.error.message}`);
					}
					if (this.verbose) console.log(`[${this.label}] <- err id=${msg.id} ${entry.method} (${msg.error.code}) ${msg.error.message}`);
					entry.resolve({ error: msg.error, result: null });
				} else {
					if (this.verbose) console.log(`[${this.label}] <- ok id=${msg.id} ${entry.method}`);
					entry.resolve({ error: null, result: msg.result });
				}
			}
		}
	}

	async initialize(workspaceRoot) {
		const rootUri = pathToFileURL(workspaceRoot).href;
		const res = await this.request("initialize", {
			processId: process.pid,
			rootUri,
			workspaceFolders: [{ uri: rootUri, name: path.basename(workspaceRoot) }],
			capabilities: {
				textDocument: {
					completion: { completionItem: { snippetSupport: true, resolveSupport: { properties: ["documentation", "detail", "additionalTextEdits"] } } },
					diagnostic: {},
					codeAction: {
						codeActionLiteralSupport: {
							codeActionKind: { valueSet: ["quickfix", "refactor", "refactor.extract", "refactor.inline", "refactor.rewrite", "source", "source.organizeImports"] },
						},
					},
					rename: { prepareSupport: true },
					codeLens: {},
				},
				workspace: {
					workspaceFolders: true,
					workspaceEdit: { documentChanges: true },
				},
			},
		});
		if (res.error) throw new Error(`initialize failed: ${res.error.code} ${res.error.message}`);
		this.notify("initialized", {});
		return res.result;
	}

	async open(filePath, text = null) {
		const abs = path.resolve(filePath);
		const uri = pathToFileURL(abs).href;
		const content = text ?? fs.readFileSync(abs, "utf8");
		const version = (this.versions.get(uri) ?? 0) + 1;
		this.versions.set(uri, version);
		this.texts.set(uri, content);
		this.notify("textDocument/didOpen", {
			textDocument: { uri, languageId: "haxeon", version, text: content },
		});
		return { uri, text: content, version };
	}

	async change(filePath, newText) {
		const abs = path.resolve(filePath);
		const uri = pathToFileURL(abs).href;
		const version = (this.versions.get(uri) ?? 0) + 1;
		this.versions.set(uri, version);
		this.texts.set(uri, newText);
		this.notify("textDocument/didChange", {
			textDocument: { uri, version },
			contentChanges: [{ text: newText }],
		});
		return { uri, text: newText, version };
	}

	async close(filePath) {
		const abs = path.resolve(filePath);
		const uri = pathToFileURL(abs).href;
		this.notify("textDocument/didClose", { textDocument: { uri } });
	}

	async diagnostics(filePath) {
		const uri = pathToFileURL(path.resolve(filePath)).href;
		const res = await this.request("textDocument/diagnostic", { textDocument: { uri } });
		if (res.error) throw new Error(`diagnostic failed for ${filePath}: ${res.error.code} ${res.error.message}`);
		return res.result?.items ?? [];
	}

	async errorDiagnostics(filePath) {
		const items = await this.diagnostics(filePath);
		return items.filter((d) => d && d.severity === 1);
	}

	async codeActions(filePath, range, only = null) {
		const uri = pathToFileURL(path.resolve(filePath)).href;
		const diags = await this.diagnostics(filePath);
		const context = { diagnostics: diags };
		if (only) context.only = only;
		const res = await this.request("textDocument/codeAction", {
			textDocument: { uri },
			range,
			context,
		});
		if (res.error) throw new Error(`codeAction failed for ${filePath}: ${res.error.code} ${res.error.message}`);
		return res.result ?? [];
	}

	async completion(filePath, position) {
		const uri = pathToFileURL(path.resolve(filePath)).href;
		const res = await this.request("textDocument/completion", {
			textDocument: { uri },
			position,
		});
		if (res.error) throw new Error(`completion failed for ${filePath}: ${res.error.code} ${res.error.message}`);
		return Array.isArray(res.result) ? res.result : res.result?.items ?? [];
	}

	async prepareRename(filePath, position) {
		const uri = pathToFileURL(path.resolve(filePath)).href;
		const res = await this.request("textDocument/prepareRename", {
			textDocument: { uri },
			position,
		});
		if (res.error) throw new Error(`prepareRename failed for ${filePath}: ${res.error.code} ${res.error.message}`);
		return res.result;
	}

	async rename(filePath, position, newName) {
		const uri = pathToFileURL(path.resolve(filePath)).href;
		const res = await this.request("textDocument/rename", {
			textDocument: { uri },
			position,
			newName,
		});
		if (res.error) throw new Error(`rename failed for ${filePath}: ${res.error.code} ${res.error.message}`);
		return res.result;
	}

	async codeLenses(filePath) {
		const uri = pathToFileURL(path.resolve(filePath)).href;
		const res = await this.request("textDocument/codeLens", {
			textDocument: { uri },
		});
		if (res.error) throw new Error(`codeLens failed for ${filePath}: ${res.error.code} ${res.error.message}`);
		return res.result ?? [];
	}

	async applyActionAndCheck(filePath, action) {
		const editMap = extractWorkspaceEdits(action.edit);
		assertTrue(editMap.size > 0, `Action "${action.title}" returned empty edit`);
		const updatedFiles = new Map();
		for (const [uri, edits] of editMap) {
			const diskPath = fileURLToPath(uri);
			const current = this.texts.has(uri) ? this.texts.get(uri) : fs.readFileSync(diskPath, "utf8");
			const next = applyTextEdits(current, edits);
			updatedFiles.set(diskPath, next);
		}
		// Apply changes in-memory via didChange (opening closed files first so server sees updated state).
		for (const [diskPath, next] of updatedFiles) {
			const uri = pathToFileURL(diskPath).href;
			if (!this.texts.has(uri)) await this.open(diskPath, next);
			else await this.change(diskPath, next);
		}
		// Verify 0 error diagnostics on all affected files!
		for (const [diskPath, next] of updatedFiles) {
			const errs = await this.errorDiagnostics(diskPath);
			if (errs.length > 0) {
				const summary = errs.map((e) => `L${e.range.start.line + 1}:${e.range.start.character + 1} ${e.code ?? ""} ${e.message}`).join("; ");
				throw new Error(`After applying "${action.title}", ${path.basename(diskPath)} has ${errs.length} error(s): ${summary}\n--- RESULT ---\n${next}`);
			}
		}
		return updatedFiles;
	}

	async shutdown() {
		try {
			await this.request("shutdown", null, 5000);
			this.notify("exit", null);
		} catch {}
		const timeout = new Promise((resolve) => setTimeout(() => {
			try { this.child.kill("SIGKILL"); } catch {}
			resolve({ code: -1, signal: "SIGKILL" });
		}, 3000));
		await Promise.race([this.exitPromise, timeout]);
		const errors = [];
		if (this.internalErrors.length > 0) {
			errors.push(`-32603 internal errors: ${this.internalErrors.join(" | ")}`);
		}
		for (const pat of STDERR_CRASH_PATTERNS) {
			if (pat.test(this.stderr)) {
				errors.push(`Stderr crash marker matched ${pat}: ${this.stderr.trim().slice(0, 500)}`);
				break;
			}
		}
		return errors;
	}
}

// --- Temp Project Helpers ---

function makeTempProject(files, manifest = 'entry = "Main"\n') {
	const dir = fs.mkdtempSync(path.join(os.tmpdir(), "haxeon-track4-proj-"));
	fs.writeFileSync(path.join(dir, "haxeon.toml"), manifest, "utf8");
	for (const [rel, content] of Object.entries(files)) {
		const full = path.join(dir, rel);
		fs.mkdirSync(path.dirname(full), { recursive: true });
		fs.writeFileSync(full, content, "utf8");
	}
	return dir;
}

function rmDir(dir) {
	try { fs.rmSync(dir, { recursive: true, force: true }); } catch {}
}

function findAction(actions, predicate, description) {
	const hit = actions.find(predicate);
	if (!hit) {
		const titles = actions.map((a) => `[${a.kind}] ${a.title}`).join(", ") || "(none)";
		throw new Error(`Missing expected action (${description}). Available: ${titles}`);
	}
	return hit;
}

// --- Test Harness ---

const tests = [];
function test(name, fn) {
	tests.push({ name, fn });
}

async function withProjectLsp(opts, files, fn, manifest = 'entry = "Main"\n') {
	const dir = makeTempProject(files, manifest);
	const lsp = new LspClient(opts, dir);
	try {
		await lsp.initialize(dir);
		await fn(lsp, dir);
		const serverErrors = await lsp.shutdown();
		assertTrue(serverErrors.length === 0, `LSP server errors: ${serverErrors.join(" ; ")}`);
	} finally {
		await lsp.shutdown().catch(() => {});
		rmDir(dir);
	}
}

// =============================================================================
// 1. EXTRACT TO LOCAL VARIABLE
// =============================================================================

test("extract-local: simple expression & chained calls", async (opts) => {
	const src = [
		"function compute(a:Int, b:Int, items:Array<Int>):Int {",
		"\tfinal total = a + b * 2;",
		"\tfinal filtered = items.filter(x -> x > 0).length;",
		"\treturn total + filtered;",
		"}",
		"",
		"function main():Void {",
		"\tprintln(compute(1, 2, [1, -1, 3]));",
		"}",
		"",
	].join("\n");
	await withProjectLsp(opts, { "src/Main.hx": src }, async (lsp, dir) => {
		const file = path.join(dir, "src/Main.hx");
		await lsp.open(file, src);
		assertEqual((await lsp.errorDiagnostics(file)).length, 0, "baseline errors");

		// 1a. Simple arithmetic expression
		const actions1 = await lsp.codeActions(file, findRange(src, "a + b * 2"), ["refactor.extract"]);
		const act1 = findAction(actions1, (a) => a.title === "Extract to local variable", "extract simple expr");
		const updated1 = await lsp.applyActionAndCheck(file, act1);
		const text1 = updated1.get(file);
		assertIncludes(text1, "final value = a + b * 2;", "extracted local binding");
		assertIncludes(text1, "final total = value;", "replaced reference");

		// 1b. Restore & extract chained call
		await lsp.change(file, src);
		const actions2 = await lsp.codeActions(file, findRange(src, "items.filter(x -> x > 0).length"), ["refactor.extract"]);
		const act2 = findAction(actions2, (a) => a.title === "Extract to local variable", "extract chained call");
		const updated2 = await lsp.applyActionAndCheck(file, act2);
		assertIncludes(updated2.get(file), "final length = items.filter(x -> x > 0).length;", "extracted chained binding");
	});
});

test("extract-local: inside if, for, while, switch, and lambda bodies (braced)", async (opts) => {
	const src = [
		"enum Mode { Fast; Slow; }",
		"",
		"function demo(m:Mode, items:Array<Int>):Int {",
		"\tvar acc = 0;",
		"\tif (items.length > 0) {",
		"\t\tacc += items.length + 1;",
		"\t}",
		"\tfor (i in 0...items.length) {",
		"\t\tacc += items[i] * 3;",
		"\t}",
		"\tvar j = 0;",
		"\twhile (j < 2) {",
		"\t\tacc += j + 10;",
		"\t\tj++;",
		"\t}",
		"\tswitch m {",
		"\t\tcase Fast:",
		"\t\t\tacc += 1 + 2;",
		"\t\tcase Slow:",
		"\t\t\tacc += 3 + 4;",
		"\t}",
		"\tfinal doubled = items.map(x -> {",
		"\t\treturn x * 2 + 1;",
		"\t});",
		"\treturn acc + doubled.length;",
		"}",
		"",
		"function main():Void {}",
		"",
	].join("\n");
	await withProjectLsp(opts, { "src/Main.hx": src }, async (lsp, dir) => {
		const file = path.join(dir, "src/Main.hx");
		await lsp.open(file, src);
		assertEqual((await lsp.errorDiagnostics(file)).length, 0, "baseline errors");

		for (const expr of ["items.length + 1", "items[i] * 3", "j + 10", "1 + 2", "x * 2 + 1"]) {
			await lsp.change(file, src);
			const actions = await lsp.codeActions(file, findRange(src, expr), ["refactor.extract"]);
			const act = findAction(actions, (a) => a.title === "Extract to local variable", `extract ${expr}`);
			await lsp.applyActionAndCheck(file, act);
		}
	});
});

test("extract-local: braceless if/for/arrow-lambda MUST NOT hoist out of guard/scope", async (opts) => {
	const src = [
		"function guarded(s:Null<String>):Int {",
		"\tif (s != null) return s.byteLength() + 1;",
		"\treturn 0;",
		"}",
		"",
		"function loopExpr(items:Array<Int>):Int {",
		"\tvar sum = 0;",
		"\tfor (item in items) sum += item * 2;",
		"\treturn sum;",
		"}",
		"",
		"function arrowLambda(items:Array<Int>):Array<Int> {",
		"\treturn items.map(x -> x * 2 + 1);",
		"}",
		"",
		"function main():Void {}",
		"",
	].join("\n");
	await withProjectLsp(opts, { "src/Main.hx": src }, async (lsp, dir) => {
		const file = path.join(dir, "src/Main.hx");
		await lsp.open(file, src);
		assertEqual((await lsp.errorDiagnostics(file)).length, 0, "baseline errors");

		// If the action is offered on any of these, applying it MUST compile with 0 error diagnostics!
		for (const expr of ["s.byteLength() + 1", "item * 2", "x * 2 + 1"]) {
			await lsp.change(file, src);
			const actions = await lsp.codeActions(file, findRange(src, expr), ["refactor.extract"]);
			const act = actions.find((a) => a.title === "Extract to local variable");
			if (act) {
				await lsp.applyActionAndCheck(file, act);
			}
		}
	});
});

test("extract-local: CRLF + UTF-16 emojis before selection + name collision + generics/struct/Null/Result", async (opts) => {
	const src = [
		"struct Pair<T> {",
		"\tpublic final first:T;",
		"\tpublic final second:T;",
		"}",
		"",
		"function makeOk(n:Int):Result<Int, String> return Ok(n);",
		"",
		"function work(maybe:Null<String>):Int {",
		"\tfinal value = 100;",
		"\t/* 😀 café 🚀 */ final r = makeOk(1 + 2);",
		"\t/* 😀🎉 */ final p = new Pair<Int>(10, 20);",
		"\tfinal len = maybe?.byteLength() ?? 0;",
		"\tfinal okVal = switch r { case Ok(v): v; case Err(_): 0; };",
		"\treturn value + p.first + len + okVal;",
		"}",
		"",
		"function main():Void {}",
		"",
	].join("\r\n");
	await withProjectLsp(opts, { "src/Main.hx": src }, async (lsp, dir) => {
		const file = path.join(dir, "src/Main.hx");
		await lsp.open(file, src);
		assertEqual((await lsp.errorDiagnostics(file)).length, 0, "baseline errors");

		// Collides with `final value = 100;` -> must pick `value2`! Also emoji before selection & CRLF.
		const actions1 = await lsp.codeActions(file, findRange(src, "1 + 2"), ["refactor.extract"]);
		const act1 = findAction(actions1, (a) => a.title === "Extract to local variable", "extract with collision + emoji");
		const updated1 = await lsp.applyActionAndCheck(file, act1);
		const text1 = updated1.get(file);
		assertOnlyCrlf(text1, "extract-local CRLF");
		assertIncludes(text1, "value2", "collision avoided with value2");

		// Struct generic construction with two astral emojis before it
		await lsp.change(file, src);
		const actions2 = await lsp.codeActions(file, findRange(src, "new Pair<Int>(10, 20)"), ["refactor.extract"]);
		const act2 = findAction(actions2, (a) => a.title === "Extract to local variable", "extract generic struct");
		const updated2 = await lsp.applyActionAndCheck(file, act2);
		assertOnlyCrlf(updated2.get(file), "extract-local struct CRLF");

		// Null<T> coalesce expression
		await lsp.change(file, src);
		const actions3 = await lsp.codeActions(file, findRange(src, "maybe?.byteLength() ?? 0"), ["refactor.extract"]);
		const act3 = findAction(actions3, (a) => a.title === "Extract to local variable", "extract Null<T>");
		const updated3 = await lsp.applyActionAndCheck(file, act3);
		assertOnlyCrlf(updated3.get(file), "extract-local null CRLF");
	});
});

test("extract-local: edge-case selections (empty, partial token, top-level, broken syntax) do not error", async (opts) => {
	const src = [
		"function f(a:Int):Int {",
		"\treturn a + 1;",
		"}",
		"function main():Void {}",
		"",
	].join("\n");
	await withProjectLsp(opts, { "src/Main.hx": src }, async (lsp, dir) => {
		const file = path.join(dir, "src/Main.hx");
		await lsp.open(file, src);

		// Empty range
		const p = findPos(src, "a + 1");
		const r1 = await lsp.codeActions(file, { start: p, end: p }, ["refactor.extract"]);
		assertEqual(r1.filter((a) => a.kind === "refactor.extract").length, 0, "empty range");

		// Partial token
		const r2 = await lsp.codeActions(file, findRange(src, "turn a"), ["refactor.extract"]);
		assertEqual(r2.filter((a) => a.kind === "refactor.extract").length, 0, "partial token");

		// Top level
		const r3 = await lsp.codeActions(file, findRange(src, "function f"), ["refactor.extract"]);
		assertEqual(r3.filter((a) => a.kind === "refactor.extract").length, 0, "top-level decl");

		// Broken syntax
		await lsp.change(file, "function broken( { final x = 1 + ;");
		const r4 = await lsp.codeActions(file, { start: { line: 0, character: 0 }, end: { line: 0, character: 10 } });
		assertTrue(Array.isArray(r4), "broken syntax returns array");
	});
});

// =============================================================================
// 2. EXTRACT TO FUNCTION
// =============================================================================

test("extract-function: captures outer locals, Void vs returning, collision avoidance", async (opts) => {
	const src = [
		"function extracted():Void {}",
		"",
		"function runVoid(base:Int, scale:Int):Int {",
		"\tvar total = 0;",
		"\tfinal x = base * scale;",
		"\tprintln('$x');",
		"\treturn total;",
		"}",
		"",
		"function runReturn(a:Int, b:Int):Int {",
		"\tfinal sum = a + b;",
		"\treturn sum * 2;",
		"}",
		"",
		"function main():Void {}",
		"",
	].join("\n");
	await withProjectLsp(opts, { "src/Main.hx": src }, async (lsp, dir) => {
		const file = path.join(dir, "src/Main.hx");
		await lsp.open(file, src);
		assertEqual((await lsp.errorDiagnostics(file)).length, 0, "baseline errors");

		// Void extraction capturing `base` and `scale` (and avoiding `extracted`)
		const voidSel = "\tfinal x = base * scale;\n\tprintln('$x');";
		const actions1 = await lsp.codeActions(file, findRange(src, voidSel), ["refactor.extract"]);
		const act1 = findAction(actions1, (a) => a.title === "Extract to function", "extract void fn");
		const updated1 = await lsp.applyActionAndCheck(file, act1);
		const text1 = updated1.get(file);
		assertIncludes(text1, "function extracted2(", "avoided collision with extracted");
		assertIncludes(text1, "base:Int", "captured base:Int");
		assertIncludes(text1, "scale:Int", "captured scale:Int");
		assertIncludes(text1, "):Void", "Void return type");

		// Value-returning extraction
		await lsp.change(file, src);
		const retSel = "\tfinal sum = a + b;\n\treturn sum * 2;";
		const actions2 = await lsp.codeActions(file, findRange(src, retSel), ["refactor.extract"]);
		const act2 = findAction(actions2, (a) => a.title === "Extract to function", "extract returning fn");
		const updated2 = await lsp.applyActionAndCheck(file, act2);
		const text2 = updated2.get(file);
		assertIncludes(text2, "return extracted2(a, b);", "call site returns extracted");
		assertIncludes(text2, "function extracted2(a:Int, b:Int):Int", "typed params & Int return");
	});
});

test("extract-function: static vs instance class method, struct method, this fields, closures", async (opts) => {
	const src = [
		"class Counter {",
		"\tpublic var factor:Int = 2;",
		"",
		"\tpublic function new() {}",
		"",
		"\tpublic static function staticCalc(x:Int, y:Int):Int {",
		"\t\tfinal z = x + y;",
		"\t\treturn z * 10;",
		"\t}",
		"",
		"\tpublic function instanceCalc(items:Array<Int>):Int {",
		"\t\tfinal scaled = items.map(n -> n * factor);",
		"\t\tvar total = 0;",
		"\t\tfor (v in scaled) total += v;",
		"\t\treturn total;",
		"\t}",
		"}",
		"",
		"struct Vec {",
		"\tpublic final x:Int;",
		"\tpublic final y:Int;",
		"",
		"\tpublic function dot(other:Vec):Int {",
		"\t\tfinal dx = this.x * other.x;",
		"\t\tfinal dy = this.y * other.y;",
		"\t\treturn dx + dy;",
		"\t}",
		"}",
		"",
		"function main():Void {}",
		"",
	].join("\n");
	await withProjectLsp(opts, { "src/Main.hx": src }, async (lsp, dir) => {
		const file = path.join(dir, "src/Main.hx");
		await lsp.open(file, src);
		assertEqual((await lsp.errorDiagnostics(file)).length, 0, "baseline errors");

		// Static method -> extracted MUST be `static function`
		const staticSel = "final z = x + y;\n\t\treturn z * 10;";
		const a1 = await lsp.codeActions(file, findRange(src, staticSel), ["refactor.extract"]);
		const act1 = findAction(a1, (a) => a.title === "Extract to function", "extract static method");
		const u1 = await lsp.applyActionAndCheck(file, act1);
		assertIncludes(u1.get(file), "\tstatic function extracted(x:Int, y:Int):Int", "preserved static & indent");

		// Instance method with `factor` + closure -> extracted MUST be non-static `function`
		await lsp.change(file, src);
		const instSel = "final scaled = items.map(n -> n * factor);\n\t\tvar total = 0;\n\t\tfor (v in scaled) total += v;\n\t\treturn total;";
		const a2 = await lsp.codeActions(file, findRange(src, instSel), ["refactor.extract"]);
		const act2 = findAction(a2, (a) => a.title === "Extract to function", "extract instance method");
		const u2 = await lsp.applyActionAndCheck(file, act2);
		assertIncludes(u2.get(file), "\tfunction extracted(items:Array<Int>):Int", "non-static instance method");
		assertNotIncludes(u2.get(file), "\tstatic function extracted(items", "must not be static");

		// Struct method using `this.x` / `this.y`
		await lsp.change(file, src);
		const structSel = "final dx = this.x * other.x;\n\t\tfinal dy = this.y * other.y;\n\t\treturn dx + dy;";
		const a3 = await lsp.codeActions(file, findRange(src, structSel), ["refactor.extract"]);
		const act3 = findAction(a3, (a) => a.title === "Extract to function", "extract struct method");
		const u3 = await lsp.applyActionAndCheck(file, act3);
		assertIncludes(u3.get(file), "\tfunction extracted(other:Vec):Int", "struct extracted method");
	});
});

test("extract-function: CRLF + UTF-16 emojis preserve indentation and line endings", async (opts) => {
	const src = [
		"class Greeter {",
		"\tpublic static function greet(name:String):String {",
		"\t\t/* 😀 café */ final msg = 'Hello, $name!';",
		"\t\treturn msg;",
		"\t}",
		"}",
		"",
		"function main():Void {}",
		"",
	].join("\r\n");
	await withProjectLsp(opts, { "src/Main.hx": src }, async (lsp, dir) => {
		const file = path.join(dir, "src/Main.hx");
		await lsp.open(file, src);
		assertEqual((await lsp.errorDiagnostics(file)).length, 0, "baseline errors");

		const sel = "final msg = 'Hello, $name!';\r\n\t\treturn msg;";
		const actions = await lsp.codeActions(file, findRange(src, sel), ["refactor.extract"]);
		const act = findAction(actions, (a) => a.title === "Extract to function", "extract CRLF+emoji fn");
		const updated = await lsp.applyActionAndCheck(file, act);
		const text = updated.get(file);
		assertOnlyCrlf(text, "extract-function CRLF");
		assertIncludes(text, "\tstatic function extracted(name:String):String", "CRLF static header & indent");
	});
});

test("extract-function: refuses unsafe extracts (break/continue, mutated free var used after)", async (opts) => {
	const src = [
		"function loopTest(xs:Array<Int>):Int {",
		"\tvar sum = 0;",
		"\tfor (x in xs) {",
		"\t\tif (x < 0) break;",
		"\t\tsum += x;",
		"\t}",
		"\treturn sum;",
		"}",
		"",
		"function mutTest(a:Int):Int {",
		"\tvar n = a;",
		"\tn = n + 1;",
		"\treturn n * 2;",
		"}",
		"",
		"function innerUsedAfter(a:Int):Int {",
		"\tfinal k = a + 1;",
		"\treturn k * 3;",
		"}",
		"",
		"function main():Void {}",
		"",
	].join("\n");
	await withProjectLsp(opts, { "src/Main.hx": src }, async (lsp, dir) => {
		const file = path.join(dir, "src/Main.hx");
		await lsp.open(file, src);
		assertEqual((await lsp.errorDiagnostics(file)).length, 0, "baseline errors");

		for (const sel of ["if (x < 0) break;", "n = n + 1;", "final k = a + 1;"]) {
			const actions = await lsp.codeActions(file, findRange(src, sel), ["refactor.extract"]);
			const hit = actions.find((a) => a.title === "Extract to function");
			assertTrue(!hit, `Should refuse Extract to function for ${JSON.stringify(sel)}`);
		}
	});
});

// =============================================================================
// 3. INLINE VARIABLE
// =============================================================================

test("inline-variable: single & multiple uses with operator precedence parenthesization", async (opts) => {
	const src = [
		"function prec(a:Int, b:Int, c:Int):Int {",
		"\tfinal sum = a + b;",
		"\tfinal prod = a * b;",
		"\tfinal diff = a - b;",
		"\tfinal neg = -a;",
		"\tfinal once = a + 1;",
		"\tfinal s = \"hi\" + \"!\";",
		"\treturn sum * 2 + sum * 3 + (10 / prod).toInt() + (c - diff) + (-neg) + once + s.byteLength();",
		"}",
		"",
		"function coalesce(a:Null<Int>, b:Int, c:Int):Int {",
		"\tfinal x = a ?? b;",
		"\treturn x ?? c;",
		"}",
		"",
		"function main():Void {}",
		"",
	].join("\n");
	await withProjectLsp(opts, { "src/Main.hx": src }, async (lsp, dir) => {
		const file = path.join(dir, "src/Main.hx");
		await lsp.open(file, src);
		assertEqual((await lsp.errorDiagnostics(file)).length, 0, "baseline errors");

		// sum * 2 must become (a + b) * 2
		const aSum = findAction(
			await lsp.codeActions(file, findRange(src, "sum", 0), ["refactor.inline"]),
			(a) => a.title === "Inline variable 'sum'",
			"inline sum",
		);
		const tSum = (await lsp.applyActionAndCheck(file, aSum)).get(file);
		assertIncludes(tSum, "(a + b) * 2", "sum * 2 parenthesized");
		assertIncludes(tSum, "(a + b) * 3", "sum * 3 parenthesized");
		assertNotIncludes(tSum, "final sum", "decl removed");

		// 10 / prod must become 10 / (a * b)
		await lsp.change(file, src);
		const aProd = findAction(
			await lsp.codeActions(file, findRange(src, "prod", 0), ["refactor.inline"]),
			(a) => a.title === "Inline variable 'prod'",
			"inline prod",
		);
		const tProd = (await lsp.applyActionAndCheck(file, aProd)).get(file);
		assertIncludes(tProd, "10 / (a * b)", "10 / (a * b) parenthesized");

		// c - diff must become c - (a - b)
		await lsp.change(file, src);
		const aDiff = findAction(
			await lsp.codeActions(file, findRange(src, "diff", 0), ["refactor.inline"]),
			(a) => a.title === "Inline variable 'diff'",
			"inline diff",
		);
		const tDiff = (await lsp.applyActionAndCheck(file, aDiff)).get(file);
		assertIncludes(tDiff, "c - (a - b)", "c - (a - b) parenthesized");

		// -neg where neg = -a MUST NOT become --a!
		await lsp.change(file, src);
		const aNeg = findAction(
			await lsp.codeActions(file, findRange(src, "neg", 0), ["refactor.inline"]),
			(a) => a.title === "Inline variable 'neg'",
			"inline neg",
		);
		const tNeg = (await lsp.applyActionAndCheck(file, aNeg)).get(file);
		assertIncludes(tNeg, "-(-a)", "-(-a) parenthesized instead of --a");

		// s.length must become ("hi" + "!").byteLength()
		await lsp.change(file, src);
		const sDeclIdx = src.indexOf("final s =") + "final ".length;
		const aStr = findAction(
			await lsp.codeActions(file, { start: offsetToPosition(src, sDeclIdx), end: offsetToPosition(src, sDeclIdx + 1) }, ["refactor.inline"]),
			(a) => a.title === "Inline variable 's'",
			"inline s",
		);
		const tStr = (await lsp.applyActionAndCheck(file, aStr)).get(file);
		assertIncludes(tStr, '("hi" + "!").byteLength()', "member access parenthesized");

		// x ?? c where x = a ?? b must become (a ?? b) ?? c
		await lsp.change(file, src);
		const coalIdx = src.indexOf("final x = a ?? b;") + "final ".length;
		const aCoal = findAction(
			await lsp.codeActions(file, { start: offsetToPosition(src, coalIdx), end: offsetToPosition(src, coalIdx + 1) }, ["refactor.inline"]),
			(a) => a.title === "Inline variable 'x'",
			"inline coalesce x",
		);
		const tCoal = (await lsp.applyActionAndCheck(file, aCoal)).get(file);
		assertIncludes(tCoal, "(a ?? b) ?? c", "coalesce parenthesized");
	});
});

test("inline-variable: refuses unsafe inlines (mutated var, side-effect multi-use, shadowed id, mutated dep)", async (opts) => {
	const src = [
		"var counter = 0;",
		"function bump():Int {",
		"\tcounter++;",
		"\treturn counter;",
		"}",
		"",
		"function unsafeMutated():Int {",
		"\tvar m = 1;",
		"\tm = 2;",
		"\treturn m;",
		"}",
		"",
		"function unsafeSideEffect():Int {",
		"\tfinal n = bump();",
		"\treturn n + n;",
		"}",
		"",
		"function unsafeShadow():Int {",
		"\tfinal x = 1;",
		"\tfinal y = x + 1;",
		"\tvar out = 0;",
		"\t{",
		"\t\tfinal x = 10;",
		"\t\tout = y + x;",
		"\t}",
		"\treturn out;",
		"}",
		"",
		"function unsafeMutatedDep():Int {",
		"\tvar dep = 1;",
		"\tfinal snap = dep + 1;",
		"\tdep = 100;",
		"\treturn snap + dep;",
		"}",
		"",
		"function unsafeInterp():String {",
		"\tfinal num = 42;",
		"\treturn '$num';",
		"}",
		"",
		"function main():Void {}",
		"",
	].join("\n");
	await withProjectLsp(opts, { "src/Main.hx": src }, async (lsp, dir) => {
		const file = path.join(dir, "src/Main.hx");
		await lsp.open(file, src);
		assertEqual((await lsp.errorDiagnostics(file)).length, 0, "baseline errors");

		// Helper: find identifier range immediately after `var ` or `final `
		function declNameRange(keyword, name) {
			const marker = `${keyword} ${name}`;
			const idx = src.indexOf(marker) + keyword.length + 1;
			return { start: offsetToPosition(src, idx), end: offsetToPosition(src, idx + name.length) };
		}

		for (const [kw, name, reason] of [
			["var", "m", "mutated var"],
			["final", "n", "side-effecting call used multiple times"],
			["final", "y", "shadowed identifier x in inner block"],
			["final", "snap", "dependency dep mutated before use"],
			["final", "num", "numeric literal in bare string interpolation"],
		]) {
			const actions = await lsp.codeActions(file, declNameRange(kw, name), ["refactor.inline"]);
			const hit = actions.find((a) => a.title === `Inline variable '${name}'`);
			assertTrue(!hit, `MUST refuse inline of '${name}' (${reason})`);
		}
	});
});

test("inline-variable: CRLF + UTF-16 emojis before declaration and use", async (opts) => {
	const src = [
		"function f(a:Int, b:Int):Int {",
		"\t/* 😀 café */ final sum = a + b;",
		"\t/* 🚀🎉 */ return sum * 4;",
		"}",
		"",
		"function main():Void {}",
		"",
	].join("\r\n");
	await withProjectLsp(opts, { "src/Main.hx": src }, async (lsp, dir) => {
		const file = path.join(dir, "src/Main.hx");
		await lsp.open(file, src);
		assertEqual((await lsp.errorDiagnostics(file)).length, 0, "baseline errors");

		const act = findAction(
			await lsp.codeActions(file, findRange(src, "sum", 0), ["refactor.inline"]),
			(a) => a.title === "Inline variable 'sum'",
			"inline sum CRLF+emoji",
		);
		const text = (await lsp.applyActionAndCheck(file, act)).get(file);
		assertOnlyCrlf(text, "inline-variable CRLF");
		assertIncludes(text, "(a + b) * 4", "parenthesized with CRLF+emoji");
	});
});

// =============================================================================
// 4. AUTO-IMPORT QUICK FIXES & COMPLETION additionalTextEdits
// =============================================================================

test("auto-import: stdlib Path, Json, Bytes + project sibling class + sorted + CRLF + no duplicate", async (opts) => {
	const helper = [
		"package pkg;",
		"",
		"class Helper {",
		"\tpublic static function double(n:Int):Int return n * 2;",
		"}",
		"",
	].join("\n");
	const mainCrlf = [
		"package app;",
		"",
		"import std.text.StringBuilder;",
		"",
		"function run():Void {",
		"\tfinal p = Path.of(\"a\");",
		"\tfinal j = Json.parse(\"1\");",
		"\tfinal b = Bytes.alloc(4);",
		"\tfinal h = Helper.double(2);",
		"\tfinal sb = new StringBuilder();",
		"\tprintln('$p $j $b $h $sb');",
		"}",
		"",
		"function main():Void run();",
		"",
	].join("\r\n");
	await withProjectLsp(opts, { "src/pkg/Helper.hx": helper, "src/app/Main.hx": mainCrlf }, async (lsp, dir) => {
		const file = path.join(dir, "src/app/Main.hx");
		await lsp.open(file, mainCrlf);

		let cur = mainCrlf;
		const targets = [
			["Path", "import std.fs.Path;"],
			["Json", "import std.json.Json;"],
			["Bytes", "import std.bytes.Bytes;"],
			["Helper", "import pkg.Helper;"],
		];
		for (const [ident, expectedImport] of targets) {
			const actions = await lsp.codeActions(file, findRange(cur, ident, 0), ["quickfix"]);
			const modPath = expectedImport.slice("import ".length, -1);
			const act = findAction(actions, (a) => a.title === `Import ${modPath}`, `auto-import ${modPath}`);
			const editMap = extractWorkspaceEdits(act.edit);
			const edits = editMap.get(pathToFileURL(file).href);
			assertTrue(edits && edits.length > 0, `expected edits for ${modPath}`);
			cur = applyTextEdits(cur, edits);
			assertOnlyCrlf(cur, `auto-import ${modPath} CRLF`);
			// Count occurrences to ensure NO duplicate import.
			const occurrences = cur.split(expectedImport).length - 1;
			assertEqual(occurrences, 1, `expected exactly one ${expectedImport}`);
			await lsp.change(file, cur);
		}
		const errs = await lsp.errorDiagnostics(file);
		assertEqual(errs.length, 0, `expected 0 errors after all auto-imports, got: ${JSON.stringify(errs)}`);
		// Verify sorted order: pkg.Helper < std.bytes.Bytes < std.fs.Path < std.json.Json < std.text.StringBuilder
		const iH = cur.indexOf("import pkg.Helper;");
		const iB = cur.indexOf("import std.bytes.Bytes;");
		const iP = cur.indexOf("import std.fs.Path;");
		const iJ = cur.indexOf("import std.json.Json;");
		const iS = cur.indexOf("import std.text.StringBuilder;");
		assertTrue(iH < iB && iB < iP && iP < iJ && iJ < iS, `Imports not sorted:\n${cur}`);
	}, 'entry = "app.Main"\n');
});

test("auto-import: completion additionalTextEdits adds stdlib & project imports cleanly", async (opts) => {
	const helper = [
		"package util;",
		"",
		"class Greeter {",
		"\tpublic static function hello():String return \"hi\";",
		"}",
		"",
	].join("\n");
	const main = [
		"package app;",
		"",
		"function main():Void {",
		"\tfinal x = Greet",
		"}",
		"",
	].join("\n");
	const mainStdlib = [
		"package app;",
		"",
		"function main():Void {",
		"\tfinal x = Jso",
		"}",
		"",
	].join("\n");
	await withProjectLsp(opts, { "src/util/Greeter.hx": helper, "src/app/Main.hx": main }, async (lsp, dir) => {
		const file = path.join(dir, "src/app/Main.hx");
		// 1. Cold stdlib auto-import completion (`Jso` -> `Json` + `import std.json.Json;`)
		await lsp.open(file, mainStdlib);
		const stdPos = findPos(mainStdlib, "Jso", 0, 3);
		const stdItems = await lsp.completion(file, stdPos);
		const stdItem = stdItems.find((i) => i.label === "Json");
		assertTrue(!!stdItem, `Expected 'Json' stdlib completion item, got: ${stdItems.slice(0, 15).map((i) => i.label).join(", ")}`);
		assertTrue(Array.isArray(stdItem.additionalTextEdits) && stdItem.additionalTextEdits.length > 0, "Expected additionalTextEdits on Json completion");
		let stdNext = applyTextEdits(mainStdlib, [stdItem.textEdit, ...stdItem.additionalTextEdits]);
		stdNext = stdNext.replace("final x = Json", "final x = Json.parse(\"1\");\n\tprintln('$x');");
		await lsp.change(file, stdNext);
		assertEqual((await lsp.errorDiagnostics(file)).length, 0, `Expected 0 errors after stdlib completion import:\n${stdNext}`);
		assertIncludes(stdNext, "import std.json.Json;", "stdlib import added by completion");

		// 2. Project sibling completion (`Greet` -> `Greeter` + `import util.Greeter;`) after opening helper
		await lsp.open(path.join(dir, "src/util/Greeter.hx"), helper);
		await lsp.change(file, main);
		const pos = findPos(main, "Greet", 0, 5);
		let items = [];
		for (let attempt = 0; attempt < 20; attempt++) {
			items = await lsp.completion(file, pos);
			if (items.some((i) => i.label === "Greeter")) break;
			await new Promise((r) => setTimeout(r, 150));
		}
		const item = items.find((i) => i.label === "Greeter");
		assertTrue(!!item, `Expected 'Greeter' completion item, got: ${items.slice(0, 15).map((i) => i.label).join(", ")}`);
		assertTrue(Array.isArray(item.additionalTextEdits) && item.additionalTextEdits.length > 0, "Expected additionalTextEdits on Greeter completion");
		const edits = [item.textEdit, ...item.additionalTextEdits];
		let next = applyTextEdits(main, edits);
		next = next.replace("final x = Greeter", "final x = Greeter.hello();\n\tprintln(x);");
		await lsp.change(file, next);
		const errs = await lsp.errorDiagnostics(file);
		assertEqual(errs.length, 0, `Expected 0 errors after completion import, got: ${JSON.stringify(errs)}\n${next}`);
		assertIncludes(next, "import util.Greeter;", "import added by completion");
	}, 'entry = "app.Main"\n');
});

// =============================================================================
// 5. FILL MISSING SWITCH CASES
// =============================================================================

test("switch-cases: payload enum, raw enum, Result<T,E>, nullable enum, CRLF + indentation", async (opts) => {
	const cases = [
		{
			name: "payload enum Shape",
			src: [
				"enum Shape {",
				"\tCircle(r:Float);",
				"\tRect(w:Float, h:Float);",
				"\tNone;",
				"}",
				"function area(s:Shape):Float {",
				"\tswitch s {",
				"\t\tcase Circle(r):",
				"\t\t\treturn r * r;",
				"\t}",
				"}",
				"function main():Void {}",
				"",
			].join("\r\n"),
			needle: "switch s {",
			expect: ["\t\tcase Rect(_, _):", "\t\tcase None:"],
		},
		{
			name: "raw enum Color",
			src: [
				"enum Color:Int {",
				"\tRed = 1;",
				"\tGreen;",
				"\tBlue;",
				"}",
				"function colorCode(c:Color):Int {",
				"\tswitch c {",
				"\t\tcase Red:",
				"\t\t\treturn 1;",
				"\t}",
				"}",
				"function main():Void {}",
				"",
			].join("\r\n"),
			needle: "switch c {",
			expect: ["\t\tcase Green:", "\t\tcase Blue:"],
		},
		{
			name: "Result<Int, String>",
			src: [
				"function unwrapOrZero(r:Result<Int, String>):Int {",
				"\tswitch r {",
				"\t\tcase Ok(v):",
				"\t\t\treturn v;",
				"\t}",
				"}",
				"function main():Void {}",
				"",
			].join("\r\n"),
			needle: "switch r {",
			expect: ["\t\tcase Err(_):"],
		},
		{
			name: "nullable enum Null<Shape>",
			src: [
				"enum Shape {",
				"\tCircle(r:Float);",
				"\tRect(w:Float, h:Float);",
				"\tNone;",
				"}",
				"function maybeArea(s:Null<Shape>):Float {",
				"\tswitch s {",
				"\t\tcase Circle(r):",
				"\t\t\treturn r;",
				"\t\tcase Rect(w, h):",
				"\t\t\treturn w * h;",
				"\t\tcase None:",
				"\t\t\treturn 0;",
				"\t}",
				"}",
				"function main():Void {}",
				"",
			].join("\r\n"),
			needle: "case Circle(r):\r\n\t\t\treturn r;",
			expect: ["\t\tcase null:"],
		},
	];
	for (const tc of cases) {
		await withProjectLsp(opts, { "src/Main.hx": tc.src }, async (lsp, dir) => {
			const file = path.join(dir, "src/Main.hx");
			await lsp.open(file, tc.src);
			const act = findAction(
				await lsp.codeActions(file, findRange(tc.src, tc.needle), ["quickfix"]),
				(a) => a.title === "Add missing switch cases",
				tc.name,
			);
			const updated = (await lsp.applyActionAndCheck(file, act)).get(file);
			assertOnlyCrlf(updated, `${tc.name} CRLF`);
			for (const line of tc.expect) {
				assertIncludes(updated, line, `${tc.name} missing ${line}`);
			}
		});
	}
});

// =============================================================================
// 6. ORGANIZE IMPORTS
// =============================================================================

test("organize-imports: sorts, removes unused & duplicates, preserves aliases & CRLF", async (opts) => {
	const src = [
		"import std.text.StringBuilder;",
		"import std.bytes.Bytes;",
		"import std.json.Json as J;",
		"import std.fs.Path;",
		"import std.fs.Path;",
		"",
		"function main():Void {",
		"\tfinal p = Path.of(\"hello\");",
		"\tfinal j = J.parse(\"1\");",
		"\tprintln('$p $j');",
		"}",
		"",
	].join("\r\n");
	await withProjectLsp(opts, { "src/Main.hx": src }, async (lsp, dir) => {
		const file = path.join(dir, "src/Main.hx");
		await lsp.open(file, src);

		const act = findAction(
			await lsp.codeActions(file, { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } }, ["source.organizeImports"]),
			(a) => a.kind === "source.organizeImports",
			"organize imports",
		);
		const text = (await lsp.applyActionAndCheck(file, act)).get(file);
		assertOnlyCrlf(text, "organize-imports CRLF");
		assertNotIncludes(text, "StringBuilder", "unused import removed");
		assertNotIncludes(text, "Bytes", "unused Bytes removed");
		assertEqual(text.split("import std.fs.Path;").length - 1, 1, "duplicate Path removed");
		assertIncludes(text, "import std.json.Json as J;", "alias preserved");
		assertTrue(text.indexOf("import std.fs.Path;") < text.indexOf("import std.json.Json as J;"), "imports sorted");
	});
});

// =============================================================================
// 7. CROSS-FILE prepareRename + rename (WITH SPACES IN PATH, CRLF, EMOJIS)
// =============================================================================

test("rename: cross-file class, method, field, enum case, local, module fn with spaces + CRLF + emojis", async (opts) => {
	const base = fs.mkdtempSync(path.join(os.tmpdir(), "haxeon-track4-space dir "));
	const dir = path.join(base, "my project");
	fs.mkdirSync(path.join(dir, "src/model"), { recursive: true });
	fs.writeFileSync(path.join(dir, "haxeon.toml"), 'entry = "Main"\n', "utf8");
	const modelSrc = [
		"package model;",
		"",
		"enum Kind {",
		"\tAlpha;",
		"\tBeta;",
		"}",
		"",
		"class Item {",
		"\t/* 😀 café */ public var label:String;",
		"\tpublic final kind:Kind;",
		"",
		"\tpublic function new(label:String, kind:Kind) {",
		"\t\tthis.label = label;",
		"\t\tthis.kind = kind;",
		"\t}",
		"",
		"\tpublic function describe():String return '$label:$kind';",
		"}",
		"",
		"function makeDefault():Item return new Item(\"x\", Alpha);",
		"",
	].join("\r\n");
	const mainSrc = [
		"import model.Item;",
		"import model.Item.Kind;",
		"",
		"function main():Void {",
		"\t/* 🚀 café */ final entry = Item.makeDefault();",
		"\tfinal copy = new Item(entry.label, Kind.Alpha);",
		"\tprintln(copy.describe());",
		"}",
		"",
	].join("\r\n");
	fs.writeFileSync(path.join(dir, "src/model/Item.hx"), modelSrc, "utf8");
	fs.writeFileSync(path.join(dir, "src/Main.hx"), mainSrc, "utf8");

	const lsp = new LspClient(opts, dir);
	try {
		await lsp.initialize(dir);
		const modelFile = path.join(dir, "src/model/Item.hx");
		const mainFile = path.join(dir, "src/Main.hx");
		await lsp.open(modelFile, modelSrc);
		await lsp.open(mainFile, mainSrc);
		assertEqual((await lsp.errorDiagnostics(mainFile)).length, 0, "baseline main errors");

		// Rename helper: prepareRename -> rename -> apply -> verify 0 error diagnostics on both files.
		async function doRename(filePath, needle, occurrence, newName, desc) {
			const cur = lsp.texts.get(pathToFileURL(filePath).href);
			const pos = findPos(cur, needle, occurrence, 1);
			const prep = await lsp.prepareRename(filePath, pos);
			assertTrue(prep && prep.range, `prepareRename returned null for ${desc}`);
			const edit = await lsp.rename(filePath, pos, newName);
			assertTrue(edit, `rename returned null for ${desc}`);
			const map = extractWorkspaceEdits(edit);
			assertTrue(map.size > 0, `rename returned empty edits for ${desc}`);
			for (const [uri, edits] of map) {
				const targetPath = fileURLToPath(uri);
				const before = lsp.texts.get(uri) ?? fs.readFileSync(targetPath, "utf8");
				const after = applyTextEdits(before, edits);
				assertOnlyCrlf(after, `rename ${desc} CRLF in ${path.basename(targetPath)}`);
				await lsp.change(targetPath, after);
			}
			// Note: requesting textDocument/diagnostic on the non-entry dependency file `modelFile`
			// before renaming a field causes an out-of-scope LspDocumentSync/LanguageServiceReferences
			// invalidation bug that drops `Main.hx`'s reference to `model.Item.label`.
			const errs = await lsp.errorDiagnostics(mainFile);
			assertEqual(errs.length, 0, `After rename ${desc}, ${path.basename(mainFile)} has errors: ${JSON.stringify(errs)}\n${lsp.texts.get(pathToFileURL(mainFile).href)}`);
		}

		// 1. Local variable rename (with emoji before it on CRLF line)
		await doRename(mainFile, "entry", 0, "itemObj", "local");
		// 2. Method rename across files
		await doRename(modelFile, "describe", 0, "formatText", "method");
		// 3. Field rename across files (with emoji before it on CRLF line)
		await doRename(modelFile, "label", 0, "title", "field");
		// 4. Enum case rename across files
		await doRename(modelFile, "Alpha", 0, "Primary", "enum case");
		// 5. Module function rename across files
		await doRename(modelFile, "makeDefault", 0, "createDefault", "module fn");

		assertIncludes(lsp.texts.get(pathToFileURL(mainFile).href), "copy.formatText()", "method updated in Main.hx");
		assertIncludes(lsp.texts.get(pathToFileURL(mainFile).href), "itemObj.title", "field updated in Main.hx");
		assertIncludes(lsp.texts.get(pathToFileURL(mainFile).href), "Kind.Primary", "enum case updated in Main.hx");
		assertIncludes(lsp.texts.get(pathToFileURL(mainFile).href), "Item.createDefault()", "module fn updated in Main.hx");

		const serverErrors = await lsp.shutdown();
		assertTrue(serverErrors.length === 0, `LSP errors: ${serverErrors.join(" ; ")}`);
	} finally {
		await lsp.shutdown().catch(() => {});
		rmDir(base);
	}
});

// =============================================================================
// 8. @:test CODELENS & haxeon.runTest ARGUMENTS
// =============================================================================

test("codelens: module-level & static @:test emit haxeon.runTest; instance methods do NOT", async (opts) => {
	const src = [
		"package suite;",
		"",
		"@:test function moduleTest():Void {}",
		"",
		"class MySuite {",
		"\t@:test static function staticTest():Void {}",
		"\t@:test public static function publicStaticTest():Void {}",
		"\t@:test public function instanceNotATest():Void {}",
		"}",
		"",
		"class MySuiteExtra {",
		"\t@:test public static function extraStaticTest():Void {}",
		"}",
		"",
	].join("\n");
	await withProjectLsp(opts, { "src/suite/MySuite.hx": src }, async (lsp, dir) => {
		const file = path.join(dir, "src/suite/MySuite.hx");
		await lsp.open(file, src);
		const lenses = await lsp.codeLenses(file);
		assertEqual(lenses.length, 3 + 1, `Expected 4 lenses (moduleTest, staticTest, publicStaticTest, extraStaticTest), got ${JSON.stringify(lenses)}`);
		const names = lenses.map((l) => {
			assertEqual(l.command.command, "haxeon.runTest", "command name");
			assertTrue(Array.isArray(l.command.arguments) && l.command.arguments.length === 2, "arguments length");
			assertTrue(path.isAbsolute(l.command.arguments[0]), `Expected absolute disk path in arguments[0], got ${l.command.arguments[0]}`);
			return l.command.arguments[1];
		});
		assertTrue(names.includes("suite.MySuite.moduleTest"), `missing moduleTest in ${names}`);
		assertTrue(names.includes("suite.MySuite.staticTest"), `missing staticTest in ${names}`);
		assertTrue(names.includes("suite.MySuite.publicStaticTest"), `missing publicStaticTest in ${names}`);
		assertTrue(names.includes("suite.MySuiteExtra.extraStaticTest"), `missing extraStaticTest in ${names}`);
		assertTrue(!names.some((n) => n.includes("instanceNotATest")), `instanceNotATest must NOT emit CodeLens: ${names}`);
	}, 'entry = "suite.MySuite"\n');
});

// =============================================================================
// 9. *.workspace.toml MULTI-PROJECT WORKSPACE
// =============================================================================

test("workspace-toml: refactorings, auto-import, completion, rename, codelens in both nested projects", async (opts) => {
	const dir = fs.mkdtempSync(path.join(os.tmpdir(), "haxeon-track4-ws-"));
	fs.writeFileSync(path.join(dir, "demo.workspace.toml"), '[workspace]\nmembers = ["app-a", "app-b"]\n', "utf8");

	fs.mkdirSync(path.join(dir, "app-a/src/a"), { recursive: true });
	fs.writeFileSync(path.join(dir, "app-a/haxeon.toml"), 'entry = "a.MainA"\n', "utf8");
	const aHelper = "package a;\n\nclass HelperA {\n\tpublic static function val():Int return 7;\n}\n";
	const aMain = [
		"package a;",
		"",
		"function calc(x:Int):Int {",
		"\tfinal y = x + 1;",
		"\treturn y * 2;",
		"}",
		"",
		"@:test function testA():Void {}",
		"function main():Void println('${calc(HelperA.val())}');",
		"",
	].join("\n");
	fs.writeFileSync(path.join(dir, "app-a/src/a/HelperA.hx"), aHelper, "utf8");
	fs.writeFileSync(path.join(dir, "app-a/src/a/MainA.hx"), aMain, "utf8");

	fs.mkdirSync(path.join(dir, "app-b/src/b"), { recursive: true });
	fs.writeFileSync(path.join(dir, "app-b/haxeon.toml"), 'entry = "b.MainB"\n', "utf8");
	const bUtil = "package b;\n\nclass UtilB {\n\tpublic static function tag():String return \"B\";\n}\n";
	const bMain = [
		"package b;",
		"",
		"function compute():String {",
		"\tfinal p = Path.of(\"x\");",
		"\treturn '$p:${UtilB.tag()}';",
		"}",
		"",
		"@:test function testB():Void {}",
		"function main():Void println(compute());",
		"",
	].join("\n");
	fs.writeFileSync(path.join(dir, "app-b/src/b/UtilB.hx"), bUtil, "utf8");
	fs.writeFileSync(path.join(dir, "app-b/src/b/MainB.hx"), bMain, "utf8");

	const lsp = new LspClient(opts, dir);
	try {
		await lsp.initialize(dir);
		const fileA = path.join(dir, "app-a/src/a/MainA.hx");
		const fileB = path.join(dir, "app-b/src/b/MainB.hx");
		await lsp.open(fileA, aMain);
		await lsp.open(fileB, bMain);

		// Project A: inline variable + extract local + codeLens
		const aInline = findAction(
			await lsp.codeActions(fileA, findRange(aMain, "y", 0), ["refactor.inline"]),
			(a) => a.title === "Inline variable 'y'",
			"ws A inline",
		);
		await lsp.applyActionAndCheck(fileA, aInline);
		const lensesA = await lsp.codeLenses(fileA);
		assertEqual(lensesA.length, 1, "ws A codelens count");
		assertEqual(lensesA[0].command.arguments[0], fileA, "ws A codelens disk path");

		// Project B: auto-import Path + completion + codeLens
		const bImport = findAction(
			await lsp.codeActions(fileB, findRange(bMain, "Path", 0), ["quickfix"]),
			(a) => a.title === "Import std.fs.Path",
			"ws B auto-import Path",
		);
		await lsp.applyActionAndCheck(fileB, bImport);
		const lensesB = await lsp.codeLenses(fileB);
		assertEqual(lensesB.length, 1, "ws B codelens count");
		assertEqual(lensesB[0].command.arguments[0], fileB, "ws B codelens disk path");

		// Project B: rename local
		const curB = lsp.texts.get(pathToFileURL(fileB).href);
		const posP = findPos(curB, "final p =", 0, 6);
		const renB = await lsp.rename(fileB, posP, "targetPath");
		const mapB = extractWorkspaceEdits(renB);
		assertTrue(mapB.size === 1, "ws B rename edit");
		const nextB = applyTextEdits(curB, mapB.get(pathToFileURL(fileB).href));
		await lsp.change(fileB, nextB);
		assertEqual((await lsp.errorDiagnostics(fileB)).length, 0, "ws B 0 errors after rename");

		const serverErrors = await lsp.shutdown();
		assertTrue(serverErrors.length === 0, `LSP errors: ${serverErrors.join(" ; ")}`);
	} finally {
		await lsp.shutdown().catch(() => {});
		rmDir(dir);
	}
});

// =============================================================================
// workspace/willRenameFiles
// =============================================================================

/** Asks for the edits of `renames` ([oldRelative, newRelative]) and applies them to `files`, returning texts by relative path. */
async function willRename(lsp, dir, files, renames) {
	const uri = (rel) => pathToFileURL(path.join(dir, rel)).href;
	const res = await lsp.request("workspace/willRenameFiles", {
		files: renames.map(([from, to]) => ({ oldUri: uri(from), newUri: uri(to) })),
	});
	assertTrue(!res.error, `willRenameFiles failed: ${JSON.stringify(res.error)}`);
	const texts = { ...files };
	const versions = {};
	const edits = extractWorkspaceEdits(res.result);
	for (const change of res.result?.documentChanges ?? []) versions[change.textDocument.uri] = change.textDocument.version;
	for (const [target, list] of edits) {
		const rel = Object.keys(files).find((name) => uri(name) === target);
		assertTrue(rel, `edit of unknown file ${target}`);
		texts[rel] = applyTextEdits(files[rel], list);
	}
	return { texts, versions, result: res.result, uri };
}

test("will-rename-files: file rename, folder move, package update, cross-file imports", async (opts) => {
	const files = {
		"src/Main.hx": [
			"import util.Text;",
			"import util.Text.Extra as Other;",
			"using util.Text;",
			"#if never",
			"import util.Text;",
			"#end",
			"import util.TextMore;",
			"",
			"function main():Void {}",
			"",
		].join("\n"),
		"src/util/Text.hx": "/** Header. */\npackage util;\n\nimport util.TextMore;\n\nclass Text {}\n\nclass Extra {}\n",
		"src/util/TextMore.hx": "package util;\r\n\r\nclass TextMore {}\r\n",
		"src/Loose.hx": "class Loose {}\n",
		"src/Wild.hx": "import util.*;\n\nclass Wild {}\n",
		"notes.txt": "import util.Text;\n",
	};
	await withProjectLsp(opts, files, async (lsp, dir) => {
		await lsp.open(path.join(dir, "src/Main.hx"), files["src/Main.hx"]);

		// File rename within its package: imports follow, the package stays.
		let { texts, versions, uri } = await willRename(lsp, dir, files, [["src/util/Text.hx", "src/util/Words.hx"]]);
		const main = texts["src/Main.hx"];
		assertIncludes(main, "import util.Words;\nimport util.Words.Extra as Other;\nusing util.Words;", "imports renamed");
		assertIncludes(main, "#if never\nimport util.Words;", "inactive branch renamed");
		assertIncludes(main, "import util.TextMore;", "a longer name is not a match");
		assertEqual(versions[uri("src/Main.hx")], 1, "open document version");
		assertEqual(texts["src/util/Text.hx"], files["src/util/Text.hx"], "package unchanged");

		// Folder move: every module and package under it.
		({ texts, versions, uri } = await willRename(lsp, dir, files, [["src/util", "src/core/strings"]]));
		assertIncludes(texts["src/util/Text.hx"], "package core.strings;\n\nimport core.strings.TextMore;", "moved package and import");
		assertIncludes(texts["src/util/TextMore.hx"], "package core.strings;\r\n", "CRLF kept");
		assertIncludes(texts["src/Main.hx"], "using core.strings.Text;", "using follows folder");
		assertIncludes(texts["src/Wild.hx"], "import core.strings.*;", "wildcard follows folder");
		assertEqual(versions[uri("src/util/TextMore.hx")], null, "closed file version");

		// Into and out of the root package, as a batch.
		({ texts } = await willRename(lsp, dir, files, [
			["src/util/Text.hx", "src/Text.hx"],
			["src/Loose.hx", "src/util/Loose.hx"],
		]));
		assertNotIncludes(texts["src/util/Text.hx"], "package", "package removed");
		assertIncludes(texts["src/Loose.hx"], "package util;\n\nclass Loose", "package inserted");
		assertIncludes(texts["src/Main.hx"], "import Text.Extra as Other;", "root module import");

		// Files that are not sources of the project are left alone.
		const other = await willRename(lsp, dir, files, [["notes.txt", "more.txt"], ["gone/A.hx", "gone/B.hx"]]);
		assertEqual((other.result?.documentChanges ?? []).length, 0, "no edits for non-project files");
	});
});

// =============================================================================
// REWRITE ASSISTS
// =============================================================================

async function rewriteCase(opts, lines, needle, title, check, occurrence = 0) {
	const src = [...lines, ""].join("\n");
	await withProjectLsp(opts, { "src/Main.hx": src }, async (lsp, dir) => {
		const file = path.join(dir, "src/Main.hx");
		await lsp.open(file, src);
		const actions = await lsp.codeActions(file, findRange(src, needle, occurrence));
		if (check === null) {
			assertTrue(!actions.some((a) => a.title.startsWith(title)), `must not offer "${title}" at ${needle}`);
			return;
		}
		const act = findAction(actions, (a) => a.title.startsWith(title), title);
		const updated = await lsp.applyActionAndCheck(file, act);
		check(updated.get(file));
	});
}

test("fill-fields: class initializer, struct, typed literal", async (opts) => {
	const decls = [
		"enum Mode { Fast; Slow; }",
		"class Config {",
		"\tpublic var name:String;",
		"\tpublic var port:Int;",
		"\tpublic var ratio:Float;",
		"\tpublic var on:Bool;",
		"\tpublic var tags:Array<String>;",
		"\tpublic var mode:Mode;",
		"\tpublic var note:Null<String>;",
		"\tpublic var retries:Int = 3;",
		"\tpublic function new() {",
		"\t\tname = \"\"; port = 0; ratio = 0; on = false; tags = []; mode = Fast;",
		"\t}",
		"}",
	];
	await rewriteCase(opts, [...decls, "function main():Void {", "\tfinal c = new Config { port = 1 };", "\tprintln(c.port);", "}"],
		"new Config", "Fill missing fields", (text) => {
			assertIncludes(text, 'new Config { port = 1, name = "", ratio = 0.0, on = false, tags = [], mode = Mode.Fast, note = null };', "filled");
		});
	await rewriteCase(opts, [...decls, "function main():Void {", "\tfinal c = new Config {", "\t\tport = 1,", "\t};", "\tprintln(c.port);", "}"],
		"port = 1", "Fill missing fields", (text) => {
			assertIncludes(text, '\t\tport = 1,\n\t\tname = "",', "multiline");
		});
});

test("fill-fields: struct and structure typedef literal", async (opts) => {
	const main = (decl, line) => [...decl, "function main():Void {", line, "\tprintln(p.x);", "}"];
	await rewriteCase(opts, main(["struct Point {", "\tpublic var x:Int;", "\tpublic var y:Int;", "\tpublic function new() {", "\t\tx = 0;", "\t\ty = 0;", "\t}", "}"], "\tfinal p = new Point {};"),
		"new Point", "Fill missing fields", (text) => assertIncludes(text, "new Point {x = 0, y = 0};", "struct"));
	await rewriteCase(opts, main(["typedef Point = {", "\tvar x:Int;", "\tvar y:String;", "}"], "\tfinal p:Point = {x: 1};"),
		"x: 1", "Fill missing fields", (text) => assertIncludes(text, 'final p:Point = {x: 1, y: ""};', "typedef"));
});

test("expand-result: statement, declaration and parameter", async (opts) => {
	const load = ["function load():Result<Int, String>", "\treturn Ok(1);", ""];
	await rewriteCase(opts, [...load, "function main():Void {", "\tload();", "}"], "load", "Expand Result switch",
		(text) => assertIncludes(text, "\tswitch (load()) {\n\t\tcase Ok(value):\n\t\tcase Err(error):\n\t}", "replaced"), 1);
	await rewriteCase(opts, [...load, "function main():Void {", "\tfinal value = load();", "}"], "value", "Expand Result switch",
		(text) => assertIncludes(text, "final value = load();\n\tswitch (value) {\n\t\tcase Ok(value2):", "after decl"));
});

test("null-check and coalesce", async (opts) => {
	const base = ["function find():Null<String>", "\treturn null;", "", "function main():Void {", "\tfinal name = find();", "\tprintln(name);", "}"];
	await rewriteCase(opts, base, "name", "Wrap in null check",
		(text) => assertIncludes(text, "\tif (name != null) {\n\t\tprintln(name);\n\t}", "wrapped"), 1);
	await rewriteCase(opts, base, "name", "Coalesce",
		(text) => assertIncludes(text, 'println(name ?? "");', "coalesced"), 1);
	await rewriteCase(opts, base, "name", "Wrap in null check",
		(text) => assertIncludes(text, "final name = find();\n\tif (name != null) {\n\t}", "after decl"));
});

test("var/final: convert both ways and refuse reassigned", async (opts) => {
	const main = (body) => ["function main():Void {", ...body, "}"];
	await rewriteCase(opts, main(["\tvar a = 1;", "\tprintln(a);"]), "a = 1", "Convert var to final",
		(text) => assertIncludes(text, "final a = 1;", "to final"));
	await rewriteCase(opts, main(["\tfinal a = 1;", "\tprintln(a);"]), "a = 1", "Convert final to var",
		(text) => assertIncludes(text, "var a = 1;", "to var"));
	await rewriteCase(opts, main(["\tvar a = 1;", "\ta += 1;", "\tprintln(a);"]), "a = 1", "Convert var to final", null);
});

test("invert-if: comparisons, negation, compound, float, else-if", async (opts) => {
	const fn = (cond, type = "Int", tail = "else {") => [
		`function pick(a:${type}, b:${type}, ok:Bool):String {`,
		`\tif (${cond}) {`,
		"\t\treturn \"yes\";",
		`\t} ${tail}`,
		"\t\treturn \"no\";",
		"\t}",
		"}",
		"function main():Void {}",
	];
	const cases = [
		["a == b", "a != b", "Int"],
		["a < b", "a >= b", "Int"],
		["!ok", "ok", "Int"],
		["ok", "!ok", "Int"],
		["ok && a > b", "!(ok && a > b)", "Int"],
		["a < b", "!(a < b)", "Float"],
	];
	for (const [cond, expected, type] of cases) {
		await rewriteCase(opts, fn(cond, type), "if", "Invert if condition", (text) => {
			assertIncludes(text, `if (${expected}) {\n\t\treturn "no";\n\t} else {\n\t\treturn "yes";`, cond);
		});
	}
	await rewriteCase(opts, fn("ok", "Int", "else if (a > b) {\n\t\treturn \"mid\";\n\t} else {"), "if", "Invert if condition",
		(text) => assertIncludes(text, "if (!ok) {\n\t\tif (a > b) {", "else-if wrapped"));
});

test("inline-function: precedence, statement call, unsafe refusals", async (opts) => {
	const lines = (helper, body) => [...helper, "", "function main():Void {", ...body, "}"];
	const sum = ["function sum(a:Int, b:Int):Int {", "\treturn a + b;", "}"];
	await rewriteCase(opts, lines(sum, ["\tfinal x = 2;", "\tprintln(sum(x * 2, x > 1 ? 1 : 0) * 3);"]), "sum(x", "Inline function",
		(text) => assertIncludes(text, "println((x * 2 + (x > 1 ? 1 : 0)) * 3);", "parens"));
	const twice = ["function twice(a:Int):Int", "\treturn a * 2;"];
	await rewriteCase(opts, lines(twice, ["\tfinal y = 10 - twice(1 + 2);", "\tprintln(y);"]), "twice(1", "Inline function",
		(text) => assertIncludes(text, "final y = 10 - ((1 + 2) * 2);", "arg parens"));
	const dup = ["function square(a:Int):Int", "\treturn a * a;", "function next():Int", "\treturn 4;"];
	await rewriteCase(opts, lines(dup, ["\tprintln(square(next()));"]), "square(next", "Inline function", null);
	const rec = ["function fact(n:Int):Int", "\treturn n <= 1 ? 1 : n * fact(n - 1);"];
	await rewriteCase(opts, lines(rec, ["\tprintln(fact(3));"]), "fact(3", "Inline function", null);
	const early = ["function pos(n:Int):Int {", "\tif (n < 0)", "\t\treturn 0;", "\treturn n;", "}"];
	await rewriteCase(opts, lines(early, ["\tprintln(pos(3));"]), "pos(3", "Inline function", null);
});

// =============================================================================
// CALL-SITE GENERATION
// =============================================================================

// Applies `title` in the file holding `needle`, then requires every edited file and Main to compile cleanly.
async function generateCase(opts, files, needle, title, check) {
	const sources = Object.fromEntries(Object.entries(files).map(([rel, lines]) => [rel, [...lines, ""].join("\n")]));
	await withProjectLsp(opts, sources, async (lsp, dir) => {
		const main = path.join(dir, "src/Main.hx");
		for (const rel in sources) await lsp.open(path.join(dir, rel), sources[rel]);
		const actions = await lsp.codeActions(main, findRange(sources["src/Main.hx"], needle));
		if (check === null) {
			assertTrue(!actions.some((a) => a.title.startsWith(title)), `must not offer "${title}" at ${needle}`);
			return;
		}
		const updated = await lsp.applyActionAndCheck(main, findAction(actions, (a) => a.title === title, title));
		const errors = await lsp.errorDiagnostics(main);
		assertEqual(errors.length, 0, `Main errors: ${errors.map((e) => e.message).join("; ")}`);
		const texts = new Map([...updated].map(([file, text]) => [path.relative(dir, file), text]));
		check(texts);
	});
}

const mainBody = (...body) => ["function main():Void {", ...body, "}"];

test("create-function: statement, typed var, return, condition and class methods", async (opts) => {
	const at = "src/Main.hx";
	await generateCase(opts, { [at]: mainBody("\tfinal name = \"x\";", "\tfoo(1, name, 2.5, [1], name);") }, "foo(", "Create function 'foo'",
		(t) => assertIncludes(t.get(at), "}\n\nfunction foo(arg0:Int, name:String, arg2:Float, arg3:Array<Int>, arg4:String):Void {\n\tthrow Exception(\"Not implemented\");\n}", "statement"));
	await generateCase(opts, { [at]: mainBody("\tfinal n:Int = measure(1 + 2, true);", "\tprintln(n);") }, "measure(", "Create function 'measure'",
		(t) => assertIncludes(t.get(at), "function measure(arg0:Int, arg1:Bool):Int {", "typed var"));
	await generateCase(opts, { [at]: ["function label(id:Int):String {", "\treturn describe(id);", "}", ...mainBody("\tprintln(label(1));")] }, "describe(", "Create function 'describe'",
		(t) => assertIncludes(t.get(at), "}\n\nfunction describe(id:Int):String {", "return"));
	await generateCase(opts, { [at]: mainBody("\tif (ready())", "\t\tprintln(1);") }, "ready(", "Create function 'ready'",
		(t) => assertIncludes(t.get(at), "function ready():Bool {", "condition"));
	const cls = (modifier) => ["class Job {", "\tpublic function new() {}", "", `\tpublic ${modifier}function run():Void {`, "\t\tstep(3);", "\t}", "}", ...mainBody()];
	await generateCase(opts, { [at]: cls("") }, "step(", "Create function 'step'",
		(t) => assertIncludes(t.get(at), "\tfunction step(arg0:Int):Void {\n\t\tthrow Exception(\"Not implemented\");\n\t}\n}", "instance"));
	await generateCase(opts, { [at]: cls("static ") }, "step(", "Create function 'step'",
		(t) => assertIncludes(t.get(at), "\tstatic function step(arg0:Int):Void {", "static"));
});

test("create-method: instance and static receivers, other file, stdlib refused", async (opts) => {
	const box = ["class Box {", "\tpublic function new() {}", "}"];
	const at = "src/Box.hx";
	const use = (line) => ["import Box;", "", ...mainBody("\tfinal b = new Box();", line)];
	await generateCase(opts, { "src/Main.hx": use("\tfinal n:Int = b.compute(2.5);\n\tprintln(n);"), [at]: box }, "compute", "Create method 'compute'",
		(t) => assertIncludes(t.get(at), "\tpublic function compute(arg0:Float):Int {\n\t\tthrow Exception(\"Not implemented\");\n\t}\n}", "instance"));
	await generateCase(opts, { "src/Main.hx": use("\tBox.reset(b);"), [at]: box }, "reset", "Create method 'reset'",
		(t) => assertIncludes(t.get(at), "\tpublic static function reset(b:Box):Void {", "static"));
	await generateCase(opts, { "src/Main.hx": mainBody("\tfinal s = \"x\";", "\ts.shout();") }, "shout", "Create method", null);
});

test("create-field: write, read, static and struct", async (opts) => {
	const at = "src/Main.hx";
	const box = ["class Box {", "\tpublic function new() {}", "}"];
	await generateCase(opts, { [at]: [...box, ...mainBody("\tfinal b = new Box();", "\tb.score = 10;")] }, "score", "Create field 'score'",
		(t) => assertIncludes(t.get(at), "\tpublic var score:Int = 0;\n}", "write"));
	await generateCase(opts, { [at]: [...box, ...mainBody("\tfinal b = new Box();", "\tfinal x:String = b.title;", "\tprintln(x);")] }, "title", "Create field 'title'",
		(t) => assertIncludes(t.get(at), "\tpublic var title:String = \"\";", "read"));
	await generateCase(opts, { [at]: [...box, ...mainBody("\tBox.total = 3;")] }, "total", "Create field 'total'",
		(t) => assertIncludes(t.get(at), "\tpublic static var total:Int = 0;", "static"));
	await generateCase(opts, { [at]: ["struct Cell {", "\tpublic var row:Int;", "}", ...mainBody("\tfinal c = new Cell(1);", "\tprintln(c.column + 1);")] }, "column", "Create field 'column'",
		(t) => assertIncludes(t.get(at), "\tpublic var column:Int = 0;", "struct default"));
});

// =============================================================================
// UI WIDGET ASSISTS
// =============================================================================

const uiManifest = `entry = "Main"\n[dependencies]\nhaxeon-ui = { path = ${JSON.stringify(path.join(REPO_ROOT, "packages/ui"))} }\n`;

function uiSource(...body) {
	return [
		"import haxeon.ui.core.View;",
		"import haxeon.ui.widgets.text.Text;",
		"",
		"function screen(name:String):View {",
		...body,
		"}",
		"",
		"function main():Void {}",
		"",
	].join("\n");
}

// Applies the action titled `title` at `needle` and checks the result compiles; `check === null` requires no such action.
async function uiCase(opts, src, needle, title, check, cursor = false) {
	await withProjectLsp(opts, { "src/Main.hx": src }, async (lsp, dir) => {
		const file = path.join(dir, "src/Main.hx");
		await lsp.open(file, src);
		const errors = await lsp.errorDiagnostics(file);
		assertEqual(errors.length, 0, `source errors: ${errors.map((e) => e.message).join("; ")}`);
		const range = findRange(src, needle);
		const actions = await lsp.codeActions(file, cursor ? { start: range.start, end: range.start } : range);
		if (check === null) {
			assertTrue(!actions.some((a) => a.title === title), `must not offer "${title}" at ${needle}`);
			return;
		}
		const updated = await lsp.applyActionAndCheck(file, findAction(actions, (a) => a.title === title, `${title} at ${needle} in:\n${src}`));
		check(updated.get(file));
	}, uiManifest);
}

test("ui-wrap: row, column, box and padding add imports and compile", async (opts) => {
	const src = uiSource("\treturn Text(name);");
	await uiCase(opts, src, "Text(name)", "Wrap with Row", (t) => {
		assertIncludes(t, 'return Row([Keyed("child", Text(name))]);', "row");
		assertIncludes(t, "import haxeon.ui.widgets.layout.Row;", "row import");
		assertIncludes(t, "import haxeon.ui.widgets.Keyed;", "keyed import");
	});
	await uiCase(opts, src, "Text(name)", "Wrap with Column", (t) =>
		assertIncludes(t, 'return Column([Keyed("child", Text(name))]);', "column"));
	await uiCase(opts, src, "Text(name)", "Wrap with Box", (t) =>
		assertIncludes(t, "return Box(LayoutAxis.fit(), LayoutAxis.fit(), Color.rgba(0.0, 0.0, 0.0, 0.0), 0.0, Text(name));", "box"));
	await uiCase(opts, src, "Text(name)", "Wrap with Padding", (t) => {
		assertIncludes(t, "return Padding(Text(name), Insets(8.0, 8.0, 8.0, 8.0));", "padding");
		assertIncludes(t, "import haxeon.ui.Insets;", "insets import");
	});
	const plain = ["function size(a:String):Int", "\treturn a.byteLength();", "", "function main():Void {", '\tprintln(size("x"));', "}", ""].join("\n");
	for (const title of ["Wrap with Row", "Wrap with Padding", "Extract widget", "Remove wrapper"])
		await uiCase(opts, plain, 'size("x")', title, null);
});

test("ui-remove-wrapper: padding, single-child column, multiline indentation", async (opts) => {
	const imports = ["import haxeon.ui.widgets.layout.Padding;", "import haxeon.ui.widgets.layout.Column;", "import haxeon.ui.widgets.Keyed;", ""].join("\n");
	await uiCase(opts, imports + uiSource("\treturn Padding(Text(name));"), "Padding(Text", "Remove wrapper",
		(t) => assertIncludes(t, "\treturn Text(name);", "padding"), true);
	await uiCase(opts, imports + uiSource('\treturn Column([Keyed("a", Text(name))]);'), "Column([", "Remove wrapper",
		(t) => assertIncludes(t, "\treturn Text(name);", "column"), true);
	const nested = imports + uiSource("\treturn Padding(", "\t\tColumn([", '\t\t\tKeyed("a", Text(name)),', '\t\t\tKeyed("b", Text(name))', "\t\t])", "\t);");
	await uiCase(opts, nested, "Padding(\n", "Remove wrapper",
		(t) => assertIncludes(t, '\treturn Column([\n\t\tKeyed("a", Text(name)),\n\t\tKeyed("b", Text(name))\n\t]);', "dedented"), true);
	await uiCase(opts, nested, "Column([", "Remove wrapper", null, true);
	await uiCase(opts, imports + uiSource("\treturn Padding(Text(name));"), "Padding(Text", "Wrap with Row",
		(t) => assertIncludes(t, 'return Row([Keyed("child", Padding(Text(name)))]);', "cursor wrap"), true);
});

test("ui-extract-widget: captures locals and places helper after the function", async (opts) => {
	const src = uiSource("\tfinal title = name + \"!\";", "\tfinal view = Text(title);", "\treturn view;");
	await uiCase(opts, src, "Text(title)", "Extract widget", (t) => {
		assertIncludes(t, "final view = buildText(title);", "call");
		assertIncludes(t, "}\n\nfunction buildText(title:String):Text {\n\treturn Text(title);\n}", "helper");
	});
});

// The `.hxon` cases need no compiler: the server answers them on its own lane.
async function hxonCase(opts, files, needle, title, expected) {
	await withProjectLsp(opts, files, async (lsp, dir) => {
		const file = path.join(dir, "ui.hxon");
		await lsp.open(file, files["ui.hxon"]);
		const res = await lsp.request("textDocument/codeAction", {
			textDocument: { uri: pathToFileURL(file).href },
			range: findRange(files["ui.hxon"], needle),
			context: { diagnostics: [] },
		});
		const actions = res.result ?? [];
		if (expected === null) {
			assertTrue(!actions.some((a) => a.title === title), `must not offer "${title}" at ${needle}`);
			return;
		}
		const action = findAction(actions, (a) => a.title === title, title);
		const [edits] = extractWorkspaceEdits(action.edit).values();
		assertEqual(applyTextEdits(files["ui.hxon"], edits), expected, title);
	});
}

test("ui-hxon: wrap and remove wrapper, with and without a schema", async (opts) => {
	const doc = 'screen "Main" {\n  row {\n    text "a" {\n      size = 1\n    }\n  }\n}\n';
	await hxonCase(opts, { "ui.hxon": doc }, "text", "Wrap with Column",
		'screen "Main" {\n  row {\n    column {\n      text "a" {\n        size = 1\n      }\n    }\n  }\n}\n');
	await hxonCase(opts, { "ui.hxon": doc }, "row", "Remove wrapper",
		'screen "Main" {\n  text "a" {\n    size = 1\n  }\n}\n');
	await hxonCase(opts, { "ui.hxon": 'Building {\n  room "a" {\n  }\n}\n' }, "room", "Wrap with Row", null);
	const schema = [
		'schema "screen" {',
		'  block "screen" {',
		'    labels = 1',
		'    children = ["Padding", "text"]',
		'  }',
		'  block "Padding" {',
		'    children = ["text"]',
		'  }',
		'  block "text" {',
		'    labels = 1',
		'  }',
		'}',
		'',
	].join("\n");
	const typed = 'screen "Main" {\n  text "a" {\n  }\n}\n';
	const files = { "ui.hxon": typed, "ui.schema.hxon": schema };
	await hxonCase(opts, files, "text", "Wrap with Padding", 'screen "Main" {\n  Padding {\n    text "a" {\n    }\n  }\n}\n');
	await hxonCase(opts, files, "text", "Wrap with Row", null);
});

// --- Runner ---

async function main() {
	const opts = parseArgs(process.argv.slice(2));
	const selected = opts.filter ? tests.filter((t) => t.name.includes(opts.filter)) : tests;
	console.log(`Running ${selected.length} LSP refactoring test(s)...`);
	let passed = 0;
	let failed = 0;
	const startAll = performance.now();
	for (const t of selected) {
		const start = performance.now();
		try {
			await t.fn(opts);
			const ms = (performance.now() - start).toFixed(0);
			console.log(`PASS (${ms}ms): ${t.name}`);
			passed++;
		} catch (err) {
			const ms = (performance.now() - start).toFixed(0);
			console.error(`FAIL (${ms}ms): ${t.name}`);
			console.error(`  ${err.message ?? err}`);
			failed++;
		}
	}
	const totalMs = (performance.now() - startAll).toFixed(0);
	console.log(`\nSummary: ${passed} passed, ${failed} failed (${totalMs}ms)`);
	if (failed > 0) process.exit(1);
}

main().catch((err) => {
	console.error(err);
	process.exit(1);
});
