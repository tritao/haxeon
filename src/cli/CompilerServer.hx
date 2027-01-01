package cli;

import compiler.service.EditorMessages;
import platform.Console;
import platform.HostFiles;
import std.bytes.Bytes;
import std.net.IpAddress;
import std.net.Shutdown;
import std.net.SocketAddress;
import std.net.TcpListener;
import std.net.TcpStream;
import std.time.Clock;
import cli.diagnostics.AllocationCensus;
import compiler.Compiler;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Parallel;
import compiler.core.Paths;
import compiler.core.PeakProbe;
import compiler.core.UsageError;
import compiler.doc.DocumentationCoverage;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerDriver.FullModuleWrite;
import compiler.driver.CompilerMemoryCensus;
import compiler.driver.CompilerMemoryLog;
import compiler.driver.CompilerRequest;
import compiler.driver.CompilerRequest.QueryStoreMode;
import compiler.protocol.CompilerServerProtocol;
import compiler.service.EditorMessages.EditorAnalysis;
import compiler.service.EditorMessages.EditorQuery;
import compiler.protocol.CompilerServerProtocol.LintRequest;
import compiler.service.EditorMessages.ServedDiagnostic;
import compiler.protocol.CompilerServerProtocol.WorkspaceLintRequest;
import compiler.driver.CompilerSession;
import compiler.driver.DiagnosticPrinter;
import compiler.compilation.ProcessMemory;
import compiler.query.QueryStoreFiles;
import compiler.core.Verbosity;
import compiler.modules.ModuleReachability;
import compiler.modules.ModuleState;
import lint.LintCompilers;
import lint.ModuleLint;
import lint.TypedLint;
import lint.TypedLint.TypedLintReport;
import std.fs.PublishedFile;
import std.memory.Collector;
import std.process.Environment;
import std.random.SecureRandom;
import runtime.NumberText;
import runtime.SystemRandom;
import std.text.Format;

/**
 * Private loopback worker for one project's build session. Exits after `HAXEON_COMPILER_IDLE_SECONDS`
 * (default 90) without a request, since its heap stays at the high-water mark of its largest compile. A watch session
 * keeps its worker by sending keepalive pings (see `CompilerClient.keepWorkersAlive`), so a long pause in a live session
 * does not cost the next edit a cold compile, and a session that ends or dies stops pinging and frees the worker.
 */
class CompilerServer {
	/** Ends this process once `owner` is gone, checked every second from a thread of its own, whatever the server does. */
	static function exitWithOwner(owner:Int):Void {
		std.thread.Thread.spawn("sys.thread", () -> {
			while (Environment.isRunning(owner))
				Clock.sleep(1);
			Environment.exit(OWNER_GONE_EXIT);
		});
	}

	/** The status an owned worker exits with when its owner is gone. */
	static inline final OWNER_GONE_EXIT = 3;

	public static function main():Void
		run(Environment.arguments());

	/**
		Serves with `arguments`: the rendezvous path, optionally `--once` (serve one compile request, answer the client, flush
		the query store and exit), and optionally `--owner=PID`, the process this worker belongs to (a test driver's), whose
		end ends it too.
	 **/
	public static function run(arguments:Array<String>):Void {
		var statePath:Null<String> = null, owner:Null<Int> = null, once = false;
		for (argument in arguments) {
			if (argument == ONCE_OPTION) {
				if (once)
					throw new InternalError(USAGE);
				once = true;
			} else if (argument.startsWith(OWNER_OPTION)) {
				if (owner != null)
					throw new InternalError(USAGE);
				owner = NumberText.parseIntPrefix(argument.removePrefix(OWNER_OPTION));
				if (owner == null)
					throw new InternalError(USAGE);
			} else if (argument.startsWith("-") || statePath != null)
				throw new InternalError(USAGE);
			else
				statePath = argument;
		}
		if (statePath == null)
			throw new InternalError(USAGE);
		serve(statePath, owner, once);
	}

	static inline final OWNER_OPTION = "--owner=";
	static inline final ONCE_OPTION = "--once";
	static inline final USAGE = "Usage: CompilerServer [--once] STATE [--owner=PID]";

