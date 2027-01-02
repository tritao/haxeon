#!/usr/bin/env node
/**
 * Profiler torture suite for HashLink diagnostics (HLDI), `hlprof-live`, `haxeon run --profile` and the LSP profiler.
 *
 * Runs real targets over real sockets and hammers them with what a flaky editor, a slow disk or a crashing program does:
 * clients that vanish mid-stream, clients that stop reading, targets killed mid-capture, back-to-back sessions and a live
 * reload under an active session. Every wait has a deadline, so a wedge or a deadlock fails instead of hanging.
 *
 * Needs the native build (scripts/build-native) and Node.js only: no npm packages.
 *
 * Usage:
 *   node scripts/torture-profiler.mjs
 *   node scripts/torture-profiler.mjs --verbose
 *   node scripts/torture-profiler.mjs --haxeon-bin ./out/sdk/bin/haxeon --only stall,churn
 */

import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { performance } from "node:perf_hooks";
import { fileURLToPath, pathToFileURL } from "node:url";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const WINDOWS = process.platform === "win32";
const EXE = WINDOWS ? ".exe" : "";

const SOURCE_INSTRUMENT = 1;
const SOURCE_SAMPLING = 2;
const SOURCE_ALLOC = 4;

// ---------------------------------------------------------------------------------------------------------------- options

function parseArgs(argv) {
	const opts = { haxeonBin: path.join(REPO_ROOT, "out/sdk/bin", `haxeon${EXE}`), verbose: false, only: null };
	for (let i = 0; i < argv.length; i++) {
		const arg = argv[i];
		const value = (name) => {
			if (arg.startsWith(`${name}=`)) return arg.slice(name.length + 1);
			if (arg === name && i + 1 < argv.length) return argv[++i];
			return null;
		};
		let given;
		if ((given = value("--haxeon-bin")) !== null) opts.haxeonBin = path.resolve(given);
		else if ((given = value("--only")) !== null) opts.only = given.split(",");
		else if (arg === "--verbose" || arg === "-v") opts.verbose = true;
		else if (arg === "--help" || arg === "-h") {
			console.log(
				[
					"Usage: node scripts/torture-profiler.mjs [options]",
					"  --haxeon-bin PATH   haxeon command of a native build (default: <repo>/out/sdk/bin/haxeon)",
					"  --only A,B          Run only these scenarios: capture, reconnect, stall, crash, churn, reload",
					"  --verbose           Show child process output",
				].join("\n"),
			);
			process.exit(0);
		} else throw new Error(`Unknown argument: ${arg}`);
	}
	return opts;
}

// --------------------------------------------------------------------------------------------------------------- helpers

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function assert(condition, message) {
	if (!condition) throw new Error(message);
}

function within(promise, ms, what) {
	let timer;
	return Promise.race([
		promise,
		new Promise((_, reject) => {
			timer = setTimeout(() => reject(new Error(`Timed out after ${ms} ms: ${what}`)), ms);
		}),
	]).finally(() => clearTimeout(timer));
}

async function waitUntil(condition, ms, what) {
	const deadline = performance.now() + ms;
	while (!condition()) {
		if (performance.now() > deadline) throw new Error(`Timed out after ${ms} ms: ${what}`);
		await sleep(20);
	}
}

function freePort() {
	return new Promise((resolve, reject) => {
		const server = net.createServer();
		server.once("error", reject);
		server.listen(0, "127.0.0.1", () => {
			const { port } = server.address();
			server.close(() => resolve(port));
		});
	});
}

/** Resident set size in MiB, or null when the process is gone or the platform will not say. */
function rssMiB(pid) {
	try {
		if (process.platform === "linux") {
			const match = /^VmRSS:\s+(\d+)\s+kB/m.exec(fs.readFileSync(`/proc/${pid}/status`, "utf8"));
			return match ? Number(match[1]) / 1024 : null;
		}
		if (WINDOWS) {
			const row = execFileSync("tasklist", ["/FI", `PID eq ${pid}`, "/FO", "CSV", "/NH"], { encoding: "utf8" });
			const columns = row.trim().split('","');
			const kib = columns.length >= 5 ? Number(columns[4].replace(/[^0-9]/g, "")) : 0;
			return kib > 0 ? kib / 1024 : null;
		}
		const kib = Number(execFileSync("ps", ["-o", "rss=", "-p", String(pid)], { encoding: "utf8" }).trim());
		return kib > 0 ? kib / 1024 : null;
	} catch {
		return null;
	}
}

