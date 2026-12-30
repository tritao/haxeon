#!/usr/bin/env node
/**
 * Randomized LSP Fuzzer & Differential Diagnostics Verifier for Haxeon (`LspMain`).
 *
 * Phase A — Real-Codebase Mutation Fuzzing:
 *   Loads real `.hx` files from `packages/ui/examples/playground/src`, `packages/ui/src`,
 *   `stdlib`, and `src/compiler` as unsaved LSP overlays (never modifying repo files on disk),
 *   applies deterministic PRNG-driven syntax/encoding/edit mutations, fires pipelined bursts
 *   of LSP requests, cancels half with `$/cancelRequest`, tests `didOpen`/`didClose`/
 *   `workspace/didChangeWatchedFiles`/temp `*.workspace.toml` switching, and restores clean text.
 *
 * Phase B — Differential Diagnostics Verifier:
 *   Runs 60+ single-file and multi-file Haxeon programs (including clean, syntax, type,
 *   null-safety, missing import, duplicate field, exhaustive switch, generic constraint,
 *   struct/enum/Result/interface, CRLF+emoji, and break->recover cases) through BOTH:
 *     1. Reference compiler: `bootstrap/compiler.hl --no-output`
 *     2. `LspMain` `textDocument/diagnostic` (filtering `source === "haxeon" && severity === 1`)
 *   and asserts exact error-presence parity plus clean recovery.
 *
 * Strict invariants on every single request:
 *   - 0 lost / hanging response IDs (100% response-ID accounting; 15s per-request timeout)
 *   - 0 `-32603` internal errors (only ok, -32800, -32801, -32802 allowed)
 *   - 0 unhandled process crashes / non-zero exits / stderr fatal panics
 *   - Clean shutdown and removal of all temporary directories
 *
 * Usage:
 *   node scripts/fuzz-lsp.mjs [--seed=1337] [--iterations=500] [--hl-module=PATH] [--verbose]
 */

import { spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { performance } from "node:perf_hooks";
import { fileURLToPath, pathToFileURL } from "node:url";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const HL_BIN = path.join(REPO_ROOT, "out", "sdk", "bin", "hl");
const BOOTSTRAP_COMPILER = path.join(REPO_ROOT, "bootstrap", "compiler.hl");
const REQUEST_TIMEOUT_MS = 15_000;
const ALLOWED_ERROR_CODES = new Set([-32800, -32801, -32802]);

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
		seed: 1337,
		iterations: 500,
		hlModule: null,
		stdlib: path.join(REPO_ROOT, "stdlib"),
		phase: "all",
		verbose: false,
	};
	for (let i = 0; i < argv.length; i++) {
		const arg = argv[i];
		if (arg === "--seed" && i + 1 < argv.length) {
			opts.seed = Number.parseInt(argv[++i], 10);
		} else if (arg.startsWith("--seed=")) {
			opts.seed = Number.parseInt(arg.slice("--seed=".length), 10);
		} else if (arg === "--iterations" && i + 1 < argv.length) {
			opts.iterations = Number.parseInt(argv[++i], 10);
		} else if (arg.startsWith("--iterations=")) {
			opts.iterations = Number.parseInt(arg.slice("--iterations=".length), 10);
		} else if (arg === "--hl-module" && i + 1 < argv.length) {
			opts.hlModule = path.resolve(argv[++i]);
		} else if (arg.startsWith("--hl-module=")) {
			opts.hlModule = path.resolve(arg.slice("--hl-module=".length));
		} else if (arg === "--stdlib" && i + 1 < argv.length) {
			opts.stdlib = path.resolve(argv[++i]);
		} else if (arg.startsWith("--stdlib=")) {
			opts.stdlib = path.resolve(arg.slice("--stdlib=".length));
		} else if (arg === "--phase" && i + 1 < argv.length) {
			opts.phase = argv[++i].toLowerCase();
		} else if (arg.startsWith("--phase=")) {
			opts.phase = arg.slice("--phase=".length).toLowerCase();
		} else if (arg === "--verbose" || arg === "-v") {
			opts.verbose = true;
		} else if (arg === "--help" || arg === "-h") {
			console.log(
				[
					"Usage: node scripts/fuzz-lsp.mjs [options]",
					"  --seed=N            Deterministic PRNG seed (default: 1337)",
					"  --iterations=N      Phase A randomized iterations (default: 500)",
					"  --hl-module=PATH    Prebuilt LspMain .hl module (else built via `./scripts/haxeon dev tool-path editor.lsp.LspMain`)",
					"  --stdlib=PATH       Stdlib directory (default: <repo>/stdlib)",
					"  --phase=all|a|b     Select phase(s) to run (default: all)",
					"  --verbose, -v       Verbose request/failure logging",
				].join("\n"),
			);
			process.exit(0);
		} else {
			throw new Error(`Unknown argument: ${arg}`);
		}
	}
	if (!Number.isFinite(opts.seed)) throw new Error("Invalid --seed value");
	if (!Number.isInteger(opts.iterations) || opts.iterations < 0) throw new Error("Invalid --iterations value");
	if (!["all", "a", "b"].includes(opts.phase)) throw new Error(`Invalid --phase: ${opts.phase}`);
	return opts;
}

/** Deterministic Mulberry32 PRNG. */
function makeRng(seed) {
	let state = seed >>> 0;
	const next = () => {
		state = (state + 0x6d2b79f5) >>> 0;
		let t = Math.imul(state ^ (state >>> 15), 1 | state);
		t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
		return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
	};
	return {
		float: next,
		int(min, maxInclusive) {
			if (maxInclusive <= min) return min;
			return min + Math.floor(next() * (maxInclusive - min + 1));
		},
		chance(p) {
			return next() < p;
		},
		pick(arr) {
			return arr[Math.floor(next() * arr.length)];
		},
		shuffle(arr) {
			const copy = arr.slice();
			for (let i = copy.length - 1; i > 0; i--) {
				const j = Math.floor(next() * (i + 1));
				[copy[i], copy[j]] = [copy[j], copy[i]];
			}
			return copy;
		},
	};
}

function resolveHlModule(explicitPath) {
	if (explicitPath) {
		if (!fs.existsSync(explicitPath)) {
			throw new Error(`Missing --hl-module file: ${explicitPath}`);
		}
		return explicitPath;
	}
	const haxeonScript = path.join(REPO_ROOT, "scripts", "haxeon");
	const res = spawnSync(haxeonScript, ["dev", "tool-path", "editor.lsp.LspMain"], {
		cwd: REPO_ROOT,
		encoding: "utf8",
	});
	if (res.status !== 0) {
		throw new Error(`Failed to resolve editor.lsp.LspMain via haxeon dev tool-path:\n${res.stderr}\n${res.stdout}`);
	}
	const built = res.stdout.trim().split(/\r?\n/).filter(Boolean).pop();
	if (!built || !fs.existsSync(built)) {
		throw new Error(`Invalid tool-path output: ${JSON.stringify(res.stdout)}`);
	}
	return built;
}

function encodeLspFrame(obj) {
	const body = Buffer.from(JSON.stringify(obj), "utf8");
	const header = Buffer.from(`Content-Length: ${body.length}\r\n\r\n`, "ascii");
	return Buffer.concat([header, body]);
}

function validateRanges(value, pathLabel, outIssues) {
	if (value === null || value === undefined || typeof value !== "object") return;
	if (Array.isArray(value)) {
		for (let i = 0; i < value.length && i < 64; i++) {
			validateRanges(value[i], `${pathLabel}[${i}]`, outIssues);
		}
		return;
	}
	if ("start" in value && "end" in value && value.start && value.end &&
		typeof value.start === "object" && typeof value.end === "object" &&
		"line" in value.start && "character" in value.start &&
		"line" in value.end && "character" in value.end) {
		const s = value.start;
		const e = value.end;
		if (!Number.isInteger(s.line) || !Number.isInteger(s.character) ||
			!Number.isInteger(e.line) || !Number.isInteger(e.character) ||
			s.line < 0 || s.character < 0 || e.line < 0 || e.character < 0 ||
			e.line < s.line || (e.line === s.line && e.character < s.character)) {
			outIssues.push(`invalid range at ${pathLabel}: ${JSON.stringify(value)}`);
		}
	}
	for (const [k, v] of Object.entries(value)) {
		if (v && typeof v === "object") {
			validateRanges(v, `${pathLabel}.${k}`, outIssues);
		}
	}
}

