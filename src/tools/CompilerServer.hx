package tools;

import compiler.core.CancellationToken;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.PeakProbe;
import compiler.tools.CompilerArguments;
import compiler.tools.CompilerDriver;
import compiler.tools.CompilerRequest;
import compiler.tools.CompilerServerProtocol;
import compiler.tools.CompilerSession;
import compiler.tools.DiagnosticPrinter;
import compiler.tools.ProcessMemory;
import compiler.tools.Verbosity;
import compiler.tools.WholeNumber;
import portable.Collector;
import sys.FileSystem;
import sys.io.File;
import sys.net.Host;
import sys.net.Socket;
import sys.thread.Lock;
import sys.thread.Thread;

/**
 * Private loopback worker for one project's build session. Exits after `HAXEON_COMPILER_IDLE_SECONDS`
 * (default 90) without a request, since its heap stays at the high-water mark of its largest compile. A watch session
 * keeps its worker by sending keepalive pings (see `CompilerClient.keepWorkersAlive`), so a long pause in a live session
 * does not cost the next edit a cold compile, and a session that ends or dies stops pinging and frees the worker.
 */
class CompilerServer {
	/** 32 random bytes as hex; Windows has no /dev/urandom, so it uses the runtime's BCryptGenRandom. */
	static function secureToken():String {
		if (Sys.systemName() == "Windows")
			return windowsSecureToken();
		var random = File.read("/dev/urandom", true),
			token = random.read(32).toHex();
		random.close();
		return token;
	}

	/** Ends this process once `owner` is gone, checked every second from a thread of its own, whatever the server does. */
	static function exitWithOwner(owner:Int):Void {
		#if hl
		sys.thread.Thread.create(() -> {
			while (processAlive(owner, null))
				Sys.sleep(1);
			Sys.exit(OWNER_GONE_EXIT);
		});
		#end
	}

	/** The status an owned worker exits with when its owner is gone. */
	static inline final OWNER_GONE_EXIT = 3;

	#if hl
	@:hlNative("haxeon_runtime", "__host_detach_session")
	static function detachSession():Void {}

	@:hlNative("haxeon_runtime", "__host_process_alive")
	static function processAlive(pid:Int, executable:Null<String>):Bool
		return true;

	@:hlNative("haxeon_runtime", "__host_secure_random_token")
	static function windowsSecureToken():String
		return null;
	#else
	static function detachSession():Void {}

	static function windowsSecureToken():String
		throw new InternalError("A secure random token requires the Haxeon runtime");
	#end

	public static function main():Void
		run(Sys.args());

	/**
		Serves with `arguments`: the rendezvous path, then optionally `--owner=PID`, the process this worker belongs to (a
		test driver's), whose end ends it too.
	**/
	public static function run(arguments:Array<String>):Void {
		var owner:Null<Int> = null;
		if (arguments.length == 2 && StringTools.startsWith(arguments[1], OWNER_OPTION))
			owner = Std.parseInt(arguments[1].substr(OWNER_OPTION.length));
		if (arguments.length < 1 || arguments.length > 2 || (arguments.length == 2 && owner == null))
			throw new InternalError("Usage: CompilerServer STATE [" + OWNER_OPTION + "PID]");
		serve(arguments[0], owner);
	}

	static inline final OWNER_OPTION = "--owner=";

