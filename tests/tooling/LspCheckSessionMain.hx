import build.execution.CompilerClient;
import compiler.driver.CompilerServerProtocol;
import compiler.driver.CompilerServerProtocol.ServedDiagnostic;
import compiler.driver.CompilerServerProtocol.SourceOverlay;
import compiler.service.LanguageService;
import editor.lsp.FileUri;
import editor.lsp.LspProtocol;
import haxe.Json;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;
import sys.net.Host;
import sys.net.Socket;
import sys.thread.Thread;

/**
 * The language server analyses in the warm session `haxeon check` keeps (`CompilerServerProtocol.Analyze`,
 * `editor.lsp.CheckSessions`), and an editor's unsaved text never reaches that session's view of the disk: each analysis takes the
 * overlays it is sent, reports what they type to, and leaves the session reading the files, so a check after it reports what is on
 * disk, a restarted session reads a query store holding none of the overlays, and the language server finds the session only
 * through a link no older than the project's manifest, falling back to its own compiler when none serves.
 */
private typedef Answer = {
	final files:Map<String, Array<ServedDiagnostic>>;
	final messages:Array<String>;
	final status:Int;
}

@:access(build.execution.CompilerClient)
@:access(editor.lsp.LspProtocol)
class LspCheckSessionMain {
	static final UTIL = ['package app;', '', 'function size(text:String):Int', '	return text.length;', ''];
	static final BROKEN_UTIL = ['package app;', '', 'function size(text:String):Int', '	return "long";', ''];
	static final STRING_UTIL = ['package app;', '', 'function size(text:String):String', '	return text;', ''];
	static final MAIN = [
		'package app;',
		'',
		'import app.Util;',
		'',
		'function main() {',
		'	var count:Int = Util.size("abc");',
		'	trace(count);',
		'}',
		''
	];
	static final UNPARSED_MAIN = ['package app;', '', 'function main() {', '	trace(Util.size(', ''];

	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lsp-check-session-" + Std.random(0x7fffffff)]),
			app = Path.join([base, "app"]);
		FileSystem.createDirectory(Path.join([app, "src/app"]));
		var manifest = '{"version":1,"package":{"name":"app"},"entry":"app.Main","sourceRoots":["src"]}';
		write(app, "haxeon.json", [manifest]);
		write(app, "src/app/Util.hx", UTIL);
		write(app, "src/app/Main.hx", MAIN);
		var util = Path.join([app, "src/app/Util.hx"]),
			mainFile = Path.join([app, "src/app/Main.hx"]),
			files = [mainFile, util],
			check = [
				"--target=hl",
				"--entry=app.Main",
				"--no-output",
				"--root=" + Path.join([app, "src"]),
				"--stdlib=" + FileSystem.absolutePath("stdlib")
			].concat(files);
		var statePath = Path.join([base, "server.json"]);
		start(statePath);

		// A session no check prepared yet: the analysis prepares it as the check would.
		expectClean("a session no check prepared", analyze(statePath, check, files, []), files);
		expectStatus("the check", request(statePath, Compile(check)), 0);
		expectClean("the session the check prepared", analyze(statePath, check, files, []), files);

		// An analysis given up before the server answers (the editor cancelled its pass) leaves the session as it was.
		var cancelled = new compiler.core.CancellationToken();
		cancelled.cancel();
		expect(CompilerClient.analyzeInCheckSession({state: statePath, arguments: check},
			{files: files, overlays: [overlay(util, BROKEN_UTIL)]}, cancelled) == null,
			"a cancelled analysis answers nothing");
		expectStatus("a check after a cancelled overlaid analysis", request(statePath, Compile(check)), 0);
		expectClean("the session after a cancelled analysis", analyze(statePath, check, files, []), files);

		// A type error only the editor's buffer has is reported in that buffer, and the check after it reads the disk.
		var broken = analyze(statePath, check, files, [overlay(util, BROKEN_UTIL)]);
		expectErrorAt("an overlay with a type error", broken, util, BROKEN_UTIL, '"long"');
		expectNone("the overlay's dependent", broken, mainFile);
		expectStatus("a check after an overlay with a type error", request(statePath, Compile(check)), 0);
		expectClean("the session after that check", analyze(statePath, check, files, []), files);

