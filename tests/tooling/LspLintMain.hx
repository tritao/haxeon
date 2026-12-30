import compiler.core.CancellationError;
import compiler.core.CancellationToken;
import compiler.core.DynamicJson;
import compiler.core.Paths;
import compiler.service.LanguageService;
import editor.lsp.ByteOffset;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspLint;
import editor.lsp.LspProtocol;
import lint.ModuleLint;
import lint.TypedLint;
import platform.HostFiles;
import runtime.DynamicAccess;
import runtime.ValueText;
import std.bytes.Bytes;
import std.fs.FileTree;
import std.process.Environment;
import std.time.Clock;
import workspace.FileUri;

/** A token cancelled by the request itself at its check number `at`; never when negative. */
private class StepToken extends CancellationToken {
	public var steps(default, null) = 0;

	final at:Int;

	public function new(at:Int) {
		super();
		this.at = at;
	}

	public override function check():Void {
		if (steps++ == at)
			cancel();
		super.check();
	}
}

class LspLintMain {
	static function main():Void {
		defaultPresetAndUnusedImportFix();
		allPresetAndQuickFixes();
		lintOffDirective();
		shadowedLocalRename();
		incompleteBufferGraceful();
		objectInitializerFixes();
		singleArmSwitchFixes();
		unsafeCastFixes();
		qualityRuleQuickFixes();
		findingsKeptByText();
		cancelledPass();
		registryFindings();
		typedFindings();
		typedFindingsMoved();
		typedRulesTurnedOff();
		throwShownOnce();
		println("PASS: LspLintMain");
	}

	static function defaultPresetAndUnusedImportFix():Void {
		var root = createTempDir("lsp-lint-default");
		try {
			HostFiles.writeText(Paths.join([root, "haxeon.toml"]), '[package]\nname = "demo"\nversion = "0.1.0"\n');
			HostFiles.createDirectory(Paths.join([root, "src"]));
			var filePath = Paths.join([root, "src", "Main.hx"]);
			var uri = FileUri.fromPath(filePath);
			var source =
				"import std.text.StringBuilder;\n\nclass Box {\n\tpublic function new() {}\n}\n\nclass Main {\n\tstatic function main():Void {\n\t\tfinal b = new Box();\n\t\ttrace(b);\n\t}\n}\n";

			var protocol = makeProtocol(root);
			var messages = openDocument(protocol, uri, source);
			var pushed = findPublishedDiagnostics(messages, uri);
			var unusedDiag = findLintDiagnostic(pushed, "unused-imports");
			if (unusedDiag == null)
				throw new Exception("Expected unused-imports in push diagnostics under default preset");
			assertEqual(unusedDiag.source, "haxeon-lint", "unused-imports source");
			assertEqual(unusedDiag.severity, 4, "unused-imports severity should be Hint (4)");
			var unusedTags = unusedDiag.tags;
			assertTrue(unusedTags != null && unusedTags.length == 1 && unusedTags[0] == 1,
				"unused-imports should carry Unnecessary tag [1]");
			assertTrue(findLintDiagnostic(pushed, "redundant-new") == null,
				"redundant-new must not fire under default preset");

			var pulled = pullDiagnostics(protocol, 10, uri);
			assertTrue(findLintDiagnostic(pulled, "unused-imports") != null,
				"Expected unused-imports in pull diagnostics");
			assertTrue(findLintDiagnostic(pulled, "redundant-new") == null,
				"redundant-new must not fire in pull diagnostics under default preset");

			var actions = requestCodeActions(protocol, 11, uri, unusedDiag.range);
			var fix = findQuickFix(actions, "unused-imports");
			assertTrue(fix != null, "Expected quickfix CodeAction for unused-imports");
			var edits = workspaceChangesFor(fix, uri);
			assertTrue(edits.length > 0, "Expected WorkspaceEdit changes for unused-imports");
			var fixed = applyLspEdits(source, uri, filePath, edits);
			assertTrue(!fixed.contains("import std.text.StringBuilder;"),
				"Applying unused-imports quickfix should remove the unused import");
			assertTrue(fixed.contains("class Box"), "Applying unused-imports quickfix should preserve the rest");
		} catch (e:Exception) {
			FileTree.removeAll(root).unwrap();
			throw e;
		}
		FileTree.removeAll(root).unwrap();
	}

	static function allPresetAndQuickFixes():Void {
		var root = createTempDir("lsp-lint-all");
		try {
			HostFiles.writeText(Paths.join([root, "haxeon.toml"]),
				'[package]\nname = "demo-all"\nversion = "0.1.0"\n\n[lint]\npreset = "all"\n');
			HostFiles.createDirectory(Paths.join([root, "src"]));
			var filePath = Paths.join([root, "src", "App.hx"]);
			var uri = FileUri.fromPath(filePath);
			var source = "import std.text.StringBuilder;\n\n"
				+ "class Box {\n"
				+ "\tpublic final value:Int;\n"
				+ "\tpublic function new(value:Int) {\n"
				+ "\t\tthis.value = value;\n"
				+ "\t}\n"
				+ "}\n\n"
				+ "class App {\n"
				+ "\tstatic function parse():Result<Int, String> {\n"
				+ "\t\treturn Ok(1);\n"
				+ "\t}\n\n"
				+ "\tstatic function run():Result<Int, String> {\n"
				+ "\t\tfinal b = new Box(1);\n"
				+ "\t\tfinal n = switch parse() {\n"
				+ "\t\t\tcase Ok(v): v;\n"
				+ "\t\t\tcase Err(e): return Err(e);\n"
				+ "\t\t};\n"
				+ "\t\treturn Ok(b.value + n);\n"
				+ "\t}\n"
				+ "}\n";

			var protocol = makeProtocol(root);
			var messages = openDocument(protocol, uri, source);
			var pushed = findPublishedDiagnostics(messages, uri);

			var unusedDiag = findLintDiagnostic(pushed, "unused-imports");
			var newDiag = findLintDiagnostic(pushed, "redundant-new");
			var tryDiag = findLintDiagnostic(pushed, "result-try");
			if (unusedDiag == null)
				throw new Exception("Expected unused-imports under preset = all");
			if (newDiag == null)
				throw new Exception("Expected redundant-new under preset = all");
			if (tryDiag == null)
				throw new Exception("Expected result-try under preset = all");
			assertEqual(newDiag.severity, 2, "redundant-new severity should be Warning (2)");
			assertEqual(tryDiag.severity, 2, "result-try severity should be Warning (2)");
			assertEqual(newDiag.source, "haxeon-lint", "redundant-new source");
			assertEqual(tryDiag.source, "haxeon-lint", "result-try source");

			var pulled = pullDiagnostics(protocol, 20, uri);
			assertTrue(findLintDiagnostic(pulled, "redundant-new") != null, "Expected redundant-new in pull");
			assertTrue(findLintDiagnostic(pulled, "result-try") != null, "Expected result-try in pull");

			// Quick-fix redundant-new.
			var newActions = requestCodeActions(protocol, 21, uri, newDiag.range);
			var newFix = findQuickFix(newActions, "redundant-new");
			assertTrue(newFix != null, "Expected quickfix CodeAction for redundant-new");
			var afterNewFix = applyLspEdits(source, uri, filePath, workspaceChangesFor(newFix, uri));
			assertTrue(afterNewFix.contains("final b = Box(1);"),
				'Expected redundant-new quickfix to produce "final b = Box(1);", got:\n$afterNewFix');

			// Quick-fix result-try.
			var tryActions = requestCodeActions(protocol, 22, uri, tryDiag.range);
			var tryFix = findQuickFix(tryActions, "result-try");
			assertTrue(tryFix != null, "Expected quickfix CodeAction for result-try");
			var afterTryFix = applyLspEdits(source, uri, filePath, workspaceChangesFor(tryFix, uri));
			assertTrue(afterTryFix.contains("final n = parse()?;"),
				'Expected result-try quickfix to produce "final n = parse()?;", got:\n$afterTryFix');

			// Quick-fix unused-imports.
			var unusedActions = requestCodeActions(protocol, 23, uri, unusedDiag.range);
			var unusedFix = findQuickFix(unusedActions, "unused-imports");
			assertTrue(unusedFix != null, "Expected quickfix CodeAction for unused-imports");
			var afterUnusedFix = applyLspEdits(source, uri, filePath, workspaceChangesFor(unusedFix, uri));
			assertTrue(!afterUnusedFix.contains("import std.text.StringBuilder;"),
				"Expected unused-imports quickfix to remove the import");

			// Unsaved didChange clears fixed lint diagnostics.
			var cleanSource =
				"class Box {\n\tpublic final value:Int;\n\tpublic function new(value:Int) {\n\t\tthis.value = value;\n\t}\n}\n\n"
				+ "class App {\n\tstatic function parse():Result<Int, String> return Ok(1);\n\tstatic function run():Result<Int, String> {\n"
				+ "\t\tfinal b = Box(1);\n\t\tfinal n = parse()?;\n\t\treturn Ok(b.value + n);\n\t}\n}\n";
			var changeMessages = changeDocument(protocol, uri, 2, cleanSource);
			var afterChange = findPublishedDiagnostics(changeMessages, uri);
			assertTrue(findLintDiagnostic(afterChange, "redundant-new") == null,
				"redundant-new should disappear after didChange");
			assertTrue(findLintDiagnostic(afterChange, "result-try") == null,
				"result-try should disappear after didChange");
			assertTrue(findLintDiagnostic(afterChange, "unused-imports") == null,
				"unused-imports should disappear after didChange");
		} catch (e:Exception) {
			FileTree.removeAll(root).unwrap();
			throw e;
		}
		FileTree.removeAll(root).unwrap();
	}

