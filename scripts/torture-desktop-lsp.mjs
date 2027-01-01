#!/usr/bin/env node
/**
 * Desktop / VS Code LSP Torture Suite for Haxeon (`LspMain`).
 *
 * Hammers `LspMain` over real stdio JSON-RPC (Content-Length framing) with the
 * pipelined concurrency, cancellation storms, broken-syntax edits, multi-file
 * tab switching, wedged check-session TCP sockets, and loose-file switching that
 * real VS Code sessions trigger.
 *
 * Enforces 100% response-ID accounting (ZERO hanging IDs, ZERO -32603 internal
 * errors, ZERO crashes, ZERO stderr crashes).
 *
 * Usage:
 *   node scripts/torture-desktop-lsp.mjs
 *   node scripts/torture-desktop-lsp.mjs --hl-module /tmp/lsp.hl --verbose
 *   node scripts/torture-desktop-lsp.mjs --haxeon-bin ./scripts/haxeon --stdlib ./stdlib
 */

import { spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { performance } from "node:perf_hooks";
import { fileURLToPath, pathToFileURL } from "node:url";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const PLAYGROUND_ROOT = path.join(REPO_ROOT, "packages/ui/examples/playground");
const UI_ROOT = path.join(REPO_ROOT, "packages/ui");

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
	};
	for (let i = 0; i < argv.length; i++) {
		const arg = argv[i];
		if (arg === "--hl-module" && i + 1 < argv.length) {
			opts.hlModule = path.resolve(argv[++i]);
		} else if (arg.startsWith("--hl-module=")) {
			opts.hlModule = path.resolve(arg.slice("--hl-module=".length));
		} else if (arg === "--stdlib" && i + 1 < argv.length) {
			opts.stdlib = path.resolve(argv[++i]);
		} else if (arg.startsWith("--stdlib=")) {
			opts.stdlib = path.resolve(arg.slice("--stdlib=".length));
		} else if (arg === "--haxeon-bin" && i + 1 < argv.length) {
			opts.haxeonBin = path.resolve(argv[++i]);
		} else if (arg.startsWith("--haxeon-bin=")) {
			opts.haxeonBin = path.resolve(arg.slice("--haxeon-bin=".length));
		} else if (arg === "--verbose" || arg === "-v") {
			opts.verbose = true;
		} else if (arg === "--help" || arg === "-h") {
			console.log(
				[
					"Usage: node scripts/torture-desktop-lsp.mjs [options]",
					"  --hl-module PATH    Use prebuilt LspMain .hl bytecode instead of compiling a temp module",
					"  --stdlib PATH       Stdlib path (default: <repo>/stdlib)",
					"  --haxeon-bin PATH   Run `<haxeon-bin> lsp` instead of running LspMain .hl via out/sdk/bin/hl",
					"  --verbose           Log every request/response and diagnostic event",
				].join("\n"),
			);
			process.exit(0);
		} else {
			throw new Error(`Unknown argument: ${arg}`);
		}
	}
	return opts;
}

function sleep(ms) {
	return new Promise((resolve) => setTimeout(resolve, ms));
}

function collectHxFiles(root, relative, into) {
	const dir = path.join(root, relative);
	if (!fs.existsSync(dir) || !fs.statSync(dir).isDirectory()) return;
	for (const entry of fs.readdirSync(dir)) {
		const child = `${relative}/${entry}`;
		const full = path.join(root, child);
		if (fs.statSync(full).isDirectory()) {
			collectHxFiles(root, child, into);
		} else if (entry.endsWith(".hx")) {
			into.push(child);
		}
	}
}

/**
 * The compile arguments that let the language server import its packages, as `build.CompilerSources.packageArguments` gives
 * them to `haxeon lsp`: its `PACKAGES` table is read from the source, so that a package added there is not named here too.
 */
function compilerPackageArguments() {
	const source = path.join(REPO_ROOT, "src/build/CompilerSources.hx");
	const table = /\bPACKAGES\b[^=]*=\s*\[([\s\S]*?)\];/.exec(fs.readFileSync(source, "utf8"));
	const entries = table ? [...table[1].matchAll(/\{\s*name:\s*"([^"]+)",\s*path:\s*"([^"]+)"\s*\}/g)] : [];
	if (entries.length === 0) {
		throw new Error(`No PACKAGES entries found in ${source}`);
	}
	return entries.flatMap(([, name, dir]) => [`--package-root=${name}=${dir}`, `--escaping-closures=${dir}`]);
}