		// A buffer that does not parse is typed as the parser repairs it, and the session keeps the file's syntax.
		var unparsed = analyze(statePath, check, files, [overlay(mainFile, UNPARSED_MAIN)]);
		expect(errors(unparsed, mainFile).length > 0,
			'an unparsed overlay reports its syntax error, got ${describe(unparsed)}');
		expectStatus("a check after an unparsed overlay", request(statePath, Compile(check)), 0);

		// A signature only the buffer changes reaches its dependents, and only for that analysis.
		var signature = analyze(statePath, check, files, [overlay(util, STRING_UTIL)]);
		expect(errors(signature, mainFile).length > 0,
			'a dependent of an overlay that changes a signature is typed against it, got ${describe(signature)}');
		expectNone("the overlay that changes a signature", signature, util);
		expectStatus("a check after an overlay that changes a signature", request(statePath, Compile(check)), 0);
		expectClean("the session after that check", analyze(statePath, check, files, []), files);

		// The disk is what the session reads: a saved error shows until a buffer fixes it, and the check fails on it while the buffer
		// is unsaved.
		write(app, "src/app/Util.hx", BROKEN_UTIL);
		expectErrorAt("a saved type error", analyze(statePath, check, files, []), util, BROKEN_UTIL, '"long"');
		expectClean("a buffer that fixes the saved error", analyze(statePath, check, files, [overlay(util, UTIL)]),
			files);
		expectStatus("a check while only the buffer is fixed", request(statePath, Compile(check)), 1);
		write(app, "src/app/Util.hx", UTIL);
		expectStatus("a check after the fix is saved", request(statePath, Compile(check)), 0);

		// A file the program has not loaded gets no answer: the editor analyses it itself. Its overlay is left out.
		var outside = Path.join([base, "Outside.hx"]);
		write(base, "Outside.hx", ['function outside():Int', '	return "text";', '']);
		var refused = analyze(statePath, check, files.concat([outside]), [overlay(outside, ['class Outside {}'])]);
		expect(!refused.files.exists(outside), 'a file outside the program is not answered, got ${describe(refused)}');
		expectClean("the program beside a file outside it", refused, files);

		// The query store holds what is on disk: one owed before an overlay is written first, none is owed after, and a session
		// restarted from it reads the files.
		var stored = check.concat(["--query-store=" + Path.join([base, "store"])]);
		expectStatus("a check that writes the query store", request(statePath, Compile(stored)), 0);
		expectErrorAt("an overlay in the stored session",
			analyze(statePath, stored, files, [overlay(util, BROKEN_UTIL)]), util,
			BROKEN_UTIL, '"long"');
		var written = storeFiles(Path.join([base, "store"]));
		expect(written.length > 0, "the store the check owed is written before the overlay goes in");
		expectStatus("shutdown", request(statePath, Shutdown), 0);
		expect(storeFiles(Path.join([base, "store"])).join("\n") == written.join("\n"),
			"no store is owed after an overlaid analysis, so the server writes none as it stops");
		var restartedPath = Path.join([base, "restarted.json"]);
		start(restartedPath);
		expectClean("a session restored from the query store", analyze(restartedPath, stored, files, []), files);
		expectStatus("a check of the restored session", request(restartedPath, Compile(stored)), 0);