	/**
		Serves requests until idle, publishing how to reach it at `statePath` (the rendezvous `CompilerClient` reads). With an
		`owner`, the worker belongs to that process: it stays in its session and exits once it is gone.
	**/
	public static function serve(statePath:String, ?owner:Int):Void {
		// A build's worker outlives the build that started it, so whatever stops that build's process group must not stop
		// it. An owned worker is the opposite: it must not outlive its owner, even in a compile that never ends.
		if (owner == null)
			detachSession();
		else
			exitWithOwner(owner);
		ProcessMemory.compileServer();
		var token = secureToken();
		var listener = new Socket(), session = new CompilerSession();
		listener.bind(new Host("127.0.0.1"), 0);
		listener.listen(32);
		var idleSeconds = idleTimeout();
		// `idleSeconds` also tells clients how often to ping, and that this worker understands pings.
		var descriptor = CompilerServerProtocol.encodeState({
			port: listener.host().port,
			token: token,
			pid: processId(),
			idleSeconds: idleSeconds,
			canRetire: true
		});
		var temporaryState = statePath + "." + token + ".tmp";
		function publishState():Void {
			File.saveContent(temporaryState, descriptor);
			CompilerDriver.replaceFile(temporaryState, statePath);
		}
		publishState();
		var startedAt = Sys.time(), hadClient = false, shutdown:Null<Socket> = null, live = false;
		try {
			var running = true;
			var idleDeadline = Sys.time() + idleSeconds;
			while (running) {
				// A live publication's history is recorded once no request has followed it for a while, off the edit's path.
				var wait = Math.max(0, idleDeadline - Sys.time());
				if (session.hasUnrecordedLiveState())
					wait = Math.min(wait, LIVE_STATE_DELAY_SECONDS);
				if (Socket.select([listener], [], [], wait).read.length == 0) {
					recordLiveState(session);
					if (Sys.time() >= idleDeadline)
						break;
					continue;
				}
				var client = listener.accept(), answered = false, activity = false, compiled = false;
				// The request being served, once its arguments parsed: its diagnostics are printed as it asks.
				var request:Null<CompilerRequest> = null;
				client.setTimeout(600);
				try {
					var incoming = CompilerServerProtocol.readRequest(client.input, token);
					activity = true;
					switch incoming {
						case Retire if (live || (!hadClient && Sys.time() - startedAt < STARTUP_GRACE_SECONDS)):
							// A budget sweep must not shorten the idle window of a live editing session, nor retire a
							// newly booted worker before its starter sends its first request.
							activity = false;
							send(client, Status(1));
							client.close();
							answered = true;
						case Shutdown | Retire:
							shutdown = client;
							answered = true;
							running = false;
						case Ping:
							hadClient = true;
							// A watch session is still running; the request only counts as activity. The pinger does not wait for
							// an answer, so none is sent.
							answered = true;
							client.close();
						case Background(arguments):
							hadClient = true;
							// The requester only warms the session (a live run that starts from a module it built before), so it is
							// answered at once and the compile runs to completion with nobody waiting; later requests queue behind
							// it.
							send(client, Status(0));
							client.close();
							answered = true;
							var started = Sys.time(), parsed = CompilerArguments.parse(arguments);
							live = live || parsed.live;
							var retyped = compileConnected(null, parsed, session);
							recordLiveState(session);
							Sys.println('background compile: ${Math.round((Sys.time() - started) * 1000)} ms, $retyped functions retyped');
						case Compile(arguments):
							hadClient = true;
							compiled = true;
							var started = Sys.time();
							var bytesBefore = Collector.allocatedBytes(), allocationsBefore = Collector.allocations();
							var parsed = CompilerArguments.parse(arguments);
							request = parsed;
							live = live || parsed.live;
							var retyped = compileConnected(client, parsed, session);
							// The worker's costs, at `detailed`.
							if (parsed.verbosity.atLeast(Verbosity.Detailed)) {
								send(client,
									Message('worker allocations: bytes=${WholeNumber.text(Collector.allocatedBytes() - bytesBefore)} count=${WholeNumber.text(Collector.allocations() - allocationsBefore)} heap=${WholeNumber.text(Collector.heapBytes())}'));
								send(client,
									Message('compiler: ${Math.round((Sys.time() - started) * 1000)} ms, $retyped functions retyped'));
							}
					}
					if (activity && running)
						try
							publishState()
						catch (_:Dynamic) {}
					if (!answered)
						send(client, Status(0));
				} catch (error:Dynamic) {
					// A failed compile rolled back its own transaction (`CompilationTransaction`), so the session keeps the last good
					// build and its live history: the edit that fixes the error patches the module the host runs.
					if (answered)
						Sys.println("background compile failed: " + Std.string(error));
					else
						try {
							var failed = request;
							if ((error is CompileError) && failed != null) {
								var failure:CompileError = cast error;
								send(client, Diagnostics(new DiagnosticPrinter(failed,
									session.sourcePlaces).errors(failure.diagnostics)));
							} else
								send(client, Message(Std.string(error)));
							send(client, Status(1));
						} catch (_:Dynamic) {}
				}
				if (!answered) {
					if (compiled)
						awaitRequesterClose(client);
					client.close();
				}
				// Only after a compile: a collection after pings would land on the next edit's path.
				if (compiled) {
					// What the session keeps from one edit to the next: the build's result and its response are gone.
					PeakProbe.mark("request-done");
					ProcessMemory.betweenRequests();
				}
				if (activity)
					idleDeadline = Sys.time() + idleSeconds;
			}
		} catch (error:Dynamic) {
			Sys.stderr().writeString("Compiler server stopped: " + Std.string(error) + "\n");
		}
		recordLiveState(session);
		// Keep accepting connections in the kernel until the history is ready for a replacement.
		// Remove the rendezvous before closing, so a new worker can only publish after this deletion.
		try {
			if (File.getContent(statePath) == descriptor)
				FileSystem.deleteFile(statePath);
		} catch (_:Dynamic) {}
		listener.close();
		if (shutdown != null) {
			try
				send(shutdown, Status(0))
			catch (_:Dynamic) {}
			shutdown.close();
		}
	}

