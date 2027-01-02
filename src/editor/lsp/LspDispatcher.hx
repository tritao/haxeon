package editor.lsp;

import compiler.compilation.ProcessMemory;
import compiler.core.InternalError;
import compiler.core.JsonValues;
import editor.lsp.LspHostExtensions.LspDocumentLane;
import std.json.JsonValue;
import std.thread.Condition;
import std.thread.Semaphore;
import std.thread.Thread;
import std.time.Clock;

private typedef LspDispatchTask = {
	final message:String;
	final ?parsed:Null<JsonValue>;
	final ?method:Null<String>;
	final ?requestId:Null<JsonValue>;
	final diagnostics:Bool;
	final workspaceIndex:Bool;
	final stop:Bool;
	final generation:Int;
	final ?submittedAt:Float;

	/** The number of a message that changes the projects or opens a document, to publish them under (`LspSyntaxLane.publish`). */
	final ?projects:Int;
}

/**
 * Ordered compiler lane with immediate cancellation and debounced diagnostics, and beside it the lanes that need no compiler:
 * requests of one document's syntax (`LspSyntaxLane`) and the host's documents (`LspDocumentLane`), which answer while it is busy.
 */
class LspDispatcher {
	/** How long no message comes before the worker gives back memory: longer than the pauses inside a burst of requests. */
	static inline final IDLE_SECONDS = 0.05;

	final protocol:LspProtocol;
	final emit:(String) -> Void;
	final capacity:Int;
	final debounceSeconds:Float;
	final interactive:Array<LspDispatchTask> = [];

	/**
	 * Requests for semantic tokens (`isColoring`). They come after the requests a person waits for by name (a definition, a
	 * completion) and before every background task: the editor shows an edit's colors once they are answered.
	 */
	final coloring:Array<LspDispatchTask> = [];
	final background:Array<LspDispatchTask> = [];
	final available = new Condition();

	/** Released with every task queued, for a wait with a limit (`settle`). */
	final arrived = new Semaphore();
	final debounceWake = new Semaphore();
	final debounceStopped = new Semaphore();
	final syntax:LspSyntaxLane;

	/** Null when the host has no documents of its own (`LspHostExtensions`). */
	final hostDocuments:Null<LspDocumentLane>;

	/** How many messages that change the projects or open a document came (the reader thread's). */
	var projectMessages = 0;

	/** Whether the client asked to shut down (the reader thread's): the worker refuses every request after. */
	var shuttingDown = false;
	final stopped = new Semaphore();
	var debounceGeneration = 0;
	var workspaceIndexScheduled = false;
	var diagnosticsPending = false;
	var workerPaused = false;
	var finished = false;

	public function new(protocol:LspProtocol, @:escaping emit:(String) -> Void, capacity:Int = 64,
			debounceMs:Int = 150) {
		if (capacity < 1)
			throw new InternalError("LSP dispatcher capacity must be positive");
		if (debounceMs < 0)
			throw new InternalError("LSP diagnostic debounce must not be negative");
		this.protocol = protocol;
		this.emit = emit;
		this.capacity = capacity;
		debounceSeconds = debounceMs / 1000.0;
		protocol.enableDeferredDiagnostics();
		protocol.enableProfilerNotifications(emit);
		protocol.enablePartialResults(emit);
		syntax = new LspSyntaxLane(protocol, emit);
		hostDocuments = protocol.detachDocuments(emit, debounceSeconds, wakeForGarbage);
		// Requests and diagnostics as the person types: else a loaded machine may answer them from efficiency cores.
		_ = Thread.spawn("haxeon.lsp.dispatch", () -> run(), Interactive);
		_ = Thread.spawn("haxeon.lsp.debounce", () -> runDebounce());
	}