class LspClient {
	constructor(hlModule, stdlib, { verbose = false, label = "lsp", extraArgs = [] } = {}) {
		this.verbose = verbose;
		this.label = label;
		this.nextId = 1;
		this.pending = new Map();
		this.timedOutIds = new Set();
		this.buffer = Buffer.alloc(0);
		this.stderr = "";
		this.exited = false;
		this.exitCode = null;
		this.exitSignal = null;
		this.exitPromise = null;

		this.failures = [];
		this.serverLogErrors = [];
		this.invalidRanges = [];
		this.stats = {
			sent: 0,
			ok: 0,
			cancelled: 0,
			contentModified: 0,
			serverCancelled: 0,
			disallowedError: 0,
			timedOut: 0,
			notificationsSent: 0,
			cancelSent: 0,
			byMethod: new Map(),
		};

		const env = {
			...process.env,
			LD_LIBRARY_PATH: `${path.join(REPO_ROOT, "out")}${process.env.LD_LIBRARY_PATH ? ":" + process.env.LD_LIBRARY_PATH : ""}`,
		};
		const args = [hlModule, `--stdlib=${stdlib}`, ...extraArgs];
		this.proc = spawn(HL_BIN, args, {
			cwd: REPO_ROOT,
			env,
			stdio: ["pipe", "pipe", "pipe"],
		});

		this.proc.stdout.on("data", (chunk) => this._onData(chunk));
		this.proc.stderr.on("data", (chunk) => {
			const text = chunk.toString("utf8");
			this.stderr += text;
			if (this.stderr.length > 65536) this.stderr = this.stderr.slice(-65536);
		});
		this.proc.on("error", (err) => {
			this.failures.push(`[${this.label}] process error: ${err.message}`);
		});
		this.exitPromise = new Promise((resolve) => {
			this.proc.on("exit", (code, signal) => {
				this.exited = true;
				this.exitCode = code;
				this.exitSignal = signal;
				for (const [id, entry] of this.pending.entries()) {
					clearTimeout(entry.timer);
					this.stats.timedOut++;
					const msg = `[${this.label}] process exited (code=${code}, signal=${signal}) with pending id=${id} method=${entry.method}`;
					this.failures.push(msg);
					entry.resolve({ id, _lost: true, error: { code: -1, message: msg } });
				}
				this.pending.clear();
				resolve();
			});
		});
	}

	_onData(chunk) {
		this.buffer = Buffer.concat([this.buffer, chunk]);
		while (true) {
			const sep = this.buffer.indexOf("\r\n\r\n");
			if (sep < 0) break;
			const header = this.buffer.subarray(0, sep).toString("ascii");
			const match = /content-length:\s*(\d+)/i.exec(header);
			if (!match) {
				this.failures.push(`[${this.label}] malformed header without Content-Length: ${JSON.stringify(header)}`);
				this.buffer = this.buffer.subarray(sep + 4);
				continue;
			}
			const contentLength = Number.parseInt(match[1], 10);
			const totalLen = sep + 4 + contentLength;
			if (this.buffer.length < totalLen) break;
			const body = this.buffer.subarray(sep + 4, totalLen).toString("utf8");
			this.buffer = this.buffer.subarray(totalLen);
			let msg;
			try {
				msg = JSON.parse(body);
			} catch (err) {
				this.failures.push(`[${this.label}] invalid JSON from server: ${err.message}`);
				continue;
			}
			this._handleMessage(msg);
		}
	}

	_handleMessage(msg) {
		if (msg.id !== undefined && msg.id !== null && ("result" in msg || "error" in msg)) {
			const entry = this.pending.get(msg.id);
			if (!entry) {
				if (this.timedOutIds.has(msg.id)) {
					this.timedOutIds.delete(msg.id);
					return;
				}
				this.failures.push(`[${this.label}] unexpected/duplicate response for id=${msg.id}: ${JSON.stringify(msg).slice(0, 200)}`);
				return;
			}
			clearTimeout(entry.timer);
			this.pending.delete(msg.id);

			const ms = this.stats.byMethod.get(entry.method) ?? { sent: 0, ok: 0, err: 0 };
			if (msg.error) {
				const code = msg.error.code;
				ms.err++;
				if (code === -32800) {
					this.stats.cancelled++;
				} else if (code === -32801) {
					this.stats.contentModified++;
				} else if (code === -32802) {
					this.stats.serverCancelled++;
				} else {
					this.stats.disallowedError++;
					const detail = `[${this.label}] disallowed error ${code} on ${entry.method} (id=${msg.id}, uri=${entry.uri ?? "-"}): ${msg.error.message}`;
					this.failures.push(detail);
					console.error(detail);
				}
			} else {
				this.stats.ok++;
				ms.ok++;
				const rangeIssues = [];
				validateRanges(msg.result, entry.method, rangeIssues);
				if (rangeIssues.length > 0) {
					for (const issue of rangeIssues.slice(0, 5)) {
						this.invalidRanges.push(`[${this.label}] ${issue} (uri=${entry.uri ?? "-"})`);
					}
				}
			}
			this.stats.byMethod.set(entry.method, ms);
			if (this.verbose) {
				const dt = (performance.now() - entry.sentAt).toFixed(0);
				if (msg.error && ALLOWED_ERROR_CODES.has(msg.error.code)) {
					console.log(`[${this.label}] <- id=${msg.id} ${entry.method} err=${msg.error.code} (${dt}ms)`);
				} else if (!msg.error) {
					console.log(`[${this.label}] <- id=${msg.id} ${entry.method} ok (${dt}ms)`);
				}
			}
			entry.resolve(msg);
			return;
		}
		if (msg.method === "window/logMessage" && msg.params?.type === 1) {
			const text = String(msg.params.message ?? "");
			this.serverLogErrors.push(text);
			if (/internal error/i.test(text)) {
				this.failures.push(`[${this.label}] server logged internal error: ${text}`);
			}
		} else if (msg.id !== undefined && msg.method) {
			// Server-to-client request (e.g. client/registerCapability, workspace/semanticTokens/refresh).
			this._write({ jsonrpc: "2.0", id: msg.id, result: null });
		}
	}

	_write(obj) {
		if (this.exited || !this.proc.stdin.writable) return false;
		try {
			this.proc.stdin.write(encodeLspFrame(obj));
			return true;
		} catch (err) {
			this.failures.push(`[${this.label}] stdin write failed: ${err.message}`);
			return false;
		}
	}

	notify(method, params) {
		this.stats.notificationsSent++;
		this._write({ jsonrpc: "2.0", method, params });
	}

	cancel(id) {
		this.stats.cancelSent++;
		this._write({ jsonrpc: "2.0", method: "$/cancelRequest", params: { id } });
	}

	request(method, params, { uri = null, timeoutMs = REQUEST_TIMEOUT_MS, meta = null } = {}) {
		const id = this.nextId++;
		this.stats.sent++;
		const ms = this.stats.byMethod.get(method) ?? { sent: 0, ok: 0, err: 0 };
		ms.sent++;
		this.stats.byMethod.set(method, ms);

		return {
			id,
			promise: new Promise((resolve) => {
				const timer = setTimeout(() => {
					if (!this.pending.has(id)) return;
					this.pending.delete(id);
					this.timedOutIds.add(id);
					this.stats.timedOut++;
					const msg = `[${this.label}] TIMEOUT (${timeoutMs}ms) id=${id} method=${method} uri=${uri ?? "-"} meta=${meta ?? "-"}`;
					this.failures.push(msg);
					console.error(msg);
					resolve({ id, _timeout: true, error: { code: -32001, message: msg } });
				}, timeoutMs);
				this.pending.set(id, { method, uri, sentAt: performance.now(), timer, resolve });
				if (this.verbose) console.log(`[${this.label}] -> id=${id} ${method} ${uri ? path.basename(uri) : ""}`);
				if (!this._write({ jsonrpc: "2.0", id, method, params })) {
					clearTimeout(timer);
					this.pending.delete(id);
					this.stats.timedOut++;
					const msg = `[${this.label}] failed to write request id=${id} method=${method}`;
					this.failures.push(msg);
					resolve({ id, _lost: true, error: { code: -1, message: msg } });
				}
			}),
		};
	}

	async shutdown() {
		if (!this.exited) {
			const sd = this.request("shutdown", null, { timeoutMs: REQUEST_TIMEOUT_MS });
			await sd.promise;
			this.notify("exit", null);
			const killTimer = setTimeout(() => {
				if (!this.exited) {
					this.failures.push(`[${this.label}] did not exit within 5s after exit notification; killing`);
					this.proc.kill("SIGKILL");
				}
			}, 5000);
			await this.exitPromise;
			clearTimeout(killTimer);
		}
		if (this.pending.size > 0) {
			this.failures.push(`[${this.label}] ${this.pending.size} pending request(s) leaked at shutdown`);
		}
		if (this.exitCode !== 0 || this.exitSignal !== null) {
			this.failures.push(`[${this.label}] abnormal exit code=${this.exitCode} signal=${this.exitSignal}`);
		}
		for (const pattern of STDERR_CRASH_PATTERNS) {
			if (pattern.test(this.stderr)) {
				this.failures.push(`[${this.label}] stderr matched crash pattern ${pattern}: ${this.stderr.slice(-600)}`);
				break;
			}
		}
	}
}

function collectHxFiles(dir, maxFiles = 200) {
	const results = [];
	const walk = (d) => {
		if (results.length >= maxFiles || !fs.existsSync(d)) return;
		const entries = fs.readdirSync(d, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name));
		for (const entry of entries) {
			if (results.length >= maxFiles) return;
			const full = path.join(d, entry.name);
			if (entry.isDirectory()) {
				if (entry.name === "build" || entry.name === "node_modules" || entry.name === ".git") continue;
				walk(full);
			} else if (entry.name.endsWith(".hx")) {
				results.push(full);
			}
		}
	};
	walk(dir);
	return results;
}

