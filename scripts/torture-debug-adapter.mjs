#!/usr/bin/env node
/**
 * Debug adapter torture suite for `haxeon debug-adapter`, on Linux, Windows and macOS.
 *
 * Drives the adapter over real stdio DAP (Content-Length framing) with breakpoint churn, pipelined inspection bursts,
 * stepping and pause/continue storms, adversarial expressions and malformed input, several threads at one breakpoint, hot
 * reload while stopped, killed programs and vanished clients, and back-to-back sessions.
 *
 * Enforces 100% `request_seq` accounting (every request is answered exactly once, in time), no adapter crashes, no program
 * or adapter left running, no launch directory left behind, and a bounded resident size.
 *
 * Usage:
 *   node scripts/torture-debug-adapter.mjs
 *   node scripts/torture-debug-adapter.mjs --haxeon-bin PATH --verbose
 *   node scripts/torture-debug-adapter.mjs --only=churn,evaluate
 */

import { spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { performance } from "node:perf_hooks";
import { fileURLToPath } from "node:url";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const WINDOWS = process.platform === "win32";

const REQUEST_TIMEOUT_MS = 20_000;
/** A launch builds its project first. */
const LAUNCH_TIMEOUT_MS = 240_000;
const EVENT_TIMEOUT_MS = 20_000;
const EXIT_TIMEOUT_MS = 15_000;
const RSS_LIMIT_MB = 768;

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
];

const options = parseArgs(process.argv.slice(2));

function parseArgs(argv) {
	const opts = { haxeonBin: null, verbose: false, only: null };
	for (let i = 0; i < argv.length; i++) {
		const arg = argv[i];
		if (arg === "--haxeon-bin" && i + 1 < argv.length) opts.haxeonBin = path.resolve(argv[++i]);
		else if (arg.startsWith("--haxeon-bin=")) opts.haxeonBin = path.resolve(arg.slice("--haxeon-bin=".length));
		else if (arg.startsWith("--only=")) opts.only = arg.slice("--only=".length).split(",");
		else if (arg === "--verbose" || arg === "-v") opts.verbose = true;
		else if (arg === "--help" || arg === "-h") {
			console.log(
				[
					"Usage: node scripts/torture-debug-adapter.mjs [options]",
					"  --haxeon-bin PATH   The haxeon command (default: scripts/haxeon, on Windows out/sdk/bin/haxeon.exe)",
					"  --only=A,B          Run only the named sections",
					"  --verbose           Log every request, response and event",
				].join("\n"),
			);
			process.exit(0);
		} else throw new Error(`Unknown argument: ${arg}`);
	}
	return opts;
}