	/** Enqueue one message. Returns true when it is an exit notification. */
	public function dispatch(message:String):Bool {
		var parsed = parseMessage(message),
			method = parsedMethod(parsed);
		if (method == "$/cancelRequest") {
			protocol.handleParsed(parsed);
			// Wake the worker so an already-cancelled queued workspace/diagnostic answers -32800 promptly.
			available.acquire();
			announce();
			available.release();
			return false;
		}
		var requestId = LspWire.field(parsed, "id");
		if (method == "shutdown")
			shuttingDown = true;
		if (!shuttingDown && method != null && parsed != null) {
			final requestMethod = method;
			final lane = hostDocuments;
			if (lane != null && lane.concerns(requestMethod, parsed)) {
				answerApart(requestId, () -> lane.submit(requestMethod, parsed, requestId));
				return false;
			}
			if (requestId != null && LspSyntax.answers(requestMethod)) {
				answerApart(requestId, () -> syntax.request(requestId, requestMethod, parsed));
				return false;
			}
		}
		protocol.coldColors.follow(method, parsed);
		if (method != null && isColoring(method)) {
			var colors = protocol.coldColors.answer(method, parsed);
			if (colors != null) {
				emit(colors);
				diagnoseNow();
				return false;
			}
		}
		var unchangedOpen = method == "textDocument/didOpen" && protocol.opensUnchangedDocument(parsed),
			changesDocument = method == "textDocument/didOpen"
				|| method == "textDocument/didChange"
				|| method == "textDocument/didClose"
				|| method == "workspace/didChangeWatchedFiles",
			isSweep = method == "workspace/diagnostic",
			foregroundRequest = requestId != null && !isSweep,
			resumeDiagnostics = changesDocument
				|| (foregroundRequest && hasDiagnosticsPending());
		// A request on the document the running background pass is currently analysing waits for it instead of cancelling
		// it and typing the same closure again (`LspProtocol.joinsBackgroundAnalysis`). An edit cancels the pass; a didOpen
		// of text that already matches what the editor holds of the file does not (`LspProtocol.opensUnchangedDocument`)
		// and does not bump `debounceGeneration` when diagnostics are already pending.
		var joinedBackground = foregroundRequest && protocol.joinsBackgroundAnalysis(parsed),
			cancels = changesDocument ? !unchangedOpen : !joinedBackground;
		if (resumeDiagnostics && cancels)
			protocol.cancelPendingDiagnostics();
		// The tokens of the text before an edit are of no use after it: those asked for and not answered yet are given up, so
		// quick typing leaves no backlog of them.
		if (foregroundRequest || (changesDocument && !unchangedOpen))
			protocol.preemptWorkspaceDiagnostics();
		if (method == "textDocument/didChange")
			protocol.supersedeColoring(parsed);
		// Registered now rather than when the worker runs it, so a `$/cancelRequest` while it is queued is not lost.
		if (requestId != null && method != null)
			protocol.admitRequest(requestId, isColoring(method) ? parsed : null);
		var projects = shuttingDown || method == null || parsed == null ? null : followApart(method, parsed);
		if (!enqueue({
			message: message,
			parsed: parsed,
			method: method,
			requestId: requestId,
			submittedAt: Clock.unixTime(),
			diagnostics: false,
			workspaceIndex: false,
			stop: false,
			generation: 0,
			projects: projects
		}, isColoring(method) ? coloring : isSweep ? background : interactive)) {
			if (requestId != null && method != null)
				protocol.retireRequest(requestId);
			return false;
		}
		if (unchangedOpen)
			scheduleDiagnosticsIfIdle();
		else if (resumeDiagnostics && !joinedBackground)
			scheduleDiagnostics();
		return method == "exit";
	}

	/** Has a lane beside the worker answer request `id` (null for a notification) by `submit`, registered first as any request is. */
	function answerApart(id:Null<JsonValue>, submit:() -> Bool):Void {
		if (id != null)
			protocol.admitRequest(id);
		if (!submit() && id != null)
			protocol.retireRequest(id);
	}