/** Command lines of running processes that name `marker`: anything a scenario started and did not reap. */
function processesNaming(marker) {
	if (process.platform === "linux")
		return fs
			.readdirSync("/proc")
			.filter((name) => /^\d+$/.test(name) && Number(name) !== process.pid)
			.map((name) => {
				try {
					return `${name} ${fs.readFileSync(`/proc/${name}/cmdline`, "utf8").replaceAll("\0", " ")}`;
				} catch {
					return "";
				}
			})
			.filter((line) => line.includes(marker));
	const output = WINDOWS
		? execFileSync(
				"powershell",
				[
					"-NoProfile",
					"-Command",
					"Get-CimInstance Win32_Process | ForEach-Object { \"$($_.ProcessId) $($_.Name) $($_.CommandLine)\" }",
				],
				{ encoding: "utf8", maxBuffer: 32 * 1024 * 1024 },
			)
		: execFileSync("ps", ["-ax", "-o", "pid=,command="], { encoding: "utf8", maxBuffer: 32 * 1024 * 1024 });
	const needle = WINDOWS ? marker.replaceAll("\\", "/").toLowerCase() : marker;
	return output
		.split(/\r?\n/)
		.filter((line) => (WINDOWS ? line.replaceAll("\\", "/").toLowerCase() : line).includes(needle) && !line.includes("Get-CimInstance") && Number.parseInt(line, 10) !== process.pid);
}

// ------------------------------------------------------------------------------------------------------------- processes

const running = new Set();

class Child {
	constructor(label, command, args, { cwd, env, verbose, stdin = "ignore" }) {
		this.label = label;
		this.output = "";
		this.child = spawn(command, args, { cwd, env, stdio: [stdin, "pipe", "pipe"] });
		this.pid = this.child.pid;
		this.status = null;
		running.add(this);
		const collect = (chunk) => {
			const text = chunk.toString("utf8");
			this.output = (this.output + text).slice(-65536);
			if (verbose) process.stdout.write(text.replace(/^/gm, `  [${label}] `));
		};
		if (stdin === "ignore") this.child.stdout.on("data", collect);
		this.child.stderr.on("data", collect);
		this.exited = new Promise((resolve) => {
			this.child.once("error", (error) => {
				this.status = { code: -1, signal: null };
				this.output += String(error);
				running.delete(this);
				resolve(this.status);
			});
			this.child.once("close", (code, signal) => {
				this.status = { code, signal };
				running.delete(this);
				resolve(this.status);
			});
		});
	}

	/** The highest `tick N` the target has printed, or -1. */
	get tick() {
		const ticks = this.output.match(/^tick \d+/gm);
		return ticks ? Number(ticks[ticks.length - 1].slice(5)) : -1;
	}

	kill() {
		if (this.status) return;
		if (WINDOWS) {
			try {
				execFileSync("taskkill", ["/T", "/F", "/PID", String(this.pid)], { stdio: "ignore" });
				return;
			} catch {}
		}
		this.child.kill("SIGKILL");
	}

	/** Waits for a clean exit. */
	async succeed(ms) {
		const status = await within(this.exited, ms, `${this.label} to exit\n${this.tail()}`);
		assert(status.code === 0, `${this.label} exited with ${status.code ?? status.signal}\n${this.tail()}`);
	}

	async progress(ms, why, by = 2) {
		const from = this.tick;
		await waitUntil(() => this.tick >= from + by || this.status, ms, `${this.label} to keep running ${why} (stuck at tick ${from})`);
		assert(!this.status, `${this.label} exited ${why}\n${this.tail()}`);
	}

	tail() {
		return this.output.slice(-2000);
	}
}

// ------------------------------------------------------------------------------------------------------------ HLDI client

/** The smallest HLDI v2 client that can also misbehave: stop reading, vanish, or send half a request. */
class Hldi {
	static async connect(port, ms = 8000) {
		const deadline = performance.now() + ms;
		for (;;) {
			const client = new Hldi();
			try {
				await within(client.open(port), Math.max(1, deadline - performance.now()), "HLDI greeting");
				return client;
			} catch (error) {
				client.socket.destroy();
				if (error.code !== "ECONNREFUSED" || performance.now() > deadline) throw error;
				await sleep(50);
			}
		}
	}

	constructor() {
		this.chunks = [];
		this.buffered = 0;
		this.nextId = 1;
		this.pending = new Map();
		this.dataFrames = 0;
		this.dataBytes = 0;
		this.stats = null;
		this.ended = false;
		this.closed = false;
		this.greeted = false;
	}

	open(port) {
		return new Promise((resolve, reject) => {
			this.socket = net.connect(port, "127.0.0.1");
			this.socket.on("error", (error) => reject(error));
			this.socket.on("close", () => {
				this.closed = true;
				reject(new Error("HLDI connection closed before the greeting"));
				for (const waiter of this.pending.values()) waiter.reject(new Error("HLDI connection closed"));
				this.pending.clear();
			});
			this.socket.on("data", (chunk) => {
				this.chunks.push(chunk);
				this.buffered += chunk.length;
				this.parse(resolve);
			});
		});
	}

	take(length) {
		if (this.buffered < length) return null;
		const all = this.chunks.length === 1 ? this.chunks[0] : Buffer.concat(this.chunks);
		this.chunks = [all.subarray(length)];
		this.buffered -= length;
		return all.subarray(0, length);
	}