	/**
	 * Compiles, or checks (`--no-output`), and returns how many functions were typed again. A disconnected requester cancels only
	 * its own transaction, before the next request is accepted.
	 */
	static function compileConnected(client:Null<Socket>, request:CompilerRequest, session:CompilerSession):Int {
		var cancellation = new CancellationToken();
		var retyped = 0;
		var failure:Null<haxe.Exception> = null;
		// Stage every artifact so cancellation preserves the previous successful publication.
		var staged:Dynamic = Reflect.copy(request);
		var outputs:Array<{temporary:String, destination:String}> = [];
		// Of one length whatever the number drawn, so the paths a build stages under allocate alike from one build to the next.
		var stagingSuffix = ".request-" + StringTools.hex(Std.random(0x3fffffff), 8);
		for (field in [
			"output",
			"apiJsonOutput",
			"irOutput",
			"inputsOutput",
			"ffiHeader",
			"baselineOutput"
		]) {
			var destination:Null<String> = Reflect.field(request, field);
			if (destination == null)
				continue;
			var temporary = destination + stagingSuffix;
			Reflect.setField(staged, field, temporary);
			for (suffix in (field == "output" ? [
				"",
				".functions",
				".hli",
				".hlp",
				".live.json",
				".live.json.tmp",
				".live.patch.json",
				".live.patch.json.tmp",
				".live.stamp",
				".live.stamp.tmp",
				".build-id",
				".descriptors",
				".descriptors.json",
				".live.full"
			] : [""]))
				outputs.push({temporary: temporary + suffix, destination: destination + suffix});
		}
		if (request.output != null)
			Reflect.setField(staged, "publishedOutput", request.output);
		var promoted:Map<String, Bool> = [];
		var output = request.output;
		// A live patch is published mid-request, ahead of the module: the destination marker goes first so no host reloads
		// the previous module against the new description, and the patch, description and stamp follow in the host's order.
		var publishEarly = () -> {
			if (output == null)
				return;
			if (FileSystem.exists(output + ".live.full"))
				FileSystem.deleteFile(output + ".live.full");
			for (suffix in [".hlp", ".live.patch.json", ".live.json", ".live.stamp"]) {
				var temporary = output + stagingSuffix + suffix;
				if (FileSystem.exists(temporary)) {
					CompilerDriver.replaceFile(temporary, output + suffix);
					promoted.set(suffix, true);
				}
			}
		};
		function run():Void {
			var counting = AllocationCensus.begin();
			function progress(message:String):Void {
				cancellation.check();
				var requester = client;
				if (requester != null)
					send(requester, Message(message));
			}
			function diagnostics(message:String):Void {
				var requester = client;
				if (requester != null)
					send(requester, Diagnostics(message));
			}
			try
				retyped = request.noOutput ? CompilerDriver.check(cast staged, progress, session, cancellation,
					diagnostics).retyped.length : CompilerDriver.compile(cast staged, progress, session, cancellation,
					publishEarly, diagnostics).metrics.retypedFunctions
			catch (error:haxe.Exception)
				failure = error;
			if (counting)
				AllocationCensus.end();
		}
		// Everything this thread needs while the compile runs is made before it starts: an allocation here would take heap from
		// among the compile's, at moments the clock picks, and two builds of the same sources would lay out their heap differently.
		#if haxeon
		var compile:Null<std.thread.Thread<Void>> = null;
		function finished():Bool {
			var running = compile;
			return running == null || running.wait(REQUESTER_POLL_SECONDS);
		}
		try {
			// The person who asked for the build waits on it: else a loaded machine may run it on efficiency cores.
			compile = std.thread.Thread.spawn("haxeon.compile", run, std.thread.Thread.ThreadUrgency.Interactive);
			watchRequester(client, finished, cancellation);
		} catch (_:Dynamic)
			cancellation.cancel();
		// Joined, not only finished: the collection after the build must not scan the thread's stack, whose stale values it would
		// keep alive, more or fewer as the thread happens to be further along leaving.
		var started = compile;
		if (started != null)
			started.join();
		#else
		// A Lock's wait takes the release it sees, so whether it has is kept.
		var done = new Lock(), ended = false;
		function finished():Bool {
			if (!ended)
				ended = done.wait(REQUESTER_POLL_SECONDS);
			return ended;
		}
		try {
			Thread.create(() -> {
				portable.CurrentThread.setName("haxeon.compile");
				portable.CurrentThread.setInteractive();
				run();
				done.release();
			});
			watchRequester(client, finished, cancellation);
		} catch (_:Dynamic)
			cancellation.cancel();
		while (!finished()) {}
		#end
		// A compile that finished committed its state, so its artifacts are published even when its requester left: the session's
		// next build starts from them.
		if (failure != null) {
			for (output in outputs)
				try
					if (FileSystem.exists(output.temporary))
						FileSystem.deleteFile(output.temporary)
				catch (_:Dynamic) {}
			throw failure;
		}
		CompilerMemoryLog.record(request.output, session);
		if (Sys.getEnv("HAXEON_COMPILER_CENSUS") != null)
			sys.thread.Thread.create(() -> CompilerMemoryCensus.run(session));
		// A check builds nothing: what it can publish is its API description (`--api-json`).
		if (request.noOutput) {
			var description = request.apiJsonOutput;
			if (description != null && FileSystem.exists(description + stagingSuffix))
				CompilerDriver.replaceFile(description + stagingSuffix, description);
			return retyped;
		}
		var markerDestination = request.output + ".live.full";
		if (request.output != null && FileSystem.exists(markerDestination))
			FileSystem.deleteFile(markerDestination);
		for (output in outputs) {
			if (request.output != null
				&& StringTools.startsWith(output.destination, request.output)
				&& promoted.exists(output.destination.substr(request.output.length)))
				continue;
			if (FileSystem.exists(output.temporary))
				CompilerDriver.replaceFile(output.temporary, output.destination);
			else if (StringTools.endsWith(output.destination, ".hlp") && FileSystem.exists(output.destination))
				FileSystem.deleteFile(output.destination);
		}
		session.confirmPublishedOutput(request.output);
		return retyped;
	}

