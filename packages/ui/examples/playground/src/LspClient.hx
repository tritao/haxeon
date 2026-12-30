import LspModels.DiagnosticLevel;
import LspModels.LspCodeAction;
import LspModels.LspCompletionItem;
import LspModels.LspDiagnostic;
import LspModels.LspFoldingRange;
import LspModels.LspHighlight;
import LspModels.LspInlayHint;
import LspModels.LspPositionCodec;
import LspModels.LspTextEdit;
import LspModels.LspWorkspaceTextEdit;
import LspModels.SemanticTokenCodec;
import LspModels.SignatureHelpInfo;
import haxeon.editor.TextDocument;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;

/** Decoded response metadata for an in-flight JSON-RPC request. */
struct LspReply {
	public final id:Int;
	public final method:String;
	public final filePath:Null<String>;
	public final result:Null<JsonValue>;
}

/** Decoded `completionItem/resolve` payload for enriching completion details and auto-import edits. */
struct DecodedCompletionResolve {
	public final detail:Null<String>;
	public final documentation:String;
	public final additionalTextEdits:Array<LspTextEdit>;
	public final importHint:String;
}

/** Decoded definition location returned by `textDocument/definition`. */
struct DecodedDefinitionLocation {
	public final uri:String;
	public final rangeObj:Null<JsonObject>;
}

/**
 * Reusable JSON-RPC 2.0 LSP client transport & response decoder over the playground host bridge.
 * Owns request-ID correlation, LSP request/notification encoding, and response parsing so UI state stays focused on UX.
 */
class LspClient {
	public static inline final BRIDGE_PREFIX = "__HAXEON_PLAYGROUND__:";

	var nextRpcId:Int = 1;
	final pendingMethods:Map<Int, String> = [];
	final pendingRequestFiles:Map<Int, String> = [];
	final sendRaw:String->Void;

	public function new(@:escaping sendRaw:String->Void) {
		this.sendRaw = sendRaw;
	}

	public function sendBridge(payload:JsonValue):Void {
		sendRaw(BRIDGE_PREFIX + Json.print(payload));
	}

	public function sendRequest(method:String, params:JsonValue, ?filePath:String):Int {
		final id = nextRpcId++;
		pendingMethods.set(id, method);
		if (filePath != null)
			pendingRequestFiles.set(id, filePath);
		sendBridge(obj([
			field("type", Text("lsp")),
			field("message", obj([
				field("jsonrpc", Text("2.0")),
				field("id", Integer(id)),
				field("method", Text(method)),
				field("params", params)
			]))
		]));
		return id;
	}

	public function sendNotification(method:String, params:JsonValue):Void {
		sendBridge(obj([
			field("type", Text("lsp")),
			field("message", obj([
				field("jsonrpc", Text("2.0")),
				field("method", Text(method)),
				field("params", params)
			]))
		]));
	}

	public function sendInitialize(workspaceUri:String):Int {
		return sendRequest("initialize", obj([
			field("processId", Null),
			field("rootUri", Text(workspaceUri)),
			field("capabilities", obj([
				field("textDocument", obj([
					field("completion", obj([
						field("completionItem", obj([field("snippetSupport", Bool(false))]))
					]))
				]))
			]))
		]));
	}

	public function sendDidOpen(uri:String, version:Int, text:String):Void {
		sendNotification("textDocument/didOpen", obj([
			field("textDocument", obj([
				field("uri", Text(uri)),
				field("languageId", Text("haxeon")),
				field("version", Integer(version)),
				field("text", Text(text))
			]))
		]));
	}

	public function sendDidClose(uri:String):Void {
		sendNotification("textDocument/didClose", obj([
			field("textDocument", obj([field("uri", Text(uri))]))
		]));
	}

	public function sendDidChange(uri:String, version:Int, text:String):Void {
		sendNotification("textDocument/didChange", obj([
			field("textDocument", obj([
				field("uri", Text(uri)),
				field("version", Integer(version))
			])),
			field("contentChanges", List([
				obj([field("text", Text(text))])
			]))
		]));
	}

	public function sendWatchedFiles(changes:Array<JsonValue>):Void {
		sendNotification("workspace/didChangeWatchedFiles", obj([
			field("changes", List(changes))
		]));
	}