	static function lintOffDirective():Void {
		var root = createTempDir("lsp-lint-off");
		try {
			HostFiles.writeText(Paths.join([root, "haxeon.toml"]),
				'[package]\nname = "demo-off"\nversion = "0.1.0"\n\n[lint]\npreset = "all"\n');
			HostFiles.createDirectory(Paths.join([root, "src"]));
			var filePath = Paths.join([root, "src", "Suppressed.hx"]);
			var uri = FileUri.fromPath(filePath);
			var source = "// @lint:off redundant-new: intentional test\n"
				+ "class Box {\n\tpublic function new() {}\n}\n"
				+ "class Suppressed {\n"
				+ "\tstatic function parse():Result<Int, String> return Ok(1);\n"
				+ "\tstatic function run():Result<Int, String> {\n"
				+ "\t\tfinal b = new Box();\n"
				+ "\t\tfinal n = switch parse() {\n"
				+ "\t\t\tcase Ok(v): v;\n"
				+ "\t\t\tcase Err(e): return Err(e);\n"
				+ "\t\t};\n"
				+ "\t\ttrace(b);\n"
				+ "\t\treturn Ok(n);\n"
				+ "\t}\n"
				+ "}\n";

			var protocol = makeProtocol(root);
			var messages = openDocument(protocol, uri, source);
			var pushed = findPublishedDiagnostics(messages, uri);
			assertTrue(findLintDiagnostic(pushed, "redundant-new") == null,
				"// @lint:off redundant-new must suppress redundant-new");
			assertTrue(findLintDiagnostic(pushed, "result-try") != null,
				"Other rules like result-try should still fire when only redundant-new is off");

			var fullRange = {start: {line: 0, character: 0}, end: {line: 16, character: 0}};
			var actions = requestCodeActions(protocol, 30, uri, fullRange);
			assertTrue(findQuickFix(actions, "redundant-new") == null,
				"Suppressed redundant-new must not offer a quickfix");
			assertTrue(findQuickFix(actions, "result-try") != null,
				"Active result-try must still offer a quickfix");
		} catch (e:Exception) {
			FileTree.removeAll(root).unwrap();
			throw e;
		}
		FileTree.removeAll(root).unwrap();
	}

	static function shadowedLocalRename():Void {
		var root = createTempDir("lsp-lint-shadow");
		try {
			HostFiles.writeText(Paths.join([root, "haxeon.toml"]),
				'[package]\nname = "demo-shadow"\nversion = "0.1.0"\n\n[lint]\npreset = "all"\n');
			HostFiles.createDirectory(Paths.join([root, "src"]));
			var uri = FileUri.fromPath(Paths.join([root, "src", "Shadow.hx"]));
			var source = "function f(x:Int, r:Int):Void {\n\tprintln([x].map(x -> '$x'));\n"
				+ "\tswitch Some(r) {\n\t\tcase Some(r): println(r);\n\t\tdefault:\n\t}\n}\n";
			var protocol = makeProtocol(root);
			assertTrue(findLintDiagnostic(findPublishedDiagnostics(openDocument(protocol, uri, source), uri),
				"shadowed-local") != null, "expected a shadowed-local diagnostic");
			var action = findQuickFix(requestCodeActions(protocol, 50, uri, {
				start: {line: 1, character: 0},
				end: {line: 2, character: 0}
			}), "shadowed-local");
			assertTrue(action != null && action.title == 'Rename to "innerX"', "expected a rename quickfix");
			assertTrue(workspaceChangesFor(action, uri).length == 2, "the rename must edit the parameter and its use");
			assertTrue(findQuickFix(requestCodeActions(protocol, 51, uri, {
				start: {line: 3, character: 0},
				end: {line: 4, character: 0}
			}), "shadowed-local") == null, "a case pattern must not offer a rename");
		} catch (e:Exception) {
			FileTree.removeAll(root).unwrap();
			throw e;
		}
		FileTree.removeAll(root).unwrap();
	}

	static function incompleteBufferGraceful():Void {
		var root = createTempDir("lsp-lint-broken");
		try {
			HostFiles.writeText(Paths.join([root, "haxeon.toml"]),
				'[package]\nname = "demo-broken"\nversion = "0.1.0"\n\n[lint]\npreset = "all"\n');
			HostFiles.createDirectory(Paths.join([root, "src"]));
			var filePath = Paths.join([root, "src", "Broken.hx"]);
			var uri = FileUri.fromPath(filePath);
			var source =
				'class Broken {\n\tstatic function main() {\n\t\tfinal s = "unterminated\n\t\tfinal b = new Box(\n';

			var protocol = makeProtocol(root);
			var messages = openDocument(protocol, uri, source);
			assertTrue(messages.length >= 0, "didOpen on incomplete buffer must not throw");

			var pulled = pullDiagnostics(protocol, 40, uri);
			assertTrue(pulled != null, "Pull diagnostics on incomplete buffer must succeed");

			var actions = requestCodeActions(protocol, 41, uri, {
				start: {line: 0, character: 0},
				end: {line: 4, character: 0}
			});
			assertTrue(actions != null, "codeAction on incomplete buffer must succeed without error");
		} catch (e:Exception) {
			FileTree.removeAll(root).unwrap();
			throw e;
		}
		FileTree.removeAll(root).unwrap();
	}