function compileTempLspModule(hlBin, outputPath, verbose) {
	const bootstrapCompiler = path.join(REPO_ROOT, "bootstrap/compiler.hl");
	if (!fs.existsSync(hlBin)) {
		throw new Error(`Missing HashLink VM: ${hlBin}`);
	}
	if (!fs.existsSync(bootstrapCompiler)) {
		throw new Error(`Missing bootstrap compiler: ${bootstrapCompiler}`);
	}
	const sourcesFile = `${outputPath}.sources.txt`;
	const dirs = ["src", "stdlib"];
	const files = [];
	for (const dir of dirs) collectHxFiles(REPO_ROOT, dir, files);
	files.sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
	fs.writeFileSync(sourcesFile, `${files.join("\n")}\n`, "utf8");

	const flags = [
		bootstrapCompiler,
		"--build-mode=release",
		"--entry=editor.lsp.LspMain",
		"--root=src",
		"--root=stdlib",
		...compilerPackageArguments(),
	];
	flags.push(`--sources-file=${sourcesFile}`, `--output=${outputPath}`);

	const env = {
		...process.env,
		LD_LIBRARY_PATH: `${path.join(REPO_ROOT, "out")}${process.env.LD_LIBRARY_PATH ? ":" + process.env.LD_LIBRARY_PATH : ""}`,
	};
	const start = performance.now();
	if (verbose) console.log(`[build] compiling LspMain -> ${outputPath}`);
	const res = spawnSync(hlBin, flags, {
		cwd: REPO_ROOT,
		env,
		encoding: "utf8",
		maxBuffer: 32 * 1024 * 1024,
	});
	try {
		fs.rmSync(sourcesFile, { force: true });
	} catch {}
	if (res.status !== 0 || !fs.existsSync(outputPath)) {
		throw new Error(
			`Failed to compile LspMain.hl (status=${res.status}):\n${(res.stdout ?? "").slice(-1500)}\n${(res.stderr ?? "").slice(-1500)}`,
		);
	}
	const ms = (performance.now() - start).toFixed(0);
	console.log(`[build] compiled LspMain -> ${outputPath} in ${ms} ms`);
	return {
		cleanup: () => {
			for (const suffix of ["", ".sources.txt", ".debug", ".hl.map"]) {
				try {
					fs.rmSync(`${outputPath}${suffix}`, { force: true });
				} catch {}
			}
			// Self-hosted compiler may emit sibling artifacts matching basename.
			const base = path.basename(outputPath, ".hl");
			const dir = path.dirname(outputPath);
			try {
				for (const entry of fs.readdirSync(dir)) {
					if (entry.startsWith(`${base}.`)) {
						try {
							fs.rmSync(path.join(dir, entry), { force: true });
						} catch {}
					}
				}
			} catch {}
		},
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

function findPos(text, needle, occurrence = 0, charOffset = 0) {
	const lineStarts = buildLineStarts(text);
	let idx = -1;
	let from = 0;
	for (let i = 0; i <= occurrence; i++) {
		idx = text.indexOf(needle, from);
		if (idx < 0) return null;
		from = idx + needle.length;
	}
	return offsetToPosition(lineStarts, idx + charOffset);
}

function hoverText(result) {
	if (!result || !result.contents) return "";
	if (typeof result.contents === "string") return result.contents;
	if (Array.isArray(result.contents)) {
		return result.contents.map((c) => (typeof c === "string" ? c : c?.value ?? "")).join("\n").trim();
	}
	return String(result.contents.value ?? "").trim();
}

function countErrorDiagnostics(result) {
	const items = result && Array.isArray(result.items) ? result.items : [];
	return items.filter((d) => d && d.severity === 1);
}

function pickFileAnchors(filePath) {
	const text = fs.readFileSync(filePath, "utf8");
	const lines = text.split("\n");
	let hoverPos = null;
	let altHoverPos = null;
	let defPos = null;
	let refPos = null;
	let renamePos = null;
	let editLine = -1;
	let editIndent = "\t\t";

	const base = path.basename(filePath, ".hx");
	if (base === "Main" && filePath.includes("playground")) {
		hoverPos = findPos(text, "Samples.byId", 0, 9);
		altHoverPos = findPos(text, "activeApp", 0, 2);
		defPos = findPos(text, "Samples.byId", 0, 9);
		refPos = findPos(text, "activeApp", 0, 2);
		renamePos = findPos(text, "sampleId", 0, 2);
		for (let i = 0; i < lines.length; i++) {
			if (lines[i].includes("final sample = Samples.byId(sampleId);")) {
				editLine = i;
				editIndent = /^\s*/.exec(lines[i])[0];
				break;
			}
		}
	} else if (base === "TextEditorLayout") {
		hoverPos = findPos(text, "offsets.paragraphRangeAtIndex(", 0, 10);
		altHoverPos = findPos(text, "SegmentMap", 0, 2);
		defPos = findPos(text, "offsets.paragraphRangeAtIndex(", 0, 10);
		refPos = findPos(text, "SegmentMap", 0, 2);
		renamePos = findPos(text, "totalLines", 0, 2);
		for (let i = 0; i < lines.length; i++) {
			if (lines[i].includes("var totalLines = offsets.paragraphCount();")) {
				editLine = i;
				editIndent = /^\s*/.exec(lines[i])[0];
				break;
			}
		}
	} else if (base === "CodePalette") {
		hoverPos = findPos(text, "Color.rgba", 0, 6);
		altHoverPos = findPos(text, "editorBg", 0, 2);
		defPos = findPos(text, "Color.rgba", 0, 6);
		refPos = findPos(text, "CodePalette", 0, 2);
		renamePos = findPos(text, "forTheme", 0, 2);
	} else if (base === "PlaygroundFile") {
		hoverPos = findPos(text, "TextDocument(code)", 0, 2);
		altHoverPos = findPos(text, "lastCommittedText", 0, 2);
		defPos = findPos(text, "TextDocument(code)", 0, 2);
		refPos = findPos(text, "LspDiagnostic", 0, 2);
		renamePos = findPos(text, "readOnly", 0, 2);
	} else if (base === "EditorCommands") {
		hoverPos = findPos(text, "doc.paragraphIndexAtOffset", 0, 6);
		altHoverPos = findPos(text, "CommandSelection", 0, 2);
		defPos = findPos(text, "doc.paragraphIndexAtOffset", 0, 6);
		refPos = findPos(text, "CommandSelection", 0, 2);
		renamePos = findPos(text, "firstLine", 0, 2);
	} else if (base === "LspModels") {
		hoverPos = findPos(text, "DiagnosticLevel", 0, 2);
		altHoverPos = findPos(text, "LspTextEdit", 0, 2);
		defPos = findPos(text, "DiagnosticLevel", 0, 2);
		refPos = findPos(text, "LspDiagnostic", 0, 2);
		renamePos = findPos(text, "DiagnosticLevel", 0, 2);
	} else if (base === "Samples") {
		hoverPos = findPos(text, "PlaygroundSample", 0, 2);
		altHoverPos = findPos(text, "SampleFile", 0, 2);
		defPos = findPos(text, "PlaygroundSample", 0, 2);
		refPos = findPos(text, "SampleFile", 0, 2);
		renamePos = findPos(text, "PlaygroundSample", 0, 2);
	} else if (base === "PlaygroundState") {
		hoverPos = findPos(text, "workspace.addFileTab", 0, 12);
		altHoverPos = findPos(text, "popups.dismissAll", 0, 9);
		defPos = findPos(text, "workspace.addFileTab", 0, 12);
		refPos = findPos(text, "workspace", 0, 2);
		renamePos = findPos(text, "clamped", 0, 2);
		for (let i = 0; i < lines.length; i++) {
			if (lines[i].includes("final overrideState = problemsCollapsed;")) {
				editLine = i;
				editIndent = /^\s*/.exec(lines[i])[0];
				break;
			}
		}
	} else if (base === "PlaygroundView") {
		hoverPos = findPos(text, "CodePalette.forTheme", 0, 14);
		altHoverPos = findPos(text, "buildEditorColumn", 0, 4);
		defPos = findPos(text, "CodePalette.forTheme", 0, 14);
		refPos = findPos(text, "palette", 0, 2);
		renamePos = findPos(text, "palette", 0, 2);
		for (let i = 0; i < lines.length; i++) {
			if (lines[i].includes("final editorPane = buildEditorColumn(app, palette);")) {
				editLine = i;
				editIndent = /^\s*/.exec(lines[i])[0];
				break;
			}
		}
	} else if (base === "EditorGutter") {
		hoverPos = findPos(text, "geometry.localToViewport", 0, 12);
		altHoverPos = findPos(text, "retained.railWidth", 0, 10);
		defPos = findPos(text, "geometry.localToViewport", 0, 12);
		refPos = findPos(text, "retained", 0, 2);
		renamePos = findPos(text, "currentLabels", 0, 2);
		for (let i = 0; i < lines.length; i++) {
			if (lines[i].includes("final totalWidth = DOT_LANE_WIDTH")) {
				editLine = i;
				editIndent = /^\s*/.exec(lines[i])[0];
				break;
			}
		}
	}

	if (!hoverPos) {
		const m = /\b([A-Za-z_][A-Za-z0-9_]*)\.([A-Za-z_][A-Za-z0-9_]*)\s*\(/.exec(text);
		if (m) {
			hoverPos = findPos(text, m[0], 0, m[1].length + 2);
		}
	}
	if (!hoverPos) hoverPos = { line: 0, character: 0 };
	if (!altHoverPos) altHoverPos = hoverPos;
	if (!defPos) defPos = hoverPos;
	if (!refPos) refPos = hoverPos;
	if (!renamePos) renamePos = hoverPos;
	if (editLine < 0) {
		for (let i = 0; i < lines.length; i++) {
			if (/^\s+(final|var)\s+[a-z][A-Za-z0-9_]*\s*=\s*.+;\s*$/.test(lines[i])) {
				editLine = i;
				editIndent = /^\s*/.exec(lines[i])[0];
				break;
			}
		}
	}
	if (editLine < 0) editLine = 0;

	return {
		filePath,
		uri: pathToFileURL(filePath).href,
		text,
		lines,
		lineCount: lines.length,
		hoverPos,
		altHoverPos,
		defPos,
		refPos,
		renamePos,
		editLine,
		editIndent,
	};
}

class TortureClient {
	constructor(opts, cwd, extraArgs = [], label = "lsp", extraEnv = {}) {
		this.opts = opts;
		this.label = label;
		this.verbose = opts.verbose;
		const cmd = opts.haxeonBin ? opts.haxeonBin : opts.hlBin;
		const args = opts.haxeonBin
			? ["lsp", ...extraArgs]
			: [opts.hlModule, `--stdlib=${opts.stdlib}`, ...extraArgs];
		const env = {
			...process.env,
			HAXEON_NATIVE_READY: process.env.HAXEON_NATIVE_READY ?? "1",
			LD_LIBRARY_PATH: `${path.join(REPO_ROOT, "out")}${process.env.LD_LIBRARY_PATH ? ":" + process.env.LD_LIBRARY_PATH : ""}`,
			...extraEnv,
		};
		this.child = spawn(cmd, args, {
			cwd,
			env,
			stdio: ["pipe", "pipe", "pipe"],
		});
		this.nextId = 1;
		this.sent = new Map();
		this.pending = new Map();
		this.responses = new Map();
		this.internalErrors = [];
		this.stderr = "";
		this.stdoutBuffer = Buffer.alloc(0);
		this.exited = false;
		this.exitInfo = null;
		this.diagnostics = [];
		this.serverLogs = [];

		this.exitPromise = new Promise((resolve) => {
			this.child.once("exit", (code, signal) => {
				this.exited = true;
				this.exitInfo = { code, signal };
				for (const [id, entry] of this.pending) {
					clearTimeout(entry.timer);
					const err = new Error(
						`[${this.label}] LSP exited early (code=${code}, signal=${signal}) while waiting for ${entry.method} (id=${id})\nstderr: ${this.stderr.slice(-1500)}`,
					);
					entry.resolve({ id, method: entry.method, elapsedMs: performance.now() - entry.sentAt, result: null, error: null, fatal: err });
				}
				this.pending.clear();
				resolve(this.exitInfo);
			});
		});

		this.child.stdout.on("data", (chunk) => this._onData(chunk));
		this.child.stderr.on("data", (chunk) => {
			const text = chunk.toString("utf8");
			if (this.stderr.length < 65536) this.stderr += text;
			if (this.verbose) process.stderr.write(`[${this.label}:stderr] ${text}`);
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

	cancel(id) {
		if (this.verbose) console.log(`[${this.label}] -> $/cancelRequest id=${id}`);
		this._write({ jsonrpc: "2.0", method: "$/cancelRequest", params: { id } });
	}

	sendRequest(method, params, timeoutMs = 20000) {
		const id = this.nextId++;
		const sentAt = performance.now();
		this.sent.set(id, { method, sentAt, timeoutMs });
		const promise = new Promise((resolve) => {
			const timer = setTimeout(() => {
				this.pending.delete(id);
				const elapsedMs = Number((performance.now() - sentAt).toFixed(1));
				resolve({
					id,
					method,
					elapsedMs,
					result: null,
					error: null,
					timedOut: true,
					fatal: new Error(`[${this.label}] TIMEOUT after ${timeoutMs}ms waiting for ${method} (id=${id})`),
				});
			}, timeoutMs);
			this.pending.set(id, { method, sentAt, timer, resolve });
			const wrote = this._write({ jsonrpc: "2.0", id, method, params });
			if (!wrote) {
				clearTimeout(timer);
				this.pending.delete(id);
				resolve({
					id,
					method,
					elapsedMs: 0,
					result: null,
					error: null,
					fatal: new Error(`[${this.label}] stdin closed sending ${method} (id=${id})`),
				});
			}
		});
		if (this.verbose) console.log(`[${this.label}] -> req id=${id} ${method}`);
		return { id, promise };
	}

	request(method, params, timeoutMs = 20000) {
		return this.sendRequest(method, params, timeoutMs).promise;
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
				this.internalErrors.push(`Invalid JSON from server: ${err.message} (${raw.slice(0, 120)})`);
				continue;
			}
			this._onMessage(msg);
		}
	}

	_onMessage(msg) {
		if (msg.method && msg.id !== undefined && msg.id !== null) {
			if (this.verbose) console.log(`[${this.label}] <- server req ${msg.method} (id=${msg.id})`);
			this._write({ jsonrpc: "2.0", id: msg.id, result: null });
			return;
		}
		if (msg.id !== undefined && msg.id !== null) {
			const entry = this.pending.get(msg.id);
			if (!entry) {
				if (this.verbose) console.log(`[${this.label}] <- unexpected/late resp id=${msg.id}`);
				return;
			}
			this.pending.delete(msg.id);
			clearTimeout(entry.timer);
			const elapsedMs = Number((performance.now() - entry.sentAt).toFixed(1));
			const record = {
				id: msg.id,
				method: entry.method,
				elapsedMs,
				result: msg.error ? null : msg.result,
				error: msg.error ?? null,
			};
			this.responses.set(msg.id, record);
			if (msg.error && msg.error.code === -32603) {
				this.internalErrors.push(`id=${msg.id} ${entry.method}: -32603 ${msg.error.message}`);
			}
			if (this.verbose) {
				const tag = msg.error ? `ERR(${msg.error.code})` : "OK";
				console.log(`[${this.label}] <- resp id=${msg.id} ${entry.method} ${tag} ${elapsedMs}ms`);
			}
			entry.resolve(record);
			return;
		}
		if (msg.method === "textDocument/publishDiagnostics") {
			this.diagnostics.push(msg.params);
		} else if (msg.method === "window/logMessage") {
			const m = msg.params?.message ?? "";
			this.serverLogs.push(m);
			if (this.verbose) console.log(`[${this.label}:log] ${m}`);
		}
	}

	async initialize(workspaceRoot) {
		const rootUri = pathToFileURL(workspaceRoot).href;
		const res = await this.request(
			"initialize",
			{
				processId: process.pid,
				rootUri,
				workspaceFolders: [{ uri: rootUri, name: path.basename(workspaceRoot) }],
				capabilities: {
					textDocument: {
						completion: { completionItem: { snippetSupport: true } },
						semanticTokens: { requests: { full: { delta: true } } },
						diagnostic: {},
						hover: { contentFormat: ["markdown", "plaintext"] },
						codeLens: {},
						inlayHint: {},
						foldingRange: {},
						documentSymbol: {},
					},
					workspace: {
						workspaceFolders: true,
						didChangeWatchedFiles: { dynamicRegistration: true },
						diagnostics: { refreshSupport: true },
						semanticTokens: { refreshSupport: true },
						inlayHint: { refreshSupport: true },
					},
				},
			},
			15000,
		);
		if (res.fatal) throw res.fatal;
		if (res.error) throw new Error(`[${this.label}] initialize failed: ${res.error.code} ${res.error.message}`);
		this.notify("initialized", {});
		return res;
	}

	auditAccounting(expectedFailureCodes = null) {
		const missing = [];
		for (const [id, info] of this.sent) {
			if (!this.responses.has(id)) missing.push(`id=${id} (${info.method})`);
		}
		const errors = [];
		if (missing.length > 0) errors.push(`Missing responses (${missing.length}): ${missing.slice(0, 10).join(", ")}`);
		if (this.pending.size > 0) errors.push(`Still pending: ${this.pending.size}`);
		if (this.internalErrors.length > 0) {
			errors.push(`-32603 internal errors (${this.internalErrors.length}): ${this.internalErrors.slice(0, 5).join(" | ")}`);
		}
		for (const [id, rec] of this.responses) {
			if (rec.error && expectedFailureCodes && !expectedFailureCodes.has(rec.error.code)) {
				errors.push(`Unexpected error code ${rec.error.code} for id=${id} ${rec.method}: ${rec.error.message}`);
			}
		}
		for (const pat of STDERR_CRASH_PATTERNS) {
			if (pat.test(this.stderr)) {
				errors.push(`Stderr crash marker matched ${pat}: ${this.stderr.trim().slice(0, 500)}`);
				break;
			}
		}
		return {
			sentCount: this.sent.size,
			responseCount: this.responses.size,
			missingCount: missing.length,
			internalErrorCount: this.internalErrors.length,
			errors,
		};
	}

	codeBreakdown() {
		const counts = { ok: 0 };
		for (const rec of this.responses.values()) {
			if (!rec.error) counts.ok++;
			else {
				const k = String(rec.error.code);
				counts[k] = (counts[k] ?? 0) + 1;
			}
		}
		return counts;
	}

	async shutdown() {
		if (!this.exited) {
			try {
				await this.request("shutdown", null, 3000);
			} catch {}
			try {
				this.notify("exit", null);
			} catch {}
			const clean = await Promise.race([
				this.exitPromise.then(() => true),
				sleep(3000).then(() => false),
			]);
			if (!clean && !this.exited) {
				this.child.kill("SIGTERM");
				const terminated = await Promise.race([
					this.exitPromise.then(() => true),
					sleep(1500).then(() => false),
				]);
				if (!terminated && !this.exited) {
					this.child.kill("SIGKILL");
					await Promise.race([this.exitPromise, sleep(1000)]);
				}
			}
		}
	}
}

function assert(cond, msg) {
	if (!cond) throw new Error(msg);
}

function completionItems(result) {
	if (!result) return [];
	if (Array.isArray(result)) return result;
	if (Array.isArray(result.items)) return result.items;
	return [];
}

function percentile(values, p) {
	if (values.length === 0) return 0;
	const sorted = [...values].sort((a, b) => a - b);
	const idx = Math.min(sorted.length - 1, Math.max(0, Math.ceil((p / 100) * sorted.length) - 1));
	return sorted[idx];
}

function readProcessVmRssMB(pid) {
	try {
		const status = fs.readFileSync(`/proc/${pid}/status`, "utf8");
		const m = /^VmRSS:\s+(\d+)\s+kB/m.exec(status);
		if (!m) return null;
		return Number((Number.parseInt(m[1], 10) / 1024).toFixed(1));
	} catch {
		return null;
	}
}

function runHaxeonAsync(args, cwd, env, timeoutMs = 60000) {
	const bin = path.join(REPO_ROOT, "scripts/haxeon");
	return new Promise((resolve) => {
		const child = spawn(bin, args, {
			cwd,
			env,
			stdio: ["ignore", "pipe", "pipe"],
		});
		let stdout = "";
		let stderr = "";
		let timedOut = false;
		const timer = setTimeout(() => {
			timedOut = true;
			try {
				child.kill("SIGKILL");
			} catch {}
		}, timeoutMs);
		child.stdout.on("data", (chunk) => {
			if (stdout.length < 65536) stdout += chunk.toString("utf8");
		});
		child.stderr.on("data", (chunk) => {
			if (stderr.length < 65536) stderr += chunk.toString("utf8");
		});
		child.once("exit", (code, signal) => {
			clearTimeout(timer);
			resolve({ code, signal, stdout, stderr, timedOut });
		});
		child.once("error", (err) => {
			clearTimeout(timer);
			resolve({ code: -1, signal: null, stdout, stderr: `${stderr}\n${err.message}`, timedOut });
		});
	});
}

function listCompilerServerPidsIn(sessionDir) {
	const found = [];
	if (!fs.existsSync(sessionDir)) return found;
	for (const entry of fs.readdirSync(sessionDir)) {
		if (!/^[0-9a-f]{64}-[0-9a-f]{16}\.json$/.test(entry)) continue;
		const statePath = path.join(sessionDir, entry);
		try {
			const state = JSON.parse(fs.readFileSync(statePath, "utf8"));
			const pid = state?.pid;
			if (!Number.isInteger(pid) || pid <= 0) continue;
			const cmdlinePath = `/proc/${pid}/cmdline`;
			if (!fs.existsSync(cmdlinePath)) continue;
			const cmdline = fs.readFileSync(cmdlinePath, "utf8");
			if (cmdline.includes(entry) || cmdline.includes(sessionDir)) {
				found.push({ pid, entry, statePath });
			}
		} catch {}
	}
	return found;
}

async function stopTempCompilerServers(sessionDir) {
	const pids = listCompilerServerPidsIn(sessionDir);
	// Also scan /proc in case a state file was already removed while a server referencing sessionDir stayed alive.
	const seen = new Set(pids.map((p) => p.pid));
	try {
		for (const name of fs.readdirSync("/proc")) {
			if (!/^\d+$/.test(name)) continue;
			const pid = Number.parseInt(name, 10);
			if (pid === process.pid || seen.has(pid)) continue;
			try {
				const cmdline = fs.readFileSync(`/proc/${pid}/cmdline`, "utf8");
				if (cmdline.includes(sessionDir)) {
					pids.push({ pid, entry: "proc-scan", statePath: null });
					seen.add(pid);
				}
			} catch {}
		}
	} catch {}

	for (const p of pids) {
		try {
			process.kill(p.pid, "SIGTERM");
		} catch {}
	}
	const deadline = Date.now() + 3000;
	while (Date.now() < deadline) {
		let alive = false;
		for (const p of pids) {
			if (fs.existsSync(`/proc/${p.pid}`)) {
				alive = true;
				break;
			}
		}
		if (!alive) break;
		await sleep(50);
	}
	for (const p of pids) {
		if (fs.existsSync(`/proc/${p.pid}`)) {
			try {
				process.kill(p.pid, "SIGKILL");
			} catch {}
		}
	}
	await sleep(50);
	return pids.length;
}

function collectWorkspaceEditPaths(edit) {
	const paths = [];
	if (!edit) return paths;
	if (edit.changes && typeof edit.changes === "object") {
		for (const uri of Object.keys(edit.changes)) {
			if (Array.isArray(edit.changes[uri]) && edit.changes[uri].length > 0) paths.push(uri);
		}
	}
	if (Array.isArray(edit.documentChanges)) {
		for (const dc of edit.documentChanges) {
			const uri = dc?.textDocument?.uri;
			if (uri && Array.isArray(dc.edits) && dc.edits.length > 0) paths.push(uri);
		}
	}
	return paths;
}

function definitionUris(result) {
	if (!result) return [];
	if (Array.isArray(result)) {
		return result.map((r) => r?.uri ?? r?.targetUri).filter(Boolean);
	}
	const uri = result.uri ?? result.targetUri;
	return uri ? [uri] : [];
}

// Section 1: VS Code Tab-Open Request Storm
async function runSection1(opts) {
	const targets = [
		{ name: "playground/Main.hx", workspace: PLAYGROUND_ROOT, file: path.join(PLAYGROUND_ROOT, "src/Main.hx") },
		{ name: "packages/ui/TextEditorLayout.hx", workspace: UI_ROOT, file: path.join(UI_ROOT, "src/widgets/text/TextEditorLayout.hx") },
	];
	const subReports = [];
	const startAll = performance.now();

	for (const target of targets) {
		const anchor = pickFileAnchors(target.file);
		const client = new TortureClient(opts, target.workspace, [], `s1:${target.name}`);
		try {
			await client.initialize(target.workspace);
			const t0 = performance.now();
			client.notify("textDocument/didOpen", {
				textDocument: { uri: anchor.uri, languageId: "haxe", version: 1, text: anchor.text },
			});
			// Pipeline all 9 requests immediately WITHOUT awaiting any of them.
			const storm = [
				["documentSymbol", client.sendRequest("textDocument/documentSymbol", { textDocument: { uri: anchor.uri } }, 30000)],
				["foldingRange", client.sendRequest("textDocument/foldingRange", { textDocument: { uri: anchor.uri } }, 30000)],
				["codeLens", client.sendRequest("textDocument/codeLens", { textDocument: { uri: anchor.uri } }, 30000)],
				[
					"inlayHint",
					client.sendRequest(
						"textDocument/inlayHint",
						{
							textDocument: { uri: anchor.uri },
							range: { start: { line: 0, character: 0 }, end: { line: Math.min(anchor.lineCount - 1, 150), character: 0 } },
						},
						30000,
					),
				],
				["semanticTokens/full", client.sendRequest("textDocument/semanticTokens/full", { textDocument: { uri: anchor.uri } }, 30000)],
				["textDocument/diagnostic", client.sendRequest("textDocument/diagnostic", { textDocument: { uri: anchor.uri } }, 30000)],
				["workspace/diagnostic", client.sendRequest("workspace/diagnostic", { previousResultIds: [] }, 45000)],
				["hover#1", client.sendRequest("textDocument/hover", { textDocument: { uri: anchor.uri }, position: anchor.hoverPos }, 30000)],
				["hover#2", client.sendRequest("textDocument/hover", { textDocument: { uri: anchor.uri }, position: anchor.altHoverPos }, 30000)],
			];

			const results = new Map();
			for (const [label, req] of storm) {
				const res = await req.promise;
				if (res.fatal) throw res.fatal;
				results.set(label, res);
			}
			const elapsed = Number((performance.now() - t0).toFixed(1));

			// Verify both hovers returned valid non-null content.
			for (const hk of ["hover#1", "hover#2"]) {
				const hr = results.get(hk);
				assert(!hr.error, `${target.name} ${hk} errored: ${hr.error?.code} ${hr.error?.message}`);
				const txt = hoverText(hr.result);
				assert(txt.length > 0, `${target.name} ${hk} returned empty/null hover`);
			}

			// Verify workspace/diagnostic either succeeded or returned -32802 with retriggerRequest === true.
			const wd = results.get("workspace/diagnostic");
			if (wd.error) {
				assert(
					wd.error.code === -32802 && wd.error.data?.retriggerRequest === true,
					`${target.name} workspace/diagnostic bad error: ${JSON.stringify(wd.error)}`,
				);
			}

			const accounting = client.auditAccounting(new Set([-32800, -32801, -32802]));
			assert(accounting.errors.length === 0, `${target.name} accounting errors: ${accounting.errors.join("; ")}`);

			const perReq = {};
			for (const [label] of storm) {
				const r = results.get(label);
				perReq[label] = r.error ? `${r.elapsedMs}ms(err:${r.error.code})` : `${r.elapsedMs}ms`;
			}
			subReports.push({
				name: target.name,
				elapsedMs: elapsed,
				sent: accounting.sentCount,
				received: accounting.responseCount,
				codes: client.codeBreakdown(),
				perReq,
			});
		} finally {
			await client.shutdown();
		}
	}

	return {
		elapsedMs: Number((performance.now() - startAll).toFixed(1)),
		requests: subReports.reduce((a, b) => a + b.sent, 0),
		details: subReports,
	};
}

// Section 2: workspace/diagnostic Preemption + Repeated Hover Gauntlet
async function runSection2(opts) {
	const anchor = pickFileAnchors(path.join(PLAYGROUND_ROOT, "src/Main.hx"));
	const client = new TortureClient(opts, PLAYGROUND_ROOT, [], "s2");
	const startAll = performance.now();
	try {
		await client.initialize(PLAYGROUND_ROOT);
		client.notify("textDocument/didOpen", {
			textDocument: { uri: anchor.uri, languageId: "haxe", version: 1, text: anchor.text },
		});
		// Warm file once so subsequent hovers test responsiveness under preemption, not cold typing.
		const warm = await client.request(
			"textDocument/hover",
			{ textDocument: { uri: anchor.uri }, position: anchor.hoverPos },
			30000,
		);
		if (warm.fatal) throw warm.fatal;
		assert(!warm.error && hoverText(warm.result).length > 0, `Warm hover failed: ${JSON.stringify(warm.error)}`);

		// Touch the file with a comment edit so workspace/diagnostic has real work to do.
		const editedText = `${anchor.text}\n// torture preemption tick\n`;
		client.notify("textDocument/didChange", {
			textDocument: { uri: anchor.uri, version: 2 },
			contentChanges: [{ text: editedText }],
		});

		const wdReq = client.sendRequest("workspace/diagnostic", { previousResultIds: [] }, 30000);
		await sleep(150);

		const hovers = [];
		const hoverTimes = [];
		for (let i = 0; i < 10; i++) {
			const pos = i % 2 === 0 ? anchor.hoverPos : anchor.altHoverPos;
			hovers.push(client.sendRequest("textDocument/hover", { textDocument: { uri: anchor.uri }, position: pos }, 1500));
		}

		for (let i = 0; i < hovers.length; i++) {
			const res = await hovers[i].promise;
			if (res.fatal) throw res.fatal;
			assert(!res.error, `Hover #${i + 1} failed: ${res.error?.code} ${res.error?.message}`);
			assert(hoverText(res.result).length > 0, `Hover #${i + 1} returned empty/null hover`);
			assert(res.elapsedMs < 1500, `Hover #${i + 1} exceeded 1500ms SLA (${res.elapsedMs}ms)`);
			hoverTimes.push(res.elapsedMs);
		}

		const wdRes = await wdReq.promise;
		if (wdRes.fatal) throw wdRes.fatal;
		let wdOutcome = "ok";
		if (wdRes.error) {
			assert(
				wdRes.error.code === -32802 && wdRes.error.data?.retriggerRequest === true,
				`workspace/diagnostic unexpected error: ${JSON.stringify(wdRes.error)}`,
			);
			wdOutcome = `-32802(retrigger=${wdRes.error.data.retriggerRequest})`;
		}

		const accounting = client.auditAccounting(new Set([-32800, -32801, -32802]));
		assert(accounting.errors.length === 0, `Accounting errors: ${accounting.errors.join("; ")}`);

		return {
			elapsedMs: Number((performance.now() - startAll).toFixed(1)),
			requests: accounting.sentCount,
			details: {
				hoverMaxMs: Math.max(...hoverTimes),
				hoverMinMs: Math.min(...hoverTimes),
				hoverMeanMs: Number((hoverTimes.reduce((a, b) => a + b, 0) / hoverTimes.length).toFixed(1)),
				workspaceDiagnosticOutcome: `${wdOutcome} in ${wdRes.elapsedMs}ms`,
				codes: client.codeBreakdown(),
			},
		};
	} finally {
		await client.shutdown();
	}
}

// Section 3: Rapid $/cancelRequest Storm + Broken-Syntax Typing + Hover/Completion Interleaving
async function runSection3(opts) {
	const anchor = pickFileAnchors(path.join(PLAYGROUND_ROOT, "src/Main.hx"));
	const client = new TortureClient(opts, PLAYGROUND_ROOT, [], "s3");
	const startAll = performance.now();
	try {
		await client.initialize(PLAYGROUND_ROOT);
		client.notify("textDocument/didOpen", {
			textDocument: { uri: anchor.uri, languageId: "haxe", version: 1, text: anchor.text },
		});
		const warm = await client.request(
			"textDocument/hover",
			{ textDocument: { uri: anchor.uri }, position: anchor.hoverPos },
			30000,
		);
		if (warm.fatal) throw warm.fatal;

		const origLine = anchor.lines[anchor.editLine];
		const mutations = [
			`${anchor.editIndent}final __t = Samples.`, // broken dot
			`${anchor.editIndent}final __t = { if (true) {`, // unclosed braces
			`${anchor.editIndent}final __t = 1 + 2`, // missing semicolon
			`${anchor.editIndent}final __t = 123;`, // valid
		];

		let version = 1;
		let currentLine = origLine;
		const inflight = [];

		for (let i = 0; i < 30; i++) {
			const nextLine = mutations[i % mutations.length];
			const inserted = i === 0 ? `${nextLine}\n${origLine}` : nextLine;
			version++;
			client.notify("textDocument/didChange", {
				textDocument: { uri: anchor.uri, version },
				contentChanges: [
					{
						range: {
							start: { line: anchor.editLine, character: 0 },
							end: { line: anchor.editLine, character: currentLine.length },
						},
						text: inserted,
					},
				],
			});
			currentLine = nextLine;

			const rHover = client.sendRequest("textDocument/hover", { textDocument: { uri: anchor.uri }, position: anchor.hoverPos }, 20000);
			const rComp = client.sendRequest(
				"textDocument/completion",
				{ textDocument: { uri: anchor.uri }, position: { line: anchor.editLine, character: nextLine.length }, context: { triggerKind: nextLine.endsWith(".") ? 2 : 1, triggerCharacter: nextLine.endsWith(".") ? "." : undefined } },
				20000,
			);
			const rSem = client.sendRequest("textDocument/semanticTokens/full", { textDocument: { uri: anchor.uri } }, 20000);
			const rInlay = client.sendRequest(
				"textDocument/inlayHint",
				{
					textDocument: { uri: anchor.uri },
					range: { start: { line: 0, character: 0 }, end: { line: anchor.lineCount, character: 0 } },
				},
				20000,
			);
			const rDiag = client.sendRequest("textDocument/diagnostic", { textDocument: { uri: anchor.uri } }, 20000);

			inflight.push(rHover, rComp, rSem, rInlay, rDiag);

			// Immediately cancel half of them in an alternating storm.
			if (i % 2 === 0) {
				client.cancel(rHover.id);
				client.cancel(rSem.id);
				client.cancel(rDiag.id);
			} else {
				client.cancel(rComp.id);
				client.cancel(rInlay.id);
			}
		}

		// Drain every single storm request and verify none timed out / fatally crashed.
		const stormResults = await Promise.all(inflight.map((r) => r.promise));
		for (const res of stormResults) {
			if (res.fatal) throw res.fatal;
			if (res.error) {
				assert(
					res.error.code === -32800 || res.error.code === -32801 || res.error.code === -32802,
					`Forbidden error code ${res.error.code} on ${res.method}: ${res.error.message}`,
				);
			}
		}

		// Restore clean original code (delete injected line).
		version++;
		client.notify("textDocument/didChange", {
			textDocument: { uri: anchor.uri, version },
			contentChanges: [
				{
					range: {
						start: { line: anchor.editLine, character: 0 },
						end: { line: anchor.editLine + 1, character: 0 },
					},
					text: "",
				},
			],
		});

		const finalHover = await client.request("textDocument/hover", { textDocument: { uri: anchor.uri }, position: anchor.hoverPos }, 20000);
		if (finalHover.fatal) throw finalHover.fatal;
		assert(!finalHover.error && hoverText(finalHover.result).length > 0, `Final hover failed: ${JSON.stringify(finalHover.error)}`);

		const finalComp = await client.request(
			"textDocument/completion",
			{ textDocument: { uri: anchor.uri }, position: anchor.hoverPos, context: { triggerKind: 1 } },
			20000,
		);
		if (finalComp.fatal) throw finalComp.fatal;
		assert(!finalComp.error, `Final completion failed: ${JSON.stringify(finalComp.error)}`);

		const finalDiag = await client.request("textDocument/diagnostic", { textDocument: { uri: anchor.uri } }, 20000);
		if (finalDiag.fatal) throw finalDiag.fatal;
		assert(!finalDiag.error, `Final diagnostic failed: ${JSON.stringify(finalDiag.error)}`);
		const errs = countErrorDiagnostics(finalDiag.result);
		assert(errs.length === 0, `Expected 0 errors after restoring clean code, got ${errs.length}: ${JSON.stringify(errs.slice(0, 3))}`);

		const accounting = client.auditAccounting(new Set([-32800, -32801, -32802]));
		assert(accounting.errors.length === 0, `Accounting errors: ${accounting.errors.join("; ")}`);

		return {
			elapsedMs: Number((performance.now() - startAll).toFixed(1)),
			requests: accounting.sentCount,
			details: {
				cycles: 30,
				codes: client.codeBreakdown(),
				finalHoverMs: finalHover.elapsedMs,
				finalCompMs: finalComp.elapsedMs,
				finalDiagMs: finalDiag.elapsedMs,
				finalDiagErrors: errs.length,
			},
		};
	} finally {
		await client.shutdown();
	}
}

// Section 4: Multi-File Tab-Switching & didClose / Reopen / didChangeWatchedFiles Torture
async function runSection4(opts) {
	const fileNames = [
		"Main.hx",
		"CodePalette.hx",
		"PlaygroundFile.hx",
		"EditorCommands.hx",
		"LspModels.hx",
		"Samples.hx",
	];
	const anchors = fileNames.map((n) => pickFileAnchors(path.join(PLAYGROUND_ROOT, "src", n)));
	const watchedPath = path.join(PLAYGROUND_ROOT, "src/SyntaxHighlighter.hx");
	const client = new TortureClient(opts, PLAYGROUND_ROOT, [], "s4");
	const startAll = performance.now();

	try {
		await client.initialize(PLAYGROUND_ROOT);

		// Warm Main.hx (app entry) first so subsequent file opens should be fast.
		client.notify("textDocument/didOpen", {
			textDocument: { uri: anchors[0].uri, languageId: "haxe", version: 1, text: anchors[0].text },
		});
		const mainWarm = await client.request(
			"textDocument/hover",
			{ textDocument: { uri: anchors[0].uri }, position: anchors[0].hoverPos },
			30000,
		);
		if (mainWarm.fatal) throw mainWarm.fatal;
		assert(!mainWarm.error && hoverText(mainWarm.result).length > 0, `Main.hx warm hover failed: ${JSON.stringify(mainWarm.error)}`);

		// Open the other 5 files and hover twice on each, measuring subsequent tab-open latency.
		const subsequentOpenHoverMs = [];
		const batchReqs = [];
		for (let i = 1; i < anchors.length; i++) {
			const a = anchors[i];
			client.notify("textDocument/didOpen", {
				textDocument: { uri: a.uri, languageId: "haxe", version: 1, text: a.text },
			});
			const h1 = client.sendRequest("textDocument/hover", { textDocument: { uri: a.uri }, position: a.hoverPos }, 20000);
			const h2 = client.sendRequest("textDocument/hover", { textDocument: { uri: a.uri }, position: a.altHoverPos }, 20000);
			batchReqs.push({ name: fileNames[i], h1, h2 });
		}
		for (const item of batchReqs) {
			const r1 = await item.h1.promise;
			const r2 = await item.h2.promise;
			if (r1.fatal) throw r1.fatal;
			if (r2.fatal) throw r2.fatal;
			assert(!r1.error, `${item.name} hover#1 error: ${JSON.stringify(r1.error)}`);
			assert(!r2.error, `${item.name} hover#2 error: ${JSON.stringify(r2.error)}`);
			subsequentOpenHoverMs.push({ file: item.name, h1Ms: r1.elapsedMs, h2Ms: r2.elapsedMs });
		}

		// Edit one file (CodePalette.hx).
		const edited = anchors[1];
		client.notify("textDocument/didChange", {
			textDocument: { uri: edited.uri, version: 2 },
			contentChanges: [{ text: `${edited.text}\n// tab-switch edit\n` }],
		});
		const editHover = await client.request("textDocument/hover", { textDocument: { uri: edited.uri }, position: edited.hoverPos }, 20000);
		if (editHover.fatal) throw editHover.fatal;

		// Close 2 files (PlaygroundFile.hx and EditorCommands.hx) and immediately reopen them.
		for (const idx of [2, 3]) {
			client.notify("textDocument/didClose", { textDocument: { uri: anchors[idx].uri } });
		}
		for (const idx of [2, 3]) {
			client.notify("textDocument/didOpen", {
				textDocument: { uri: anchors[idx].uri, languageId: "haxe", version: 1, text: anchors[idx].text },
			});
		}

		// Send workspace/didChangeWatchedFiles (type: 2 changed) on an unopened .hx file.
		client.notify("workspace/didChangeWatchedFiles", {
			changes: [{ uri: pathToFileURL(watchedPath).href, type: 2 }],
		});

		// Fire definition, references, prepareRename, and hover across tabs simultaneously!
		const crossReqs = [
			client.sendRequest("textDocument/definition", { textDocument: { uri: anchors[0].uri }, position: anchors[0].defPos }, 20000),
			client.sendRequest("textDocument/references", { textDocument: { uri: anchors[0].uri }, position: anchors[0].refPos, context: { includeDeclaration: true } }, 20000),
			client.sendRequest("textDocument/prepareRename", { textDocument: { uri: anchors[0].uri }, position: anchors[0].renamePos }, 20000),
			client.sendRequest("textDocument/hover", { textDocument: { uri: anchors[2].uri }, position: anchors[2].hoverPos }, 20000),
			client.sendRequest("textDocument/hover", { textDocument: { uri: anchors[3].uri }, position: anchors[3].hoverPos }, 20000),
			client.sendRequest("textDocument/definition", { textDocument: { uri: anchors[4].uri }, position: anchors[4].defPos }, 20000),
			client.sendRequest("textDocument/references", { textDocument: { uri: anchors[5].uri }, position: anchors[5].refPos, context: { includeDeclaration: true } }, 20000),
			client.sendRequest("textDocument/hover", { textDocument: { uri: anchors[5].uri }, position: anchors[5].altHoverPos }, 20000),
		];
		const crossRes = await Promise.all(crossReqs.map((r) => r.promise));
		for (const r of crossRes) {
			if (r.fatal) throw r.fatal;
			assert(!r.error, `Cross-tab ${r.method} failed: ${JSON.stringify(r.error)}`);
		}

		// Measure a truly fresh sequential open->hover on already-warmed tabs (should be < 500 ms).
		const reopenHover = await client.request(
			"textDocument/hover",
			{ textDocument: { uri: anchors[2].uri }, position: anchors[2].hoverPos },
			5000,
		);
		if (reopenHover.fatal) throw reopenHover.fatal;
		assert(!reopenHover.error, `Reopened hover error: ${JSON.stringify(reopenHover.error)}`);
		assert(reopenHover.elapsedMs < 500, `Reopened PlaygroundFile hover took ${reopenHover.elapsedMs}ms (>500ms SLA)`);

		const maxSubH2 = Math.max(...subsequentOpenHoverMs.map((x) => x.h2Ms));
		const maxSubH1 = Math.max(...subsequentOpenHoverMs.map((x) => x.h1Ms));
		assert(maxSubH1 < 500 || reopenHover.elapsedMs < 500, `Subsequent open hover too slow: maxH1=${maxSubH1}ms`);

		const accounting = client.auditAccounting(new Set([-32800, -32801, -32802]));
		assert(accounting.errors.length === 0, `Accounting errors: ${accounting.errors.join("; ")}`);

		return {
			elapsedMs: Number((performance.now() - startAll).toFixed(1)),
			requests: accounting.sentCount,
			details: {
				mainWarmMs: mainWarm.elapsedMs,
				subsequentOpenHoverMs,
				reopenHoverMs: reopenHover.elapsedMs,
				maxSubH1Ms: maxSubH1,
				maxSubH2Ms: maxSubH2,
				codes: client.codeBreakdown(),
			},
		};
	} finally {
		await client.shutdown();
	}
}

// Section 5: Wedged / Stalled CheckSessions Socket Fallback Test (REAL TCP Chaos!)
async function runSection5(opts) {
	const tmpDir = path.join(os.tmpdir(), `haxeon-torture-ws-${process.pid}`);
	const srcDir = path.join(tmpDir, "src");
	const haxeonMeta = path.join(tmpDir, "build", ".haxeon");
	const statePath = path.join(tmpDir, "wedged-worker.json");
	const linkPath = path.join(haxeonMeta, "check-session.json");
	const mainPath = path.join(srcDir, "Main.hx");
	const tomlPath = path.join(tmpDir, "haxeon.toml");

	const sockets = new Set();
	let acceptedConnections = 0;
	const server = net.createServer((socket) => {
		acceptedConnections++;
		sockets.add(socket);
		socket.on("close", () => sockets.delete(socket));
		socket.on("error", () => sockets.delete(socket));
		// Intentionally NEVER reply — simulate a wedged/busy compile server!
	});

	await new Promise((resolve, reject) => {
		server.once("error", reject);
		server.listen(0, "127.0.0.1", resolve);
	});
	const { port } = server.address();

	const startAll = performance.now();
	let client = null;
	try {
		fs.mkdirSync(srcDir, { recursive: true });
		fs.mkdirSync(haxeonMeta, { recursive: true });

		fs.writeFileSync(
			tomlPath,
			[
				"version = 1",
				'entry = "Main"',
				'sourceRoots = ["src"]',
				'target = "host"',
				'outputDir = "build"',
				"",
				"[package]",
				'name = "torture-wedged"',
				"",
			].join("\n"),
			"utf8",
		);
		const mainCode = [
			"class Main {",
			"\tstatic function greet(name:String):String {",
			'\t\treturn "hello " + name;',
			"\t}",
			"\tstatic function main():Void {",
			'\t\tfinal msg = greet("haxeon");',
			"\t\ttrace(msg);",
			"\t}",
			"}",
			"",
		].join("\n");
		fs.writeFileSync(mainPath, mainCode, "utf8");

		// Write worker state file pointing at our stalled TCP server.
		fs.writeFileSync(
			statePath,
			JSON.stringify({
				port,
				token: "a".repeat(64),
				pid: process.pid,
				idleSeconds: 90,
				canRetire: true,
			}),
			"utf8",
		);
		// Ensure check-session.json is newer than haxeon.toml.
		const future = new Date(Date.now() + 2000);
		fs.writeFileSync(
			linkPath,
			JSON.stringify({
				state: statePath,
				arguments: ["--no-output", `--root=${srcDir}`, "--entry=Main"],
			}),
			"utf8",
		);
		fs.utimesSync(linkPath, future, future);

		// Run LspMain WITHOUT --no-server so CheckSessions is enabled!
		client = new TortureClient(opts, tmpDir, [], "s5");
		await client.initialize(tmpDir);

		const uri = pathToFileURL(mainPath).href;
		client.notify("textDocument/didOpen", {
			textDocument: { uri, languageId: "haxe", version: 1, text: mainCode },
		});

		const h1Pos = findPos(mainCode, 'greet("haxeon")', 0, 2);
		const h2Pos = findPos(mainCode, "trace(msg)", 0, 7);

		const h1 = await client.request("textDocument/hover", { textDocument: { uri }, position: h1Pos }, 5000);
		if (h1.fatal) throw h1.fatal;
		assert(!h1.error, `Wedged hover#1 error: ${JSON.stringify(h1.error)}`);
		assert(hoverText(h1.result).length > 0, `Wedged hover#1 returned empty hover`);
		assert(h1.elapsedMs < 5000, `Wedged hover#1 exceeded 5000ms (${h1.elapsedMs}ms)`);

		const h2 = await client.request("textDocument/hover", { textDocument: { uri }, position: h2Pos }, 5000);
		if (h2.fatal) throw h2.fatal;
		assert(!h2.error, `Wedged hover#2 error: ${JSON.stringify(h2.error)}`);
		assert(hoverText(h2.result).length > 0, `Wedged hover#2 returned empty hover`);
		assert(h2.elapsedMs < 5000, `Wedged hover#2 exceeded 5000ms (${h2.elapsedMs}ms)`);

		assert(acceptedConnections >= 1, `Expected LSP to connect to wedged TCP server at least once, got ${acceptedConnections}`);

		const accounting = client.auditAccounting(new Set([-32800, -32801, -32802]));
		assert(accounting.errors.length === 0, `Accounting errors: ${accounting.errors.join("; ")}`);

		return {
			elapsedMs: Number((performance.now() - startAll).toFixed(1)),
			requests: accounting.sentCount,
			details: {
				wedgedConnectionsAttempted: acceptedConnections,
				hover1Ms: h1.elapsedMs,
				hover2Ms: h2.elapsedMs,
				hover1: hoverText(h1.result).slice(0, 60).replace(/\s+/g, " "),
				hover2: hoverText(h2.result).slice(0, 60).replace(/\s+/g, " "),
			},
		};
	} finally {
		if (client) await client.shutdown();
		for (const s of sockets) {
			try {
				s.destroy();
			} catch {}
		}
		await new Promise((resolve) => server.close(() => resolve()));
		try {
			fs.rmSync(tmpDir, { recursive: true, force: true });
		} catch {}
	}
}

// Section 6: Multi-Config / Loose-File Switching Torture
async function runSection6(opts) {
	const looseDir = path.join(os.tmpdir(), `haxeon-torture-loose-${process.pid}`);
	const loosePath = path.join(looseDir, "Scratch.hx");
	const playgroundAnchor = pickFileAnchors(path.join(PLAYGROUND_ROOT, "src/Main.hx"));
	const looseText = [
		"class Scratch {",
		"\tstatic function add(a:Int, b:Int):Int {",
		"\t\treturn a + b;",
		"\t}",
		"\tstatic function main():Void {",
		"\t\tfinal sum = add(20, 22);",
		"\t\ttrace(sum);",
		"\t}",
		"}",
		"",
	].join("\n");

	const startAll = performance.now();
	let client = null;
	try {
		fs.mkdirSync(looseDir, { recursive: true });
		fs.writeFileSync(loosePath, looseText, "utf8");

		client = new TortureClient(opts, PLAYGROUND_ROOT, [], "s6");
		await client.initialize(PLAYGROUND_ROOT);

		const looseUri = pathToFileURL(loosePath).href;
		const looseHoverPos = findPos(looseText, "add(20, 22)", 0, 1);

		// Open both playground Main.hx and loose Scratch.hx in the same session.
		client.notify("textDocument/didOpen", {
			textDocument: { uri: playgroundAnchor.uri, languageId: "haxe", version: 1, text: playgroundAnchor.text },
		});
		client.notify("textDocument/didOpen", {
			textDocument: { uri: looseUri, languageId: "haxe", version: 1, text: looseText },
		});

		const hPg1 = await client.request("textDocument/hover", { textDocument: { uri: playgroundAnchor.uri }, position: playgroundAnchor.hoverPos }, 30000);
		if (hPg1.fatal) throw hPg1.fatal;
		assert(!hPg1.error && hoverText(hPg1.result).length > 0, `Playground hover#1 failed: ${JSON.stringify(hPg1.error)}`);

		const hLoose1 = await client.request("textDocument/hover", { textDocument: { uri: looseUri }, position: looseHoverPos }, 20000);
		if (hLoose1.fatal) throw hLoose1.fatal;
		assert(!hLoose1.error && hoverText(hLoose1.result).length > 0, `Loose hover#1 failed: ${JSON.stringify(hLoose1.error)}`);

		// Edit both files.
		client.notify("textDocument/didChange", {
			textDocument: { uri: playgroundAnchor.uri, version: 2 },
			contentChanges: [{ text: `${playgroundAnchor.text}\n// loose-switch edit\n` }],
		});
		client.notify("textDocument/didChange", {
			textDocument: { uri: looseUri, version: 2 },
			contentChanges: [{ text: `${looseText}\n// loose edit\n` }],
		});

		const hLoose2 = await client.request("textDocument/hover", { textDocument: { uri: looseUri }, position: looseHoverPos }, 20000);
		if (hLoose2.fatal) throw hLoose2.fatal;
		assert(!hLoose2.error, `Loose hover#2 failed: ${JSON.stringify(hLoose2.error)}`);

		// Close loose file, hover playground file again.
		client.notify("textDocument/didClose", { textDocument: { uri: looseUri } });

		const hPg2 = await client.request("textDocument/hover", { textDocument: { uri: playgroundAnchor.uri }, position: playgroundAnchor.altHoverPos }, 20000);
		if (hPg2.fatal) throw hPg2.fatal;
		assert(!hPg2.error && hoverText(hPg2.result).length > 0, `Playground hover#2 after loose close failed: ${JSON.stringify(hPg2.error)}`);

		const accounting = client.auditAccounting(new Set([-32800, -32801, -32802]));
		assert(accounting.errors.length === 0, `Accounting errors: ${accounting.errors.join("; ")}`);

		return {
			elapsedMs: Number((performance.now() - startAll).toFixed(1)),
			requests: accounting.sentCount,
			details: {
				playgroundHover1Ms: hPg1.elapsedMs,
				looseHover1Ms: hLoose1.elapsedMs,
				looseHover2Ms: hLoose2.elapsedMs,
				playgroundHover2Ms: hPg2.elapsedMs,
				codes: client.codeBreakdown(),
			},
		};
	} finally {
		if (client) await client.shutdown();
		try {
			fs.rmSync(looseDir, { recursive: true, force: true });
		} catch {}
	}
}

// Section 7: Real Live CompilerServer (haxeon check + Concurrent haxeon lsp Overlays)
async function runSection7(opts) {
	const tmpDir = path.join(os.tmpdir(), `haxeon-torture-livecheck-${process.pid}`);
	const tmpHome = path.join(os.tmpdir(), `haxeon-torture-home-${process.pid}`);
	const tmpXdgCache = path.join(tmpHome, ".cache");
	const tmpSessionDir = path.join(tmpXdgCache, "haxeon", "compiler");
	const srcDir = path.join(tmpDir, "src");
	const tomlPath = path.join(tmpDir, "haxeon.toml");
	const mathPath = path.join(srcDir, "MathUtil.hx");
	const mainPath = path.join(srcDir, "Main.hx");
	const linkPath = path.join(tmpDir, "build", ".haxeon", "check-session.json");

	const isoEnv = {
		HOME: tmpHome,
		XDG_CACHE_HOME: tmpXdgCache,
		HAXEON_COMPILER_SESSION_DIR: tmpSessionDir,
		HAXEON_NATIVE_READY: process.env.HAXEON_NATIVE_READY ?? "1",
		LD_LIBRARY_PATH: `${path.join(REPO_ROOT, "out")}${process.env.LD_LIBRARY_PATH ? ":" + process.env.LD_LIBRARY_PATH : ""}`,
	};
	const checkEnv = { ...process.env, ...isoEnv };

	const mainCode = [
		"import MathUtil;",
		"",
		"class Main {",
		"\tstatic function main():Void {",
		"\t\tfinal value = MathUtil.doubleIt(21);",
		"\t\ttrace(value);",
		"\t}",
		"}",
		"",
	].join("\n");
	const mathCode = [
		"class MathUtil {",
		"\tpublic static function doubleIt(n:Int):Int {",
		"\t\treturn n * 2;",
		"\t}",
		"\tpublic static function tripleIt(n:Int):Int {",
		"\t\treturn n * 3;",
		"\t}",
		"}",
		"",
	].join("\n");

	const startAll = performance.now();
	let client = null;
	let stoppedServers = 0;
	try {
		fs.mkdirSync(srcDir, { recursive: true });
		fs.mkdirSync(tmpSessionDir, { recursive: true });
		fs.writeFileSync(
			tomlPath,
			[
				"version = 1",
				'entry = "Main"',
				'sourceRoots = ["src"]',
				'target = "host"',
				'outputDir = "build"',
				"",
				"[package]",
				'name = "torture-livecheck"',
				"",
			].join("\n"),
			"utf8",
		);
		fs.writeFileSync(mathPath, mathCode, "utf8");
		fs.writeFileSync(mainPath, mainCode, "utf8");

		// Step 1: Start a REAL live CompilerServer via `haxeon check --project <dir>` under isolated HOME.
		const initialCheckStart = performance.now();
		const initialCheck = await runHaxeonAsync(["check", "--project", tmpDir], REPO_ROOT, checkEnv, 120000);
		const initialCheckMs = Number((performance.now() - initialCheckStart).toFixed(1));
		assert(
			!initialCheck.timedOut && initialCheck.code === 0,
			`Initial haxeon check failed (code=${initialCheck.code}, timedOut=${initialCheck.timedOut}):\n${initialCheck.stdout.slice(-1000)}\n${initialCheck.stderr.slice(-1000)}`,
		);
		assert(fs.existsSync(linkPath), `Expected check-session link file at ${linkPath}`);
		const linkJson = JSON.parse(fs.readFileSync(linkPath, "utf8"));
		assert(
			typeof linkJson.state === "string" && linkJson.state.startsWith(tmpSessionDir),
			`Expected check-session state under ${tmpSessionDir}, got ${linkJson.state}`,
		);
		const liveServers = listCompilerServerPidsIn(tmpSessionDir);
		assert(liveServers.length >= 1, `Expected live CompilerServer process under ${tmpSessionDir}`);

		// Step 2: Spawn LspMain WITHOUT --no-server sharing that same isolated HOME.
		client = new TortureClient(opts, tmpDir, [], "s7", isoEnv);
		await client.initialize(tmpDir);

		const mainUri = pathToFileURL(mainPath).href;
		const mathUri = pathToFileURL(mathPath).href;
		client.notify("textDocument/didOpen", {
			textDocument: { uri: mainUri, languageId: "haxe", version: 1, text: mainCode },
		});

		const doublePos = findPos(mainCode, "doubleIt", 0, 2);
		const dotPos = findPos(mainCode, "MathUtil.", 0, 9);

		const h1 = await client.request("textDocument/hover", { textDocument: { uri: mainUri }, position: doublePos }, 20000);
		const d1 = await client.request("textDocument/definition", { textDocument: { uri: mainUri }, position: doublePos }, 20000);
		const c1 = await client.request(
			"textDocument/completion",
			{ textDocument: { uri: mainUri }, position: dotPos, context: { triggerKind: 2, triggerCharacter: "." } },
			20000,
		);
		const diag1 = await client.request("textDocument/diagnostic", { textDocument: { uri: mainUri } }, 20000);
		for (const r of [h1, d1, c1, diag1]) {
			if (r.fatal) throw r.fatal;
			assert(!r.error, `Live ${r.method} failed: ${JSON.stringify(r.error)}`);
		}
		assert(hoverText(h1.result).length > 0, "Live hover returned empty content");
		const defUris = definitionUris(d1.result);
		assert(defUris.some((u) => u === mathUri || u.endsWith("/MathUtil.hx")), `Expected definition to MathUtil.hx, got ${JSON.stringify(defUris)}`);
		const c1Labels = completionItems(c1.result).map((item) => item.label);
		assert(c1Labels.includes("doubleIt") && c1Labels.includes("tripleIt"), `Expected MathUtil completions, got ${JSON.stringify(c1Labels.slice(0, 10))}`);
		assert(countErrorDiagnostics(diag1.result).length === 0, `Expected 0 diagnostics on clean Main.hx, got ${JSON.stringify(diag1.result.items)}`);

		// Step 3: Mutate Main.hx in-memory ONLY (unsaved overlay introducing local var & type error).
		const overlayCode = [
			"import MathUtil;",
			"",
			"class Main {",
			"\tstatic function main():Void {",
			'\t\tfinal unsavedOverlayVar:Int = "oops_not_an_int";',
			"\t\tfinal value = MathUtil.doubleIt(unsavedOverlayVar);",
			"\t\ttrace(value);",
			"\t}",
			"}",
			"",
		].join("\n");
		client.notify("textDocument/didChange", {
			textDocument: { uri: mainUri, version: 2 },
			contentChanges: [{ text: overlayCode }],
		});
		const overlayVarPos = findPos(overlayCode, "unsavedOverlayVar", 0, 4);
		const overlayDotPos = findPos(overlayCode, "MathUtil.", 0, 9);

		const h2 = await client.request("textDocument/hover", { textDocument: { uri: mainUri }, position: overlayVarPos }, 20000);
		const c2 = await client.request(
			"textDocument/completion",
			{ textDocument: { uri: mainUri }, position: overlayDotPos, context: { triggerKind: 2, triggerCharacter: "." } },
			20000,
		);
		const diag2 = await client.request("textDocument/diagnostic", { textDocument: { uri: mainUri } }, 20000);
		for (const r of [h2, c2, diag2]) {
			if (r.fatal) throw r.fatal;
			assert(!r.error, `Overlay ${r.method} failed: ${JSON.stringify(r.error)}`);
		}
		assert(hoverText(h2.result).length > 0, "Overlay hover on unsavedOverlayVar returned empty");
		const overlayErrs = countErrorDiagnostics(diag2.result);
		assert(overlayErrs.length >= 1, `Expected >= 1 error diagnostic from unsaved overlay, got 0 (${JSON.stringify(diag2.result)})`);

		// Step 4: Concurrent `haxeon check` on disk + simultaneous LSP hover/completion/diagnostic!
		const concStart = performance.now();
		const concCheckPromise = runHaxeonAsync(["check", "--project", tmpDir], REPO_ROOT, checkEnv, 60000);
		const h3Req = client.sendRequest("textDocument/hover", { textDocument: { uri: mainUri }, position: overlayVarPos }, 20000);
		const c3Req = client.sendRequest(
			"textDocument/completion",
			{ textDocument: { uri: mainUri }, position: overlayDotPos, context: { triggerKind: 2, triggerCharacter: "." } },
			20000,
		);
		const diag3Req = client.sendRequest("textDocument/diagnostic", { textDocument: { uri: mainUri } }, 20000);

		const [concCheck, h3, c3, diag3] = await Promise.all([concCheckPromise, h3Req.promise, c3Req.promise, diag3Req.promise]);
		const concMs = Number((performance.now() - concStart).toFixed(1));
		assert(
			!concCheck.timedOut && concCheck.code === 0,
			`Concurrent disk haxeon check failed or saw leaked overlay! (code=${concCheck.code}, timedOut=${concCheck.timedOut}):\n${concCheck.stdout.slice(-1000)}\n${concCheck.stderr.slice(-1000)}`,
		);
		for (const r of [h3, c3, diag3]) {
			if (r.fatal) throw r.fatal;
			assert(!r.error, `Concurrent ${r.method} failed: ${JSON.stringify(r.error)}`);
		}
		assert(hoverText(h3.result).length > 0, "Concurrent hover returned empty");
		assert(countErrorDiagnostics(diag3.result).length >= 1, "Concurrent LSP diagnostic lost unsaved overlay error!");

		const accounting = client.auditAccounting(new Set([-32800, -32801, -32802]));
		assert(accounting.errors.length === 0, `Accounting errors: ${accounting.errors.join("; ")}`);

		return {
			elapsedMs: Number((performance.now() - startAll).toFixed(1)),
			requests: accounting.sentCount,
			details: {
				initialCheckMs,
				liveServerPids: liveServers.map((s) => s.pid),
				liveHoverMs: h1.elapsedMs,
				liveDefMs: d1.elapsedMs,
				liveCompMs: c1.elapsedMs,
				liveDiagMs: diag1.elapsedMs,
				overlayDiagErrors: overlayErrs.length,
				concurrentWallMs: concMs,
				concurrentCheckCode: concCheck.code,
				concurrentHoverMs: h3.elapsedMs,
				concurrentCompMs: c3.elapsedMs,
				concurrentDiagMs: diag3.elapsedMs,
				concurrentOverlayErrors: countErrorDiagnostics(diag3.result).length,
				codes: client.codeBreakdown(),
			},
		};
	} finally {
		if (client) await client.shutdown();
		stoppedServers = await stopTempCompilerServers(tmpSessionDir);
		if (stoppedServers > 0) {
			const remaining = listCompilerServerPidsIn(tmpSessionDir);
			if (remaining.length > 0) {
				console.error(`[s7] WARNING: ${remaining.length} compiler server PIDs still alive after cleanup`);
			}
		}
		try {
			fs.rmSync(tmpDir, { recursive: true, force: true });
		} catch {}
		try {
			fs.rmSync(tmpHome, { recursive: true, force: true });
		} catch {}
	}
}

// Section 8: git checkout / Disk Storm & haxeon.toml Live Reload
async function runSection8(opts) {
	const tmpDir = path.join(os.tmpdir(), `haxeon-torture-disk-${process.pid}`);
	const srcDir = path.join(tmpDir, "src");
	const tomlPath = path.join(tmpDir, "haxeon.toml");
	const mainPath = path.join(srcDir, "Main.hx");
	const alphaPath = path.join(srcDir, "Alpha.hx");
	const betaPath = path.join(srcDir, "Beta.hx");

	const alphaV1 = [
		"class Alpha {",
		"\tpublic static function compute(x:Int):Int {",
		"\t\treturn x + 1;",
		"\t}",
		"}",
		"",
	].join("\n");
	const alphaV2Broken = [
		"class Alpha {",
		"\tpublic static function compute(x:String, y:Int):String {",
		"\t\treturn x + y;",
		"\t}",
		"}",
		"",
	].join("\n");
	const betaV1 = [
		"class Beta {",
		"\tpublic static function label():String {",
		'\t\treturn "beta";',
		"\t}",
		"}",
		"",
	].join("\n");
	const mainCode = [
		"import Alpha;",
		"import Beta;",
		"",
		"class Main {",
		"\tstatic function main():Void {",
		"\t\tfinal n = Alpha.compute(10);",
		"\t\tfinal s = Beta.label();",
		"\t\ttrace(s + n);",
		"\t}",
		"}",
		"",
	].join("\n");
	const tomlV1 = [
		"version = 1",
		'entry = "Main"',
		'sourceRoots = ["src"]',
		'target = "host"',
		'outputDir = "build"',
		"",
		"[package]",
		'name = "torture-disk"',
		"",
	].join("\n");
	const tomlV2 = [
		"version = 1",
		'entry = "Main"',
		'sourceRoots = ["src"]',
		'target = "host"',
		'outputDir = "build"',
		'defines = ["EXTRA_FLAG"]',
		'nullSafety = "off"',
		"",
		"[package]",
		'name = "torture-disk"',
		"",
	].join("\n");

	const startAll = performance.now();
	let client = null;
	try {
		fs.mkdirSync(srcDir, { recursive: true });
		fs.writeFileSync(tomlPath, tomlV1, "utf8");
		fs.writeFileSync(alphaPath, alphaV1, "utf8");
		fs.writeFileSync(betaPath, betaV1, "utf8");
		fs.writeFileSync(mainPath, mainCode, "utf8");

		client = new TortureClient(opts, tmpDir, [], "s8");
		await client.initialize(tmpDir);

		const mainUri = pathToFileURL(mainPath).href;
		const alphaUri = pathToFileURL(alphaPath).href;
		const betaUri = pathToFileURL(betaPath).href;
		const tomlUri = pathToFileURL(tomlPath).href;

		client.notify("textDocument/didOpen", {
			textDocument: { uri: mainUri, languageId: "haxe", version: 1, text: mainCode },
		});
		const computePos = findPos(mainCode, "compute", 0, 2);
		const dotPos = findPos(mainCode, "Alpha.", 0, 6);

		const h0 = await client.request("textDocument/hover", { textDocument: { uri: mainUri }, position: computePos }, 20000);
		const d0 = await client.request("textDocument/definition", { textDocument: { uri: mainUri }, position: computePos }, 20000);
		const diag0 = await client.request("textDocument/diagnostic", { textDocument: { uri: mainUri } }, 20000);
		for (const r of [h0, d0, diag0]) {
			if (r.fatal) throw r.fatal;
			assert(!r.error, `Initial ${r.method} failed: ${JSON.stringify(r.error)}`);
		}
		assert(hoverText(h0.result).length > 0, "Initial hover returned empty");
		assert(definitionUris(d0.result).some((u) => u === alphaUri || u.endsWith("/Alpha.hx")), `Expected Alpha.hx definition, got ${JSON.stringify(d0.result)}`);
		assert(countErrorDiagnostics(diag0.result).length === 0, `Expected 0 initial diagnostics, got ${JSON.stringify(diag0.result.items)}`);

		// Storm 1: Modify Alpha.hx signature on disk + didChangeWatchedFiles (type: 2 changed).
		fs.writeFileSync(alphaPath, alphaV2Broken, "utf8");
		client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: alphaUri, type: 2 }] });
		const h1Req = client.sendRequest("textDocument/hover", { textDocument: { uri: mainUri }, position: computePos }, 20000);
		const diag1Req = client.sendRequest("textDocument/diagnostic", { textDocument: { uri: mainUri } }, 20000);
		const [h1, diag1] = await Promise.all([h1Req.promise, diag1Req.promise]);
		for (const r of [h1, diag1]) {
			if (r.fatal) throw r.fatal;
			assert(!r.error, `Storm1 ${r.method} failed: ${JSON.stringify(r.error)}`);
		}
		const storm1Errs = countErrorDiagnostics(diag1.result);
		assert(storm1Errs.length >= 1, `Storm1 expected >= 1 signature error after Alpha.hx change, got 0`);

		// Storm 2: Delete Beta.hx on disk + didChangeWatchedFiles (type: 3 deleted).
		fs.rmSync(betaPath, { force: true });
		client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: betaUri, type: 3 }] });
		const h2Req = client.sendRequest("textDocument/hover", { textDocument: { uri: mainUri }, position: computePos }, 20000);
		const c2Req = client.sendRequest("textDocument/completion", { textDocument: { uri: mainUri }, position: dotPos, context: { triggerKind: 2, triggerCharacter: "." } }, 20000);
		const diag2Req = client.sendRequest("textDocument/diagnostic", { textDocument: { uri: mainUri } }, 20000);
		const [h2, c2, diag2] = await Promise.all([h2Req.promise, c2Req.promise, diag2Req.promise]);
		for (const r of [h2, c2, diag2]) {
			if (r.fatal) throw r.fatal;
			assert(!r.error, `Storm2 ${r.method} failed: ${JSON.stringify(r.error)}`);
		}
		const storm2Errs = countErrorDiagnostics(diag2.result);
		assert(storm2Errs.length >= 1, `Storm2 expected >= 1 error after deleting Beta.hx, got 0`);

		// Storm 3: Recreate Beta.hx + restore Alpha.hx + didChangeWatchedFiles (type: 1, 2).
		fs.writeFileSync(betaPath, betaV1, "utf8");
		fs.writeFileSync(alphaPath, alphaV1, "utf8");
		client.notify("workspace/didChangeWatchedFiles", {
			changes: [
				{ uri: betaUri, type: 1 },
				{ uri: alphaUri, type: 2 },
			],
		});
		const h3Req = client.sendRequest("textDocument/hover", { textDocument: { uri: mainUri }, position: computePos }, 20000);
		const diag3Req = client.sendRequest("textDocument/diagnostic", { textDocument: { uri: mainUri } }, 20000);
		const [h3, diag3] = await Promise.all([h3Req.promise, diag3Req.promise]);
		for (const r of [h3, diag3]) {
			if (r.fatal) throw r.fatal;
			assert(!r.error, `Storm3 ${r.method} failed: ${JSON.stringify(r.error)}`);
		}
		const storm3Errs = countErrorDiagnostics(diag3.result);
		assert(storm3Errs.length === 0, `Storm3 expected 0 diagnostics after recovery, got ${storm3Errs.length}: ${JSON.stringify(storm3Errs.slice(0, 3))}`);

		// Storm 4: Modify haxeon.toml (toggle defines + nullSafety) + didChangeWatchedFiles (type: 2).
		fs.writeFileSync(tomlPath, tomlV2, "utf8");
		client.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: tomlUri, type: 2 }] });
		const h4Req = client.sendRequest("textDocument/hover", { textDocument: { uri: mainUri }, position: computePos }, 20000);
		const c4Req = client.sendRequest("textDocument/completion", { textDocument: { uri: mainUri }, position: dotPos, context: { triggerKind: 2, triggerCharacter: "." } }, 20000);
		const diag4Req = client.sendRequest("textDocument/diagnostic", { textDocument: { uri: mainUri } }, 20000);
		const [h4, c4, diag4] = await Promise.all([h4Req.promise, c4Req.promise, diag4Req.promise]);
		for (const r of [h4, c4, diag4]) {
			if (r.fatal) throw r.fatal;
			assert(!r.error, `Storm4 ${r.method} failed: ${JSON.stringify(r.error)}`);
		}
		const storm4Errs = countErrorDiagnostics(diag4.result);
		assert(storm4Errs.length === 0, `Storm4 expected 0 diagnostics after haxeon.toml reload, got ${storm4Errs.length}: ${JSON.stringify(storm4Errs.slice(0, 3))}`);

		const accounting = client.auditAccounting(new Set([-32800, -32801, -32802]));
		assert(accounting.errors.length === 0, `Accounting errors: ${accounting.errors.join("; ")}`);

		return {
			elapsedMs: Number((performance.now() - startAll).toFixed(1)),
			requests: accounting.sentCount,
			details: {
				initialDiagErrors: 0,
				storm1AlphaSigErrors: storm1Errs.length,
				storm2BetaDeletedErrors: storm2Errs.length,
				storm3RecoveredErrors: storm3Errs.length,
				storm4TomlReloadErrors: storm4Errs.length,
				storm4HoverMs: h4.elapsedMs,
				storm4CompMs: c4.elapsedMs,
				storm4DiagMs: diag4.elapsedMs,
				codes: client.codeBreakdown(),
			},
		};
	} finally {
		if (client) await client.shutdown();
		try {
			fs.rmSync(tmpDir, { recursive: true, force: true });
		} catch {}
	}
}

