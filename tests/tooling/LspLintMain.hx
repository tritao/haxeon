import compiler.service.LanguageService;
import editor.lsp.ByteOffset;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.FileUri;
import editor.lsp.LspProtocol;
import haxe.Json;
import haxe.io.Path;
import portable.io.FileTree;
import sys.FileSystem;
import sys.io.File;

class LspLintMain {
	static function main():Void {
		defaultPresetAndUnusedImportFix();
		allPresetAndQuickFixes();
		lintOffDirective();
		shadowedLocalRename();
		incompleteBufferGraceful();
		Sys.println("PASS: LspLintMain");
	}

	static function defaultPresetAndUnusedImportFix():Void {
		var root = createTempDir("lsp-lint-default");
		try {
			File.saveContent(Path.join([root, "haxeon.toml"]), '[package]\nname = "demo"\nversion = "0.1.0"\n');
			FileSystem.createDirectory(Path.join([root, "src"]));
			var filePath = Path.join([root, "src", "Main.hx"]);
			var uri = FileUri.fromPath(filePath);
			var source =
				"import std.text.StringBuilder;\n\nclass Box {\n\tpublic function new() {}\n}\n\nclass Main {\n\tstatic function main():Void {\n\t\tfinal b = new Box();\n\t\ttrace(b);\n\t}\n}\n";

			var protocol = makeProtocol(root);
			var messages = openDocument(protocol, uri, source);
			var pushed = findPublishedDiagnostics(messages, uri);
			var unusedDiag = findLintDiagnostic(pushed, "unused-imports");
			if (unusedDiag == null)
				throw new haxe.Exception("Expected unused-imports in push diagnostics under default preset");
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
			assertTrue(fixed.indexOf("import std.text.StringBuilder;") < 0,
				"Applying unused-imports quickfix should remove the unused import");
			assertTrue(fixed.indexOf("class Box") >= 0, "Applying unused-imports quickfix should preserve the rest");
		} catch (e:haxe.Exception) {
			FileTree.remove(root);
			throw e;
		}
		FileTree.remove(root);
	}