	static function objectInitializerFixes():Void {
		var rule = "object-initializer";
		withFixes("objinit", rule, (rewrites, untouched) -> {
			rewrites("no arguments", ["final x = new Box();", "x.a = 1;", "x.b = f(2, 3);", "use(x);"],
				["final x = new Box {a = 1, b = f(2, 3)};", "use(x);"]);
			rewrites("constructor arguments, a type and a URL", [
				"var x:Box<Int> = new Box(3);",
				"x.a = 1;",
				'x.url = "http://a"; // stays',
				"x.a = 2;"
			], [
				'var x:Box<Int> = new Box(3) {a = 1, url = "http://a"}; // stays',
				"x.a = 2;"
			]);
			rewrites("a value over several lines", [
				"final x = new Box();",
				"x.a = 1;",
				"x.act = v -> {",
				"\tprint('one",
				"two');",
				"};"
			], [
				"final x = new Box {",
				"\ta = 1,",
				"\tact = v -> {",
				"\t\tprint('one",
				"two');",
				"\t}",
				"};"
			]);
			var long = '"${"".padEnd(60, "w")}"';
			rewrites("a line too long", ["final x = new Box();", 'x.a = $long;', 'x.b = $long;'],
				["final x = new Box {", '\ta = $long,', '\tb = $long', "};"]);
			rewrites("what comes before a reference to the local", [
				"final x = new Box();",
				"x.a = 1;",
				"x.b = 2;",
				"x.c = x.a;"
			], [
				"final x = new Box {a = 1, b = 2};",
				"x.c = x.a;"
			]);

			untouched("one assignment", ["final x = new Box();", "x.a = 1;"]);
			untouched("a reference to the local", ["final x = new Box();", "x.a = 1;", "x.b = f(x);"]);
			untouched("a reference in a closure", ["final x = new Box();", "x.a = 1;", "x.b = () -> x.a;"]);
			untouched("a reference in a string", ["final x = new Box();", "x.a = 1;", "x.b = '${x.a}';"]);
			untouched("a short reference in a string", ["final x = new Box();", "x.a = 1;", "x.b = '$x';"]);
			untouched("a field set twice", ["final x = new Box();", "x.a = 1;", "x.a = 2;"]);
			untouched("a compound assignment", ["final x = new Box();", "x.a = 1;", "x.b += 2;"]);
			untouched("a nested field", ["final x = new Box();", "x.a = 1;", "x.b.c = 2;"]);
			untouched("a comment between", ["final x = new Box();", "x.a = 1;", "// why", "x.b = 2;"]);
			untouched("a comment at a line's end", ["final x = new Box(); // why", "x.a = 1;", "x.b = 2;"]);
			untouched("a comment in the parentheses", ["final x = new Box(/* why */);", "x.a = 1;", "x.b = 2;"]);
			untouched("a comment in a value", ["final x = new Box();", "x.a = 1;", "x.b = /* why */ 2;"]);
			untouched("a conditional", ["final x = new Box();", "x.a = 1;", "#if hl", "x.b = 2;", "#end"]);
			untouched("a scoped local", ["scoped final x = new Box();", "x.a = 1;", "x.b = 2;"]);
			untouched("a local of another type", ["final x:Wrapper = new Box();", "x.a = 1;", "x.b = 2;"]);
			untouched("a dynamic local", ["final x:Dynamic = new Box();", "x.a = 1;", "x.b = 2;"]);
			untouched("an initializer already", ["final x = new Box {c = 3};", "x.a = 1;", "x.b = 2;"]);
		});
	}

	static function singleArmSwitchFixes():Void {
		var rule = "single-arm-switch";
		withFixes("switch", rule, (rewrites, untouched) -> {
			rewrites("an empty default", ["switch o {", "\tcase Some(v): use(v);", "\tdefault:", "}"],
				["if (o is Some(v)) {", "\tuse(v);", "}"]);
			rewrites("an empty case first", [
				"switch (o) {",
				"\tcase None:",
				"\tcase Some(v):",
				"\t\tuse(v);",
				"\t\tdone();",
				"}"
			], [
				"if (o is Some(v)) {",
				"\tuse(v);",
				"\tdone();",
				"}"
			]);
			rewrites("no payload", ["switch o {", "\tcase None: stop(); // why", "\tcase _:", "}"],
				["if (o == None) {", "\tstop(); // why", "}"]);

			untouched("a guard", ["switch o {", "\tcase Some(v) if (v > 2): use(v);", "\tdefault:", "}"]);
			untouched("alternatives", ["switch o {", "\tcase One | Two: use(1);", "\tdefault:", "}"]);
			untouched("a literal", ["switch o {", "\tcase 1: use(1);", "\tdefault:", "}"]);
			untouched("a tuple", ["switch [o, p] {", "\tcase [Some(v), None]: use(v);", "\tdefault:", "}"]);
			untouched("two arms that do something", [
				"switch o {",
				"\tcase Some(v): use(v);",
				"\tcase None: stop();",
				"}"
			]);
			untouched("three arms", ["switch o {", "\tcase One: use(1);", "\tcase Two:", "\tdefault:", "}"]);
			untouched("a value", ["final x = switch o {", "\tcase Some(v): v;", "\tdefault: 1;", "};"]);
			untouched("a comment on the empty arm",
				["switch o {", "\tcase Some(v): use(v);", "\tdefault: // why", "}"]);
			untouched("a conditional", [
				"switch o {",
				"\tcase Some(v):",
				"\t\t#if hl",
				"\t\tuse(v);",
				"\t\t#end",
				"\tdefault:",
				"}"
			]);
			untouched("a comment between two arms that do something", [
				"switch o {",
				"\tcase Some(v): use(v); // why",
				"\tdefault: stop();",
				"}"
			]);
			untouched("a guard before a default that does something", [
				"switch o {",
				"\tcase Some(v) if (v > 2): use(v);",
				"\tdefault: stop();",
				"}"
			]);
		});

		// A `default` that does something is no finding, but converts to an `else` on request.
		withRule("switch-else", rule, (protocol, uri, path) -> {
			var source = method([
				"switch o {",
				"\tcase Some(v): use(v);",
				"\tdefault:",
				"\t\tstop();",
				"}"
			]);
			assertTrue(findLintDiagnostic(findPublishedDiagnostics(openDocument(protocol, uri, source), uri), rule)
				== null,
				"a switch with two arms that do something must not be reported");
			var offered = [
				for (action in requestCodeActions(protocol, 60, uri, {
					start: {line: 4, character: 0},
					end: {line: 4, character: 9}
				}))
					if ((cast action.title:String).startsWith("Convert switch")) action
			];
			assertEqual(offered.length, 1, "the else rewrite is offered once");
			assertEqual(offered[0].title, 'Convert switch to "if (o is Some(v))" with an "else"', "else rewrite title");
			assertTrue(!offered[0].isPreferred && offered[0].diagnostics.length == 0,
				"the else rewrite is only an offer");
			assertEqual(applyLspEdits(source, uri, path, workspaceChangesFor(offered[0], uri)),
				method(["if (o is Some(v)) {", "\tuse(v);", "} else {", "\tstop();", "}"]), "else rewrite");
		});
	}

