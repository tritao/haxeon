import LspTestClient.handle;
import LspTestClient.request;
import LspTestSupport.byteOf;
import LspTestSupport.byteOfLast;
import LspTestSupport.documentChangeMessage;
import LspTestSupport.hasSemanticToken;
import LspTestSupport.utf16Length;
import compiler.core.DynamicJson;
import compiler.service.LanguageService;
import editor.lsp.ByteOffset;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspProtocol;
import workspace.FileUri;

/** Completion ranking and resolve, the documentation it shares with hover, and auto-imports. */
class LspCompletionMain {
	static function main():Void {
		var service = new LanguageService("stdlib"),
			protocol = LspProtocol.over(service);
		service.compiler.enablePublicationTracking();
		var initialized = request(protocol,
			'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"textDocument":{"completion":{"completionItem":{"snippetSupport":true}}}}}}');
		var callSource =
			"/** Adds values.\n * @param left First value.\n * @param right Second value.\n * @return the sum.\n * @deprecated Use sum.\n */\nfunction add(left:Int, right:Int):Int return left + right; function main():Int return add(20, 22) + add(1, 2);",
			callUri = "file:///workspace/Call.hx",
			callDocument = new LspDocument(callUri, "/workspace/Call.hx", 1, callSource);
		handle(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: callUri,
					languageId: "haxe",
					version: 1,
					text: callSource
				}
			}
		}));
		var completion = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 7,
			method: "textDocument/completion",
			params: {
				textDocument: {uri: callUri},
				position: callDocument.position(ByteOffset.of(byteOfLast(callSource, "add") + 2))
			}
		})),
			foundRankedCall = false,
			addCompletionItem:Dynamic = null;
		for (item in cast(completion.result.items, Array<Dynamic>))
			if (item.label == "add"
				&& item.sortText != null
				&& item.insertTextFormat == 2
				&& item.textEdit.newText == "add(${1})"
				&& item.textEdit.range.start.character
				== callDocument.position(ByteOffset.of(byteOfLast(callSource, "add"))).character
				&& item.textEdit.range.end.character
				== callDocument.position(ByteOffset.of(byteOfLast(callSource, "add") + 2)).character) {
				foundRankedCall = true;
				addCompletionItem = item;
			}
		if (!foundRankedCall)
			throw "LSP completion omitted compiler ranking or insertion metadata";
		var plainCompletionItem:Dynamic = {label: "while", kind: 14},
			resolvedPlain = request(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 79,
				method: "completionItem/resolve",
				params: plainCompletionItem
			}));
		if (resolvedPlain.result.label != "while" || resolvedPlain.result.kind != 14)
			throw "completion resolve did not preserve an item without deferred data";
		var resolvedAdd = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 76,
			method: "completionItem/resolve",
			params: addCompletionItem
		}));
		if (resolvedAdd.result.documentation.kind != "markdown"
			|| !(resolvedAdd.result.documentation.value:String).contains("**Deprecated.** Use sum."))
			throw "completion resolve did not reuse compiler-owned documentation";
		var addHoverPosition = callDocument.position(ByteOffset.of(byteOf(callSource, "add") + 1)),
			documentedHover = request(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 77,
				method: "textDocument/hover",
				params: {textDocument: {uri: callUri}, position: addHoverPosition}
			}));
		if (documentedHover.result.contents.kind != "markdown"
			|| !(documentedHover.result.contents.value:String).contains("Adds values"))
			throw "hover did not reuse compiler-owned documentation";
		var callSemantic = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 78,
			method: "textDocument/semanticTokens/full",
			params: {textDocument: {uri: callUri}}
		})),
			addDeclaration = callDocument.position(ByteOffset.of(byteOf(callSource, "add")));
		if (!hasSemanticToken(callSemantic.result.data, addDeclaration.line, addDeclaration.character, 12, 17))
			throw "deprecated documentation did not annotate the semantic declaration token";
		var importService = new LanguageService("stdlib", null, true),
			importProtocol = LspProtocol.over(importService),
			helperPath = "/workspace/tools/Helper.hx",
			_ = FileUri.fromPath(helperPath),
			importUri = "file:///workspace/ImportMain.hx",
			importSource = "function main():Int return 0; // Hel";
		importService.update(helperPath,
			"class Helper { public static function answer():Int return 42; } function main():Int return 0;");
		request(importProtocol, '{"jsonrpc":"2.0","id":70,"method":"initialize","params":{}}');
		handle(importProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: importUri,
					languageId: "haxe",
					version: 1,
					text: importSource
				}
			}
		}));
		var importCompletion = request(importProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 71,
			method: "textDocument/completion",
			params: {textDocument: {uri: importUri}, position: {line: 0, character: utf16Length(importSource)}}
		})),
			helperItem:Dynamic = null;
		for (item in cast(importCompletion.result.items, Array<Dynamic>))
			if (item.label == "Helper")
				helperItem = item;
		if (helperItem == null || helperItem.data == null || helperItem.data.importPath != "workspace.tools.Helper")
			throw "completion omitted a unique auto-import candidate or its opaque resolve data";
		var resolvedHelper = request(importProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 72,
			method: "completionItem/resolve",
			params: helperItem
		}));
		if (!(resolvedHelper.result.documentation.value:String).contains(helperPath)
			|| resolvedHelper.result.additionalTextEdits.length != 1
			|| resolvedHelper.result.additionalTextEdits[0].newText != "import workspace.tools.Helper;\n")
			throw "completion resolve omitted documentation or the deterministic import edit";
		var importedSource = "import workspace.tools.Helper;\nfunction main():Int return 0; // Hel";
		handle(importProtocol, documentChangeMessage(importUri, 2, importedSource));
		var importedCompletion = request(importProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 74,
			method: "textDocument/completion",
			params: {
				textDocument: {uri: importUri},
				position: {line: 1, character: utf16Length("function main():Int return 0; // Hel")}
			}
		})),
			importedHelper:Dynamic = null;
		for (item in cast(importedCompletion.result.items, Array<Dynamic>))
			if (item.label == "Helper")
				importedHelper = item;
		if (importedHelper == null)
			throw "completion omitted an already imported workspace symbol";
		var resolvedImported = request(importProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 75,
			method: "completionItem/resolve",
			params: importedHelper
		}));
		if (importedHelper.data.importPath != null || resolvedImported.result.additionalTextEdits.length != 0)
			throw "completion resolve proposed a duplicate import";
		var staleResolve = handle(importProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 73,
			method: "completionItem/resolve",
			params: helperItem
		}));
		if (staleResolve.length != 1 || DynamicJson.parse(staleResolve[0]).error.code != -32801)
			throw "completion resolve accepted stale candidate data";
		println("PASS: LSP completion ranks, resolves and imports through the compiler");
	}
}
