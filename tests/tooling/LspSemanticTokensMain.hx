import LspTestSupport.applySemanticEdits;
import LspTestSupport.request;
import LspTestSupport.sameInts;
import LspTestSupport.utf16Length;
import LspTestSupport.utf16Of;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DynamicJson;
import compiler.core.Source.SourceFile;
import compiler.service.LanguageService;
import editor.lsp.DesktopLspHostExtensions;
import editor.lsp.LspDispatcher;
import editor.lsp.LspFeatureHandlers;
import editor.lsp.LspProtocol;
import runtime.ValueText;
import std.thread.Mutex;
import std.thread.Semaphore;
import std.thread.Thread;

/** A language service whose hover waits for the test, to hold the server's worker while messages queue behind it. */
private class HeldLanguageService extends LanguageService {
	public final entered = new Semaphore();
	public final resume = new Semaphore();

	public override function hover(path:String, position:Int):Null<String> {
		entered.release();
		resume.acquire();
		return super.hover(path, position);
	}
}

/** A server whose worker is held in a hover (`hold`), and what it answered, by request id or notification, in order. */
private class HeldServer {
	static inline final URI = "file:///workspace/Held.hx";

	final service = new HeldLanguageService("stdlib");
	final dispatcher:LspDispatcher;
	final mutex = new Mutex();
	final order:Array<String> = [];
	final answers:Map<String, Dynamic> = [];
	final arrived = new Semaphore();
	var version = 1;

	public function new() {
		dispatcher = new LspDispatcher(LspProtocol.over(service, true, new DesktopLspHostExtensions()), response -> {
			var message:Dynamic = DynamicJson.parse(response), name = ValueText.of(message.id ?? message.method);
			mutex.acquire();
			order.push(name);
			answers.set(name, message);
			mutex.release();
			arrived.release();
		}, 64, 0);
		notify("textDocument/didOpen", {
			textDocument: {
				uri: URI,
				languageId: "haxeon",
				version: version,
				text: text(version)
			}
		});
	}

	static function text(version:Int):String
		return 'function main():Int { var answer = $version; return answer; }';

	public function hold():Void {
		ask(1, "textDocument/hover", {position: {line: 0, character: 10}});
		if (!service.entered.tryAcquire(20))
			throw "the hover that holds the server did not start";
		// The diagnostics of the open may have come before the hover: only what comes from here on counts.
		mutex.acquire();
		order.truncate(0);
		answers.clear();
		mutex.release();
	}

	public function release():Void
		service.resume.release();

	public function edit(?replacement:String):Void {
		version++;
		notify("textDocument/didChange", {
			textDocument: {uri: URI, version: version},
			contentChanges: [{text: replacement ?? text(version)}]
		});
	}

	public function open(uri:String, language:String, source:String):Void
		notify("textDocument/didOpen", {
			textDocument: {
				uri: uri,
				languageId: language,
				version: 1,
				text: source
			}
		});

	/** Whether request `name` is answered by now. */
	public function answered(name:String):Bool {
		mutex.acquire();
		var found = answers.exists(name);
		mutex.release();
		return found;
	}

	public function ask(id:Int, method:String, parameters:Dynamic, uri:String = URI):Void {
		parameters.textDocument = {uri: uri};
		dispatcher.dispatch(DynamicJson.stringify({
			jsonrpc: "2.0",
			id: id,
			method: method,
			params: parameters
		}));
	}

	public function notify(method:String, parameters:Dynamic):Void
		dispatcher.dispatch(DynamicJson.stringify({jsonrpc: "2.0", method: method, params: parameters}));

	/** The answer to request or the notification `name`, once it came. */
	public function answer(name:String):Dynamic {
		while (true) {
			mutex.acquire();
			var found = answers.get(name);
			mutex.release();
			if (found != null)
				return found;
			if (!arrived.tryAcquire(20))
				throw 'the server did not send $name; it sent ${order.join(", ")}';
		}
	}

	/** The position in which `name` came, of what `answer` waited for. */
	public function rank(name:String):Int {
		mutex.acquire();
		var rank = order.indexOf(name);
		mutex.release();
		return rank;
	}