	/**
	 * Grace window after publishing the rendezvous before a worker that has not yet accepted a client request can be retired
	 * by another build's budget sweep: gives its starter time to connect and send its first request without holding `sessions.lock`.
	 */
	static inline final STARTUP_GRACE_SECONDS = 0.75;

	/**
		How long a live publication waits for a following request before its history is recorded. Encoding an app's history takes
		seconds and holds the server, so it waits out a pause in editing, not the gap between two saves; a server that exits
		(idle, shut down) records it first, so only a crash loses what has not been recorded, and the next session reloads.
	**/
	static inline final LIVE_STATE_DELAY_SECONDS = 10.0;

	static function recordLiveState(session:CompilerSession):Void {
		if (!session.hasUnrecordedLiveState())
			return;
		var started = Sys.time();
		try {
			if (session.recordLiveState())
				Sys.println('recorded live history: ${Math.round((Sys.time() - started) * 1000)} ms');
		} catch (error:Dynamic) {
			Sys.println("could not record live history: " + Std.string(error));
		}
	}

	static function idleTimeout():Float {
		var value = Sys.getEnv("HAXEON_COMPILER_IDLE_SECONDS"),
			parsed = value == null ? null : Std.parseInt(value);
		return parsed == null || parsed < 1 ? 90 : parsed;
	}