// Section 9: 200-Edit + Multi-Feature Soak & RSS Memory Check (packages/ui/examples/playground)
async function runSection9(opts) {
	const fileNames = ["Main.hx", "PlaygroundState.hx", "PlaygroundView.hx", "EditorGutter.hx"];
	const anchors = fileNames.map((n) => pickFileAnchors(path.join(PLAYGROUND_ROOT, "src", n)));
	const dotExprs = ["Samples.", "workspace.", "CodePalette.", "geometry."];
	const client = new TortureClient(opts, PLAYGROUND_ROOT, [], "s9");
	const startAll = performance.now();

	try {
		await client.initialize(PLAYGROUND_ROOT);
		const fileStates = anchors.map((a) => ({
			version: 1,
			injected: false,
			currentLine: a.lines[a.editLine],
			semanticResultId: null,
		}));

		// Open and warm all 4 files once.
		for (let i = 0; i < anchors.length; i++) {
			const a = anchors[i];
			client.notify("textDocument/didOpen", {
				textDocument: { uri: a.uri, languageId: "haxe", version: 1, text: a.text },
			});
			const w = await client.request("textDocument/hover", { textDocument: { uri: a.uri }, position: a.hoverPos }, 30000);
			if (w.fatal) throw w.fatal;
			assert(!w.error, `Warm hover failed for ${fileNames[i]}: ${JSON.stringify(w.error)}`);
		}

		const hoverTimes = [];
		const compTimes = [];
		const rssSamples = [];
		const featureCounts = {};
		const countFeature = (name) => {
			featureCounts[name] = (featureCounts[name] ?? 0) + 1;
		};

		const TOTAL_EDITS = 200;
		for (let edit = 1; edit <= TOTAL_EDITS; edit++) {
			const idx = Math.floor((edit - 1) / 25) % anchors.length;
			// Cleanly restore any previously active file before switching tabs so background
			// tabs don't leave a lingering syntax error (see LspProtocol.ensureAnalyzed note).
			for (let j = 0; j < anchors.length; j++) {
				if (j !== idx && fileStates[j].injected) {
					fileStates[j].version++;
					client.notify("textDocument/didChange", {
						textDocument: { uri: anchors[j].uri, version: fileStates[j].version },
						contentChanges: [
							{
								range: {
									start: { line: anchors[j].editLine, character: 0 },
									end: { line: anchors[j].editLine + 1, character: 0 },
								},
								text: "",
							},
						],
					});
					fileStates[j].injected = false;
					fileStates[j].currentLine = anchors[j].lines[anchors[j].editLine];
				}
			}
			const a = anchors[idx];
			const st = fileStates[idx];
			const phase = edit % 4;
			const isRestore = phase === 0;
			const isBroken = phase === 2;

			if (isRestore) {
				if (st.injected) {
					st.version++;
					client.notify("textDocument/didChange", {
						textDocument: { uri: a.uri, version: st.version },
						contentChanges: [
							{
								range: {
									start: { line: a.editLine, character: 0 },
									end: { line: a.editLine + 1, character: 0 },
								},
								text: "",
							},
						],
					});
					st.injected = false;
					st.currentLine = a.lines[a.editLine];
				}
			} else {
				const nextLine = isBroken
					? `${a.editIndent}final __soak = ${dotExprs[idx]}`
					: `${a.editIndent}final __soak = ${edit};`;
				st.version++;
				if (!st.injected) {
					const origLine = a.lines[a.editLine];
					client.notify("textDocument/didChange", {
						textDocument: { uri: a.uri, version: st.version },
						contentChanges: [
							{
								range: {
									start: { line: a.editLine, character: 0 },
									end: { line: a.editLine, character: origLine.length },
								},
								text: `${nextLine}\n${origLine}`,
							},
						],
					});
					st.injected = true;
				} else {
					client.notify("textDocument/didChange", {
						textDocument: { uri: a.uri, version: st.version },
						contentChanges: [
							{
								range: {
									start: { line: a.editLine, character: 0 },
									end: { line: a.editLine, character: st.currentLine.length },
								},
								text: nextLine,
							},
						],
					});
				}
				st.currentLine = nextLine;
			}

			const lineDelta = st.injected ? 1 : 0;
			const shifted = (pos) => ({ line: pos.line + (pos.line >= a.editLine ? lineDelta : 0), character: pos.character });

			// Always send hover on the edited file to track latency curve.
			const hRes = await client.request(
				"textDocument/hover",
				{ textDocument: { uri: a.uri }, position: shifted(a.hoverPos) },
				20000,
			);
			if (hRes.fatal) throw hRes.fatal;
			assert(!hRes.error || hRes.error.code === -32800 || hRes.error.code === -32801, `Hover error at edit ${edit}: ${JSON.stringify(hRes.error)}`);
			hoverTimes.push(hRes.elapsedMs);
			countFeature("hover");

			// Fire dot-completion independently on broken edits so all 8 rotating features
			// always execute 25 times each across the 200-edit soak.
			const slot = edit % 8;
			let fRes = null;
			let fName = "";
			if (isBroken) {
				const compRes = await client.request(
					"textDocument/completion",
					{
						textDocument: { uri: a.uri },
						position: { line: a.editLine, character: st.currentLine.length },
						context: { triggerKind: 2, triggerCharacter: "." },
					},
					20000,
				);
				if (compRes.fatal) throw compRes.fatal;
				assert(
					!compRes.error || compRes.error.code === -32800 || compRes.error.code === -32801 || compRes.error.code === -32802,
					`completion error at edit ${edit} (${fileNames[idx]}): ${JSON.stringify(compRes.error)}`,
				);
				compTimes.push(compRes.elapsedMs);
				countFeature("completion");
			}
			if (slot === 0) {
				fName = "completion";
				fRes = await client.request(
					"textDocument/completion",
					{
						textDocument: { uri: a.uri },
						position: isBroken ? { line: a.editLine, character: st.currentLine.length } : shifted(a.hoverPos),
						context: { triggerKind: isBroken ? 2 : 1, triggerCharacter: isBroken ? "." : undefined },
					},
					20000,
				);
				if (fRes.fatal) throw fRes.fatal;
				compTimes.push(fRes.elapsedMs);
			} else if (slot === 1) {
				fName = "inlayHint";
				fRes = await client.request(
					"textDocument/inlayHint",
					{
						textDocument: { uri: a.uri },
						range: { start: { line: 0, character: 0 }, end: { line: Math.min(a.lineCount, 120), character: 0 } },
					},
					20000,
				);
			} else if (slot === 2) {
				fName = "codeAction";
				const p = shifted(a.hoverPos);
				fRes = await client.request(
					"textDocument/codeAction",
					{
						textDocument: { uri: a.uri },
						range: { start: p, end: p },
						context: { diagnostics: [] },
					},
					20000,
				);
			} else if (slot === 3) {
				if (st.semanticResultId) {
					fName = "semanticTokens/full/delta";
					fRes = await client.request(
						"textDocument/semanticTokens/full/delta",
						{ textDocument: { uri: a.uri }, previousResultId: st.semanticResultId },
						20000,
					);
				} else {
					fName = "semanticTokens/full";
					fRes = await client.request(
						"textDocument/semanticTokens/full",
						{ textDocument: { uri: a.uri } },
						20000,
					);
				}
				if (fRes && !fRes.error && fRes.result?.resultId) {
					st.semanticResultId = fRes.result.resultId;
				}
			} else if (slot === 4) {
				fName = "references";
				fRes = await client.request(
					"textDocument/references",
					{ textDocument: { uri: a.uri }, position: shifted(a.refPos), context: { includeDeclaration: true } },
					20000,
				);
			} else if (slot === 5) {
				fName = "prepareRename";
				fRes = await client.request(
					"textDocument/prepareRename",
					{ textDocument: { uri: a.uri }, position: shifted(a.renamePos) },
					20000,
				);
			} else if (slot === 6) {
				fName = "prepareCallHierarchy";
				fRes = await client.request(
					"textDocument/prepareCallHierarchy",
					{ textDocument: { uri: a.uri }, position: shifted(a.defPos) },
					20000,
				);
			} else {
				fName = "prepareTypeHierarchy";
				fRes = await client.request(
					"textDocument/prepareTypeHierarchy",
					{ textDocument: { uri: a.uri }, position: shifted(a.altHoverPos) },
					20000,
				);
			}
			if (fRes) {
				if (fRes.fatal) throw fRes.fatal;
				assert(
					!fRes.error || fRes.error.code === -32800 || fRes.error.code === -32801 || fRes.error.code === -32802,
					`${fName} error at edit ${edit} (${fileNames[idx]}): ${JSON.stringify(fRes.error)}`,
				);
				countFeature(fName);
			}

			// Sample RSS after warm-up (edit 20) and every 40 edits through 200 (plus 200).
			if (edit === 20 || edit === 60 || edit === 100 || edit === 140 || edit === 180 || edit === 200) {
				const rssMB = readProcessVmRssMB(client.child.pid);
				if (rssMB !== null) rssSamples.push({ edit, rssMB });
			}
		}

		// Ensure all 4 files have their injected lines removed cleanly at the end.
		for (let i = 0; i < anchors.length; i++) {
			const st = fileStates[i];
			if (st.injected) {
				st.version++;
				client.notify("textDocument/didChange", {
					textDocument: { uri: anchors[i].uri, version: st.version },
					contentChanges: [
						{
							range: {
								start: { line: anchors[i].editLine, character: 0 },
								end: { line: anchors[i].editLine + 1, character: 0 },
							},
							text: "",
						},
					],
				});
				st.injected = false;
			}
		}

		const hoverP50 = percentile(hoverTimes, 50);
		const hoverP95 = percentile(hoverTimes, 95);
		const hoverMax = Math.max(...hoverTimes);
		const compP50 = percentile(compTimes, 50);
		const compP95 = percentile(compTimes, 95);
		const compMax = Math.max(...compTimes);

		const rss20 = rssSamples.find((s) => s.edit === 20)?.rssMB ?? null;
		const rss200 = rssSamples.find((s) => s.edit === 200)?.rssMB ?? null;
		const rssGrowthMB = rss20 !== null && rss200 !== null ? Number((rss200 - rss20).toFixed(1)) : null;

		const accounting = client.auditAccounting(new Set([-32800, -32801, -32802]));
		assert(accounting.errors.length === 0, `Accounting errors: ${accounting.errors.join("; ")}`);
		const summary = JSON.stringify({ featureCounts, hoverMs: { p50: hoverP50, p95: hoverP95, max: hoverMax }, completionMs: { p50: compP50, p95: compP95, max: compMax }, rssCurveMB: rssSamples, rssGrowth20to200MB: rssGrowthMB });
		assert(hoverP95 < 100, `Hover p95 exceeded 100ms SLA (${hoverP95}ms) | ${summary}`);
		assert(compP95 < 400, `Completion p95 exceeded 400ms SLA (${compP95}ms) | ${summary}`);
		if (rssGrowthMB !== null) {
			assert(rssGrowthMB < 200, `RSS growth from edit 20 -> 200 exceeded 200MB (+${rssGrowthMB}MB) | ${summary}`);
		}

		return {
			elapsedMs: Number((performance.now() - startAll).toFixed(1)),
			requests: accounting.sentCount,
			details: {
				edits: TOTAL_EDITS,
				featureCounts,
				hoverMs: { p50: hoverP50, p95: hoverP95, max: hoverMax },
				completionMs: { p50: compP50, p95: compP95, max: compMax },
				rssCurveMB: rssSamples,
				rssGrowth20to200MB: rssGrowthMB,
				codes: client.codeBreakdown(),
			},
		};
	} finally {
		await client.shutdown();
	}
}