	public function finish():Void
		dispatcher.finish();
}

/** Semantic tokens of a range, and when the server answers for them: before its background work, and never for text edited since. */
@:access(editor.lsp.LspProtocol)
@:access(editor.lsp.LspFeatureHandlers)
class LspSemanticTokensMain {
	static function main():Void {
		ranges();
		boundedHistory();
		beforeBackgroundWork();
		supersededByAnEdit();
		bodyEditsBesideErrors();
		pureBodyEdits();
		coldColors();
		syntaxBesideTheWorker();
		syntaxWaitsForItsProject();
		syntaxOnShutdown();
		transientSources();
		println("PASS: semantic tokens of a range, ahead of diagnostics, given up on an edit, and at once beside errors and before an analysis");
	}

	/** A range's tokens are those of the whole file that touch it, encoded from the start of the file as a whole file's are. */
	static function ranges():Void {
		var lines = [
			"/* A comment",
			"   on two lines */ class Point {",
			"\tpublic var x:Int; // the 😀 abscissa",
			"\tpublic function new(x:Int) { this.x = x; }",
			"\tpublic function name():String { return \"😀\" + x; }",
			"}",
			"",
			"function main():Int { var point = new Point(4); return point.x >= 3 ? point.x : 0; }"
		],
			uri = "file:///workspace/Ranges.hx",
			protocol = LspProtocol.over(new LanguageService("stdlib", null, true)),
			initialized = ask(protocol, "initialize", {});
		if (!initialized.capabilities.semanticTokensProvider.range
			|| !initialized.capabilities.semanticTokensProvider.full.delta)
			throw "the server does not announce the tokens of a range beside a file's and their changes";
		protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: uri,
					languageId: "haxeon",
					version: 1,
					text: lines.join("\n")
				}
			}
		}));
		var full = ask(protocol, "textDocument/semanticTokens/full", {textDocument: {uri: uri}}),
			all = absolute(full.data);
		if (all.length < 40)
			throw 'a file has ${all.length} tokens';
		for (first in 0...lines.length)
			for (last in first...lines.length) {
				var found = ask(protocol, "textDocument/semanticTokens/range", {
					textDocument: {uri: uri},
					range: {start: {line: first, character: 0}, end: {line: last, character: utf16Length(lines[last])}}
				}),
					expected = [for (token in all) if (token.line >= first && token.line <= last) token],
					// A comment that starts above the range is whole, as every token that touches it is.
					given = [for (token in absolute(found.data)) if (token.line >= first && token.line <= last) token];
				if (DynamicJson.stringify(given) != DynamicJson.stringify(expected))
					throw 'lines $first to $last have ${DynamicJson.stringify(given)}, not ${DynamicJson.stringify(expected)}';
			}
		var within = utf16Of(lines[7], "point = "),
			one = ask(protocol, "textDocument/semanticTokens/range", {
				textDocument: {uri: uri},
				range: {start: {line: 7, character: within + 1}, end: {line: 7, character: within + 2}}
			}),
			none = ask(protocol, "textDocument/semanticTokens/range", {
				textDocument: {uri: uri},
				range: {start: {line: 6, character: 0}, end: {line: 6, character: 0}}
			}),
			token = absolute(one.data);
		if (token.length != 1 || token[0].character != within || token[0].length != utf16Length("point"))
			throw 'a range inside one token has ${DynamicJson.stringify(token)}';
		if (DynamicJson.stringify(none) != '{"data":[]}')
			throw 'an empty range has ${DynamicJson.stringify(none)}';
		// The whole file's later tokens are still relative to its own answer, not to a range's.
		var delta = ask(protocol, "textDocument/semanticTokens/full/delta",
			{textDocument: {uri: uri}, previousResultId: full.resultId});
		if (!sameInts(applySemanticEdits(full.data, delta.edits), full.data))
			throw "a range's answer changed what a later delta is relative to";
	}

	/**
	 * A document keeps its latest answers alone for deltas to be relative to, whatever other documents are asked, and none once
	 * closed. A delta relative to an answer that is no longer kept is answered in full.
	 */
	static function boundedHistory():Void {
		var protocol = LspProtocol.over(new LanguageService("stdlib", null, true)),
			uris = ["file:///workspace/First.hx", "file:///workspace/Second.hx"];
		ask(protocol, "initialize", {});
		function notify(method:String, params:Dynamic):Void
			protocol.handle(DynamicJson.stringify({jsonrpc: "2.0", method: method, params: params}));
		function source(count:Int):String
			return [for (index in 0...count) 'function f$index():Int return $index;'].join("\n");
		for (uri in uris)
			notify("textDocument/didOpen", {
				textDocument: {
					uri: uri,
					languageId: "haxeon",
					version: 1,
					text: source(1)
				}
			});
		function full(uri:String):Dynamic
			return ask(protocol, "textDocument/semanticTokens/full", {textDocument: {uri: uri}});
		function delta(uri:String, previous:String):Dynamic
			return ask(protocol, "textDocument/semanticTokens/full/delta",
				{textDocument: {uri: uri}, previousResultId: previous});
		var other = full(uris[1]), answers = [full(uris[0])];
		for (version in 2...40) {
			notify("textDocument/didChange", {
				textDocument: {uri: uris[0], version: version},
				contentChanges: [{text: source(version)}]
			});
			var last = answers[answers.length - 1],
				changes = delta(uris[0], last.resultId),
				whole = full(uris[0]);
			if (changes.edits == null || !sameInts(applySemanticEdits(last.data, changes.edits), whole.data))
				throw 'the delta of edit $version is ${DynamicJson.stringify(changes)}';
			answers.push(whole);
		}
		var kept = protocol.features.semanticTokenSnapshotCount(uris[0]);
		if (kept != LspFeatureHandlers.KEPT_TOKEN_RESULTS)
			throw 'a document keeps $kept answers';
		var forgotten = delta(uris[0], answers[0].resultId);
		if (forgotten.edits != null || forgotten.data.length == 0)
			throw 'a delta relative to a forgotten answer was ${DynamicJson.stringify(forgotten)}';
		if (delta(uris[1], other.resultId).edits == null)
			throw "one document's edits dropped another's answers";
		notify("textDocument/didClose", {textDocument: {uri: uris[0]}});
		if (protocol.features.semanticTokenSnapshotCount(uris[0]) != 0
			|| protocol.features.semanticTokenSnapshotCount(uris[1]) == 0)
			throw "closing a document did not drop its answers alone";
	}

	/** An edit's tokens, the visible lines' first, come before the diagnostics that wait since before them. */
	static function beforeBackgroundWork():Void {
		var server = new HeldServer();
		// The server publishes only diagnostics that changed. The open's go out first, and the edit's text has one more, so
		// its publication comes however the threads were scheduled.
		server.answer("textDocument/publishDiagnostics");
		server.hold();
		server.edit("function main():Int { var answer = 2; var unused = 0; return answer; }");
		server.ask(2, "textDocument/semanticTokens/full", {});
		server.ask(3, "textDocument/semanticTokens/range",
			{range: {start: {line: 0, character: 0}, end: {line: 0, character: 20}}});
		server.release();
		for (name in ["2", "3", "textDocument/publishDiagnostics"])
			server.answer(name);
		var range = server.rank("3"),
			full = server.rank("2"),
			diagnostics = server.rank("textDocument/publishDiagnostics");
		server.finish();
		if (range > full || full > diagnostics)
			throw 'a range was answered ${range}, the file ${full}, diagnostics ${diagnostics}';
	}

	/** An edit gives up the tokens asked for before it, which are answered "content modified"; those asked for after it are answered. */
	static function supersededByAnEdit():Void {
		var server = new HeldServer();
		server.hold();
		for (id in 10...14) {
			server.ask(id, "textDocument/semanticTokens/full", {});
			server.edit();
		}
		server.ask(20, "textDocument/semanticTokens/full", {});
		server.release();
		var latest = server.answer("20"),
			stale = [for (id in 10...14) server.answer(ValueText.of(id))],
			hover = server.answer("1");
		server.finish();
		for (answer in stale)
			if (answer.error == null || answer.error.code != -32801)
				throw 'tokens of text edited since were answered ${DynamicJson.stringify(answer)}';
		if (latest.error != null || latest.result.data.length == 0)
			throw 'the tokens of the latest text were answered ${DynamicJson.stringify(latest)}';
		if (hover.error != null)
			throw "an edit gave up a request other than for tokens";
	}

	/** Syntax requests and HXON documents are answered while the worker is held, each of the text as the edits before it left it. */
	static function syntaxBesideTheWorker():Void {
		var server = new HeldServer(),
			plan = "file:///workspace/plan.hxon",
			whole = {
				start: {line: 0, character: 0},
				end: {line: 3, character: 0}
			};
		server.hold();
		for (count in 1...30) {
			// Each text has one more function to fold than the one before.
			server.edit([for (index in 0...count) 'function f$index():Int {\nreturn $index;\n}\n'].join(""));
			server.ask(100 + count, "textDocument/foldingRange", {});
			var folds = server.answer(ValueText.of(100 + count));
			if (folds.error != null || folds.result.length != count)
				throw 'the text of edit $count folds as ${DynamicJson.stringify(folds)}';
		}
		server.edit("import std.Missing;\nfunction f():Int {\nreturn 1;\n}\n");
		server.ask(200, "textDocument/formatting", {options: {tabSize: 4, insertSpaces: false}});
		server.ask(201, "textDocument/rangeFormatting", {range: whole, options: {tabSize: 4, insertSpaces: false}});
		server.ask(202, "textDocument/selectionRange", {positions: [{line: 2, character: 2}]});
		server.ask(203, "textDocument/documentLink", {});
		// Asked before the edit that follows, so of the text before it.
		server.ask(204, "textDocument/foldingRange", {});
		server.edit("function f():Int return 1;\n");
		server.ask(205, "textDocument/foldingRange", {});
		for (id in [200, 201]) {
			var newText:String = server.answer(ValueText.of(id)).result[0].newText;
			if (!newText.contains("\t"))
				throw "formatting did not indent the latest text";
		}
		if (server.answer("202").result.length != 1 || server.answer("203").error != null)
			throw "selection ranges or links were not answered";
		if (server.answer("204").result.length != 1 || server.answer("205").result.length != 0)
			throw "a syntax request read an edit sent after it, or missed the one before";
		server.open(plan, "hxon", 'plan "a" {\n        x = 1\n}\n');
		server.ask(206, "textDocument/formatting", {}, plan);
		server.ask(207, "textDocument/hover", {position: {line: 0, character: 1}}, plan);
		if (server.answer("206").error != null || server.answer("207").error != null)
			throw 'an HXON document was answered ${DynamicJson.stringify(server.answer("206"))}';
		server.ask(208, "textDocument/foldingRange", {}, "file:///workspace/NotOpen.hx");
		if (server.answer("208").error == null)
			throw "a document that is not open was folded";
		if (server.answered("1"))
			throw "the worker was not held while the syntax requests were answered";
		server.release();
		server.answer("1");
		server.finish();
		println("PASS: syntax requests and HXON documents are answered beside a busy worker");
	}

	/** Where conditional compilation decides the answer, a document's request waits for the worker to open it, and no other does. */
	static function syntaxWaitsForItsProject():Void {
		var server = new HeldServer(),
			conditional = "file:///workspace/Conditional.hx",
			plain = "file:///workspace/Plain.hx",
			body = "function f():Int {\nreturn 1;\n}\n";
		server.hold();
		server.open(conditional, "haxeon", '#if wasm\nfunction g():Int {\nreturn 2;\n}\n#end\n$body');
		server.open(plain, "haxeon", body);
		server.ask(300, "textDocument/foldingRange", {}, conditional);
		server.ask(301, "textDocument/foldingRange", {}, conditional);
		server.ask(302, "textDocument/formatting", {}, conditional);
		server.ask(303, "textDocument/foldingRange", {}, plain);
		server.notify("$/cancelRequest", {id: 301});
		if (server.answer("303").result.length != 1 || server.answer("302").error != null)
			throw "a request that reads no project was not answered";
		if (server.answered("300"))
			throw "folds were given before the document's defines were known";
		server.release();
		// The conditional block and `f`; not `g`, which the defines leave out.
		if (server.answer("300").result.length != 2)
			throw 'a conditional document folds as ${DynamicJson.stringify(server.answer("300"))}';
		var cancelled = server.answer("301");
		if (cancelled.error == null || cancelled.error.code != -32800)
			throw 'a cancelled fold was answered ${DynamicJson.stringify(cancelled)}';
		server.finish();
	}

	/** Every syntax request sent before the shutdown is answered by the end, and one sent after it is refused. */
	static function syntaxOnShutdown():Void {
		var server = new HeldServer(), waits = "file:///workspace/Waits.hx";
		server.hold();
		server.open(waits, "haxeon", "#if hl\nfunction f():Int {\nreturn 1;\n}\n#end\n");
		for (id in 400...420)
			server.ask(id, "textDocument/foldingRange", {}, id % 2 == 0 ? waits : "file:///workspace/Held.hx");
		server.ask(420, "shutdown", {});
		server.ask(421, "textDocument/foldingRange", {});
		server.notify("exit", {});
		server.release();
		server.finish();
		for (id in 400...420)
			if (!server.answered(ValueText.of(id)) || server.answer(ValueText.of(id)).error != null)
				throw 'a fold asked before the shutdown was not answered: $id';
		if (!server.answered("420") || server.answer("421").error.code != -32600)
			throw "a request after the shutdown was not refused";
	}

	/** A pass that discards the files it registered leaves those another thread registered meanwhile. */
	static function transientSources():Void {
		var ours = new SourceFile("Ours.hx", "ours"),
			theirs = new SourceFile("Theirs.hx", "theirs"),
			done = new Semaphore();
		SourceFile.trackTransients();
		_ = ours.span(0, 1);
		var kept:Array<compiler.core.Source.SourceSpan> = [];
		Thread.spawn("test", () -> {
			kept.push(theirs.span(1, 3));
			done.release();
		});
		done.acquire();
		SourceFile.discardTransients();
		// Another file takes an id after: it must not be the other thread's.
		_ = new SourceFile("Later.hx", "later").span(0, 1);
		if (ours.text != "" || theirs.text != "theirs" || kept[0].file != theirs)
			throw "discarding a thread's transient files took another thread's";
	}

	/** A debounce of diagnostics that no test outlasts. */
	static inline final NO_PAUSE_MS = 3600000;

	/** How many edits `bodyEditsBesideErrors` makes: each is compared with a service started on its text. */
	static inline final EDITS = 14;

	/**
	 * An edit of a body types that body alone whatever errors stand: in another module, in another function, or in the body, one of
	 * syntax too. (Each has an effect: one that becomes or stops being pure changes what its callers are.) What it tells, the diagnostics of every module and the tokens, is what a service started on the same texts tells.
	 */
	static function bodyEditsBesideErrors():Void {
		var bodies = [
			"var held = amount + 1; return held;",
			"var held:Int = \"text\"; return held;",
			"var held = missing(amount); return held;",
			"var held = amount + ; return held;",
			"var unused = 3; return amount;",
			"return [1, 2].map(item -> item + amount).length;",
			"return new Other().label(amount);",
			"return Other.size(amount) + limit;",
			"var each = [for (item in 0...amount) item.nothing]; return each.length;",
			"var other:Null<Other> = null; return other.count;"
		],
			paths = ["Main.hx", "Other.hx"],
			picked = [0, 0, 0, 0, 0],
			service = new LanguageService("stdlib", null, true),
			seed = 7;
		function pick(limit:Int):Int {
			seed = (seed * 1103515 + 12345) & 0x3fffffff;
			return (seed >> 8) % limit;
		}
		function textOf(path:String):String
			return path == "Main.hx"
				? 'class Main {\n\tpublic static var calls = 0;\n\tfinal limit = 4;\n\tpublic function new() {}\n'
				+ '\tfunction first(amount:Int):Int {\n\t\tMain.calls++;\n\t\t${bodies[picked[0]]}\n\t}\n'
				+ '\tfunction second(amount:Int):Int {\n\t\tMain.calls++;\n\t\t${bodies[picked[1]]}\n\t}\n'
				+ '\tstatic function main():Void {\n\t\ttrace(new Main().first(1) + new Main().second(2) + free(3) + Other.size(4));\n\t}\n}\n'
				+ 'function free(amount:Int):Int {\n\tMain.calls++;\n\tvar limit = 1;\n\t${bodies[picked[2]]}\n}\n'
				: 'class Other {\n\tpublic var count = 0;\n\tpublic function new() {}\n'
				+ '\tpublic function label(amount:Int):Int {\n\t\tMain.calls++;\n\t\tvar limit = 2;\n\t\t${bodies[picked[3]]}\n\t}\n'
				+ '\tpublic static function size(amount:Int):Int {\n\t\tMain.calls++;\n\t\tvar limit = 3;\n\t\t${bodies[picked[4]]}\n\t}\n}\n';
		function told(of:LanguageService):String {
			try
				of.analyze("Main")
			catch (_:CompileError) {}
			var lines:Array<String> = [];
			for (path in paths) {
				var state = of.compiler.modules.get(path.removeSuffix(".hx"));
				if (state == null)
					throw '$path was not analysed';
				var found = [
					for (diagnostic in state.diagnostics)
						'$path ${diagnostic.span.start}-${diagnostic.span.end} ${diagnostic.code} ${diagnostic.message}'
				];
				std.Comparison.sort(found);
				for (line in found)
					lines.push(line);
				for (token in of.semanticTokens(path))
					lines.push('$path ${token.span.start}-${token.span.end} ${token.type} ${token.modifiers.join("+")}');
			}
			return lines.join("\n");
		}
		// One error in each module from the start, so nothing was ever analysed without them.
		picked[1] = picked[3] = 1;
		for (path in paths)
			service.update(path, textOf(path));
		told(service);
		for (step in 0...EDITS) {
			var edited = pick(picked.length);
			picked[edited] = (picked[edited] + 1 + pick(bodies.length - 1)) % bodies.length;
			var path = paths[edited < 3 ? 0 : 1];
			service.update(path, textOf(path));
			var given = told(service),
				fast = service.lastAnalysisBodyOnly,
				fresh = new LanguageService("stdlib", null,
					true);
			for (path in paths)
				fresh.update(path, textOf(path));
			var expected = told(fresh);
			if (given != expected) {
				var known = expected.split("\n"), had = given.split("\n");
				throw 'edit $step (${picked.join(",")}) told\n${[for (line in had) if (!known.contains(line)) line].join("\n")}\n'
					+ 'and not\n${[for (line in known) if (!had.contains(line)) line].join("\n")}';
			}
			if (!fast)
				throw 'edit $step, of one body (${picked.join(",")}), analysed the whole program again';
		}
	}

	/** A pure function edited to another pure one is typed alone; its callers are typed again once it has an effect. */
	static function pureBodyEdits():Void {
		var service = new LanguageService("stdlib", null, true);
		for (step in [
			{body: "return amount * 2;", fast: false},
			{body: "return amount * 3;", fast: true},
			{body: 'return "three";', fast: true},
			{body: "Main.calls++; return amount;", fast: false}
		]) {
			service.update("Main.hx",
				'class Main {\n\tstatic var calls = 0;\n\tstatic function scaled(amount:Int):Int {\n\t\t${step.body}\n\t}\n'
				+ '\tstatic function main():Void trace(scaled(calls));\n}\n');
			try
				service.analyze("Main")
			catch (_:CompileError) {}
			if (service.lastAnalysisBodyOnly != step.fast)
				throw '"${step.body}" typed ${step.fast ? "more than its body" : "its body alone"}';
		}
	}

	/**
	 * A document opened before anything is analysed has its text's colors before the server's worker is free, and the editor is
	 * asked to ask again once it is analysed. An edited one waits for its analysis, and so does every one after the first.
	 */
	static function coldColors():Void {
		// No pause in the messages ends within the test, so nothing is analysed before the colors of the text are asked for: only
		// that answer starts the diagnostics (`LspDispatcher.diagnoseNow`), however slowly this thread sends what comes first.
		var service = new HeldLanguageService("stdlib"),
			answers:Map<String, Dynamic> = [],
			mutex = new Mutex(),
			arrived = new Semaphore(),
			dispatcher = new LspDispatcher(LspProtocol.over(service), response -> {
				var message:Dynamic = DynamicJson.parse(response);
				mutex.acquire();
				answers.set(ValueText.of(message.method ?? message.id), message);
				mutex.release();
				arrived.release();
			}, 64, NO_PAUSE_MS),
				cold = "file:///workspace/Cold.hx",
				text =
				"class Cold {\n\tfinal size:Int = #if haxeon 4 #else 5 #end; // a note\n\tfunction twice(by:Int):Int return size * by;\n}\n";
		function send(message:Dynamic):Void {
			message.jsonrpc = "2.0";
			dispatcher.dispatch(DynamicJson.stringify(message));
		}
		function answer(name:String):Dynamic {
			while (true) {
				mutex.acquire();
				var found = answers.get(name);
				answers.remove(name);
				mutex.release();
				if (found != null)
					return found;
				if (!arrived.tryAcquire(20))
					throw 'the server did not send $name';
			}
		}
		function open(uri:String, text:String):Void
			send({
				method: "textDocument/didOpen",
				params: {
					textDocument: {
						uri: uri,
						languageId: "haxeon",
						version: 1,
						text: text
					}
				}
			});
		function tokens(id:Int, uri:String):Void
			send({id: id, method: "textDocument/semanticTokens/full", params: {textDocument: {uri: uri}}});
		send({
			id: 1,
			method: "initialize",
			params: {
				capabilities: {
					workspace: {semanticTokens: {refreshSupport: true}},
					textDocument: {semanticTokens: {augmentsSyntaxTokens: true}}
				}
			}
		});
		answer("1");
		// The worker is held in a request before it: the colors do not wait for it.
		var before = "file:///workspace/Before.hx";
		open(before, "function main():Void {}");
		send({
			id: 4,
			method: "textDocument/hover",
			params: {textDocument: {uri: before}, position: {line: 0, character: 10}}
		});
		if (!service.entered.tryAcquire(20))
			throw "the hover that holds the server did not start";
		open(cold, text);
		tokens(2, cold);
		var first = absolute(answer("2").result.data);
		service.resume.release();
		answer("workspace/semanticTokens/refresh");
		tokens(3, cold);
		var last = absolute(answer("3").result.data);
		dispatcher.finish();
		// The names alone: the editor's grammar colors the words, the number and the comment.
		if (last.length != 9)
			throw 'an editor with a grammar was given ${last.length} tokens: ${DynamicJson.stringify(last)}';
		var plain = (found:Array<{line:Int, character:Int, length:Int, type:Int, modifiers:Int}>) -> [
			for (token in found) '${token.line}:${token.character}+${token.length} ${token.type}'
		].join("\n");
		if (plain(first) != plain(last))
			throw 'a document changed colors once analysed, from\n${plain(first)}\nto\n${plain(last)}';
	}

	static function ask(protocol:LspProtocol, method:String, params:Dynamic):Dynamic
		return request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 1,
			method: method,
			params: params
		})).result;

	static function absolute(raw:Dynamic):Array<{line:Int, character:Int, length:Int, type:Int, modifiers:Int}> {
		var data:Array<Int> = cast raw,
			line = 0,
			character = 0,
			tokens:Array<{line:Int, character:Int, length:Int, type:Int, modifiers:Int}> = [];
		for (token in 0...Math.trunc(data.length / 5)) {
			var index = token * 5;
			line += data[index];
			character = data[index] == 0 ? character + data[index + 1] : data[index + 1];
			tokens.push({
				line: line,
				character: character,
				length: data[index + 2],
				type: data[index + 3],
				modifiers: data[index + 4]
			});
		}
		return tokens;
	}
}