	static function unsafeCastFixes():Void {
		var rule = "no-unsafe-cast";
		withFixes("cast", rule, (rewrites, untouched) -> {
			rewrites("a whole value", ["final y = (cast x : Foo);"], ["final y = x as? Foo;"]);
			rewrites("an argument", ["use((cast x.y[0] : a.b.Foo), 1);"], ["use(x.y[0] as? a.b.Foo, 1);"]);
			rewrites("part of an expression", ["final y = (cast x : Foo) ?? other;"],
				["final y = (x as? Foo) ?? other;"]);
			rewrites("against return", ["return(cast x : Foo);"], ["return x as? Foo;"]);
			rewrites("a looser operand", ["final y = (cast a ? b : c : Foo);"], ["final y = (a ? b : c) as? Foo;"]);
			rewrites("a nullable type", ["final y = (cast x : Null<Foo>);"], ["final y = x as? Foo;"]);
			rewrites("a nullable local", ["final y:Null<Foo> = cast f(x, 1);"],
				["final y:Null<Foo> = f(x, 1) as? Foo;"]);

			untouched("no type", ["final y = cast x;"], true);
			untouched("a local that is not nullable", ["final y:Foo = cast x;"], true);
			untouched("two locals", ["var y:Null<Foo> = cast x, z = 1;"], true);
			untouched("type arguments", ["final y = (cast x : Array<Int>);"], true);
			untouched("a function type", ["final y = (cast x : Int->Void);"], true);
			untouched("Dynamic", ["final y = (cast x : Dynamic);"], true);
			untouched("a type parameter", ["final y = (cast x : Item);"], true);
			untouched("a typedef of the file", ["final y = (cast x : Shape);"], true);
			untouched("an abstract of the file", ["final y = (cast x : Metres);"], true);
			untouched("an imported abstract", ["final y = (cast x : Length);"], true);
			untouched("a comment", ["final y = (cast x /* why */ : Foo);"], true);
			untouched("the checked casts", ["final y = cast(x, Foo);", "final z = x as? Foo;"]);
		});

		withRule("cast-title", rule, (protocol, uri, _) -> {
			var source = method(["final a = (cast x : Foo);", "final b = (cast x : Null<Foo>);"]);
			openDocument(protocol, uri, source);
			var titles = [for (action in requestCodeActions(protocol, 61, uri, whole(source)))
				if (action.diagnostics.length > 0 && action.diagnostics[0].code == rule) {
					assertTrue(!action.isPreferred, "a safe cast must not be applied unasked");
					(cast action.title:String);
				}];
			assertEqual(titles.join("|"), 'Replace with safe cast "as? Foo" (Null<Foo>: null for another type)|'
				+ 'Replace with safe cast "as? Foo"', "safe cast titles");
		});
	}

	static function whole(source:String):Dynamic
		return {start: {line: 0, character: 0}, end: {line: source.split("\n").length - 1, character: 0}};

	/** A file whose class has one method of the statements `lines`. */
	static function method(lines:Array<String>):String
		return "import units.Length;\n\nclass Sample<Item> {\n\tfunction run() {\n" + [for (line in lines)
			(line == "two');" || line.startsWith("#") ? "" : "\t\t") + line + "\n"].join("")
			+ "\t}\n}\n\ntypedef Shape = {x:Int};\n\nabstract Metres(Float) {}\n";

	/** Runs `test` with a server for a project whose only lint rule is `rule`, and a file of it. */
	static function withRule(name:String, rule:String, test:(LspProtocol, String, String) -> Void):Void {
		var root = createTempDir("lsp-lint-" + name);
		try {
			HostFiles.writeText(Paths.join([root, "haxeon.toml"]),
				'[package]\nname = "demo"\nversion = "0.1.0"\n\n[lint]\nenable = ["$rule"]\ndisable = ["default"]\n');
			HostFiles.createDirectory(Paths.join([root, "src", "units"]));
			HostFiles.writeText(Paths.join([root, "src", "units", "Length.hx"]),
				"package units;\n\nabstract Length(Float) {}\n");
			var path = Paths.join([root, "src", "Sample.hx"]);
			test(makeProtocol(root), FileUri.fromPath(path), path);
		} catch (e:Exception) {
			FileTree.removeAll(root).unwrap();
			throw e;
		}
		FileTree.removeAll(root).unwrap();
	}

	/**
	 * Gives `test` two checks of `rule`'s quick fix on a method body: `rewrites(what, before, after)`, that applying it gives
	 * exactly `after`, and `untouched(what, body, ?reported)`, that nothing is offered, for a finding (`reported`) or none.
	 */
	static function withFixes(name:String, rule:String,
			test:((String, Array<String>, Array<String>) -> Void, (String, Array<String>, ?Bool) -> Void) -> Void):Void
		withRule(name, rule, (protocol, uri, path) -> {
			var version = 1;
			openDocument(protocol, uri, "");
			function lint(source:String):{diagnostic:Null<Dynamic>, actions:Array<Dynamic>} {
				// Pulled: the server does not publish again what an edit leaves as it was.
				changeDocument(protocol, uri, ++version, source);
				return {
					diagnostic: findLintDiagnostic(pullDiagnostics(protocol, 2000 + version, uri), rule),
					actions: [
						for (action in requestCodeActions(protocol, 1000 + version, uri, whole(source)))
							if (findQuickFix([action], rule) != null
							|| (cast action.title: String).startsWith("Convert switch"))
							action
					]
				};
			}
			test((what, before, after) -> {
				var source = method(before), found = lint(source);
				assertTrue(found.diagnostic != null, '$rule: $what must be reported');
				assertEqual(found.actions.length, 1, '$rule: fixes of $what');
				assertEqual(applyLspEdits(source, uri, path, workspaceChangesFor(found.actions[0], uri)), method(after),
					'$rule: $what');
			}, (what, body, ?reported) -> {
				var found = lint(method(body));
				assertEqual(found.diagnostic != null, reported == true, '$rule: whether $what is reported');
				assertEqual(found.actions.length, 0, '$rule: fixes of $what');
			});
		});

