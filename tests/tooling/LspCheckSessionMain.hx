import build.execution.CompilerClient;
import compiler.driver.CompilerServerProtocol;
import compiler.driver.CompilerServerProtocol.EditorAnswer;
import compiler.driver.CompilerServerProtocol.EditorQueryKind;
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
 * The language server analyses (background and pulled diagnostics) and answers hover, completion, definitions, document symbols,
 * signature help, highlights, semantic tokens, code actions and inlay hints in the warm session `haxeon check` keeps (`CompilerServerProtocol.Analyze` and `Query`, `editor.lsp.CheckSessions`), and an editor's unsaved text never reaches that
 * session's view of the disk: each request takes the overlays it is sent, answers what they type to, and leaves the session reading
 * the files, so a check or query after it reads what is on disk, a restarted session reads a query store holding none of the
 * overlays, and the language server finds the session only through a link no older than the project's manifest, falling back to its
 * own compiler when none serves. The semantic models a query reads are made in the session for the modules it reads, never in a
 * check, and never on the session's modules (`compiler.semantic.EditorModels`).
 */
private typedef Answer = {
	final files:Map<String, Array<ServedDiagnostic>>;
	final query:Null<EditorAnswer>;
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
		'	var copy = count;',
		'	trace(copy);',
		'}',
		''
	];
	static final UNPARSED_MAIN = ['package app;', '', 'function main() {', '	trace(Util.size(', ''];

	/** `Util` with a function only an unsaved buffer declares. */
	static final TWICE_UTIL = [
		'package app;',
		'',
		'function size(text:String):Int',
		'	return text.length;',
		'',
		'/** Twice the size. */',
		'function twice(text:String):Int',
		'	return size(text) * 2;',
		''
	];

	/** `Main` calling `Util.twice`, and reading a local of its own. */
	static final TWICE_MAIN = [
		'package app;',
		'',
		'import app.Util;',
		'',
		'function main() {',
		'	var doubled:Int = Util.twice("abc");',
		'	trace(doubled + Util.size("x"));',
		'}',
		''
	];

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
		serverQueries(statePath, check, mainFile, util, outsideOf(base));
		singleFileQueries(statePath, check, mainFile, util);
		editorModelsInSession(check, mainFile);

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
		var outside = outsideOf(base);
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
		expectSavedQueries("a session restored from the query store", restartedPath, stored, mainFile, util);
		expectStatus("a check of the restored session", request(restartedPath, Compile(stored)), 0);

		languageServer(app, restartedPath, stored, mainFile, manifest);
		Sys.println("PASS: the language server analyses in the check's warm session, and its unsaved buffers never reach it");
	}

	/** A file beside the project, which its program does not load. */
	static function outsideOf(base:String):String {
		var outside = Path.join([base, "Outside.hx"]);
		if (!FileSystem.exists(outside))
			write(base, "Outside.hx", ['function outside():Int', '	return "text";', '']);
		return outside;
	}

	/**
	 * Hover, completion, definition and document symbols answered in the check's session: of the files on disk, of unsaved buffers
	 * that change a signature, declare a function and read a local only they have, and never of a file outside the program; a check
	 * and a query after each buffer read the disk.
	 */
	static function serverQueries(statePath:String, check:Array<String>, mainFile:String, util:String,
			outside:String):Void {
		expectSavedQueries("the session the check prepared", statePath, check, mainFile, util);

		// Buffers that change a signature and its use: the hover reads them, and only for that query.
		var stringMain = MAIN.copy();
		stringMain[5] = '	var count:String = Util.size("abc");';
		var changed = query(statePath, check, Hover, mainFile, offsetAfter(stringMain, "Util.si"),
			[overlay(util, STRING_UTIL), overlay(mainFile, stringMain)]);
		expectText("the hover of a call to a function a buffer changed", changed.hover, ":String");
		expectStatus("a check after a query with a changed signature", request(statePath, Compile(check)), 0);
		expectText("the hover after that check", query(statePath, check, Hover, mainFile, offsetAfter(MAIN, "Util.si"),
			[]).hover, ":Int");

		// A function only the buffers declare, and a local only a buffer has.
		var buffers = [overlay(util, TWICE_UTIL), overlay(mainFile, TWICE_MAIN)],
			defined = query(statePath, check, Definition, mainFile, offsetAfter(TWICE_MAIN, "Util.tw"),
				buffers).definition;
		expect(defined != null && defined.path == util && defined.startLine >= lineOf(TWICE_UTIL, "/** Twice")
			&& defined.startLine <= lineOf(TWICE_UTIL, "function twice"),
			'the definition of a function a buffer declares is in that buffer, got ${Json.stringify(defined)}');
		var documented = query(statePath, check, Hover, mainFile, offsetAfter(TWICE_MAIN, "Util.tw"), buffers);
		expectText("the hover of a function a buffer declares", documented.hover, "twice");
		expectText("the documentation of a function a buffer declares", documented.documentation, "Twice the size.");
		expectText("the hover of a local a buffer declares", query(statePath, check, Hover, mainFile,
			offsetAfter(TWICE_MAIN, "trace(doub"), buffers).hover, "doubled");
		var completed = query(statePath, check, Completion, mainFile, offsetAfter(TWICE_MAIN, "Util.si"), buffers);
		expect(completed.items != null && [for (item in completed.items) item.label].indexOf("size") >= 0,
			'the completion of a module\'s members lists them, got ${Json.stringify(completed.items)}');
		var symbols = query(statePath, check, DocumentSymbols, util, 0, buffers).symbols;
		expect(symbols != null && [for (symbol in symbols) symbol.name].indexOf("twice") >= 0,
			'the symbols of a buffer are its own, got ${Json.stringify(symbols)}');
		// Without the buffer of `Util` its file is read: it declares no `twice`.
		expect(query(statePath, check, Definition, mainFile, offsetAfter(TWICE_MAIN, "Util.tw"),
			[overlay(mainFile, TWICE_MAIN)]).definition == null,
			"a function only a buffer declared is gone with the buffer");
		var diskSymbols = query(statePath, check, DocumentSymbols, util, 0, []).symbols;
		expect(diskSymbols != null && [for (symbol in diskSymbols) symbol.name].indexOf("twice") < 0,
			'the symbols of the file on disk are its own, got ${Json.stringify(diskSymbols)}');
		expectStatus("a check after the buffers", request(statePath, Compile(check)), 0);
		expectClean("the session after the buffers", analyze(statePath, check, [mainFile, util], []), [mainFile, util]);

		// A file the program has not loaded is the editor's to answer.
		expect(!query(statePath, check, Hover, outside, 0, []).loaded, "a file outside the program is not answered");
	}

	/** Hover, definition, completion and document symbols of the files on disk. */
	static function expectSavedQueries(label:String, statePath:String, check:Array<String>, mainFile:String,
			util:String):Void {
		var at = offsetAfter(MAIN, "Util.si");
		expectText('$label: the hover of a call', query(statePath, check, Hover, mainFile, at, []).hover, "size");
		expectText('$label: the hover of a call', query(statePath, check, Hover, mainFile, at, []).hover, ":Int");
		var defined = query(statePath, check, Definition, mainFile, at, []).definition;
		expect(defined != null && defined.path == util && defined.startLine == lineOf(UTIL, "function size"),
			'$label: the definition of a call is its function, got ${Json.stringify(defined)}');
		var completed = query(statePath, check, Completion, mainFile, at, []).items;
		expect(completed != null && [for (item in completed) item.label].indexOf("size") >= 0,
			'$label: the completion of a module\'s members lists them, got ${Json.stringify(completed)}');
		var symbols = query(statePath, check, DocumentSymbols, util, 0, []).symbols;
		expect(symbols != null && [for (symbol in symbols) symbol.name].indexOf("size") >= 0,
			'$label: the symbols of a file are its declarations, got ${Json.stringify(symbols)}');
		var signature = query(statePath, check, SignatureHelp, mainFile, offsetAfter(MAIN, "Util.size("), []).signature;
		expect(signature != null && signature.label.indexOf("size") >= 0 && signature.parameters.length == 1
			&& signature.activeParameter == 0,
			'$label: the signature help of a call is its function\'s, got ${Json.stringify(signature)}');
		var highlights = query(statePath, check, DocumentHighlights, mainFile, offsetAfter(MAIN, "var cou"),
			[]).highlights;
		expect(highlights != null && highlights.length == 2 && highlights[0].write && !highlights[1].write
			&& highlights[1].range.startLine == lineOf(MAIN, "var copy"),
			'$label: the highlights of a local are its declaration and use, got ${Json.stringify(highlights)}');
		expectToken('$label: the semantic tokens of a file', query(statePath, check, SemanticTokens, mainFile, 0, []),
			MAIN,
			"size");
		expectTypeHint('$label: the inlay hints of a file', statePath, check, mainFile, MAIN, [], "copy", ": Int");
		var actions = query(statePath, check, CodeActions, mainFile, 0, [], MAIN.join("\n").length).actions;
		expect(actions != null && actions.length == 0,
			'$label: a file without diagnostics has no fixes, got ${Json.stringify(actions)}');
	}

	/**
	 * Signature help, highlights, semantic tokens, inlay hints and code actions answered in the check's session from unsaved buffers
	 * that declare a function, change a signature and leave a string unclosed: each query reads its buffers alone, the same query
	 * without them reads the disk, and a check after them reads the disk.
	 */
	static function singleFileQueries(statePath:String, check:Array<String>, mainFile:String, util:String):Void {
		var buffers = [overlay(util, TWICE_UTIL), overlay(mainFile, TWICE_MAIN)],
			call = offsetAfter(TWICE_MAIN, "Util.twice(");
		var signature = query(statePath, check, SignatureHelp, mainFile, call, buffers).signature;
		expect(signature != null && signature.label.indexOf("twice") >= 0 && signature.activeParameter == 0,
			'the signature help of a function a buffer declares is its own, got ${Json.stringify(signature)}');
		expectText("the signature documentation of a function a buffer declares",
			signature == null ? null : signature.documentation,
			"Twice the size.");
		expect(query(statePath, check, SignatureHelp, mainFile, call, [overlay(mainFile, TWICE_MAIN)]).signature
			== null,
			"the signature of a function only a buffer declared is gone with the buffer");

		var highlights = query(statePath, check, DocumentHighlights, mainFile, offsetAfter(TWICE_MAIN, "var doub"),
			buffers).highlights;
		expect(highlights != null && highlights.length == 2 && highlights[0].write
			&& highlights[1].range.startLine == lineOf(TWICE_MAIN, "trace(doubled")
			&& highlights[0].range.path == mainFile,
			'the highlights of a local a buffer declares are in that buffer, got ${Json.stringify(highlights)}');

		expectToken("the semantic tokens of a buffer", query(statePath, check, SemanticTokens, mainFile, 0, buffers),
			TWICE_MAIN, "twice");
		expectToken("the semantic tokens of the file after a buffer",
			query(statePath, check, SemanticTokens, mainFile, 0, []),
			MAIN, "size");

		// The buffer of `Util` makes `size` return a `String`: the hint of a local inferred from a call reads it, and only for that
		// query.
		var stringMain = MAIN.copy();
		stringMain[lineOf(MAIN, "var count")] = '	var count:String = Util.size("abc");';
		stringMain[lineOf(MAIN, "var copy")] = '	var copy = Util.size("x");';
		expectTypeHint("the inlay hint of a local typed from a buffer's signature", statePath, check, mainFile,
			stringMain,
			[overlay(util, STRING_UTIL), overlay(mainFile, stringMain)], "copy", ": String");
		expectTypeHint("the inlay hint after that buffer", statePath, check, mainFile, MAIN, [], "copy", ": Int");

		// A string the buffer leaves unclosed is fixed by the lexer's code action, which the file on disk has no need of.
		var unclosed = MAIN.copy();
		unclosed[lineOf(MAIN, "trace(copy)")] = '	trace("open);';
		var actions = query(statePath, check, CodeActions, mainFile, 0, [overlay(mainFile, unclosed)],
			unclosed.join("\n").length).actions,
			fixed = actions == null ? [] : [for (action in actions) if (action.title == "Close string literal") action];
		expect(fixed.length == 1 && fixed[0].diagnostic.code == "E0001" && fixed[0].edits.length == 1
			&& fixed[0].edits[0].range.path == mainFile && fixed[0].edits[0].text == '"'
			&& fixed[0].diagnostic.start == offsetAfter(unclosed, "trace("),
			'the unclosed string of a buffer is fixed by a code action, got ${Json.stringify(actions)}');
		var diskActions = query(statePath, check, CodeActions, mainFile, 0, [], MAIN.join("\n").length).actions;
		expect(diskActions != null && diskActions.length == 0,
			'the file on disk has no fixes after a buffer that needed one, got ${Json.stringify(diskActions)}');

		expectStatus("a check after the single-file queries' buffers", request(statePath, Compile(check)), 0);
		expectClean("the session after the single-file queries' buffers",
			analyze(statePath, check, [mainFile, util], []),
			[mainFile, util]);
	}

	/** A semantic token of `answer` spans the first `word` of `lines`. */
	static function expectToken(label:String, answer:EditorAnswer, lines:Array<String>, word:String):Void {
		var at = offsetAfter(lines, word) - word.length, tokens = answer.tokens;
		expect(tokens != null
			&& [for (token in tokens) if (token.start == at && token.end == at + word.length) token].length == 1,
			'$label: a token spans "$word", got ${Json.stringify(tokens)}');
	}

	/** The inlay hints of `lines`, `file`'s text, have the type hint `hint` after the local `local`. */
	static function expectTypeHint(label:String, statePath:String, check:Array<String>, file:String,
			lines:Array<String>,
			overlays:Array<SourceOverlay>, local:String, hint:String):Void {
		var hints = query(statePath, check, InlayHints, file, 0, overlays, lines.join("\n").length).hints,
			at = offsetAfter(lines, "var " + local);
		expect(hints != null && [for (given in hints) if (given.position == at && given.label == hint
			&& given.kind == "type") given].length == 1,
			'$label: expected "$hint" after $local, got ${Json.stringify(hints)}');
	}

	/**
	 * In the session itself: a check makes no editor models, a query makes a full model of its own module alone, and no module of
	 * the session holds a semantic model or tokens after it, so the check after it runs as it would have.
	 */
	static function editorModelsInSession(check:Array<String>, mainFile:String):Void {
		var request = compiler.driver.CompilerArguments.parse(check), session = new compiler.driver.CompilerSession();
		compiler.driver.CompilerDriver.check(request, null, session);
		var queries = new compiler.service.EditorQueries(), hover:Null<String> = null;
		session.prepare(request, _ -> {});
		session.withOverlays([], active -> {
			expect(!active.state.editorModels.enabled, "a check makes no editor models");
			hover = queries.answer(active, request.stdlib, {
				kind: Hover,
				file: mainFile,
				position: offsetAfter(MAIN, "Util.si"),
				end: offsetAfter(MAIN, "Util.si"),
				overlays: []
			}, []).hover;
			for (kind in [SemanticTokens, InlayHints, DocumentHighlights, SignatureHelp])
				queries.answer(active, request.stdlib, {
					kind: kind,
					file: mainFile,
					position: offsetAfter(MAIN, "Util.size("),
					end: MAIN.join("\n").length,
					overlays: []
				}, []);
			var counts = active.state.editorModels.counts();
			expect(counts.full == 1, 'queries make the full model of their own module alone, got ${counts.full}');
			for (state in active.modules)
				expect(state.semanticModel == null && state.tokens.length == 0,
					'a query leaves the session\'s modules without models or tokens, ${state.name} has some');
		});
		expectText("the hover in the session", hover, ":Int");
		compiler.driver.CompilerDriver.check(request, null, session);
	}

	/** `kind` at `position` of `file` (to `end` for a range's kinds) in the session, with `overlays`. */
	static function query(statePath:String, check:Array<String>, kind:EditorQueryKind, file:String, position:Int,
			overlays:Array<SourceOverlay>, ?end:Int):EditorAnswer {
		var answer = request(statePath, Query(check, {
			kind: kind,
			file: file,
			position: position,
			end: end ?? position,
			overlays: overlays
		}));
		var given = answer.query;
		if (answer.status != 0 || given == null)
			throw 'a query answered status ${answer.status}: ${answer.messages.join("\n")}';
		return given;
	}

	/** The offset just after the first `word` in `lines`. */
	static function offsetAfter(lines:Array<String>, word:String):Int {
		var at = lines.join("\n").indexOf(word);
		if (at < 0)
			throw 'no "$word" in the text';
		return at + word.length;
	}

	static function expectText(label:String, text:Null<String>, part:String):Void
		if (text == null || text.indexOf(part) < 0)
			throw '$label: expected "$part", got ${Json.stringify(text)}';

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
		var util = Path.join([Path.directory(mainFile), "Util.hx"]);
		expectEditorFeatures("the language server", protocol, uri, MAIN, util, true);

		// The buffer moves the call a line down, and its error is on a line of its own, so the call types.
		var unsaved = MAIN.copy();
		unsaved.insert(5, '	trace("edited");');
		unsaved.insert(7, '	var label:String = count;');
		var published = change(protocol, uri, 2, unsaved.join("\n"));
		expect(served(protocol), "the edited document is analysed in the check's session");
		expectPublishedError("the served analysis", published, uri, unsaved, "String");
		expectEditorFeatures("the language server with an unsaved buffer", protocol, uri, unsaved, util, true);
		expectStatus("a check while the editor holds an unsaved error", request(statePath, Compile(check)), 0);
		expectUnclosedStringFix("the language server", protocol, uri, 3, unsaved, true);
		expectStatus("a check while the editor holds an unclosed string", request(statePath, Compile(check)), 0);

		// With `--no-server` the same edit is reported by the editor's own compiler.
		var local = openProject(app, false);
		open(local, uri, MAIN.join("\n"));
		local.analyzePendingDiagnostics();
		expectEditorFeatures("--no-server with the saved text", local, uri, MAIN, util, false);
		expectPublishedError("the editor's own analysis", change(local, uri, 2, unsaved.join("\n")), uri, unsaved,
			"String");
		expect(!served(local), "--no-server analyses in the editor's own compiler");
		expectEditorFeatures("--no-server", local, uri, unsaved, util, false);
		expectUnclosedStringFix("--no-server", local, uri, 3, unsaved, false);

		// A manifest edited after the check: the link describes another configuration until a check writes it again.
		Sys.sleep(1.1);
		write(app, "haxeon.json", [manifest]);
		// Each edit moves the error, so the pass publishes it again.
		unsaved[7] = '	var caption:String = count;';
		expectPublishedError("a stale link", change(protocol, uri, 4, unsaved.join("\n")), uri, unsaved, "String");
		expect(!served(protocol), "a link older than the manifest is not used");
		// The editor's own compiler analysed nothing of this document before the buffer with the error, and from that alone it
		// completes no module's members.
		expectEditorFeatures("a stale link", protocol, uri, unsaved, util, false, false);
		CompilerClient.linkCheckSession(Path.directory(Path.directory(linkPath)), statePath, check);
		unsaved[7] = '	var tag:String = count;';
		expectPublishedError("a link written again", change(protocol, uri, 5, unsaved.join("\n")), uri, unsaved,
			"String");
		expect(served(protocol), "a link written again after the manifest is used");

		// A server that is gone leaves the editor analysing on its own.
		expectStatus("shutdown of the linked server", request(statePath, Shutdown), 0);
		unsaved[7] = '	var signature:String = count;';
		expectPublishedError("a link whose server is gone", change(protocol, uri, 6, unsaved.join("\n")), uri, unsaved,
			"String");
		expect(!served(protocol), "a link whose server is gone is not used");
		expectEditorFeatures("a link whose server is gone", protocol, uri, unsaved, util, false, false);
	}

	/**
	 * Hover, definition, completion, document symbols, signature help, highlights, semantic tokens, inlay hints, code actions and
	 * pulled diagnostics of the open document `uri`, whose text is `lines`: answered by the check's session when `served`, else by
	 * the editor's own compiler, the same either way; the completion lists the called module's members unless not
	 * `completesMembers`. The editor's own compiler answers what reads typed bodies only from an analysis that succeeds, and an
	 * unsaved local declared `:String = count` is an error.
	 */
	static function expectEditorFeatures(label:String, protocol:LspProtocol, uri:String, lines:Array<String>,
			util:String, served:Bool, completesMembers = true):Void {
		var line = lineOf(lines, "Util.size"),
			character = lines[line].indexOf("Util.si") + "Util.si".length,
			text = lines.join("\n"),
			broken = text.indexOf(":String = count") >= 0,
			typed = served || !broken,
			whole = {
				start: {line: 0, character: 0},
				end: {line: lines.length - 1, character: lines[lines.length - 1].length}
			};
		var atCall:Dynamic = {textDocument: {uri: uri}, position: {line: line, character: character}};
		function ask(method:String, id:Int, params:Dynamic):Dynamic {
			var answers = protocol.handle(Json.stringify({
				jsonrpc: "2.0",
				id: id,
				method: method,
				params: params
			}));
			expect(answers.length == 1, '$label: $method answered ${answers.length} messages');
			var answer:Dynamic = Json.parse(answers[0]);
			expect(answer.error == null, '$label: $method failed: ${Json.stringify(answer.error)}');
			expect(protocol.lastQueryServed == served,
				'$label: $method was ${served ? "not " : ""}answered by the check\'s session');
			return answer.result;
		}
		var hover:Dynamic = ask("textDocument/hover", 101, atCall);
		expect(hover != null && Std.string(hover.contents.value).indexOf("size") >= 0,
			'$label: the hover names the function, got ${Json.stringify(hover)}');
		var definition:Dynamic = ask("textDocument/definition", 102, atCall);
		expect(definition != null && definition.uri == FileUri.fromPath(util)
			&& definition.range.start.line == lineOf(UTIL, "function size"),
			'$label: the definition is the function in its file, got ${Json.stringify(definition)}');
		var completion:Dynamic = ask("textDocument/completion", 103, atCall), items:Array<Dynamic> = completion.items;
		expect(!completesMembers || [for (item in items) item.label].indexOf("size") >= 0,
			'$label: the completion lists the module\'s function, got ${Json.stringify(completion)}');
		// The editor's own compiler answers document symbols from an analysis that succeeds, and these buffers have an error.
		if (served) {
			var symbols:Array<Dynamic> = ask("textDocument/documentSymbol", 104, atCall);
			expect([for (symbol in symbols) symbol.name].indexOf("main") >= 0,
				'$label: the document symbols list the document\'s function, got ${Json.stringify(symbols)}');
		}
		var signature:Dynamic = ask("textDocument/signatureHelp", 105, {
			textDocument: {uri: uri},
			position: {line: line, character: lines[line].indexOf("Util.size(") + "Util.size(".length}
		});
		expect(signature != null && Std.string(signature.signatures[0].label).indexOf("size") >= 0
			&& signature.activeParameter == 0,
			'$label: the signature help is the called function\'s, got ${Json.stringify(signature)}');
		var pulled:Dynamic = ask("textDocument/diagnostic", 106, {textDocument: {uri: uri}}),
			pulledItems:Array<Dynamic> = pulled.items,
			errorLines = [for (item in pulledItems) if (item.severity == 1) Std.int(item.range.start.line)];
		expect(pulled.kind == "full"
			&& (broken ? errorLines.indexOf(lineOf(lines, ":String = count")) >= 0 : errorLines.length == 0),
			'$label: the pulled diagnostics are the document\'s, got ${Json.stringify(pulled)}');
		ask("textDocument/codeAction", 107, {textDocument: {uri: uri}, range: whole, context: {diagnostics: []}});
		if (!typed)
			return;
		var countLine = lineOf(lines, "var count"),
			highlights:Array<Dynamic> = ask("textDocument/documentHighlight", 108, {
				textDocument: {uri: uri},
				position: {line: countLine, character: lines[countLine].indexOf("count") + 2}
			});
		expect(highlights.length >= 2 && highlights[0].range.start.line == countLine && highlights[0].kind == 3,
			'$label: the highlights of a local start at its declaration, got ${Json.stringify(highlights)}');
		var tokens:Dynamic = ask("textDocument/semanticTokens/full", 109, {textDocument: {uri: uri}});
		expect(hasToken(tokens.data, line, lines[line].indexOf("size"), "size".length),
			'$label: the semantic tokens span the called function, got ${Json.stringify(tokens)}');
		var hints:Array<Dynamic> = ask("textDocument/inlayHint", 110, {textDocument: {uri: uri}, range: whole}),
			copyLine = lineOf(lines, "var copy");
		expect([
			for (hint in hints)
				if (hint.label == ": Int" && hint.position.line == copyLine
				&& hint.position.character == lines[copyLine].indexOf("copy") + "copy".length) hint
		].length == 1,
			'$label: the inlay hints type the inferred local, got ${Json.stringify(hints)}');
	}

	/** Whether LSP's relative token `data` has a token at `line` and `character` that is `length` long. */
	static function hasToken(data:Array<Int>, line:Int, character:Int, length:Int):Bool {
		var at = 0, column = 0, index = 0;
		while (index + 4 < data.length) {
			if (data[index] != 0)
				column = 0;
			at += data[index];
			column += data[index + 1];
			if (at == line && column == character && data[index + 2] == length)
				return true;
			index += 5;
		}
		return false;
	}

	/**
	 * A buffer that leaves a string unclosed gets the lexer's fix as a code action, answered in the check's session when `served`,
	 * else by the editor's own compiler.
	 */
	static function expectUnclosedStringFix(label:String, protocol:LspProtocol, uri:String, version:Int,
			lines:Array<String>, served:Bool):Void {
		var unclosed = lines.copy(), at = lineOf(lines, "trace(copy)");
		unclosed[at] = '	trace("open);';
		change(protocol, uri, version, unclosed.join("\n"));
		var answers = protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			id: 120,
			method: "textDocument/codeAction",
			params: {
				textDocument: {uri: uri},
				range: {
					start: {line: 0, character: 0},
					end: {line: unclosed.length - 1, character: unclosed[unclosed.length - 1].length}
				},
				context: {diagnostics: []}
			}
		})),
			answer:Dynamic = Json.parse(answers[0]),
			actions:Array<Dynamic> = answer.result ?? [];
		expect(protocol.lastQueryServed == served, '$label: the code actions were ${served ? "not " : ""}served');
		var fixes = [for (action in actions) if (action.title == "Close string literal") action];
		expect(fixes.length == 1 && fixes[0].edit.documentChanges[0].textDocument.uri == uri
			&& fixes[0].edit.documentChanges[0].textDocument.version == version
			&& fixes[0].edit.documentChanges[0].edits[0].newText == '"'
			&& fixes[0].diagnostics[0].code == "E0001" && fixes[0].diagnostics[0].range.start.line == at,
			'$label: the unclosed string is fixed, got ${Json.stringify(answer)}');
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
		var files:Map<String, Array<ServedDiagnostic>> = [],
			messages:Array<String> = [],
			query:Null<EditorAnswer> = null;
		while (true)
			switch CompilerServerProtocol.readResponse(socket.input) {
				case Message(text) | Diagnostics(text):
					messages.push(text);
				case FileDiagnostics(file, diagnostics):
					files.set(file, diagnostics);
				case QueryAnswer(answer):
					query = answer;
				case Status(code):
					socket.close();
					return {
						files: files,
						query: query,
						messages: messages,
						status: code
					};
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