function lineOffsets(text) {
	const starts = [0];
	for (let i = 0; i < text.length; i++) {
		const ch = text.charCodeAt(i);
		if (ch === 13) {
			if (i + 1 < text.length && text.charCodeAt(i + 1) === 10) i++;
			starts.push(i + 1);
		} else if (ch === 10) {
			starts.push(i + 1);
		}
	}
	return starts;
}

function splitLinesKeepEol(text) {
	const lines = [];
	let start = 0;
	for (let i = 0; i < text.length; i++) {
		const ch = text.charCodeAt(i);
		if (ch === 13) {
			if (i + 1 < text.length && text.charCodeAt(i + 1) === 10) i++;
			lines.push(text.slice(start, i + 1));
			start = i + 1;
		} else if (ch === 10) {
			lines.push(text.slice(start, i + 1));
			start = i + 1;
		}
	}
	lines.push(text.slice(start));
	return lines;
}

function lineCountOf(text) {
	return lineOffsets(text).length;
}

function lineLengthUtf16(text, line) {
	const starts = lineOffsets(text);
	if (line < 0 || line >= starts.length) return 0;
	const start = starts[line];
	let end = line + 1 < starts.length ? starts[line + 1] : text.length;
	while (end > start) {
		const c = text.charCodeAt(end - 1);
		if (c === 10 || c === 13) end--;
		else break;
	}
	return end - start;
}

function offsetToPos(text, offset) {
	const clamped = Math.max(0, Math.min(offset, text.length));
	const starts = lineOffsets(text);
	let lo = 0;
	let hi = starts.length - 1;
	while (lo < hi) {
		const mid = (lo + hi + 1) >> 1;
		if (starts[mid] <= clamped) lo = mid;
		else hi = mid - 1;
	}
	return { line: lo, character: clamped - starts[lo] };
}

function randomPos(text, rng) {
	const starts = lineOffsets(text);
	if (starts.length === 0) return { line: 0, character: 0 };
	const line = rng.int(0, starts.length - 1);
	const len = lineLengthUtf16(text, line);
	let char = len === 0 ? 0 : rng.int(0, len);
	// Never split a UTF-16 surrogate pair (invalid LSP position).
	if (char > 0 && char < len) {
		const start = starts[line];
		const code = text.charCodeAt(start + char);
		const prev = text.charCodeAt(start + char - 1);
		if (code >= 0xdc00 && code <= 0xdfff && prev >= 0xd800 && prev <= 0xdbff) {
			char--;
		}
	}
	return { line, character: char };
}

function applyRangeEdit(text, range, replacement) {
	const starts = lineOffsets(text);
	const posToOffset = (pos) => {
		const line = Math.max(0, Math.min(pos.line, starts.length - 1));
		return Math.min(text.length, starts[line] + Math.max(0, pos.character));
	};
	const s = posToOffset(range.start);
	const e = Math.max(s, posToOffset(range.end));
	return text.slice(0, s) + replacement + text.slice(e);
}

const TRUNCATION_TRIGGERS = [".", "(", "<", ":", "=", "?", "->", "=>", "'${"];
const UNBALANCED_TOKENS = ["{", "}", "(", ")", "[", "]", "\"", "'", "/*", "*/", "'${", "((("];
const UNICODE_SAMPLES = ["🚀", "🔥", "🎉", "🦀", "🧪", "👨‍👩‍👧‍👦", "café", "naïve", "über", "αβγ", "日本語"];
const BROKEN_IMPORTS = [
	"import Foo.Bar.DoesNotExist;\n",
	"import ;\n",
	"import std.missing.Thing as ;\n",
	"import ...;\n",
	"using Broken.Ext;\n",
];
const BROKEN_ANNOTS = [
	": Int<",
	": ?->",
	": { a: }",
	": Array<Map<String>>",
	": Null<>",
	": Result<Int,>",
	": (Int, ) ->",
];
const KEYWORD_SPLICES = [
	"try ", "switch ", "case ", "struct ", "enum ", "final ", "?. ", "?? ", "=> ", "->", "defer ", "scoped var ", "catch ",
];

function mutateText(text, rng) {
	const lines = splitLinesKeepEol(text);
	if (lines.length === 0) lines.push("");
	const kind = rng.int(0, 9);
	const lineIdx = rng.int(0, lines.length - 1);
	const raw = lines[lineIdx];
	const eol = raw.endsWith("\r\n") ? "\r\n" : raw.endsWith("\n") ? "\n" : raw.endsWith("\r") ? "\r" : "";
	const body = raw.slice(0, raw.length - eol.length);

	switch (kind) {
		case 0: {
			// Mid-identifier / mid-expression truncation after a trigger token.
			const trig = rng.pick(TRUNCATION_TRIGGERS);
			const cut = body.length === 0 ? 0 : rng.int(0, body.length);
			lines[lineIdx] = body.slice(0, cut) + trig + eol;
			return { text: lines.join(""), label: `trunc(${trig})` };
		}
		case 1: {
			// Unbalanced delimiter / quote / comment.
			const tok = rng.pick(UNBALANCED_TOKENS);
			const at = body.length === 0 ? 0 : rng.int(0, body.length);
			lines[lineIdx] = body.slice(0, at) + tok + body.slice(at) + eol;
			return { text: lines.join(""), label: `unbalanced(${tok})` };
		}
		case 2: {
			// UTF-16 astral emoji + accented UTF-8 + CRLF injection.
			const uni = rng.pick(UNICODE_SAMPLES);
			const at = body.length === 0 ? 0 : rng.int(0, body.length);
			const crlf = rng.chance(0.5) ? "\r\n" : eol;
			const mode = rng.int(0, 2);
			const insert = mode === 0 ? `/* ${uni} */` : mode === 1 ? `"${uni}"` : uni;
			lines[lineIdx] = body.slice(0, at) + insert + body.slice(at) + crlf;
			return { text: lines.join(""), label: `unicode(${uni})` };
		}
		case 3: {
			// Token deletion inside line.
			const tokens = body.split(/(\s+|[.,;(){}[\]:<>]+)/).filter((t) => t.length > 0);
			if (tokens.length > 0) {
				tokens.splice(rng.int(0, tokens.length - 1), rng.int(1, Math.min(3, tokens.length)));
			}
			lines[lineIdx] = tokens.join("") + eol;
			return { text: lines.join(""), label: "token-delete" };
		}
		case 4: {
			// Line duplication or swap.
			if (rng.chance(0.5) && lines.length > 1) {
				const other = rng.int(0, lines.length - 1);
				[lines[lineIdx], lines[other]] = [lines[other], lines[lineIdx]];
				return { text: lines.join(""), label: "line-swap" };
			}
			lines.splice(lineIdx, 0, raw);
			return { text: lines.join(""), label: "line-dup" };
		}
		case 5: {
			// Broken import injection near top.
			const imp = rng.pick(BROKEN_IMPORTS);
			const top = Math.min(lines.length, rng.int(0, 5));
			lines.splice(top, 0, imp);
			return { text: lines.join(""), label: "broken-import" };
		}
		case 6: {
			// Broken type annotation splice.
			const ann = rng.pick(BROKEN_ANNOTS);
			const at = body.length === 0 ? 0 : rng.int(0, body.length);
			lines[lineIdx] = body.slice(0, at) + ann + body.slice(at) + eol;
			return { text: lines.join(""), label: `broken-annot(${ann})` };
		}
		case 7: {
			// Keyword/operator splice.
			const kw = rng.pick(KEYWORD_SPLICES);
			const at = body.length === 0 ? 0 : rng.int(0, body.length);
			lines[lineIdx] = body.slice(0, at) + kw + body.slice(at) + eol;
			return { text: lines.join(""), label: `splice(${kw.trim()})` };
		}
		case 8: {
			// Convert several lines to CRLF and inject emoji comments or delete a slice.
			if (rng.chance(0.35)) {
				const s = rng.int(0, lines.length - 1);
				const count = Math.min(rng.int(1, 6), lines.length - s);
				lines.splice(s, count);
				return { text: lines.join(""), label: `delete-lines(${count})` };
			}
			const crlfText = text.replace(/\r?\n/g, "\r\n");
			return { text: crlfText, label: "to-crlf" };
		}
		default: {
			// Extreme edge case inputs (occasionally), else cut file tail.
			if (rng.chance(0.25)) {
				const extremes = [
					"",
					".",
					"(",
					"{",
					"/* unclosed 🚀",
					"'${a + ${b}",
					"((((((((((()))))))))))",
					"class A { function f(x:Array<Map<String, Null<Int>>>):Void { x.?.??",
					"enum E { A(x:Int); B; } function m(e:E) switch e { case A(🚀",
				];
				return { text: rng.pick(extremes), label: "extreme" };
			}
			const cut = rng.int(0, Math.max(0, text.length - 1));
			return { text: text.slice(0, cut), label: "tail-cut" };
		}
	}
}

