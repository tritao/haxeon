import compiler.core.DynamicJson;
import editor.lsp.DesktopLspHostExtensions;
import editor.lsp.LspDispatcher;
import editor.lsp.LspProtocol;
import platform.HostFiles;
import runtime.NumberText;
import std.process.Environment;
import std.thread.Mutex;
import std.thread.Semaphore;
import std.time.Clock;

class ProfilerLspMain {
	static function main():Void {
		var args = Environment.arguments(),
			port = args.length == 1 ? NumberText.parseIntPrefix(args[0]) : null;
		if (port == null)
			throw "Usage: profiler-lsp-test.hl PORT";
		var messages:Array<String> = [],
			mutex = new Mutex(),
			available = new Semaphore(),
			protocol = LspProtocol.over(new compiler.service.LanguageService("stdlib"), true,
				new DesktopLspHostExtensions()),
			dispatcher = new LspDispatcher(protocol, message -> {
				mutex.acquire();
				messages.push(message);
				mutex.release();
				available.release();
			}, 16, 20);
		try {
			dispatcher.dispatch(request(1, "initialize", {}));
			var initialized = waitFor(messages, mutex, available, value -> value.id == 1);
			var commands:Array<Dynamic> = initialized.result.capabilities.executeCommandProvider.commands;
			if (commands.length != 9)
				throw "Profiler commands were not advertised";

			dispatcher.dispatch(command(2, "haxeon.profiler.connect", {
				port: port,
				timeoutSeconds: 3.0,
				leafCapacity: 32
			}));
			var connected = waitFor(messages, mutex, available, value -> value.id == 2);
			if (connected.result.state != "connected")
				throw "Profiler did not connect";

			dispatcher.dispatch(command(3, "haxeon.profiler.start", {
				sampleRate: 250,
				allocationInterval: 1024,
				pollIntervalMs: 25
			}));
			var started = waitFor(messages, mutex, available, value -> value.id == 3);
			if (started.result.state != "running" || started.result.metadataSchema != 4)
				throw "Profiler did not start with schema 4 metadata";
			var capturePath = SuiteOutput.path("profiler-lsp-test.hlpc");
			// A capture left by an earlier run would pass the check that this one was written.
			if (HostFiles.exists(capturePath))
				HostFiles.deleteFile(capturePath);
			dispatcher.dispatch(command(6, "haxeon.profiler.captureStart", {path: capturePath}));
			if (!waitFor(messages, mutex, available, value -> value.id == 6).result.captureActive)
				throw "Profiler capture did not start";
			waitForStream(messages, mutex, available);
			var full = locatedSnapshot(dispatcher, messages, mutex, available);
			if (full.view.callTree.length == 0
				|| full.view.flameGraph.length == 0
				|| full.view.health.bufferCapacity == "0")
				throw "Profiler snapshot omitted the editor view";
			var locatedFrame = false;
			for (stack in cast(full.stacks, Array<Dynamic>))
				for (frame in cast(stack.frameDetails, Array<Dynamic>))
					if (frame.file != null && frame.line != null)
						locatedFrame = true;
			if (!locatedFrame)
				throw "Profiler stack frames omitted source navigation metadata";
			dispatcher.dispatch(command(7, "haxeon.profiler.captureStop", {}));
			if (waitFor(messages, mutex, available, value -> value.id == 7).result.captureActive
				|| !HostFiles.exists(capturePath))
				throw "Profiler capture did not finalize";

			dispatcher.dispatch(command(4, "haxeon.profiler.pause", {}));
			var paused = waitFor(messages, mutex, available, value -> value.id == 4);
			if (paused.result.state != "paused" || paused.result.functions.length == 0
				|| paused.result.stacks.length == 0)
				throw "Paused profiler snapshot omitted aggregates";
			dispatcher.dispatch(command(5, "haxeon.profiler.disconnect", {}));
			if (waitFor(messages, mutex, available, value -> value.id == 5).result.state != "disconnected")
				throw "Profiler did not disconnect";
		} catch (error:Dynamic) {
			dispatcher.finish();
			throw error;
		}
		dispatcher.finish();
		println("PASS: LSP profiler commands stream structured snapshots");
	}

	/**
	 * Waits until the pushed notifications, each a delta of the last, have together carried samples with their stacks, allocations,
	 * GC counters, threads and view nodes. None of them may repeat the full snapshot's aggregates or view.
	 */
	static function waitForStream(messages:Array<String>, mutex:Mutex, available:Semaphore):Void {
		var counted = false,
			timeline = false,
			stacks = false,
			allocations = false,
			gcStats = false,
			threads = false,
			nodes = false;
		waitFor(messages, mutex, available, value -> {
			if (value.method != "haxeon/profilerSnapshot")
				return false;
			var params = value.params;
			if (params.view != null || params.stacks != null || params.leaves != null)
				throw "Incremental profiler notification repeated full snapshot data";
			counted = counted || params.samples > 0 && params.sampleRecords != "0" && params.generatedBytes != "0";
			timeline = timeline || params.timeline.samples.length > 0;
			stacks = stacks || params.timeline.stacks.length > 0;
			allocations = allocations || params.timeline.allocations.length > 0;
			gcStats = gcStats || params.gcStats.length > 0;
			threads = threads || params.threads.length > 0;
			nodes = nodes || params.viewDelta.nodes.length > 0;
			return counted && timeline && stacks && allocations && gcStats && threads && nodes;
		});
	}

	/**
	 * A full snapshot whose recent leaves include a sample of the program's own code, with the code offset, opcode and source file.
	 * A leaf in the runtime (a sleep, a collection) has only its address, so one snapshot may hold none.
	 */
	static function locatedSnapshot(dispatcher:LspDispatcher, messages:Array<String>, mutex:Mutex,
			available:Semaphore):Dynamic {
		var deadline = Clock.unixTime() + 5.0, id = 100;
		while (Clock.unixTime() < deadline) {
			dispatcher.dispatch(command(id, "haxeon.profiler.snapshot", {}));
			var full = waitFor(messages, mutex, available, value -> value.id == id).result, located = false;
			for (leaf in cast(full.leaves, Array<Dynamic>)) {
				if (leaf.pc == null)
					throw "Profiler leaf omitted its address";
				if (leaf.offset != null && leaf.opcodeIndex != null && leaf.file != null && leaf.file != "")
					located = true;
			}
			if (located)
				return full;
			id++;
			Clock.sleep(0.05);
		}
		throw "Profiler snapshots omitted raw leaf metadata";
	}

	static function waitFor(messages:Array<String>, mutex:Mutex, available:Semaphore, predicate:Dynamic->Bool):Dynamic {
		var deadline = Clock.unixTime() + 5.0;
		while (Clock.unixTime() < deadline) {
			mutex.acquire();
			for (message in messages) {
				var parsed:Dynamic = DynamicJson.parse(message);
				if (predicate(parsed)) {
					mutex.release();
					return parsed;
				}
			}
			mutex.release();
			available.tryAcquire(deadline - Clock.unixTime());
		}
		throw "Timed out waiting for LSP profiler message";
	}

	static function request(id:Int, method:String, params:Dynamic):String
		return DynamicJson.stringify({
			jsonrpc: "2.0",
			id: id,
			method: method,
			params: params
		});

	static function command(id:Int, name:String, options:Dynamic):String
		return request(id, "workspace/executeCommand", {command: name, arguments: [options]});
}