	public function requestSemanticTokens(uri:String, filePath:String):Int {
		return sendRequest("textDocument/semanticTokens/full", obj([
			field("textDocument", obj([field("uri", Text(uri))]))
		]), filePath);
	}

	public function requestTextPosition(method:String, uri:String, doc:TextDocument, offset:Int,
			filePath:String):Int {
		final pos = LspPositionCodec.fromOffset(doc, offset);
		return sendRequest(method, obj([
			field("textDocument", obj([field("uri", Text(uri))])),
			field("position", obj([
				field("line", Integer(pos.line)),
				field("character", Integer(pos.character))
			]))
		]), filePath);
	}

	public function requestFormatting(uri:String, filePath:String):Int {
		return sendRequest("textDocument/formatting", obj([
			field("textDocument", obj([field("uri", Text(uri))])),
			field("options", obj([
				field("tabSize", Integer(4)),
				field("insertSpaces", Bool(false))
			]))
		]), filePath);
	}

	public function requestCodeActions(uri:String, doc:TextDocument, startOffset:Int, endOffset:Int,
			filePath:String):Int {
		final s = LspPositionCodec.fromOffset(doc, startOffset);
		final e = LspPositionCodec.fromOffset(doc, endOffset < startOffset ? startOffset : endOffset);
		return sendRequest("textDocument/codeAction", obj([
			field("textDocument", obj([field("uri", Text(uri))])),
			field("range", obj([
				field("start", obj([field("line", Integer(s.line)), field("character", Integer(s.character))])),
				field("end", obj([field("line", Integer(e.line)), field("character", Integer(e.character))]))
			])),
			field("context", obj([field("diagnostics", List([]))]))
		]), filePath);
	}

	public function requestRename(uri:String, doc:TextDocument, offset:Int, newName:String,
			filePath:String):Int {
		final pos = LspPositionCodec.fromOffset(doc, offset);
		return sendRequest("textDocument/rename", obj([
			field("textDocument", obj([field("uri", Text(uri))])),
			field("position", obj([
				field("line", Integer(pos.line)),
				field("character", Integer(pos.character))
			])),
			field("newName", Text(newName))
		]), filePath);
	}

	public function requestInlayHints(uri:String, doc:TextDocument, filePath:String):Int {
		final lastLine = (doc.paragraphCount() - 1).max(0);
		final endPos = LspPositionCodec.fromOffset(doc, doc.codepointCount);
		return sendRequest("textDocument/inlayHint", obj([
			field("textDocument", obj([field("uri", Text(uri))])),
			field("range", obj([
				field("start", obj([field("line", Integer(0)), field("character", Integer(0))])),
				field("end", obj([field("line", Integer(lastLine)), field("character", Integer(endPos.character))]))
			]))
		]), filePath);
	}

	public function requestDocumentSymbols(uri:String, filePath:String):Int {
		return sendRequest("textDocument/documentSymbol", obj([
			field("textDocument", obj([field("uri", Text(uri))]))
		]), filePath);
	}

	public function requestReferences(uri:String, doc:TextDocument, offset:Int, filePath:String):Int {
		final pos = LspPositionCodec.fromOffset(doc, offset);
		return sendRequest("textDocument/references", obj([
			field("textDocument", obj([field("uri", Text(uri))])),
			field("position", obj([
				field("line", Integer(pos.line)),
				field("character", Integer(pos.character))
			])),
			field("context", obj([
				field("includeDeclaration", Bool(true))
			]))
		]), filePath);
	}

	public function requestCodeLenses(uri:String, filePath:String):Int {
		return sendRequest("textDocument/codeLens", obj([
			field("textDocument", obj([field("uri", Text(uri))]))
		]), filePath);
	}

	public function requestFoldingRanges(uri:String, filePath:String):Int {
		return sendRequest("textDocument/foldingRange", obj([
			field("textDocument", obj([field("uri", Text(uri))]))
		]), filePath);
	}

	public function requestCompletionResolve(item:JsonValue, filePath:String):Int {
		return sendRequest("completionItem/resolve", item, filePath);
	}