	/**
		Serves requests until idle (or one compile request when `once` is true), publishing how to reach it at `statePath`
		(the rendezvous `CompilerClient` reads). With an `owner`, the worker belongs to that process: it stays in its session
		and exits once it is gone.
	 **/
	public static function serve(statePath:String, ?owner:Int, once:Bool = false):Void {
		// A build's worker outlives the build that started it, so whatever stops that build's process group must not stop
		// it. An owned worker is the opposite: it must not outlive its owner, even in a compile that never ends.
		if (owner == null)
			Environment.leaveSession();
		else
			exitWithOwner(owner);
		if (once)
			ProcessMemory.oneShotCompile();
		else
			ProcessMemory.compileServer();
		var token = SecureRandom.bytes(32).toHex();
		var listener = switch TcpListener.bind(SocketAddress(IpAddress.parse("127.0.0.1")
			?? throw Exception("127.0.0.1 is not an address"), 0), 32) {
				case Ok(listener): listener;
				case Err(error): throw Exception('Cannot listen for compile requests: ${error.describe()}');
			},
				session = new CompilerSession(),
				// What lints across projects typed (`LintWorkspace`), kept from one to the next.
				lintCompilers = new LintCompilers(),
				// What an editor's queries read of the session (`Query`), kept from one query to the next.
				editorQueries = new compiler.service.EditorQueries();
		var idleSeconds = idleTimeout(), pauseSeconds = pauseTimeout(), deadNames = deadNamesKept();
		// `idleSeconds` also tells clients how often to ping, and that this worker understands pings.
		var descriptor = CompilerServerProtocol.encodeState({
			port: listener.localAddress().unwrap().port,
			token: token,
			pid: Environment.id(),
			idleSeconds: once ? 0 : idleSeconds,
			canRetire: !once
		});
		var temporaryState = statePath + "." + token + ".tmp";
		function publishState():Void {
			HostFiles.writeText(temporaryState, descriptor);
			CompilerDriver.replaceFile(temporaryState, statePath);
		}
		publishState();
		var startedAt = Clock.unixTime(),
			hadClient = false,
			shutdown:Null<TcpStream> = null,
			live = false,
			onceBuilt:Null<CompilerRequest> = null;
		try {
			var running = true;
			var idleDeadline = Clock.unixTime() + idleSeconds;
			// Whether a build ran, or the query store was written, since the heap was compacted.
			var compacts = false;
			// Whether a build ran since the store's mapped segments left resident memory (`QueryStoreFiles.evictMapped`).
			var evicts = false;
			var firstBuild = true;
			while (running) {
				// A live publication's history and the query store are written, and the heap is compacted, once no request has
				// followed the build for a while, off the edit's path.
				var wait = Math.max(0, idleDeadline - Clock.unixTime());
				if (compacts || evicts || session.hasUnrecordedLiveState() || session.hasDeferredQueryStore())
					wait = Math.min(wait, pauseSeconds);
				if (!listener.waitReadable(wait).unwrap()) {
					recordLiveState(session);
					// A session that outgrew its program ends here, as it would once idle: the next request starts a worker from the
					// store this one leaves. An owned worker is its owner's to end, and a live one holds its host's history.
					if (!live && !once && owner == null && session.outgrown(deadNames)) {
						saveQueryStore(session, true);
						if (!session.hasDeferredQueryStore()) {
							println("retiring: the session names many deleted declarations");
							break;
						}
					}
					// Writing the store allocates a large part of the session's size and leaves all of it as garbage, which nothing
					// else would collect before the next build, however long the server then waits.
					if (saveQueryStore(session, false, true)) {
						compacts = true;
						evicts = true;
					}
					if (Clock.unixTime() >= idleDeadline)
						break;
					if (compacts) {
						compacts = false;
						ProcessMemory.whileIdle();
						// What the session keeps once the pause's own work is done, beside `request-done`.
						PeakProbe.mark("pause-done");
					}
					if (evicts) {
						evicts = false;
						QueryStoreFiles.evictMapped();
					}
					continue;
				}
				var client = listener.accept().unwrap(),
					answered = false,
					activity = false,
					compiled = false,
					status = 0;
				// The request being served, once its arguments parsed: its diagnostics are printed as it asks.
				var request:Null<CompilerRequest> = null;
				// A request whose compile succeeded: its query store is written at the next pause (`saveQueryStore`).
				var built:Null<CompilerRequest> = null;
				// What a build left to write once its requester has the answer (`ServedCompile.afterReply`).
				var afterReply:Null<() -> Void> = null;
				setTimeouts(client, 600);
				try {
					var incoming = CompilerServerProtocol.readRequest(client, token);
					activity = true;
					switch incoming {
						case Retire if (live || (!hadClient && Clock.unixTime() - startedAt < STARTUP_GRACE_SECONDS)):
							// A budget sweep must not shorten the idle window of a live editing session, nor retire a
							// newly booted worker before its starter sends its first request.
							activity = false;
							send(client, Status(1));
							_ = client.close();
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
							_ = client.close();
						case Background(arguments):
							hadClient = true;
							if (once)
								running = false;
							// The requester only warms the session (a live run that starts from a module it built before), so it is
							// answered at once and the compile runs to completion with nobody waiting; later requests queue behind
							// it.
							send(client, Status(0));
							_ = client.close();
							answered = true;
							var started = Clock.unixTime(),
								parsed = CompilerArguments.parse(once
									? arguments.concat([compiler.CompileOptions.NO_KEEP_SESSION]) : arguments);
							request = parsed;
							live = live || parsed.live;
							if (firstBuild && !once && !parsed.noOutput)
								ProcessMemory.beforeFirstBuild();
							var served = compileConnected(null, parsed, session);
							built = parsed;
							// Nobody waits on a background compile: its module is written before its history is recorded.
							var finish = served.afterReply;
							if (finish != null)
								finish();
							recordLiveState(session);
							compiled = true;
							println('background compile: ${Math.round((Clock.unixTime() - started) * 1000)} ms, ${served.retyped} functions retyped');
						case Compile(arguments):
							hadClient = true;
							compiled = true;
							if (once)
								running = false;
							var started = Clock.unixTime();
							var bytesBefore = Collector.allocatedBytes(), allocationsBefore = Collector.allocations();
							var parsed = CompilerArguments.parse(once
								? arguments.concat([compiler.CompileOptions.NO_KEEP_SESSION]) : arguments);
							request = parsed;
							live = live || parsed.live;
							if (firstBuild && !once && !parsed.noOutput)
								ProcessMemory.beforeFirstBuild();
							var served = compileConnected(client, parsed, session);
							built = parsed;
							afterReply = served.afterReply;
							// The worker's costs, at `detailed`.
							if (parsed.verbosity.atLeast(Verbosity.Detailed)) {
								send(client,
									Message('worker allocations: bytes=${Collector.allocatedBytes() - bytesBefore} count=${Collector.allocations() - allocationsBefore} heap=${Collector.heapBytes()}'));
								send(client,
									Message('compiler: ${Math.round((Clock.unixTime() - started) * 1000)} ms, ${served.retyped} functions retyped'));
							}
						case Lint(arguments, lint):
							hadClient = true;
							compiled = true;
							if (once)
								running = false;
							var parsed = CompilerArguments.parse(once
								? arguments.concat([compiler.CompileOptions.NO_KEEP_SESSION]) : arguments);
							request = parsed;
							status = lintConnected(client, parsed, lint, session);
						case LintWorkspace(lint):
							hadClient = true;
							compiled = true;
							if (once)
								running = false;
							status = lintWorkspaceConnected(client, lint, lintCompilers);
						case Analyze(arguments, analysis):
							hadClient = true;
							if (once)
								running = false;
							var parsed = CompilerArguments.parse(once
								? arguments.concat([compiler.CompileOptions.NO_KEEP_SESSION]) : arguments);
							request = parsed;
							// An editor that gave up waiting (its pass was cancelled while a build ran) is not analysed for.
							if (requesterGone(client)) {
								answered = true;
								_ = client.close();
							} else {
								compiled = true;
								analyzeConnected(client, parsed, analysis, session);
							}
						case Query(arguments, query):
							hadClient = true;
							if (once)
								running = false;
							var parsed = CompilerArguments.parse(once
								? arguments.concat([compiler.CompileOptions.NO_KEEP_SESSION]) : arguments);
							request = parsed;
							// A query is not a compile: no collection after it, so the next keystroke's query is not held behind one.
							if (requesterGone(client)) {
								answered = true;
								_ = client.close();
							} else {
								queryConnected(client, parsed, query, session, editorQueries);
								send(client, Status(0));
								answered = true;
								_ = client.close();
								editorQueries.indexWorkspace();
							}
					}
					if (activity && running)
						try
							publishState()
						catch (_:Exception) {}
					if (!answered)
						send(client, Status(status));
				} catch (error:Exception) {
					// A failed compile rolled back its own transaction (`CompilationTransaction`), so the session keeps the last good
					// build and its live history: the edit that fixes the error patches the module the host runs.
					// Keep internal failures in the worker log without changing the protocol or printing source diagnostics twice.
					if (request != null && CompilerSession.traceFailures(request) && !(error is CompileError)
						&& !(error is UsageError)) {
						var stage = answered ? "background compile" : "compile";
						println('$stage failed for ${request.entry}: ' + error.details());
					} else if (answered)
						println("background compile failed: " + '$error');
					if (!answered)
						try {
							var failed = request;
							if ((error is CompileError) && failed != null) {
								var failure:CompileError = cast error;
								send(client, Diagnostics(new DiagnosticPrinter(failed,
									session.sourcePlaces).errors(failure.diagnostics)));
							} else
								send(client, Message('$error'));
							send(client, Status(1));
						} catch (_:Exception) {}
				}
				if (!answered) {
					if (compiled)
						awaitRequesterClose(client);
					_ = client.close();
				}
				// Before the next request is accepted, so it finds the published module whole.
				var finish = afterReply;
				afterReply = null;
				if (finish != null) {
					finish();
					finish = null;
				}
				request = null;
				if (built != null) {
					// Written now, not at the next pause as the query store is: another project's first build may follow at once and
					// start from these units, and once a session has saved them there is little to do.
					session.saveUnitCache(built);
					if (once)
						onceBuilt = built;
					else
						session.deferQueryStore(built);
				}
				// Only after a compile: a collection after pings would land on the next edit's path.
				if (compiled) {
					// Live builds also retain a session, but have no query store to trigger cold packing at idle.
					var remade = session.remadeMuch(),
						pack = !once
							&& (firstBuild && built != null && (built.live || session.hasDeferredQueryStore())
							|| remade);
					session.betweenBuilds(pack ? Paths.directory(HostFiles.absolutePath(statePath)) : null);
					// What a rebuild superseded stays in the files it was moved to until they empty: its pages leave the
					// resident set now, and those a build reads come back from the system's page cache.
					if (pack && remade && !firstBuild)
						QueryStoreFiles.evictMapped();
					if (built != null)
						firstBuild = false;
					// The pool's workers outlive the build parked, with its last pieces of work in their stack frames, which a
					// collection scans conservatively: stopped, they keep none of it into the next edit.
					Parallel.releaseWorkers();
					// What the session keeps from one edit to the next: the build's result and its response are gone.
					PeakProbe.mark("request-done");
					if (compiler.driver.SessionMemoryReport.isEnabled())
						compiler.driver.SessionMemoryReport.print("request-done", session);
					// Beside the census, which does not see them: the store's segments, mapped outside the collector's heap.
					if (PeakProbe.on())
						Console.writeError("store request-done mapped "
							+ '${Math.round(QueryStoreFiles.mappedBytes() / 1048576)}' + " MB\n");
					if (built != null && Environment.variable("HAXEON_COMPILER_CENSUS") != null
						&& CompilerMemoryCensus.run(session))
						running = false;
					if (!once && running) {
						compacts = !ProcessMemory.betweenRequests();
						evicts = true;
					}
				}
				if (activity)
					idleDeadline = Clock.unixTime() + idleSeconds;
			}
		} catch (error:Exception) {
			Console.writeError("Compiler server stopped: " + '$error' + "\n");
		}
		recordLiveState(session);
		if (once)
			saveOneShotQueryStore(session, onceBuilt);
		else
			saveQueryStore(session);
		// Keep accepting connections in the kernel until the history and the store are ready for a replacement.
		// Remove the rendezvous before closing, so a new worker can only publish after this deletion.
		try {
			if (HostFiles.readText(statePath) == descriptor)
				HostFiles.deleteFile(statePath);
		} catch (_:Exception) {}
		_ = listener.close();
		if (shutdown != null) {
			try
				send(shutdown, Status(0))
			catch (_:Exception) {}
			_ = shutdown.close();
		}
	}