// Section 10: CRLF + UTF-16 Emoji/Unicode + Spaces in Paths + Cross-File Broken Imports
async function runSection10(opts) {
	const baseTmp = path.join(os.tmpdir(), `haxeon-torture-utf16-${process.pid}`);
	const tmpDir = path.join(baseTmp, "my app");
	const srcDir = path.join(tmpDir, "src");
	const tomlPath = path.join(tmpDir, "haxeon.toml");
	const helperPath = path.join(srcDir, "Helper.hx");
	const mainPath = path.join(srcDir, "Main.hx");

	const helperLines = [
		"class Helper {",
		"\tpublic static function greet(who:String):String {",
		'\t\tfinal prefix = "🚀😀✨ café résumé ";',
		"\t\treturn prefix + who;",
		"\t}",
		"}",
		"",
	];
	const mainLines = [
		"import Helper;",
		"",
		"class Main {",
		"\tstatic function label():String {",
		'\t\tfinal greeting = "🚀😀✨ café résumé "; final answer = Helper.greet("world");',
		"\t\treturn greeting + answer;",
		"\t}",
		"\tstatic function main():Void {",
		"\t\ttrace(label());",
		"\t}",
		"}",
		"",
	];
	const helperCode = helperLines.join("\r\n");
	const mainCode = mainLines.join("\r\n");

	const startAll = performance.now();
	let client = null;
	try {
		fs.mkdirSync(srcDir, { recursive: true });
		fs.writeFileSync(
			tomlPath,
			[
				"version = 1",
				'entry = "Main"',
				'sourceRoots = ["src"]',
				'target = "host"',
				'outputDir = "build"',
				"",
				"[package]",
				'name = "torture-utf16"',
				"",
			].join("\r\n"),
			"utf8",
		);
		fs.writeFileSync(helperPath, helperCode, "utf8");
		fs.writeFileSync(mainPath, mainCode, "utf8");

		client = new TortureClient(opts, tmpDir, [], "s10");
		await client.initialize(tmpDir);

		const mainUri = pathToFileURL(mainPath).href;
		const helperUri = pathToFileURL(helperPath).href;
		assert(mainUri.includes("%20"), `Expected %20 in main URI, got ${mainUri}`);
		assert(helperUri.includes("%20"), `Expected %20 in helper URI, got ${helperUri}`);

		client.notify("textDocument/didOpen", {
			textDocument: { uri: mainUri, languageId: "haxe", version: 1, text: mainCode },
		});
		client.notify("textDocument/didOpen", {
			textDocument: { uri: helperUri, languageId: "haxe", version: 1, text: helperCode },
		});

		// Note: JS strings are UTF-16 code units, matching LSP `character` positions!
		const emojiLineIdx = 4;
		const emojiLine = mainLines[emojiLineIdx];
		const helperCallIdx = emojiLine.indexOf("Helper.greet");
		assert(helperCallIdx > 0, "Failed to locate Helper.greet after emojis");
		const dotChar = helperCallIdx + "Helper.".length;
		const greetChar = dotChar;
		const greetEndChar = greetChar + "greet".length;

		const greetPos = { line: emojiLineIdx, character: greetChar + 2 };

		// 1. Hover & cross-file definition right after emojis + accented UTF-8 on the same CRLF line!
		const h1 = await client.request("textDocument/hover", { textDocument: { uri: mainUri }, position: greetPos }, 20000);
		if (h1.fatal) throw h1.fatal;
		assert(!h1.error, `UTF-16 hover failed: ${JSON.stringify(h1.error)}`);
		const h1Text = hoverText(h1.result);
		assert(h1Text.includes("greet") || h1Text.includes("String"), `Expected hover for greet after emoji, got: ${JSON.stringify(h1Text)}`);

		const def1 = await client.request("textDocument/definition", { textDocument: { uri: mainUri }, position: greetPos }, 20000);
		if (def1.fatal) throw def1.fatal;
		assert(!def1.error, `UTF-16 definition failed: ${JSON.stringify(def1.error)}`);
		const defUris = definitionUris(def1.result);
		assert(
			defUris.some((u) => u.includes("%20") && u.endsWith("/Helper.hx")),
			`Expected cross-file definition to Helper.hx with %20 URI, got ${JSON.stringify(defUris)}`,
		);

		// 2. Incremental didChange using UTF-16 column positions after emojis -> completion -> restore!
		client.notify("textDocument/didChange", {
			textDocument: { uri: mainUri, version: 2 },
			contentChanges: [
				{
					range: {
						start: { line: emojiLineIdx, character: dotChar },
						end: { line: emojiLineIdx, character: greetEndChar },
					},
					text: "",
				},
			],
		});
		const comp = await client.request(
			"textDocument/completion",
			{
				textDocument: { uri: mainUri },
				position: { line: emojiLineIdx, character: dotChar },
				context: { triggerKind: 2, triggerCharacter: "." },
			},
			20000,
		);
		if (comp.fatal) throw comp.fatal;
		assert(!comp.error, `UTF-16 completion failed: ${JSON.stringify(comp.error)}`);
		const compLabels = completionItems(comp.result).map((it) => it.label);
		assert(compLabels.includes("greet"), `Expected 'greet' completion after emoji/UTF-16 edit, got ${JSON.stringify(compLabels.slice(0, 10))}`);

		// Restore "greet" using UTF-16 column position.
		client.notify("textDocument/didChange", {
			textDocument: { uri: mainUri, version: 3 },
			contentChanges: [
				{
					range: {
						start: { line: emojiLineIdx, character: dotChar },
						end: { line: emojiLineIdx, character: dotChar },
					},
					text: "greet",
				},
			],
		});

		// 3. documentSymbol, codeAction, formatting on CRLF + emoji file!
		const syms = await client.request("textDocument/documentSymbol", { textDocument: { uri: mainUri } }, 20000);
		const actions = await client.request(
			"textDocument/codeAction",
			{
				textDocument: { uri: mainUri },
				range: { start: greetPos, end: greetPos },
				context: { diagnostics: [] },
			},
			20000,
		);
		const fmt = await client.request(
			"textDocument/formatting",
			{
				textDocument: { uri: mainUri },
				options: { tabSize: 4, insertSpaces: false },
			},
			20000,
		);
		for (const r of [syms, actions, fmt]) {
			if (r.fatal) throw r.fatal;
			assert(!r.error, `UTF-16 ${r.method} failed: ${JSON.stringify(r.error)}`);
		}
		assert(Array.isArray(syms.result) && syms.result.length > 0, `Expected non-empty documentSymbol, got ${JSON.stringify(syms.result)}`);

		// 4. Cross-file prepareRename + rename on Helper.greet (CRLF + %20 URI + UTF-16 columns)!
		const prepRen = await client.request("textDocument/prepareRename", { textDocument: { uri: mainUri }, position: greetPos }, 20000);
		if (prepRen.fatal) throw prepRen.fatal;
		assert(!prepRen.error && prepRen.result !== null, `prepareRename failed after emoji: ${JSON.stringify(prepRen)}`);
		const ren = await client.request(
			"textDocument/rename",
			{ textDocument: { uri: mainUri }, position: greetPos, newName: "greetUser" },
			20000,
		);
		if (ren.fatal) throw ren.fatal;
		assert(!ren.error && ren.result !== null, `rename failed after emoji: ${JSON.stringify(ren)}`);
		const renUris = collectWorkspaceEditPaths(ren.result);
		assert(
			renUris.some((u) => u.includes("%20") && u.endsWith("/Main.hx")) &&
				renUris.some((u) => u.includes("%20") && u.endsWith("/Helper.hx")),
			`Expected cross-file rename edits in both Main.hx and Helper.hx with %20 URIs, got ${JSON.stringify(renUris)}`,
		);

		// 5. Broken cross-file import in Main.hx -> surviving hover works, 0 -32603, diagnostic reports error!
		client.notify("textDocument/didChange", {
			textDocument: { uri: mainUri, version: 4 },
			contentChanges: [
				{
					range: { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } },
					text: "import MissingMod;\r\n",
				},
			],
		});
		const labelPos = findPos(mainCode, "label()", 0, 2);
		const shiftedLabelPos = { line: labelPos.line + 1, character: labelPos.character };
		const hBroken = await client.request("textDocument/hover", { textDocument: { uri: mainUri }, position: shiftedLabelPos }, 20000);
		const diagBroken = await client.request("textDocument/diagnostic", { textDocument: { uri: mainUri } }, 20000);
		for (const r of [hBroken, diagBroken]) {
			if (r.fatal) throw r.fatal;
			assert(!r.error, `Broken-import ${r.method} failed: ${JSON.stringify(r.error)}`);
		}
		assert(hoverText(hBroken.result).length > 0, "Expected hover on surviving symbol 'label' with broken import");
		const brokenErrs = countErrorDiagnostics(diagBroken.result);
		assert(brokenErrs.length >= 1, `Expected >= 1 error diagnostic for import MissingMod;, got 0`);

		// 6. Remove broken import -> clean recovery to 0 error diagnostics!
		client.notify("textDocument/didChange", {
			textDocument: { uri: mainUri, version: 5 },
			contentChanges: [
				{
					range: { start: { line: 0, character: 0 }, end: { line: 1, character: 0 } },
					text: "",
				},
			],
		});
		const diagFixed = await client.request("textDocument/diagnostic", { textDocument: { uri: mainUri } }, 20000);
		if (diagFixed.fatal) throw diagFixed.fatal;
		assert(!diagFixed.error, `Fixed diagnostic failed: ${JSON.stringify(diagFixed.error)}`);
		const fixedErrs = countErrorDiagnostics(diagFixed.result);
		assert(fixedErrs.length === 0, `Expected 0 diagnostics after fixing broken import, got ${fixedErrs.length}: ${JSON.stringify(fixedErrs.slice(0, 3))}`);

		const accounting = client.auditAccounting(new Set([-32800, -32801, -32802]));
		assert(accounting.errors.length === 0, `Accounting errors: ${accounting.errors.join("; ")}`);

		return {
			elapsedMs: Number((performance.now() - startAll).toFixed(1)),
			requests: accounting.sentCount,
			details: {
				mainUriHasSpaceEncoded: mainUri.includes("%20"),
				hoverAfterEmoji: h1Text.slice(0, 60).replace(/\s+/g, " "),
				definitionUris: defUris,
				completionHasGreet: compLabels.includes("greet"),
				symbolCount: syms.result.length,
				formattingEditCount: Array.isArray(fmt.result) ? fmt.result.length : 0,
				renameUris: renUris,
				brokenImportErrors: brokenErrs.length,
				recoveredErrors: fixedErrs.length,
				codes: client.codeBreakdown(),
			},
		};
	} finally {
		if (client) await client.shutdown();
		try {
			fs.rmSync(baseTmp, { recursive: true, force: true });
		} catch {}
	}
}