	parse(greeted) {
		for (;;) {
			if (!this.greeted) {
				const hello = this.take(16);
				if (!hello) return;
				assert(hello.toString("ascii", 0, 4) === "HLDI" && hello.readUInt16LE(4) === 2, "Not an HLDI v2 greeting");
				this.greeted = true;
				greeted();
				continue;
			}
			if (!this.header) this.header = this.take(16);
			if (!this.header) return;
			const length = this.header.readUInt32LE(8);
			const payload = length === 0 ? Buffer.alloc(0) : this.take(length);
			if (!payload) return;
			const type = this.header[1];
			const flags = this.header.readUInt16LE(2);
			const id = this.header.readUInt32LE(4);
			this.header = null;
			if (flags & 4) {
				if (type === 17) {
					this.dataFrames++;
					this.dataBytes += payload.length;
				} else if (type === 20) this.ended = true;
				else if (type === 21)
					this.stats = {
						chunksInUse: payload.readUInt32LE(0),
						chunks: payload.readUInt32LE(4),
						stalls: Number(payload.readBigUInt64LE(8)),
					};
				continue;
			}
			const waiter = this.pending.get(id);
			if (!waiter) continue;
			this.pending.delete(id);
			if (flags & 2) waiter.reject(new Error(`HLDI request ${type} failed`));
			else waiter.resolve(payload);
		}
	}

	frame(type, payload = Buffer.alloc(0)) {
		const header = Buffer.alloc(16);
		header[0] = 2;
		header[1] = type;
		header.writeUInt32LE(this.nextId++, 4);
		header.writeUInt32LE(payload.length, 8);
		return Buffer.concat([header, payload]);
	}

	request(type, payload, ms = 10000) {
		const id = this.nextId;
		const reply = new Promise((resolve, reject) => this.pending.set(id, { resolve, reject }));
		this.socket.write(this.frame(type, payload));
		return within(reply, ms, `HLDI response to request ${type}`);
	}

	async status() {
		const payload = await this.request(1);
		return { active: payload.readUInt32LE(0) !== 0, chunks: payload.readUInt32LE(8), chunksInUse: payload.readUInt32LE(12) };
	}

	async start(sources, rate, allocationInterval, poolMiB = 0) {
		const payload = Buffer.alloc(16);
		payload.writeUInt32LE(sources, 0);
		payload.writeUInt32LE(rate, 4);
		payload.writeUInt32LE(allocationInterval, 8);
		payload.writeUInt32LE(poolMiB, 12);
		const reply = await this.request(16, payload);
		assert(reply.readUInt32LE(0) === 1, "HLDI session did not start");
	}

	/** Stops the session; every frame of it, the end frame last, arrives before the response. */
	async stop() {
		await this.request(17);
		assert(this.ended, "HLDI session stopped without an end frame");
	}

	/** Asks for metadata `count` times without waiting, so that the answers pile up in the socket. */
	flood(count) {
		this.socket.write(Buffer.concat(Array.from({ length: count }, () => this.frame(4))));
	}

	/** Drops the connection as a crashed editor does: `reset` sends a TCP reset instead of an orderly close. */
	abort(reset) {
		this.socket.removeAllListeners("data");
		if (reset && this.socket.resetAndDestroy) this.socket.resetAndDestroy();
		else this.socket.destroy();
	}
}

// --------------------------------------------------------------------------------------------------------------- targets

const TARGET_SOURCE = `import std.profile.ProfileCounter;
import std.profile.ProfileSpan;
import std.process.Environment;

class Main {
	// Each thread keeps its own array: Array is not thread-safe.
	static function churn(kept:Array<Array<String>>, round:Int):Int {
		var total = 0;
		for (i in 0...400) {
			var chunk = [for (j in 0...8) '$round-$i-$j'];
			if (kept.length < 256)
				kept.push(chunk);
			else
				kept[i % 256] = chunk;
			total += chunk.length;
		}
		return total;
	}

	static function frame(kept:Array<Array<String>>, round:Int):Int {
		ProfileSpan.begin("torture.frame");
		ProfileSpan.begin("torture.churn");
		var total = churn(kept, round);
		ProfileSpan.end("torture.churn");
		ProfileSpan.end("torture.frame");
		return total;
	}

	static function main():Void {
		var lifetime = Environment.variable("TORTURE_SECONDS") == "short" ? 0.6 : 90.0,
			stop:String = Environment.variable("TORTURE_STOP") ?? "",
			start = std.time.Instant.now(),
			next = 0.0,
			tick = 0,
			round = 0,
			kept:Array<Array<String>> = [];
		var worker = std.thread.Thread.spawn("torture.worker", () -> {
			var kept:Array<Array<String>> = [];
			for (i in 0...20) frame(kept, i);
		});
		while (start.elapsed() < lifetime) {
			if (frame(kept, round++) != 3200)
				throw "torture target computed a wrong result";
			if (start.elapsed() >= next) {
				next = start.elapsed() + 0.1;
				ProfileCounter.set("torture.tick", tick);
				println("tick " + tick++);
				if (stop != "" && std.fs.Files.readText(stop).isOk())
					break;
			}
		}
		worker.join();
		println("torture target done");
	}
}
`;

