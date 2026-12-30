import LspTestSupport.byteOf;
import LspTestSupport.utf16Length;
import LspTestSupport.utf16Of;
import build.execution.CompilerClient;
import compiler.core.DynamicJson;
import compiler.core.Parallel;
import compiler.core.Paths;
import compiler.driver.CompilerServerProtocol;
import compiler.driver.CompilerServerProtocol.EditorAnswer;
import compiler.driver.CompilerServerProtocol.EditorQueryKind;
import compiler.driver.CompilerServerProtocol.ServedDiagnostic;
import compiler.driver.CompilerServerProtocol.SourceOverlay;
import compiler.driver.CompilerServerResponses;
import compiler.service.LanguageService;
import editor.lsp.LspDispatcher;
import editor.lsp.LspProtocol;
import platform.HostFiles;
import runtime.SystemRandom;
import runtime.ValueText;
import std.net.TcpStream;
import std.thread.Thread;
import std.time.Clock;
import workspace.FileUri;

/**
 * The language server analyses (background, pulled and workspace diagnostics) and answers its queries of one file's typing and of
 * the program (references, rename, workspace symbols, call and type hierarchies) in the warm session `haxeon check` keeps
 * (`CompilerServerProtocol.Analyze` and `Query`, `editor.lsp.CheckSessions`), and an editor's unsaved text never reaches that
 * session's view of the disk: each request takes the overlays it is sent, answers what they type to, and leaves the session reading
 * the files, so a check or query after it reads what is on disk, a restarted session reads a query store holding none of the
 * overlays, and the language server finds the session only through a link no older than the project's manifest, falling back to its
 * own compiler when none serves. That compiler is given the workspace and the buffers only then: while the session serves, it
 * loads and analyses no module, and folding, selection ranges, formatting and document links read the buffer alone. The semantic
 * models a query reads are made in the session for the modules it reads, never in a check, and never on the session's modules
 * (`compiler.semantic.EditorModels`).
 */
private typedef Answer = {
	final files:Map<String, Array<ServedDiagnostic>>;
	final query:Null<EditorAnswer>;
	final messages:Array<String>;
	final status:Int;
}