	/** Matches a JSON-RPC reply message back to its in-flight request, or returns null for notifications/unknown IDs. */
	public function matchReply(msg:JsonObject):Null<LspReply> {
		final idVal = msg.field("id")?.asInteger();
		if (idVal == null)
			return null;
		final id = idVal.toInt();
		final reqMethod = pendingMethods.get(id);
		final reqFile = pendingRequestFiles.get(id);
		pendingMethods.remove(id);
		pendingRequestFiles.remove(id);
		if (reqMethod == null)
			return null;
		var result = msg.field("result");
		if (result != null) {
			switch result {
				case Null: result = null;
				default:
			}
		}
		return LspReply(id, reqMethod, reqFile, result);
	}

	public static function decodeDiagnostics(doc:TextDocument, list:Null<Array<JsonValue>>):Array<LspDiagnostic> {
		final next:Array<LspDiagnostic> = [];
		if (list != null) {
			for (entry in list) {
				final d = entry.asObject();
				if (d == null)
					continue;
				final decoded = SemanticTokenCodec.decodeRange(doc, d.object("range"));
				if (decoded == null)
					continue;
				final sevNum = d.int("severity") ?? 1;
				final sev = switch sevNum {
					case 1: DiagnosticLevel.Error;
					case 2: DiagnosticLevel.Warning;
					default: DiagnosticLevel.Info;
				};
				final codeVal = d.field("code");
				final code = codeVal?.asText() ?? (codeVal?.asInteger() != null ? '${codeVal?.asInteger()}' : "");
				final message = d.string("message") ?? "";
				final end = decoded.end > decoded.start
					? decoded.end : (decoded.start + 1).min(doc.codepointCount);
				next.push(LspDiagnostic(decoded.start, end, decoded.line, decoded.col, sev, code, message));
			}
		}
		next.sort((a, b) -> {
			if (a.line != b.line)
				return a.line - b.line;
			if (a.column != b.column)
				return a.column - b.column;
			return a.start - b.start;
		});
		return next;
	}

	public static function decodeTextEdits(doc:TextDocument,
			edits:Null<Array<JsonValue>>):Array<LspTextEdit> {
		if (edits == null || edits.length == 0)
			return [];
		final parsed:Array<LspTextEdit> = [];
		for (entry in edits) {
			final edit = entry.asObject();
			if (edit == null)
				continue;
			final range = SemanticTokenCodec.decodeRange(doc, edit.object("range"));
			if (range == null)
				continue;
			parsed.push(LspTextEdit(range.start, range.end, edit.string("newText") ?? ""));
		}
		return parsed;
	}

	public static function extractImportHint(edits:Array<LspTextEdit>):String {
		for (edit in edits) {
			for (rawLine in edit.newText.replace("\r\n", "\n").split("\n")) {
				final trimmed = rawLine.trim();
				if (trimmed.startsWith("import ") && trimmed.endsWith(";")) {
					final path = trimmed.substr(7, trimmed.length - 8).trim();
					if (path.length > 0)
						return path;
				}
			}
		}
		return "";
	}

	public static function decodeCompletions(doc:TextDocument, result:JsonValue):Array<LspCompletionItem> {
		final rawItems:Null<Array<JsonValue>> = result.asList() ?? result.asObject()?.array("items");
		if (rawItems == null || rawItems.length == 0)
			return [];
		final parsed:Array<LspCompletionItem> = [];
		for (entry in rawItems) {
			final item = entry.asObject();
			if (item == null)
				continue;
			final label = item.string("label") ?? "";
			if (label.length == 0)
				continue;
			final textEditObj = item.object("textEdit");
			var decodedTextEdit:Null<LspTextEdit> = null;
			if (textEditObj != null) {
				final range = SemanticTokenCodec.decodeRange(doc, textEditObj.object("range"));
				if (range != null)
					decodedTextEdit = LspTextEdit(range.start, range.end, textEditObj.string("newText") ?? "");
			}
			var rawInsertText:Null<String> = item.string("insertText");
			if (rawInsertText == null || rawInsertText.length == 0)
				rawInsertText = textEditObj?.string("newText");
			final cleanedInsert = rawInsertText != null && rawInsertText.length > 0
				? rawInsertText.replace("$0", "").replace("$1", "") : "";
			final insertText = cleanedInsert.length > 0 ? cleanedInsert : label;
			final detail = item.string("detail") ?? "";
			final docText = SemanticTokenCodec.extractMarkup(item.field("documentation"));
			final kindLabel = SemanticTokenCodec.completionKindLabel(item.int("kind"));
			final additionalEdits = decodeTextEdits(doc, item.array("additionalTextEdits"));
			final importHint = extractImportHint(additionalEdits);
			final rawData = item.field("data");
			parsed.push(LspCompletionItem(label, insertText, detail, docText, kindLabel, decodedTextEdit,
				additionalEdits, importHint, rawData));
		}
		return parsed;
	}

