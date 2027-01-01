import LspTestClient.handle;
import LspTestClient.request;
import LspTestSupport.applyLspEdit;
import LspTestSupport.hasSemanticToken;
import LspTestSupport.semanticTokenLength;
import LspTestSupport.utf16Of;
import compiler.core.DynamicJson;
import compiler.core.JsonValues;
import editor.lsp.ByteOffset;
import editor.lsp.DocumentStore;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspProtocol;
import std.json.JsonValue;

/** Document positions, incremental synchronization and formatting edits. */
class LspDocumentsMain {
	/** The `contentChanges` of a `didChange` that `json` holds. */
	static function changes(json:String):Array<JsonValue>
		return JsonValues.items(JsonValues.parse(json));

	static function main():Void {
		var positions = new LspDocument("file:///workspace/Lines.hx", "/workspace/Lines.hx", 1, "one\nthree");
		var converted:Dynamic = positions.position(ByteOffset.of(6));
		if (positions.offset(1, 2).toInt() != 6 || converted.line != 1 || converted.character != 2)
			throw "LSP document position conversion is inconsistent";
		var decoded = new DocumentStore().open("file:///workspace/My%20File.hx", 1, "");
		if (decoded.path != "/workspace/My File.hx")
			throw "LSP file URI was not decoded";
		var incrementalStore = new DocumentStore(),
			incrementalDocument = incrementalStore.open("file:///workspace/Incremental.hx", 1, "one\n😀two\nthree");
		incrementalStore.applyChanges(incrementalDocument.uri, 2,
			changes('[{"range":{"start":{"line":1,"character":2},"end":{"line":1,"character":5}},"rangeLength":3,"text":"TWO"},'
			+ '{"range":{"start":{"line":1,"character":5},"end":{"line":1,"character":5}},"rangeLength":0,"text":"!"},'
			+ '{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":3}},"rangeLength":3,"text":"ONE"}]'));
		incrementalDocument = incrementalStore.get(incrementalDocument.uri);
		if (incrementalDocument.source != "ONE\n😀TWO!\nthree"
			|| incrementalDocument.position(incrementalDocument.offset(1, 2)).character != 2)
			throw "incremental LSP edits did not apply sequentially with UTF-16 positions";
		var beforeRejectedSource = incrementalDocument.source,
			rejectedIncrementalBatch = false;
		try
			incrementalStore.applyChanges(incrementalDocument.uri, 3,
				changes('[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}},"text":"discarded"},'
				+ '{"range":{"start":{"line":99,"character":0},"end":{"line":99,"character":0}},"text":"invalid"}]'))
		catch (_:Dynamic)
			rejectedIncrementalBatch = true;
		incrementalDocument = incrementalStore.get(incrementalDocument.uri);
		if (!rejectedIncrementalBatch || incrementalDocument.version != 2
			|| incrementalDocument.source != beforeRejectedSource)
			throw "failed incremental LSP edit batch was not rolled back transactionally";
		incrementalStore.applyChanges(incrementalDocument.uri, 3, changes('[{"text":"replacement"}]'));
		incrementalDocument = incrementalStore.get(incrementalDocument.uri);
		if (incrementalDocument.source != "replacement")
			throw "incremental synchronization rejected a compatible full-document change";
		var incrementalProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			incrementalUri = "file:///workspace/ProtocolIncremental.hx",
			incrementalSource = "function main():Int return 1;";
		request(incrementalProtocol, '{"jsonrpc":"2.0","id":8921,"method":"initialize","params":{}}');
		handle(incrementalProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: incrementalUri,
					languageId: "haxe",
					version: 1,
					text: incrementalSource
				}
			}
		}));
		var numberOffset = utf16Of(incrementalSource, "1");
		handle(incrementalProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {
				textDocument: {uri: incrementalUri, version: 2},
				contentChanges: [
					{
						range: {start: {line: 0, character: numberOffset}, end: {line: 0, character: numberOffset + 1}},
						rangeLength: 1,
						text: "42"
					}
				]
			}
		}));
		var incrementallyUpdatedTokens = request(incrementalProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 8922,
			method: "textDocument/semanticTokens/full",
			params: {textDocument: {uri: incrementalUri}}
		}));
		if (!hasSemanticToken(incrementallyUpdatedTokens.result.data, 0, numberOffset, 19, 0)
			|| semanticTokenLength(incrementallyUpdatedTokens.result.data, 0, numberOffset, 19) != 2)
			throw "incremental document change did not reach compiler-backed LSP queries";
		var formattingProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			formattingUri = "file:///workspace/Formatting.hx",
			formattingSource =
				"function main():Int {\nvar text = \"{ literal }\"; // }\nif (true) {\nreturn 42;   \n}\n}\n",
			formattingDocument = new LspDocument(formattingUri, "/workspace/Formatting.hx", 1, formattingSource);
		request(formattingProtocol, '{"jsonrpc":"2.0","id":8923,"method":"initialize","params":{}}');
		handle(formattingProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: formattingUri,
					languageId: "haxe",
					version: 1,
					text: formattingSource
				}
			}
		}));
		var formattingResponse = request(formattingProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 8924,
			method: "textDocument/formatting",
			params: {textDocument: {uri: formattingUri}, options: {tabSize: 2, insertSpaces: true}}
		}));
		// The editor's options ask for two spaces, but the project setting decides (ProjectFormat): no haxeon.toml here, so tabs.
		if (formattingResponse.result.length != 1
			|| !applyLspEdit(formattingDocument, formattingResponse.result[0]).contains("\n\t\treturn 42;\n"))
			throw "LSP document formatting did not map the compiler edit";
		var rangeFormattingResponse = request(formattingProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 8925,
			method: "textDocument/rangeFormatting",
			params: {
				textDocument: {uri: formattingUri},
				options: {tabSize: 2, insertSpaces: true},
				range: {start: {line: 3, character: 0}, end: {line: 4, character: 0}}
			}
		})),
			rangeFormattedSource = applyLspEdit(formattingDocument, rangeFormattingResponse.result[0]);
		if (!rangeFormattedSource.contains("\nvar text") || !rangeFormattedSource.contains("\n\t\treturn 42;\n"))
			throw "LSP range formatting changed lines outside its requested range";
		println("PASS: LSP documents synchronize incrementally and format through the compiler");
	}
}