	/**
	 * Tells the other lanes of notification or request `method`, before the worker is given it, when it concerns them. Returns the
	 * number the worker publishes the projects under once it handled the message, null when that leaves them as they are.
	 */
	function followApart(method:String, parsed:JsonValue):Null<Int>
		return switch method {
			case "textDocument/didChange", "textDocument/didClose":
				syntax.documentChanged(method, parsed, projectMessages);
				null;
			case "textDocument/didOpen":
				syntax.documentChanged(method, parsed, ++projectMessages);
				projectMessages;
			case "initialize", "workspace/didChangeWorkspaceFolders", "workspace/didChangeConfiguration":
				if (method != "workspace/didChangeConfiguration")
					hostDocuments?.submit(method, parsed, null);
				syntax.projectsWillChange(++projectMessages);
				projectMessages;
			case "workspace/didChangeWatchedFiles":
				hostDocuments?.submit(method, parsed, null);
				if (protocol.changesProjects(parsed)) {
					syntax.projectsWillChange(++projectMessages);
					projectMessages;
				} else
					null;
			case _: null;
		}

	/** Has the worker give back the memory another lane left, once nothing comes for a moment: that lane alone never wakes it. */
	function wakeForGarbage():Void {
		if (!ProcessMemory.editorHasGarbage())
			return;
		available.acquire();
		announce();
		available.release();
	}

	/**
	 * Pauses or resumes the worker thread before its next dequeue, so tests can populate interactive and background queues
	 * together without racing the worker.
	 */
	public function setWorkerPaused(paused:Bool):Void {
		available.acquire();
		workerPaused = paused;
		if (!paused)
			announce();
		available.release();
	}

	/**
	 * Queues any pending debounced diagnostics immediately instead of waiting for `debounceMs`, so tests can verify queue
	 * ordering and generation coalescing without wall-clock sleeps.
	 */
	public function flushPendingDiagnostics():Void
		diagnoseNow();

	/**
	 * Cancel background work and stop after previously submitted interactive work. The other lanes stop after the worker, which
	 * publishes the projects they may wait for, and answer everything submitted before too.
	 */
	public function finish():Void {
		available.acquire();
		if (finished) {
			available.release();
			return;
		}
		finished = true;
		workerPaused = false;
		debounceGeneration++;
		diagnosticsPending = false;
		debounceWake.release();
		for (task in coloring)
			protocol.retireRequest(task.requestId);
		coloring.truncate(0);
		var droppedIds:Array<JsonValue> = [];
		for (task in background) {
			var id = task.requestId;
			if (id != null && task.method != null) {
				protocol.retireRequest(id);
				droppedIds.push(id);
			}
		}
		background.truncate(0);
		protocol.cancelPendingDiagnostics();
		interactive.push({
			message: "",
			diagnostics: false,
			workspaceIndex: false,
			stop: true,
			generation: 0
		});
		announce();
		available.release();
		for (droppedId in droppedIds)
			try
				emit(LspProtocol.error(droppedId, -32800, "Request cancelled"))
			catch (_:Exception) {}
		stopped.acquire();
		debounceStopped.acquire();
		syntax.finish();
		hostDocuments?.finish();
		protocol.dispose();
	}