class Suite {
	constructor(opts) {
		this.opts = opts;
		// hl and hlprof-live sit beside the haxeon binary; a wrapper script such as scripts/haxeon runs the checkout's.
		const beside = path.dirname(opts.haxeonBin);
		const sdk = fs.existsSync(path.join(beside, `hl${EXE}`)) ? beside : path.join(REPO_ROOT, "out/sdk/bin");
		this.hl = path.join(sdk, `hl${EXE}`);
		this.hlprof = path.join(sdk, `hlprof-live${EXE}`);
		for (const tool of [opts.haxeonBin, this.hl, this.hlprof])
			assert(fs.existsSync(tool), `Missing ${tool}; run scripts/build-native first`);
		this.scratch = fs.realpathSync.native(fs.mkdtempSync(path.join(os.tmpdir(), "haxeon-profiler-torture-")));
		this.temp = path.join(this.scratch, "tmp");
		this.project = path.join(this.scratch, "project");
		this.manifest = path.join(this.project, "haxeon.toml");
		this.module = path.join(this.project, "build/host/main.hl");
		fs.mkdirSync(this.temp);
		fs.mkdirSync(path.join(this.project, "src"), { recursive: true });
		fs.writeFileSync(
			this.manifest,
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\ntarget = "host"\noutputDir = "build"\n\n[package]\nname = "profiler-torture"\n',
		);
		fs.writeFileSync(path.join(this.project, "src/Main.hx"), TARGET_SOURCE);

		const libraries = path.join(REPO_ROOT, "out");
		const prepend = (name) => [libraries, sdk, process.env[name]].filter(Boolean).join(path.delimiter);
		this.env = { ...process.env, HL_STDOUT_FLUSH: "1", HAXEON_NATIVE_READY: "1", HAXEON_COMPILER_SERVER: "0" };
		if (WINDOWS) {
			// Environment names ignore case on Windows, but this object does not.
			const key = Object.keys(this.env).find((name) => name.toUpperCase() === "PATH") ?? "PATH";
			this.env[key] = [libraries, sdk, this.env[key]].join(path.delimiter);
		} else {
			this.env.LD_LIBRARY_PATH = prepend("LD_LIBRARY_PATH");
			this.env.DYLD_LIBRARY_PATH = prepend("DYLD_LIBRARY_PATH");
		}
		// What the profiled processes and recorders put in the temporary directory is checked for leftovers.
		this.profiled = { ...this.env, TMPDIR: this.temp, TEMP: this.temp, TMP: this.temp };
		this.stopFiles = 0;
	}

	spawn(label, command, args, { env = {}, cwd = this.project, stdin, base = this.profiled } = {}) {
		return new Child(label, command, args, { cwd, env: { ...base, ...env }, stdin, verbose: this.opts.verbose });
	}

	haxeon(label, args, options = {}) {
		return this.spawn(label, this.opts.haxeonBin, args, { base: this.env, ...options });
	}

	/** A running target with a diagnostics port; it runs until `finish` asks it to stop. */
	async target(label, { wait = false, lifetime = "long" } = {}) {
		const port = await freePort();
		const stopFile = path.join(this.scratch, `stop-${++this.stopFiles}`);
		const args = ["--diagnostics", String(port), ...(wait ? ["--diagnostics-wait"] : []), this.module];
		const child = this.spawn(label, this.hl, args, { env: { TORTURE_STOP: stopFile, TORTURE_SECONDS: lifetime } });
		child.port = port;
		child.finish = async () => {
			fs.writeFileSync(stopFile, "stop\n");
			await child.succeed(15000);
			assert(child.output.includes("torture target done"), `${label} did not finish its work\n${child.tail()}`);
		};
		if (!wait && lifetime === "long") await waitUntil(() => child.tick >= 2 || child.status, 10000, `${label} to start`);
		return child;
	}

	recorder(port, capture, extra = []) {
		const args = ["--connect-timeout", "10", "--rate", "1000", "--interval", "200", ...extra];
		return this.spawn("hlprof-live", this.hlprof, [...args, "--output", capture, String(port)]);
	}

	async report(capture) {
		const report = this.spawn("report", this.hlprof, ["report", capture]);
		await report.succeed(20000);
		const samples = /samples=(\d+)/.exec(report.output);
		assert(samples, `hlprof-live report printed no sample count\n${report.tail()}`);
		return Number(samples[1]);
	}

	// ---------------------------------------------------------------------------------------------------------- scenarios