	public static function decodeCompletionResolve(doc:TextDocument,
			result:JsonValue):Null<DecodedCompletionResolve> {
		final item = result.asObject();
		if (item == null)
			return null;
		final additionalEdits = decodeTextEdits(doc, item.array("additionalTextEdits"));
		return DecodedCompletionResolve(item.string("detail"),
			SemanticTokenCodec.extractMarkup(item.field("documentation")),
			additionalEdits,
			extractImportHint(additionalEdits));
	}

	public static function decodeFoldingRanges(result:JsonValue):Array<LspFoldingRange> {
		final list = result.asList();
		if (list == null || list.length == 0)
			return [];
		final out:Array<LspFoldingRange> = [];
		for (entry in list) {
			final item = entry.asObject();
			if (item == null)
				continue;
			final startLine = item.int("startLine");
			final endLine = item.int("endLine");
			if (startLine == null || endLine == null || endLine <= startLine)
				continue;
			out.push(LspFoldingRange(startLine,
				item.int("startCharacter") ?? 0,
				endLine,
				item.int("endCharacter") ?? 0,
				item.string("kind") ?? "region"));
		}
		out.sort((a, b) -> {
			if (a.startLine != b.startLine)
				return a.startLine - b.startLine;
			return b.endLine - a.endLine;
		});
		return out;
	}

	public static function decodeSignatureHelp(result:JsonValue):Null<SignatureHelpInfo> {
		final resObj = result.asObject();
		final sigs = resObj?.array("signatures");
		final activeSig = resObj?.int("activeSignature") ?? 0;
		final activeParam = resObj?.int("activeParameter") ?? 0;
		if (sigs == null || sigs.length == 0)
			return null;
		final idx = activeSig < 0 || activeSig >= sigs.length ? 0 : activeSig;
		final sigObj = sigs[idx].asObject();
		final label = sigObj?.string("label") ?? "";
		if (label.length == 0)
			return null;
		final doc = SemanticTokenCodec.extractMarkup(sigObj?.field("documentation")).trim();
		final rawParams = sigObj?.array("parameters");
		final params:Array<String> = [];
		var activeParamDoc = "";
		if (rawParams != null) {
			for (pi in 0...rawParams.length) {
				final po = rawParams[pi].asObject();
				final pl = po?.string("label") ?? "";
				if (pl.length > 0)
					params.push(pl);
				if (pi == activeParam && po != null)
					activeParamDoc = SemanticTokenCodec.extractMarkup(po.field("documentation")).trim();
			}
		}
		final clampedParam = params.length > 0 ? activeParam.max(0).min(params.length - 1) : 0;
		return SignatureHelpInfo(label, params, clampedParam, doc, activeParamDoc);
	}

	public static function decodeFormattingEdits(doc:TextDocument, result:JsonValue):Array<LspTextEdit>
		return decodeTextEdits(doc, result.asList());

	public static function decodeDefinitionLocation(result:JsonValue):Null<DecodedDefinitionLocation> {
		var locObj = result.asObject();
		if (locObj == null) {
			final list = result.asList();
			if (list != null && list.length > 0)
				locObj = list[0].asObject();
		}
		if (locObj == null)
			return null;
		final uri = locObj.string("uri") ?? locObj.string("targetUri") ?? "";
		if (uri.length == 0)
			return null;
		return DecodedDefinitionLocation(uri, locObj.object("range") ?? locObj.object("targetSelectionRange"));
	}

	public static function decodeDocumentHighlights(doc:TextDocument, result:JsonValue):Array<LspHighlight> {
		final list = result.asList();
		if (list == null || list.length == 0)
			return [];
		final out:Array<LspHighlight> = [];
		for (entry in list) {
			final item = entry.asObject();
			if (item == null)
				continue;
			final range = SemanticTokenCodec.decodeRange(doc, item.object("range"));
			if (range == null || range.end <= range.start)
				continue;
			final kind = item.int("kind") ?? 2;
			out.push(LspHighlight(range.start, range.end, kind == 3));
		}
		return out;
	}

