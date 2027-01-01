import compiler.core.DynamicJson;
import editor.lsp.DesktopLspHostExtensions;
import editor.lsp.LspDispatcher;
import editor.lsp.LspProtocol;
import runtime.DynamicAccess;
import runtime.NumberText;
import std.process.Environment;
import std.thread.Mutex;
import std.thread.Semaphore;
import std.time.Clock;

class ProfilerHotReloadLspMain {
	static function main():Void {
		var args = Environment.arguments(),
			port = args.length == 1 ? NumberText.parseIntPrefix(args[0]) : null;
		if (port == null)
			throw "Usage: profiler-hot-reload-lsp-test.hl PORT";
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
			dispatcher.dispatch(command(1, "haxeon.profiler.connect", {
				port: port,
				timeoutSeconds: 3.0,
				leafCapacity: 64,
				maxEntries: 500
			}));
			var connected = waitFor(messages, mutex, available, value -> value.id == 1);
			if (DynamicAccess.hasField(connected, "error"))
				throw DynamicJson.stringify(connected);
			dispatcher.dispatch(command(2, "haxeon.profiler.start", {sampleRate: 250, pollIntervalMs: 50}));
			var started = waitFor(messages, mutex, available, value -> value.id == 2);
			if (DynamicAccess.hasField(started, "error"))
				throw DynamicJson.stringify(started);
			if (started.result.metadataSchema != 4)
				throw "Hot-reload profiling requires metadata schema 4";
			var changed = waitFor(messages, mutex, available,
				value -> value.method == "haxeon/profilerMetadataChanged");
			if (changed.params.oldRevision != 1 || changed.params.newRevision != 2)
				throw "Profiler reported the wrong module revision transition";
			var moduleId:String = changed.params.moduleId;
			var snapshot = bothRevisions(dispatcher, messages, mutex, available, moduleId);
			if (snapshot.metadataChanges.length == 0)
				throw "Snapshot omitted revision history";
			var mergedRevisionNode = false;
			for (node in cast(snapshot.view.flameGraph, Array<Dynamic>))
				if (node.revisions.length > 1)
					mergedRevisionNode = true;
			if (!mergedRevisionNode || snapshot.view.revisionMarkers.length == 0)
				throw "Editor profiling view did not merge hot-reload revisions";
			dispatcher.dispatch(command(3, "haxeon.profiler.pause", {}));
			var paused = waitFor(messages, mutex, available, value -> value.id == 3);
			if (paused.result.unresolvedFrames != 0)
				throw "Hot reload produced unresolved profiler frames";
			dispatcher.dispatch(command(4, "haxeon.profiler.disconnect", {}));
			waitFor(messages, mutex, available, value -> value.id == 4);
		} catch (error:Dynamic) {
			dispatcher.finish();
			throw error;
		}
		dispatcher.finish();
		println("PASS: realtime profiling retained attribution across hot reload");
	}

	/**
	 * A full snapshot, which the pushed notifications are deltas of, holding functions of the module's revisions 1 and 2 with every
	 * frame resolved.
	 */
	static function bothRevisions(dispatcher:LspDispatcher, messages:Array<String>, mutex:Mutex, available:Semaphore,
			moduleId:String):Dynamic {
		var deadline = Clock.unixTime() + 16.0, id = 100;
		while (Clock.unixTime() < deadline) {
			dispatcher.dispatch(command(id, "haxeon.profiler.snapshot", {}));
			var answer = waitFor(messages, mutex, available, value -> value.id == id);
			if (DynamicAccess.hasField(answer, "error"))
				throw DynamicJson.stringify(answer);
			var result = answer.result, oldFound = false, newFound = false;
			for (aggregate in cast(result.functions, Array<Dynamic>)) {
				var key:String = aggregate.key;
				if (key.startsWith(moduleId + ":1:"))
					oldFound = true;
				if (key.startsWith(moduleId + ":2:"))
					newFound = true;
			}
			if (oldFound && newFound && result.unresolvedFrames == 0)
				return result;
			id++;
			Clock.sleep(0.1);
		}
		throw "Timed out waiting for samples of both module revisions";
	}

	static function waitFor(messages:Array<String>, mutex:Mutex, available:Semaphore, predicate:Dynamic->Bool):Dynamic {
		var deadline = Clock.unixTime() + 16.0, index = 0;
		while (Clock.unixTime() < deadline) {
			mutex.acquire();
			var pending = messages.slice(index);
			index = messages.length;
			mutex.release();
			for (message in pending) {
				var parsed:Dynamic = DynamicJson.parse(message);
				if (predicate(parsed))
					return parsed;
			}
			available.tryAcquire(deadline - Clock.unixTime());
		}
		throw "Timed out waiting for hot-reload profiler data";
	}

	static function command(id:Int, name:String, options:Dynamic):String
		return DynamicJson.stringify({
			jsonrpc: "2.0",
			id: id,
			method: "workspace/executeCommand",
			params: {command: name, arguments: [options]}
		});
}