	/** 1. Allocation, GC, spans and instrumentation through `haxeon run --profile`, exported as Perfetto JSON. */
	async capture() {
		const capture = path.join(this.scratch, "capture/profile.hlpc");
		const run = this.haxeon(
			"haxeon-run",
			["run", "--project", this.manifest, "--profile=instrument,sampling,alloc", "--profile-min-call=0", "--profile-output", capture],
			{ env: { TORTURE_SECONDS: "short" } },
		);
		await run.succeed(120000);
		assert(run.output.includes("torture target done"), `profiled program did not finish\n${run.tail()}`);
		assert(!/truncated|[Pp]artial/.test(run.output), `a program that exited was reported truncated\n${run.tail()}`);
		const directory = path.dirname(capture);
		const manifest = JSON.parse(fs.readFileSync(path.join(directory, "capture.json"), "utf8"));
		assert(manifest.artifacts.perfetto === "profile.pftrace", "capture.json names no Perfetto trace");
		assert(fs.statSync(path.join(directory, manifest.artifacts.perfetto)).size > 0, "empty Perfetto trace");

		const json = path.join(directory, "trace.json");
		const exporter = this.spawn("export", this.hlprof, ["export", "--format", "perfetto", "--output", json, capture]);
		await exporter.succeed(60000);
		const events = JSON.parse(fs.readFileSync(json, "utf8")).traceEvents;
		assert(Array.isArray(events) && events.length > 0, "Perfetto JSON has no traceEvents");
		const text = new Set();
		let allocations = 0;
		for (const event of events) {
			text.add(event.name);
			if (event.args?.stack) for (const frame of String(event.args.stack).split(";")) text.add(frame);
			if (event.cat === "hl.alloc") allocations++;
		}
		for (const name of ["Main.churn", "Main.frame", "torture.frame", "torture.churn", "torture.tick", "HashLink GC"])
			assert(text.has(name), `Perfetto JSON does not name ${name}`);
		assert(allocations > 0, "Perfetto JSON has no allocation samples");
		const samples = await this.report(capture);
		return `${events.length} trace events, ${allocations} allocation samples, ${samples} CPU samples`;
	}

	/** 2. Clients that vanish mid-stream, each followed at once by another connection. */
	async reconnect() {
		const target = await this.target("reconnect-target");
		const sources = SOURCE_INSTRUMENT | SOURCE_SAMPLING | SOURCE_ALLOC;
		for (let cycle = 0; cycle < 5; cycle++) {
			const client = await Hldi.connect(target.port);
			const status = await client.status();
			assert(!status.active, `cycle ${cycle}: the abandoned session is still active`);
			await client.start(sources, 1000, 16384);
			await waitUntil(() => client.dataFrames >= 3, 8000, `cycle ${cycle}: profile data`);
			// Half a request header, then gone: the server must not stay waiting for the rest.
			if (cycle === 2) client.socket.write(Buffer.from([2, 1, 0, 0, 9]));
			// A request whose answer is never read.
			if (cycle === 3) client.flood(1);
			client.abort(cycle % 2 === 0);
			await target.progress(5000, `after abrupt disconnect ${cycle}`);
		}
		// A recorder process killed mid-capture, as an editor's task cancellation does.
		const capture = path.join(this.scratch, "killed-recorder.hlpc");
		const recorder = this.recorder(target.port, capture);
		await waitUntil(() => recorder.output.includes("recorded ") || recorder.status, 10000, "the recorder to receive data");
		assert(!recorder.status, `recorder exited early\n${recorder.tail()}`);
		recorder.kill();
		await within(recorder.exited, 5000, "the killed recorder to be reaped");
		await target.progress(5000, "after its recorder was killed");
		// Oversized and unknown requests are refused or drop the connection, never wedge it.
		const rude = await Hldi.connect(target.port);
		rude.socket.write(Buffer.from([2, 1, 0, 0, 1, 0, 0, 0, 0xff, 0xff, 0xff, 0x7f, 0, 0, 0, 0]));
		await waitUntil(() => rude.closed, 5000, "the server to drop an oversized request");

		const last = await Hldi.connect(target.port);
		await last.start(sources, 1000, 16384);
		await waitUntil(() => last.dataFrames >= 3, 8000, "data in the session after the storm");
		await last.stop();
		last.abort(false);
		await target.finish();
		return "5 abrupt disconnects, 1 killed recorder, 1 oversized request; a clean session afterwards";
	}