function buildRandomRequest(client, doc, rng) {
	const pos = randomPos(doc.text, rng);
	const endPos = randomPos(doc.text, rng);
	const range = (pos.line < endPos.line || (pos.line === endPos.line && pos.character <= endPos.character))
		? { start: pos, end: endPos }
		: { start: endPos, end: pos };
	const td = { uri: doc.uri };
	const methods = [
		"textDocument/hover",
		"textDocument/completion",
		"textDocument/definition",
		"textDocument/typeDefinition",
		"textDocument/references",
		"textDocument/inlayHint",
		"textDocument/codeAction",
		"textDocument/prepareRename",
		"textDocument/foldingRange",
		"textDocument/semanticTokens/full",
		"textDocument/semanticTokens/full/delta",
		"textDocument/documentSymbol",
		"textDocument/signatureHelp",
		"textDocument/documentHighlight",
		"textDocument/selectionRange",
		"textDocument/codeLens",
		"textDocument/diagnostic",
		"textDocument/formatting",
		"textDocument/implementation",
		"textDocument/documentLink",
		"textDocument/prepareCallHierarchy",
		"textDocument/prepareTypeHierarchy",
		"workspace/symbol",
	];
	const method = rng.pick(methods);
	switch (method) {
		case "textDocument/hover":
		case "textDocument/definition":
		case "textDocument/typeDefinition":
		case "textDocument/implementation":
		case "textDocument/prepareRename":
		case "textDocument/documentHighlight":
		case "textDocument/prepareCallHierarchy":
		case "textDocument/prepareTypeHierarchy":
			return { method, params: { textDocument: td, position: pos } };
		case "textDocument/completion":
			return {
				method,
				params: {
					textDocument: td,
					position: pos,
					context: rng.chance(0.5) ? { triggerKind: 2, triggerCharacter: "." } : { triggerKind: 1 },
				},
			};
		case "textDocument/signatureHelp":
			return {
				method,
				params: {
					textDocument: td,
					position: pos,
					context: { triggerKind: 2, triggerCharacter: "(", isRetrigger: rng.chance(0.3) },
				},
			};
		case "textDocument/references":
			return {
				method,
				params: {
					textDocument: td,
					position: pos,
					context: { includeDeclaration: rng.chance(0.5) },
				},
			};
		case "textDocument/inlayHint":
			return { method, params: { textDocument: td, range } };
		case "textDocument/codeAction":
			return { method, params: { textDocument: td, range, context: { diagnostics: [] } } };
		case "textDocument/foldingRange":
		case "textDocument/documentSymbol":
		case "textDocument/codeLens":
		case "textDocument/documentLink":
		case "textDocument/semanticTokens/full":
			return { method, params: { textDocument: td } };
		case "textDocument/semanticTokens/full/delta":
			return {
				method,
				params: {
					textDocument: td,
					previousResultId: doc.lastSemanticResultId ?? "missing-result-id",
				},
			};
		case "textDocument/selectionRange":
			return { method, params: { textDocument: td, positions: [pos, endPos] } };
		case "textDocument/diagnostic":
			return {
				method,
				params: {
					textDocument: td,
					previousResultId: rng.chance(0.3) ? (doc.lastDiagResultId ?? undefined) : undefined,
				},
			};
		case "textDocument/formatting":
			return { method, params: { textDocument: td, options: { tabSize: 4, insertSpaces: false } } };
		case "workspace/symbol":
			return { method, params: { query: rng.pick(["", "Main", "a", "get", "🚀", "State"]) } };
		default:
			return { method: "textDocument/hover", params: { textDocument: td, position: pos } };
	}
}

function buildPhaseACorpus(rng) {
	const load = (files) => files.map((filePath) => ({
		filePath,
		uri: pathToFileURL(filePath).href,
		cleanText: fs.readFileSync(filePath, "utf8"),
	}));
	const playgroundFiles = load(collectHxFiles(path.join(REPO_ROOT, "packages/ui/examples/playground/src"), 40));
	const uiFiles = load(rng.shuffle(collectHxFiles(path.join(REPO_ROOT, "packages/ui/src"), 250)).slice(0, 12));
	const stdlibFiles = load(rng.shuffle(collectHxFiles(path.join(REPO_ROOT, "stdlib"), 250)).slice(0, 12));
	const compilerFiles = load(rng.shuffle(collectHxFiles(path.join(REPO_ROOT, "src/compiler"), 400)).slice(0, 12));
	return [
		{ name: "playground", rootDir: path.join(REPO_ROOT, "packages/ui/examples/playground"), weight: 0.40, files: playgroundFiles },
		{ name: "ui", rootDir: path.join(REPO_ROOT, "packages/ui"), weight: 0.25, files: uiFiles },
		{ name: "stdlib", rootDir: REPO_ROOT, weight: 0.20, files: stdlibFiles },
		{ name: "compiler", rootDir: REPO_ROOT, weight: 0.15, files: compilerFiles },
	].filter((g) => g.files.length > 0);
}

function allocateCohortCounts(cohorts, total) {
	if (total === 0 || cohorts.length === 0) return cohorts.map(() => 0);
	const counts = cohorts.map((c) => Math.floor(total * c.weight));
	let rem = total - counts.reduce((a, b) => a + b, 0);
	for (let i = 0; rem > 0; i = (i + 1) % counts.length, rem--) counts[i]++;
	return counts;
}

