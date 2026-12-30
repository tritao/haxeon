package driver;

import compiler.driver.CompilerServerProtocol;
import compiler.driver.CompilerServerResponses;
import haxe.io.Path;
import std.net.TcpStream;
import sys.FileSystem;
import sys.io.File;
import sys.io.Process;

/** What one compile request answered: the status a one-shot compile would have exited with, and the messages it reported. */
typedef CompileOutcome = {
	var status:Int;
	var output:String;
}

/**
 * A compile server (`cli.CompilerServer`) this driver started, reached as any client reaches one: through the
 * rendezvous file it publishes, a port and a token. It serves one request at a time.
 */
class CompileWorker {
	/** How long a server may say nothing before it counts as hung: longer than a slow machine's largest compile takes. */
	static inline final SILENCE_SECONDS = 900;

	final process:Process;
	final rendezvous:String;
	final drained = new sys.thread.Lock();
	var stdoutText = "";
	var stderrText = "";

	/** How to reach the server, once it has published it (`ready`); null until then. */
	var port:Null<Int> = null;

	var token:Null<String> = null;

	/**
	 * Starts `command` with `rendezvous` appended, without waiting for it: a pool starts its servers together, and each request
	 * waits for its own (`ready`), so starting N servers costs one start, not N.
	 */
	public function new(command:Array<String>, rendezvous:String) {
		this.rendezvous = rendezvous;
		// Owned by this driver: a worker exits once the driver is gone, even in the middle of a compile that never ends.
		// Drain stdout and stderr concurrently so the worker can never block on a full OS pipe buffer (4 KB on Windows).
		process = new Process(command[0], command.slice(1).concat([rendezvous, '--owner=${driverProcessId()}']));
		sys.thread.Thread.create(() -> {
			stdoutText = try process.stdout.readAll().toString() catch (_:haxe.Exception) "";
			drained.release();
		});
		sys.thread.Thread.create(() -> {
			stderrText = try process.stderr.readAll().toString() catch (_:haxe.Exception) "";
			drained.release();
		});
	}

	// Stock Haxe type-checks the driver with the build tool it runs in, but only Haxeon builds it to run.
	static function driverProcessId():Int {
		#if haxeon
		return std.process.Environment.id();
		#else
		throw new haxe.Exception("The test driver runs only as Haxeon built it");
		#end
	}

	/** Waits until the server has published how to reach it, and returns its port. */
	function ready():Int {
		var known = port;
		if (known != null)
			return known;
		var deadline = Sys.time() + 300;
		while (!FileSystem.exists(rendezvous)) {
			if (process.exitCode(false) != null || Sys.time() > deadline)
				throw new haxe.Exception('the compile server did not start: ${printed()}');
			Sys.sleep(0.02);
		}
		var state = CompilerServerProtocol.decodeState(File.getContent(rendezvous));
		if (state == null)
			throw new haxe.Exception('the compile server published an unreadable rendezvous file: $rendezvous');
		token = state.token;
		port = state.port;
		return state.port;
	}

	/** Sends one compile request, whose answer `answer` reads. */
	public function send(arguments:Array<String>):TcpStream {
		var port = ready();
		var auth = token;
		if (auth == null)
			throw new haxe.Exception("compile server missing auth token");
		var socket = TcpStream.connectTo("127.0.0.1", port).unwrap();
		socket.setReadTimeout(SILENCE_SECONDS).unwrap();
		socket.setWriteTimeout(SILENCE_SECONDS).unwrap();
		CompilerServerProtocol.writeRequest(socket, auth, Compile(arguments));
		return socket;
	}

	/**
	 * The answer to the request `socket` sent: its messages, one per line, and its status. A server that does not answer is ended,
	 * for it may still be busy with this request, and the next one sent to it would wait behind it.
	 */
	public function answer(socket:TcpStream):CompileOutcome {
		var output = new std.text.StringBuilder();
		try {
			var responses = new CompilerServerResponses(socket);
			while (true)
				switch responses.next() {
					case Message(text) | Diagnostics(text):
						output.append(text + "\n");
					case FileDiagnostics(_, _) | QueryAnswer(_):
					case Status(code):
						_ = socket.close();
						return {status: code, output: output.toString()};
				}
		} catch (error:haxe.Exception) {
			_ = socket.close();
			if (alive())
				process.kill();
			process.exitCode();
			return {status: 1,
				output: output.toString() + 'the compile server stopped answering: $error\n${printed()}'};
		}
	}

	public function compile(arguments:Array<String>):CompileOutcome
		return answer(send(arguments));