	/** 3. Consumers that stop reading: the target must neither deadlock nor grow, and must recover. */
	async stall() {
		const target = await this.target("stall-target");

		// With no session there is nothing to apply back pressure: unread replies must not stop the program, which a
		// diagnostics thread blocked in send() without telling the GC does at the next collection.
		const idle = await Hldi.connect(target.port);
		idle.socket.pause();
		idle.flood(20000);
		await sleep(700);
		await target.progress(5000, "while an idle client does not read", 5);
		idle.abort(true);

		const client = await Hldi.connect(target.port);
		// Every allocation sampled into the smallest pool: the socket and then the pool fill within the stall.
		await client.start(SOURCE_SAMPLING | SOURCE_ALLOC, 1000, 1, 1);
		await waitUntil(() => client.dataFrames >= 3, 8000, "data before the stall");
		client.socket.pause();
		client.flood(64);
		// The recorder's pool fills and the program waits for the consumer; memory stops growing with it.
		await sleep(2000);
		const settled = rssMiB(target.pid);
		await sleep(3000);
		const stalled = rssMiB(target.pid);
		assert(!target.status, `target died under back pressure\n${target.tail()}`);
		if (settled !== null && stalled !== null)
			assert(stalled - settled < 96, `target grew from ${settled.toFixed(0)} to ${stalled.toFixed(0)} MiB while stalled`);
		const before = client.dataFrames;
		client.socket.resume();
		await waitUntil(() => client.dataFrames > before + 10, 10000, "data after the consumer resumed");
		await target.progress(10000, "after the consumer resumed", 5);
		await client.stop();
		assert(client.stats && client.stats.chunksInUse <= client.stats.chunks, "profiler pool use is not bounded");
		assert(client.stats.stalls > 0, "the stalled consumer never held the program back");
		client.abort(false);

		// A consumer that never reads again must not hold up the program's exit.
		const dead = await Hldi.connect(target.port);
		dead.socket.pause();
		dead.flood(20000);
		await sleep(300);
		await target.finish();
		dead.abort(true);
		const memory = stalled === null ? "RSS unavailable" : `RSS ${settled.toFixed(0)} -> ${stalled.toFixed(0)} MiB`;
		return `${client.stats.stalls} writer stalls, ${memory}, recovered ${(client.dataBytes / 1048576).toFixed(1)} MiB`;
	}

	/** 4. The target is killed while it is being recorded. */
	async crash() {
		const notes = [];
		for (const sources of ["sampling", "instrument,sampling,alloc"]) {
			const target = await this.target("crash-target", { wait: true });
			const capture = path.join(this.scratch, `crash-${sources.length}.hlpc`);
			const recorder = this.recorder(target.port, capture, ["--sources", sources]);
			await waitUntil(
				() => (target.tick >= 12 && recorder.output.includes("recorded ")) || recorder.status || target.status,
				20000,
				"recording to be under way",
			);
			assert(!recorder.status && !target.status, `ended early\n${recorder.tail()}\n${target.tail()}`);
			target.kill();
			const status = await within(recorder.exited, 10000, `the recorder to notice its target died\n${recorder.tail()}`);
			assert(status.signal === null, `recorder was killed by ${status.signal}`);
			assert(status.code === 3, `recorder exited ${status.code} for a truncated capture\n${recorder.tail()}`);
			assert(/disconnected/.test(recorder.output), `recorder did not say the target went away\n${recorder.tail()}`);
			assert(/capture is partial/.test(recorder.output), `recorder did not call the capture partial\n${recorder.tail()}`);
			assert(fs.statSync(capture).size > 24, "partial capture is empty");
			const samples = await this.report(capture);
			assert(samples > 0, "partial capture holds no samples");
			notes.push(`${sources}: recorder exit ${status.code}, ${samples} samples kept`);
		}
		notes.push(await this.crashedRun());
		return notes.join("; ");
	}

	/** The same through `haxeon run --profile`: it warns, keeps the partial capture and exits as the program did. */
	async crashedRun() {
		const capture = path.join(this.scratch, "crashed-run/profile.hlpc");
		const run = this.haxeon("haxeon-run", ["run", "--project", this.manifest, "--profile=sampling", "--profile-output", capture]);
		await waitUntil(() => (run.tick >= 12 && /^recorded /m.test(run.output)) || run.status, 120000, "recording to be under way");
		assert(!run.status, `ended early\n${run.tail()}`);
		const target = processesNaming(this.scratch).find((line) => line.includes("--diagnostics-wait"));
		assert(target, "found no profiled program to kill");
		process.kill(Number.parseInt(target, 10), "SIGKILL");
		const status = await within(run.exited, 60000, `haxeon run to finish after its program died\n${run.tail()}`);
		assert(status.code !== 0 && status.signal === null, `haxeon run exited ${status.code ?? status.signal}\n${run.tail()}`);
		if (!WINDOWS) assert(status.code === 128 + 9, `haxeon run did not exit as its program did: ${status.code}\n${run.tail()}`);
		assert(/profiler capture is truncated/.test(run.output), `haxeon run did not warn of truncation\n${run.tail()}`);
		assert(
			run.output.replaceAll("\\", "/").includes(capture.replaceAll("\\", "/")),
			`haxeon run did not say where the capture is\n${run.tail()}`,
		);
		const manifest = JSON.parse(fs.readFileSync(path.join(path.dirname(capture), "capture.json"), "utf8"));
		assert(manifest.artifacts.perfetto === "profile.pftrace", "the partial capture was not exported");
		const samples = await this.report(capture);
		assert(samples > 0, "partial capture of haxeon run holds no samples");
		return `run --profile: exit ${status.code}, warned, ${samples} samples kept`;
	}

