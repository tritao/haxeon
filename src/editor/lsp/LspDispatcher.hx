package editor.lsp;

import compiler.core.InternalError;
import compiler.driver.ProcessMemory;
import haxe.Json;
import sys.thread.Condition;
import sys.thread.Lock;
import sys.thread.Thread;

private typedef LspDispatchTask = {
	final message:String;
	final ?parsed:Dynamic;
	final ?method:Null<String>;
	final ?requestId:Dynamic;
	final diagnostics:Bool;
	final workspaceIndex:Bool;
	final stop:Bool;
	final generation:Int;
	final ?submittedAt:Float;
}

/** Ordered compiler lane with immediate cancellation and debounced diagnostics. */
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

	/** Released with every task queued: the wait with a limit that `Condition` has not under every compiler (`settle`). */
	final arrived = new Lock();
	final debounceWake = new Lock();
	final debounceStopped = new Lock();
	final stopped = new Lock();
	var debounceGeneration = 0;
	var workspaceIndexScheduled = false;
	var diagnosticsPending = false;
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
		Thread.create(() -> {
			std.thread.Thread.nameCurrent("haxeon.lsp.dispatch");
			// Requests and diagnostics as the person types: else a loaded machine may answer them from efficiency cores.
			std.thread.Thread.setCurrentUrgency(Interactive);
			run();
		});
		Thread.create(() -> {
			std.thread.Thread.nameCurrent("haxeon.lsp.debounce");
			runDebounce();
		});
	}

	/** Enqueue one message. Returns true when it is an exit notification. */
	public function dispatch(message:String):Bool {
		var parsed = parseMessage(message),
			method = parsedMethod(parsed);
		if (method == "$/cancelRequest") {
			protocol.handleParsed(parsed);
			return false;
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
			requestId:Dynamic = parsed == null ? null : Reflect.field(parsed, "id"),
			foregroundRequest = requestId != null,
			resumeDiagnostics = changesDocument
				|| (foregroundRequest && hasDiagnosticsPending()),
			workspaceChanged = method == "initialize"
				|| (changesDocument && !unchangedOpen)
				|| method == "workspace/didChangeConfiguration"
				|| method == "workspace/didChangeWorkspaceFolders";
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
		if (method == "textDocument/didChange")
			protocol.supersedeColoring(parsed);
		// Registered now rather than when the worker runs it, so a `$/cancelRequest` while it is queued is not lost.
		if (requestId != null && method != null)
			protocol.admitRequest(requestId, isColoring(method) ? parsed : null);
		if (!enqueue({
			message: message,
			parsed: parsed,
			method: method,
			requestId: requestId,
			submittedAt: Sys.time(),
			diagnostics: false,
			workspaceIndex: false,
			stop: false,
			generation: 0
		}, isColoring(method) ? coloring : interactive)) {
			if (requestId != null && method != null)
				protocol.retireRequest(requestId);
			return false;
		}
		if (unchangedOpen)
			scheduleDiagnosticsIfIdle();
		else if (resumeDiagnostics && !joinedBackground)
			scheduleDiagnostics();
		if (workspaceChanged)
			scheduleWorkspaceIndex();
		return method == "exit";
	}

	/** Cancel background work and stop after previously submitted interactive work. */
	public function finish():Void {
		available.acquire();
		if (finished) {
			available.release();
			return;
		}
		finished = true;
		debounceGeneration++;
		diagnosticsPending = false;
		debounceWake.release();
		for (task in coloring)
			protocol.retireRequest(task.requestId);
		coloring.truncate(0);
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
		stopped.wait();
		debounceStopped.wait();
		protocol.dispose();
	}

	function run():Void {
		try {
			while (true) {
				// A request whose analysis overflowed the stack answered with an error; the next one must find the guard page back.
				std.thread.Thread.recoverStackOverflow();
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
					var started = Sys.time(),
						responses = task.parsed != null
							? protocol.handleParsed(task.parsed) : protocol.handle(task.message);
					if (task.requestId != null && task.method != null)
						protocol.retireRequest(task.requestId);
					for (response in responses)
						emit(response);
					var method = task.method;
					if (method == "textDocument/definition" || method == "textDocument/typeDefinition") {
						emit(Json.stringify({
							jsonrpc: "2.0",
							method: "$/haxeon/requestTiming",
							params: {
								id: task.requestId,
								method: method,
								queueMs: task.submittedAt == null ? 0 : (started - task.submittedAt) * 1000,
								analysisMs: protocol.lastForegroundAnalysisMs,
								executionMs: (Sys.time() - started) * 1000
							}
						}));
					}
					if (protocol.shouldExit())
						break;
					if (protocol.hasPendingDiagnostics())
						scheduleDiagnosticsIfIdle();
					if (protocol.workspaceSymbolsIndexNeedsWork())
						scheduleWorkspaceIndexFromWorker();
				}
			}
		} catch (_:haxe.Exception) {}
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
		if (!finished && diagnosticsPending && !Lambda.exists(background, task -> task.diagnostics))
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

	function scheduleWorkspaceIndex():Void {
		available.acquire();
		if (finished || workspaceIndexScheduled) {
			available.release();
			return;
		}
		while (!finished && queued() >= capacity)
			available.wait();
		if (finished) {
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
			debounceWake.wait();
			var done = false;
			while (true) {
				available.acquire();
				done = finished;
				available.release();
				if (done || !debounceWake.wait(debounceSeconds))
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
			available.wait();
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
		while (arrived.wait(0)) {}
		available.release();
		if (!arrived.wait(IDLE_SECONDS))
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
			if (interactive.length > 0) {
				var next = interactive.shift();
				if (next != null) {
					task = next;
					break;
				}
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
				if (ProcessMemory.editorHasGarbage())
					settle();
				else
					available.wait();
				continue;
			}
			// Only workspace indexing is left: diagnostics were taken above.
			var nextBg = background.shift();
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

	static function parseMessage(message:String):Dynamic {
		return try Json.parse(message) catch (_:haxe.Exception) null;
	}

	static function parsedMethod(parsed:Dynamic):Null<String> {
		if (parsed == null)
			return null;
		var method:Dynamic = Reflect.field(parsed, "method");
		return (method is String) ? cast method : null;
	}
}