	function run():Void {
		try {
			while (true) {
				// A request whose analysis overflowed the stack answered with an error; the next one must find the guard page back.
				Thread.recoverStackOverflow();
				var task = dequeue();
				if (task.stop)
					break;
				if (task.diagnostics) {
					if (task.generation == currentDebounceGeneration()) {
						for (response in protocol.analyzePendingDiagnostics())
							emit(response);
						var reschedule = false;
						available.acquire();
						if (task.generation == debounceGeneration) {
							if (!finished && protocol.hasPendingDiagnostics())
								reschedule = true;
							else
								diagnosticsPending = false;
						}
						available.broadcast();
						available.release();
						if (reschedule)
							scheduleDiagnostics();
					}
					if (protocol.workspaceSymbolsIndexNeedsWork())
						scheduleWorkspaceIndexFromWorker();
				} else if (task.workspaceIndex) {
					if (protocol.indexWorkspaceSymbolsChunk(4))
						enqueueWorkspaceIndexContinuation({
							message: "",
							diagnostics: false,
							workspaceIndex: true,
							stop: false,
							generation: 0
						});
					else {
						available.acquire();
						workspaceIndexScheduled = false;
						available.release();
					}
				} else {
					var started = Clock.unixTime(),
						responses = task.parsed != null
							? protocol.handleParsed(task.parsed) : protocol.handle(task.message);
					if (task.requestId != null && task.method != null)
						protocol.retireRequest(task.requestId);
					var projects = task.projects;
					if (projects != null)
						syntax.publish(protocol.syntaxProjects(projects));
					for (response in responses)
						emit(response);
					var method = task.method;
					if (method == "textDocument/definition" || method == "textDocument/typeDefinition") {
						var id = task.requestId,
							timed:String = method ?? "",
							queueMs = task.submittedAt == null ? 0.0 : (started - task.submittedAt) * 1000,
							analysisMs = protocol.lastForegroundAnalysisMs,
							executionMs = (Clock.unixTime() - started) * 1000;
						emit(LspProtocol.notification("$/haxeon/requestTiming", LspWire.json(out -> {
							out.beginObject();
							LspWire.writeUntyped(out.name("id"), id);
							out.name("method").string(timed).name("queueMs").float(queueMs).name("analysisMs")
								.float(analysisMs).name("executionMs").float(executionMs).endObject();
						})));
					}
					if (protocol.shouldExit())
						break;
					if (protocol.hasPendingDiagnostics())
						scheduleDiagnosticsIfIdle();
					if (protocol.workspaceSymbolsIndexNeedsWork())
						scheduleWorkspaceIndexFromWorker();
				}
				// Memory is given back only once the editor pauses (`settle`): a trim or compaction waits for a concurrent mark under
				// way to end (`hl_gc_trim`), and run here it held the request already queued behind this one for that long.
			}
		} catch (_:Exception) {}
		stopped.release();
	}

	function scheduleDiagnostics():Void {
		available.acquire();
		debounceGeneration++;
		diagnosticsPending = true;
		var index = background.length - 1;
		while (index >= 0) {
			if (background[index].diagnostics)
				background.splice(index, 1);
			index--;
		}
		available.release();
		debounceWake.release();
	}

	/** Has the diagnostics that wait for a pause in the edits analysed once the messages before are handled, without that wait. */
	function diagnoseNow():Void {
		available.acquire();
		if (!finished && diagnosticsPending && !background.any(task -> task.diagnostics))
			background.push({
				message: "",
				diagnostics: true,
				workspaceIndex: false,
				stop: false,
				generation: debounceGeneration
			});
		announce();
		available.release();
	}

	function scheduleDiagnosticsIfIdle():Void {
		available.acquire();
		if (finished || diagnosticsPending) {
			available.release();
			return;
		}
		debounceGeneration++;
		diagnosticsPending = true;
		available.release();
		debounceWake.release();
	}

	function hasDiagnosticsPending():Bool {
		available.acquire();
		var pending = diagnosticsPending;
		available.release();
		return pending;
	}

	function scheduleWorkspaceIndexFromWorker():Void {
		available.acquire();
		if (finished || workspaceIndexScheduled) {
			available.release();
			return;
		}
		workspaceIndexScheduled = true;
		background.push({
			message: "",
			diagnostics: false,
			workspaceIndex: true,
			stop: false,
			generation: 0
		});
		announce();
		available.release();
	}

	function enqueueWorkspaceIndexContinuation(task:LspDispatchTask):Void {
		// The dispatcher worker cannot wait for queue capacity while requeuing its
		// own low-priority slice: it is the only thread that can free capacity.
		// Reserve one extra slot for this single coalesced continuation.
		available.acquire();
		if (!finished)
			background.push(task);
		else
			workspaceIndexScheduled = false;
		announce();
		available.release();
	}

	function runDebounce():Void {
		while (true) {
			debounceWake.acquire();
			var done = false;
			while (true) {
				available.acquire();
				done = finished;
				available.release();
				if (done || !debounceWake.tryAcquire(debounceSeconds))
					break;
			}
			if (done)
				break;
			available.acquire();
			var generation = debounceGeneration;
			available.release();
			enqueueDiagnostic({
				message: "",
				diagnostics: true,
				workspaceIndex: false,
				stop: false,
				generation: generation
			});
		}
		debounceStopped.release();
	}

	/** Whether `method` asks for semantic tokens. */
	static function isColoring(method:Null<String>):Bool
		return method == "textDocument/semanticTokens/full" || method == "textDocument/semanticTokens/full/delta"
			|| method == "textDocument/semanticTokens/range";

