import LspTestClient.handle;
import LspTestClient.request;
import LspTestSupport.applySemanticEdits;
import LspTestSupport.byteOf;
import LspTestSupport.documentChangeMessage;
import LspTestSupport.hasSemanticToken;
import LspTestSupport.sameInts;
import LspTestSupport.selectionDepth;
import LspTestSupport.utf16Length;
import LspTestSupport.utf16Of;
import LspTestSupport.utf16OfLast;
import compiler.core.DynamicJson;
import compiler.service.LanguageService;
import editor.lsp.ByteOffset;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspProtocol;
import runtime.DynamicAccess;

/** What an editor asks about an open document: hover, highlights, hints, semantic tokens and their deltas, code actions, folding, selection, signature help and call hierarchy. */
class LspEditorQueriesMain {
	static function main():Void {
		var service = new LanguageService("stdlib"),
			protocol = LspProtocol.over(service);
		service.compiler.enablePublicationTracking();
		var initialized = request(protocol,
			'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"textDocument":{"completion":{"completionItem":{"snippetSupport":true}}}}}}');
		var source = "function main():Int { var answer = 42; return answer; }",
			uri = "file:///workspace/Main.hx";
		var opened = handle(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: uri,
					languageId: "haxe",
					version: 1,
					text: source
				}
			}
		}));
		var openedDocumentDiagnostics = false;
		for (message in opened) {
			var notification:Dynamic = DynamicJson.parse(message);
			if (notification.method == "textDocument/publishDiagnostics") {
				if (notification.params.uri == uri)
					openedDocumentDiagnostics = true;
				else
					throw "LSP didOpen published diagnostics for a file outside the open document and workspace";
			}
		}
		if (!openedDocumentDiagnostics)
			throw "LSP didOpen did not publish diagnostics";
		if (service.compiler.publicationStatus().hasPendingRevision)
			throw "LSP document analysis published a runtime candidate";
		var hover = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 2,
			method: "textDocument/hover",
			params: {textDocument: {uri: uri}, position: {line: 0, character: utf16Of(source, "main") + 4}}
		}));
		if (hover.result == null || hover.result.contents.value != "function main():Int")
			throw "LSP hover did not use the compiler language service";
		var highlights = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 5,
			method: "textDocument/documentHighlight",
			params: {textDocument: {uri: uri}, position: {line: 0, character: utf16OfLast(source, "answer") + 2}}
		}));
		if (highlights.result.length != 2 || highlights.result[0].kind != 3 || highlights.result[1].kind != 2)
			throw "LSP document highlights did not classify declaration and read occurrences";
		var localHints = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 50,
			method: "textDocument/inlayHint",
			params: {
				textDocument: {uri: uri},
				range: {start: {line: 0, character: 0}, end: {line: 0, character: utf16Length(source)}}
			}
		})),
			inferredLocal = false;
		for (hint in cast(localHints.result, Array<Dynamic>))
			if (hint.kind == 1 && hint.label == ": Int"
				&& hint.position.character == utf16Of(source, "answer") + utf16Length("answer"))
				inferredLocal = true;
		if (!inferredLocal)
			throw "LSP inlay hints omitted an inferred local type";
		var semantic = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 51,
			method: "textDocument/semanticTokens/full",
			params: {textDocument: {uri: uri}}
		}));
		if (!hasSemanticToken(semantic.result.data, 0, utf16Of(source, "main"), 12, 1)
			|| !hasSemanticToken(semantic.result.data, 0, utf16Of(source, "answer"), 8, 1)
			|| !hasSemanticToken(semantic.result.data, 0, utf16OfLast(source, "answer"), 8, 0)
			|| !hasSemanticToken(semantic.result.data, 0, utf16Of(source, "42"), 19, 0))
			throw "LSP semantic tokens omitted typed declarations, references, or literals";
		var brokenUri = "file:///workspace/BrokenString.hx",
			brokenSource = "function main():String return \"broken";
		handle(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: brokenUri,
					languageId: "haxe",
					version: 1,
					text: brokenSource
				}
			}
		}));
		var actions = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 52,
			method: "textDocument/codeAction",
			params: {
				textDocument: {uri: brokenUri},
				range: {start: {line: 0, character: 0}, end: {line: 0, character: utf16Length(brokenSource)}},
				context: {diagnostics: []}
			}
		}));
		if (actions.result.length != 1
			|| actions.result[0].title != "Close string literal"
			|| actions.result[0].kind != "quickfix"
			|| actions.result[0].diagnostics[0].code != "E0001"
			|| actions.result[0].edit.documentChanges[0].textDocument.version != 1
			|| actions.result[0].edit.documentChanges[0].edits[0].newText != "\"")
			throw "LSP code actions did not expose the compiler-authored lexical fix";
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
		var callFolds = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 59,
			method: "textDocument/foldingRange",
			params: {textDocument: {uri: callUri}}
		})),
			hasDocumentationFold = false;
		for (fold in cast(callFolds.result, Array<Dynamic>))
			if (fold.kind == "comment" && fold.startLine == 0 && fold.endLine == 5)
				hasDocumentationFold = true;
		if (!hasDocumentationFold)
			throw "LSP folding ranges omitted a multiline documentation comment";
		var valuePosition = callDocument.position(ByteOffset.of(byteOf(callSource, "20"))),
			declarationPosition = callDocument.position(ByteOffset.of(byteOf(callSource, "add") + 1)),
			selections = request(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 60,
				method: "textDocument/selectionRange",
				params: {textDocument: {uri: callUri}, positions: [valuePosition, declarationPosition]}
			}));
		if (selections.result.length != 2
			|| selections.result[0].range.start.character > valuePosition.character
			|| selections.result[0].range.end.character < valuePosition.character
			|| selectionDepth(selections.result[0]) < 3
			|| selectionDepth(selections.result[1]) < 2)
			throw "LSP selection ranges did not return nested token, declaration, and document spans";
		var signature = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 6,
			method: "textDocument/signatureHelp",
			params: {
				textDocument: {uri: callUri},
				position: callDocument.position(ByteOffset.of(byteOf(callSource, "22") + 1))
			}
		}));
		if (
			signature.result == null
				|| signature.result.signatures[0].label != "function add(left:Int, right:Int):Int" // Typed: HashLink rejects dynamic calls that omit String.indexOf's optional argument.
				|| !(signature.result.signatures[0].documentation.value:String).contains("Adds values")
				|| signature.result.signatures[0].parameters[0].documentation.value != "First value."
				|| signature.result.activeParameter != 1
		)
			throw "LSP signature help did not use compiler signature information";
		var callHints = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 61,
			method: "textDocument/inlayHint",
			params: {
				textDocument: {uri: callUri},
				range: {
					start: {line: 0, character: 0},
					end: callDocument.position(ByteOffset.of(callSource.byteLength()))
				}
			}
		})),
			hasLeftHint = false,
			hasRightHint = false;
		for (hint in cast(callHints.result, Array<Dynamic>)) {
			if (hint.kind == 2
				&& hint.label == "left:"
				&& hint.position.character == callDocument.position(ByteOffset.of(byteOf(callSource, "20"))).character)
				hasLeftHint = true;
			if (hint.kind == 2
				&& hint.label == "right:"
				&& hint.position.character == callDocument.position(ByteOffset.of(byteOf(callSource, "22"))).character)
				hasRightHint = true;
		}
		if (!hasLeftHint || !hasRightHint)
			throw "LSP inlay hints omitted resolved call parameter names";
		var preparedAdd = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 62,
			method: "textDocument/prepareCallHierarchy",
			params: {
				textDocument: {uri: callUri},
				position: callDocument.position(ByteOffset.of(byteOf(callSource, "add") + 1))
			}
		})),
			preparedMain = request(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 63,
				method: "textDocument/prepareCallHierarchy",
				params: {
					textDocument: {uri: callUri},
					position: callDocument.position(ByteOffset.of(byteOf(callSource, "main") + 1))
				}
			}));
		if (preparedAdd.result == null || preparedMain.result == null)
			throw "LSP did not prepare callable hierarchy items";
		var incoming = request(protocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 64,
			method: "callHierarchy/incomingCalls",
			params: {item: preparedAdd.result[0]}
		})),
			outgoing = request(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 65,
				method: "callHierarchy/outgoingCalls",
				params: {item: preparedMain.result[0]}
			}));
		if (incoming.result.length != 1
			|| incoming.result[0].from.name != "main"
			|| incoming.result[0].fromRanges.length != 2
			|| outgoing.result.length != 1
			|| outgoing.result[0].to.name != "add"
			|| outgoing.result[0].fromRanges.length != 2)
			throw "LSP call hierarchy did not aggregate repeated incoming and outgoing call sites";
		var deltaProtocol = LspProtocol.over(new compiler.service.LanguageService("stdlib", null, true)),
			deltaUri = "file:///workspace/Delta.hx",
			deltaSource =
				"function main():Int { var a:Dynamic = 1; var b:Dynamic = 2; var c:Dynamic = 3; var d:Dynamic = 4; var e:Dynamic = 5; return 0; }";
		request(deltaProtocol, '{"jsonrpc":"2.0","id":80,"method":"initialize","params":{}}');
		handle(deltaProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didOpen",
			params: {
				textDocument: {
					uri: deltaUri,
					languageId: "haxe",
					version: 1,
					text: deltaSource
				}
			}
		}));
		var firstTokens = request(deltaProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 81,
			method: "textDocument/semanticTokens/full",
			params: {textDocument: {uri: deltaUri}}
		})),
			unchangedDelta = request(deltaProtocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 82,
				method: "textDocument/semanticTokens/full/delta",
				params: {textDocument: {uri: deltaUri}, previousResultId: firstTokens.result.resultId}
			}));
		if (unchangedDelta.result.edits.length != 0)
			throw "unchanged semantic tokens produced a non-empty delta";
		var changedDeltaSource = deltaSource.replace("= 3", "= \"three\"");
		handle(deltaProtocol, documentChangeMessage(deltaUri, 2, changedDeltaSource));
		var changedDelta = request(deltaProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 83,
			method: "textDocument/semanticTokens/full/delta",
			params: {textDocument: {uri: deltaUri}, previousResultId: unchangedDelta.result.resultId}
		})),
			changedFull = request(deltaProtocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 84,
				method: "textDocument/semanticTokens/full",
				params: {textDocument: {uri: deltaUri}}
			}));
		if (!DynamicAccess.hasField(changedDelta.result, "edits")
			|| changedDelta.result.edits.length != 1
			|| !sameInts(applySemanticEdits(firstTokens.result.data, changedDelta.result.edits),
			changedFull.result.data))
			throw "semantic token delta did not reconstruct the current full token stream";
		var unknownHistory = request(deltaProtocol, DynamicJson.stringify({
			jsonrpc: "2.0",
			id: 85,
			method: "textDocument/semanticTokens/full/delta",
			params: {textDocument: {uri: deltaUri}, previousResultId: "unknown"}
		}));
		if (!DynamicAccess.hasField(unknownHistory.result, "data"))
			throw "unknown semantic token history did not fall back to a full result";
		println("PASS: LSP editor queries map compiler language queries");
	}
}