async function runPhaseA(hlModule, opts, rng) {
	const start = performance.now();
	const cohorts = buildPhaseACorpus(rng);
	const allFiles = cohorts.flatMap((c) => c.files);
	const counts = allocateCohortCounts(cohorts, opts.iterations);
	console.log(`[phase-a] seed=${opts.seed} iterations=${opts.iterations} corpus=${allFiles.length} real files across ${cohorts.length} warm cohorts (${cohorts.map((c, i) => `${c.name}=${counts[i]}`).join(", ")})`);

	const totalStats = {
		sent: 0, ok: 0, cancelled: 0, contentModified: 0, serverCancelled: 0,
		disallowedError: 0, timedOut: 0, notificationsSent: 0, cancelSent: 0,
	};
	const allFailures = [];
	const allBadRanges = [];
	let globalIter = 0;

	const mergeClient = (c) => {
		for (const k of Object.keys(totalStats)) totalStats[k] += c.stats[k];
		allFailures.push(...c.failures);
		allBadRanges.push(...c.invalidRanges);
	};

	for (let ci = 0; ci < cohorts.length; ci++) {
		const cohort = cohorts[ci];
		const cohortIters = counts[ci];
		if (cohortIters <= 0) continue;

		const client = new LspClient(hlModule, opts.stdlib, {
			verbose: opts.verbose,
			label: `phase-a:s${opts.seed}:${cohort.name}`,
			extraArgs: ["--no-server"],
		});
		const openDocs = new Map();

		try {
			const initReq = client.request("initialize", {
				processId: process.pid,
				rootUri: pathToFileURL(cohort.rootDir).href,
				capabilities: {
					textDocument: {
						diagnostic: { dynamicRegistration: false },
						semanticTokens: { requests: { full: { delta: true } } },
					},
				},
				workspaceFolders: [{ uri: pathToFileURL(cohort.rootDir).href, name: cohort.name }],
			});
			await initReq.promise;
			client.notify("initialized", {});

			const ensureOpen = (entry) => {
				let doc = openDocs.get(entry.uri);
				if (!doc) {
					doc = {
						...entry,
						text: entry.cleanText,
						version: 1,
						lastSemanticResultId: null,
						lastDiagResultId: null,
					};
					openDocs.set(entry.uri, doc);
					client.notify("textDocument/didOpen", {
						textDocument: {
							uri: doc.uri,
							languageId: "haxe",
							version: doc.version,
							text: doc.text,
						},
					});
				}
				return doc;
			};

			const closeDoc = (doc) => {
				if (!openDocs.has(doc.uri)) return;
				openDocs.delete(doc.uri);
				client.notify("textDocument/didClose", { textDocument: { uri: doc.uri } });
			};

			// One-time cold warmup for this project cohort (e.g., src/compiler cold-loads 1,425 files).
			const seedDoc = ensureOpen(cohort.files[0]);
			await client.request(
				"textDocument/diagnostic",
				{ textDocument: { uri: seedDoc.uri } },
				{ uri: seedDoc.uri, timeoutMs: 45_000, meta: "warmup" },
			).promise;

			for (let localIter = 0; localIter < cohortIters; localIter++, globalIter++) {
				// Occasionally churn open/close/watchedFiles.
				if (rng.chance(0.1) && openDocs.size > 2) {
					closeDoc(rng.pick(Array.from(openDocs.values())));
				}
				if (rng.chance(0.06)) {
					const entry = rng.pick(cohort.files);
					client.notify("workspace/didChangeWatchedFiles", {
						changes: [{ uri: entry.uri, type: rng.pick([1, 2, 3]) }],
					});
				}

				const entry = rng.pick(cohort.files);
				const doc = ensureOpen(entry);

				// Keep open doc count bounded so background diagnostics stay crisp and realistic.
				if (openDocs.size > 4) {
					const candidates = Array.from(openDocs.values()).filter((d) => d.uri !== doc.uri);
					closeDoc(rng.pick(candidates));
				}

				// Decide whether to restore clean text or mutate.
				if (doc.text !== doc.cleanText && rng.chance(0.32)) {
					doc.version++;
					doc.text = doc.cleanText;
					client.notify("textDocument/didChange", {
						textDocument: { uri: doc.uri, version: doc.version },
						contentChanges: [{ text: doc.text }],
					});
				} else {
					const mutations = rng.chance(0.35) ? 2 : 1;
					for (let m = 0; m < mutations; m++) {
						doc.version++;
						const useIncremental = rng.chance(0.35) && doc.text.length > 4 && lineCountOf(doc.text) > 1;
						if (useIncremental) {
							const p1 = randomPos(doc.text, rng);
							const p2 = randomPos(doc.text, rng);
							const range = (p1.line < p2.line || (p1.line === p2.line && p1.character <= p2.character))
								? { start: p1, end: p2 }
								: { start: p2, end: p1 };
							const ins = rng.pick(["🚀", ".", "var x:Int = ", "/* café */", "\r\n", "{", "=> ", ""]);
							doc.text = applyRangeEdit(doc.text, range, ins);
							client.notify("textDocument/didChange", {
								textDocument: { uri: doc.uri, version: doc.version },
								contentChanges: [{ range, text: ins }],
							});
						} else {
							const mutated = mutateText(doc.text, rng);
							doc.text = mutated.text;
							client.notify("textDocument/didChange", {
								textDocument: { uri: doc.uri, version: doc.version },
								contentChanges: [{ text: doc.text }],
							});
						}
					}
				}

				// Fire a burst of 2-4 pipelined requests; cancel roughly half.
				const burstCount = rng.int(2, 4);
				const inflight = [];
				for (let b = 0; b < burstCount; b++) {
					const spec = buildRandomRequest(client, doc, rng);
					const req = client.request(spec.method, spec.params, {
						uri: doc.uri,
						meta: `iter=${globalIter}`,
					});
					inflight.push({ ...req, method: spec.method });
				}
				for (const req of inflight) {
					if (rng.chance(0.5)) {
						client.cancel(req.id);
					}
				}
				const responses = await Promise.all(inflight.map((r) => r.promise));
				for (let i = 0; i < responses.length; i++) {
					const res = responses[i];
					const method = inflight[i].method;
					if (!res || res.error || !res.result) continue;
					if (method === "textDocument/semanticTokens/full" && typeof res.result.resultId === "string") {
						doc.lastSemanticResultId = res.result.resultId;
					} else if (method === "textDocument/semanticTokens/full/delta" && typeof res.result.resultId === "string") {
						doc.lastSemanticResultId = res.result.resultId;
					} else if (method === "textDocument/diagnostic" && typeof res.result.resultId === "string") {
						doc.lastDiagResultId = res.result.resultId;
					}
				}

				// Restore clean text periodically so parser/typer sees recovery transitions.
				const restorePeriod = cohort.name === "compiler" ? 4 : 20;
				if (localIter % restorePeriod === restorePeriod - 1 && doc.text !== doc.cleanText) {
					doc.version++;
					doc.text = doc.cleanText;
					client.notify("textDocument/didChange", {
						textDocument: { uri: doc.uri, version: doc.version },
						contentChanges: [{ text: doc.text }],
					});
					// Wait for recovery on the 908-module compiler cohort so the next mutation
					// doesn't pile a second full rebuild on top of an in-flight restore.
					if (cohort.name === "compiler") {
						await client.request(
							"textDocument/diagnostic",
							{ textDocument: { uri: doc.uri } },
							{ uri: doc.uri, meta: `recover=${globalIter}` },
						).promise;
					}
				}

				if ((localIter + 1) % 50 === 0 || localIter + 1 === cohortIters) {
					const elapsed = ((performance.now() - start) / 1000).toFixed(1);
					console.log(`[phase-a] ${cohort.name} ${localIter + 1}/${cohortIters} (total ${globalIter + 1}/${opts.iterations}, ${elapsed}s) sent=${client.stats.sent} ok=${client.stats.ok} cancel=${client.stats.cancelled} -32801=${client.stats.contentModified} failures=${client.failures.length} badRanges=${client.invalidRanges.length}`);
				}
			}

			for (const doc of Array.from(openDocs.values())) closeDoc(doc);
			await client.shutdown();
		} finally {
			mergeClient(client);
		}
	}

	// Sub-sequence: temp *.workspace.toml multi-project switching.
	const wsRoot = fs.mkdtempSync(path.join(os.tmpdir(), "haxeon-fuzz-ws-"));
	const wsClient = new LspClient(hlModule, opts.stdlib, {
		verbose: opts.verbose,
		label: `phase-a:s${opts.seed}:ws`,
		extraArgs: ["--no-server"],
	});
	try {
		const projA = path.join(wsRoot, "projA");
		const projB = path.join(wsRoot, "projB");
		fs.mkdirSync(path.join(projA, "src"), { recursive: true });
		fs.mkdirSync(path.join(projB, "src"), { recursive: true });
		fs.writeFileSync(path.join(wsRoot, "fuzz.workspace.toml"), 'version = 1\nmembers = ["projA", "projB"]\n');
		fs.writeFileSync(path.join(projA, "haxeon.toml"), 'version = 1\nentry = "Main"\nsourceRoots = ["src"]\nnullSafety = "strict"\n');
		fs.writeFileSync(path.join(projB, "haxeon.toml"), 'version = 1\nentry = "Main"\nsourceRoots = ["src"]\nnullSafety = "strict"\n');
		const mainA = path.join(projA, "src", "Main.hx");
		const mainB = path.join(projB, "src", "Main.hx");
		const helperB = path.join(projB, "src", "Helper.hx");
		const codeA = "function greet(name:String):String return 'hi $name';\nfunction main():Void { println(greet('A')); }\n";
		const codeHelperB = "function add(a:Int, b:Int):Int return a + b;\n";
		const codeB = "import Helper;\nfunction main():Void { println(Helper.add(2, 3)); }\n";
		fs.writeFileSync(mainA, codeA);
		fs.writeFileSync(helperB, codeHelperB);
		fs.writeFileSync(mainB, codeB);

		const uriA = pathToFileURL(mainA).href;
		const uriB = pathToFileURL(mainB).href;
		const uriHB = pathToFileURL(helperB).href;
		await wsClient.request("initialize", {
			processId: process.pid,
			rootUri: pathToFileURL(wsRoot).href,
			capabilities: { textDocument: { diagnostic: { dynamicRegistration: false } } },
			workspaceFolders: [{ uri: pathToFileURL(wsRoot).href, name: "fuzz-ws" }],
		}).promise;
		wsClient.notify("initialized", {});
		wsClient.notify("textDocument/didOpen", { textDocument: { uri: uriA, languageId: "haxe", version: 1, text: codeA } });
		wsClient.notify("textDocument/didOpen", { textDocument: { uri: uriHB, languageId: "haxe", version: 1, text: codeHelperB } });
		wsClient.notify("textDocument/didOpen", { textDocument: { uri: uriB, languageId: "haxe", version: 1, text: codeB } });
		await Promise.all([
			wsClient.request("textDocument/diagnostic", { textDocument: { uri: uriA } }, { uri: uriA }).promise,
			wsClient.request("textDocument/hover", { textDocument: { uri: uriB }, position: { line: 1, character: 36 } }, { uri: uriB }).promise,
			wsClient.request("textDocument/diagnostic", { textDocument: { uri: uriB } }, { uri: uriB }).promise,
		]);
		const brokenHelper = "function add(a:Int, b:Int):String return a + b;\n";
		fs.writeFileSync(helperB, brokenHelper);
		wsClient.notify("workspace/didChangeWatchedFiles", { changes: [{ uri: uriHB, type: 2 }] });
		wsClient.notify("textDocument/didChange", {
			textDocument: { uri: uriHB, version: 2 },
			contentChanges: [{ text: brokenHelper }],
		});
		await wsClient.request("textDocument/diagnostic", { textDocument: { uri: uriB } }, { uri: uriB }).promise;
		wsClient.notify("textDocument/didClose", { textDocument: { uri: uriA } });
		wsClient.notify("textDocument/didClose", { textDocument: { uri: uriB } });
		wsClient.notify("textDocument/didClose", { textDocument: { uri: uriHB } });
		await wsClient.shutdown();
	} finally {
		mergeClient(wsClient);
		try { fs.rmSync(wsRoot, { recursive: true, force: true }); } catch {}
	}

	const ms = (performance.now() - start).toFixed(0);
	console.log(
		`[phase-a] done in ${ms}ms | sent=${totalStats.sent} ok=${totalStats.ok} ` +
		`cancel=${totalStats.cancelled} -32801=${totalStats.contentModified} -32802=${totalStats.serverCancelled} ` +
		`disallowed=${totalStats.disallowedError} timeout=${totalStats.timedOut} ` +
		`badRanges=${allBadRanges.length} failures=${allFailures.length}`,
	);
	if (allBadRanges.length > 0) {
		for (const r of allBadRanges.slice(0, 10)) console.error(`  [range] ${r}`);
	}
	if (allFailures.length > 0) {
		for (const f of allFailures.slice(0, 20)) console.error(`  [fail] ${f}`);
	}
	return {
		ok: allFailures.length === 0 && allBadRanges.length === 0,
		stats: totalStats,
		failures: allFailures,
		invalidRanges: allBadRanges,
	};
}