	static function makeProtocol(root:String):LspProtocol {
		var protocol = new LspProtocol("stdlib", () -> new LanguageService("stdlib"), false);
		var init = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 1,
			method: "initialize",
			params: {
				rootUri: FileUri.fromPath(root),
				capabilities: {}
			}
		}));
		assertTrue(init.error == null, "initialize should succeed");
		return protocol;
	}

	static function openDocument(protocol:LspProtocol, uri:String, text:String):Array<Dynamic> {
		var raw = protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: uri,
					languageId: "haxe",
					version: 1,
					text: text
				}
			}
		}));
		return [for (msg in raw) DynamicJson.parse(msg)];
	}

	static function changeDocument(protocol:LspProtocol, uri:String, version:Int, text:String):Array<Dynamic> {
		var raw = protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {
				textDocument: {uri: uri, version: version},
				contentChanges: [{text: text}]
			}
		}));
		return [for (msg in raw) DynamicJson.parse(msg)];
	}

	static function pullDiagnostics(protocol:LspProtocol, id:Int, uri:String):Array<Dynamic> {
		var res = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: id,
			method: "textDocument/diagnostic",
			params: {textDocument: {uri: uri}}
		}));
		assertTrue(res.error == null, 'textDocument/diagnostic failed: ${DynamicJson.stringify(res)}');
		assertEqual(res.result.kind, "full", "Expected full diagnostic report");
		return cast res.result.items;
	}

	/**
	 * A text is linted once, for its diagnostics and the code actions of every position the cursor moves to; an edit of any
	 * document, a file or manifest that changes on disk, and closing the document lint again, and what is kept is bounded.
	 */
	static function findingsKeptByText():Void {
		var root = createTempDir("lsp-lint-cache");
		try {
			var manifest = Paths.join([root, "haxeon.toml"]),
				source = "import std.text.StringBuilder;\n\nclass Main {}\n",
				path = Paths.join([root, "src", "Main.hx"]),
				uri = FileUri.fromPath(path),
				otherUri = FileUri.fromPath(Paths.join([root, "src", "Other.hx"]));
			HostFiles.createDirectory(Paths.join([root, "src"]));
			HostFiles.writeText(manifest, '[package]\nname = "demo"\n');
			HostFiles.writeText(path, source);
			var protocol = makeProtocol(root),
				lint = @:privateAccess protocol.lint,
				everywhere = whole(source),
				id = 5000;
			function analysesOf(work:() -> Void):Int {
				var before = lint.analyses;
				work();
				return lint.analyses - before;
			}
			function unusedImports():Int
				return [
					for (action in requestCodeActions(protocol, id++, uri, everywhere))
						if (findQuickFix([action], "unused-imports") != null) action
				].length;
			openDocument(protocol, uri, source);
			assertEqual(analysesOf(() -> for (_ in 0...5) assertEqual(unusedImports(), 1, "the unused import's fix")),
				0,
				"moving the cursor over a linted text");
			assertEqual(analysesOf(() -> pullDiagnostics(protocol, id++, uri)), 0,
				"pulling a linted text's diagnostics");

			changeDocument(protocol, uri, 2, "\n\nclass Main {}\n");
			assertEqual(unusedImports(), 0, "fixes once the edit removed the import");
			changeDocument(protocol, uri, 3, source);
			assertEqual(unusedImports(), 1, "fixes once the import is back");

			// What another document or a manifest says may change what is found in this one.
			assertEqual(analysesOf(() -> {
				openDocument(protocol, otherUri, "class Other {}\n");
				unusedImports();
			}), 2, "a document and another that was opened");
			assertEqual(analysesOf(() -> for (_ in 0...3) {
				unusedImports();
				requestCodeActions(protocol, id++, otherUri, whole("class Other {}\n"));
			}), 0, "two documents side by side");
			HostFiles.writeText(manifest, '[package]\nname = "demo"\n\n[lint]\ndisable = ["unused-imports"]\n');
			protocol.handle(LspTestSupport.watchedFileMessage(FileUri.fromPath(manifest), 2));
			assertEqual(unusedImports(), 0, "fixes once the manifest turned the rule off");

			for (closed in [uri, otherUri])
				protocol.handle(DynamicJson.stringify({
					jsonrpc: "2.0",
					method: "textDocument/didClose",
					params: {textDocument: {uri: closed}}
				}));
			assertEqual(@:privateAccess lint.cached.length, 0, "texts kept once every document is closed");
			for (index in 0...40)
				lint.findings(new LspDocument('file:///many/M$index.hx', '/many/M$index.hx', 1, source));
			assertTrue(@:privateAccess lint.cached.length <= 16, "the texts kept are bounded");
		} catch (e:Exception) {
			_ = FileTree.removeAll(root);
			throw e;
		}
		_ = FileTree.removeAll(root);
	}

	/**
	 * A pass cancelled at any of its steps gives up with `CancellationError`, and what is asked after it is found whole: nothing of
	 * the pass given up is kept.
	 */
	static function cancelledPass():Void {
		var root = createTempDir("lsp-lint-cancel");
		try {
			var source = "import std.text.StringBuilder;\n\nclass Main {\n\tstatic function main():Void {\n"
				+ "\t\tvar box = new Main();\n\t\ttrace(box == null ? null : box);\n\t}\n}\n",
				path = Paths.join([root, "src", "Main.hx"]),
				uri = FileUri.fromPath(path);
			HostFiles.createDirectory(Paths.join([root, "src"]));
			HostFiles.writeText(Paths.join([root, "haxeon.toml"]),
				'[package]\nname = "demo"\n\n[lint]\npreset = "all"\n');
			HostFiles.writeText(path, source);
			var document = new LspDocument(uri, path, 1, source),
				expected = DynamicJson.stringify(new LspLint("stdlib").findings(document)),
				counting = new StepToken(-1);
			var counted = new LspLint("stdlib");
			counted.findings(document, counting);
			var active = @:privateAccess counted.rulesOf(document).syntax.length;
			assertTrue(active > 10 && counting.steps > active,
				'a pass can be cancelled before each of its $active rules, not at ${counting.steps} steps');
			for (step in 0...counting.steps) {
				var lint = new LspLint("stdlib"), cancelled = false;
				try
					lint.findings(document, new StepToken(step))
				catch (_:CancellationError)
					cancelled = true;
				assertTrue(cancelled, 'a pass cancelled at step $step ended');
				assertEqual(@:privateAccess lint.cached.length, 0, 'findings kept of a pass cancelled at step $step');
				assertEqual(DynamicJson.stringify(lint.findings(document)), expected,
					'findings after one cancelled at step $step');
			}
			// What is known already is answered to a request cancelled meanwhile, as it costs nothing.
			var lint = new LspLint("stdlib");
			lint.findings(document);
			assertEqual(DynamicJson.stringify(lint.findings(document, new StepToken(0))), expected, "kept findings");
			assertEqual(lint.analyses, 1, "passes over a linted text");

			// Diagnostics given up while they lint are published by the pass after.
			var protocol = makeProtocol(root);
			protocol.enableDeferredDiagnostics();
			openDocument(protocol, uri, source);
			@:privateAccess protocol.lint.beforeRules = () -> protocol.cancelPendingDiagnostics();
			assertEqual(protocol.analyzePendingDiagnostics().length, 0, "publications of a pass given up");
			assertTrue(protocol.hasPendingDiagnostics(), "a pass given up is to be done again");
			@:privateAccess protocol.lint.beforeRules = null;
			var published = findPublishedDiagnostics([
				for (message in protocol.analyzePendingDiagnostics()) DynamicJson.parse(message)
			], uri);
			assertTrue(findLintDiagnostic(published, "unused-imports") != null, "the lint of the pass after");
		} catch (e:Exception) {
			_ = FileTree.removeAll(root);
			throw e;
		}
		_ = FileTree.removeAll(root);
	}

	static function qualityRuleQuickFixes():Void {
		var root = createTempDir("lsp-lint-quality");
		try {
			HostFiles.writeText(Paths.join([root, "haxeon.toml"]),
				'[package]\nname = "demo-quality"\nversion = "0.1.0"\n\n[lint]\nenable = ["prefer-null-coalesce", "prefer-safe-navigation", "prefer-inline-final", "orphaned-doc-comment", "unused-parameter"]\n');
			HostFiles.createDirectory(Paths.join([root, "src"]));
			var filePath = Paths.join([root, "src", "Quality.hx"]);
			var uri = FileUri.fromPath(filePath);
			var source = [
				'/** Orphaned doc. */',
				'/** Attached doc. */',
				'class Quality {',
				'\tpublic static inline var LIMIT = 10;',
				'\tstatic function f(a:Null<String>, unused:Int):String {',
				'\t\tfinal x = a == null ? "def" : a;',
				'\t\tfinal n = a == null ? null : a.length;',
				'\t\treturn x + Std.string(n);',
				'\t}',
				'}',
				''
			].join("\n");

			var protocol = makeProtocol(root);
			var messages = openDocument(protocol, uri, source);
			var pushed = findPublishedDiagnostics(messages, uri);
			var coalesceDiag = findLintDiagnostic(pushed, "prefer-null-coalesce");
			var safeNavDiag = findLintDiagnostic(pushed, "prefer-safe-navigation");
			var inlineFinalDiag = findLintDiagnostic(pushed, "prefer-inline-final");
			if (coalesceDiag == null)
				throw new Exception("Expected prefer-null-coalesce diagnostic in LSP");
			if (safeNavDiag == null)
				throw new Exception("Expected prefer-safe-navigation diagnostic in LSP");
			if (inlineFinalDiag == null)
				throw new Exception("Expected prefer-inline-final diagnostic in LSP");
			assertTrue(findLintDiagnostic(pushed, "orphaned-doc-comment") != null,
				"Expected orphaned-doc-comment diagnostic in LSP");
			assertTrue(findLintDiagnostic(pushed, "unused-parameter") != null,
				"Expected unused-parameter diagnostic in LSP");

			var coalesceActions = requestCodeActions(protocol, 90, uri, coalesceDiag.range);
			var coalesceFix = findQuickFix(coalesceActions, "prefer-null-coalesce");
			if (coalesceFix == null)
				throw new Exception("Expected quickfix for prefer-null-coalesce");
			var fixedCoalesce = applyLspEdits(source, uri, filePath, workspaceChangesFor(coalesceFix, uri));
			assertTrue(fixedCoalesce.contains('a ?? "def"'), "Expected prefer-null-coalesce quickfix rewrite");

			var safeNavActions = requestCodeActions(protocol, 91, uri, safeNavDiag.range);
			var safeNavFix = findQuickFix(safeNavActions, "prefer-safe-navigation");
			if (safeNavFix == null)
				throw new Exception("Expected quickfix for prefer-safe-navigation");
			var fixedSafeNav = applyLspEdits(source, uri, filePath, workspaceChangesFor(safeNavFix, uri));
			assertTrue(fixedSafeNav.contains("a?.length"), "Expected prefer-safe-navigation quickfix rewrite");

			var inlineFinalActions = requestCodeActions(protocol, 92, uri, inlineFinalDiag.range);
			var inlineFinalFix = findQuickFix(inlineFinalActions, "prefer-inline-final");
			if (inlineFinalFix == null)
				throw new Exception("Expected quickfix for prefer-inline-final");
			var fixedInline = applyLspEdits(source, uri, filePath, workspaceChangesFor(inlineFinalFix, uri));
			assertTrue(fixedInline.contains("static inline final LIMIT = 10;"),
				"Expected prefer-inline-final quickfix rewrite");
		} catch (e:Exception) {
			FileTree.removeAll(root).unwrap();
			throw e;
		}
		FileTree.removeAll(root).unwrap();
	}

	/** One text with a finding of most ways a rule of `LintRegistry` is shown, and what the editor shows of each. */
	static final SHOWN = [
		"package app;",
		"",
		"import std.text.StringBuilder;",
		"import app.Other;",
		"",
		"/** Orphaned. */",
		"/** Attached. */",
		"class Shown {",
		"\tpublic static inline var LIMIT = 10;",
		"\tpublic static var shared = 0;",
		"\tpublic var size(get, null):Int;",
		"\tvar name:String;",
		"",
		"\tpublic function new(name:String) {",
		"\t\tthis.name = name;",
		"\t}",
		"",
		"\tfunction get_size():Int",
		"\t\treturn 1;",
		"",
		"\tfunction run(items:Array<Int>, given:Null<String>, unused:Int, value:Any):Int {",
		"\t\tvar first = 1, second = 2;",
		"\t\titems.resize(0);",
		"\t\tfinal text = given == null ? \"none\" : given;",
		"\t\tfinal made:Shown = cast value;",
		"\t\tfinal same = first == 1 ? second : second;",
		"\t\tif (first > second) first = 3;",
		"\t\tfinal has = items.indexOf(1) >= 0 || first > 1 && second > 1;",
		"\t\titems.map(function(item) return item + 1);",
		"\t\tfor (item in items) {",
		"\t\t\tfinal text = item;",
		"\t\t\ttrace(text);",
		"\t\t}",
		"\t\tif (has) {",
		"\t\t\treturn 1;",
		"\t\t} else {",
		"\t\t\ttrace(text, new Shown(\"a\"), made, same);",
		"\t\t}",
		"\t\treturn 2;",
		"\t}",
		"}",
		""
	];

	/** The rule, the first line of the text marked, the fix's title and what it writes, in the order shown. */
	static final SHOWN_FINDINGS:Array<String> = [
		"import-order ~ import std.text.StringBuilder; ~ Sort imports ~ import app.Other;\nimport std.text.StringBuilder;",
		"unused-imports ~ import std.text.StringBuilder; ~ Remove unused import std.text.StringBuilder ~ ",
		"orphaned-doc-comment ~ / ~  ~ ",
		"prefer-inline-final ~ var ~ Replace \"var\" with \"final\" ~ final",
		"shared-mutable-static ~ shared ~  ~ ",
		"legacy-property ~ var size(get, null) ~  ~ ",
		"constructor-params ~ var name:String; ~ Promote \"name\" to constructor parameter ~ ||var ",
		"unused-parameter ~ u ~  ~ ",
		"single-declarator-per-var ~ var first = 1,  ~ Split into one variable per declaration ~ ;\n\t\tvar ",
		"resize-to-empty ~ resize ~ Replace \"resize(0)\" with \"truncate(0)\" ~ truncate",
		"prefer-null-coalesce ~ given == null ? \"none\" : given ~ Replace with \"given ?? \"none\"\" ~ given ?? \"none\"",
		"no-unsafe-cast ~ cast value ~  ~ ",
		"duplicate-branch ~ f ~  ~ ",
		"prefer-stdlib-methods ~ items.indexOf(1) >= 0 ~ Replace with \"items.contains(1)\" ~ items.contains(1)",
		"mixed-logical-operators ~ first > 1 && second > 1 ~ Add clarifying parentheses ~ (first > 1 && second > 1)",
		"function-lambda ~ function(item) return  ~ Convert to arrow lambda ~ item -> ",
		"shadowed-local ~ text ~ Rename to \"innerText\" ~ innerText|innerText",
		"redundant-else-after-jump ~ else { ~ Remove redundant \"else\" ~ \n\t\ttrace(text, new Shown(\"a\"), made, same);",
		"redundant-new ~ new ~ Remove redundant \"new\" ~ "
	];

	/** The rules `haxeon lint` runs say of a text what the editor always showed of it, and what to call the fix. */
	static function registryFindings():Void {
		var root = createTempDir("lsp-lint-registry");
		try {
			var path = Paths.join([root, "src", "app", "Shown.hx"]), source = SHOWN.join("\n");
			HostFiles.createDirectory(Paths.directory(path));
			HostFiles.writeText(Paths.join([root, "haxeon.toml"]),
				'[package]\nname = "app"\n\n[lint]\npreset = "strict"\nenable = ["object-initializer", '
				+ '"shared-mutable-static", "single-declarator-per-var", "unused-parameter"]\n');
			HostFiles.writeText(path, source);
			var document = new LspDocument(FileUri.fromPath(path), path, 1, source),
				shown = [for (finding in new LspLint("stdlib").findings(document))
					[
						finding.rule,
						document.snapshot.slice(finding.start, finding.end).split("\n")[0],
						finding.fixTitle ?? "",
						[for (edit in finding.edits) edit.newText].join("|")
					].join(" ~ ")];
			if (Environment.variable("LSP_LINT_SHOW") != null)
				for (line in shown)
					println(DynamicJson.stringify(line));
			assertEqual(shown.join("\n"), SHOWN_FINDINGS.join("\n"), "what the editor shows of the registry's rules");
		} catch (e:Exception) {
			_ = FileTree.removeAll(root);
			throw e;
		}
		_ = FileTree.removeAll(root);
	}

	/** A finding of each rule of `ModuleLint`, on the line the comment beside it names the rule on. */
	static final TYPED_SOURCE = [
		"package app;",
		"",
		"import app.Handle;",
		"import std.thread.Mutex;",
		"",
		"typedef Point = {x:Int};",
		"",
		"class Holder implements std.Disposable {",
		"\tfinal handle:Handle = new Handle(); // undisposed-field",
		"\tstatic final kept:Handle = new Handle(); // shared-mutable-static",
		"",
		"\tpublic function new() {}",
		"",
		"\tpublic function dispose():Void {",
		"\t\ttrace(1);",
		"\t}",
		"}",
		"",
		"function maybe():Null<Result<Int, String>>",
		"\treturn Ok(1);",
		"",
		"function main():Void {",
		"\tvar loose; // unbound-local",
		"\tmaybe(); // discarded-result",
		"\tfinal open = new Handle(); // unclosed-disposable",
		"}",
		"",
		"function other(point:Point, mutex:Mutex):Int {",
		"\tpoint.x = 2; // no-typedef-mutation",
		"\tmutex.acquire(); // mutex-defer-release",
		"\tif (point.x > 3)",
		"\t\tthrow 3; // throw-non-exception",
		"\treturn point.x;",
		"}",
		""
	];

	static final HANDLE = [
		"package app;",
		"",
		"class Handle implements std.Disposable {",
		"\tpublic var uses = 0;",
		"\tpublic function new() {}",
		"\tpublic function dispose():Void uses = 0;",
		"}",
		""
	];

	/** A project whose rules are `ModuleLint.RULES` by its workspace's default, with `Handle` and `source` as `Main` on disk. */
	static function typedProject(source:String, manifest = "", workspace = ""):{root:String, path:String, uri:String} {
		var root = createTempDir("lsp-lint-typed"),
			path = Paths.join([root, "app", "src", "app", "Main.hx"]);
		HostFiles.createDirectory(Paths.directory(path));
		HostFiles.writeText(Paths.join([root, "demo.workspace.toml"]),
			'version = 1\nmembers = ["app"]\n\n[defaults.lint]\nenable = ['
			+ [for (rule in ModuleLint.RULES) '"$rule"'].join(", ") + ']\ndisable = ["default"]\n$workspace');
		HostFiles.writeText(Paths.join([root, "app", "haxeon.toml"]),
			'version = 1\nentry = "app.Main"\nsourceRoots = ["src"]\ncompat = ["haxe"]\n\n[package]\nname = "app"\n$manifest');
		HostFiles.writeText(Paths.join([root, "app", "src", "app", "Handle.hx"]), HANDLE.join("\n"));
		HostFiles.writeText(path, source);
		return {root: root, path: path, uri: FileUri.fromPath(path)};
	}

	/** The lint findings among `diagnostics`, as `rule:line` from the first line on. */
	static function lintLines(diagnostics:Array<Dynamic>):Array<String>
		return [
			for (diagnostic in diagnostics)
				if (diagnostic.source == "haxeon-lint") '${diagnostic.code}:${diagnostic.range.start.line + 1}'
		];

	/** What `lintLines` is of `lines`, by their comments. */
	static function commentedLines(lines:Array<String>):Array<String>
		return [for (index in 0...lines.length) {
			var parts = lines[index].splitOnce("// ");
			if (parts != null) '${parts.after}:${index + 1}';
		}];

	static function same(actual:Array<String>, expected:Array<String>, message:String):Void {
		var left = actual.copy(), right = expected.copy();
		std.Comparison.sort(left);
		std.Comparison.sort(right);
		assertEqual(left.join("\n"), right.join("\n"), message);
	}

	/**
	 * The typed rules show in an open document as it is typed, where `haxeon lint` reports them and in its words, and an edit
	 * brings them up to date by what the analysis typed for it: nothing of the module beside it is typed again.
	 */
	static function typedFindings():Void {
		var lines = TYPED_SOURCE.copy(), project = typedProject(lines.join("\n"));
		try {
			var protocol = makeProtocol(project.root),
				lint = @:privateAccess protocol.lint,
				uri = project.uri,
				version = 1;
			function edited():Array<Dynamic>
				return findPublishedDiagnostics(changeDocument(protocol, uri, ++version, lines.join("\n")), uri);
			var opened = findPublishedDiagnostics(openDocument(protocol, uri, lines.join("\n")), uri);
			same(lintLines(opened), commentedLines(lines), "the typed rules of an opened document");
			var pulled = pullDiagnostics(protocol, 7000, uri);
			same(lintLines(pulled), commentedLines(lines), "the typed rules of pulled diagnostics");
			for (rule in ModuleLint.RULES) {
				var reported = TypedLint.find(rule, [project.path], "/").lines,
					shown = findLintDiagnostic(opened, rule);
				assertEqual(reported.join("\n"),
					shown == null ? "" : '${project.path}:${shown.range.start.line + 1}: ${shown.message}',
					'what haxeon lint says of $rule');
			}

			// Nothing is found again until something changes.
			var before = lint.typedAnalyses;
			for (index in 0...4)
				pullDiagnostics(protocol, 7001 + index, uri);
			assertEqual(lint.typedAnalyses, before, "typed rules run for a document already linted");

			var modules = @:privateAccess protocol.localService().compiler.modules,
				handle = modules.get("app.Handle");
			if (handle == null)
				throw "app.Handle is not loaded";
			var typed = handle.units.versionStamp();

			// A body typed alone: the finding goes, one it moves is moved, and one it adds is shown.
			lines[lines.indexOf("\tmaybe(); // discarded-result")] = "\t_ = maybe();";
			same(lintLines(edited()), commentedLines(lines), "once the Result is dropped explicitly");
			lines.insert(lines.indexOf("\t_ = maybe();"), "\tmaybe(); // discarded-result");
			same(lintLines(edited()), commentedLines(lines), "once a line above is written");
			// `dispose()` is read as it is written now, though its class is not declared again.
			lines[lines.indexOf("\t\ttrace(1);")] = "\t\thandle.dispose();";
			lines[8] = "\tfinal handle:Handle = new Handle();";
			same(lintLines(edited()), commentedLines(lines), "once dispose() disposes of the field");
			lines[lines.indexOf("\t\thandle.dispose();")] = "\t\ttrace(1);\n\t\ttrace(2);";
			lines = lines.join("\n").split("\n");
			lines[8] = "\tfinal handle:Handle = new Handle(); // undisposed-field";
			same(lintLines(edited()), commentedLines(lines), "once it no longer does");

			// An error in one body leaves what is found in the others.
			var broken = lines.indexOf("\tvar loose; // unbound-local");
			lines.insert(broken, "\tvar wrong:Int = \"text\";");
			var beside = lintLines(edited());
			for (rule in ["no-typedef-mutation", "mutex-defer-release", "throw-non-exception"])
				assertTrue(beside.contains(commentedLines(lines).find(line -> line.startsWith(rule))
					?? rule), 'no $rule beside an error, got $beside');
			lines.splice(broken, 1);
			same(lintLines(edited()), commentedLines(lines), "once the error is gone");
			var after = modules.get("app.Handle");
			assertTrue(after != null && after.units.versionStamp() == typed, "an edit of Main types Handle again");

			// A pass can be given up between two typed rules, and keeps nothing.
			lint.invalidate();
			var document = @:privateAccess protocol.documents.get(uri),
				local = @:privateAccess protocol.localService(),
				state = local.compiler.modules.get("app.Main");
			if (state == null)
				throw "app.Main is not loaded";
			var counting = new StepToken(-1);
			lint.typedFindings(document, local.compiler, state, counting);
			assertTrue(counting.steps >= ModuleLint.RULES.length, "a check before each typed rule");
			for (step in 0...counting.steps) {
				lint.invalidate();
				var cancelled = false;
				try
					lint.typedFindings(document, local.compiler, state, new StepToken(step))
				catch (_:CancellationError)
					cancelled = true;
				assertTrue(cancelled, 'typed rules cancelled at step $step ended');
				assertEqual(@:privateAccess lint.cachedTyped.length, 0, "typed findings kept of a pass given up");
			}
		} catch (e:Exception) {
			_ = FileTree.removeAll(project.root);
			throw e;
		}
		_ = FileTree.removeAll(project.root);
	}

	/** An edit types few of the bodies it only moves: what is found in the rest is where they are now, not where they were. */
	static function typedFindingsMoved():Void {
		var lines = ["package app;", "", "function main():Void {", "\ttrace(0);", "}", ""];
		for (index in 0...150) {
			lines.push('function f$index():Int {');
			lines.push('\tthrow "text$index"; // throw-non-exception');
			lines.push("}");
		}
		lines.push("class Statics {");
		lines.push("\tstatic final kept:Array<Int> = [1]; // shared-mutable-static");
		lines.push("}");
		var project = typedProject(lines.join("\n"));
		try {
			var protocol = makeProtocol(project.root);
			same(lintLines(findPublishedDiagnostics(openDocument(protocol, project.uri, lines.join("\n")),
				project.uri)), commentedLines(lines), "a long document");
			for (version in 2...5) {
				lines.insert(3, '\ttrace($version);');
				same(lintLines(findPublishedDiagnostics(changeDocument(protocol, project.uri, version,
					lines.join("\n")),
					project.uri)), commentedLines(lines), 'a long document moved by edit $version');
			}
		} catch (e:Exception) {
			_ = FileTree.removeAll(project.root);
			throw e;
		}
		_ = FileTree.removeAll(project.root);
	}

	/** A manifest, the workspace, or the file itself turns a typed rule off for a document, and the others stay. */
	static function typedRulesTurnedOff():Void {
		function shown(source:Array<String>, manifest:String, workspace:String):Array<String> {
			var text = source.join("\n"), project = typedProject(text, manifest, workspace), found:Array<String>;
			try
				found = lintLines(findPublishedDiagnostics(openDocument(makeProtocol(project.root), project.uri, text),
					project.uri))
			catch (e:Exception) {
				_ = FileTree.removeAll(project.root);
				throw e;
			}
			_ = FileTree.removeAll(project.root);
			return found;
		}
		function without(lines:Array<String>, rules:Array<String>):Array<String>
			return commentedLines(lines).filter(line -> !rules.contains(line.split(":")[0]));
		var lines = TYPED_SOURCE;
		same(shown(lines, '\n[lint]\ndisable = ["discarded-result", "shared-mutable-static"]\n', ""),
			without(lines, ["discarded-result", "shared-mutable-static"]), "rules the manifest disables");
		same(shown(lines, "",
			'\n[lint.excludeFilesByRule]\nno-typedef-mutation = ["app/src/app/Main.hx"]\nunbound-local = ["Handle.hx"]\n'),
			without(lines, ["no-typedef-mutation"]), "a rule the workspace leaves the file out of");
		same(shown(lines, "", '\n[lint]\nexcludeFiles = ["Main.hx"]\n'), [], "a file the workspace does not lint");
		var off = lines.copy();
		off.insert(1, "");
		off[2] = "@lint:off throw-non-exception: a count";
		off[2] = "// " + off[2];
		off.insert(3, "// @lint:off undisposed-field");
		same(shown(off, "", ""),
			without(off,
			["throw-non-exception", "undisposed-field"]).filter(line -> !line.startsWith("@lint")),
			"rules the file turns off");
	}

	/**
	 * The compiler's `W1010` and the `throw-non-exception` finding are one diagnostic of a `throw`: the finding, unless the
	 * warning is raised to an error. With the rule off, by the manifest or by the file, the warning is left.
	 */
	static function throwShownOnce():Void {
		function shown(source:Array<String>, manifest:String):Array<String> {
			var text = source.join("\n"), project = typedProject(text, manifest), found:Array<String> = [];
			try {
				var protocol = makeProtocol(project.root),
					pushed = findPublishedDiagnostics(openDocument(protocol, project.uri, text), project.uri),
					pulled = pullDiagnostics(protocol, 7100, project.uri);
				for (diagnostics in [pushed, pulled])
					found.push([
						for (diagnostic in diagnostics)
							if (diagnostic.code == "W1010" || diagnostic.code == "throw-non-exception")
							'${diagnostic.source}:${diagnostic.code}:${diagnostic.severity}'
					].join(" "));
			} catch (e:Exception) {
				_ = FileTree.removeAll(project.root);
				throw e;
			}
			_ = FileTree.removeAll(project.root);
			assertEqual(found[1], found[0], "pulled and published diagnostics of a throw");
			return found;
		}
		var lint = "haxeon-lint:throw-non-exception:2", warning = "haxeon:W1010:2";
		assertEqual(shown(TYPED_SOURCE, "")[0], lint, "the finding stands in for W1010");
		assertEqual(shown(TYPED_SOURCE, '\n[lint]\ndisable = ["throw-non-exception"]\n')[0], warning,
			"W1010 without the rule");
		assertEqual(shown(["// @lint:off throw-non-exception"].concat(TYPED_SOURCE), "")[0], warning,
			"W1010 in a file that turns the rule off");
		assertEqual(shown(TYPED_SOURCE, '\n[warnings]\nthrow-non-exception = "off"\n')[0], lint,
			"the rule with W1010 off");
		assertEqual(shown(TYPED_SOURCE, '\n[warnings]\nthrow-non-exception = "error"\n')[0], "haxeon:W1010:1",
			"W1010 raised to an error stands in for the finding");
	}

	static function requestCodeActions(protocol:LspProtocol, id:Int, uri:String, range:Dynamic):Array<Dynamic> {
		var res = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: id,
			method: "textDocument/codeAction",
			params: {
				textDocument: {uri: uri},
				range: range,
				context: {diagnostics: []}
			}
		}));
		assertTrue(res.error == null, 'textDocument/codeAction failed: ${DynamicJson.stringify(res)}');
		return cast res.result;
	}

	static function request(protocol:LspProtocol, message:String):Dynamic {
		var responses = protocol.handle(message);
		assertTrue(responses.length >= 1, "Expected at least one JSON-RPC response");
		return DynamicJson.parse(responses[0]);
	}

	static function findPublishedDiagnostics(messages:Array<Dynamic>, uri:String):Array<Dynamic> {
		for (msg in messages)
			if (msg.method == "textDocument/publishDiagnostics" && msg.params.uri == uri)
				return cast msg.params.diagnostics;
		return [];
	}

	static function findLintDiagnostic(diagnostics:Array<Dynamic>, rule:String):Null<Dynamic> {
		for (diag in diagnostics)
			if (diag.source == "haxeon-lint" && diag.code == rule)
				return diag;
		return null;
	}

	static function findQuickFix(actions:Array<Dynamic>, rule:String):Null<Dynamic> {
		for (action in actions) {
			if (action.kind != "quickfix" || action.diagnostics == null)
				continue;
			var diags:Array<Dynamic> = cast action.diagnostics;
			for (diag in diags)
				if (diag.source == "haxeon-lint" && diag.code == rule)
					return action;
		}
		return null;
	}

	static function workspaceChangesFor(action:Dynamic, uri:String):Array<Dynamic> {
		assertTrue(action.edit != null && action.edit.changes != null, "Expected WorkspaceEdit.changes");
		var edits:Null<Array<Dynamic>> = DynamicAccess.field(action.edit.changes, uri);
		if (edits == null)
			throw 'Assertion failed: Expected WorkspaceEdit.changes entry for $uri';
		return edits;
	}

	static function applyLspEdits(source:String, uri:String, path:String, edits:Array<Dynamic>):String {
		var doc = new LspDocument(uri, path, 1, source);
		var resolved = [
			for (edit in edits)
				{
					start: doc.offset(edit.range.start.line, edit.range.start.character).toInt(),
					end: doc.offset(edit.range.end.line, edit.range.end.character).toInt(),
					newText: (cast edit.newText: String)
				}
		];
		resolved.sort((a, b) -> a.start - b.start);
		var bytes = Bytes.ofString(source);
		var out = new std.text.StringBuilder(), cursor = 0;
		for (edit in resolved) {
			if (edit.start > cursor)
				out.append(bytes.sub(cursor, edit.start - cursor).toString());
			out.append(edit.newText);
			cursor = edit.end;
		}
		if (cursor < bytes.length)
			out.append(bytes.sub(cursor, bytes.length - cursor).toString());
		return out.toString();
	}

	static function createTempDir(prefix:String):String {
		var dir = Paths.join(["/tmp", prefix + "-" + ValueText.of(Math.trunc(Clock.unixTime() * 1000000))]);
		HostFiles.createDirectory(dir);
		return Paths.normalize(HostFiles.fullPath(dir));
	}

	static function assertTrue(condition:Bool, message:String):Void {
		if (!condition)
			throw 'Assertion failed: $message';
	}

	static function assertEqual(actual:Dynamic, expected:Dynamic, message:String):Void {
		if (actual != expected)
			throw 'Assertion failed ($message): expected $expected, got $actual';
	}
}