	/** With `available` held, how many tasks wait. */
	function queued():Int
		return interactive.length + coloring.length + background.length;

	function enqueue(task:LspDispatchTask, queue:Array<LspDispatchTask>):Bool {
		available.acquire();
		while (!finished && queued() >= capacity)
			_ = available.wait();
		if (finished) {
			available.release();
			return false;
		}
		queue.push(task);
		announce();
		available.release();
		return true;
	}

	function enqueueDiagnostic(task:LspDispatchTask):Void {
		// Diagnostics must be able to pass the bounded request queue after an
		// edit, even when low-priority refreshes are already waiting.
		available.acquire();
		if (!finished)
			background.push(task);
		announce();
		available.release();
	}

	/** With `available` held, tells the threads waiting for a task that one was queued. */
	function announce():Void {
		available.broadcast();
		arrived.release();
	}

	/**
	 * With `available` held and nothing to do: waits a moment for a task and, when none comes, gives back the memory the last ones
	 * left. Messages are queued meanwhile, and the next one waits for no more than that.
	 */
	function settle():Void {
		while (arrived.tryAcquire(0)) {}
		available.release();
		if (!arrived.tryAcquire(IDLE_SECONDS))
			ProcessMemory.whileEditorIdle();
		available.acquire();
	}

	function dequeue():LspDispatchTask {
		available.acquire();
		var task:LspDispatchTask = {
			message: "",
			diagnostics: false,
			workspaceIndex: false,
			stop: false,
			generation: 0
		};
		while (true) {
			if (workerPaused && !finished) {
				_ = available.wait();
				continue;
			}
			if (interactive.length > 0) {
				var next = interactive.shift();
				if (next != null) {
					task = next;
					break;
				}
			}
			// Fast-path cancelled queued workspace/diagnostic requests so they answer -32800 immediately.
			var cancelledIndex = -1;
			for (index in 0...background.length) {
				var candidate = background[index];
				if (candidate.requestId != null && candidate.method == "workspace/diagnostic"
					&& protocol.isRequestCancelled(candidate.requestId)) {
					cancelledIndex = index;
					break;
				}
			}
			if (cancelledIndex >= 0) {
				task = background.splice(cancelledIndex, 1)[0];
				break;
			}
			if (coloring.length > 0) {
				// The visible lines' before a whole file's.
				var first = 0;
				for (index in 0...coloring.length)
					if (coloring[index].method == "textDocument/semanticTokens/range") {
						first = index;
						break;
					}
				task = coloring.splice(first, 1)[0];
				break;
			}
			var diagnosticIndex = -1;
			for (index in 0...background.length)
				if (background[index].diagnostics) {
					diagnosticIndex = index;
					break;
				}
			if (diagnosticIndex >= 0) {
				task = background.splice(diagnosticIndex, 1)[0];
				break;
			}
			if (diagnosticsPending || background.length == 0) {
				if (ProcessMemory.editorNeedsIdleCleanup())
					settle();
				else
					_ = available.wait();
				continue;
			}
			// Preemptible workspace/diagnostic runs before background workspace indexing chunks.
			var sweepIndex = -1;
			for (index in 0...background.length)
				if (!background[index].workspaceIndex) {
					sweepIndex = index;
					break;
				}
			var nextBg = sweepIndex < 0 ? background.shift() : background.splice(sweepIndex, 1)[0];
			if (nextBg != null) {
				task = nextBg;
				break;
			}
		}
		available.broadcast();
		available.release();
		return task;
	}

	function currentDebounceGeneration():Int {
		available.acquire();
		var generation = debounceGeneration;
		available.release();
		return generation;
	}

	/** The message, or null when it is not JSON (or is JSON's `null`), which the worker reports. */
	static function parseMessage(message:String):Null<JsonValue> {
		return try JsonValues.present(JsonValues.parse(message)) catch (_:Exception) null;
	}

	static function parsedMethod(parsed:Null<JsonValue>):Null<String>
		return LspWire.text(LspWire.field(parsed, "method"));
}