function buildDifferentialCases() {
	return [
		// --- Clean single-file cases ---
		{
			name: "clean-basic",
			files: { "Main.hx": "function main():Void { final x = 40 + 2; println(x); }\n" },
		},
		{
			name: "clean-struct-equatable-hashable",
			files: {
				"Main.hx": [
					"struct Point implements Hashable { public final x:Int; public final y:Int; }",
					"function main():Void {",
					"\tfinal p = new Point(1, 2);",
					"\tfinal q = p.with(y: 3);",
					"\tfinal m:Map<Point, String> = [p => 'a'];",
					"\tprintln(m.get(q) ?? 'none');",
					"}",
					"",
				].join("\n"),
			},
		},
		{
			name: "clean-enum-exhaustive-switch",
			files: {
				"Main.hx": [
					"enum Shape { Circle(r:Float); Rect(w:Float, h:Float); }",
					"function area(s:Shape):Float return switch s {",
					"\tcase Circle(r): 3.14 * r * r;",
					"\tcase Rect(w, h): w * h;",
					"};",
					"function main():Void { println(area(Circle(2.0))); }",
					"",
				].join("\n"),
			},
		},
		{
			name: "clean-raw-enum",
			files: {
				"Main.hx": [
					"enum Color:Int { Red = 1; Green; Blue; }",
					"function name(c:Color):String return switch c {",
					"\tcase Red: 'r'; case Green: 'g'; case Blue: 'b';",
					"};",
					"function main():Void { println(name(Color.Green)); }",
					"",
				].join("\n"),
			},
		},
		{
			name: "clean-result-try",
			files: {
				"Main.hx": [
					"function parseNum(s:String):Result<Int, String> {",
					"\treturn s == 'ok' ? Ok(7) : Err('bad');",
					"}",
					"function doubled(s:String):Result<Int, String> {",
					"\tfinal n = try parseNum(s);",
					"\treturn Ok(n * 2);",
					"}",
					"function main():Void { switch doubled('ok') { case Ok(v): println(v); case Err(e): println(e); } }",
					"",
				].join("\n"),
			},
		},
		{
			name: "clean-interface-default",
			files: {
				"Main.hx": [
					"interface Greeter {",
					"\tfunction name():String;",
					"\tfunction greet():String return 'Hello, ' + name();",
					"}",
					"class Person implements Greeter {",
					"\tpublic function new() {}",
					"\tpublic function name():String return 'Ada';",
					"}",
					"function main():Void { println(new Person().greet()); }",
					"",
				].join("\n"),
			},
		},
		{
			name: "clean-generics",
			files: {
				"Main.hx": [
					"function first<T>(items:Array<T>):Null<T> return items.length > 0 ? items[0] : null;",
					"function main():Void { println(first(['a', 'b']) ?? 'empty'); }",
					"",
				].join("\n"),
			},
		},
		{
			name: "clean-null-narrowing",
			files: {
				"Main.hx": [
					"function len(s:Null<String>):Int {",
					"\tif (s == null) return 0;",
					"\treturn s.length;",
					"}",
					"function main():Void { println(len('hi')); }",
					"",
				].join("\n"),
			},
		},
		{
			name: "clean-crlf-emoji",
			files: {
				"Main.hx": "/* 🚀 café 日本語 */\r\nfunction main():Void {\r\n\tfinal msg = 'hello 🔥 naïve';\r\n\tprintln(msg);\r\n}\r\n",
			},
		},
		{
			name: "clean-string-interpolation",
			files: {
				"Main.hx": "function main():Void { final a = 3; final b = 4; println('$a + $b = ${a + b}'); }\n",
			},
		},
		{
			name: "clean-closures-and-array",
			files: {
				"Main.hx": "function main():Void { final xs = [1, 2, 3]; final sum = xs.fold(0, (a, x) -> a + x); println(sum); }\n",
			},
		},
		{
			name: "clean-named-args",
			files: {
				"Main.hx": "function area(w:Int, h:Int = 2):Int return w * h;\nfunction main():Void { println(area(3, h: 5)); }\n",
			},
		},
		{
			name: "clean-scoped-defer",
			files: {
				"Main.hx": "function main():Void { var x = 1; defer { println(x); } x = 2; }\n",
			},
		},
		{
			name: "clean-generic-constraint",
			files: {
				"Main.hx": [
					"struct Key implements Equatable { public final id:Int; }",
					"function same<T:Equatable>(a:T, b:T):Bool return a == b;",
					"function main():Void { println(same(new Key(1), new Key(1))); }",
					"",
				].join("\n"),
			},
		},
		{
			name: "clean-keypath",
			files: {
				"Main.hx": [
					"struct Pt { public var x:Int; public var y:Int; }",
					"function main():Void { final kp = \\Pt.x; final p = new Pt(5, 6); println(kp.get(p)); }",
					"",
				].join("\n"),
			},
		},
		// --- Clean multi-file cases ---
		{
			name: "clean-multifile-helper",
			files: {
				"MathUtil.hx": "function add(a:Int, b:Int):Int return a + b;\n",
				"Main.hx": "import MathUtil;\nfunction main():Void { println(MathUtil.add(1, 2)); }\n",
			},
		},
		{
			name: "clean-multifile-struct",
			files: {
				"Models.hx": "struct Vec2 { public final x:Float; public final y:Float; }\n",
				"Main.hx": "import Models.Vec2;\nfunction main():Void { final v = new Vec2(1.0, 2.0); println(v.x); }\n",
			},
		},
		{
			name: "clean-multifile-interface",
			files: {
				"Greeter.hx": "interface Greeter { function hi():String return 'hi'; }\n",
				"Main.hx": "import Greeter;\nclass Impl implements Greeter { public function new() {} }\nfunction main():Void { println(new Impl().hi()); }\n",
			},
		},
		{
			name: "clean-multifile-package",
			files: {
				"pkg/Calc.hx": "package pkg;\nfunction mul(a:Int, b:Int):Int return a * b;\n",
				"Main.hx": "import pkg.Calc;\nfunction main():Void { println(Calc.mul(3, 4)); }\n",
			},
		},
		// --- Syntax errors ---
		{
			name: "syntax-missing-semicolon",
			files: { "Main.hx": "function main():Void { final x = 1 final y = 2; println(x + y); }\n" },
		},
		{
			name: "syntax-unclosed-brace",
			files: { "Main.hx": "function main():Void { final x = 1;\n" },
		},
		{
			name: "syntax-unclosed-paren",
			files: { "Main.hx": "function main():Void { println((1 + 2; }\n" },
		},
		{
			name: "syntax-unclosed-string",
			files: { "Main.hx": "function main():Void { final s = \"hello;\n}\n" },
		},
		{
			name: "syntax-unclosed-block-comment",
			files: { "Main.hx": "function main():Void { /* unclosed comment\n}\n" },
		},
		{
			name: "syntax-trailing-dot",
			files: { "Main.hx": "function main():Void { final s = 'abc'; s.; }\n" },
		},
		{
			name: "syntax-broken-import",
			files: { "Main.hx": "import ;\nfunction main():Void {}\n" },
		},
		{
			name: "syntax-bad-ternary",
			files: { "Main.hx": "function main():Void { final x = true ? 1 : ; }\n" },
		},
		{
			name: "syntax-bad-function-header",
			files: { "Main.hx": "function (a:Int):Void {}\nfunction main():Void {}\n" },
		},
		{
			name: "syntax-stray-closing-brace",
			files: { "Main.hx": "function main():Void {} }\n" },
		},
		{
			name: "syntax-stray-rbracket-in-if",
			files: { "Main.hx": "function f():Void {\n\tvar x = 1;\n\tif (x == 1) {\n\t\tx = 2;\n]\t}\n\tx = 3;\n}\nfunction main():Void {}\n" },
		},
		{
			name: "syntax-stray-rbracket-in-switch",
			files: { "Main.hx": "function f(x:Int):Void {\n\tswitch x {\n\t\tcase 1: ]\n\t\tdefault: )\n\t}\n}\nfunction main():Void {}\n" },
		},
		{
			name: "syntax-stray-rparen-in-block-expr",
			files: { "Main.hx": "function main():Void {\n\tfinal y = { ) };\n\tprintln(y);\n}\n" },
		},
		{
			name: "syntax-many-unresolved-vars",
			files: {
				"Main.hx": "function main():Void {\n"
					+ Array.from({ length: 120 }, (_, i) => `\tvar _v${i} = _missing_${i};`).join("\n")
					+ "\n}\n",
			},
		},
		// --- Type mismatch errors ---
		{
			name: "type-local-mismatch",
			files: { "Main.hx": "function main():Void { final x:Int = 'hello'; println(x); }\n" },
		},
		{
			name: "type-return-mismatch",
			files: { "Main.hx": "function f():Int return 'nope';\nfunction main():Void { println(f()); }\n" },
		},
		{
			name: "type-arg-mismatch",
			files: { "Main.hx": "function f(n:Int):Int return n;\nfunction main():Void { println(f('bad')); }\n" },
		},
		{
			name: "type-array-element-mismatch",
			files: { "Main.hx": "function main():Void { final xs:Array<Int> = [1, 'two', 3]; println(xs.length); }\n" },
		},
		{
			name: "type-struct-field-mismatch",
			files: { "Main.hx": "struct P { public final x:Int; }\nfunction main():Void { final p = new P('bad'); println(p.x); }\n" },
		},
		{
			name: "type-binary-op-mismatch",
			files: { "Main.hx": "function main():Void { final x = 1 + true; println(x); }\n" },
		},
		{
			name: "type-missing-return",
			files: { "Main.hx": "function f(b:Bool):Int { if (b) return 1; }\nfunction main():Void { println(f(true)); }\n" },
		},
		{
			name: "type-wrong-arg-count",
			files: { "Main.hx": "function f(a:Int, b:Int):Int return a + b;\nfunction main():Void { println(f(1)); }\n" },
		},
		{
			name: "type-extra-arg",
			files: { "Main.hx": "function f(a:Int):Int return a;\nfunction main():Void { println(f(1, 2)); }\n" },
		},
		{
			name: "type-named-arg-unknown",
			files: { "Main.hx": "function f(a:Int, b:Int = 1):Int return a + b;\nfunction main():Void { println(f(1, nope: 2)); }\n" },
		},
		// --- Null-safety errors ---
		{
			name: "null-assign-to-nonnull",
			files: { "Main.hx": "function main():Void { final s:Null<String> = null; final t:String = s; println(t); }\n" },
		},
		{
			name: "null-deref-nullable",
			files: { "Main.hx": "function f(s:Null<String>):Int return s.byteLength();\nfunction main():Void { println(f('a')); }\n" },
		},
		{
			name: "null-return-null",
			files: { "Main.hx": "function f():String return null;\nfunction main():Void { println(f()); }\n" },
		},
		{
			name: "null-uninit-field",
			files: { "Main.hx": "class C { public var name:String; public function new() {} }\nfunction main():Void { println(new C().name); }\n" },
		},
		{
			name: "null-dynamic-to-bare-t",
			files: { "Main.hx": "function f<T>(d:Dynamic):T return d;\nfunction main():Void { final x:Int = f(1); println(x); }\n" },
		},
		// --- Missing import / unresolved ---
		{
			name: "missing-import-e2001",
			files: { "Main.hx": "import no.such.Module;\nfunction main():Void {}\n" },
		},
		{
			name: "unresolved-ident",
			files: { "Main.hx": "function main():Void { println(doesNotExist); }\n" },
		},
		{
			name: "unresolved-field",
			files: { "Main.hx": "function main():Void { final s = 'abc'; println(s.noSuchField); }\n" },
		},
		{
			name: "unresolved-type-annot",
			files: { "Main.hx": "function main():Void { final x:NoSuchType = 1; }\n" },
		},
		// --- Duplicate definitions ---
		{
			name: "dup-struct-field",
			files: { "Main.hx": "struct S { public final x:Int; public final x:String; }\nfunction main():Void {}\n" },
		},
		{
			name: "dup-class-method",
			files: { "Main.hx": "class C { public function new() {} public function f():Int return 1; public function f():Int return 2; }\nfunction main():Void {}\n" },
		},
		{
			name: "dup-enum-case",
			files: { "Main.hx": "enum E { A; A; }\nfunction main():Void {}\n" },
		},
		// --- Exhaustive switch violations ---
		{
			name: "switch-missing-enum-case",
			files: {
				"Main.hx": "enum E { A; B; C; }\nfunction f(e:E):Int return switch e { case A: 1; case B: 2; };\nfunction main():Void { println(f(A)); }\n",
			},
		},
		{
			name: "switch-missing-bool-case",
			files: {
				"Main.hx": "function f(b:Bool):Int return switch b { case true: 1; };\nfunction main():Void { println(f(true)); }\n",
			},
		},
		{
			name: "switch-missing-nested-null",
			files: {
				"Main.hx": "enum E { Wrap(x:Null<Int>); }\nfunction f(e:E):Int return switch e { case Wrap(0): 0; case Wrap(n): n; };\nfunction main():Void { println(f(Wrap(1))); }\n",
			},
		},
		// --- Generic constraints ---
		{
			name: "generic-constraint-equatable-fail",
			files: {
				"Main.hx": "class Plain { public function new() {} }\nfunction same<T:Equatable>(a:T, b:T):Bool return a == b;\nfunction main():Void { println(same(new Plain(), new Plain())); }\n",
			},
		},
		{
			name: "generic-constraint-hashable-fail",
			files: {
				"Main.hx": "struct NotHash { public final x:Int; }\nfunction put<K:Hashable>(k:K):Void {}\nfunction main():Void { put(new NotHash(1)); }\n",
			},
		},
		// --- Struct / enum / Result / interface errors ---
		{
			name: "struct-assign-final",
			files: { "Main.hx": "struct P { public final x:Int; }\nfunction main():Void { var p = new P(1); p.x = 2; }\n" },
		},
		{
			name: "struct-with-unknown-field",
			files: { "Main.hx": "struct P { public final x:Int; }\nfunction main():Void { final p = new P(1); final q = p.with(nope: 2); println(q.x); }\n" },
		},
		{
			name: "raw-enum-dup-code",
			files: { "Main.hx": "enum Code:Int { A = 1; B = 1; }\nfunction main():Void {}\n" },
		},
		{
			name: "raw-enum-payload",
			files: { "Main.hx": "enum Code:Int { A(x:Int) = 1; }\nfunction main():Void {}\n" },
		},
		{
			name: "enum-missing-interface-default",
			files: {
				"Main.hx": [
					"interface I { function f():Int return 1; }",
					"enum E implements I { A; }",
					"function main():Void {}",
					"",
				].join("\n"),
			},
		},
		{
			name: "result-try-error-mismatch",
			files: {
				"Main.hx": [
					"function a():Result<Int, String> return Err('e');",
					"function b():Result<Int, Int> { final x = try a(); return Ok(x); }",
					"function main():Void { _ = b(); }",
					"",
				].join("\n"),
			},
		},
		{
			name: "result-must-use-dropped",
			files: {
				"Main.hx": [
					"function a():Result<Int, String> return Ok(1);",
					"function main():Void { a(); }",
					"",
				].join("\n"),
			},
		},
		{
			name: "interface-missing-method",
			files: {
				"Main.hx": [
					"interface I { function go():Void; }",
					"class C implements I { public function new() {} }",
					"function main():Void {}",
					"",
				].join("\n"),
			},
		},
		// --- CRLF + emoji error ---
		{
			name: "crlf-emoji-type-error",
			files: {
				"Main.hx": "/* 🚀 café 日本語 */\r\nfunction main():Void {\r\n\tfinal msg = '🔥';\r\n\tfinal n:Int = msg;\r\n\tprintln(n);\r\n}\r\n",
			},
		},
		// --- Multi-file errors ---
		{
			name: "multifile-type-mismatch",
			files: {
				"MathUtil.hx": "function add(a:Int, b:Int):String return 'x';\n",
				"Main.hx": "import MathUtil;\nfunction main():Void { final n:Int = MathUtil.add(1, 2); println(n); }\n",
			},
		},
		{
			name: "multifile-missing-member",
			files: {
				"MathUtil.hx": "function add(a:Int, b:Int):Int return a + b;\n",
				"Main.hx": "import MathUtil;\nfunction main():Void { println(MathUtil.sub(1, 2)); }\n",
			},
		},
		{
			name: "multifile-broken-helper",
			files: {
				"Helper.hx": "function bad():Int return 'nope';\n",
				"Main.hx": "import Helper;\nfunction main():Void { println(Helper.bad()); }\n",
			},
		},
		// --- Edit -> break -> recover sequences ---
		{
			name: "recover-syntax",
			files: { "Main.hx": "function main():Void { final x = 42; println(x); }\n" },
			breakFile: "Main.hx",
			breakText: "function main():Void { final x = 42; x.; }\n",
		},
		{
			name: "recover-type",
			files: { "Main.hx": "function f(n:Int):Int return n + 1;\nfunction main():Void { println(f(2)); }\n" },
			breakFile: "Main.hx",
			breakText: "function f(n:Int):Int return n + 1;\nfunction main():Void { println(f('bad')); }\n",
		},
		{
			name: "recover-null-safety",
			files: { "Main.hx": "function f(s:Null<String>):Int return s == null ? 0 : s.byteLength();\nfunction main():Void { println(f('hi')); }\n" },
			breakFile: "Main.hx",
			breakText: "function f(s:Null<String>):Int return s.byteLength();\nfunction main():Void { println(f('hi')); }\n",
		},
		{
			name: "recover-missing-import",
			files: { "Main.hx": "function main():Void { println('ok'); }\n" },
			breakFile: "Main.hx",
			breakText: "import missing.Thing;\nfunction main():Void { println('ok'); }\n",
		},
	];
}