	/** 5. Back-to-back launch, record and stop. */
	async churn() {
		const times = [];
		let peak = 0;
		for (let cycle = 0; cycle < 5; cycle++) {
			const started = performance.now();
			const target = await this.target("churn-target", { wait: true, lifetime: "short" });
			const capture = path.join(this.temp, `churn-${cycle}.hlpc`);
			const recorder = this.recorder(target.port, capture, ["--sources", "sampling,alloc", "--alloc-interval", "65536"]);
			const sample = setInterval(() => (peak = Math.max(peak, rssMiB(target.pid) ?? 0)), 100);
			try {
				await target.succeed(20000);
				await recorder.succeed(20000);
			} finally {
				clearInterval(sample);
			}
			assert(!/disconnected|partial/.test(recorder.output), `cycle ${cycle}: partial capture\n${recorder.tail()}`);
			assert((await this.report(capture)) > 0, `cycle ${cycle}: no samples`);
			fs.rmSync(capture);
			times.push((performance.now() - started).toFixed(0));
		}
		assert(peak < 1024, `profiled target peaked at ${peak.toFixed(0)} MiB`);
		const leftovers = fs.readdirSync(this.temp);
		assert(leftovers.length === 0, `temporary files left behind: ${leftovers.join(", ")}`);
		return `5 cycles (${times.join(", ")} ms), peak RSS ${peak ? `${peak.toFixed(0)} MiB` : "unavailable"}`;
	}

	/** 6. The LSP profiler stays attached, records and keeps its symbols across a live reload of the target. */
	async reload() {
		const module = path.join(this.scratch, "hot-reload-target.hl");
		const build = this.haxeon("build-reload", [path.join("tests", "hxml", "profiler-hot-reload-target.hxml"), "--hl", module], {
			cwd: REPO_ROOT,
		});
		await build.succeed(180000);

		const lsp = new Lsp(this);
		await lsp.request("initialize", { processId: process.pid, rootUri: pathToFileURL(this.project).href, capabilities: {} }, 120000);
		lsp.notify("initialized", {});

		const port = await freePort();
		// The target compiles a module, records 4 s of it, patches it in place and runs 3 s more.
		const target = this.spawn("reload-target", this.hl, ["--diagnostics", String(port), module, "4", "3"], { cwd: REPO_ROOT });
		const connected = await lsp.retry(
			() => lsp.command("haxeon.profiler.connect", { port, timeoutSeconds: 3, leafCapacity: 64, maxEntries: 500 }),
			10000,
		);
		assert(connected.state !== "disconnected", "profiler did not connect");
		const started = await lsp.command("haxeon.profiler.start", { sampleRate: 250, pollIntervalMs: 50 });
		assert(started.metadataSchema === 4, `unexpected metadata schema ${started.metadataSchema}`);
		const capture = path.join(this.scratch, "reload.hlpc");
		await lsp.command("haxeon.profiler.captureStart", { path: capture });

		const changed = await lsp.waitFor(
			(message) => message.method === "haxeon/profilerMetadataChanged" && message.params.oldRevision === 1,
			30000,
			"the reload to reach the profiler",
		);
		assert(changed.params.newRevision === 2, `reload reported revision ${changed.params.newRevision}`);
		const module_ = changed.params.moduleId;
		const merged = await lsp.waitFor(
			(message) => {
				if (message.method !== "haxeon/profilerSnapshot") return false;
				assert(!message.params.error, `profiler push failed: ${message.params.error}`);
				return message.params.viewDelta && message.params.timeline.stacks.some((stack) =>
					stack.frameDetails.some((frame) => frame.key.startsWith(`${module_}:2:`)),
				);
			},
			15000,
			"samples of the reloaded code",
		);
		assert(merged.params.unresolvedFrames === 0, `${merged.params.unresolvedFrames} unresolved frames after the reload`);
		await sleep(300);
		await lsp.command("haxeon.profiler.captureStop", {});
		const paused = await lsp.command("haxeon.profiler.pause", {});
		assert(paused.unresolvedFrames === 0, `${paused.unresolvedFrames} unresolved frames at the end`);
		for (const revision of [1, 2])
			assert(
				paused.functions.some((entry) => entry.key.startsWith(`${module_}:${revision}:`)),
				`profile lost the symbols of revision ${revision}`,
			);
		await lsp.command("haxeon.profiler.disconnect", {});
		await target.succeed(20000);
		assert(target.output.includes("PATCHED"), "target did not patch itself");
		assert((await this.report(capture)) > 0, "capture taken across the reload has no samples");
		await lsp.close();
		return `revision 1 -> 2 followed, ${paused.samples} samples, 0 unresolved frames`;
	}

	async close() {
		for (const child of [...running]) child.kill();
		await Promise.all([...running].map((child) => within(child.exited, 5000, "cleanup").catch(() => {})));
		fs.rmSync(this.scratch, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
	}
}

class Lsp {
	constructor(suite) {
		this.child = suite.haxeon("lsp", ["lsp"], { stdin: "pipe" });
		this.messages = [];
		this.nextId = 1;
		this.buffer = Buffer.alloc(0);
		this.child.child.stdin.on("error", () => {});
		this.child.child.stdout.on("data", (chunk) => {
			this.buffer = Buffer.concat([this.buffer, chunk]);
			for (;;) {
				const end = this.buffer.indexOf("\r\n\r\n");
				if (end < 0) return;
				const length = Number(/content-length:\s*(\d+)/i.exec(this.buffer.toString("ascii", 0, end))?.[1]);
				if (this.buffer.length < end + 4 + length) return;
				const message = JSON.parse(this.buffer.toString("utf8", end + 4, end + 4 + length));
				this.buffer = this.buffer.subarray(end + 4 + length);
				if (message.method && message.id !== undefined) this.write({ jsonrpc: "2.0", id: message.id, result: null });
				else this.messages.push(message);
			}
		});
	}