	/**
	 * Compiles, or checks (`--no-output`), and publishes what the requester waits for. A disconnected requester cancels only
	 * its own transaction, before the next request is accepted.
	 */
	static function compileConnected(client:Null<TcpStream>, request:CompilerRequest,
			session:CompilerSession):ServedCompile {
		var cancellation = new CancellationToken();
		var retyped = 0;
		var failure:Null<Exception> = null;
		var fullModule = new FullModuleWrite();
		// Stage every artifact so cancellation preserves the previous successful publication.
		var outputs:Array<{temporary:String, destination:String}> = [];
		// Of one length whatever the number drawn, so the paths a build stages under allocate alike from one build to the next.
		var stagingSuffix = ".request-" + Format.hex(SystemRandom.next(0x3fffffff), 8).toUpperCase();
		function stage(destination:Null<String>, ?suffixes:Array<String>):Null<String> {
			if (destination == null)
				return null;
			var temporary = destination + stagingSuffix;
			for (suffix in suffixes ?? [""])
				outputs.push({temporary: temporary + suffix, destination: destination + suffix});
			return temporary;
		}
		// Staged in the order they are published in.
		var stagedOutput = stage(request.output, [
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
		]),
			stagedApiJson = stage(request.apiJsonOutput),
			stagedIr = stage(request.irOutput),
			stagedInputs = stage(request.inputsOutput),
			stagedFfiHeader = stage(request.ffiHeader),
			stagedBaseline = stage(request.baselineOutput);
		var staged:CompilerRequest = request with {
			output: stagedOutput ?? request.output,
			apiJsonOutput: stagedApiJson,
			irOutput: stagedIr,
			inputsOutput: stagedInputs,
			ffiHeader: stagedFfiHeader,
			baselineOutput: stagedBaseline,
			publishedOutput: request.output != null ? request.output : request.publishedOutput
		};
		var promoted:Map<String, Bool> = [];
		var output = request.output;
		// A live patch is published mid-request, ahead of the module: the destination marker goes first so no host reloads
		// the previous module against the new description, and the patch, description and stamp follow in the host's order.
		var publishEarly = () -> {
			if (output == null)
				return;
			if (HostFiles.exists(output + ".live.full"))
				HostFiles.deleteFile(output + ".live.full");
			for (suffix in [".hlp", ".live.patch.json", ".live.json", ".live.stamp"]) {
				var temporary = output + stagingSuffix + suffix;
				if (HostFiles.exists(temporary)) {
					CompilerDriver.replaceFile(temporary, output + suffix);
					promoted.set(output + suffix, true);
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
				retyped = request.noOutput ? CompilerDriver.check(staged, progress, session, cancellation,
					diagnostics, fullModule).retyped.length : CompilerDriver.compile(staged, progress, session,
					cancellation, publishEarly, diagnostics, fullModule).metrics.retypedFunctions
			catch (error:Exception) {
				failure = error;
			}
			if (counting)
				AllocationCensus.end();
		}
		// Everything this thread needs while the compile runs is made before it starts: an allocation here would take heap from
		// among the compile's, at moments the clock picks, and two builds of the same sources would lay out their heap differently.
		var compile:Null<std.thread.Thread<Void>> = null;
		function finished():Bool {
			var running = compile;
			return running == null || running.wait(REQUESTER_POLL_SECONDS);
		}
		try {
			// The person who asked for the build waits on it: else a loaded machine may run it on efficiency cores.
			compile = std.thread.Thread.spawn("haxeon.compile", run, std.thread.Thread.ThreadUrgency.Interactive);
			watchRequester(client, finished, cancellation);
		} catch (_:Exception)
			cancellation.cancel();
		// Joined, not only finished: the collection after the build must not scan the thread's stack, whose stale values it would
		// keep alive, more or fewer as the thread happens to be further along leaving.
		var started = compile;
		if (started != null)
			started.join();
		// A compile that finished committed its state, so its artifacts are published even when its requester left: the session's
		// next build starts from them.
		var thrown = failure;
		if (thrown != null) {
			session.descriptors.forget();
			for (output in outputs)
				try
					if (HostFiles.exists(output.temporary))
						HostFiles.deleteFile(output.temporary)
				catch (_:Exception) {}
			throw thrown;
		}
		CompilerMemoryLog.record(request.output, session);
		// A check builds nothing: what it can publish is its API description (`--api-json`), and its persisted check
		// result is recorded after the reply is sent so warm checks do not wait on walking source roots.
		if (request.noOutput) {
			var description = request.apiJsonOutput;
			if (description != null && HostFiles.exists(description + stagingSuffix))
				CompilerDriver.replaceFile(description + stagingSuffix, description);
			return {retyped: retyped, afterReply: fullModule.pending ? fullModule.run : null};
		}
		var markerDestination = request.output + ".live.full";
		if (request.output != null && HostFiles.exists(markerDestination))
			HostFiles.deleteFile(markerDestination);
		// Promotes what is staged and not yet promoted, in `outputs`' order, which ends with the marker. The requester does not wait
		// for the disk to take the module: `written` asks for that once it has its answer.
		var unwritten:Array<String> = [];
		function promote():Void
			for (output in outputs) {
				if (promoted.exists(output.destination))
					continue;
				if (HostFiles.exists(output.temporary)) {
					CompilerDriver.replaceFile(output.temporary, output.destination, PublishedFile.replace);
					promoted.set(output.destination, true);
					unwritten.push(output.destination);
				} else if (output.destination.endsWith(".hlp") && HostFiles.exists(output.destination))
					HostFiles.deleteFile(output.destination);
			}
		function written():Void {
			for (path in unwritten)
				PublishedFile.startWriting(path);
			unwritten = [];
		}
		promote();
		if (!fullModule.pending || (request.output != null && !HostFiles.exists(request.output))) {
			if (fullModule.pending) {
				fullModule.run();
				promote();
			}
			session.confirmPublishedOutput(request.output);
			return {retyped: retyped, afterReply: written};
		}
		// The requester's patch is published and applied without these files: they are written after it has its answer. A
		// failure leaves the marker absent, so no host reloads a module the published description does not describe, and the
		// next build, finding no intact output, writes them all again.
		return {retyped: retyped,
			afterReply: () -> {
				var started = Clock.unixTime();
				try {
					fullModule.run();
					promote();
					written();
					session.confirmPublishedOutput(request.output);
					println('wrote the full module after the reply: ${Math.round((Clock.unixTime() - started) * 1000)} ms');
				} catch (error:Exception) {
					session.descriptors.forget();
					for (output in outputs)
						try
							if (HostFiles.exists(output.temporary))
								HostFiles.deleteFile(output.temporary)
						catch (_:Exception) {}
					println("could not write the full module: " + '$error');
				}
			}
		};
	}

	/**
	 * Lints in the session a check with `request` prepares (`TypedLint.findInSession`), which is the check's own when `request` is
	 * what the project's check sends, and returns the status `haxeon lint` exits with, or `LINT_OUTSIDE_PROGRAM` when a file is
	 * not a source of the program. Nothing is built and nothing is published: the analysis leaves the session as a check leaves
	 * it, typed, so the next check or lint of the project starts from it. The query store is not written for it, as it holds
	 * nothing a build did not.
	 */
	static function lintConnected(client:TcpStream, request:CompilerRequest, lint:LintRequest,
			session:CompilerSession):Int {
		if (!request.noOutput)
			throw new UsageError("A lint request prepares its session as a check does: its arguments take --no-output");
		var compiler = session.prepare(request, _ -> {}),
			report = TypedLint.findInSession(compiler, request.entry, lint.rule, lint.files,
				line -> send(client, Diagnostics(line)));
		if (report == null)
			return CompilerServerProtocol.LINT_OUTSIDE_PROGRAM;
		for (line in report.lines)
			send(client, Message(line));
		return report.lines.length > 0 || report.failed ? 1 : 0;
	}

	/**
	 * Lints across projects with the compilers `kept` has, and leaves it those of this lint; returns the status `haxeon lint` exits
	 * with, or `LINT_OUTSIDE_PROGRAM`, having sent nothing, when the lint could not be done here.
	 */
	static function lintWorkspaceConnected(client:TcpStream, lint:WorkspaceLintRequest, kept:LintCompilers):Int {
		var started = Clock.unixTime(), report:TypedLintReport;
		kept.begin();
		try {
			var workspace = lint.workspace, files = lint.files;
			if (workspace != null)
				report = TypedLint.findWorkspace(lint.rule, workspace.file, workspace.paths,
					Paths.directory(workspace.file), lint.stdlib, workspace.policy, true, kept);
			else
				report = TypedLint.findFiles(lint.rule, files ?? [], lint.stdlib, kept);
		} catch (error:Exception) {
			kept.end();
			println('lint ${lint.rule} left to a process of its own: ${error}');
			return CompilerServerProtocol.LINT_OUTSIDE_PROGRAM;
		}
		kept.end();
		println('lint ${lint.rule}: ${Math.round((Clock.unixTime() - started) * 1000)} ms, ${kept.reused} compilers reused, ${kept.made} made, ${kept.recalled} answers kept');
		for (line in report.errors ?? [])
			send(client, Diagnostics(line));
		for (line in report.lines)
			send(client, Message(line));
		return report.lines.length > 0 || report.failed ? 1 : 0;
	}

	/**
	 * Analyses as an editor asks (`Analyze`) in the session a check with `request` prepares, the check's own when `request` is what
	 * the project's check sends (the language server reads it from `build.execution.CompilerClient.checkSessionLink`). The
	 * program is typed as the check types it, with the files' modules as roots and each module that does not parse typed as the
	 * parser repairs it, and with the overlays in place of their files' text only while it runs (`CompilerSession.withOverlays`).
	 * Each file of the program gets its diagnostics, which a failed typing leaves on its modules too, and, when the check requires
	 * its package's documentation, E1032 for each undocumented declaration of a module it describes, as the check reports them
	 * (`CompilerDriver.requiresDocumentation`), from the semantic program the analysis typed with the overlays, and what the typed
	 * lint rules the editor asks for find in it (`ModuleLint`), read from what was typed. A file the session
	 * has not loaded gets none, and the editor analyses it itself. Nothing is built or published, and no query store is owed for
	 * it.
	 */
	static function analyzeConnected(client:TcpStream, request:CompilerRequest, analysis:EditorAnalysis,
			session:CompilerSession):Void
		for (answer in editorDiagnostics(request, analysis, session))
			send(client, FileDiagnostics(answer.file, answer.diagnostics));

	/**
	 * What `analyzeConnected` answers. The program is kept when only bodies fail (`AnalysisRequest.keepsFailedBodies`), so an edit
	 * beside an error types the changed and failed bodies alone; a check or lint after it types the failed ones again.
	 */
	static function editorDiagnostics(request:CompilerRequest, analysis:EditorAnalysis,
			session:CompilerSession):Array<{
				file:String,
				diagnostics:Array<ServedDiagnostic>
			}> {
		if (!request.noOutput)
			throw new UsageError("An editor's analysis prepares its session as a check does: its arguments take --no-output");
		session.prepare(request, _ -> {});
		var answers:Array<{file:String, diagnostics:Array<ServedDiagnostic>}> = [];
		session.withOverlays(analysis.overlays, active -> {
			var byPath:Map<String, ModuleState> = [];
			for (state in active.modules)
				if (Paths.isAbsolute(state.source.physicalPath))
					byPath.set(Paths.key(state.source.physicalPath), state);
			var roots:Array<String> = [];
			for (file in analysis.files) {
				var state = byPath.get(Paths.key(file));
				if (state != null && roots.indexOf(state.name) < 0)
					roots.push(state.name);
			}
			var failure:Null<CompileError> = null;
			if (roots.length > 0) {
				for (name in CompilerDriver.checkRoots(request, active))
					if (roots.indexOf(name) < 0)
						roots.push(name);
				try
					active.analyze(request.entry, null, {
						requireEntry: request.entry != ModuleReachability.NO_ENTRY,
						roots: roots,
						repairsSyntax: true,
						indexSemantics: false,
						keepsFailedBodies: true,
						describesDeclarations: request.options.requireDocumentation,
						fastCheck: !request.options.requireDocumentation,
						auditsNoGc: true
					})
				catch (error:CompileError)
					failure = error;
			}
			for (file in analysis.files) {
				var before = byPath.get(Paths.key(file));
				if (before == null)
					continue;
				// The analysis puts a copy in place of a module it types again.
				var state = active.modules.get(before.name) ?? before;
				// A failed typing left the semantic program of other text: the errors are what the file shows.
				var undocumented = (failure == null && CompilerDriver.requiresDocumentation(request,
					state)) ? DocumentationCoverage.ofModule(active, state) : [];
				var diagnostics = servedDiagnostics(active, state, failure, undocumented);
				for (asked in analysis.lint ?? [])
					if (asked.file == file)
						for (finding in ModuleLint.find(active, state, asked.rules))
							diagnostics.push({
								start: finding.start,
								end: finding.end,
								severity: EditorMessages.LINT_SEVERITY,
								code: finding.rule,
								message: finding.message
							});
				answers.push({file: file, diagnostics: diagnostics});
			}
		});
		return answers;
	}

	/**
	 * Answers an editor's query (`Query`) in the session a check with `request` prepares, as `analyzeConnected` analyses in it: the
	 * program is typed as the check types it, with the query's module as a root, or each of the program's own modules for a query
	 * that reads the program (`EditorQueries.readsProgram`; each module that does not parse typed as the parser repairs it), and the
	 * overlays in place only while it runs (`CompilerSession.withOverlays`), and the answer reads what that
	 * typing left (`compiler.service.EditorQueries`), with the semantic models it needs made on demand
	 * (`compiler.semantic.EditorModels`): the session's own analyses make none. A failed typing still answers, from what it typed.
	 * A file the session has not loaded is answered `loaded: false`, and the editor answers it itself.
	 */
	static function queryConnected(client:TcpStream, request:CompilerRequest, query:EditorQuery,
			session:CompilerSession,
			editorQueries:compiler.service.EditorQueries):Void {
		if (!request.noOutput)
			throw new UsageError("An editor's query prepares its session as a check does: its arguments take --no-output");
		session.prepare(request, _ -> {});
		var answer:Null<compiler.service.EditorMessages.EditorAnswer> = null;
		session.withOverlays(query.overlays, active -> {
			var state:Null<ModuleState> = null, key = Paths.key(query.file);
			for (candidate in active.modules)
				if (Paths.isAbsolute(candidate.source.physicalPath) && Paths.key(candidate.source.physicalPath) == key)
					state = candidate;
			// A query of the program types each of its own modules, with the bodies of all of them for one that reads every body
			// (references, rename, calls), else of the query's module alone.
			var roots:Array<String> = state == null ? [] : [state.name],
				bodies:Map<String, Bool> = state == null ? [] : [state.name => true];
			if (compiler.service.EditorQueries.readsProgram(query.kind)
				&& (state != null || !compiler.service.EditorQueries.readsFile(query.kind))) {
				for (name in compiler.service.EditorQueries.programModules(active))
					if (roots.indexOf(name) < 0)
						roots.push(name);
				if (compiler.service.EditorQueries.readsEveryBody(query.kind))
					bodies = [for (name in roots) name => true];
			}
			// A failed typing leaves the modules as they were, typed from other text: the answer reads what it typed instead, and a
			// code action the fixes of its diagnostics.
			var recovered:Array<compiler.types.TypedAst.TypedFunction> = [], failed:Array<Diagnostic> = [];
			if (roots.length > 0) {
				for (name in CompilerDriver.checkRoots(request, active))
					if (roots.indexOf(name) < 0)
						roots.push(name);
				try
					active.analyze(request.entry, null, {
						requireEntry: request.entry != ModuleReachability.NO_ENTRY,
						roots: roots,
						repairsSyntax: true,
						indexSemantics: false,
						indexedBodyModules: bodies,
						readsBodies: true,
						keepsFailedBodies: true,
						fastCheck: true
					})
				catch (failure:compiler.types.typing.TypingFailure) {
					recovered = failure.typed.concat(failure.partial);
					failed = failure.diagnostics;
				} catch (failure:CompileError)
					failed = failure.diagnostics;
			}
			active.state.editorModels.recover(recovered);
			answer = editorQueries.answer(active, request.stdlib, query, failed);
		});
		var given = answer;
		if (given == null)
			throw new InternalError("An editor's query was not answered");
		send(client, QueryAnswer(given));
	}

	/**
	 * Whether the client of a request has closed its connection before the request is served: it gave up waiting (an editor whose
	 * request was cancelled while a build held the server). A client sends nothing after its request, so a readable connection is
	 * one at its end.
	 */
	static function requesterGone(client:TcpStream):Bool
		return try client.waitReadable(0).unwrap() catch (_:Exception) true;

	/**
	 * The diagnostics an editor shows for `state` after an analysis: its own, each warning at the level the request's rules give it
	 * (`Compiler.leveledWarning`), those of `failure` in its file that it does not hold, and `undocumented`, once each.
	 */
	static function servedDiagnostics(active:Compiler, state:ModuleState, failure:Null<CompileError>,
			undocumented:Array<Diagnostic>):Array<ServedDiagnostic> {
		var served:Array<ServedDiagnostic> = [], seen:Map<String, Bool> = [];
		function add(diagnostic:Diagnostic):Void {
			var shown = diagnostic.severity.match(Warning) ? active.leveledWarning(state, diagnostic) : diagnostic;
			if (shown == null)
				return;
			var key = shown.code + ":" + shown.span.start + ":" + shown.span.end + ":" + shown.message;
			if (seen.exists(key))
				return;
			seen.set(key, true);
			served.push({
				start: shown.span.start,
				end: shown.span.end,
				severity: shown.severity.match(Warning) ? "Warning" : "Error",
				code: shown.code,
				message: shown.message
			});
		}
		for (diagnostic in state.diagnostics)
			add(diagnostic);
		if (failure != null)
			for (diagnostic in failure.diagnostics)
				if (Paths.equals(diagnostic.span.file.physicalPath, state.source.physicalPath))
					add(diagnostic);
		for (diagnostic in undocumented)
			add(diagnostic);
		return served;
	}

	/**
	 * Grace window after publishing the rendezvous before a worker that has not yet accepted a client request can be retired
	 * by another build's budget sweep: gives its starter time to connect and send its first request without holding `sessions.lock`.
	 */
	static inline final STARTUP_GRACE_SECONDS = 0.75;

	/**
		How long the server waits for a following request before it writes what a build left to write: a live publication's
		history and the query store. Encoding them takes up to seconds and holds the server, so it waits out a pause in editing,
		not the gap between two saves; a server that exits (idle, shut down) writes them first, so only a crash loses what was
		not written, and the next session starts from what was.
	 **/
	static inline final PAUSE_SECONDS = 10.0;

	/** `PAUSE_SECONDS`, or `HAXEON_COMPILER_PAUSE_SECONDS`, which a test shortens. */
	static function pauseTimeout():Float {
		var value = Environment.variable("HAXEON_COMPILER_PAUSE_SECONDS"),
			parsed = value == null ? Math.NaN : NumberText.parseFloat(value);
		return parsed > 0 ? parsed : PAUSE_SECONDS;
	}

	/** How many facts of deleted declarations a session may keep before a pause ends its process (`CompilerSession.outgrown`). */
	static inline final DEAD_NAMES_KEPT = 8192;

	/** `DEAD_NAMES_KEPT`, or `HAXEON_COMPILER_DEAD_NAMES`, which a test lowers. */
	static function deadNamesKept():Int {
		var value = Environment.variable("HAXEON_COMPILER_DEAD_NAMES"),
			parsed = value == null ? null : NumberText.parseIntPrefix(value);
		return parsed == null || parsed < 1 ? DEAD_NAMES_KEPT : parsed;
	}

	/**
	 * Writes the query store the last build left to write (`CompilerSession.deferQueryStore`); returns whether it wrote it. `last`
	 * says that the process ends after it.
	 */
	static function saveQueryStore(session:CompilerSession, last = false, waits = false):Bool {
		if (!session.hasDeferredQueryStore())
			return false;
		var started = Clock.unixTime(),
			unwritten = waits ? session.saveAndEvictDeferred()
				: session.saveDeferredQueryStore(last);
		println(unwritten == null
			? 'wrote the query store: ${Math.round((Clock.unixTime() - started) * 1000)} ms'
			: "query store not written: "
			+ unwritten);
		return unwritten == null;
	}

	/**
		Writes the query store of a one-shot server (`--once`) after answering its client, dropping the compiler and session
		caches before streaming (`CompilerSession.saveOneShotQueryStore`).
	 **/
	static function saveOneShotQueryStore(session:CompilerSession, request:Null<CompilerRequest>):Void {
		if (request == null || !request.queryStore.match(ReadWrite(_)))
			return;
		var started = Clock.unixTime();
		try {
			var written = session.saveOneShotQueryStore(request);
			println(written
				? 'wrote the query store: ${Math.round((Clock.unixTime() - started) * 1000)} ms'
				: "query store not written: another process held the store lock");
		} catch (error:Exception)
			println("query store not written: "
				+ (CompilerSession.traceFailures(request) ? error.details() : error.message));
	}

	static function recordLiveState(session:CompilerSession):Void {
		if (!session.hasUnrecordedLiveState())
			return;
		var started = Clock.unixTime();
		try {
			if (session.recordLiveState())
				println('recorded live history: ${Math.round((Clock.unixTime() - started) * 1000)} ms');
		} catch (error:Exception) {
			println("could not record live history: " + '$error');
		}
	}

	static function idleTimeout():Float {
		var value = Environment.variable("HAXEON_COMPILER_IDLE_SECONDS"),
			parsed = value == null ? null : NumberText.parseIntPrefix(value);
		return parsed == null || parsed < 1 ? 90 : parsed;
	}

	/** How often the server looks at a compile's requester while the compile runs. */
	static inline final REQUESTER_POLL_SECONDS = 0.05;

	/**
		Waits until `finished` (which waits up to REQUESTER_POLL_SECONDS) says the compile is done, watching `client` meanwhile:
		a requester that closes the connection or sends anything, which the protocol never does, cancels it, and the wait goes on
		until the compile stops. A background compile has no requester. It allocates nothing until then
		(`TcpStream.waitReadable`); it throws what polling the connection throws.
	 **/
	static function watchRequester(client:Null<TcpStream>, finished:() -> Bool, cancellation:CancellationToken):Void {
		var watched = client;
		if (watched != null)
			while (!finished())
				if (watched.waitReadable(0).unwrap()) {
					cancellation.cancel();
					_ = watched.read(Bytes.alloc(1));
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
	static function awaitRequesterClose(client:TcpStream):Void {
		var deadline = Clock.unixTime() + REQUESTER_CLOSE_SECONDS;
		try {
			client.shutdown(Shutdown.Write).unwrap();
			setTimeouts(client, REQUESTER_CLOSE_SECONDS);
			var byte = Bytes.alloc(1);
			while (Clock.unixTime() < deadline)
				switch client.read(byte) {
					case Ok(count) if (count > 0):
					case _:
						return;
				}
		} catch (_:Exception) {}
	}

	static function send(client:TcpStream, response:CompilerServerResponse):Void
		CompilerServerProtocol.writeResponse(client, response);

	/** Makes reads and writes on `client` fail after waiting `seconds`. */
	static function setTimeouts(client:TcpStream, seconds:Float):Void {
		client.setReadTimeout(seconds).unwrap();
		client.setWriteTimeout(seconds).unwrap();
	}
}

/** A served compile or check: how many functions it typed again, and what it left to write after its answer. */
typedef ServedCompile = {
	/** How many functions the request typed again. */
	var retyped:Int;

	/**
	 * What is done once the requester has its answer: asking the disk to take the published files and, after a live patch, the full
	 * module's writes it defers (`CompilerDriver.compile`'s `finishLater`). Null when nothing is.
	 */
	var afterReply:Null<() -> Void>;
}