function runReferenceCompiler(caseDir, fileNames) {
	return new Promise((resolve) => {
		const srcDir = path.join(caseDir, "src");
		const sourcesFile = path.join(caseDir, "sources.txt");
		const absFiles = fileNames.map((f) => path.join(srcDir, f));
		fs.writeFileSync(sourcesFile, `${absFiles.join("\n")}\n`, "utf8");
		const args = [
			BOOTSTRAP_COMPILER,
			"--no-output",
			"--null-safety=strict",
			`--root=${srcDir}`,
			`--stdlib=${path.join(REPO_ROOT, "stdlib")}`,
			`--root=${path.join(REPO_ROOT, "stdlib")}`,
			"--entry=Main",
			`--sources-file=${sourcesFile}`,
		];
		const env = {
			...process.env,
			LD_LIBRARY_PATH: `${path.join(REPO_ROOT, "out")}${process.env.LD_LIBRARY_PATH ? ":" + process.env.LD_LIBRARY_PATH : ""}`,
		};
		const child = spawn(HL_BIN, args, { cwd: REPO_ROOT, env, stdio: ["ignore", "pipe", "pipe"] });
		let out = "";
		let err = "";
		child.stdout.on("data", (c) => { out += c.toString("utf8"); });
		child.stderr.on("data", (c) => { err += c.toString("utf8"); });
		child.on("close", (code) => {
			const combined = `${out}\n${err}`.trim();
			const codes = Array.from(combined.matchAll(/\b(E\d{4})\b/g)).map((m) => m[1]);
			resolve({ exitCode: code ?? -1, output: combined, codes });
		});
	});
}