	write(message) {
		const body = Buffer.from(JSON.stringify(message), "utf8");
		this.child.child.stdin.write(Buffer.concat([Buffer.from(`Content-Length: ${body.length}\r\n\r\n`), body]));
	}

	notify(method, params) {
		this.write({ jsonrpc: "2.0", method, params });
	}

	/** The first message matching `predicate`, consuming everything up to it. */
	async waitFor(predicate, ms, what) {
		let index = 0;
		const deadline = performance.now() + ms;
		for (;;) {
			while (index < this.messages.length) {
				if (predicate(this.messages[index])) return this.messages.splice(0, index + 1).at(-1);
				index++;
			}
			assert(!this.child.status, `haxeon lsp exited while waiting for ${what}\n${this.child.tail()}`);
			assert(performance.now() < deadline, `Timed out after ${ms} ms waiting for ${what}\n${this.child.tail()}`);
			await sleep(10);
		}
	}

	async request(method, params, ms = 20000) {
		const id = this.nextId++;
		this.write({ jsonrpc: "2.0", id, method, params });
		// A response is picked out without consuming the notifications before it.
		await waitUntil(() => this.messages.some((m) => m.id === id) || this.child.status, ms, `response to ${method}`);
		const index = this.messages.findIndex((m) => m.id === id);
		assert(index >= 0, `haxeon lsp exited during ${method}\n${this.child.tail()}`);
		const [response] = this.messages.splice(index, 1);
		assert(!response.error, `${method} failed: ${response.error?.message}`);
		return response.result;
	}

	command(command, options) {
		return this.request("workspace/executeCommand", { command, arguments: [options] });
	}

	async retry(action, ms) {
		const deadline = performance.now() + ms;
		for (;;) {
			try {
				return await action();
			} catch (error) {
				if (performance.now() > deadline || this.child.status) throw error;
				await sleep(100);
			}
		}
	}

	async close() {
		await this.request("shutdown", null);
		this.notify("exit", null);
		await this.child.succeed(10000);
	}
}

// ------------------------------------------------------------------------------------------------------------------- main

const SCENARIOS = [
	["capture", "Allocation, GC and span capture with Perfetto export"],
	["reconnect", "Abrupt disconnect and reconnect storm"],
	["stall", "Stalled consumer back pressure"],
	["crash", "Target killed mid-capture"],
	["churn", "Repeated session churn"],
	["reload", "LSP profiler across a live reload"],
];

async function main() {
	const opts = parseArgs(process.argv.slice(2));
	for (const name of opts.only ?? [])
		assert(SCENARIOS.some(([scenario]) => scenario === name), `Unknown scenario: ${name}`);
	const suite = new Suite(opts);
	const results = [];
	const started = performance.now();
	const interrupted = () => {
		for (const child of [...running]) child.kill();
		fs.rmSync(suite.scratch, { recursive: true, force: true });
		process.exit(130);
	};
	process.once("SIGINT", interrupted);
	process.once("SIGTERM", interrupted);
	try {
		const build = suite.haxeon("build-target", ["build", "--project", suite.manifest]);
		await build.succeed(180000);
		console.log(`[build] torture target in ${((performance.now() - started) / 1000).toFixed(1)} s`);
		for (const [name, title] of SCENARIOS) {
			if (opts.only && !opts.only.includes(name)) continue;
			const from = performance.now();
			const seconds = () => ((performance.now() - from) / 1000).toFixed(1);
			try {
				const note = await suite[name]();
				const leftover = processesNaming(suite.scratch);
				assert(leftover.length === 0, `processes left running:\n${leftover.join("\n")}`);
				results.push(true);
				console.log(`PASS ${name.padEnd(9)} ${seconds().padStart(5)} s  ${title}: ${note}`);
			} catch (error) {
				results.push(false);
				console.error(`FAIL ${name.padEnd(9)} ${seconds().padStart(5)} s  ${title}\n${error.stack ?? error}`);
				for (const child of [...running]) child.kill();
			}
		}
	} finally {
		await suite.close();
	}
	const failed = results.filter((passed) => !passed).length;
	console.log(
		`${failed ? "FAIL" : "PASS"}: profiler torture, ${results.length - failed}/${results.length} scenarios in ${((performance.now() - started) / 1000).toFixed(1)} s`,
	);
	process.exitCode = failed ? 1 : 0;
}

main().catch((error) => {
	console.error(error.stack ?? error);
	process.exitCode = 1;
});
