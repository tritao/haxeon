#!/usr/bin/env node
/**
 * Real-repo desktop LSP benchmark for Haxeon (`./scripts/haxeon lsp`).
 *
 * Measures wall-clock latencies (ms) and process RSS memory (VmRSS/VmHWM) over
 * stdio JSON-RPC with Content-Length framing against real large Haxeon files:
 *   - src/compiler/semantic/SemanticIndex.hx (compiler workspace)
 *   - packages/ui/src/widgets/text/TextEditorLayout.hx (packages/ui workspace)
 *
 * Usage:
 *   node scripts/bench-desktop-lsp.mjs
 *   node scripts/bench-desktop-lsp.mjs --file src/compiler/semantic/SemanticIndex.hx --edits 20
 *   node scripts/bench-desktop-lsp.mjs --file packages/ui/src/widgets/text/TextEditorLayout.hx --no-server
 *   node scripts/bench-desktop-lsp.mjs --json-out /tmp/lsp-bench.json
 */

import { spawn } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { performance } from "node:perf_hooks";
import { fileURLToPath, pathToFileURL } from "node:url";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

const DEFAULT_TARGETS = [
	{
		label: "SemanticIndex.hx",
		file: path.join(REPO_ROOT, "src/compiler/semantic/SemanticIndex.hx"),
		workspace: REPO_ROOT,
		workspaceQuery: "SemanticIndex",
		referencesSymbol: "DeclarationIndex",
	},
	{
		label: "TextEditorLayout.hx",
		file: path.join(REPO_ROOT, "packages/ui/src/widgets/text/TextEditorLayout.hx"),
		workspace: path.join(REPO_ROOT, "packages/ui"),
		workspaceQuery: "TextEditorLayout",
		referencesSymbol: "SegmentMap",
	},
];

function parseArgs(argv) {
	const opts = {
		files: [],
		workspace: null,
		edits: 18,
		timeoutMs: 30000,
		coldDiagTimeoutMs: 30000,
		noServer: false,
		json: false,
		jsonOut: null,
		haxeonBin: path.join(REPO_ROOT, "scripts/haxeon"),
		hlBin: path.join(REPO_ROOT, "out/sdk/bin/hl"),
		hlModule: null,
		stdlib: path.join(REPO_ROOT, "stdlib"),
	};
	for (let i = 0; i < argv.length; i++) {
		const arg = argv[i];
		if (arg === "--file" && i + 1 < argv.length) {
			opts.files.push(path.resolve(argv[++i]));
		} else if (arg.startsWith("--file=")) {
			opts.files.push(path.resolve(arg.slice("--file=".length)));
		} else if (arg === "--workspace" && i + 1 < argv.length) {
			opts.workspace = path.resolve(argv[++i]);
		} else if (arg.startsWith("--workspace=")) {
			opts.workspace = path.resolve(arg.slice("--workspace=".length));
		} else if (arg === "--edits" && i + 1 < argv.length) {
			opts.edits = Math.max(1, Number.parseInt(argv[++i], 10) || 18);
		} else if (arg.startsWith("--edits=")) {
			opts.edits = Math.max(1, Number.parseInt(arg.slice("--edits=".length), 10) || 18);
		} else if (arg === "--timeout-ms" && i + 1 < argv.length) {
			opts.timeoutMs = Math.max(1000, Number.parseInt(argv[++i], 10) || 30000);
		} else if (arg.startsWith("--timeout-ms=")) {
			opts.timeoutMs = Math.max(1000, Number.parseInt(arg.slice("--timeout-ms=".length), 10) || 30000);
		} else if (arg === "--no-server") {
			opts.noServer = true;
		} else if (arg === "--json") {
			opts.json = true;
		} else if (arg === "--json-out" && i + 1 < argv.length) {
			opts.jsonOut = path.resolve(argv[++i]);
		} else if (arg.startsWith("--json-out=")) {
			opts.jsonOut = path.resolve(arg.slice("--json-out=".length));
		} else if (arg === "--hl-module" && i + 1 < argv.length) {
			opts.hlModule = path.resolve(argv[++i]);
		} else if (arg.startsWith("--hl-module=")) {
			opts.hlModule = path.resolve(arg.slice("--hl-module=".length));
		} else if (arg === "--stdlib" && i + 1 < argv.length) {
			opts.stdlib = path.resolve(argv[++i]);
		} else if (arg.startsWith("--stdlib=")) {
			opts.stdlib = path.resolve(arg.slice("--stdlib=".length));
		} else if (arg === "--help" || arg === "-h") {
			console.log(
				[
					"Usage: node scripts/bench-desktop-lsp.mjs [options]",
					"  --file PATH         Benchmark a specific .hx file (repeatable; defaults to SemanticIndex.hx + TextEditorLayout.hx)",
					"  --workspace PATH    Override workspace root (with single --file)",
					"  --edits N           Number of incremental didChange edit steps (default: 18)",
					"  --timeout-ms MS     Per-request safety timeout (default: 30000)",
					"  --no-server         Pass --no-server to haxeon lsp (disable CheckSessions reuse)",
					"  --hl-module PATH    Run prebuilt LspMain .hl bytecode via out/sdk/bin/hl instead of ./scripts/haxeon lsp",
					"  --stdlib PATH       Stdlib path when using --hl-module (default: <repo>/stdlib)",
					"  --json              Print raw JSON summary to stdout",
					"  --json-out PATH     Write raw JSON summary to PATH",
				].join("\n"),
			);
			process.exit(0);
		} else {
			throw new Error(`Unknown argument: ${arg}`);
		}
	}
	return opts;
}