	static function allPresetAndQuickFixes():Void {
		var root = createTempDir("lsp-lint-all");
		try {
			File.saveContent(Path.join([root, "haxeon.toml"]),
				'[package]\nname = "demo-all"\nversion = "0.1.0"\n\n[lint]\npreset = "all"\n');
			FileSystem.createDirectory(Path.join([root, "src"]));
			var filePath = Path.join([root, "src", "App.hx"]);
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
				throw new haxe.Exception("Expected unused-imports under preset = all");
			if (newDiag == null)
				throw new haxe.Exception("Expected redundant-new under preset = all");
			if (tryDiag == null)
				throw new haxe.Exception("Expected result-try under preset = all");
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
			assertTrue(afterNewFix.indexOf("final b = Box(1);") >= 0,
				'Expected redundant-new quickfix to produce "final b = Box(1);", got:\n$afterNewFix');

			// Quick-fix result-try.
			var tryActions = requestCodeActions(protocol, 22, uri, tryDiag.range);
			var tryFix = findQuickFix(tryActions, "result-try");
			assertTrue(tryFix != null, "Expected quickfix CodeAction for result-try");
			var afterTryFix = applyLspEdits(source, uri, filePath, workspaceChangesFor(tryFix, uri));
			assertTrue(afterTryFix.indexOf("final n = parse()?;") >= 0,
				'Expected result-try quickfix to produce "final n = parse()?;", got:\n$afterTryFix');

			// Quick-fix unused-imports.
			var unusedActions = requestCodeActions(protocol, 23, uri, unusedDiag.range);
			var unusedFix = findQuickFix(unusedActions, "unused-imports");
			assertTrue(unusedFix != null, "Expected quickfix CodeAction for unused-imports");
			var afterUnusedFix = applyLspEdits(source, uri, filePath, workspaceChangesFor(unusedFix, uri));
			assertTrue(afterUnusedFix.indexOf("import std.text.StringBuilder;") < 0,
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
		} catch (e:haxe.Exception) {
			FileTree.remove(root);
			throw e;
		}
		FileTree.remove(root);
	}

	static function lintOffDirective():Void {
		var root = createTempDir("lsp-lint-off");
		try {
			File.saveContent(Path.join([root, "haxeon.toml"]),
				'[package]\nname = "demo-off"\nversion = "0.1.0"\n\n[lint]\npreset = "all"\n');
			FileSystem.createDirectory(Path.join([root, "src"]));
			var filePath = Path.join([root, "src", "Suppressed.hx"]);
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
		} catch (e:haxe.Exception) {
			FileTree.remove(root);
			throw e;
		}
		FileTree.remove(root);
	}

	static function shadowedLocalRename():Void {
		var root = createTempDir("lsp-lint-shadow");
		try {
			File.saveContent(Path.join([root, "haxeon.toml"]),
				'[package]\nname = "demo-shadow"\nversion = "0.1.0"\n\n[lint]\npreset = "all"\n');
			FileSystem.createDirectory(Path.join([root, "src"]));
			var uri = FileUri.fromPath(Path.join([root, "src", "Shadow.hx"]));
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
		} catch (e:haxe.Exception) {
			FileTree.remove(root);
			throw e;
		}
		FileTree.remove(root);
	}

	static function incompleteBufferGraceful():Void {
		var root = createTempDir("lsp-lint-broken");
		try {
			File.saveContent(Path.join([root, "haxeon.toml"]),
				'[package]\nname = "demo-broken"\nversion = "0.1.0"\n\n[lint]\npreset = "all"\n');
			FileSystem.createDirectory(Path.join([root, "src"]));
			var filePath = Path.join([root, "src", "Broken.hx"]);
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
		} catch (e:haxe.Exception) {
			FileTree.remove(root);
			throw e;
		}
		FileTree.remove(root);
	}

	static function makeProtocol(root:String):LspProtocol {
		var protocol = new LspProtocol("stdlib", () -> new LanguageService("stdlib"), false);
		var init = request(protocol, Json.stringify({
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
		var raw = protocol.handle(Json.stringify({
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
		return [for (msg in raw) Json.parse(msg)];
	}

	static function changeDocument(protocol:LspProtocol, uri:String, version:Int, text:String):Array<Dynamic> {
		var raw = protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {
				textDocument: {uri: uri, version: version},
				contentChanges: [{text: text}]
			}
		}));
		return [for (msg in raw) Json.parse(msg)];
	}

	static function pullDiagnostics(protocol:LspProtocol, id:Int, uri:String):Array<Dynamic> {
		var res = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: id,
			method: "textDocument/diagnostic",
			params: {textDocument: {uri: uri}}
		}));
		assertTrue(res.error == null, 'textDocument/diagnostic failed: ${Json.stringify(res)}');
		assertEqual(res.result.kind, "full", "Expected full diagnostic report");
		return cast res.result.items;
	}

	static function requestCodeActions(protocol:LspProtocol, id:Int, uri:String, range:Dynamic):Array<Dynamic> {
		var res = request(protocol, Json.stringify({
			jsonrpc: "2.0",
			id: id,
			method: "textDocument/codeAction",
			params: {
				textDocument: {uri: uri},
				range: range,
				context: {diagnostics: []}
			}
		}));
		assertTrue(res.error == null, 'textDocument/codeAction failed: ${Json.stringify(res)}');
		return cast res.result;
	}

	static function request(protocol:LspProtocol, message:String):Dynamic {
		var responses = protocol.handle(message);
		assertTrue(responses.length >= 1, "Expected at least one JSON-RPC response");
		return Json.parse(responses[0]);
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
		var edits:Null<Array<Dynamic>> = Reflect.field(action.edit.changes, uri);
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
		var bytes = haxe.io.Bytes.ofString(source);
		var out = new StringBuf(), cursor = 0;
		for (edit in resolved) {
			if (edit.start > cursor)
				out.add(bytes.sub(cursor, edit.start - cursor).toString());
			out.add(edit.newText);
			cursor = edit.end;
		}
		if (cursor < bytes.length)
			out.add(bytes.sub(cursor, bytes.length - cursor).toString());
		return out.toString();
	}

	static function createTempDir(prefix:String):String {
		var dir = Path.join(["/tmp", prefix + "-" + Std.string(Std.int(Sys.time() * 1000000))]);
		FileSystem.createDirectory(dir);
		return dir;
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