	public static function decodeWorkspaceEdit(docForUri:String->Null<TextDocument>,
			editObj:Null<JsonObject>):Array<LspWorkspaceTextEdit> {
		if (editObj == null)
			return [];
		final out:Array<LspWorkspaceTextEdit> = [];
		final changes = editObj.object("changes");
		if (changes != null) {
			for (f in changes)
				appendDecodedEdits(out, f.name, docForUri(f.name), f.value.asList());
			return out;
		}
		final docChanges = editObj.array("documentChanges");
		if (docChanges != null) {
			for (entry in docChanges) {
				final dc = entry.asObject();
				if (dc == null)
					continue;
				final targetUri = dc.object("textDocument")?.string("uri") ?? "";
				if (targetUri.length == 0)
					continue;
				appendDecodedEdits(out, targetUri, docForUri(targetUri), dc.array("edits"));
			}
		}
		return out;
	}

	static function appendDecodedEdits(out:Array<LspWorkspaceTextEdit>, targetUri:String,
			doc:Null<TextDocument>, edits:Null<Array<JsonValue>>):Void {
		if (doc == null || edits == null)
			return;
		for (entry in edits) {
			final edit = entry.asObject();
			if (edit == null)
				continue;
			final range = SemanticTokenCodec.decodeRange(doc, edit.object("range"));
			if (range == null)
				continue;
			out.push(LspWorkspaceTextEdit(targetUri, range.start, range.end, edit.string("newText") ?? ""));
		}
	}

	public static function decodeCodeActions(docForUri:String->Null<TextDocument>,
			result:JsonValue):Array<LspCodeAction> {
		final list = result.asList();
		if (list == null || list.length == 0)
			return [];
		final out:Array<LspCodeAction> = [];
		for (entry in list) {
			final item = entry.asObject();
			if (item == null)
				continue;
			final title = item.string("title") ?? "";
			if (title.length == 0)
				continue;
			final edits = decodeWorkspaceEdit(docForUri, item.object("edit"));
			if (edits.length == 0)
				continue;
			final preferred = item.bool("isPreferred") ?? false;
			final rawKind = item.string("kind");
			final kind = rawKind != null && rawKind.length > 0 ? rawKind : "quickfix";
			out.push(LspCodeAction(title, preferred, edits, kind));
		}
		return out;
	}

	public static function decodeInlayHints(doc:TextDocument, result:JsonValue):Array<LspInlayHint> {
		final list = result.asList();
		if (list == null || list.length == 0)
			return [];
		final out:Array<LspInlayHint> = [];
		for (entry in list) {
			final item = entry.asObject();
			if (item == null)
				continue;
			final pos = item.object("position");
			if (pos == null)
				continue;
			final line = pos.int("line") ?? 0;
			final col = pos.int("character") ?? 0;
			final labelVal = item.field("label");
			var label = "";
			var targetUri:Null<String> = null;
			var targetLine = 0;
			var targetCol = 0;
			if (labelVal != null) {
				final textVal = labelVal.asText();
				if (textVal != null) {
					label = textVal;
				} else {
					final parts = labelVal.asList();
					if (parts != null) {
						for (part in parts) {
							final partObj = part.asObject();
							if (partObj == null)
								continue;
							label += partObj.string("value") ?? "";
							if (targetUri == null) {
								final loc = partObj.object("location");
								final uri = loc?.string("uri");
								if (uri != null && uri.length > 0) {
									targetUri = uri;
									final startObj = loc?.object("range")?.object("start");
									targetLine = startObj?.int("line") ?? 0;
									targetCol = startObj?.int("character") ?? 0;
								}
							}
						}
					}
				}
			}
			if (label.length == 0)
				continue;
			final kind = item.int("kind") ?? 1;
			final offset = LspPositionCodec.toOffset(doc, line, col);
			out.push(LspInlayHint(line, col, offset, label, kind == 1, targetUri, targetLine, targetCol));
		}
		return out;
	}

	public static inline function field(name:String, value:JsonValue):JsonField
		return JsonField(name, value);

	public static inline function obj(fields:Array<JsonField>):JsonValue
		return Object(JsonObject.of(fields));
}