function haxeonCommand() {
	let bin = options.haxeonBin;
	if (!bin) {
		const candidates = WINDOWS
			? [path.join(REPO_ROOT, "out", "sdk", "bin", "haxeon.exe"), path.join(REPO_ROOT, "scripts", "haxeon.ps1")]
			: [path.join(REPO_ROOT, "scripts", "haxeon")];
		bin = candidates.find((candidate) => fs.existsSync(candidate));
		if (!bin) throw new Error(`No haxeon command; build one first (tried ${candidates.join(", ")})`);
	}
	return /\.ps1$/i.test(bin)
		? { command: "pwsh", prefix: ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", bin] }
		: { command: bin, prefix: [] };
}

const HAXEON = haxeonCommand();

/** The adapter itself among the processes of a session: the command it was started as, or the tool the launcher runs it in. */
const ADAPTER_COMMAND = /debug-adapter|DebugAdapterMain/;

// ---------------------------------------------------------------------------------------------------------------- utilities

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function check(condition, message) {
	if (!condition) throw new Error(message);
}

function equal(actual, expected, message) {
	const a = JSON.stringify(actual);
	const e = JSON.stringify(expected);
	if (a !== e) throw new Error(`${message}: expected ${e}, got ${a}`);
}

function withTimeout(promise, ms, what) {
	let timer;
	return Promise.race([
		promise,
		new Promise((_, reject) => {
			timer = setTimeout(() => reject(new Error(`Timed out after ${ms} ms waiting for ${what}`)), ms);
		}),
	]).finally(() => clearTimeout(timer));
}

const normalizeForMatch = (text) => (WINDOWS ? text.replaceAll("\\", "/").toLowerCase() : text);

/** The running processes: pid, parent, command line and resident kilobytes. */
function processTable() {
	if (process.platform === "linux") {
		const table = [];
		for (const name of fs.readdirSync("/proc")) {
			if (!/^\d+$/.test(name)) continue;
			try {
				const command = fs.readFileSync(`/proc/${name}/cmdline`, "utf8").split("\0").join(" ").trim();
				const status = fs.readFileSync(`/proc/${name}/status`, "utf8");
				table.push({
					pid: Number(name),
					parent: Number(/^PPid:\s+(\d+)/m.exec(status)?.[1] ?? 0),
					rssKb: Number(/^VmRSS:\s+(\d+)/m.exec(status)?.[1] ?? 0),
					zombie: /^State:\s+Z/m.test(status),
					command,
				});
			} catch {
				// it ended meanwhile
			}
		}
		return table;
	}
	const result = WINDOWS
		? spawnSync(
				"powershell",
				[
					"-NoProfile",
					"-Command",
					'Get-CimInstance Win32_Process | ForEach-Object { "$($_.ProcessId)`t$($_.ParentProcessId)`t$([int64]($_.WorkingSetSize / 1024))`t$($_.CommandLine)" }',
				],
				{ encoding: "utf8", maxBuffer: 64 * 1024 * 1024 },
			)
		: spawnSync("ps", ["-axo", "pid=,ppid=,rss=,command="], { encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
	if (result.status !== 0) throw new Error(`Could not list processes: ${result.stderr}`);
	return result.stdout
		.split(/\r?\n/)
		.filter(Boolean)
		.map((line) => {
			const match = WINDOWS ? /^(\d+)\t(\d+)\t(\d+)\t(.*)$/.exec(line) : /^\s*(\d+)\s+(\d+)\s+(\d+)\s+(.*)$/.exec(line);
			return match && { pid: Number(match[1]), parent: Number(match[2]), rssKb: Number(match[3]), command: match[4], zombie: false };
		})
		.filter(Boolean);
}

/** The processes whose command line names something under `directory`: the programs launched from it. */
function processesUnder(directory) {
	const needle = normalizeForMatch(directory);
	return processTable().filter((entry) => entry.pid !== process.pid && !entry.zombie && normalizeForMatch(entry.command).includes(needle));
}

function descendantsOf(pid, table = processTable()) {
	const found = [];
	// Windows can recycle an exited parent's PID into a descendant, forming a cycle in Win32_Process.
	const seen = new Set([pid]);
	const todo = [pid];
	while (todo.length) {
		const parent = todo.pop();
		for (const entry of table)
			if (entry.parent === parent && !seen.has(entry.pid)) {
				seen.add(entry.pid);
				found.push(entry);
				todo.push(entry.pid);
			}
	}
	return found;
}

function isAlive(pid) {
	try {
		process.kill(pid, 0);
	} catch {
		return false;
	}
	if (process.platform !== "linux") return true;
	try {
		return !/^State:\s+Z/m.test(fs.readFileSync(`/proc/${pid}/status`, "utf8"));
	} catch {
		return false;
	}
}

function groupAlive(pid) {
	try {
		process.kill(-pid, 0);
		return true;
	} catch {
		return false;
	}
}

async function waitUntil(predicate, ms, what) {
	const deadline = performance.now() + ms;
	while (!(await predicate())) {
		if (performance.now() > deadline) throw new Error(`Timed out after ${ms} ms waiting for ${what()}`);
		await sleep(50);
	}
}

const noProcessUnder = (directory, ms = EXIT_TIMEOUT_MS) => {
	let left = [];
	return waitUntil(
		() => (left = processesUnder(directory)).length === 0,
		ms,
		() => `processes to end: ${left.map((entry) => `${entry.pid} ${entry.command}`).join("; ")}`,
	);
};

// --------------------------------------------------------------------------------------------------------------- DAP client

const accounting = { sent: 0, answered: 0, succeeded: 0, refused: 0, events: 0 };
let peakRssKb = 0;

class Adapter {
	static live = new Set();

	constructor(root) {
		this.root = root;
		this.temporary = fs.mkdtempSync(path.join(root, "tmp-"));
		const env = {
			...process.env,
			TMPDIR: this.temporary,
			TEMP: this.temporary,
			TMP: this.temporary,
			// A compile server outlives the build it ran for, which the process accounting below would take for a leak.
			HAXEON_COMPILER_SERVER: "0",
		};
		if (WINDOWS) {
			const key = Object.keys(env).find((name) => name.toLowerCase() === "path") ?? "PATH";
			env[key] = `${path.join(REPO_ROOT, "out")};${env[key] ?? ""}`;
		}
		this.child = spawn(HAXEON.command, [...HAXEON.prefix, "debug-adapter"], {
			cwd: root,
			env,
			stdio: ["pipe", "pipe", "pipe"],
			detached: !WINDOWS,
			windowsHide: true,
		});
		this.sequence = 0;
		this.pending = new Map();
		this.events = [];
		this.waiters = [];
		this.violations = [];
		this.stderr = "";
		this.order = [];
		this.buffer = Buffer.alloc(0);
		this.closing = false;
		this.exit = null;
		this.exited = new Promise((resolve) => {
			this.child.on("exit", (code, signal) => {
				this.exit = { code, signal };
				resolve(this.exit);
			});
			this.child.on("error", (error) => {
				this.exit = { code: -1, signal: null, error };
				resolve(this.exit);
			});
		});
		this.child.stdin.on("error", () => {});
		this.child.stderr.on("data", (chunk) => {
			this.stderr = (this.stderr + chunk).slice(-16384);
		});
		this.child.stdout.on("data", (chunk) => this.receive(chunk));
		this.child.on("close", () => this.abort(`the adapter ended (${JSON.stringify(this.exit)})`));
		Adapter.live.add(this);
	}

	receive(chunk) {
		this.buffer = Buffer.concat([this.buffer, chunk]);
		for (;;) {
			const separator = this.buffer.indexOf("\r\n\r\n");
			if (separator < 0) return;
			const header = /^Content-Length: (\d+)$/i.exec(this.buffer.subarray(0, separator).toString());
			if (!header) {
				this.violations.push(`stdout holds something other than a DAP message: ${this.buffer.subarray(0, 200)}`);
				this.buffer = Buffer.alloc(0);
				return;
			}
			const end = separator + 4 + Number(header[1]);
			if (this.buffer.length < end) return;
			const message = JSON.parse(this.buffer.subarray(separator + 4, end).toString("utf8"));
			this.buffer = this.buffer.subarray(end);
			if (options.verbose) console.log(`  <- ${JSON.stringify(message).slice(0, 400)}`);
			if (message.type === "response") this.answer(message);
			else {
				accounting.events++;
				this.events.push(message);
				for (const waiter of [...this.waiters]) waiter();
			}
		}
	}

	answer(message) {
		const pending = this.pending.get(message.request_seq);
		if (!pending) {
			this.violations.push(`a response to no pending request: ${JSON.stringify(message)}`);
			return;
		}
		this.pending.delete(message.request_seq);
		clearTimeout(pending.timer);
		if (message.command !== pending.command)
			this.violations.push(`request ${message.request_seq} (${pending.command}) answered as ${message.command}`);
		accounting.answered++;
		if (message.success) accounting.succeeded++;
		else accounting.refused++;
		this.order.push(message.request_seq);
		pending.resolve(message);
	}

	abort(reason) {
		for (const pending of this.pending.values()) {
			clearTimeout(pending.timer);
			pending.reject(new Error(`Request ${pending.command} was never answered: ${reason}\n${this.stderr}`));
		}
		this.pending.clear();
		for (const waiter of [...this.waiters]) waiter();
	}

	write(body) {
		this.child.stdin.write(`Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`);
	}

	/** Sends a request; the response, whatever it says. */
	send(command, args, timeout = REQUEST_TIMEOUT_MS) {
		const seq = ++this.sequence;
		const body = JSON.stringify({ seq, type: "request", command, ...(args === undefined ? {} : { arguments: args }) });
		accounting.sent++;
		const answer = new Promise((resolve, reject) => {
			const timer = setTimeout(() => {
				this.pending.delete(seq);
				reject(new Error(`Request ${command} #${seq} was not answered in ${timeout} ms: ${JSON.stringify(args)}\n${this.stderr}`));
			}, timeout);
			this.pending.set(seq, { command, resolve, reject, timer });
		});
		// A request abandoned by a failing section is reported by that section.
		answer.catch(() => {});
		answer.seq = seq;
		if (options.verbose) console.log(`  -> ${body.slice(0, 400)}`);
		this.write(body);
		return answer;
	}

	/** The body of a request that must succeed. */
	async ok(command, args, timeout) {
		const response = await this.send(command, args, timeout);
		check(response.success, `${command} ${JSON.stringify(args)} failed: ${response.message}\n${this.output()}\n${this.stderr}`);
		return response.body;
	}

	/** The message of a request that must be refused. */
	async refused(command, args) {
		const response = await this.send(command, args);
		check(!response.success, `${command} ${JSON.stringify(args)} should be refused, answered ${JSON.stringify(response.body)}`);
		check(typeof response.message === "string" && response.message.length > 0, `${command} was refused without a message`);
		return response.message;
	}

	/** Takes the first event `match` accepts, waiting for one. */
	take(match, what, timeout = EVENT_TIMEOUT_MS) {
		return new Promise((resolve, reject) => {
			const done = (settle, value) => {
				clearTimeout(timer);
				this.waiters.splice(this.waiters.indexOf(look), 1);
				settle(value);
			};
			const look = () => {
				const index = this.events.findIndex(match);
				if (index >= 0) done(resolve, this.events.splice(index, 1)[0]);
				else if (this.exit) done(reject, new Error(`The adapter ended while waiting for ${what}\n${this.stderr}`));
			};
			const timer = setTimeout(
				() => done(reject, new Error(`No ${what} in ${timeout} ms; events: ${JSON.stringify(this.events).slice(-3000)}\n${this.stderr}`)),
				timeout,
			);
			this.waiters.push(look);
			look();
		});
	}

	event(name, timeout) {
		return this.take((message) => message.event === name, `${name} event`, timeout);
	}

	count(name) {
		return this.events.filter((message) => message.event === name).length;
	}

	output() {
		return this.events
			.filter((message) => message.event === "output")
			.map((message) => message.body.output)
			.join("");
	}

	/** The next stop, which must be at `line` of `file` for `reason`, where given. */
	async stop({ line, file, reason, name } = {}) {
		const stopped = await this.take((message) => message.event === "stopped" || message.event === "terminated", "stop");
		check(stopped.event === "stopped", `The program ended instead of stopping at ${file}:${line}\n${this.output()}`);
		if (reason) equal(stopped.body.reason, reason, "stop reason");
		const { threadId } = stopped.body;
		const { stackFrames } = await this.ok("stackTrace", { threadId });
		const frame = stackFrames[0];
		const where = JSON.stringify(stackFrames.slice(0, 4));
		if (file) check(frame.source?.name === file, `Stopped outside ${file}: ${where}`);
		if (line) check(frame.line === line, `Stopped at line ${frame.line}, not ${line}: ${where}`);
		if (name) check(frame.name.endsWith(name), `Stopped in ${frame.name}, not ${name}: ${where}`);
		return { threadId, frame, frames: stackFrames };
	}

	async evaluate(frame, expression) {
		return (await this.ok("evaluate", { frameId: frame.id, context: "watch", expression })).result;
	}

	/** The frame's locals and arguments, by name. */
	async locals(frame) {
		const { scopes } = await this.ok("scopes", { frameId: frame.id });
		const values = {};
		for (const scope of scopes) {
			if (scope.name !== "Locals" && scope.name !== "Arguments") continue;
			const { variables } = await this.ok("variables", { variablesReference: scope.variablesReference });
			for (const variable of variables) values[variable.name] = variable.value;
		}
		return values;
	}

	async breakpoints(source, lines) {
		const { breakpoints } = await this.ok("setBreakpoints", { source: { path: source }, breakpoints: lines.map((line) => ({ line })) });
		check(breakpoints.length === lines.length && breakpoints.every((point) => point.verified), `Breakpoints: ${JSON.stringify(breakpoints)}`);
		return breakpoints;
	}

	/** `initialize` and `launch` of the project in `cwd`; returns once the client may send breakpoints. */
	async launch(cwd, args = []) {
		await this.ok("initialize", { adapterID: "haxeon", linesStartAt1: true, columnsStartAt1: true, pathFormat: "path" });
		await this.ok("launch", { cwd, args }, LAUNCH_TIMEOUT_MS);
		await this.event("initialized");
	}

	sampleRss() {
		const table = processTable();
		const own = table.filter((entry) => entry.pid === this.child.pid);
		const total = [...own, ...descendantsOf(this.child.pid, table)]
			.filter((entry) => ADAPTER_COMMAND.test(entry.command))
			.reduce((sum, entry) => sum + entry.rssKb, 0);
		peakRssKb = Math.max(peakRssKb, total);
	}

	/** Ends the session and holds it to its account: every request answered, a clean exit and nothing left behind. */
	async close({ disconnect = true, projects = [] } = {}) {
		if (disconnect && !this.exit) await this.ok("disconnect", {});
		this.closing = true;
		this.child.stdin.end();
		await withTimeout(this.exited, EXIT_TIMEOUT_MS, "the adapter to exit");
		await this.verifyEnded(projects);
	}

	async verifyEnded(projects = []) {
		Adapter.live.delete(this);
		check(this.violations.length === 0, `Protocol violations: ${this.violations.join("\n")}`);
		check(this.pending.size === 0, `Unanswered requests: ${[...this.pending.values()].map((p) => p.command)}`);
		equal(this.exit.code, 0, `adapter exit code (signal ${this.exit.signal})\n${this.stderr}`);
		const crash = STDERR_CRASH_PATTERNS.find((pattern) => pattern.test(this.stderr));
		check(!crash, `The adapter's stderr reports a crash:\n${this.stderr}`);
		for (const project of projects) await noProcessUnder(project);
		// The adapter leads a process group of its own, which is empty once it and all it started have ended.
		if (!WINDOWS) await waitUntil(() => !groupAlive(this.child.pid), EXIT_TIMEOUT_MS, () => "the adapter's processes to end");
		// A build of the adapter's own tools writes there too; only the launch's directory is the adapter's to remove.
		const left = fs.readdirSync(this.temporary).filter((name) => name.startsWith("debug-launch-"));
		equal(left, [], "launch directories left behind");
	}

	kill() {
		Adapter.live.delete(this);
		if (this.exit) return;
		if (WINDOWS) spawnSync("taskkill", ["/T", "/F", "/PID", String(this.child.pid)], { stdio: "ignore" });
		else
			try {
				process.kill(-this.child.pid, "SIGKILL");
			} catch {}
	}
}

// ----------------------------------------------------------------------------------------------------------------- projects

/** A probe's source and the lines its `// @name` comments mark. */
function probe(root, name, source, settings = {}) {
	const directory = path.join(root, name);
	fs.mkdirSync(path.join(directory, "src"), { recursive: true });
	const file = path.join(directory, "src", `${name}.hx`);
	fs.writeFileSync(file, source);
	const manifest = Object.entries({ entry: name, sourceRoots: ["src"], ...settings })
		.map(([key, value]) => `${key} = ${JSON.stringify(value)}\n`)
		.join("");
	fs.writeFileSync(path.join(directory, "haxeon.toml"), `version = 1\n${manifest}\n[package]\nname = "torture_${name.toLowerCase()}"\n`);
	const lines = {};
	source.split("\n").forEach((text, index) => {
		for (const match of text.matchAll(/\/\/ @(\w+)/g)) lines[match[1]] = index + 1;
	});
	return { directory, file, name: `${name}.hx`, lines };
}

const CHURN_SOURCE = `import std.time.Clock;

class Node {
	public var value:Int;
	public var next:Null<Node>;

	public function new(value:Int) {
		this.value = value;
		this.next = null;
	}
}

class Churn {
	static function leaf(x:Int):Int {
		var doubled = x * 2; // @leaf
		return doubled; // @leafReturn
	}

	static function middle(x:Int):Int {
		var first = leaf(x); // @first
		var second = leaf(first); // @second
		return first + second; // @sum
	}

	static function main():Void {
		var args = std.process.Environment.arguments();
		var rounds = Int.parse(args[0]).unwrapOr(0);
		var spin = args.length > 1;
		var node = new Node(5);
		var list = [10, 20, 30];
		var twice = function(x:Int):Int {
			var result = x * 2;
			return result; // @twice
		};
		var fail = function(x:Int):Int {
			if (x >= 0)
				throw "failed";
			return x;
		};
		var total = 0;
		var i = 0;
		while (i < rounds || spin) {
			total += middle(i % 100); // @call
			total += 1; // @tick
			i++; // @advance
			if (spin && i % 1000 == 0)
				Clock.sleep(0.001);
		}
		if (rounds < 0)
			total += twice(fail(rounds));
		println(total + node.value + list.length + twice(0));
	}
}
`;

/** What \`Churn\` prints after \`rounds\` rounds: \`middle(x)\` is \`6x\`, and each round adds one more. */
function churnResult(rounds) {
	let total = 0;
	for (let i = 0; i < rounds; i++) total += 6 * (i % 100) + 1;
	return total + 5 + 3;
}

const THREADS_SOURCE = `import std.thread.Thread;

class Threads {
	static function tick(worker:Int, round:Int):Int {
		var marker = worker * 1000 + round;
		return marker; // @tick
	}

	static function work(worker:Int):Int {
		var total = 0;
		for (round in 0...6)
			total += tick(worker, round);
		return total;
	}

	static function main():Void {
		var first = Thread.spawn("torture.first", () -> work(1));
		var second = Thread.spawn("torture.second", () -> work(2));
		var third = Thread.spawn("torture.third", () -> work(3));
		var fourth = Thread.spawn("torture.fourth", () -> work(4));
		println(first.join() + second.join() + third.join() + fourth.join());
	}
}
`;

const RELOAD_VALUE = `function value():Int {
	var result = 41;
	return result; // @value
}
`;

// The patched version renames a local, adds two more and a function of its own, and moves the marked line down.
const RELOADED_VALUE = `function value():Int {
	var total = 42;
	var added = twofold(total);
	var label = "patched";
	return added - total; // @value
}

function twofold(amount:Int):Int {
	var twice = amount * 2;
	return twice; // @twofold
}
`;

const RELOAD_SOURCE = `import compiler.compilation.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import platform.HostFiles;
import std.code.LoadedModule;
import std.code.Patch;
import std.process.Environment;

class Reload {
	static function checkpoint(stage:String):Void {}

	static function main():Void {
		var compiler = new Compiler(Environment.arguments()[0]), path = Environment.arguments()[1];
		compiler.livePatching = true;
		// As a build for a debugger compiles: every call is a frame.
		compiler.options = new CompileOptions({inlining: false});
		compiler.update("Value.hx", HostFiles.readText(path));
		compiler.update("Main.hx", "function main():Int { return Value.value(); }");
		var initial = compiler.compile("Main");
		var loaded = LoadedModule.load(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(initial.artifact)).toBytes(),
			BackendArtifacts.hashLink(initial.artifact).runtimeIdentity).unwrap();
		var function_ = loaded.requireFunctionId("Value.value");
		checkpoint("loaded"); // @loaded
		var before = loaded.callInt(function_);
		// The source as it is now: the driver edited it while the program was stopped.
		compiler.update("Value.hx", HostFiles.readText(path));
		var changed = compiler.compile("Main");
		loaded.apply(new Patch(initial.revision, changed.revision, BackendArtifacts.hashLink(changed.artifact).patchBytes,
			changed.changedFunctions)).unwrap();
		checkpoint("patched"); // @patched
		var after = loaded.callInt(function_);
		loaded.dispose();
		LoadedModule.retryRetirements();
		println('$before -> $after'); // @end
	}
}
`;

// Three revisions of a file whose functions a patch moves without changing them. Each marked line names a function:
// `above` stays where it is in the second and moves up in the third, `stable` moves down and back, and `changed` is patched
// by the second and only moved by the third.
const SHIFT_FIRST = `function value():Int {
	return above(20) + changed() + stable(5);
}

function above(x:Int):Int {
	return x; // @above
}

function changed():Int {
	return 1; // @changed
}

function stable(x:Int):Int {
	var doubled = x * 2;
	return doubled; // @stable
}
`;
const SHIFT_SECOND = SHIFT_FIRST.replace("return 1;", "return 2;").replace("function stable", "// one\n// two\n// three\nfunction stable");
const SHIFT_THIRD = SHIFT_FIRST.replace("return 1;", "return 2;")
	.replace("return above(20)", "return 100 + above(20)")
	.replace("function changed", "// one\n// two\nfunction changed")
	// Two blank lines go with the two added, so \`stable\` is back on the line it was loaded at.
	.replace("}\n\nfunction above", "}\nfunction above")
	.replace("}\n\nfunction stable", "}\nfunction stable");

const SHIFT_SOURCE = RELOAD_SOURCE.replace("class Reload {", "class Shift {")
	.replace(/\t\tvar before = [\s\S]*println\('\$before -> \$after'\); \/\/ @end\n/, `\t\tvar results = [loaded.callInt(function_)];
\t\tvar revision = initial.revision;
\t\tfor (round in 0...2) {
\t\t\tcompiler.update("Value.hx", HostFiles.readText(path));
\t\t\tvar changed = compiler.compile("Main");
\t\t\tloaded.apply(new Patch(revision, changed.revision, BackendArtifacts.hashLink(changed.artifact).patchBytes,
\t\t\t\tchanged.changedFunctions)).unwrap();
\t\t\trevision = changed.revision;
\t\t\tcheckpoint("patched"); // @patched
\t\t\tresults.push(loaded.callInt(function_));
\t\t}
\t\tloaded.dispose();
\t\tLoadedModule.retryRetirements();
\t\tprintln(results.join(" -> "));
`);

// ----------------------------------------------------------------------------------------------------------------- sections

/** Breakpoints set, replaced and cleared over and over, before running and at stops: only those in force are hit. */
async function churn({ root, churnProbe: p }) {
	const adapter = new Adapter(root);
	await adapter.launch(p.directory, ["40"]);
	const { lines } = p;
	const candidates = [lines.leaf, lines.leafReturn, lines.sum, lines.tick, lines.advance, lines.call];
	const storm = [];
	for (let i = 0; i < 40; i++) {
		const set = i % 5 === 4 ? [] : [candidates[i % candidates.length], candidates[(i * 3 + 1) % candidates.length]];
		storm.push(adapter.breakpoints(p.file, [...new Set(set)]));
	}
	storm.push(adapter.breakpoints(p.file, [lines.tick]));
	await Promise.all(storm);
	await adapter.ok("configurationDone", {});
	let { threadId } = await adapter.stop({ file: p.name, line: lines.tick, reason: "breakpoint" });

	// Each stop replaces the set many times; the next stop must be the first line the last set reaches from here.
	const plan = [
		[lines.sum, lines.advance],
		[lines.leafReturn, lines.leafReturn],
		[lines.leafReturn, lines.leafReturn],
		[lines.sum, lines.sum],
		[lines.leaf, lines.leaf],
		[lines.tick, lines.tick],
		[lines.tick, lines.tick],
	];
	// `[sum, advance]` stops at `advance` first, which this round reaches before the next round's `sum`.
	plan[0] = [lines.advance, lines.advance];
	for (const [set, expected] of plan) {
		const replacements = [];
		for (let i = 0; i < 12; i++) replacements.push(adapter.breakpoints(p.file, [candidates[(i + set) % candidates.length]]));
		replacements.push(adapter.breakpoints(p.file, []));
		replacements.push(adapter.breakpoints(p.file, [set]));
		await Promise.all(replacements);
		await adapter.ok("continue", { threadId });
		({ threadId } = await adapter.stop({ file: p.name, line: expected, reason: "breakpoint" }));
	}

	// Setting the source breakpoints again leaves the function breakpoints in force.
	await adapter.breakpoints(p.file, []);
	const functions = await adapter.ok("setFunctionBreakpoints", { breakpoints: [{ name: "Churn.leaf" }] });
	check(functions.breakpoints[0].verified, `Function breakpoint: ${JSON.stringify(functions)}`);
	await adapter.breakpoints(p.file, [lines.advance]);
	await adapter.breakpoints(p.file, []);
	await adapter.ok("continue", { threadId });
	({ threadId } = await adapter.stop({ name: "Churn.leaf", reason: "breakpoint" }));

	await adapter.ok("setFunctionBreakpoints", { breakpoints: [] });
	await adapter.ok("continue", { threadId });
	await adapter.event("terminated");
	equal(adapter.count("stopped"), 0, "stops with no breakpoint set");
	equal((await adapter.event("exited")).body.exitCode, 0, "exit code");
	check(adapter.output().includes(String(churnResult(40))), `Program output: ${adapter.output()}`);
	await adapter.close({ projects: [p.directory] });
	return "88 replacements before running, 14 at each of 8 stops, no stale hit; function breakpoints outlive source ones";
}

/** Hundreds of inspection requests at one stop, none waiting for another: all answered, in order, with this stop's values. */
async function bursts({ root, churnProbe: p }) {
	const adapter = new Adapter(root);
	await adapter.launch(p.directory, ["10"]);
	await adapter.breakpoints(p.file, [p.lines.leafReturn]);
	await adapter.ok("configurationDone", {});
	const { threadId, frames } = await adapter.stop({ file: p.name, line: p.lines.leafReturn });
	equal(frames.slice(0, 3).map((frame) => frame.line), [p.lines.leafReturn, p.lines.first, p.lines.call], "the call stack");

	// Stack paging: `levels: 0` is all of it, and a start past the end is none of it.
	const all = (await adapter.ok("stackTrace", { threadId, levels: 0 })).stackFrames;
	equal(all.map((frame) => frame.line), frames.map((frame) => frame.line), "levels: 0");
	equal((await adapter.ok("stackTrace", { threadId, startFrame: 1, levels: 1 })).stackFrames.map((f) => f.line), [p.lines.first], "one level");
	equal((await adapter.ok("stackTrace", { threadId, startFrame: 500, levels: 5 })).stackFrames, [], "past the end");

	const scopes = [];
	for (const frame of frames.slice(0, 3)) {
		const { scopes: found } = await adapter.ok("scopes", { frameId: frame.id });
		scopes.push(found.find((scope) => scope.name === "Locals").variablesReference);
	}
	const requests = [];
	const expectations = [];
	const push = (command, args, verify) => {
		requests.push(adapter.send(command, args));
		expectations.push(verify);
	};
	const values = (body) => Object.fromEntries(body.variables.map((v) => [v.name, v.value]));
	for (let i = 0; i < 40; i++) {
		push("threads", {}, (body) => check(body.threads.some((thread) => thread.id === threadId), "the stopped thread is listed"));
		push("stackTrace", { threadId }, (body) => equal(body.stackFrames[0].line, p.lines.leafReturn, "stack top"));
		push("scopes", { frameId: frames[i % 3].id }, (body) => check(body.scopes.some((s) => s.name === "Locals"), "a Locals scope"));
		push("variables", { variablesReference: scopes[0] }, (body) => equal(values(body).doubled, "0", "doubled"));
		push("variables", { variablesReference: scopes[1] }, (body) => equal(values(body).x, "0", "x of middle"));
		push("variables", { variablesReference: scopes[2] }, (body) => equal(values(body).total, "0", "total of main"));
		push("evaluate", { frameId: frames[0].id, expression: `x + doubled + ${i}` }, (body) => equal(body.result, String(i), "evaluate top"));
		push("evaluate", { frameId: frames[2].id, expression: "node.value + list[1]" }, (body) => equal(body.result, "25", "evaluate main"));
	}
	const responses = await Promise.all(requests);
	responses.forEach((response, index) => {
		check(response.success, `Burst request ${index} failed: ${response.message}`);
		expectations[index](response.body);
	});
	const order = adapter.order.slice(-requests.length);
	equal(order, requests.map((request) => request.seq), "responses arrive in the order of the requests");
	adapter.sampleRss();
	await adapter.breakpoints(p.file, []);
	await adapter.ok("continue", { threadId });
	await adapter.event("terminated");
	await adapter.close({ projects: [p.directory] });
	return `${requests.length} pipelined inspections answered in order with correct values`;
}

/** Stepping in, over and out in a tight loop, and stepping requests fired at a program that is not stopped. */
async function stepping({ root, churnProbe: p }) {
	const adapter = new Adapter(root);
	await adapter.launch(p.directory, ["200"]);
	await adapter.breakpoints(p.file, [p.lines.call]);
	await adapter.ok("configurationDone", {});
	let { threadId } = await adapter.stop({ file: p.name, line: p.lines.call });
	await adapter.breakpoints(p.file, []);

	// `stepIn` stops at each expression of a line before the call it enters; `next` and `stepOut` leave the line.
	const step = async (command, line, name) => {
		let stop;
		for (let n = 0; n < (command === "stepIn" ? 6 : 1); n++) {
			const from = stop?.frame.line ?? (await adapter.ok("stackTrace", { threadId })).stackFrames[0].line;
			await adapter.ok(command, { threadId });
			stop = await adapter.stop({ file: p.name });
			threadId = stop.threadId;
			if (stop.frame.line !== from) break;
		}
		equal(stop.frame.line, line, `${command} line`);
		if (name) check(stop.frame.name.endsWith(name), `${command} stopped in ${stop.frame.name}, not ${name}`);
		return stop;
	};
	const { lines } = p;
	const rounds = 5;
	let steps = 0;
	for (let i = 0; i < rounds; i++) {
		await step("stepIn", lines.first, "Churn.middle");
		await step("stepIn", lines.leaf, "Churn.leaf");
		await step("next", lines.leafReturn);
		await step("stepOut", lines.first, "Churn.middle");
		await step("next", lines.second);
		await step("next", lines.sum);
		await step("stepOut", lines.call, "Churn.main");
		await step("next", lines.tick);
		await step("next", lines.advance);
		// over the loop's condition and the spin check, back to the call
		let line = 0;
		for (let n = 0; n < 4 && line !== lines.call; n++) {
			await adapter.ok("next", { threadId });
			line = (await adapter.stop({ file: p.name })).frame.line;
			steps++;
		}
		equal(line, lines.call, "next returns to the call in the loop");
		steps += 9;
	}

	// A continue pipelined behind a step goes on from where the step ends, here to the breakpoint a round later.
	await adapter.breakpoints(p.file, [lines.call]);
	const both = [adapter.send("next", { threadId }), adapter.send("continue", { threadId })];
	for (const response of await Promise.all(both)) check(response.success, `next then continue: ${response.message}`);
	await adapter.event("stopped");
	({ threadId } = await adapter.stop({ file: p.name, line: lines.call }));
	await adapter.breakpoints(p.file, []);
	// A step pipelined behind a continue finds the program running.
	const resumed = adapter.send("continue", { threadId });
	const late = [
		adapter.send("next", { threadId }),
		adapter.send("stepIn", { threadId }),
		adapter.send("stepOut", { threadId }),
	];
	check((await resumed).success, "continue");
	for (const response of await Promise.all(late)) check(!response.success, `A step of a running program was accepted: ${JSON.stringify(response)}`);
	await adapter.event("terminated");
	equal(adapter.count("stopped"), 0, "stops after the last continue");
	check(adapter.output().includes(String(churnResult(200))), `Stepping changed what the program computes: ${adapter.output()}`);
	await adapter.close({ projects: [p.directory] });
	return `${steps} steps through nested calls, steps of a running program refused, result unchanged`;
}

/** Pause and continue as fast as they can be sent, and breakpoints changed under a running program. */
async function pausing({ root, churnProbe: p }) {
	const adapter = new Adapter(root);
	await adapter.launch(p.directory, ["0", "spin"]);
	await adapter.ok("configurationDone", {});
	const pause = async () => {
		await adapter.ok("pause", { threadId: 0 });
		const stopped = await adapter.take((m) => m.event === "stopped" && m.body.allThreadsStopped !== false, "pause stop");
		equal(stopped.body.reason, "paused", "pause reason");
		const { stackFrames } = await adapter.ok("stackTrace", { threadId: stopped.body.threadId });
		check(stackFrames.length > 0, "a paused program has a stack");
		return stopped.body.threadId;
	};
	let threadId = await pause();
	// a pause while the VM is still starting has no frame of the program to step from
	while ((await adapter.ok("stackTrace", { threadId })).totalFrames === 0) {
		await adapter.ok("continue", { threadId });
		await sleep(50);
		threadId = await pause();
	}
	for (let i = 0; i < 15; i++) {
		await adapter.ok("continue", { threadId });
		if (i % 3 === 0) await sleep(5);
		threadId = await pause();
	}
	// continue and pause in one write: the pause must still be heard
	for (let i = 0; i < 15; i++) {
		const resumed = adapter.send("continue", { threadId });
		threadId = await pause();
		check((await resumed).success, "continue");
	}
	// pausing a paused program, and stepping from wherever a pause left it
	await adapter.ok("pause", { threadId });
	await adapter.ok("next", { threadId });
	({ threadId } = await adapter.stop({}));

	// Breakpoints set and cleared under the running program, each set of which then takes effect.
	for (let i = 0; i < 6; i++) {
		await adapter.ok("continue", { threadId });
		const toggles = [];
		for (let n = 0; n < 6; n++) toggles.push(adapter.breakpoints(p.file, n % 2 === 0 ? [p.lines.leaf] : []));
		await Promise.all(toggles);
		await adapter.breakpoints(p.file, [p.lines.tick]);
		// one of those set may have stopped it on the way, and only there
		if (adapter.count("stopped") > 0) {
			equal(adapter.count("stopped"), 1, "one stop");
			({ threadId } = await adapter.stop({ file: p.name, line: p.lines.leaf, reason: "breakpoint" }));
			await adapter.ok("continue", { threadId });
		}
		({ threadId } = await adapter.stop({ file: p.name, line: p.lines.tick, reason: "breakpoint" }));
		equal(await adapter.evaluate((await adapter.ok("stackTrace", { threadId })).stackFrames[0], "node.value"), "5", "state after pausing");
		await adapter.breakpoints(p.file, []);
	}
	adapter.sampleRss();
	await adapter.close({ projects: [p.directory] });
	return "30 pause/continue cycles (15 in one write) and 6 rounds of breakpoints changed while running";
}

/** Expressions and requests that are wrong in every way: refused with a message, and the session goes on as before. */
async function evaluate({ root, churnProbe: p }) {
	const adapter = new Adapter(root);
	await adapter.launch(p.directory, ["5"]);
	await adapter.breakpoints(p.file, [p.lines.tick]);
	await adapter.ok("configurationDone", {});
	const { threadId, frame } = await adapter.stop({ file: p.name, line: p.lines.tick });
	const sane = async () => equal(await adapter.evaluate(frame, "node.value + list[2] + i"), "35", "the session still evaluates");
	await sane();

	const wrong = [
		"",
		"(",
		"1 +",
		"node..value",
		"'unterminated",
		"0x",
		"1 ? 2",
		"}{",
		"nothing",
		"node.nothing",
		"node.next.value",
		"node.next.next.next",
		"node[0]",
		"list.value.value",
		"node.nothing()",
		"twice(1, 2, 3)",
		"twice(node)",
		"@d123",
		"@nothing",
		"1 % nothing",
		"node + 1",
		"if",
		"(".repeat(20000) + "1" + ")".repeat(20000),
		"-".repeat(50000) + "1",
		"1" + "+1".repeat(50000),
		"node" + ".next".repeat(5000),
	];
	for (const expression of wrong) {
		const response = await adapter.send("evaluate", { frameId: frame.id, context: "watch", expression });
		// hovering a keyword, and division by zero, have answers
		if (expression === "if" && response.success) continue;
		check(!response.success, `evaluate ${expression.slice(0, 60)} answered ${JSON.stringify(response.body).slice(0, 200)}`);
		check(response.message?.length > 0, "a refusal says why");
	}
	await sane();
	for (const expression of ["1 / 0", "-1 / 0", "0 / 0", "7 % 0", "list[100]", "list[-1]", "node?.next?.value", "true || nothing"]) {
		const response = await adapter.send("evaluate", { frameId: frame.id, context: "watch", expression });
		check(typeof response.success === "boolean", `evaluate ${expression}`);
	}
	await sane();

	// Calls run in the program: one that returns, one that throws, and one that runs into a breakpoint.
	equal(await adapter.evaluate(frame, "twice(21)"), "42", "a call");
	const thrown = await adapter.refused("evaluate", { frameId: frame.id, expression: "fail(1)" });
	check(/threw/.test(thrown), `a call that throws: ${thrown}`);
	await sane();
	await adapter.breakpoints(p.file, [p.lines.tick, p.lines.twice]);
	const inside = await adapter.send("evaluate", { frameId: frame.id, expression: "twice(4)" });
	// the breakpoint inside does not stop it
	check(inside.success && inside.body.result === "8", `a call through a breakpoint: ${JSON.stringify(inside)}`);
	await sane();
	await adapter.breakpoints(p.file, [p.lines.tick]);

	for (const frameId of [-1, 999999]) {
		await adapter.refused("evaluate", { frameId, expression: "i" });
		await adapter.refused("scopes", { frameId });
		await adapter.refused("stepInTargets", { frameId });
	}
	await adapter.refused("stackTrace", { threadId: 987654 });
	await adapter.refused("next", { threadId: 987654 });
	await adapter.refused("stepIn", { threadId: 987654 });
	await adapter.refused("variables", { variablesReference: 987654 });
	await adapter.refused("variables", { variablesReference: -1 });
	await adapter.refused("source", { sourceReference: 987654 });
	await adapter.refused("exceptionInfo", { threadId });
	await adapter.refused("setVariable", { variablesReference: 987654, name: "i", value: "1" });
	await adapter.refused("setBreakpoints", {});
	await adapter.refused("setBreakpoints", undefined);
	await adapter.refused("launch", { cwd: p.directory, args: ["1"] });
	await adapter.refused("noSuchRequest", {});
	const { scopes } = await adapter.ok("scopes", { frameId: frame.id });
	const locals = scopes.find((scope) => scope.name === "Locals").variablesReference;
	await adapter.refused("setVariable", { variablesReference: locals, name: "i", value: "((" });
	await adapter.refused("setVariable", { variablesReference: locals, name: "nothing", value: "1" });
	await adapter.refused("setVariable", { variablesReference: locals, name: "i", value: "'text'" });

	// Messages that are no requests: the framing holds, so the next request is answered.
	for (const garbage of ["{not json", "", "[1,2,3]", "null", '{"type":"request"}'.slice(0, 10), '"text"', "{}"]) adapter.write(garbage);
	await sane();

	await adapter.breakpoints(p.file, []);
	await adapter.ok("continue", { threadId });
	await adapter.event("terminated");
	equal((await adapter.event("exited")).body.exitCode, 0, "exit code");
	check(adapter.output().includes(String(churnResult(5))), `Evaluating changed what the program computes: ${adapter.output()}`);
	await adapter.refused("evaluate", { expression: "1" });
	await adapter.refused("stackTrace", { threadId });
	await adapter.close({ projects: [p.directory] });
	return `${wrong.length} bad expressions, bad ids and malformed messages refused; calls that throw or hit a breakpoint survive`;
}

/** Four threads through one breakpoint, each stop inspecting every thread with its requests pipelined. */
async function threads({ root, threadsProbe: p }) {
	const adapter = new Adapter(root);
	await adapter.launch(p.directory);
	await adapter.breakpoints(p.file, [p.lines.tick]);
	await adapter.ok("configurationDone", {});
	const hits = [];
	let inspected = 0;
	for (;;) {
		const message = await adapter.take((m) => m.event === "stopped" || m.event === "terminated", "stop");
		if (message.event === "terminated") break;
		const { threadId } = message.body;
		const { threads: listed } = await adapter.ok("threads", {});
		const workers = listed.filter((thread) => thread.name.startsWith("torture."));
		check(listed.some((thread) => thread.id === threadId), "the stopped thread is listed");
		// every worker's stack first, then every frame's scopes: a frame id names its thread
		const stacks = await Promise.all(workers.map((thread) => adapter.ok("stackTrace", { threadId: thread.id })));
		const framesIn = stacks.map((stack) => stack.stackFrames.find((frame) => frame.name.endsWith("Threads.work")));
		const answers = await Promise.all(
			framesIn.map((frame) => (frame ? adapter.ok("evaluate", { frameId: frame.id, expression: "worker" }) : null)),
		);
		const names = ["first", "second", "third", "fourth"];
		answers.forEach((answer, index) => {
			if (!answer) return;
			const expected = names.indexOf(workers[index].name.split(/[.:]/)[1]) + 1;
			equal(answer.result, String(expected), `worker of ${workers[index].name}`);
			inspected++;
		});
		const { stackFrames } = await adapter.ok("stackTrace", { threadId });
		equal(stackFrames[0].line, p.lines.tick, "the stopped thread's line");
		hits.push(Number(await adapter.evaluate(stackFrames[0], "marker")));
		await adapter.ok("continue", { threadId });
	}
	const expected = [1, 2, 3, 4].flatMap((worker) => [0, 1, 2, 3, 4, 5].map((round) => worker * 1000 + round));
	equal(hits.sort((a, b) => a - b), expected, "every hit of every thread, once");
	check(inspected >= hits.length, `Other threads were inspected ${inspected} times`);
	check(adapter.output().includes("60060"), `Program output: ${adapter.output()}`);
	await adapter.close({ projects: [p.directory] });
	return `${hits.length} hits from 4 threads, none lost or doubled, ${inspected} inspections across threads`;
}

/** A source edited while the program is stopped, patched in when it goes on: the breakpoint moves to the new code. */
async function hotReload({ root, reloadProbe: p }) {
	const value = path.join(p.directory, "src", "Value.hx");
	const first = RELOAD_VALUE;
	const second = RELOADED_VALUE;
	fs.writeFileSync(value, first);
	const valueLine = first.split("\n").findIndex((line) => line.includes("// @value")) + 1;
	const adapter = new Adapter(root);
	await adapter.launch(p.directory, [path.join(REPO_ROOT, "stdlib"), value]);
	await adapter.breakpoints(p.file, [p.lines.loaded, p.lines.patched]);
	await adapter.ok("configurationDone", {});
	let { threadId } = await adapter.stop({ file: p.name, line: p.lines.loaded });
	await adapter.breakpoints(value, [valueLine]);
	await adapter.ok("continue", { threadId });
	let frame;
	({ threadId, frame } = await adapter.stop({ file: "Value.hx", line: valueLine }));
	equal(await adapter.evaluate(frame, "result"), "41", "before the edit");
	await adapter.breakpoints(value, [valueLine]);
	fs.writeFileSync(value, second);
	const { stackFrames } = await adapter.ok("stackTrace", { threadId });
	check(stackFrames[0].source.presentationHint === "deemphasize", `An edited source is marked: ${JSON.stringify(stackFrames[0])}`);
	await adapter.ok("continue", { threadId });
	({ threadId } = await adapter.stop({ file: p.name, line: p.lines.patched }));
	await adapter.take((m) => m.event === "module" && m.body.reason === "changed", "module change");
	await adapter.ok("continue", { threadId });
	// The breakpoint was asked for on a line, which the new code has: it stops there, not at the old instruction.
	({ threadId, frame } = await adapter.stop({ file: "Value.hx", line: valueLine }));
	equal(await adapter.locals(frame), { total: "42" }, "the patched function's locals at its second line");
	for (const name of ["result", "added", "label"]) await adapter.refused("evaluate", { frameId: frame.id, context: "watch", expression: name });

	await adapter.ok("stepIn", { threadId });
	({ threadId, frame } = await adapter.stop({ name: "twofold" }));
	equal(await adapter.evaluate(frame, "amount"), "42", "the added function's argument");
	await adapter.ok("next", { threadId });
	({ threadId, frame } = await adapter.stop({ file: "Value.hx", name: "twofold" }));
	equal(await adapter.locals(frame), { amount: "42", twice: "84" }, "the added function's locals");
	await adapter.ok("stepOut", { threadId });
	// Returning from `twofold(total)` lands either still on the call's line (when the JIT emits post-call
	// code such as x86-64's debug frame write or a register move) or directly on the next line (when the
	// return register already holds `added`, as on ARM64); in the first case one `next` steps past the call.
	({ threadId, frame } = await adapter.stop({ file: "Value.hx", name: "Value.value" }));
	check(
		frame.line === valueLine || frame.line === valueLine + 1,
		`stepOut stopped at line ${frame.line}, not ${valueLine} or ${valueLine + 1}: ${JSON.stringify(frame)}`,
	);
	if (frame.line === valueLine) {
		await adapter.ok("next", { threadId });
		({ threadId, frame } = await adapter.stop({ file: "Value.hx", line: valueLine + 1 }));
	}
	equal(await adapter.locals(frame), { total: "42", added: "84" }, "after the step out and over the call's line");

	const returnLine = second.split("\n").findIndex((line) => line.includes("// @value")) + 1;
	await adapter.breakpoints(value, [returnLine]);
	await adapter.ok("continue", { threadId });
	({ threadId, frame } = await adapter.stop({ file: "Value.hx", line: returnLine }));
	equal(await adapter.locals(frame), { total: "42", added: "84", label: '"patched"' }, "locals added by the patch");
	equal(await adapter.evaluate(frame, "added - total"), "42", "an expression over them");
	await adapter.ok("continue", { threadId });
	await adapter.event("terminated");
	equal((await adapter.event("exited")).body.exitCode, 0, `exit code\n${adapter.output()}`);
	check(adapter.output().includes("41 -> 42"), `Program output: ${adapter.output()}`);
	adapter.sampleRss();
	await adapter.close({ projects: [p.directory] });
	return "edited while stopped, patched on resume; renamed and added locals, and an added function's, read in the new code";
}

/** Functions a reload moves without changing are where the file has them: breakpoints, stack frames and locals. */
async function hotReloadShift({ root, shiftProbe: p }) {
	const value = path.join(p.directory, "src", "Value.hx");
	const lineIn = (source, mark) => source.split("\n").findIndex((line) => line.includes(`// @${mark}`)) + 1;
	fs.writeFileSync(value, SHIFT_FIRST);
	const adapter = new Adapter(root);
	await adapter.launch(p.directory, [path.join(REPO_ROOT, "stdlib"), value]);
	await adapter.breakpoints(p.file, [p.lines.loaded, p.lines.patched]);
	await adapter.ok("configurationDone", {});
	let { threadId } = await adapter.stop({ file: p.name, line: p.lines.loaded });
	fs.writeFileSync(value, SHIFT_SECOND);
	for (const [revision, source] of [[2, SHIFT_SECOND], [3, SHIFT_THIRD]]) {
		await adapter.ok("continue", { threadId });
		({ threadId } = await adapter.stop({ file: p.name, line: p.lines.patched }));
		// \`value\` calls them in this order.
		const marks = ["above", "changed", "stable"];
		await adapter.breakpoints(value, marks.map((mark) => lineIn(source, mark)));
		for (const mark of marks) {
			await adapter.ok("continue", { threadId });
			let frame;
			({ threadId, frame } = await adapter.stop({ file: "Value.hx", line: lineIn(source, mark), name: mark }));
			check(frame.source.presentationHint !== "deemphasize", `${mark} at revision ${revision} is stale: ${JSON.stringify(frame)}`);
			if (mark === "stable") equal(await adapter.locals(frame), { x: "5", doubled: "10" }, `locals at revision ${revision}`);
		}
		await adapter.breakpoints(value, []);
		if (revision === 2) fs.writeFileSync(value, SHIFT_THIRD);
	}
	await adapter.ok("continue", { threadId });
	await adapter.event("terminated");
	equal((await adapter.event("exited")).body.exitCode, 0, `exit code\n${adapter.output()}`);
	check(adapter.output().includes("31 -> 32 -> 132"), `Program output: ${adapter.output()}`);
	adapter.sampleRss();
	await adapter.close({ projects: [p.directory] });
	return "unchanged functions a patch moved, back and forth, and one patched before: breakpoints, frames and locals follow";
}

/** A session stopped at a breakpoint of the spinning program. */
async function stoppedSession(root, p) {
	const adapter = new Adapter(root);
	await adapter.launch(p.directory, ["0", "spin"]);
	await adapter.breakpoints(p.file, [p.lines.tick]);
	await adapter.ok("configurationDone", {});
	const stop = await adapter.stop({ file: p.name, line: p.lines.tick });
	return { adapter, ...stop };
}

function targetOf(directory) {
	const targets = processesUnder(directory).filter((entry) => !ADAPTER_COMMAND.test(entry.command));
	check(targets.length === 1, `Expected one program, found ${JSON.stringify(targets)}`);
	return targets[0].pid;
}

/** The program killed from outside, stopped and running: the adapter says so and goes on answering. */
async function targetKill({ root, churnProbe: p }) {
	for (const running of [false, true]) {
		const { adapter, threadId } = await stoppedSession(root, p);
		const pid = targetOf(p.directory);
		if (running) {
			await adapter.breakpoints(p.file, []);
			await adapter.ok("continue", { threadId });
			await sleep(100);
		}
		process.kill(pid, "SIGKILL");
		await adapter.event("exited", 10_000);
		await adapter.event("terminated", 10_000);
		equal((await adapter.ok("threads", {})).threads, [], "no threads of a program that ended");
		await adapter.refused("stackTrace", { threadId });
		await adapter.close({ projects: [p.directory] });
	}
	return "killed while stopped and while running: exited and terminated reported";
}

/** The client gone without a word: the adapter ends, and with it the program it launched. */
async function clientGone({ root, churnProbe: p }) {
	// stdin closed at a stop
	let { adapter } = await stoppedSession(root, p);
	adapter.child.stdin.end();
	await withTimeout(adapter.exited, EXIT_TIMEOUT_MS, "the adapter to exit on end of input");
	await adapter.verifyEnded([p.directory]);

	// both pipes gone while requests are in flight, as a crashed editor leaves them
	let threadId;
	({ adapter, threadId } = await stoppedSession(root, p));
	adapter.closing = true;
	for (let i = 0; i < 200; i++) adapter.write(JSON.stringify({ seq: 10_000 + i, type: "request", command: "stackTrace", arguments: { threadId } }));
	adapter.child.stdout.removeAllListeners("data");
	adapter.child.stdout.destroy();
	adapter.child.stdin.end();
	await withTimeout(adapter.exited, EXIT_TIMEOUT_MS, "the adapter to exit when the client vanishes");
	await noProcessUnder(p.directory);
	Adapter.live.delete(adapter);

	// disconnect and end of input during the build: every request is still answered
	for (const how of ["disconnect", "end of input"]) {
		const building = new Adapter(root);
		await building.ok("initialize", { adapterID: "haxeon" });
		const launch = building.send("launch", { cwd: p.directory, args: ["1"] }, LAUNCH_TIMEOUT_MS);
		if (how === "disconnect") {
			const disconnect = building.send("disconnect", {});
			const [launched, disconnected] = await Promise.all([launch, disconnect]);
			check(!launched.success, "a launch cut short is refused");
			check(disconnected.success, "disconnect during the build");
			await building.close({ disconnect: false, projects: [p.directory] });
		} else {
			building.child.stdin.end();
			await withTimeout(building.exited, EXIT_TIMEOUT_MS, "the adapter to exit during the build");
			check(!(await launch).success, "a launch cut short is refused");
			await building.verifyEnded([p.directory]);
		}
	}
	return "end of input at a stop and during a build, and a vanished client: adapter and program ended";
}

/** The adapter itself killed: the program it launched does not outlive it. */
async function adapterKill({ root, churnProbe: p }) {
	if (process.platform === "darwin") return "skipped on macOS, which has no way to tie a program to its tracer";
	const { adapter } = await stoppedSession(root, p);
	const adapters = [adapter.child.pid, ...descendantsOf(adapter.child.pid).filter((e) => ADAPTER_COMMAND.test(e.command)).map((e) => e.pid)];
	const innermost = adapters[adapters.length - 1];
	process.kill(innermost, "SIGKILL");
	await withTimeout(adapter.exited, EXIT_TIMEOUT_MS, "the killed adapter");
	await noProcessUnder(p.directory);
	check(!isAlive(innermost), "the adapter is gone");
	Adapter.live.delete(adapter);
	return "the program ends with a killed adapter";
}

async function freePort() {
	const server = net.createServer();
	await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
	const { port } = server.address();
	await new Promise((resolve) => server.close(resolve));
	return port;
}

/** Disconnecting from a program the adapter attached to, stopped and running: it goes on, without traps, to its end. */
async function detach({ root, churnProbe: p }) {
	for (const running of [false, true]) {
		const port = await freePort();
		const planFile = path.join(root, "attach-plan.json");
		const built = spawnSync(HAXEON.command, [...HAXEON.prefix, "run", "--launch-plan", planFile, "--debug-port", String(port), "--", "3000"], {
			cwd: p.directory,
			env: { ...process.env, HAXEON_COMPILER_SERVER: "0" },
			encoding: "utf8",
			timeout: LAUNCH_TIMEOUT_MS,
		});
		equal(built.status, 0, `haxeon run --launch-plan: ${built.stdout}${built.stderr}`);
		const plan = JSON.parse(fs.readFileSync(planFile, "utf8"));
		let command = plan.command;
		let args = plan.arguments;
		if (process.platform === "linux") {
			// Yama lets only a parent trace a process unless the process says otherwise.
			const permit = "import ctypes,os,sys\nctypes.CDLL(None).prctl(0x59616d61, ctypes.c_ulong(-1), 0, 0, 0)\nos.execv(sys.argv[1], sys.argv[1:])";
			args = ["-I", "-c", permit, command, ...args];
			command = "python3";
		}
		const target = spawn(command, args, { cwd: plan.cwd, env: { ...process.env, ...plan.environment }, stdio: ["ignore", "pipe", "pipe"] });
		let output = "";
		target.stdout.on("data", (chunk) => (output += chunk));
		target.stderr.on("data", (chunk) => (output += chunk));
		const ended = new Promise((resolve) => target.on("exit", (code, signal) => resolve({ code, signal })));
		const adapter = new Adapter(root);
		try {
			await adapter.ok("initialize", { adapterID: "haxeon" });
			await adapter.ok("attach", { cwd: p.directory, port, program: plan.program });
			await adapter.event("initialized");
			await adapter.breakpoints(p.file, [p.lines.tick, p.lines.leaf]);
			await adapter.ok("configurationDone", {});
			const { threadId } = await adapter.stop({ file: p.name });
			if (running) {
				await adapter.breakpoints(p.file, [p.lines.sum]);
				await adapter.ok("continue", { threadId });
			}
			await adapter.close();
			const finished = await withTimeout(ended, EXIT_TIMEOUT_MS, "the detached program to finish").catch((error) => {
				let state = "";
				if (process.platform === "linux")
					for (const task of fs.readdirSync(`/proc/${target.pid}/task`)) {
						const status = fs.readFileSync(`/proc/${target.pid}/task/${task}/status`, "utf8");
						state += `\n  thread ${task}: ${/^State:.*$/m.exec(status)[0]}, ${/^TracerPid:.*$/m.exec(status)[0]}, wchan ${fs.readFileSync(`/proc/${target.pid}/task/${task}/wchan`, "utf8")}`;
					}
				throw new Error(`${error.message} (${running ? "running" : "stopped"})${state}\n${output}`);
			});
			equal(finished, { code: 0, signal: null }, `detached program: ${output}`);
			check(output.includes(String(churnResult(3000))), `Detached program output: ${output}`);
		} finally {
			target.kill("SIGKILL");
		}
	}
	return "disconnect from an attached program, stopped and running: it finishes correctly";
}

/** Session after session: each ends by itself and leaves nothing, and the adapter's size stays bounded. */
async function sessions({ root, churnProbe: p }) {
	const count = 6;
	for (let i = 0; i < count; i++) {
		const adapter = new Adapter(root);
		await adapter.launch(p.directory, [String(3 + i)]);
		await adapter.breakpoints(p.file, [p.lines.tick]);
		await adapter.ok("configurationDone", {});
		const { threadId, frame } = await adapter.stop({ file: p.name, line: p.lines.tick });
		equal(await adapter.evaluate(frame, "i"), "0", "first round");
		if (i === 0) adapter.sampleRss();
		if (i % 2 === 0) {
			await adapter.breakpoints(p.file, []);
			await adapter.ok("continue", { threadId });
			await adapter.event("terminated");
		}
		await adapter.close({ projects: [p.directory] });
	}
	return `${count} sessions, ended by the program and by disconnect`;
}

// ------------------------------------------------------------------------------------------------------------------- runner

const SECTIONS = [
	["churn", "Launch and breakpoint churn", churn],
	["bursts", "Pipelined inspection bursts", bursts],
	["stepping", "Stepping storm", stepping],
	["pausing", "Pause and continue storm", pausing],
	["evaluate", "Adversarial evaluate and requests", evaluate],
	["threads", "Multi-thread contention", threads],
	["hotReload", "Hot reload while stopped", hotReload],
	["hotReloadShift", "Functions a reload moves", hotReloadShift],
	["targetKill", "Killed program", targetKill],
	["clientGone", "Vanished client", clientGone],
	["adapterKill", "Killed adapter", adapterKill],
	["detach", "Detaching from an attached program", detach],
	["sessions", "Repeated sessions", sessions],
];

async function main() {
	// realpath: a temporary directory may be named through a link, or on Windows by its short name
	const root = fs.realpathSync.native(fs.mkdtempSync(path.join(os.tmpdir(), "torture-dap-")));
	const failures = [];
	const started = performance.now();
	try {
		const context = {
			root,
			// these step through every function and break on bare returns, which inlining leaves no code of
			churnProbe: probe(root, "Churn", CHURN_SOURCE, { nullSafety: "off", inline: false }),
			threadsProbe: probe(root, "Threads", THREADS_SOURCE, { inline: false }),
			// The probe builds the compiler, whose sources are built as the compiler's own build does.
			reloadProbe: probe(root, "Reload", RELOAD_SOURCE, { sourceRoots: ["src", path.join(REPO_ROOT, "src")], nullSafety: "off" }),
			shiftProbe: probe(root, "Shift", SHIFT_SOURCE, { sourceRoots: ["src", path.join(REPO_ROOT, "src")], nullSafety: "off" }),
		};
		const selected = SECTIONS.filter(([key]) => !options.only || options.only.includes(key));
		check(selected.length > 0, `No section named ${options.only}; there are ${SECTIONS.map(([key]) => key)}`);

		// The first use of a checkout compiles the adapter and the compiler, which no request's deadline should cover.
		const warmStart = performance.now();
		const warm = new Adapter(root);
		await warm.ok("initialize", { adapterID: "haxeon" }, LAUNCH_TIMEOUT_MS);
		await warm.launch(context.churnProbe.directory, ["0"]);
		await warm.ok("configurationDone", {});
		await warm.event("terminated");
		await warm.close({ projects: [context.churnProbe.directory] });
		console.log(`[warmup] adapter and first build ready in ${seconds(warmStart)}`);

		for (const [key, title, section] of selected) {
			const start = performance.now();
			try {
				const summary = await section(context);
				console.log(`[PASS] ${title} (${seconds(start)}): ${summary}`);
			} catch (error) {
				failures.push(key);
				console.log(`[FAIL] ${title} (${seconds(start)}): ${error.stack ?? error}`);
				for (const adapter of Adapter.live) adapter.kill();
				for (const entry of processesUnder(root))
					try {
						process.kill(entry.pid, "SIGKILL");
					} catch {}
			}
		}
		if (failures.length === 0) await noProcessUnder(root);
		if (peakRssKb > RSS_LIMIT_MB * 1024) {
			failures.push("rss");
			console.log(`[FAIL] The adapter grew to ${Math.round(peakRssKb / 1024)} MB, over ${RSS_LIMIT_MB} MB`);
		}
	} finally {
		for (const adapter of Adapter.live) adapter.kill();
		for (const entry of processesUnder(root))
			try {
				process.kill(entry.pid, "SIGKILL");
			} catch {}
		fs.rmSync(root, { recursive: true, force: true, maxRetries: 20, retryDelay: 250 });
	}
	console.log(
		`[accounting] ${accounting.sent} requests, ${accounting.answered} answered (${accounting.succeeded} succeeded, ` +
			`${accounting.refused} refused), ${accounting.events} events; adapter peak RSS ${Math.round(peakRssKb / 1024)} MB`,
	);
	console.log(failures.length ? `FAILED: ${failures.join(", ")} (${seconds(started)})` : `PASSED (${seconds(started)})`);
	process.exitCode = failures.length ? 1 : 0;
}

function seconds(since) {
	return `${((performance.now() - since) / 1000).toFixed(1)}s`;
}

main().catch((error) => {
	console.error(error);
	process.exitCode = 1;
});