		languageServer(app, restartedPath, stored, mainFile, manifest);
		Sys.println("PASS: the language server analyses in the check's warm session, and its unsaved buffers never reach it");
	}

	/**
	 * The language server finds the session through the link the check leaves, sends its open buffers as overlays, and publishes
	 * what the session answers; a check after it reads the disk. Without the link's server, with a link older than the manifest, or
	 * with `--no-server`, it analyses in its own compiler and still publishes the error.
	 */
	static function languageServer(app:String, statePath:String, check:Array<String>, mainFile:String,
			manifest:String):Void {
		var protocol = openProject(app, true),
			configuration = protocol.project.configurations[0],
			linkPath = configuration.checkSession;
		expect(linkPath != null, "a project with an entry names where its check session is linked");
		CompilerClient.linkCheckSession(Path.directory(Path.directory(linkPath)), statePath, check);
		expect(CompilerClient.checkSessionPath(Path.directory(Path.directory(linkPath))) == linkPath,
			"the language server and the check agree on where the link is");
		var uri = FileUri.fromPath(mainFile);
		open(protocol, uri, MAIN.join("\n"));
		protocol.analyzePendingDiagnostics();
		expect(served(protocol), "the open document is analysed in the check's session");

		var unsaved = MAIN.copy();
		unsaved[5] = '	var count:String = Util.size("abc");';
		var published = change(protocol, uri, 2, unsaved.join("\n"));
		expect(served(protocol), "the edited document is analysed in the check's session");
		expectPublishedError("the served analysis", published, uri, unsaved, "String");
		expectStatus("a check while the editor holds an unsaved error", request(statePath, Compile(check)), 0);

		// With `--no-server` the same edit is reported by the editor's own compiler.
		var local = openProject(app, false);
		open(local, uri, MAIN.join("\n"));
		local.analyzePendingDiagnostics();
		expectPublishedError("the editor's own analysis", change(local, uri, 2, unsaved.join("\n")), uri, unsaved,
			"String");
		expect(!served(local), "--no-server analyses in the editor's own compiler");

		// A manifest edited after the check: the link describes another configuration until a check writes it again.
		Sys.sleep(1.1);
		write(app, "haxeon.json", [manifest]);
		// Each edit moves the error, so the pass publishes it again.
		unsaved[5] = '	var count:String = Util.size("abcd");';
		expectPublishedError("a stale link", change(protocol, uri, 3, unsaved.join("\n")), uri, unsaved, "String");
		expect(!served(protocol), "a link older than the manifest is not used");
		CompilerClient.linkCheckSession(Path.directory(Path.directory(linkPath)), statePath, check);
		unsaved[5] = '	var count:String = Util.size("abcde");';
		expectPublishedError("a link written again", change(protocol, uri, 4, unsaved.join("\n")), uri, unsaved,
			"String");
		expect(served(protocol), "a link written again after the manifest is used");

		// A server that is gone leaves the editor analysing on its own.
		expectStatus("shutdown of the linked server", request(statePath, Shutdown), 0);
		unsaved[5] = '	var count:String = Util.size("ab");';
		expectPublishedError("a link whose server is gone", change(protocol, uri, 5, unsaved.join("\n")), uri, unsaved,
			"String");
		expect(!served(protocol), "a link whose server is gone is not used");
	}

	static function openProject(app:String, checkSessions:Bool):LspProtocol {
		var protocol = new LspProtocol(new LanguageService("stdlib", null, true), checkSessions);
		protocol.enableDeferredDiagnostics();
		var answer = protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			id: 1,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(app)}
		}));
		expect(answer.length == 1 && Json.parse(answer[0]).error == null, 'initialize failed: $answer');
		expect(protocol.project.configurations.length == 1,
			'the project is configured, got ${protocol.project.errors}');
		return protocol;
	}

	static function open(protocol:LspProtocol, uri:String, text:String):Void
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: uri, languageId: "haxe", version: 1, text: text}}
		}));

	/** Edits the document and runs the background pass, returning what it published. */
	static function change(protocol:LspProtocol, uri:String, version:Int, text:String):Array<String> {
		protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {textDocument: {uri: uri, version: version}, contentChanges: [{text: text}]}
		}));
		return protocol.analyzePendingDiagnostics();
	}

	/** Whether the last pass took the main module's diagnostics from a check session. */
	static function served(protocol:LspProtocol):Bool {
		for (key in protocol.servedDiagnostics.keys())
			if (StringTools.endsWith(key, "\napp.Main"))
				return true;
		return false;
	}

	static function expectPublishedError(label:String, published:Array<String>, uri:String, lines:Array<String>,
			word:String):Void {
		for (message in published) {
			var notification:Dynamic = Json.parse(message);
			if (notification.method != "textDocument/publishDiagnostics" || notification.params.uri != uri)
				continue;
			var diagnostics:Array<Dynamic> = notification.params.diagnostics;
			for (diagnostic in diagnostics)
				if (diagnostic.severity == 1 && diagnostic.range.start.line == lineOf(lines, word))
					return;
			throw '$label: no error published on the line with "$word": ${Json.stringify(diagnostics)}';
		}
		throw '$label: nothing published for $uri: $published';
	}

	static function lineOf(lines:Array<String>, word:String):Int {
		for (index in 0...lines.length)
			if (lines[index].indexOf(word) >= 0)
				return index;
		throw 'no line has "$word"';
	}

	static function overlay(path:String, lines:Array<String>):SourceOverlay
		return {path: path, text: lines.join("\n")};

	static function analyze(statePath:String, check:Array<String>, files:Array<String>,
			overlays:Array<SourceOverlay>):Answer {
		var answer = request(statePath, Analyze(check, {files: files, overlays: overlays}));
		if (answer.status != 0)
			throw 'an analysis answered status ${answer.status}: ${answer.messages.join("\n")}';
		return answer;
	}

	static function errors(answer:Answer, file:String):Array<ServedDiagnostic> {
		var found = answer.files.get(file);
		if (found == null)
			throw '$file was not answered: ${describe(answer)}';
		return [for (diagnostic in found) if (diagnostic.severity == "Error") diagnostic];
	}

	static function expectClean(label:String, answer:Answer, files:Array<String>):Void
		for (file in files)
			if (errors(answer, file).length > 0)
				throw '$label: expected no errors, got ${describe(answer)}';

	static function expectNone(label:String, answer:Answer, file:String):Void
		if (errors(answer, file).length > 0)
			throw '$label: expected no errors in $file, got ${describe(answer)}';

	/** An error in `file` whose span starts where `word` does in the overlay's text `lines`. */
	static function expectErrorAt(label:String, answer:Answer, file:String, lines:Array<String>, word:String):Void {
		var at = lines.join("\n").indexOf(word);
		for (diagnostic in errors(answer, file))
			if (diagnostic.start == at)
				return;
		throw '$label: expected an error at offset $at of $file, got ${describe(answer)}';
	}

	static function describe(answer:Answer):String
		return Json.stringify([for (file => diagnostics in answer.files) {file: file, diagnostics: diagnostics}]);

	/** The files under a query store directory with their sizes, sorted. */
	static function storeFiles(directory:String):Array<String> {
		var found:Array<String> = [];
		function walk(path:String):Void
			for (name in FileSystem.readDirectory(path)) {
				var child = Path.join([path, name]);
				if (FileSystem.isDirectory(child))
					walk(child);
				else
					found.push(child + " " + FileSystem.stat(child).size);
			}
		if (FileSystem.exists(directory))
			walk(directory);
		found.sort(Reflect.compare);
		return found;
	}

	static function start(statePath:String):Void {
		Thread.create(() -> cli.CompilerServer.serve(statePath));
		var deadline = Sys.time() + 30;
		while (!FileSystem.exists(statePath) && Sys.time() < deadline)
			Sys.sleep(0.01);
		expect(FileSystem.exists(statePath), "the server must publish its state file");
	}

	static function request(statePath:String, request:CompilerServerRequest):Answer {
		var state = CompilerServerProtocol.decodeState(File.getContent(statePath));
		if (state == null)
			throw "the server's state file does not describe it";
		var socket = new Socket();
		socket.connect(new Host("127.0.0.1"), state.port);
		socket.setTimeout(600);
		CompilerServerProtocol.writeRequest(socket.output, state.token, request);
		var files:Map<String, Array<ServedDiagnostic>> = [], messages:Array<String> = [];
		while (true)
			switch CompilerServerProtocol.readResponse(socket.input) {
				case Message(text) | Diagnostics(text):
					messages.push(text);
				case FileDiagnostics(file, diagnostics):
					files.set(file, diagnostics);
				case Status(code):
					socket.close();
					return {files: files, messages: messages, status: code};
			}
	}

	static function expectStatus(label:String, answer:Answer, expected:Int):Void
		if (answer.status != expected)
			throw '$label: expected status $expected, got ${answer.status}\n${answer.messages.join("\n")}';

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw message;

	static function write(base:String, path:String, lines:Array<String>):Void {
		var full = Path.join([base, path]);
		FileSystem.createDirectory(Path.directory(full));
		File.saveContent(full, lines.join("\n"));
	}
}