async function runPool(items, concurrency, fn) {
	const results = new Array(items.length);
	let next = 0;
	const worker = async () => {
		while (next < items.length) {
			const idx = next++;
			results[idx] = await fn(items[idx], idx);
		}
	};
	await Promise.all(Array.from({ length: Math.min(concurrency, items.length) }, () => worker()));
	return results;
}

async function pullCompilerErrors(client, uri) {
	for (let attempt = 0; attempt < 2; attempt++) {
		const req = client.request("textDocument/diagnostic", { textDocument: { uri } }, { uri });
		const res = await req.promise;
		if (res.error) {
			if (res.error.code === -32801 && attempt === 0) continue;
			return { error: res.error, items: [] };
		}
		const items = Array.isArray(res.result?.items) ? res.result.items : [];
		const compilerErrors = items.filter((d) => d && d.source === "haxeon" && d.severity === 1);
		return { error: null, items: compilerErrors, allItems: items };
	}
	return { error: { code: -32801, message: "retry exhausted" }, items: [] };
}

async function runPhaseB(hlModule, opts) {
	const start = performance.now();
	const cases = buildDifferentialCases();
	console.log(`[phase-b] differential diagnostics across ${cases.length} cases`);

	const rootDir = fs.mkdtempSync(path.join(os.tmpdir(), "haxeon-fuzz-diff-"));
	const mismatches = [];
	const client = new LspClient(hlModule, opts.stdlib, {
		verbose: opts.verbose,
		label: "phase-b",
		extraArgs: ["--no-server"],
	});

	try {
		// Prepare all temp case dirs.
		const prepared = cases.map((tc, i) => {
			const caseDir = path.join(rootDir, `c${String(i).padStart(3, "0")}-${tc.name}`);
			const srcDir = path.join(caseDir, "src");
			fs.mkdirSync(srcDir, { recursive: true });
			fs.writeFileSync(
				path.join(caseDir, "haxeon.toml"),
				'version = 1\nentry = "Main"\nsourceRoots = ["src"]\nnullSafety = "strict"\n',
			);
			const fileNames = Object.keys(tc.files);
			for (const [rel, content] of Object.entries(tc.files)) {
				const full = path.join(srcDir, rel);
				fs.mkdirSync(path.dirname(full), { recursive: true });
				fs.writeFileSync(full, content, "utf8");
			}
			return { tc, caseDir, srcDir, fileNames };
		});

		// Run reference compiler with bounded concurrency (4).
		const refResults = await runPool(prepared, 4, (p) => runReferenceCompiler(p.caseDir, p.fileNames));

		// Initialize LSP once at rootDir (each case has its own haxeon.toml workspace root).
		await client.request("initialize", {
			processId: process.pid,
			rootUri: pathToFileURL(prepared[0].caseDir).href,
			capabilities: { textDocument: { diagnostic: { dynamicRegistration: false } } },
			workspaceFolders: [{ uri: pathToFileURL(prepared[0].caseDir).href, name: "diff-0" }],
		}).promise;
		client.notify("initialized", {});

		for (let i = 0; i < prepared.length; i++) {
			const { tc, srcDir, fileNames } = prepared[i];
			const ref = refResults[i];
			const uris = fileNames.map((f) => ({
				rel: f,
				uri: pathToFileURL(path.join(srcDir, f)).href,
				text: tc.files[f],
			}));

			for (const f of uris) {
				client.notify("textDocument/didOpen", {
					textDocument: { uri: f.uri, languageId: "haxe", version: 1, text: f.text },
				});
			}

			const lspErrors = [];
			for (const f of uris) {
				const res = await pullCompilerErrors(client, f.uri);
				if (res.error) {
					mismatches.push(`[${tc.name}] LSP error on ${f.rel}: ${res.error.code} ${res.error.message}`);
				} else {
					for (const d of res.items) lspErrors.push(`${f.rel}: ${d.code ?? "?"} ${d.message}`);
				}
			}

			const refHasErr = ref.exitCode !== 0;
			const lspHasErr = lspErrors.length > 0;
			if (refHasErr !== lspHasErr) {
				mismatches.push(
					`[${tc.name}] PARITY MISMATCH: compilerExit=${ref.exitCode} (codes=${ref.codes.join(",") || "-"}) ` +
					`vs lspErrors=${lspErrors.length}\n` +
					`    compiler: ${ref.output.split(/\r?\n/).slice(-3).join(" | ")}\n` +
					`    lsp:      ${lspErrors.slice(0, 3).join(" | ") || "(none)"}`,
				);
			} else if (opts.verbose) {
				console.log(`[phase-b] ok ${tc.name} (refExit=${ref.exitCode}, lspErrs=${lspErrors.length})`);
			}

			// Optional edit -> break -> recover verification.
			if (tc.breakFile && tc.breakText) {
				const target = uris.find((u) => u.rel === tc.breakFile);
				if (target) {
					client.notify("textDocument/didChange", {
						textDocument: { uri: target.uri, version: 2 },
						contentChanges: [{ text: tc.breakText }],
					});
					const brokenRes = await pullCompilerErrors(client, target.uri);
					if (brokenRes.error || brokenRes.items.length === 0) {
						mismatches.push(
							`[${tc.name}] BREAK step failed: expected >= 1 error, got ${brokenRes.error ? brokenRes.error.code : brokenRes.items.length}`,
						);
					}
					client.notify("textDocument/didChange", {
						textDocument: { uri: target.uri, version: 3 },
						contentChanges: [{ text: target.text }],
					});
					const fixedRes = await pullCompilerErrors(client, target.uri);
					if (fixedRes.error || fixedRes.items.length > 0) {
						mismatches.push(
							`[${tc.name}] RECOVER step failed: expected 0 errors, got ${fixedRes.error ? fixedRes.error.code : fixedRes.items.map((d) => `${d.code}:${d.message}`).join(" | ")}`,
						);
					}
				}
			}

			for (const f of uris) {
				client.notify("textDocument/didClose", { textDocument: { uri: f.uri } });
			}
		}

		await client.shutdown();
	} finally {
		try { fs.rmSync(rootDir, { recursive: true, force: true }); } catch {}
	}

	const ms = (performance.now() - start).toFixed(0);
	console.log(
		`[phase-b] done in ${ms}ms | cases=${cases.length} mismatches=${mismatches.length} ` +
		`disallowed=${client.stats.disallowedError} timeout=${client.stats.timedOut} failures=${client.failures.length}`,
	);
	for (const m of mismatches) console.error(`  [mismatch] ${m}`);
	for (const f of client.failures.slice(0, 20)) console.error(`  [fail] ${f}`);

	return {
		ok: mismatches.length === 0 && client.failures.length === 0 && client.invalidRanges.length === 0,
		cases: cases.length,
		mismatches,
		failures: client.failures,
	};
}

async function main() {
	const opts = parseArgs(process.argv.slice(2));
	const hlModule = resolveHlModule(opts.hlModule);
	console.log(`[fuzz-lsp] module=${hlModule} stdlib=${opts.stdlib} seed=${opts.seed} iterations=${opts.iterations} phase=${opts.phase}`);

	let ok = true;
	if (opts.phase === "all" || opts.phase === "a") {
		const resA = await runPhaseA(hlModule, opts, makeRng(opts.seed));
		if (!resA.ok) ok = false;
	}
	if (opts.phase === "all" || opts.phase === "b") {
		const resB = await runPhaseB(hlModule, opts);
		if (!resB.ok) ok = false;
	}

	if (!ok) {
		console.error("[fuzz-lsp] FAIL");
		process.exit(1);
	}
	console.log("[fuzz-lsp] PASS");
}

main().catch((err) => {
	console.error(`[fuzz-lsp] fatal: ${err.stack ?? err.message}`);
	process.exit(2);
});