function findWorkspaceRoot(filePath) {
	let dir = path.dirname(filePath);
	while (true) {
		for (const marker of ["haxeon.toml", "haxe.json", "build.hxml"]) {
			if (fs.existsSync(path.join(dir, marker))) return dir;
		}
		const parent = path.dirname(dir);
		if (parent === dir) return path.dirname(filePath);
		dir = parent;
	}
}

function readProcMemoryMB(pid) {
	if (!pid) return { rssMB: null, hwmMB: null };
	try {
		const status = fs.readFileSync(`/proc/${pid}/status`, "utf8");
		const rssMatch = /^VmRSS:\s+(\d+)\s+kB$/m.exec(status);
		const hwmMatch = /^VmHWM:\s+(\d+)\s+kB$/m.exec(status);
		return {
			rssMB: rssMatch ? Number((Number(rssMatch[1]) / 1024).toFixed(1)) : null,
			hwmMB: hwmMatch ? Number((Number(hwmMatch[1]) / 1024).toFixed(1)) : null,
		};
	} catch {
		return { rssMB: null, hwmMB: null };
	}
}

function stats(samples) {
	const valid = samples.filter((v) => typeof v === "number" && Number.isFinite(v)).sort((a, b) => a - b);
	if (valid.length === 0) {
		return { count: 0, mean: null, p50: null, p95: null, max: null, stallsOver500ms: 0 };
	}
	const pct = (p) => {
		const idx = Math.min(valid.length - 1, Math.max(0, Math.ceil(valid.length * p) - 1));
		return Number(valid[idx].toFixed(1));
	};
	const sum = valid.reduce((a, b) => a + b, 0);
	return {
		count: valid.length,
		mean: Number((sum / valid.length).toFixed(1)),
		p50: pct(0.5),
		p95: pct(0.95),
		max: Number(valid[valid.length - 1].toFixed(1)),
		stallsOver500ms: valid.filter((v) => v > 500).length,
	};
}

function buildLineStarts(text) {
	const starts = [0];
	for (let i = 0; i < text.length; i++) {
		if (text.charCodeAt(i) === 10) starts.push(i + 1);
	}
	return starts;
}

function offsetToPosition(lineStarts, offset) {
	let lo = 0;
	let hi = lineStarts.length - 1;
	while (lo <= hi) {
		const mid = (lo + hi) >> 1;
		if (lineStarts[mid] <= offset) lo = mid + 1;
		else hi = mid - 1;
	}
	const line = Math.max(0, hi);
	return { line, character: offset - lineStarts[line] };
}

function findNthMatchPos(text, lineStarts, needle, occurrence = 0, charOffset = 0) {
	let idx = -1;
	let from = 0;
	for (let n = 0; n <= occurrence; n++) {
		idx = text.indexOf(needle, from);
		if (idx < 0) return null;
		from = idx + needle.length;
	}
	return offsetToPosition(lineStarts, idx + charOffset);
}