	/** Lets clients measure and liveness-check this worker without connecting to it. */
	#if haxeon
	static function processId():Null<Int>
		return Sys.getPid();
	#elseif hl
	@:hlNative("std", "sys_getpid") static function processId():Int
		return 0;
	#else
	static function processId():Null<Int>
		return null;
	#end

	/** How often the server looks at a compile's requester while the compile runs. */
	static inline final REQUESTER_POLL_SECONDS = 0.05;

	/**
		Waits until `finished` (which waits up to REQUESTER_POLL_SECONDS) says the compile is done, watching `client` meanwhile:
		a requester that closes the connection or sends anything, which the protocol never does, cancels it, and the wait goes on
		until the compile stops. A background compile has no requester. On Haxeon it allocates nothing until then
		(`Socket.readable`); it throws what polling the connection throws.
	**/
	static function watchRequester(client:Null<Socket>, finished:Void->Bool, cancellation:CancellationToken):Void {
		var watched = client;
		if (watched != null)
			while (!finished())
				if (#if haxeon watched.readable(0) #else Socket.select([watched], [], [], 0).read.length > 0 #end) {
					cancellation.cancel();
					try
						watched.input.readByte()
					catch (_:Dynamic) {}
					break;
				}
		while (!finished()) {}
	}

	/** The longest the server waits after a compile's answer for its requester to close the connection. */
	static inline final REQUESTER_CLOSE_SECONDS = 5.0;

	/**
		Ends a compile's answer (the requester reads to its end) and waits until the requester closes the connection, so the
		collection that follows starts at a point the requester decides. A client measuring the server stops counting before it
		closes (`scripts/perf-guard.py`), so that collection is never part of a build's count, whatever the client's speed; a
		user's client closes on the status, which is when it would start anyway. A requester that keeps the connection open,
		or keeps writing, is waited for `REQUESTER_CLOSE_SECONDS` at most.
	**/
	static function awaitRequesterClose(client:Socket):Void {
		var deadline = Sys.time() + REQUESTER_CLOSE_SECONDS;
		try {
			client.shutdown(false, true);
			client.setTimeout(REQUESTER_CLOSE_SECONDS);
			while (Sys.time() < deadline)
				client.input.readByte();
		} catch (_:Dynamic) {}
	}

	static function send(client:Socket, response:CompilerServerResponse):Void
		CompilerServerProtocol.writeResponse(client.output, response);
}
