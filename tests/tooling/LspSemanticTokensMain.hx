import LspTestSupport.applySemanticEdits;
import LspTestSupport.request;
import LspTestSupport.sameInts;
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
		Sys.println("PASS: semantic tokens of a range, ahead of diagnostics, and given up on an edit");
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