	/**
	 * Waits for the whole module of a live build to `output`, as a host that reloads it does: a live edit that patches is answered
	 * once its patch is published, and the server writes the module after the answer, its `.live.full` marker last
	 * (`CompilerDriver.compile`). False when the marker does not appear while the server runs, which logs why.
	 */
	public function awaitLiveModule(output:String):Bool {
		var marker = output + ".live.full", deadline = Sys.time() + 600;
		while (!FileSystem.exists(marker)) {
			if (!alive() || Sys.time() > deadline)
				return false;
			Sys.sleep(0.01);
		}
		return true;
	}

	/** Whether the server is still running; one that stopped is not used again. */
	public function alive():Bool
		return process.exitCode(false) == null;

	public function shutdown():Void {
		var listening = port, auth = token;
		if (alive() && listening != null && auth != null)
			try {
				var socket = TcpStream.connectTo("127.0.0.1", listening).unwrap();
				CompilerServerProtocol.writeRequest(socket, auth, Shutdown);
				_ = socket.close();
			} catch (_:haxe.Exception) {}
		process.exitCode();
		drained.wait();
		drained.wait();
		process.close();
	}

	/** What the server printed so far. */
	function printed():String
		return stdoutText + stderrText;

}

/**
 * The compile servers the program cases compile in: a program's compile does not start the VM or load the compiler, and each
 * asks for a fresh session (`--session=fresh`), so it owes nothing to the programs compiled before it. A server serves one
 * request at a time and returns to the pool when its answer has been read; one that stopped is not used again. Warm edits take
 * and return servers from threads of their own, so the pool is shared under a lock.
 */
class CompileWorkers {
	final command:Array<String>;
	final directory:String;
	final idle:Array<CompileWorker> = [];
	final lock = new sys.thread.Mutex();
	var started = 0;

	/** `command` starts a compile server once the rendezvous path is appended; rendezvous files go in `directory`. */
	public function new(command:Array<String>, directory:String) {
		this.command = command;
		this.directory = directory;
		FileSystem.createDirectory(directory);
	}

	/** Starts servers until `count` are idle, all at once, so the requests that follow do not wait for them one by one. */
	public function prestart(count:Int):Void {
		lock.acquire();
		while (idle.length < count)
			idle.push(new CompileWorker(command, rendezvous()));
		lock.release();
	}

	/** The rendezvous path of the next server started; the caller holds `lock`. */
	function rendezvous():String
		return Path.join([directory, 'compile-worker-${started++}.json']);

	function acquire():CompileWorker {
		lock.acquire();
		while (idle.length > 0) {
			var worker = idle.pop();
			if (worker == null)
				break;
			if (worker.alive()) {
				lock.release();
				return worker;
			}
			worker.shutdown();
		}
		var path = rendezvous();
		lock.release();
		return new CompileWorker(command, path);
	}

	function release(worker:CompileWorker):Void {
		if (!worker.alive()) {
			worker.shutdown();
			return;
		}
		lock.acquire();
		idle.push(worker);
		lock.release();
	}

	/** Sends one compile request now; `finish` waits for its answer. */
	public function start(arguments:Array<String>):{finish:Void->CompileOutcome} {
		var worker = acquire(), socket = worker.send(arguments);
		return {finish: () -> {
			var outcome = worker.answer(socket);
			release(worker);
			return outcome;
		}
		};
	}

	/**
	 * Sends one request to a server started for it alone and stopped after it answers: a compile that owes nothing to any compile
	 * before it in the same process. The server starts now and the request goes when `finish` is called, so its start overlaps
	 * whatever runs meanwhile.
	 */
	public function isolated(arguments:Array<String>):{finish:Void->CompileOutcome} {
		lock.acquire();
		var path = rendezvous();
		lock.release();
		var worker = new CompileWorker(command, path);
		return {finish: () -> {
			var outcome = try worker.compile(arguments) catch (error:haxe.Exception) {
				status: 1, output: 'the isolated compile server failed: $error\n'
			};
			worker.shutdown();
			return outcome;
		}
		};
	}

	/** Runs `use` with a server of its own, for a sequence of requests that build on one session (a warm edit). */
	public function with<T>(use:CompileWorker->T):T {
		var worker = acquire();
		try {
			var result = use(worker);
			release(worker);
			return result;
		} catch (error:haxe.Exception) {
			release(worker);
			throw error;
		}
	}

	public function close():Void {
		lock.acquire();
		for (worker in idle)
			worker.shutdown();
		idle.truncate(0);
		lock.release();
	}
}