@:access(build.execution.CompilerClient)
@:access(editor.lsp.LspProtocol)
@:access(cli.CompilerServer)
class LspCheckSessionMain {
	static final UTIL = ['package app;', '', 'function size(text:String):Int', '	return text.byteLength();', ''];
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
		'',
		'function square():Square {',
		'	var made = new Square();',
		'	return made;',
		'}',
		''
	];

	/** A type hierarchy of the program, which `Main` reaches through `square`. */
	static final SHAPE = ['package app;', '', 'interface Shape {}', ''];

	static final SQUARE = ['package app;', '', 'class Square implements Shape {', '	public function new() {}', '}', ''];

	static final UNPARSED_MAIN = ['package app;', '', 'function main() {', '	trace(Util.size(', ''];

	/** `Util` with an island that types, whose value the optimizer leaves an object. */
	static final ISLAND_UTIL = [
		'package app;',
		'',
		'enum List { End; Cons(value:Int, next:List); }',
		'',
		'function size(text:String):Int',
		'	return switch linked(End) { case Cons(at, _): at; case End: text.byteLength(); };',
		'',
		'@:noGc function linked(tail:List):List',
		'	return Cons(1, tail);',
		''
	];

	/** `Util` with a function only an unsaved buffer declares. */
	static final TWICE_UTIL = [
		'package app;',
		'',
		'function size(text:String):Int',
		'	return text.byteLength();',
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

	/** `Util` with `size` a static method of a class, a line further down: `Main`'s call binds to another symbol. */
	static final CLASS_UTIL = [
		'package app;',
		'',
		'class Util {',
		'	public static function size(text:String):Int',
		'		return text.byteLength();',
		'}',
		''
	];

	/** A library module of a package that requires its documentation, with an undocumented public function. */
	static final UNDOCUMENTED_TOOL = [
		'package lib;',
		'',
		'/** A tool. */',
		'class Tool {',
		'	public static function answer():Int',
		'		return 42;',
		'}',
		''
	];

	static final DOCUMENTED_TOOL = [
		'package lib;',
		'',
		'/** A tool. */',
		'class Tool {',
		'	/** The answer. */',
		'	public static function answer():Int',
		'		return 42;',
		'}',
		''
	];

	/** `UNDOCUMENTED_TOOL` with a type error, for which the module's documentation is not reported. */
	static final BROKEN_TOOL = [
		'package lib;',
		'',
		'/** A tool. */',
		'class Tool {',
		'	public static function answer():Int',
		'		return "long";',
		'}',
		''
	];

	/** A documented module of the same library, which uses the tool. */
	static final USES = [
		'package lib;',
		'',
		'/** Reads the tool. */',
		'function twice():Int',
		'	return Tool.answer() * 2;',
		''
	];

	/**
	 * A document of the project that only a buffer holds, which the check's program has not loaded: `twice` is declared only here,
	 * and `broken` does not type.
	 */
	static final EXTRA = [
		'package app;',
		'',
		'function extra():Int',
		'	return twice(21);',
		'',
		'/** Twice `value`. */',
		'function twice(value:Int):Int',
		'	return value * 2;',
		'',
		'function broken():String',
		'	return extra();',
		''
	];

	/** `Shape` with its interface a line further down: what `Square` implements moves, and its name resolves as it did. */
	static final MOVED_SHAPE = ['package app;', '', '/** What a square is. */', 'interface Shape {}', ''];

	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"), "lsp-check-session-" + SystemRandom.next(0x7fffffff)]),
			app = Paths.join([base, "app"]);
		HostFiles.createDirectory(Paths.join([app, "src/app"]));
		var manifest =
			'version = 1\nentry = "app.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n';
		write(app, "haxeon.toml", [manifest]);
		write(app, "src/app/Util.hx", UTIL);
		write(app, "src/app/Main.hx", MAIN);
		write(app, "src/app/Shape.hx", SHAPE);
		write(app, "src/app/Square.hx", SQUARE);
		var util = Paths.join([app, "src/app/Util.hx"]),
			mainFile = Paths.join([app, "src/app/Main.hx"]),
			files = [mainFile, util],
			check = [
				"--target=hl",
				"--entry=app.Main",
				"--no-output",
				"--root=" + Paths.join([app, "src"]),
				"--stdlib=" + HostFiles.absolutePath("stdlib")
			].concat(files);
		var statePath = Paths.join([base, "server.json"]);
		start(statePath);

		// A session no check prepared yet: the analysis prepares it as the check would.
		expectClean("a session no check prepared", analyze(statePath, check, files, []), files);
		expectStatus("the check", request(statePath, Compile(check)), 0);
		expectClean("the session the check prepared", analyze(statePath, check, files, []), files);
		serverQueries(statePath, check, mainFile, util, outsideOf(base));
		singleFileQueries(statePath, check, mainFile, util);
		workspaceQueries(statePath, check, mainFile, util);
		editorModelsInSession(check, mainFile);
		bodyErrorsStayFast(base);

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

		// So is what only the build's audit of the optimized code finds in a `@:noGc` function, in the buffer and once saved.
		var island = analyze(statePath, check, files, [overlay(util, ISLAND_UTIL)]);
		expectErrorAt("an overlay with an island that keeps an object", island, util, ISLAND_UTIL, 'Cons(1');
		expectNone("that overlay's dependent", island, mainFile);
		expectStatus("a check after that overlay", request(statePath, Compile(check)), 0);
		write(app, "src/app/Util.hx", ISLAND_UTIL);
		expectStatus("a check of a saved island that keeps an object", request(statePath, Compile(check)), 1);
		expectErrorAt("the saved island", analyze(statePath, check, files, []), util, ISLAND_UTIL, 'Cons(1');
		write(app, "src/app/Util.hx", UTIL);
		expectStatus("a check after the island is gone", request(statePath, Compile(check)), 0);
		expectClean("the session after the island is gone", analyze(statePath, check, files, []), files);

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
		var stored = check.concat(["--build-cache=" + Paths.join([base, "store"])]);
		expectStatus("a check that writes the query store", request(statePath, Compile(stored)), 0);
		expectErrorAt("an overlay in the stored session",
			analyze(statePath, stored, files, [overlay(util, BROKEN_UTIL)]), util,
			BROKEN_UTIL, '"long"');
		var written = storeFiles(Paths.join([base, "store"]));
		expect(written.length > 0, "the store the check owed is written before the overlay goes in");
		expectStatus("shutdown", request(statePath, Shutdown), 0);
		expect(storeFiles(Paths.join([base, "store"])).join("\n") == written.join("\n"),
			"no store is owed after an overlaid analysis, so the server writes none as it stops");
		var restartedPath = Paths.join([base, "restarted.json"]);
		start(restartedPath);
		expectClean("a session restored from the query store", analyze(restartedPath, stored, files, []), files);
		expectSavedQueries("a session restored from the query store", restartedPath, stored, mainFile, util);
		expectStatus("a check of the restored session", request(restartedPath, Compile(stored)), 0);

		languageServer(app, restartedPath, stored, mainFile, manifest);
		documentedLibrary(base);
		checkedPackageRoots(base);
		lintedProject(base);
		println("PASS: the language server analyses in the check's warm session, and its unsaved buffers never reach it");
	}

	/** A file beside the project, which its program does not load. */
	static function outsideOf(base:String):String {
		var outside = Paths.join([base, "Outside.hx"]);
		if (!HostFiles.exists(outside))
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
			'the definition of a function a buffer declares is in that buffer, got ${DynamicJson.stringify(defined)}');
		var documented = query(statePath, check, Hover, mainFile, offsetAfter(TWICE_MAIN, "Util.tw"), buffers);
		expectText("the hover of a function a buffer declares", documented.hover, "twice");
		expectText("the documentation of a function a buffer declares", documented.documentation, "Twice the size.");
		expectText("the hover of a local a buffer declares", query(statePath, check, Hover, mainFile,
			offsetAfter(TWICE_MAIN, "trace(doub"), buffers).hover, "doubled");
		var completed = query(statePath, check, Completion, mainFile, offsetAfter(TWICE_MAIN, "Util.si"), buffers);
		expect(completed.items != null && [for (item in completed.items) item.label].indexOf("size") >= 0,
			'the completion of a module\'s members lists them, got ${DynamicJson.stringify(completed.items)}');
		var symbols = query(statePath, check, DocumentSymbols, util, 0, buffers).symbols;
		expect(symbols != null && [for (symbol in symbols) symbol.name].indexOf("twice") >= 0,
			'the symbols of a buffer are its own, got ${DynamicJson.stringify(symbols)}');
		// Without the buffer of `Util` its file is read: it declares no `twice`.
		expect(query(statePath, check, Definition, mainFile, offsetAfter(TWICE_MAIN, "Util.tw"),
			[overlay(mainFile, TWICE_MAIN)]).definition == null,
			"a function only a buffer declared is gone with the buffer");
		var diskSymbols = query(statePath, check, DocumentSymbols, util, 0, []).symbols;
		expect(diskSymbols != null && [for (symbol in diskSymbols) symbol.name].indexOf("twice") < 0,
			'the symbols of the file on disk are its own, got ${DynamicJson.stringify(diskSymbols)}');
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
			'$label: the definition of a call is its function, got ${DynamicJson.stringify(defined)}');
		var completed = query(statePath, check, Completion, mainFile, at, []).items;
		expect(completed != null && [for (item in completed) item.label].indexOf("size") >= 0,
			'$label: the completion of a module\'s members lists them, got ${DynamicJson.stringify(completed)}');
		var symbols = query(statePath, check, DocumentSymbols, util, 0, []).symbols;
		expect(symbols != null && [for (symbol in symbols) symbol.name].indexOf("size") >= 0,
			'$label: the symbols of a file are its declarations, got ${DynamicJson.stringify(symbols)}');
		var signature = query(statePath, check, SignatureHelp, mainFile, offsetAfter(MAIN, "Util.size("), []).signature;
		expect(signature != null && signature.label.contains("size") && signature.parameters.length == 1
			&& signature.activeParameter == 0,
			'$label: the signature help of a call is its function\'s, got ${DynamicJson.stringify(signature)}');
		var highlights = query(statePath, check, DocumentHighlights, mainFile, offsetAfter(MAIN, "var cou"),
			[]).highlights;
		expect(highlights != null && highlights.length == 2 && highlights[0].write && !highlights[1].write
			&& highlights[1].range.startLine == lineOf(MAIN, "var copy"),
			'$label: the highlights of a local are its declaration and use, got ${DynamicJson.stringify(highlights)}');
		expectToken('$label: the semantic tokens of a file', query(statePath, check, SemanticTokens, mainFile, 0, []),
			MAIN,
			"size");
		expectTypeHint('$label: the inlay hints of a file', statePath, check, mainFile, MAIN, [], "copy", ": Int");
		var actions = query(statePath, check, CodeActions, mainFile, 0, [], MAIN.join("\n").byteLength()).actions;
		expect(actions != null && actions.length == 0,
			'$label: a file without diagnostics has no fixes, got ${DynamicJson.stringify(actions)}');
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
		expect(signature != null && signature.label.contains("twice") && signature.activeParameter == 0,
			'the signature help of a function a buffer declares is its own, got ${DynamicJson.stringify(signature)}');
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
			'the highlights of a local a buffer declares are in that buffer, got ${DynamicJson.stringify(highlights)}');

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
			unclosed.join("\n").byteLength()).actions,
			fixed = actions == null ? [] : [for (action in actions) if (action.title == "Close string literal") action];
		expect(fixed.length == 1 && fixed[0].diagnostic != null && fixed[0].diagnostic.code == "E0001"
			&& fixed[0].edits.length == 1
			&& fixed[0].edits[0].range.path == mainFile && fixed[0].edits[0].text == '"'
			&& fixed[0].diagnostic.start == offsetAfter(unclosed, "trace("),
			'the unclosed string of a buffer is fixed by a code action, got ${DynamicJson.stringify(actions)}');
		var diskActions = query(statePath, check, CodeActions, mainFile, 0, [], MAIN.join("\n").byteLength()).actions;
		expect(diskActions != null && diskActions.length == 0,
			'the file on disk has no fixes after a buffer that needed one, got ${DynamicJson.stringify(diskActions)}');

		expectStatus("a check after the single-file queries' buffers", request(statePath, Compile(check)), 0);
		expectClean("the session after the single-file queries' buffers",
			analyze(statePath, check, [mainFile, util], []),
			[mainFile, util]);
	}

	/**
	 * References, implementations, type definitions, rename, workspace symbols and call and type hierarchies answered in the check's
	 * session from the files on disk and from unsaved buffers that declare a function and call it: each reads the whole program with
	 * the query's buffers, a rename of a program that does not type is refused, a hierarchy item a buffer alone declared is gone with
	 * it, and a check after them reads the disk.
	 */
	static function workspaceQueries(statePath:String, check:Array<String>, mainFile:String, util:String):Void {
		var directory = Paths.directory(util),
			square = Paths.join([directory, "Square.hx"]),
			shape = Paths.join([directory, "Shape.hx"]),
			call = offsetAfter(MAIN, "Util.si");
		var references = query(statePath, check, References, mainFile, call, []).locations;
		expectRanges("the references of a function on disk", references, [
			{path: util, line: lineOf(UTIL, "function size")},
			{path: mainFile, line: lineOf(MAIN, "Util.size")}
		]);

		// Buffers that declare `twice` and call it, and call `size` from both files.
		var buffers = [overlay(util, TWICE_UTIL), overlay(mainFile, TWICE_MAIN)],
			twice = offsetAfter(TWICE_UTIL, "function tw");
		expectRanges("the references of a function a buffer declares",
			query(statePath, check, References, util, twice, buffers).locations, [
				{path: util, line: lineOf(TWICE_UTIL, "function twice")},
				{path: mainFile, line: lineOf(TWICE_MAIN, "Util.twice")}
			]);
		expectRanges("the references of a function from buffers",
			query(statePath, check, References, util, offsetAfter(TWICE_UTIL, "function si"), buffers).locations, [
				{path: util, line: lineOf(TWICE_UTIL, "function size")},
				{path: util, line: lineOf(TWICE_UTIL, "return size")},
				{path: mainFile, line: lineOf(TWICE_MAIN, "Util.size")}
			]);

		var prepared = query(statePath, check, PrepareRename, mainFile, call, []), target = prepared.target;
		expect(prepared.placeholder == "size" && target != null && target.startLine == lineOf(MAIN, "Util.size"),
			'a rename is prepared on the name, got ${DynamicJson.stringify(prepared)}');
		var renamed = query(statePath, check, Rename, mainFile, offsetAfter(TWICE_MAIN, "Util.si"), buffers, null,
			"measure").edits;
		expectRanges("the edits of a rename across buffers",
			renamed == null ? null : [for (edit in renamed) edit.range], [
				{path: util, line: lineOf(TWICE_UTIL, "function size")},
				{path: util, line: lineOf(TWICE_UTIL, "return size")},
				{path: mainFile, line: lineOf(TWICE_MAIN, "Util.size")}
			]);
		expect(renamed != null && [for (edit in renamed) if (edit.text != "measure") edit].length == 0,
			'a rename replaces each name with the new one, got ${DynamicJson.stringify(renamed)}');
		var refused = query(statePath, check, Rename, mainFile, call, [overlay(util, BROKEN_UTIL)], null, "measure");
		expect(refused.refused != null && refused.edits == null,
			'a rename of a program that does not type is refused, got ${DynamicJson.stringify(refused)}');

		var symbols = programQuery(statePath, check, WorkspaceSymbols, buffers, "twi").workspaceSymbols,
			found = symbols == null ? [] : [for (symbol in symbols) if (symbol.name == "twice") symbol];
		expect(found.length == 1 && found[0].range.path == util
			&& found[0].range.startLine == lineOf(TWICE_UTIL, "function twice"),
			'the workspace symbols include what a buffer declares, got ${DynamicJson.stringify(symbols)}');
		var diskSymbols = programQuery(statePath, check, WorkspaceSymbols, [], "twi").workspaceSymbols;
		expect(diskSymbols != null && [for (symbol in diskSymbols) if (symbol.name == "twice") symbol].length == 0,
			'the workspace symbols without the buffer are the disk\'s, got ${DynamicJson.stringify(diskSymbols)}');
		var squares = programQuery(statePath, check, WorkspaceSymbols, [], "Squ").workspaceSymbols;
		expect(squares != null && [for (symbol in squares) if (symbol.name == "Square" && symbol.range.path == square)
			symbol].length == 1,
			'the workspace symbols include a class of the program, got ${DynamicJson.stringify(squares)}');

		var item = query(statePath, check, PrepareCallHierarchy, util, twice, buffers).item;
		expect(item != null && item.name == "twice",
			'a call hierarchy is prepared on a function, got ${DynamicJson.stringify(item)}');
		if (item == null)
			return;
		var incoming = programQuery(statePath, check, IncomingCalls, buffers, null, item.identity).calls;
		expect(incoming != null && incoming.length == 1 && incoming[0].item.name == "main"
			&& incoming[0].ranges[0].path == mainFile
			&& incoming[0].ranges[0].startLine == lineOf(TWICE_MAIN, "Util.twice"),
			'the incoming calls of a function a buffer declares are its callers, got ${DynamicJson.stringify(incoming)}');
		var outgoing = programQuery(statePath, check, OutgoingCalls, buffers, null, item.identity).calls;
		expect(outgoing != null && [for (call in outgoing) if (call.item.name == "size"
			&& call.ranges[0].startLine == lineOf(TWICE_UTIL, "return size")) call].length == 1,
			'the outgoing calls of a function are its callees, got ${DynamicJson.stringify(outgoing)}');
		var gone = programQuery(statePath, check, IncomingCalls, [], null, item.identity);
		expect(gone.refused != null && gone.calls == null,
			'a call hierarchy item only a buffer declared is gone with it, got ${DynamicJson.stringify(gone)}');

		var shapeItem = query(statePath, check, PrepareTypeHierarchy, square, offsetAfter(SQUARE, "implements Sha"),
			[]).item;
		expect(shapeItem != null && shapeItem.name == "Shape" && shapeItem.range.path == shape,
			'a type hierarchy is prepared on an interface, got ${DynamicJson.stringify(shapeItem)}');
		if (shapeItem == null)
			return;
		var subtypes = programQuery(statePath, check, Subtypes, [], null, shapeItem.identity).types;
		expect(subtypes != null && subtypes.length == 1 && subtypes[0].name == "Square"
			&& subtypes[0].range.path == square,
			'the subtypes of an interface are its implementations, got ${DynamicJson.stringify(subtypes)}');
		var supertypes = subtypes == null
			|| subtypes.length == 0 ? null : programQuery(statePath, check, Supertypes, [],
			null, subtypes[0].identity).types;
		expect(supertypes != null && supertypes.length == 1 && supertypes[0].name == "Shape",
			'the supertypes of a class are what it implements, got ${DynamicJson.stringify(supertypes)}');
		expectRanges("the implementations of an interface",
			query(statePath, check, Implementations, square, offsetAfter(SQUARE, "implements Sha"), []).locations,
			[{path: square, line: lineOf(SQUARE, "class Square")}]);
		var typeDefinition = query(statePath, check, TypeDefinition, mainFile, offsetAfter(MAIN, "return ma"),
			[]).definition;
		expect(typeDefinition != null && typeDefinition.path == square
			&& typeDefinition.startLine == lineOf(SQUARE, "class Square"),
			'the type definition of a local is its class, got ${DynamicJson.stringify(typeDefinition)}');

		expectStatus("a check after the workspace queries' buffers", request(statePath, Compile(check)), 0);
		expectClean("the session after the workspace queries' buffers", analyze(statePath, check, [mainFile, util], []),
			[mainFile, util]);
	}

	/** `ranges` are `expected`, a file and a line each, in any order. */
	static function expectRanges(label:String, ranges:Null<Array<compiler.driver.CompilerServerProtocol.ServedRange>>,
			expected:Array<{path:String, line:Int}>):Void {
		var given = ranges == null ? [] : [for (range in ranges) range.path + ":" + range.startLine],
			wanted = [for (entry in expected) entry.path + ":" + entry.line];
		std.Comparison.sort(given);
		std.Comparison.sort(wanted);
		expect(ranges != null && given.join("\n") == wanted.join("\n"),
			'$label: expected ${wanted.join(", ")}, got ${DynamicJson.stringify(ranges)}');
	}

	/** A semantic token of `answer` spans the first `word` of `lines`. */
	static function expectToken(label:String, answer:EditorAnswer, lines:Array<String>, word:String):Void {
		var at = offsetAfter(lines, word) - word.byteLength(), tokens = answer.tokens;
		expect(tokens != null
			&& [for (token in tokens) if (token.start == at && token.end == at + word.byteLength()) token].length == 1,
			'$label: a token spans "$word", got ${DynamicJson.stringify(tokens)}');
	}

	/** The inlay hints of `lines`, `file`'s text, have the type hint `hint` after the local `local`. */
	static function expectTypeHint(label:String, statePath:String, check:Array<String>, file:String,
			lines:Array<String>,
			overlays:Array<SourceOverlay>, local:String, hint:String):Void {
		var hints = query(statePath, check, InlayHints, file, 0, overlays, lines.join("\n").byteLength()).hints,
			at = offsetAfter(lines, "var " + local);
		expect(hints != null && [for (given in hints) if (given.position == at && given.label == hint
			&& given.kind == "type") given].length == 1,
			'$label: expected "$hint" after $local, got ${DynamicJson.stringify(hints)}');
	}

	/**
	 * In the session itself: a check makes no editor models, a query makes a full model of its own module alone, and no module of
	 * the session holds a semantic model or tokens after it, so the check after it runs as it would have. Requests with unsaved
	 * buffers make the models again against their typing, lexing again only the modules whose text changed, and bind the unchanged
	 * modules' uses to what the buffers declare; the session reads the disk after each.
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
					end: MAIN.join("\n").byteLength(),
					overlays: []
				}, []);
			var counts = active.state.editorModels.counts();
			expect(counts.full == 1, 'queries make the full model of their own module alone, got ${counts.full}');
			// References read every body of the program's own modules: Main, Util, Shape and Square, not the standard library's.
			var references = queries.answer(active, request.stdlib, {
				kind: References,
				file: mainFile,
				position: offsetAfter(MAIN, "Util.si"),
				end: offsetAfter(MAIN, "Util.si"),
				overlays: []
			}, []).locations;
			expect(references != null && references.length == 2,
				'references in the session find the declaration and the call, got ${DynamicJson.stringify(references)}');
			counts = active.state.editorModels.counts();
			var program = compiler.service.EditorQueries.programModules(active);
			expect(counts.full == program.length && program.length == 4,
				'references make the full models of the program\'s own modules alone (${program.join(", ")}), got ${counts.full}');
			for (state in active.modules)
				expect(state.semanticModel == null && state.tokens.length == 0,
					'a query leaves the session\'s modules without models or tokens, ${state.name} has some');
		});
		expectText("the hover in the session", hover, ":Int");

		var util = Paths.join([Paths.directory(mainFile), "Util.hx"]), call = offsetAfter(MAIN, "Util.si");
		// `Util`'s buffer makes `size` a class's method: `Main`'s call binds to it, from the tokens `Main` was lexed into before.
		var buffer = [overlay(util, CLASS_UTIL)];
		var served = overlaidQuery(session, request, queries, References, mainFile, call, buffer);
		expectRanges("the references of a method a buffer declares", served.answer.locations, [
			{path: util, line: lineOf(CLASS_UTIL, "function size")},
			{path: mainFile, line: lineOf(MAIN, "Util.size")}
		]);
		expect(served.lexes == 1 && served.full == 4,
			'a request with a buffer lexes its module alone again, got ${served.lexes} of ${served.full} full models');
		// `Shape` and `Square` neither read `Util` nor were typed again: their models are kept, with what they indexed of their bodies.
		expect(served.indexings == 2,
			'a request with a buffer indexes again the models of the modules it typed again (Util, Main), got ${served.indexings}');
		served = overlaidQuery(session, request, queries, Rename, mainFile, call, buffer, "measure");
		var renamed = served.answer.edits;
		expectRanges("the edits of a rename with a buffer", renamed == null ? null : [for (edit in renamed) edit.range],
			[
				{path: util, line: lineOf(CLASS_UTIL, "function size")},
				{path: mainFile, line: lineOf(MAIN, "Util.size")}
			]);
		// The same buffer again: `Main` typed against the `Util` it was typed against before is kept, as nothing it read moved.
		expect(served.lexes == 1 && served.indexings == 1,
			'a rename with the buffer again lexes and indexes its module alone, got ${served.lexes} and ${served.indexings}');
		var item = overlaidQuery(session, request, queries, PrepareCallHierarchy, util,
			offsetAfter(CLASS_UTIL, "function si"), buffer).answer.item;
		expect(item != null && item.name == "size",
			'a call hierarchy is prepared on the method, got ${DynamicJson.stringify(item)}');
		served = overlaidQuery(session, request, queries, IncomingCalls, "", 0, buffer, null,
			item == null ? "" : item.identity);
		var incoming = served.answer.calls;
		expect(incoming != null && incoming.length == 1 && incoming[0].item.name == "main"
			&& incoming[0].ranges[0].startLine == lineOf(MAIN, "Util.size"),
			'the incoming calls of the method are `Main`\'s, got ${DynamicJson.stringify(incoming)}');
		expect(served.lexes == 1 && served.indexings == 1,
			'incoming calls with the buffer lex and index its module alone, got ${served.lexes} and ${served.indexings}');

		// `Main`'s own buffer moves its call a line down: its tokens are of the buffer, and `Util`'s of the disk again.
		var edited = MAIN.copy();
		edited.insert(5, '	trace("edited");');
		served = overlaidQuery(session, request, queries, References, mainFile, offsetAfter(edited, "Util.si"),
			[overlay(mainFile, edited)]);
		expectRanges("the references from an edited module", served.answer.locations, [
			{path: util, line: lineOf(UTIL, "function size")},
			{path: mainFile, line: lineOf(edited, "Util.size")}
		]);
		expect(served.lexes == 2 && served.indexings == 2,
			'a request lexes and indexes again the modules whose text changed, got ${served.lexes} and ${served.indexings}');

		// A buffer of the interface `Square` implements: `Square`'s use of it binds to it where the buffer declares it.
		var shape = Paths.join([Paths.directory(mainFile), "Shape.hx"]),
			square = Paths.join([Paths.directory(mainFile), "Square.hx"]);
		served = overlaidQuery(session, request, queries, References, square, offsetAfter(SQUARE, "implements Sha"),
			[overlay(shape, MOVED_SHAPE)]);
		expectRanges("the references of an interface a buffer moves", served.answer.locations, [
			{path: shape, line: lineOf(MOVED_SHAPE, "interface Shape")},
			{path: square, line: lineOf(SQUARE, "implements Shape")}
		]);
		expect(served.lexes == 2 && served.indexings == 2,
			'a buffer of a supertype lexes and indexes it and Main (from the disk again), got ${served.lexes} and ${served.indexings}');

		// Without buffers, the disk's text: `Shape` is lexed from it again, and a request after it lexes and indexes nothing.
		for (counts in [{lexes: 1, indexings: 1}, {lexes: 0, indexings: 0}]) {
			served = overlaidQuery(session, request, queries, References, mainFile, call, []);
			expectRanges("the references on the disk after buffers", served.answer.locations, [
				{path: util, line: lineOf(UTIL, "function size")},
				{path: mainFile, line: lineOf(MAIN, "Util.size")}
			]);
			expect(served.lexes == counts.lexes && served.indexings == counts.indexings,
				'a request without buffers lexes ${counts.lexes} and indexes ${counts.indexings} modules, got ${served.lexes} and ${served.indexings}');
		}
		compiler.driver.CompilerDriver.check(request, null, session);
	}

	/**
	 * An editor's analysis in the server's session (`cli.CompilerServer.editorDiagnostics`) that fails in bodies keeps its
	 * program: an edit of another body types beside the error without a full analysis, says what a fresh session says, and a check
	 * after it still fails on a saved error.
	 */
	static function bodyErrorsStayFast(base:String):Void {
		var project = Paths.join([base, "beside"]);
		HostFiles.createDirectory(Paths.join([project, "src/app"]));
		function utilText(broken:String, size:String):Array<String>
			return [
				'package app;', '', 'function broken():Int', '	return $broken;', '', 'function size(text:String):Int',
				'	return $size;', ''
			];
		var mainLines = [
			'package app;',
			'',
			'import app.Util;',
			'',
			'function main() {',
			'	trace(Util.size("abc"));',
			'	trace(Util.broken());',
			'}',
			''
		];
		write(project, "src/app/Util.hx", utilText("1", "text.byteLength()"));
		write(project, "src/app/Main.hx", mainLines);
		var util = Paths.join([project, "src/app/Util.hx"]),
			mainFile = Paths.join([project, "src/app/Main.hx"]),
			files = [mainFile, util],
			check = compiler.driver.CompilerArguments.parse([
				"--target=hl",
				"--entry=app.Main",
				"--no-output",
				"--root=" + Paths.join([project, "src"]),
				"--stdlib=" + HostFiles.absolutePath("stdlib")
			].concat(files)),
			session = new compiler.driver.CompilerSession();
		compiler.driver.CompilerDriver.check(check, null, session);
		function diagnosed(in_:compiler.driver.CompilerSession, overlays:Array<SourceOverlay>):String
			return DynamicJson.stringify(cli.CompilerServer.editorDiagnostics(check, {files: files, overlays: overlays},
				in_));
		function program():Dynamic {
			var found:Dynamic = null;
			session.withOverlays([], active -> found = active.state.semanticProgram);
			return found;
		}
		// The error comes with the first of these: that analysis keeps its program, and each after it types bodies alone.
		diagnosed(session, [overlay(util, utilText('"long"', "text.byteLength()"))]);
		var kept = program();
		for (step in [
			{broken: '"long"', size: "text.byteLength() + 1", errors: true},
			{broken: '"long"', size: "text.byteLength() + 2", errors: true},
			{broken: '"long"', size: '"short"', errors: true},
			{broken: "missing", size: "text.byteLength()", errors: true},
			{broken: "2", size: "text.byteLength()", errors: false},
			{broken: "2", size: "nothing", errors: true}
		]) {
			var overlays = [overlay(util, utilText(step.broken, step.size))],
				given = diagnosed(session, overlays),
				fresh = diagnosed(new compiler.driver.CompilerSession(), overlays);
			expect(given == fresh,
				'beside an error, ${step.broken} / ${step.size} told $given, a fresh session $fresh');
			expect((given.contains('"Error"')) == step.errors, '${step.broken} / ${step.size} told $given');
			expect(program() == kept, '${step.broken} / ${step.size} analysed the whole program again');
		}
		// A check after a kept failure fails on the saved error, and passes once it is fixed.
		function checks():Bool
			return try {
				compiler.driver.CompilerDriver.check(check, null, session);
				true;
			} catch (_:compiler.core.Diagnostic.CompileError)
				false;
		write(project, "src/app/Util.hx", utilText('"long"', "text.byteLength()"));
		session.prepare(check, _ -> {});
		expect(diagnosed(session, []).contains('"Error"'), "a saved error is told");
		expect(!checks() && !checks(), "a check after a kept failure reports the saved error");
		expect(diagnosed(session, []).contains('"Error"'), "the saved error is told after a check");
		write(project, "src/app/Util.hx", utilText("1", "text.byteLength()"));
		expect(checks(), "a check passes once the error is fixed");
		expect(!diagnosed(session, []).contains('"Error"'), "nothing is told once the error is fixed");
	}

	/**
	 * `kind` answered in `session` with `overlays`, as the server answers it (`cli.CompilerServer.queryConnected`), with how many
	 * modules' text its models lexed, how many modules' typing they indexed, and how many full models they hold after it.
	 */
	static function overlaidQuery(session:compiler.driver.CompilerSession, request:compiler.driver.CompilerRequest,
			queries:compiler.service.EditorQueries, kind:EditorQueryKind, file:String, position:Int,
			overlays:Array<SourceOverlay>, ?text:String, ?identity:String):{
				answer:EditorAnswer,
				lexes:Int,
				indexings:Int,
				full:Int
			} {
		var answer:Null<EditorAnswer> = null, lexes = 0, indexings = 0, full = 0;
		session.prepare(request, _ -> {});
		session.withOverlays(overlays, active -> {
			var models = active.state.editorModels, before = models.counts();
			var roots = compiler.service.EditorQueries.programModules(active);
			var recovered:Array<compiler.types.TypedAst.TypedFunction> = [];
			try
				active.analyze(request.entry, null, {
					requireEntry: true,
					roots: roots,
					repairsSyntax: true,
					indexSemantics: false,
					indexedBodyModules: [for (name in roots) name => true],
					readsBodies: true
				})
			catch (failure:compiler.types.typing.TypingFailure)
				recovered = failure.typed.concat(failure.partial);
			models.recover(recovered);
			answer = queries.answer(active, request.stdlib, {
				kind: kind,
				file: file,
				position: position,
				end: position,
				overlays: overlays,
				text: text,
				identity: identity
			}, []);
			var counts = models.counts();
			lexes = counts.lexes - before.lexes;
			indexings = counts.indexings - before.indexings;
			full = counts.full;
		});
		var given = answer;
		if (given == null)
			throw 'no answer to $kind';
		return {
			answer: given,
			lexes: lexes,
			indexings: indexings,
			full: full
		};
	}

	/**
	 * `kind` at `position` of `file` (to `end` for a range's kinds; `text` a rename's new name or what workspace symbols contain,
	 * `identity` a hierarchy item's) in the session, with `overlays`.
	 */
	static function query(statePath:String, check:Array<String>, kind:EditorQueryKind, file:String, position:Int,
			overlays:Array<SourceOverlay>, ?end:Int, ?text:String, ?identity:String):EditorAnswer {
		var answer = request(statePath, Query(check, {
			kind: kind,
			file: file,
			position: position,
			end: end ?? position,
			overlays: overlays,
			text: text,
			identity: identity
		}));
		var given = answer.query;
		if (answer.status != 0 || given == null)
			throw 'a query answered status ${answer.status}: ${answer.messages.join("\n")}';
		return given;
	}

	/** `kind`, a query of the program that reads no file, in the session with `overlays`. */
	static function programQuery(statePath:String, check:Array<String>, kind:EditorQueryKind,
			overlays:Array<SourceOverlay>, ?text:String, ?identity:String):EditorAnswer
		return query(statePath, check, kind, "", 0, overlays, 0, text, identity);

	/** The offset just after the first `word` in `lines`. */
	static function offsetAfter(lines:Array<String>, word:String):Int {
		var at = byteOf(lines.join("\n"), word);
		if (at < 0)
			throw 'no "$word" in the text';
		return at + word.byteLength();
	}

	static function expectText(label:String, text:Null<String>, part:String):Void
		if (text == null || !text.contains(part))
			throw '$label: expected "$part", got ${DynamicJson.stringify(text)}';

	/**
	 * The language server finds the session through the link the check leaves, sends its open buffers as overlays, and publishes
	 * what the session answers; a check after it reads the disk. Without the link's server, with a link older than the manifest, or
	 * with `--no-server`, it analyses in its own compiler and still publishes the error.
	 */
	static function languageServer(app:String, statePath:String, check:Array<String>, mainFile:String,
			manifest:String):Void {
		var protocol = openProject(app, true),
			configuration = protocol.project.configurations[0],
			linkPath = Needed.present(configuration.checkSession, "check session path");
		expectLocalModules("a language server that has only found its project", protocol, false);
		CompilerClient.linkCheckSession(Paths.directory(Paths.directory(linkPath)), statePath, check);
		expect(CompilerClient.checkSessionPath(Paths.directory(Paths.directory(linkPath))) == linkPath,
			"the language server and the check agree on where the link is");
		var uri = FileUri.fromPath(mainFile);
		open(protocol, uri, MAIN.join("\n"));
		protocol.analyzePendingDiagnostics();
		expect(served(protocol), "the open document is analysed in the check's session");
		var util = Paths.join([Paths.directory(mainFile), "Util.hx"]);
		expectEditorFeatures("the language server", protocol, uri, MAIN, util, true);
		expectWorkspaceFeatures("the language server", protocol, uri, 1, util, true);

		// The buffer moves the call a line down, and its error is on a line of its own, so the call types.
		var unsaved = MAIN.copy();
		unsaved.insert(5, '	trace("edited");');
		unsaved.insert(7, '	var label:String = count;');
		var published = change(protocol, uri, 2, unsaved.join("\n"));
		expect(served(protocol), "the edited document is analysed in the check's session");
		expectPublishedError("the served analysis", published, uri, unsaved, "String");
		expectEditorFeatures("the language server with an unsaved buffer", protocol, uri, unsaved, util, true);
		expectRenameRefused("the language server with an unsaved error", protocol, uri, unsaved, true);
		expectSyntaxFeatures("the language server", protocol, uri, unsaved, util);
		expectStatus("a check while the editor holds an unsaved error", request(statePath, Compile(check)), 0);
		expectUnclosedStringFix("the language server", protocol, uri, 3, unsaved, true);
		expectStatus("a check while the editor holds an unclosed string", request(statePath, Compile(check)), 0);
		// The session answered every request: the editor's own compiler never loaded, let alone analysed, a module.
		expect(!protocol.workspaceSymbolsIndexNeedsWork(),
			"a delegated language server does not need local workspace symbol indexing");
		expect(!protocol.indexWorkspaceSymbolsChunk(4),
			"background workspace symbol indexing does not construct the local compiler when delegated");
		expectLocalModules("a language server whose check session answers", protocol, false);
		expectDispatchedDelegationKeepsLocalUnmade(app, mainFile);
		outsideTheProgram(protocol, mainFile);

		// With `--no-server` the same edit is reported by the editor's own compiler.
		var local = openProject(app, false);
		expect(!local.indexWorkspaceSymbolsChunk(4),
			"--no-server does not construct the local compiler on background workspace indexing before a request");
		expectLocalModules("--no-server before a request", local, false);
		open(local, uri, MAIN.join("\n"));
		local.analyzePendingDiagnostics();
		expectLocalModules("--no-server", local, true);
		expect(local.workspaceSymbolsIndexNeedsWork(),
			"--no-server schedules workspace symbol indexing once the local compiler has answered");
		while (local.indexWorkspaceSymbolsChunk(4)) {}
		expect(!local.workspaceSymbolsIndexNeedsWork(), "--no-server finishes workspace symbol indexing");
		expectEditorFeatures("--no-server with the saved text", local, uri, MAIN, util, false);
		expectWorkspaceFeatures("--no-server with the saved text", local, uri, 1, util, false);
		expectPublishedError("the editor's own analysis", change(local, uri, 2, unsaved.join("\n")), uri, unsaved,
			"String");
		expect(!served(local), "--no-server analyses in the editor's own compiler");
		expectEditorFeatures("--no-server", local, uri, unsaved, util, false);
		expectSyntaxFeatures("--no-server", local, uri, unsaved, util);
		expectRenameRefused("--no-server with an unsaved error", local, uri, unsaved, false);
		expectUnclosedStringFix("--no-server", local, uri, 3, unsaved, false);
		expectLocalModules("--no-server after every request", local, true);

		// A manifest edited after the check: the link describes another configuration until a check writes it again.
		Clock.sleep(1.1);
		write(app, "haxeon.toml", [manifest]);
		// Each edit moves the error, so the pass publishes it again.
		unsaved[7] = '	var caption:String = count;';
		expectPublishedError("a stale link", change(protocol, uri, 4, unsaved.join("\n")), uri, unsaved, "String");
		expect(!served(protocol), "a link older than the manifest is not used");
		// The editor's own compiler analysed nothing of this document before the buffer with the error, and from that alone it
		// completes no module's members.
		expectEditorFeatures("a stale link", protocol, uri, unsaved, util, false, false);
		CompilerClient.linkCheckSession(Paths.directory(Paths.directory(linkPath)), statePath, check);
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
		// Every fallback answered in the one compiler the first one made.
		expectLocalModules("a language server after its fallbacks", protocol, true);
	}

	/**
	 * A project with typed lint rules on: the session of its check answers an open buffer's findings with its diagnostics
	 * (`EditorAnalysis.lint`), as the buffer is written and beside its errors, the editor's own compiler finds the same, and the
	 * rules a file is not asked for are not reported.
	 */
	static function lintedProject(base:String):Void {
		var project = Paths.join([base, "linted"]),
			source = [
				'package app;',
				'',
				'function maybe():Null<Result<Int, String>>',
				'	return Ok(1);',
				'',
				'function main():Void {',
				'	maybe();',
				'	maybe();',
				'}',
				''
			];
		write(project, "haxeon.toml", [
			'version = 1\nentry = "app.Main"\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n',
			'[lint]\nenable = ["discarded-result"]\ndisable = ["default"]\n'
		]);
		write(project, "src/app/Main.hx", source);
		var file = Paths.join([project, "src/app/Main.hx"]),
			uri = FileUri.fromPath(file),
			check = [
				"--target=hl",
				"--entry=app.Main",
				"--no-output",
				"--root=" + Paths.join([project, "src"]),
				"--stdlib=" + HostFiles.absolutePath("stdlib"),
				file
			],
			statePath = Paths.join([base, "linted.json"]);
		start(statePath);
		expectStatus("the check of a project with typed lint rules", request(statePath, Compile(check)), 0);
		expect(analyze(statePath, check, [file], []).files.get(file)?.length == 0,
			"an analysis that asks for no rule reports none");

		var edited = source.copy();
		edited[6] = '	_ = maybe();\n	var unused = 1;';
		edited.insert(6, '	trace("above");');
		var broken = edited.copy();
		broken.insert(5, 'function wrong():Int\n	return "long";\n');
		for (checkSessions in [true, false]) {
			var protocol = openProject(project, checkSessions),
				label = checkSessions ? "the session" : "the editor's own compiler";
			if (checkSessions) {
				var linkPath = Needed.present(protocol.project.configurations[0].checkSession,
					"linted check session path");
				CompilerClient.linkCheckSession(Paths.directory(Paths.directory(linkPath)), statePath, check);
			}
			open(protocol, uri, source.join("\n"));
			expectLint('$label of an opened file', protocol.analyzePendingDiagnostics(), uri,
				["discarded-result:7", "discarded-result:8"]);
			expectLint('$label of an edited file', change(protocol, uri, 2, edited.join("\n")), uri,
				["discarded-result:10"], ["W1005:9"]);
			expectLint('$label of a file with an error', change(protocol, uri, 3, broken.join("\n")), uri,
				["discarded-result:13"]);
			expectLint('$label of the first text again', change(protocol, uri, 4, source.join("\n")), uri,
				["discarded-result:7", "discarded-result:8"]);
			expect(served(protocol) == checkSessions, '$label analyses the linted file');
			expectLocalModules(label, protocol, !checkSessions);
		}
		expectStatus("shutdown of the linted project's server", request(statePath, Shutdown), 0);
	}

	/**
	 * That the diagnostics `published` last for `uri` hold exactly the lint findings `expected`, each `rule:line` from 1, and
	 * exactly the compiler's `others`, unless null.
	 */
	static function expectLint(label:String, published:Array<String>, uri:String, expected:Array<String>,
			?others:Array<String>):Void {
		var found:Null<Array<String>> = null, beside:Array<String> = [];
		for (line in published) {
			var message:Dynamic = DynamicJson.parse(line);
			if (message.method == "textDocument/publishDiagnostics" && message.params.uri == uri) {
				var diagnostics:Array<Dynamic> = message.params.diagnostics;
				found = [
					for (diagnostic in diagnostics)
						if (diagnostic.source == "haxeon-lint")
						diagnostic.code + ":" + (diagnostic.range.start.line + 1)
				];
				std.Comparison.sort(found);
				beside = [
					for (diagnostic in diagnostics)
						if (diagnostic.source != "haxeon-lint")
						diagnostic.code + ":" + (diagnostic.range.start.line + 1)
				];
			}
		}
		if (others != null)
			expect(beside.join(" ") == others.join(" "), '$label: expected $others beside the findings, got $beside');
		expect(found != null && found.join(" ") == expected.join(" "),
			'$label: expected the findings $expected, got $found in ${published.join("\n")}');
	}

	/**
	 * A library (no entry) whose package requires its documentation: the session of its check reports each undocumented public
	 * declaration (E1032) as the check does, of the buffers' text, and none while the module does not type, and the language server
	 * publishes and pulls them from that session; with `--no-server` its own compiler reports the same.
	 */
	static function documentedLibrary(base:String):Void {
		var library = Paths.join([base, "lib"]);
		write(library, "haxeon.toml",
			['version = 1', 'sourceRoots = ["src"]', '[package]', 'name = "lib"', 'documentation = "required"']);
		write(library, "src/lib/Tool.hx", UNDOCUMENTED_TOOL);
		write(library, "src/lib/Uses.hx", USES);
		var tool = Paths.join([library, "src/lib/Tool.hx"]),
			uses = Paths.join([library, "src/lib/Uses.hx"]),
			files = [tool, uses],
			check = [
				"--target=hl",
				"--no-output",
				"--require-docs",
				"--api-source=" + Paths.join([library, "src"]),
				"--root=" + Paths.join([library, "src"]),
				"--stdlib=" + HostFiles.absolutePath("stdlib")
			].concat(files),
			statePath = Paths.join([base, "library.json"]);
		start(statePath);
		var checked = request(statePath, Compile(check));
		expectStatus("the check of an undocumented library", checked, 1);
		expect(checked.messages.join("\n").contains("E1032"),
			'the check reports the missing documentation, got ${checked.messages.join("\n")}');

		expectUndocumented("the session of the library's check", analyze(statePath, check, files, []), tool, 1);
		expectUndocumented("the library's documented module", analyze(statePath, check, files, []), uses, 0);
		expectUndocumented("a buffer that documents the function",
			analyze(statePath, check, files, [overlay(tool, DOCUMENTED_TOOL)]), tool, 0);
		var broken = analyze(statePath, check, files, [overlay(tool, BROKEN_TOOL)]);
		expectErrorAt("a buffer of the library with a type error", broken, tool, BROKEN_TOOL, '"long"');
		expectUndocumented("a buffer of the library with a type error", broken, tool, 0);
		expectUndocumented("the session after the buffers", analyze(statePath, check, files, []), tool, 1);

		write(library, "src/lib/Tool.hx", DOCUMENTED_TOOL);
		expectStatus("the check of the documented library", request(statePath, Compile(check)), 0);
		expectUndocumented("a buffer that removes the documentation",
			analyze(statePath, check, files, [overlay(tool, UNDOCUMENTED_TOOL)]), tool, 1);
		expectStatus("a check after a buffer that removes the documentation", request(statePath, Compile(check)), 0);
		expectUndocumented("the documented library's session", analyze(statePath, check, files, []), tool, 0);

		var protocol = openProject(library, true),
			linkPath = Needed.present(protocol.project.configurations[0].checkSession, "library check session path");
		CompilerClient.linkCheckSession(Paths.directory(Paths.directory(linkPath)), statePath, check);
		var uri = FileUri.fromPath(tool);
		open(protocol, uri, DOCUMENTED_TOOL.join("\n"));
		expectPublished("the language server with the documented file", protocol.analyzePendingDiagnostics(), uri, []);
		expect(served(protocol, "lib.Tool"),
			"a library that requires its documentation is analysed in the check's session");
		expectPublished("the language server with a buffer that removes the documentation",
			change(protocol, uri, 2, UNDOCUMENTED_TOOL.join("\n")), uri, ["E1032"]);
		expect(served(protocol, "lib.Tool"), "the undocumented buffer is analysed in the check's session");
		expectPulled("the language server", protocol, uri, ["E1032"], true);
		expectPublished("the language server with a buffer that documents it again",
			change(protocol, uri, 3, DOCUMENTED_TOOL.join("\n")), uri, []);
		expectPulled("the language server with the documented buffer", protocol, uri, [], true);
		expectStatus("a check while the editor held an undocumented buffer", request(statePath, Compile(check)), 0);

		var local = openProject(library, false);
		open(local, uri, DOCUMENTED_TOOL.join("\n"));
		expectPublished("--no-server with the documented file", local.analyzePendingDiagnostics(), uri, []);
		expectPublished("--no-server with a buffer that removes the documentation",
			change(local, uri, 2, UNDOCUMENTED_TOOL.join("\n")), uri, ["E1032"]);
		expect(!served(local, "lib.Tool"), "--no-server analyses a documented library in the editor's own compiler");
		expectPulled("--no-server", local, uri, ["E1032"], false);
		expectStatus("shutdown of the library's server", request(statePath, Shutdown), 0);
	}

	/**
	 * A check with `--check-root` (a dependency package checked whole alongside the entry) keeps those roots across editor
	 * `Analyze` and `Query` requests so the session neither shrinks and re-expands between LSP and `haxeon check` nor drops
	 * no-return facts of unreachable dependency modules, and a body-only edit uses the fast check path without retyping them.
	 */
	static function checkedPackageRoots(base:String):Void {
		var root = Paths.join([base, "with-check-root"]),
			depSrc = Paths.join([root, "dep", "src"]),
			appSrc = Paths.join([root, "app", "src"]);
		write(root, "dep/src/dep/Used.hx", [
			'package dep;',
			'',
			'class Used {',
			'	/** Greeting helper. */',
			'	public static function greet(n:Int):String',
			'		return "hi " + n;',
			'}',
			''
		]);
		write(root, "dep/src/dep/Extra.hx", [
			'package dep;',
			'',
			'class Extra {',
			'	@:noReturn static function fail(msg:String):Void',
			'		throw new Exception(msg);',
			'',
			'	public static function pick(flag:Bool):Int {',
			'		return switch flag {',
			'			case true: 1;',
			'			case false: fail("nope");',
			'		};',
			'	}',
			'}',
			''
		]);
		var mainLines = [
			'package app;',
			'',
			'import dep.Used;',
			'',
			'class Main {',
			'	public static function render(v:Int):String',
			'		return Used.greet(v);',
			'',
			'	static function main():Void',
			'		trace(render(1));',
			'}',
			''
		];
		write(root, "app/src/app/Main.hx", mainLines);
		var usedFile = Paths.join([depSrc, "dep", "Used.hx"]),
			extraFile = Paths.join([depSrc, "dep", "Extra.hx"]),
			mainFile = Paths.join([appSrc, "app", "Main.hx"]),
			check = [
				"--target=hl",
				"--entry=app.Main",
				"--no-output",
				"--verbosity=detailed",
				"--root=" + depSrc,
				"--root=" + appSrc,
				"--dependency-root=" + depSrc,
				"--check-root=" + depSrc,
				"--stdlib=" + HostFiles.absolutePath("stdlib"),
				usedFile,
				extraFile,
				mainFile
			],
			statePath = Paths.join([root, "server.json"]);
		start(statePath);
		expectStatus("cold check with --check-root", request(statePath, Compile(check)), 0);

		var edited = mainLines.copy();
		edited[9] = '		trace(render(2));';
		var overlays = [overlay(mainFile, edited)];
		expectClean("editor analyze with --check-root", analyze(statePath, check, [mainFile], overlays), [mainFile]);
		var hovered = query(statePath, check, Hover, mainFile, offsetAfter(edited, "Used.gr"), overlays);
		expectText("hover across --check-root package after body edit", hovered.hover, "greet");
		var defined = query(statePath, check, Definition, mainFile, offsetAfter(edited, "Used.gr"),
			overlays).definition;
		expect(defined != null && defined.path == usedFile,
			'definition should resolve to Used.hx, got ${DynamicJson.stringify(defined)}');

		// Save the edited body and run a warm check: the session kept --check-root intact, so zero dependency functions retype.
		write(root, "app/src/app/Main.hx", edited);
		var warm = request(statePath, Compile(check));
		expectStatus("warm check after editor analyze + query with --check-root", warm, 0);
		var summary = warm.messages.join("\n");
		expect(summary.contains("0 functions retyped"),
			'warm check after matching editor overlay should retype 0 functions, got:\n$summary');

		// A fresh body edit saved directly to disk retypes only the edited function, never Extra.pick.
		var edited2 = mainLines.copy();
		edited2[9] = '		trace(render(3));';
		write(root, "app/src/app/Main.hx", edited2);
		var warm2 = request(statePath, Compile(check));
		expectStatus("second warm check with --check-root", warm2, 0);
		var summary2 = warm2.messages.join("\n");
		expect(summary2.contains("1 functions retyped"),
			'body-only edit should retype only 1 function, got:\n$summary2');

		expectStatus("shutdown of --check-root server", request(statePath, Shutdown), 0);
	}

	/** `count` missing-documentation errors (E1032) of `file` in `answer`, each naming the undocumented function. */
	static function expectUndocumented(label:String, answer:Answer, file:String, count:Int):Void {
		var found = [for (diagnostic in errors(answer, file)) if (diagnostic.code == "E1032") diagnostic];
		expect(found.length == count && [
			for (diagnostic in found) if (!diagnostic.message.contains("Tool.answer")) diagnostic
		].length == 0,
			'$label: expected $count E1032 in $file, got ${describe(answer)}');
	}

	/** The codes of what `published` last published for `uri`, which are `codes`. */
	static function expectPublished(label:String, published:Array<String>, uri:String, codes:Array<String>):Void {
		var found:Null<Array<String>> = null;
		for (message in published) {
			var notification:Dynamic = DynamicJson.parse(message);
			if (notification.method == "textDocument/publishDiagnostics" && notification.params.uri == uri) {
				var diagnostics:Array<Dynamic> = notification.params.diagnostics;
				found = [for (diagnostic in diagnostics) ValueText.of(diagnostic.code)];
			}
		}
		expect(found != null && found.join(",") == codes.join(","),
			'$label: expected [${codes.join(",")}] published for $uri, got $found of $published');
	}

	/** The codes of `uri`'s pulled diagnostics, which are `codes`, answered by the check's session when `served`. */
	static function expectPulled(label:String, protocol:LspProtocol, uri:String, codes:Array<String>,
			served:Bool):Void {
		var pulled:Dynamic = ask(label, protocol, "textDocument/diagnostic", 401, {textDocument: {uri: uri}}, served),
			items:Array<Dynamic> = pulled.items;
		expect([for (item in items) ValueText.of(item.code)].join(",") == codes.join(","),
			'$label: expected [${codes.join(",")}] pulled for $uri, got ${DynamicJson.stringify(pulled)}');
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
			character = utf16Of(lines[line], "Util.si") + utf16Length("Util.si"),
			text = lines.join("\n"),
			broken = text.contains(":String = count"),
			typed = served || !broken,
			whole = {
				start: {line: 0, character: 0},
				end: {line: lines.length - 1, character: utf16Length(lines[lines.length - 1])}
			};
		var atCall:Dynamic = {textDocument: {uri: uri}, position: {line: line, character: character}};
		function ask(method:String, id:Int, params:Dynamic):Dynamic {
			var answers = protocol.handle(DynamicJson.stringify({
				jsonrpc: "2.0",
				id: id,
				method: method,
				params: params
			}));
			expect(answers.length == 1, '$label: $method answered ${answers.length} messages');
			var answer:Dynamic = DynamicJson.parse(answers[0]);
			expect(answer.error == null, '$label: $method failed: ${DynamicJson.stringify(answer.error)}');
			expect(protocol.lastQueryServed == served,
				'$label: $method was ${served ? "not " : ""}answered by the check\'s session');
			return answer.result;
		}
		var hover:Dynamic = ask("textDocument/hover", 101, atCall);
		expect(hover != null && ValueText.of(hover.contents.value).contains("size"),
			'$label: the hover names the function, got ${DynamicJson.stringify(hover)}');
		var definition:Dynamic = ask("textDocument/definition", 102, atCall);
		expect(definition != null && definition.uri == FileUri.fromPath(util)
			&& definition.range.start.line == lineOf(UTIL, "function size"),
			'$label: the definition is the function in its file, got ${DynamicJson.stringify(definition)}');
		var completion:Dynamic = ask("textDocument/completion", 103, atCall), items:Array<Dynamic> = completion.items;
		expect(!completesMembers || [for (item in items) item.label].indexOf("size") >= 0,
			'$label: the completion lists the module\'s function, got ${DynamicJson.stringify(completion)}');
		// The editor's own compiler answers document symbols from an analysis that succeeds, and these buffers have an error.
		if (served) {
			var symbols:Array<Dynamic> = ask("textDocument/documentSymbol", 104, atCall);
			expect([for (symbol in symbols) symbol.name].indexOf("main") >= 0,
				'$label: the document symbols list the document\'s function, got ${DynamicJson.stringify(symbols)}');
		}
		var signature:Dynamic = ask("textDocument/signatureHelp", 105, {
			textDocument: {uri: uri},
			position: {line: line, character: utf16Of(lines[line], "Util.size(") + utf16Length("Util.size(")}
		});
		expect(signature != null && ValueText.of(signature.signatures[0].label).contains("size")
			&& signature.activeParameter == 0,
			'$label: the signature help is the called function\'s, got ${DynamicJson.stringify(signature)}');
		var pulled:Dynamic = ask("textDocument/diagnostic", 106, {textDocument: {uri: uri}}),
			pulledItems:Array<Dynamic> = pulled.items,
			errorLines = [for (item in pulledItems) if (item.severity == 1) Math.trunc(item.range.start.line)];
		expect(pulled.kind == "full"
			&& (broken ? errorLines.indexOf(lineOf(lines, ":String = count")) >= 0 : errorLines.length == 0),
			'$label: the pulled diagnostics are the document\'s, got ${DynamicJson.stringify(pulled)}');
		ask("textDocument/codeAction", 107, {textDocument: {uri: uri}, range: whole, context: {diagnostics: []}});
		if (!typed)
			return;
		var countLine = lineOf(lines, "var count"),
			highlights:Array<Dynamic> = ask("textDocument/documentHighlight", 108, {
				textDocument: {uri: uri},
				position: {line: countLine, character: utf16Of(lines[countLine], "count") + 2}
			});
		expect(highlights.length >= 2 && highlights[0].range.start.line == countLine && highlights[0].kind == 3,
			'$label: the highlights of a local start at its declaration, got ${DynamicJson.stringify(highlights)}');
		var tokens:Dynamic = ask("textDocument/semanticTokens/full", 109, {textDocument: {uri: uri}});
		expect(hasToken(tokens.data, line, utf16Of(lines[line], "size"), utf16Length("size")),
			'$label: the semantic tokens span the called function, got ${DynamicJson.stringify(tokens)}');
		var ranged:Dynamic = ask("textDocument/semanticTokens/range", 111, {
			textDocument: {uri: uri},
			range: {start: {line: line, character: 0}, end: {line: line, character: utf16Length(lines[line])}}
		}),
			rangedData:Array<Int> = ranged.data;
		expect(hasToken(rangedData, line, utf16Of(lines[line], "size"), utf16Length("size"))
			&& rangedData.length < cast(tokens.data, Array<Dynamic>).length,
			'$label: the semantic tokens of a line are the line\'s, got ${DynamicJson.stringify(ranged)}');
		var hints:Array<Dynamic> = ask("textDocument/inlayHint", 110, {textDocument: {uri: uri}, range: whole}),
			copyLine = lineOf(lines, "var copy");
		expect([
			for (hint in hints)
				if (hint.label == ": Int" && hint.position.line == copyLine
				&& hint.position.character == utf16Of(lines[copyLine], "copy") + utf16Length("copy")) hint
		].length == 1,
			'$label: the inlay hints type the inferred local, got ${DynamicJson.stringify(hints)}');
	}

	/**
	 * References, rename, workspace symbols, call and type hierarchies, type definitions and workspace diagnostics of the program
	 * whose open document `uri` (at `version`) holds `MAIN`: answered by the check's session when `served`, else by the editor's own
	 * compiler, the same either way.
	 */
	static function expectWorkspaceFeatures(label:String, protocol:LspProtocol, uri:String, version:Int, util:String,
			served:Bool):Void {
		var line = lineOf(MAIN, "Util.size"),
			atCall:Dynamic = {
				textDocument: {uri: uri},
				position: {line: line, character: utf16Of(MAIN[line], "Util.si") + utf16Length("Util.si")}
			},
			utilUri = FileUri.fromPath(util),
			squareUri = FileUri.fromPath(Paths.join([Paths.directory(util), "Square.hx"]));
		var references:Array<Dynamic> = ask(label, protocol, "textDocument/references", 201, {
			textDocument: atCall.textDocument,
			position: atCall.position,
			context: {includeDeclaration: true}
		}, served),
			found = [for (reference in references) reference.uri + ":" + reference.range.start.line];
		std.Comparison.sort(found);
		var wanted = [utilUri + ":" + lineOf(UTIL, "function size"), uri + ":" + line];
		std.Comparison.sort(wanted);
		expect(found.join(" ") == wanted.join(" "),
			'$label: the references are the declaration and the call, got ${DynamicJson.stringify(references)}');

		var prepared:Dynamic = ask(label, protocol, "textDocument/prepareRename", 202, atCall, served);
		expect(prepared != null && prepared.placeholder == "size" && prepared.range.start.line == line,
			'$label: a rename is prepared on the name, got ${DynamicJson.stringify(prepared)}');
		var renamed:Dynamic = ask(label, protocol, "textDocument/rename", 203, {
			textDocument: atCall.textDocument,
			position: atCall.position,
			newName: "measure"
		}, served),
			changes:Array<Dynamic> = renamed.documentChanges,
			byUri:Map<String, Dynamic> = [for (change in changes) change.textDocument.uri => change];
		var mainChange = byUri.get(uri), utilChange = byUri.get(utilUri);
		expect(changes.length == 2 && mainChange != null && utilChange != null
			&& mainChange.textDocument.version == version && utilChange.textDocument.version == null
			&& mainChange.edits[0].newText == "measure" && mainChange.edits[0].range.start.line == line
			&& utilChange.edits[0].range.start.line == lineOf(UTIL, "function size"),
			'$label: the rename edits the open document at its version and the closed file, got ${DynamicJson.stringify(renamed)}');

		var symbols:Array<Dynamic> = ask(label, protocol, "workspace/symbol", 204, {query: "Squ"}, served);
		expect([for (symbol in symbols) if (symbol.name == "Square" && symbol.location.uri == squareUri) symbol].length
			== 1,
			'$label: the workspace symbols include the program\'s class, got ${DynamicJson.stringify(symbols)}');

		var items:Array<Dynamic> = ask(label, protocol, "textDocument/prepareCallHierarchy", 205, atCall, served);
		expect(items != null && items.length == 1 && items[0].name == "size" && items[0].uri == utilUri,
			'$label: a call hierarchy is prepared on the called function, got ${DynamicJson.stringify(items)}');
		var incoming:Array<Dynamic> = ask(label, protocol, "callHierarchy/incomingCalls", 206, {item: items[0]},
			served);
		expect(incoming.length == 1 && incoming[0].from.name == "main" && incoming[0].fromRanges[0].start.line == line,
			'$label: the incoming calls are the caller\'s, got ${DynamicJson.stringify(incoming)}');
		var outgoing:Array<Dynamic> = ask(label, protocol, "callHierarchy/outgoingCalls", 207, {item: incoming[0].from},
			served);
		expect([for (call in outgoing) if (call.to.name == "size") call].length == 1,
			'$label: the outgoing calls of the caller include the function, got ${DynamicJson.stringify(outgoing)}');

		var squareLine = lineOf(MAIN, "function square"),
			atSquare:Dynamic = {
				textDocument: {uri: uri},
				position: {line: squareLine, character: utf16Of(MAIN[squareLine], ":Square") + 3}
			};
		var types:Array<Dynamic> = ask(label, protocol, "textDocument/prepareTypeHierarchy", 208, atSquare, served);
		expect(types != null && types.length == 1 && types[0].name == "Square" && types[0].uri == squareUri,
			'$label: a type hierarchy is prepared on a class, got ${DynamicJson.stringify(types)}');
		var supertypes:Array<Dynamic> = ask(label, protocol, "typeHierarchy/supertypes", 209, {item: types[0]}, served);
		expect(supertypes.length == 1 && supertypes[0].name == "Shape",
			'$label: the supertypes of the class are its interface, got ${DynamicJson.stringify(supertypes)}');
		var subtypes:Array<Dynamic> = ask(label, protocol, "typeHierarchy/subtypes", 210, {item: supertypes[0]},
			served);
		expect(subtypes.length == 1 && subtypes[0].name == "Square",
			'$label: the subtypes of the interface are the class, got ${DynamicJson.stringify(subtypes)}');

		var madeLine = lineOf(MAIN, "return made"),
			typeDefinition:Dynamic = ask(label, protocol, "textDocument/typeDefinition", 211, {
				textDocument: {uri: uri},
				position: {line: madeLine, character: utf16Of(MAIN[madeLine], "made") + 2}
			}, served);
		expect(typeDefinition != null && typeDefinition.uri == squareUri
			&& typeDefinition.range.start.line == lineOf(SQUARE, "class Square"),
			'$label: the type definition of a local is its class, got ${DynamicJson.stringify(typeDefinition)}');

		var report:Dynamic = ask(label, protocol, "workspace/diagnostic", 212, {previousResultIds: []}, served),
			reports:Array<Dynamic> = report.items;
		expect([for (item in reports) if (item.uri == uri && item.kind == "full" && item.version == version) item]
			.length == 1,
			'$label: the workspace diagnostics report the open document, got ${DynamicJson.stringify(report)}');
	}

	/**
	 * Whether the editor's own compiler of `protocol` was made, once, and holds modules with a source file and was configured
	 * (`loaded`), or was never made: it is made and given the workspace only when it answers a request no check session serves
	 * (`LspProtocol.localService`).
	 */
	static function expectLocalModules(label:String, protocol:LspProtocol, loaded:Bool):Void {
		var counted = servicesMade.get(protocol), made = counted == null ? -1 : counted[0];
		expect(made == (loaded ? 1 : 0),
			'$label: the editor\'s own compiler was made $made times, expected ${loaded ? 1 : 0}');
		var service = protocol.made,
			names = service == null
				? [] : [for (name => state in service.compiler.modules) if (state.isSourceFile()) name];
		expect((service != null) == loaded && (names.length > 0) == loaded
			&& (protocol.appliedConfigurationId != null) == loaded,
			'$label: the editor\'s own compiler holds ${names.length} modules${loaded ? ", expected some" : ""}: ${names.join(", ")}');
	}

	/** The editor's own compiler of `protocol`, which answered. */
	static function localCompiler(protocol:LspProtocol):compiler.CompilerBase {
		var service = protocol.made;
		if (service == null)
			throw "the editor's own compiler was never made";
		return service.compiler;
	}

	/**
	 * A document of the project that only an unsaved buffer holds is outside the check's program: the session answers neither its
	 * diagnostics nor its queries, so the editor's own compiler is given the workspace and the buffers then, and answers of the
	 * buffer's text. Closing it leaves the rest served as before.
	 */
	static function outsideTheProgram(protocol:LspProtocol, mainFile:String):Void {
		var extra = Paths.join([Paths.directory(mainFile), "Extra.hx"]), extraUri = FileUri.fromPath(extra);
		open(protocol, extraUri, EXTRA.join("\n"));
		expectPublishedError("a document outside the program", protocol.analyzePendingDiagnostics(), extraUri, EXTRA,
			"return extra");
		expect(!served(protocol, "app.Extra"), "a document outside the check's program is analysed by the editor");
		expectLocalModules("a language server answering a document outside the program", protocol, true);
		var state = localCompiler(protocol).modules.get("app.Extra");
		expect(state != null && state.source.text == EXTRA.join("\n"),
			"the editor's own compiler is given the buffer's text of a document outside the program");
		var line = lineOf(EXTRA, "twice(21)"),
			hover:Dynamic = ask("a document outside the program", protocol, "textDocument/hover", 230, {
				textDocument: {uri: extraUri},
				position: {line: line, character: utf16Of(EXTRA[line], "twice") + 2}
			}, false);
		expect(hover != null && ValueText.of(hover.contents.value).contains("twice(value:Int)")
			&& ValueText.of(hover.contents.value).contains("Twice"),
			'the hover of a function only the buffer declares, got ${DynamicJson.stringify(hover)}');
		protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didClose",
			params: {textDocument: {uri: extraUri}}
		}));
	}

	/**
	 * Folding, selection ranges, formatting and document links of the open document `uri`, which holds `lines`: answered of the
	 * buffer's text alone, by no compiler, whether a session serves the typed queries or not.
	 */
	static function expectSyntaxFeatures(label:String, protocol:LspProtocol, uri:String, lines:Array<String>,
			util:String):Void {
		function answer(method:String, id:Int, params:Dynamic):Dynamic {
			var answers = protocol.handle(DynamicJson.stringify({
				jsonrpc: "2.0",
				id: id,
				method: method,
				params: params
			}));
			expect(answers.length == 1, '$label: $method answered ${answers.length} messages');
			var answer:Dynamic = DynamicJson.parse(answers[0]);
			expect(answer.error == null, '$label: $method failed: ${DynamicJson.stringify(answer.error)}');
			return answer.result;
		}
		var mainLine = lineOf(lines, "function main"),
			folds:Array<Dynamic> = answer("textDocument/foldingRange", 240, {textDocument: {uri: uri}});
		expect([for (fold in folds) if (fold.startLine == mainLine && fold.kind == "region") fold].length == 1,
			'$label: the body of main folds, got ${DynamicJson.stringify(folds)}');
		var countLine = lineOf(lines, "var count"),
			selections:Array<Dynamic> = answer("textDocument/selectionRange", 241, {
				textDocument: {uri: uri},
				positions: [{line: countLine, character: utf16Of(lines[countLine], "count") + 2}]
			}),
			depth = 0,
			selection:Dynamic = selections[0];
		while (selection != null) {
			depth++;
			selection = selection.parent;
		}
		expect(selections.length == 1 && selections[0].range.start.line == countLine && depth >= 4,
			'$label: a selection grows from the name through the body and the function to the file, got ${DynamicJson.stringify(selections)}');
		var edits:Array<Dynamic> = answer("textDocument/formatting", 242, {
			textDocument: {uri: uri},
			options: {tabSize: 4, insertSpaces: false}
		});
		expect(edits.length == 0, '$label: the formatted buffer needs no edit, got ${DynamicJson.stringify(edits)}');
		var importLine = lineOf(lines, "import app.Util"),
			links:Array<Dynamic> = answer("textDocument/documentLink", 243, {textDocument: {uri: uri}});
		expect(links.length == 1 && links[0].target == FileUri.fromPath(util)
			&& links[0].range.start.line == importLine,
			'$label: the import links to its module, got ${DynamicJson.stringify(links)}');
	}

	/** A rename while the open document `uri` holds `lines`, which do not type, fails as content modified. */
	static function expectRenameRefused(label:String, protocol:LspProtocol, uri:String, lines:Array<String>,
			served:Bool):Void {
		var line = lineOf(lines, "Util.size"),
			answers = protocol.handle(DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 220,
				method: "textDocument/rename",
				params: {
					textDocument: {uri: uri},
					position: {line: line, character: utf16Of(lines[line], "Util.si") + utf16Length("Util.si")},
					newName: "measure"
				}
			})),
			answer:Dynamic = DynamicJson.parse(answers[0]);
		expect(answer.error != null && answer.error.code == -32801,
			'$label: a rename of a program that does not type is refused, got ${DynamicJson.stringify(answer)}');
		expect(protocol.lastQueryServed == served,
			'$label: the rename was ${served ? "not " : ""}refused by the session');
	}

	/** `method` with `params` answered without an error, by the check's session when `served`. */
	static function ask(label:String, protocol:LspProtocol, method:String, id:Int, params:Dynamic,
			served:Bool):Dynamic {
		var answers = protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			id: id,
			method: method,
			params: params
		}));
		expect(answers.length == 1, '$label: $method answered ${answers.length} messages');
		var answer:Dynamic = DynamicJson.parse(answers[0]);
		expect(answer.error == null, '$label: $method failed: ${DynamicJson.stringify(answer.error)}');
		expect(protocol.lastQueryServed == served,
			'$label: $method was ${served ? "not " : ""}answered by the check\'s session');
		return answer.result;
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
		var answers = protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 120,
			method: "textDocument/codeAction",
			params: {
				textDocument: {uri: uri},
				range: {
					start: {line: 0, character: 0},
					end: {line: unclosed.length - 1, character: utf16Length(unclosed[unclosed.length - 1])}
				},
				context: {diagnostics: []}
			}
		})),
			answer:Dynamic = DynamicJson.parse(answers[0]),
			actions:Array<Dynamic> = answer.result ?? [];
		expect(protocol.lastQueryServed == served, '$label: the code actions were ${served ? "not " : ""}served');
		var fixes = [for (action in actions) if (action.title == "Close string literal") action];
		expect(fixes.length == 1 && fixes[0].edit.documentChanges[0].textDocument.uri == uri
			&& fixes[0].edit.documentChanges[0].textDocument.version == version
			&& fixes[0].edit.documentChanges[0].edits[0].newText == '"'
			&& fixes[0].diagnostics[0].code == "E0001" && fixes[0].diagnostics[0].range.start.line == at,
			'$label: the unclosed string is fixed, got ${DynamicJson.stringify(answer)}');
	}

	/**
		How many times each protocol `openProject` opened made the editor's own compiler: at most once, and only for a request no
		check session serves.
	 **/
	static final servicesMade:Map<LspProtocol, Array<Int>> = new Map();

	/**
	 * Drives `LspDispatcher` through `initialize`, `didOpen`, debounced delegated diagnostics and an idle pause, verifying that
	 * background workspace indexing never constructs the local `LanguageService` and that parked worker threads are released.
	 */
	static function expectDispatchedDelegationKeepsLocalUnmade(app:String, mainFile:String):Void {
		var made = [0],
			protocol = new LspProtocol("stdlib", () -> {
				made[0]++;
				return new LanguageService("stdlib", null, true);
			}, true),
				responses:Array<String> = [],
				mutex = new std.thread.Mutex();
		servicesMade.set(protocol, made);
		var dispatcher = new LspDispatcher(protocol, message -> {
			mutex.acquire();
			responses.push(message);
			mutex.release();
		}, 64, 20);
		try {
			dispatcher.dispatch(DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 1,
				method: "initialize",
				params: {rootUri: FileUri.fromPath(app)}
			}));
			dispatcher.dispatch(DynamicJson.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didOpen",
				params: {textDocument: {
					uri: FileUri.fromPath(mainFile),
					languageId: "haxe",
					version: 1,
					text: MAIN.join("\n")
				}}
			}));
			var deadline = Clock.unixTime() + 10;
			while (Clock.unixTime() < deadline) {
				mutex.acquire();
				var published =
					responses.any(raw -> DynamicJson.parse(raw).method == "textDocument/publishDiagnostics");
				mutex.release();
				if (published)
					break;
				Clock.sleep(0.01);
			}
			// Let the dispatcher settle past its idle timeout (`LspDispatcher.IDLE_SECONDS`).
			Clock.sleep(0.12);
			expect(!Parallel.hasWorkers(), "an idle dispatched language server releases parked worker threads");
		} catch (error:Exception) {
			dispatcher.finish();
			throw error;
		}
		dispatcher.finish();
		expect(served(protocol), "the dispatched open document is analysed in the check session");
		expect(!protocol.workspaceSymbolsIndexNeedsWork(),
			"a dispatched delegated server does not schedule local workspace indexing");
		expectLocalModules("a dispatched language server whose check session answers", protocol, false);
	}

	static function openProject(app:String, checkSessions:Bool):LspProtocol {
		var made = [0],
			protocol = new LspProtocol("stdlib", () -> {
				made[0]++;
				return new LanguageService("stdlib", null, true);
			}, checkSessions);
		servicesMade.set(protocol, made);
		protocol.enableDeferredDiagnostics();
		var answer = protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 1,
			method: "initialize",
			params: {rootUri: FileUri.fromPath(app)}
		}));
		expect(answer.length == 1 && DynamicJson.parse(answer[0]).error == null, 'initialize failed: $answer');
		expect(protocol.project.configurations.length == 1,
			'the project is configured, got ${protocol.project.errors}');
		return protocol;
	}

	static function open(protocol:LspProtocol, uri:String, text:String):Void
		protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {textDocument: {uri: uri, languageId: "haxe", version: 1, text: text}}
		}));

	/** Edits the document and runs the background pass, returning what it published. */
	static function change(protocol:LspProtocol, uri:String, version:Int, text:String):Array<String> {
		protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {textDocument: {uri: uri, version: version}, contentChanges: [{text: text}]}
		}));
		return protocol.analyzePendingDiagnostics();
	}

	/** Whether the last pass took `module`'s diagnostics from a check session. */
	static function served(protocol:LspProtocol, module = "app.Main"):Bool {
		for (key in protocol.servedDiagnostics.keys())
			if (key.endsWith("\n" + module))
				return true;
		return false;
	}

	static function expectPublishedError(label:String, published:Array<String>, uri:String, lines:Array<String>,
			word:String):Void {
		for (message in published) {
			var notification:Dynamic = DynamicJson.parse(message);
			if (notification.method != "textDocument/publishDiagnostics" || notification.params.uri != uri)
				continue;
			var diagnostics:Array<Dynamic> = notification.params.diagnostics;
			for (diagnostic in diagnostics)
				if (diagnostic.severity == 1 && diagnostic.range.start.line == lineOf(lines, word))
					return;
			throw '$label: no error published on the line with "$word": ${DynamicJson.stringify(diagnostics)}';
		}
		throw '$label: nothing published for $uri: $published';
	}

	static function lineOf(lines:Array<String>, word:String):Int {
		for (index in 0...lines.length)
			if (lines[index].contains(word))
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
		var at = byteOf(lines.join("\n"), word);
		for (diagnostic in errors(answer, file))
			if (diagnostic.start == at)
				return;
		throw '$label: expected an error at offset $at of $file, got ${describe(answer)}';
	}

	static function describe(answer:Answer):String
		return DynamicJson.stringify([for (file => diagnostics in answer.files) {file: file,
			diagnostics: diagnostics}]);

	/** The files under a query store directory with their sizes, sorted. */
	static function storeFiles(directory:String):Array<String> {
		var found:Array<String> = [];
		function walk(path:String):Void
			for (name in HostFiles.readDirectory(path)) {
				var child = Paths.join([path, name]);
				if (HostFiles.isDirectory(child))
					walk(child);
				else
					found.push(child + " " + HostFiles.status(child).size);
			}
		if (HostFiles.exists(directory))
			walk(directory);
		std.Comparison.sort(found);
		return found;
	}

	static function start(statePath:String):Void {
		Thread.spawn("test", () -> cli.CompilerServer.serve(statePath));
		var deadline = Clock.unixTime() + 30;
		while (!HostFiles.exists(statePath) && Clock.unixTime() < deadline)
			Clock.sleep(0.01);
		expect(HostFiles.exists(statePath), "the server must publish its state file");
	}

	static function request(statePath:String, request:CompilerServerRequest):Answer {
		var state = CompilerServerProtocol.decodeState(HostFiles.readText(statePath));
		if (state == null)
			throw "the server's state file does not describe it";
		var socket = TcpStream.connectTo("127.0.0.1", state.port).unwrap();
		socket.setReadTimeout(600).unwrap();
		socket.setWriteTimeout(600).unwrap();
		CompilerServerProtocol.writeRequest(socket, state.token, request);
		var files:Map<String, Array<ServedDiagnostic>> = [],
			messages:Array<String> = [],
			query:Null<EditorAnswer> = null;
		var responses = new CompilerServerResponses(socket);
		while (true)
			switch responses.next() {
				case Message(text) | Diagnostics(text):
					messages.push(text);
				case FileDiagnostics(file, diagnostics):
					files.set(file, diagnostics);
				case QueryAnswer(answer):
					query = answer;
				case Status(code):
					_ = socket.close();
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
		var full = Paths.join([base, path]);
		HostFiles.createDirectory(Paths.directory(full));
		HostFiles.writeText(full, lines.join("\n"));
	}
}