// Section 11: Monorepo Root + Deeply Nested Haxeon Project, *.workspace.toml & Symlinked Root
async function runSection11(opts) {
	const monorepoDir = path.join(os.tmpdir(), `haxeon-torture-monorepo-${process.pid}`);
	const symlinkBase = path.join(os.tmpdir(), `haxeon-torture-monorepo-link-${process.pid}`);
	const symlinkMonorepoDir = path.join(symlinkBase, "workspace");
	const nestedAppDir = path.join(monorepoDir, "apps", "web", "clients", "desktop", "haxeon-app");
	const nestedSrcDir = path.join(nestedAppDir, "src");
	const mainPath = path.join(nestedSrcDir, "Main.hx");
	const optionsPath = path.join(nestedSrcDir, "UiOptions.hx");
	const tomlPath = path.join(nestedAppDir, "haxeon.toml");
	const wsTomlPath = path.join(monorepoDir, "monorepo.workspace.toml");

	const optionsCode = [
		"class UiOptions {",
		"\tpublic var width:Int = 800;",
		"\tpublic var height:Int = 600;",
		"\tpublic function new() {}",
		"}",
		"",
	].join("\n");
	const mainCode = [
		"import UiOptions;",
		"",
		"class Main {",
		"\tstatic function main():Void {",
		"\t\tvar options = new UiOptions();",
		'\t\tvar inventory = std.process.Environment.variable("AAA") == "inventory";',
		"\t\toptions.width = 1000;",
		"\t\toptions.height = 700;",
		"\t\ttrace(inventory);",
		"\t}",
		"}",
		"",
	].join("\n");

	const startAll = performance.now();
	let clientA = null;
	let clientB = null;
	let clientC = null;
	let totalRequests = 0;
	try {
		// Build a realistic noisy monorepo tree (~1,200 non-.hx directories, ~6,000 non-.hx files).
		fs.mkdirSync(nestedSrcDir, { recursive: true });
		for (const noiseRoot of ["frontend", "backend", "mobile"]) {
			for (let i = 0; i < 400; i++) {
				const dir = path.join(monorepoDir, noiseRoot, `pkg_${String(i).padStart(3, "0")}`);
				fs.mkdirSync(dir, { recursive: true });
				for (let j = 0; j < 5; j++) {
					fs.writeFileSync(path.join(dir, `file_${j}.ts`), `export const v${j} = ${i};\n`, "utf8");
				}
			}
		}
		fs.mkdirSync(path.join(monorepoDir, ".next", "cache"), { recursive: true });
		fs.writeFileSync(path.join(monorepoDir, ".next", "cache", "blob.bin"), "x", "utf8");

		fs.writeFileSync(
			tomlPath,
			[
				"version = 1",
				'entry = "Main"',
				'sourceRoots = ["src"]',
				'target = "host"',
				'outputDir = "build"',
				"",
				"[package]",
				'name = "nested-haxeon-app"',
				"",
			].join("\n"),
			"utf8",
		);
		fs.writeFileSync(optionsPath, optionsCode, "utf8");
		fs.writeFileSync(mainPath, mainCode, "utf8");

		const mainUri = pathToFileURL(mainPath).href;
		const optionsUri = pathToFileURL(optionsPath).href;
		const widthPos = findPos(mainCode, "options.width = 1000;", 0, "options.".length + 2);
		const heightPos = findPos(mainCode, "options.height = 700;", 0, "options.".length + 2);
		const envPos = findPos(mainCode, 'Environment.variable("AAA")', 0, "Environment.".length + 2);

		// --- 11A: Open VS Code at the monorepo root WITHOUT any root haxeon.toml or *.workspace.toml ---
		clientA = new TortureClient(opts, monorepoDir, [], "s11a");
		await clientA.initialize(monorepoDir);
		clientA.notify("textDocument/didOpen", {
			textDocument: { uri: mainUri, languageId: "haxe", version: 1, text: mainCode },
		});

		// Hover #1 right after didOpen
		const aH1 = await clientA.request("textDocument/hover", { textDocument: { uri: mainUri }, position: widthPos }, 20000);
		if (aH1.fatal) throw aH1.fatal;
		assert(!aH1.error && hoverText(aH1.result).length > 0, `11A hover#1 failed: ${JSON.stringify(aH1.error)}`);

		// Fire workspace/diagnostic (as VS Code does automatically) and let background workspaceIndex start!
		const aWsDiag = clientA.sendRequest("workspace/diagnostic", { previousResultIds: [] }, 20000);
		await sleep(180);

		// Hover #2, #3, #4 + cross-file definition MUST NOT hang behind monorepo root crawling!
		const aH2 = await clientA.request("textDocument/hover", { textDocument: { uri: mainUri }, position: heightPos }, 5000);
		const aH3 = await clientA.request("textDocument/hover", { textDocument: { uri: mainUri }, position: envPos }, 5000);
		const aH4 = await clientA.request("textDocument/hover", { textDocument: { uri: mainUri }, position: widthPos }, 5000);
		const aDef = await clientA.request("textDocument/definition", { textDocument: { uri: mainUri }, position: widthPos }, 5000);
		const aWsDiagRes = await aWsDiag.promise;
		for (const r of [aH2, aH3, aH4, aDef]) {
			if (r.fatal) throw r.fatal;
			assert(!r.error, `11A ${r.method} failed: ${JSON.stringify(r.error)}`);
		}
		if (aWsDiagRes.fatal) throw aWsDiagRes.fatal;
		assert(hoverText(aH2.result).length > 0, "11A hover#2 empty");
		assert(hoverText(aH3.result).length > 0, "11A hover#3 empty");
		assert(aH2.elapsedMs < 500, `11A hover#2 too slow (${aH2.elapsedMs}ms) — monorepo scan blocked worker!`);
		assert(aH3.elapsedMs < 500, `11A hover#3 too slow (${aH3.elapsedMs}ms) — monorepo scan blocked worker!`);
		assert(aH4.elapsedMs < 500, `11A hover#4 too slow (${aH4.elapsedMs}ms) — monorepo scan blocked worker!`);
		const aDefUris = definitionUris(aDef.result);
		assert(
			aDefUris.some((u) => u === optionsUri || u.endsWith("/UiOptions.hx")),
			`11A expected definition to UiOptions.hx, got ${JSON.stringify(aDefUris)}`,
		);

		const accA = clientA.auditAccounting(new Set([-32800, -32801, -32802]));
		assert(accA.errors.length === 0, `11A accounting errors: ${accA.errors.join("; ")}`);
		totalRequests += accA.sentCount;
		await clientA.shutdown();
		clientA = null;

		// --- 11B: Add monorepo.workspace.toml at the monorepo root pointing to the deeply nested haxeon.toml ---
		fs.writeFileSync(
			wsTomlPath,
			[
				"version = 1",
				"",
				"[[projects]]",
				'path = "apps/web/clients/desktop/haxeon-app/haxeon.toml"',
				'name = "nested-haxeon-app"',
				"",
			].join("\n"),
			"utf8",
		);
		clientB = new TortureClient(opts, monorepoDir, [], "s11b");
		await clientB.initialize(monorepoDir);

		// Even BEFORE opening Main.hx, workspace/symbol discovers UiOptions via monorepo.workspace.toml!
		const wsSym = await clientB.request("workspace/symbol", { query: "UiOptions" }, 20000);
		if (wsSym.fatal) throw wsSym.fatal;
		assert(!wsSym.error, `11B workspace/symbol failed: ${JSON.stringify(wsSym.error)}`);
		const symNames = (Array.isArray(wsSym.result) ? wsSym.result : []).map((s) => s.name);
		assert(symNames.includes("UiOptions"), `11B expected UiOptions from monorepo.workspace.toml, got ${JSON.stringify(symNames.slice(0, 10))}`);

		clientB.notify("textDocument/didOpen", {
			textDocument: { uri: mainUri, languageId: "haxe", version: 1, text: mainCode },
		});
		const bH1 = await clientB.request("textDocument/hover", { textDocument: { uri: mainUri }, position: widthPos }, 10000);
		const bH2 = await clientB.request("textDocument/hover", { textDocument: { uri: mainUri }, position: heightPos }, 5000);
		for (const r of [bH1, bH2]) {
			if (r.fatal) throw r.fatal;
			assert(!r.error && hoverText(r.result).length > 0, `11B ${r.method} failed: ${JSON.stringify(r.error)}`);
		}
		assert(bH2.elapsedMs < 200, `11B hover#2 too slow (${bH2.elapsedMs}ms)`);

		const accB = clientB.auditAccounting(new Set([-32800, -32801, -32802]));
		assert(accB.errors.length === 0, `11B accounting errors: ${accB.errors.join("; ")}`);
		totalRequests += accB.sentCount;
		await clientB.shutdown();
		clientB = null;

		// --- 11C: Symlinked monorepo root (simulating macOS /var -> /private/var) ---
		fs.mkdirSync(symlinkBase, { recursive: true });
		fs.symlinkSync(monorepoDir, symlinkMonorepoDir, "dir");

		const symlinkMainPath = path.join(symlinkMonorepoDir, "apps", "web", "clients", "desktop", "haxeon-app", "src", "Main.hx");
		const symlinkOptionsPath = path.join(symlinkMonorepoDir, "apps", "web", "clients", "desktop", "haxeon-app", "src", "UiOptions.hx");
		const symlinkWsTomlPath = path.join(symlinkMonorepoDir, "monorepo.workspace.toml");
		const symlinkMainUri = pathToFileURL(symlinkMainPath).href;
		const symlinkOptionsUri = pathToFileURL(symlinkOptionsPath).href;
		const symlinkWsTomlUri = pathToFileURL(symlinkWsTomlPath).href;
		assert(symlinkMainUri !== mainUri, `11C expected distinct symlink URI, got ${symlinkMainUri}`);

		clientC = new TortureClient(opts, symlinkMonorepoDir, [], "s11c");
		await clientC.initialize(symlinkMonorepoDir);
		clientC.notify("textDocument/didOpen", {
			textDocument: { uri: symlinkMainUri, languageId: "haxe", version: 1, text: mainCode },
		});

		const cH1 = await clientC.request("textDocument/hover", { textDocument: { uri: symlinkMainUri }, position: widthPos }, 10000);
		const cDef1 = await clientC.request("textDocument/definition", { textDocument: { uri: symlinkMainUri }, position: widthPos }, 10000);
		for (const r of [cH1, cDef1]) {
			if (r.fatal) throw r.fatal;
			assert(!r.error, `11C ${r.method} failed: ${JSON.stringify(r.error)}`);
		}
		assert(hoverText(cH1.result).length > 0, "11C hover#1 empty");
		const cDef1Uris = definitionUris(cDef1.result);
		assert(
			cDef1Uris.some((u) => u === symlinkOptionsUri),
			`11C expected symlinked definition URI ${symlinkOptionsUri}, got ${JSON.stringify(cDef1Uris)}`,
		);

		// Touch *.workspace.toml and notify workspace/didChangeWatchedFiles via the symlinked URI.
		const wsTomlOriginal = fs.readFileSync(wsTomlPath, "utf8");
		fs.writeFileSync(wsTomlPath, `${wsTomlOriginal}# watched reload\n`, "utf8");
		clientC.notify("workspace/didChangeWatchedFiles", {
			changes: [{ uri: symlinkWsTomlUri, type: 2 }],
		});

		const cH2 = await clientC.request("textDocument/hover", { textDocument: { uri: symlinkMainUri }, position: heightPos }, 10000);
		const cDef2 = await clientC.request("textDocument/definition", { textDocument: { uri: symlinkMainUri }, position: widthPos }, 10000);
		const cWsSym = await clientC.request("workspace/symbol", { query: "UiOptions" }, 10000);
		for (const r of [cH2, cDef2, cWsSym]) {
			if (r.fatal) throw r.fatal;
			assert(!r.error, `11C post-reload ${r.method} failed: ${JSON.stringify(r.error)}`);
		}
		assert(hoverText(cH2.result).length > 0, "11C hover#2 empty after workspace.toml reload");
		const cDef2Uris = definitionUris(cDef2.result);
		assert(
			cDef2Uris.some((u) => u === symlinkOptionsUri),
			`11C post-reload expected symlinked definition URI ${symlinkOptionsUri}, got ${JSON.stringify(cDef2Uris)}`,
		);
		const cSymNames = (Array.isArray(cWsSym.result) ? cWsSym.result : []).map((s) => s.name);
		assert(
			cSymNames.includes("UiOptions"),
			`11C post-reload expected UiOptions in workspace/symbol, got ${JSON.stringify(cSymNames.slice(0, 10))}`,
		);

		const accC = clientC.auditAccounting(new Set([-32800, -32801, -32802]));
		assert(accC.errors.length === 0, `11C accounting errors: ${accC.errors.join("; ")}`);
		totalRequests += accC.sentCount;

		return {
			elapsedMs: Number((performance.now() - startAll).toFixed(1)),
			requests: totalRequests,
			details: {
				monorepoNoiseDirs: 1200,
				unconfiguredMonorepoHoverMs: { h1: aH1.elapsedMs, h2: aH2.elapsedMs, h3: aH3.elapsedMs, h4: aH4.elapsedMs },
				workspaceTomlDiscoveredUiOptions: symNames.includes("UiOptions"),
				workspaceTomlHoverMs: { h1: bH1.elapsedMs, h2: bH2.elapsedMs },
				symlinkRootHoverMs: { h1: cH1.elapsedMs, h2AfterWsReload: cH2.elapsedMs },
				symlinkDefinitionUris: { beforeReload: cDef1Uris, afterReload: cDef2Uris },
				symlinkReloadDiscoveredUiOptions: cSymNames.includes("UiOptions"),
			},
		};
	} finally {
		if (clientA) await clientA.shutdown();
		if (clientB) await clientB.shutdown();
		if (clientC) await clientC.shutdown();
		try {
			fs.rmSync(symlinkBase, { recursive: true, force: true });
		} catch {}
		try {
			fs.rmSync(monorepoDir, { recursive: true, force: true });
		} catch {}
	}
}

