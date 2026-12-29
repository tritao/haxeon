import LspTestSupport.applySemanticEdits;
import LspTestSupport.request;
import LspTestSupport.sameInts;
import compiler.core.Diagnostic.CompileError;
import compiler.service.LanguageService;
import editor.lsp.LspDispatcher;
import editor.lsp.LspProtocol;
import haxe.Json;
import sys.thread.Lock;
import sys.thread.Mutex;

/** A language service whose hover waits for the test, to hold the server's worker while messages queue behind it. */
private class HeldLanguageService extends LanguageService {
	public final entered = new Lock();
	public final resume = new Lock();

	public override function hover(path:String, position:Int):Null<String> {
		entered.release();
		resume.wait();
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
	final arrived = new Lock();
	var version = 1;

	public function new() {
		dispatcher = new LspDispatcher(LspProtocol.over(service), response -> {
			var message:Dynamic = Json.parse(response), name = Std.string(message.id ?? message.method);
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
		if (!service.entered.wait(20))
			throw "the hover that holds the server did not start";
	}

	public function release():Void
		service.resume.release();

	public function edit():Void {
		version++;
		notify("textDocument/didChange", {
			textDocument: {uri: URI, version: version},
			contentChanges: [{text: text(version)}]
		});
	}

	public function ask(id:Int, method:String, parameters:Dynamic):Void {
		parameters.textDocument = {uri: URI};
		dispatcher.dispatch(Json.stringify({
			jsonrpc: "2.0",
			id: id,
			method: method,
			params: parameters
		}));
	}

	function notify(method:String, parameters:Dynamic):Void
		dispatcher.dispatch(Json.stringify({jsonrpc: "2.0", method: method, params: parameters}));

	/** The answer to request or the notification `name`, once it came. */
	public function answer(name:String):Dynamic {
		while (true) {
			mutex.acquire();
			var found = answers.get(name);
			mutex.release();
			if (found != null)
				return found;
			if (!arrived.wait(20))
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
class LspSemanticTokensMain {
	static function main():Void {
		ranges();
		beforeBackgroundWork();
		supersededByAnEdit();
		bodyEditsBesideErrors();
		pureBodyEdits();
		coldColors();
		Sys.println("PASS: semantic tokens of a range, ahead of diagnostics, given up on an edit, and at once beside errors and before an analysis");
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
		protocol.handle(Json.stringify({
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
					range: {start: {line: first, character: 0}, end: {line: last, character: lines[last].length}}
				}),
					expected = [for (token in all) if (token.line >= first && token.line <= last) token],
					// A comment that starts above the range is whole, as every token that touches it is.
					given = [for (token in absolute(found.data)) if (token.line >= first && token.line <= last) token];
				if (Json.stringify(given) != Json.stringify(expected))
					throw 'lines $first to $last have ${Json.stringify(given)}, not ${Json.stringify(expected)}';
			}
		var within = lines[7].indexOf("point = "),
			one = ask(protocol, "textDocument/semanticTokens/range", {
				textDocument: {uri: uri},
				range: {start: {line: 7, character: within + 1}, end: {line: 7, character: within + 2}}
			}),
			none = ask(protocol, "textDocument/semanticTokens/range", {
				textDocument: {uri: uri},
				range: {start: {line: 6, character: 0}, end: {line: 6, character: 0}}
			}),
			token = absolute(one.data);
		if (token.length != 1 || token[0].character != within || token[0].length != "point".length)
			throw 'a range inside one token has ${Json.stringify(token)}';
		if (Json.stringify(none) != '{"data":[]}')
			throw 'an empty range has ${Json.stringify(none)}';
		// The whole file's later tokens are still relative to its own answer, not to a range's.
		var delta = ask(protocol, "textDocument/semanticTokens/full/delta",
			{textDocument: {uri: uri}, previousResultId: full.resultId});
		if (!sameInts(applySemanticEdits(full.data, delta.edits), full.data))
			throw "a range's answer changed what a later delta is relative to";
	}

	/** An edit's tokens, the visible lines' first, come before the diagnostics that wait since before them. */
	static function beforeBackgroundWork():Void {
		var server = new HeldServer();
		server.hold();
		server.edit();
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
			stale = [for (id in 10...14) server.answer(Std.string(id))],
			hover = server.answer("1");
		server.finish();
		for (answer in stale)
			if (answer.error == null || answer.error.code != -32801)
				throw 'tokens of text edited since were answered ${Json.stringify(answer)}';
		if (latest.error != null || latest.result.data.length == 0)
			throw 'the tokens of the latest text were answered ${Json.stringify(latest)}';
		if (hover.error != null)
			throw "an edit gave up a request other than for tokens";
	}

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
				var state = of.compiler.modules.get(path.substr(0, path.length - 3));
				if (state == null)
					throw '$path was not analysed';
				var found = [
					for (diagnostic in state.diagnostics)
						'$path ${diagnostic.span.start}-${diagnostic.span.end} ${diagnostic.code} ${diagnostic.message}'
				];
				found.sort(Reflect.compare);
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
		var service = new HeldLanguageService("stdlib"),
			answers:Map<String, Dynamic> = [],
			mutex = new Mutex(),
			arrived = new Lock(),
			dispatcher = new LspDispatcher(LspProtocol.over(service), response -> {
				var message:Dynamic = Json.parse(response);
				mutex.acquire();
				answers.set(Std.string(message.method ?? message.id), message);
				mutex.release();
				arrived.release();
			}, 64, 0),
				cold = "file:///workspace/Cold.hx",
				text =
				"class Cold {\n\tfinal size:Int = 4; // a note\n\tfunction twice(by:Int):Int return size * by;\n}\n";
		function send(message:Dynamic):Void {
			message.jsonrpc = "2.0";
			dispatcher.dispatch(Json.stringify(message));
		}
		function answer(name:String):Dynamic {
			while (true) {
				mutex.acquire();
				var found = answers.get(name);
				answers.remove(name);
				mutex.release();
				if (found != null)
					return found;
				if (!arrived.wait(20))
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
		if (!service.entered.wait(20))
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
			throw 'an editor with a grammar was given ${last.length} tokens: ${Json.stringify(last)}';
		var plain = (found:Array<{line:Int, character:Int, length:Int, type:Int, modifiers:Int}>) -> [
			for (token in found) '${token.line}:${token.character}+${token.length} ${token.type}'
		].join("\n");
		if (plain(first) != plain(last))
			throw 'a document changed colors once analysed, from\n${plain(first)}\nto\n${plain(last)}';
	}

	static function ask(protocol:LspProtocol, method:String, params:Dynamic):Dynamic
		return request(protocol, Json.stringify({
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
		for (token in 0...Std.int(data.length / 5)) {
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