function pickAnchors(target, text) {
	const lines = text.split("\n");
	const lineStarts = buildLineStarts(text);
	const baseName = path.basename(target.file, ".hx");

	// Choose a clean receiver.member call inside a function body for hover/definition/dot-completion.
	let dotReceiver = null;
	let dotPos = null;
	let hoverPos = null;
	let defPos = null;
	let identPos = null;
	let referencesPos = null;
	let editLine = -1;
	let editIndent = "\t\t";

	// Prefer file-specific well-typed anchors on known Haxeon files.
	if (baseName === "SemanticIndex") {
		dotReceiver = "declarations";
		const p = findNthMatchPos(text, lineStarts, "declarations.resolve(", 0, "declarations.".length);
		if (p) {
			dotPos = p;
			hoverPos = { line: p.line, character: p.character + 2 };
			defPos = { line: p.line, character: p.character + 2 };
			identPos = { line: p.line, character: Math.max(0, p.character - 10) };
		}
		referencesPos =
			findNthMatchPos(text, lineStarts, "DeclarationIndex", 1, 2) ??
			findNthMatchPos(text, lineStarts, "SemanticIndex", 0, 2);
		for (let i = 0; i < lines.length; i++) {
			if (lines[i].includes("var paramEnd = parameter.span.start + paramName.length;")) {
				editLine = i;
				editIndent = /^\s*/.exec(lines[i])[0];
				break;
			}
		}
	} else if (baseName === "TextEditorLayout") {
		dotReceiver = "offsets";
		const p = findNthMatchPos(text, lineStarts, "offsets.paragraphRangeAtIndex(", 0, "offsets.".length);
		if (p) {
			dotPos = p;
			hoverPos = { line: p.line, character: p.character + 2 };
			defPos = { line: p.line, character: p.character + 2 };
			identPos = { line: p.line, character: Math.max(0, p.character - 6) };
		}
		referencesPos =
			findNthMatchPos(text, lineStarts, "SegmentMap", 1, 2) ??
			findNthMatchPos(text, lineStarts, "TextEditorLayout", 0, 2);
		for (let i = 0; i < lines.length; i++) {
			if (lines[i].includes("var totalLines = offsets.paragraphCount();")) {
				editLine = i;
				editIndent = /^\s*/.exec(lines[i])[0];
				break;
			}
		}
	}

	// Generic fallback so --file works on arbitrary .hx files.
	if (!dotPos || editLine < 0) {
		const callRe = /\b([a-z][A-Za-z0-9_]*)\.([a-z][A-Za-z0-9_]*)\s*\(/;
		for (let i = 0; i < lines.length; i++) {
			const line = lines[i];
			const trimmed = line.trim();
			if (trimmed.startsWith("//") || trimmed.startsWith("*") || trimmed.startsWith("import ") || trimmed.startsWith("package ")) {
				continue;
			}
			const m = callRe.exec(line);
			if (m && !dotPos) {
				dotReceiver = m[1];
				dotPos = { line: i, character: m.index + m[1].length + 1 };
				hoverPos = { line: i, character: m.index + m[1].length + 2 };
				defPos = { line: i, character: m.index + m[1].length + 2 };
				identPos = { line: i, character: m.index + Math.min(2, m[1].length) };
			}
			if (editLine < 0 && /^\s+var\s+[a-z][A-Za-z0-9_]*\s*=\s*.+;\s*$/.test(line)) {
				editLine = i;
				editIndent = /^\s*/.exec(line)[0];
			}
		}
	}
	if (!referencesPos) {
		referencesPos = findNthMatchPos(text, lineStarts, baseName, 0, 1) ?? hoverPos;
	}
	if (editLine < 0) {
		editLine = Math.min(lines.length - 1, Math.max(0, Math.floor(lines.length / 4)));
		editIndent = /^\s*/.exec(lines[editLine])[0];
	}
	if (!dotPos) {
		dotReceiver = "this";
		dotPos = { line: editLine, character: editIndent.length };
		hoverPos = dotPos;
		defPos = dotPos;
		identPos = dotPos;
	}

	return {
		lines,
		lineCount: lines.length,
		byteLength: Buffer.byteLength(text, "utf8"),
		dotReceiver,
		dotPos,
		hoverPos,
		defPos,
		identPos,
		referencesPos,
		editLine,
		editIndent,
	};
}

class LspClient {
	constructor(command, args, cwd, env) {
		this.child = spawn(command, args, {
			cwd,
			env,
			stdio: ["pipe", "pipe", "pipe"],
		});
		this.nextId = 1;
		this.pending = new Map();
		this.buffer = Buffer.alloc(0);
		this.stderr = "";
		this.exited = false;
		this.exitPromise = new Promise((resolve) => {
			this.child.once("exit", (code, signal) => {
				this.exited = true;
				const errTail = this.stderr.trim();
				const detail = errTail ? `\nstderr: ${errTail.slice(-1000)}` : "";
				for (const [, entry] of this.pending) {
					clearTimeout(entry.timer);
					entry.reject(new Error(`LSP exited early (code=${code}, signal=${signal})${detail}`));
				}
				this.pending.clear();
				resolve({ code, signal });
			});
		});
		this.notifications = [];
		this.publishWaiters = [];
		this.publishCount = 0;

		this.child.stdout.on("data", (chunk) => this._onData(chunk));
		this.child.stderr.on("data", (chunk) => {
			if (this.stderr.length < 16384) this.stderr += chunk.toString("utf8");
		});
		this.child.stdin.on("error", () => {});
	}

	get pid() {
		return this.child.pid;
	}

	_sendRaw(payload) {
		if (this.exited || !this.child.stdin.writable) return;
		const json = JSON.stringify(payload);
		const body = Buffer.from(json, "utf8");
		const header = Buffer.from(`Content-Length: ${body.length}\r\n\r\n`, "ascii");
		this.child.stdin.write(Buffer.concat([header, body]));
	}

	notify(method, params) {
		this._sendRaw({ jsonrpc: "2.0", method, params });
	}

	request(method, params, timeoutMs = 30000) {
		const id = this.nextId++;
		const start = performance.now();
		return new Promise((resolve, reject) => {
			const timer = setTimeout(() => {
				this.pending.delete(id);
				reject(new Error(`Timeout after ${timeoutMs}ms waiting for ${method} (id=${id})`));
			}, timeoutMs);
			this.pending.set(id, {
				method,
				start,
				timer,
				resolve,
				reject,
			});
			this._sendRaw({ jsonrpc: "2.0", id, method, params });
		});
	}

	waitForPublishDiagnostics(uri, minCount, timeoutMs = 30000) {
		const existing = this.notifications.find((n) => n.uri === uri && n.seq > minCount);
		if (existing) return Promise.resolve(existing);
		return new Promise((resolve) => {
			const timer = setTimeout(() => {
				const idx = this.publishWaiters.indexOf(waiter);
				if (idx >= 0) this.publishWaiters.splice(idx, 1);
				resolve(null);
			}, timeoutMs);
			const waiter = { uri, minCount, timer, resolve };
			this.publishWaiters.push(waiter);
		});
	}

	_onData(chunk) {
		this.buffer = this.buffer.length === 0 ? chunk : Buffer.concat([this.buffer, chunk]);
		while (true) {
			const headerEnd = this.buffer.indexOf("\r\n\r\n");
			if (headerEnd < 0) return;
			const headerText = this.buffer.subarray(0, headerEnd).toString("ascii");
			const match = /content-length:\s*(\d+)/i.exec(headerText);
			if (!match) {
				this.buffer = this.buffer.subarray(headerEnd + 4);
				continue;
			}
			const contentLength = Number.parseInt(match[1], 10);
			const messageStart = headerEnd + 4;
			const messageEnd = messageStart + contentLength;
			if (this.buffer.length < messageEnd) return;
			const bodyText = this.buffer.subarray(messageStart, messageEnd).toString("utf8");
			this.buffer = this.buffer.subarray(messageEnd);
			let msg;
			try {
				msg = JSON.parse(bodyText);
			} catch {
				continue;
			}
			this._onMessage(msg);
		}
	}

	_onMessage(msg) {
		// Server-to-client request: acknowledge immediately.
		if (msg.method && msg.id !== undefined && msg.id !== null) {
			this._sendRaw({ jsonrpc: "2.0", id: msg.id, result: null });
			return;
		}
		// Response to client request.
		if (msg.id !== undefined && msg.id !== null && this.pending.has(msg.id)) {
			const entry = this.pending.get(msg.id);
			this.pending.delete(msg.id);
			clearTimeout(entry.timer);
			const elapsedMs = Number((performance.now() - entry.start).toFixed(1));
			if (msg.error) {
				entry.resolve({ elapsedMs, result: null, error: msg.error });
			} else {
				entry.resolve({ elapsedMs, result: msg.result, error: null });
			}
			return;
		}
		// Notifications.
		if (msg.method === "textDocument/publishDiagnostics" && msg.params) {
			const seq = ++this.publishCount;
			const record = {
				seq,
				at: performance.now(),
				uri: msg.params.uri,
				count: Array.isArray(msg.params.diagnostics) ? msg.params.diagnostics.length : 0,
				version: msg.params.version ?? null,
			};
			this.notifications.push(record);
			for (let i = this.publishWaiters.length - 1; i >= 0; i--) {
				const w = this.publishWaiters[i];
				if (w.uri === record.uri && record.seq > w.minCount) {
					clearTimeout(w.timer);
					this.publishWaiters.splice(i, 1);
					w.resolve(record);
				}
			}
		}
	}

	async shutdown() {
		if (this.exited) return;
		try {
			await this.request("shutdown", null, 3000);
		} catch {
			// Best effort shutdown.
		}
		try {
			this.notify("exit", null);
		} catch {
			// Ignore write errors during shutdown.
		}
		const exitedCleanly = await Promise.race([
			this.exitPromise.then(() => true),
			new Promise((resolve) => setTimeout(() => resolve(false), 3000)),
		]);
		if (!exitedCleanly && !this.exited) {
			this.child.kill("SIGTERM");
			const terminated = await Promise.race([
				this.exitPromise.then(() => true),
				new Promise((resolve) => setTimeout(() => resolve(false), 1500)),
			]);
			if (!terminated && !this.exited) {
				this.child.kill("SIGKILL");
				await Promise.race([this.exitPromise, new Promise((resolve) => setTimeout(resolve, 1000))]);
			}
		}
	}
}

function summarizeResult(kind, res) {
	if (res.error) return { ok: false, ms: res.elapsedMs, error: `${res.error.code}: ${res.error.message}` };
	const r = res.result;
	let info = null;
	if (kind === "semanticTokens") {
		const dataLen = r && Array.isArray(r.data) ? r.data.length : 0;
		info = `${Math.floor(dataLen / 5)} tokens`;
	} else if (kind === "diagnostic") {
		const items = r && Array.isArray(r.items) ? r.items.length : 0;
		info = `${items} diags`;
	} else if (kind === "hover") {
		const val = r && r.contents ? (typeof r.contents === "string" ? r.contents : r.contents.value ?? "") : "";
		info = val ? `${val.slice(0, 48).replace(/\s+/g, " ")}` : "null";
	} else if (kind === "definition") {
		if (!r) info = "null";
		else if (Array.isArray(r)) info = `${r.length} target(s)`;
		else info = `${path.basename(r.uri ?? "")}:${(r.range?.start?.line ?? 0) + 1}`;
	} else if (kind === "completion") {
		const items = Array.isArray(r) ? r : r && Array.isArray(r.items) ? r.items : [];
		info = `${items.length} items`;
	} else if (Array.isArray(r)) {
		info = `${r.length} items`;
	} else if (r === null) {
		info = "null";
	}
	return { ok: true, ms: res.elapsedMs, info };
}

function makeEditSequence(count, anchors) {
	const seq = [];
	const receiver = anchors.dotReceiver;
	for (let i = 0; i < count; i++) {
		const mod = i % 3;
		if (mod === 0) {
			// Clean edit: update a local integer variable declaration/expression.
			seq.push({
				kind: "clean",
				text: `${anchors.editIndent}var __benchVal${i} = ${i} + 1;`,
				compOffset: `${anchors.editIndent}var __bench`.length,
				hoverOffset: `${anchors.editIndent}var __benchVal${i}`.length - 1,
				triggerChar: null,
			});
		} else if (mod === 1) {
			// Broken mid-edit dot completion: incomplete member access inside function body.
			const line = `${anchors.editIndent}var __benchDot = ${receiver}.`;
			seq.push({
				kind: "broken-dot",
				text: line,
				compOffset: line.length,
				hoverOffset: `${anchors.editIndent}var __benchDot = ${receiver}`.length - 1,
				triggerChar: ".",
			});
		} else {
			// Clean edit with member expression + arithmetic.
			const line = `${anchors.editIndent}var __benchSum = ${i} * 2; // edit ${i}`;
			seq.push({
				kind: "clean-comment",
				text: line,
				compOffset: `${anchors.editIndent}var __bench`.length,
				hoverOffset: `${anchors.editIndent}var __benchSum`.length - 1,
				triggerChar: null,
			});
		}
	}
	return seq;
}

async function runTarget(target, opts) {
	const text = fs.readFileSync(target.file, "utf8");
	const anchors = pickAnchors(target, text);
	const fileUri = pathToFileURL(target.file).href;
	const workspaceUri = pathToFileURL(target.workspace).href;

	const lspCmd = opts.hlModule ? opts.hlBin : opts.haxeonBin;
	const lspArgs = opts.hlModule ? [opts.hlModule, `--stdlib=${opts.stdlib}`] : ["lsp"];
	if (opts.noServer) lspArgs.push("--no-server");

	const env = {
		...process.env,
		HAXEON_NATIVE_READY: process.env.HAXEON_NATIVE_READY ?? "1",
		LD_LIBRARY_PATH: `${path.join(REPO_ROOT, "out")}${process.env.LD_LIBRARY_PATH ? ":" + process.env.LD_LIBRARY_PATH : ""}`,
	};

	const report = {
		label: target.label,
		file: path.relative(REPO_ROOT, target.file),
		workspace: path.relative(REPO_ROOT, target.workspace) || ".",
		lines: anchors.lineCount,
		bytes: anchors.byteLength,
		mode: opts.noServer ? "no-server" : "default",
		server: opts.hlModule ? `hl ${path.relative(REPO_ROOT, opts.hlModule)}` : "scripts/haxeon lsp",
		memory: {},
		initialize: null,
		cold: {},
		warm: {},
		edits: null,
		crossFile: {},
		stderrSample: "",
	};

	const spawnStart = performance.now();
	const client = new LspClient(lspCmd, lspArgs, target.workspace, env);

	try {
		// 1. Initialize + initialized
		const initRes = await client.request(
			"initialize",
			{
				processId: process.pid,
				rootUri: workspaceUri,
				workspaceFolders: [{ uri: workspaceUri, name: path.basename(target.workspace) }],
				capabilities: {
					textDocument: {
						completion: { completionItem: { snippetSupport: true } },
						semanticTokens: { requests: { full: { delta: true } } },
						diagnostic: {},
						hover: { contentFormat: ["markdown", "plaintext"] },
					},
					workspace: {
						workspaceFolders: true,
					},
				},
			},
			opts.timeoutMs,
		);
		client.notify("initialized", {});
		const initWallMs = Number((performance.now() - spawnStart).toFixed(1));
		report.initialize = {
			requestMs: initRes.elapsedMs,
			spawnToReadyMs: initWallMs,
			ok: !initRes.error,
		};
		report.memory.afterInit = readProcMemoryMB(client.pid);

		// 2. Cold didOpen + first semanticTokens/full + diagnostic + publishDiagnostics
		const publishSeqBefore = client.publishCount;
		const didOpenStart = performance.now();
		client.notify("textDocument/didOpen", {
			textDocument: {
				uri: fileUri,
				languageId: "haxe",
				version: 1,
				text,
			},
		});

		// Fire semanticTokens and diagnostic right after didOpen (like an editor opening a tab).
		const semPromise = client.request(
			"textDocument/semanticTokens/full",
			{ textDocument: { uri: fileUri } },
			opts.coldDiagTimeoutMs,
		);
		const diagPromise = client.request(
			"textDocument/diagnostic",
			{ textDocument: { uri: fileUri } },
			opts.coldDiagTimeoutMs,
		);
		const pubPromise = client.waitForPublishDiagnostics(fileUri, publishSeqBefore, opts.coldDiagTimeoutMs);

		const [semRes, diagRes, pubNote] = await Promise.all([semPromise, diagPromise, pubPromise]);
		report.cold.semanticTokens = summarizeResult("semanticTokens", semRes);
		report.cold.diagnostic = summarizeResult("diagnostic", diagRes);
		report.cold.publishDiagnosticsMs = pubNote ? Number((pubNote.at - didOpenStart).toFixed(1)) : null;
		report.cold.publishDiagnosticsCount = pubNote ? pubNote.count : null;
		report.memory.afterColdOpen = readProcMemoryMB(client.pid);

		// 3. Warm queries on the opened large file
		const warmSpecs = [
			["hover", "textDocument/hover", { textDocument: { uri: fileUri }, position: anchors.hoverPos }],
			["definition", "textDocument/definition", { textDocument: { uri: fileUri }, position: anchors.defPos }],
			[
				"completionDot",
				"textDocument/completion",
				{
					textDocument: { uri: fileUri },
					position: anchors.dotPos,
					context: { triggerKind: 2, triggerCharacter: "." },
				},
			],
			[
				"completionIdent",
				"textDocument/completion",
				{
					textDocument: { uri: fileUri },
					position: anchors.identPos,
					context: { triggerKind: 1 },
				},
			],
			["documentSymbol", "textDocument/documentSymbol", { textDocument: { uri: fileUri } }],
			[
				"inlayHint",
				"textDocument/inlayHint",
				{
					textDocument: { uri: fileUri },
					range: { start: { line: 0, character: 0 }, end: { line: anchors.lineCount - 1, character: 0 } },
				},
			],
			[
				"codeAction",
				"textDocument/codeAction",
				{
					textDocument: { uri: fileUri },
					range: { start: anchors.hoverPos, end: { line: anchors.hoverPos.line, character: anchors.hoverPos.character + 4 } },
					context: { diagnostics: [] },
				},
			],
			["foldingRange", "textDocument/foldingRange", { textDocument: { uri: fileUri } }],
		];

		for (const [key, method, params] of warmSpecs) {
			try {
				const res = await client.request(method, params, opts.timeoutMs);
				const summaryKind = key.startsWith("completion") ? "completion" : key;
				report.warm[key] = summarizeResult(summaryKind, res);
			} catch (err) {
				report.warm[key] = { ok: false, ms: null, error: err.message };
			}
		}
		report.memory.afterWarmQueries = readProcMemoryMB(client.pid);

		// 4. Realistic incremental didChange edits inside a function body
		const editSeq = makeEditSequence(opts.edits, anchors);
		let version = 1;
		let currentLineText = anchors.lines[anchors.editLine];
		const publishBeforeEdits = client.publishCount;

		const completionAllMs = [];
		const completionCleanMs = [];
		const completionBrokenDotMs = [];
		const hoverMs = [];
		const diagMs = [];
		const totalTurnMs = [];
		const editErrors = [];
		const perEditDetails = [];

		for (let i = 0; i < editSeq.length; i++) {
			const step = editSeq[i];
			const inserted = i === 0 ? `${step.text}\n${currentLineText}` : step.text;
			const range =
				i === 0
					? {
							start: { line: anchors.editLine, character: 0 },
							end: { line: anchors.editLine, character: currentLineText.length },
						}
					: {
							start: { line: anchors.editLine, character: 0 },
							end: { line: anchors.editLine, character: currentLineText.length },
						};
			version++;
			const turnStart = performance.now();
			client.notify("textDocument/didChange", {
				textDocument: { uri: fileUri, version },
				contentChanges: [{ range, text: inserted }],
			});
			currentLineText = i === 0 ? step.text : step.text;

			let cMs = null;
			let hMs = null;
			let dMs = null;
			let cInfo = null;
			try {
				const cRes = await client.request(
					"textDocument/completion",
					{
						textDocument: { uri: fileUri },
						position: { line: anchors.editLine, character: step.compOffset },
						context: step.triggerChar ? { triggerKind: 2, triggerCharacter: step.triggerChar } : { triggerKind: 1 },
					},
					opts.timeoutMs,
				);
				const cs = summarizeResult("completion", cRes);
				cMs = cs.ms;
				cInfo = cs.ok ? cs.info : `ERR ${cs.error}`;
				if (!cs.ok) editErrors.push(`edit#${i + 1} completion: ${cs.error}`);
			} catch (err) {
				editErrors.push(`edit#${i + 1} completion: ${err.message}`);
			}

			try {
				const hRes = await client.request(
					"textDocument/hover",
					{
						textDocument: { uri: fileUri },
						position: { line: anchors.editLine, character: step.hoverOffset },
					},
					opts.timeoutMs,
				);
				const hs = summarizeResult("hover", hRes);
				hMs = hs.ms;
				if (!hs.ok) editErrors.push(`edit#${i + 1} hover: ${hs.error}`);
			} catch (err) {
				editErrors.push(`edit#${i + 1} hover: ${err.message}`);
			}

			try {
				const dRes = await client.request(
					"textDocument/diagnostic",
					{ textDocument: { uri: fileUri } },
					opts.timeoutMs,
				);
				const ds = summarizeResult("diagnostic", dRes);
				dMs = ds.ms;
				if (!ds.ok) editErrors.push(`edit#${i + 1} diagnostic: ${ds.error}`);
			} catch (err) {
				editErrors.push(`edit#${i + 1} diagnostic: ${err.message}`);
			}

			const turnMs = Number((performance.now() - turnStart).toFixed(1));
			if (cMs !== null) {
				completionAllMs.push(cMs);
				if (step.kind === "broken-dot") completionBrokenDotMs.push(cMs);
				else completionCleanMs.push(cMs);
			}
			if (hMs !== null) hoverMs.push(hMs);
			if (dMs !== null) diagMs.push(dMs);
			totalTurnMs.push(turnMs);
			perEditDetails.push({
				step: i + 1,
				kind: step.kind,
				completionMs: cMs,
				completionInfo: cInfo,
				hoverMs: hMs,
				diagnosticMs: dMs,
				turnMs,
			});
		}

		// Restore original line (in memory only) and wait for debounced publishDiagnostics.
		const publishSeqBeforeRestore = client.publishCount;
		const restoreStart = performance.now();
		version++;
		client.notify("textDocument/didChange", {
			textDocument: { uri: fileUri, version },
			contentChanges: [
				{
					range: {
						start: { line: anchors.editLine, character: 0 },
						end: { line: anchors.editLine + 1, character: 0 },
					},
					text: "",
				},
			],
		});
		const restorePub = await client.waitForPublishDiagnostics(fileUri, publishSeqBeforeRestore, opts.coldDiagTimeoutMs);
		const restorePublishMs = restorePub ? Number((restorePub.at - restoreStart).toFixed(1)) : null;

		report.edits = {
			count: editSeq.length,
			publishNotificationsDuringEdits: client.publishCount - publishBeforeEdits,
			restorePublishDiagnosticsMs: restorePublishMs,
			completion: stats(completionAllMs),
			completionClean: stats(completionCleanMs),
			completionBrokenDot: stats(completionBrokenDotMs),
			hover: stats(hoverMs),
			diagnostic: stats(diagMs),
			totalTurn: stats(totalTurnMs),
			errors: editErrors.slice(0, 10),
			errorCount: editErrors.length,
			details: perEditDetails,
		};
		report.memory.afterEdits = readProcMemoryMB(client.pid);

		// 5. Cross-file references & workspace/symbol
		try {
			const refsRes = await client.request(
				"textDocument/references",
				{
					textDocument: { uri: fileUri },
					position: anchors.referencesPos,
					context: { includeDeclaration: true },
				},
				opts.timeoutMs,
			);
			report.crossFile.references = summarizeResult("references", refsRes);
		} catch (err) {
			report.crossFile.references = { ok: false, ms: null, error: err.message };
		}

		try {
			const symRes = await client.request(
				"workspace/symbol",
				{ query: target.workspaceQuery ?? path.basename(target.file, ".hx") },
				opts.timeoutMs,
			);
			report.crossFile.workspaceSymbol = summarizeResult("workspaceSymbol", symRes);
			if (!symRes.error && Array.isArray(symRes.result) && symRes.result.length > 0) {
				const first = symRes.result[0];
				if (first && first.location && !first.location.range) {
					const resolveRes = await client.request("workspaceSymbol/resolve", first, opts.timeoutMs);
					report.crossFile.workspaceSymbolResolve = summarizeResult("workspaceSymbolResolve", resolveRes);
				}
			}
		} catch (err) {
			report.crossFile.workspaceSymbol = { ok: false, ms: null, error: err.message };
		}

		report.memory.afterCrossFile = readProcMemoryMB(client.pid);
		report.stderrSample = client.stderr.trim().slice(0, 600);
	} finally {
		await client.shutdown();
	}

	return report;
}

function fmtMs(v) {
	return v === null || v === undefined ? "n/a" : `${v.toFixed(1)} ms`;
}

function fmtEntry(e) {
	if (!e) return "n/a";
	if (!e.ok) return `${fmtMs(e.ms)} [ERR: ${e.error}]`;
	return `${fmtMs(e.ms)}${e.info ? ` (${e.info})` : ""}`;
}

function fmtStats(s) {
	if (!s || s.count === 0) return "n/a";
	return `p50=${fmtMs(s.p50)}  p95=${fmtMs(s.p95)}  max=${fmtMs(s.max)}  mean=${fmtMs(s.mean)}  >500ms=${s.stallsOver500ms}/${s.count}`;
}

function fmtMem(m) {
	if (!m || m.rssMB === null) return "n/a";
	return `${m.rssMB.toFixed(1)} MB` + (m.hwmMB !== null ? ` (HWM ${m.hwmMB.toFixed(1)} MB)` : "");
}

function printReport(report) {
	console.log(`\n=== ${report.label} (${report.lines} lines, ${(report.bytes / 1024).toFixed(1)} KiB) ===`);
	console.log(`Workspace: ${report.workspace}  |  Mode: ${report.mode}`);
	console.log(
		`Initialize: spawn-to-ready=${fmtMs(report.initialize?.spawnToReadyMs)}  initialize=${fmtMs(report.initialize?.requestMs)}`,
	);
	console.log(`Cold open:`);
	console.log(`  semanticTokens/full : ${fmtEntry(report.cold.semanticTokens)}`);
	console.log(`  diagnostic (pull)   : ${fmtEntry(report.cold.diagnostic)}`);
	console.log(
		`  publishDiagnostics  : ${fmtMs(report.cold.publishDiagnosticsMs)}` +
			(report.cold.publishDiagnosticsCount !== null ? ` (${report.cold.publishDiagnosticsCount} diags)` : ""),
	);
	console.log(`Warm queries:`);
	for (const [k, v] of Object.entries(report.warm)) {
		console.log(`  ${k.padEnd(20)}: ${fmtEntry(v)}`);
	}
	if (report.edits) {
		console.log(
			`Incremental edits (${report.edits.count} steps, errors=${report.edits.errorCount}, publishNotes=${report.edits.publishNotificationsDuringEdits}, restorePublish=${fmtMs(report.edits.restorePublishDiagnosticsMs)}):`,
		);
		console.log(`  completion (all)    : ${fmtStats(report.edits.completion)}`);
		console.log(`  completion (clean)  : ${fmtStats(report.edits.completionClean)}`);
		console.log(`  completion (dot)    : ${fmtStats(report.edits.completionBrokenDot)}`);
		console.log(`  hover               : ${fmtStats(report.edits.hover)}`);
		console.log(`  diagnostic (pull)   : ${fmtStats(report.edits.diagnostic)}`);
		console.log(`  total edit turn     : ${fmtStats(report.edits.totalTurn)}`);
		if (report.edits.errors.length > 0) {
			console.log(`  sample edit errors  : ${report.edits.errors.slice(0, 3).join(" | ")}`);
		}
	}
	console.log(`Cross-file queries:`);
	console.log(`  references          : ${fmtEntry(report.crossFile.references)}`);
	console.log(`  workspace/symbol    : ${fmtEntry(report.crossFile.workspaceSymbol)}`);
	if (report.crossFile.workspaceSymbolResolve) {
		console.log(`  workspaceSym/resolve: ${fmtEntry(report.crossFile.workspaceSymbolResolve)}`);
	}
	console.log(`Memory (VmRSS):`);
	console.log(`  after init          : ${fmtMem(report.memory.afterInit)}`);
	console.log(`  after cold open     : ${fmtMem(report.memory.afterColdOpen)}`);
	console.log(`  after warm queries  : ${fmtMem(report.memory.afterWarmQueries)}`);
	console.log(`  after edits         : ${fmtMem(report.memory.afterEdits)}`);
	console.log(`  after cross-file    : ${fmtMem(report.memory.afterCrossFile)}`);
	if (report.stderrSample) {
		console.log(`Stderr (sample):\n  ${report.stderrSample.replace(/\n/g, "\n  ")}`);
	}
}

async function main() {
	const opts = parseArgs(process.argv.slice(2));
	const targets =
		opts.files.length > 0
			? opts.files.map((file) => ({
					label: path.basename(file),
					file,
					workspace: opts.workspace && opts.files.length === 1 ? opts.workspace : findWorkspaceRoot(file),
					workspaceQuery: path.basename(file, ".hx"),
					referencesSymbol: null,
				}))
			: DEFAULT_TARGETS;

	const reports = [];
	for (const target of targets) {
		if (!fs.existsSync(target.file)) {
			throw new Error(`Target file not found: ${target.file}`);
		}
		const report = await runTarget(target, opts);
		reports.push(report);
		if (!opts.json) printReport(report);
	}

	const payload = {
		timestamp: new Date().toISOString(),
		nodeVersion: process.version,
		options: { edits: opts.edits, timeoutMs: opts.timeoutMs, noServer: opts.noServer },
		reports,
	};

	if (opts.jsonOut) {
		fs.mkdirSync(path.dirname(opts.jsonOut), { recursive: true });
		fs.writeFileSync(opts.jsonOut, JSON.stringify(payload, null, 2) + "\n", "utf8");
	}
	if (opts.json) {
		console.log(JSON.stringify(payload, null, 2));
	}
}

main().catch((err) => {
	console.error(`bench-desktop-lsp failed: ${err && err.stack ? err.stack : err}`);
	process.exit(1);
});