async function main() {
	const opts = parseArgs(process.argv.slice(2));
	let tempBuild = null;
	if (!opts.haxeonBin && !opts.hlModule) {
		const tmpHl = path.join(os.tmpdir(), `haxeon-torture-lsp-${process.pid}.hl`);
		tempBuild = compileTempLspModule(opts.hlBin, tmpHl, opts.verbose);
		opts.hlModule = tmpHl;
	}

	const sections = [
		["Section 1: VS Code Tab-Open Request Storm", runSection1],
		["Section 2: workspace/diagnostic Preemption + Hover Gauntlet", runSection2],
		["Section 3: $/cancelRequest Storm + Broken-Syntax Typing", runSection3],
		["Section 4: Multi-File Tab-Switch / Close / Reopen / WatchedFiles", runSection4],
		["Section 5: Wedged CheckSessions TCP Fallback", runSection5],
		["Section 6: Multi-Config / Loose-File Switching", runSection6],
		["Section 7: Real Live CompilerServer + Concurrent Overlays", runSection7],
		["Section 8: Disk Storm (git checkout) & haxeon.toml Live Reload", runSection8],
		["Section 9: 200-Edit + Multi-Feature Soak & RSS Memory Check", runSection9],
		["Section 10: CRLF + UTF-16 Emoji + Spaces in Paths + Broken Imports", runSection10],
		["Section 11: Monorepo Root, *.workspace.toml & Symlinked Root", runSection11],
	];

	let totalRequests = 0;
	let failures = 0;
	const overallStart = performance.now();

	try {
		for (const [name, fn] of sections) {
			console.log(`\n=== ${name} ===`);
			try {
				const res = await fn(opts);
				totalRequests += res.requests;
				console.log(`PASS (${res.elapsedMs} ms, ${res.requests} requests)`);
				console.log(JSON.stringify(res.details, null, 2));
			} catch (err) {
				failures++;
				console.error(`FAIL: ${err && err.message ? err.message : err}`);
			}
		}
	} finally {
		if (tempBuild) tempBuild.cleanup();
	}

	const totalMs = Number((performance.now() - overallStart).toFixed(1));
	console.log(`\n=== Torture Suite Summary: ${sections.length - failures}/${sections.length} passed, ${totalRequests} total requests, ${totalMs} ms ===`);
	if (failures > 0) process.exit(1);
}

main().catch((err) => {
	console.error(`torture-desktop-lsp failed: ${err && err.stack ? err.stack : err}`);
	process.exit(1);
});
