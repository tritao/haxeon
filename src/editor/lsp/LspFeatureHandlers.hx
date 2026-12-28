package editor.lsp;

import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import compiler.core.Source.SourceFile;
import compiler.driver.CompilerServerProtocol.EditorAnswer;
import compiler.driver.CompilerServerProtocol.EditorQueryKind;
import compiler.driver.CompilerServerProtocol.ServedHierarchyItem;
import compiler.driver.CompilerServerProtocol.ServedSignature;
import compiler.service.LanguageService.TextEdit;
import compiler.service.SyntaxFeatures;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspProtocol.EncodedResult;
import editor.lsp.LspProtocol.LocalRequirement;
import editor.lsp.LspProtocol.LspRequestError;

private typedef SemanticTokenSnapshot = {
	final uri:String;
	final context:String;
	final data:Array<Int>;
}

/** An edit of a code action or a rename: its file on disk, its range as LSP's, and its text. */
private typedef ActionEdit = {
	final path:String;
	final range:Dynamic;
	final newText:String;
}

/** The LSP positions of offsets asked for in order, found in one pass over the text instead of a search and a line's scan each. */
private class PositionCursor {
	final source:SourceFile;
	var offset = 0;

	public var line(default, null) = 0;

	/** In UTF-16 units, as LSP counts. */
	public var character(default, null) = 0;

	public function new(source:SourceFile)
		this.source = source;

	/** Moves to `target`; one before the last, or outside the text, is looked up on its own (`SourceFile.lspPosition`). */
	public function moveTo(target:Int):Void {
		var bytes = source.bytes;
		if (target < offset || target > bytes.length) {
			var found = source.lspPosition(target);
			offset = target;
			line = found.line;
			character = found.character;
			return;
		}
		while (offset < target) {
			var code = bytes.get(offset++);
			if (code == "\n".code) {
				line++;
				character = 0;
			} else if (code < 0x80 || code >= 0xC0)
				// A sequence counts at its first byte: two units for the four-byte ones, one for the others.
				character += code >= 0xF0 ? 2 : 1;
		}
	}
}

/** Encodes tokens added in order, by their offsets in `source`, in LSP's relative encoding. */
private class SemanticTokenEncoder {
	public final data:Array<Int> = [];

	final positions:PositionCursor;
	var previousLine = 0;
	var previousCharacter = 0;

	public function new(source:SourceFile)
		positions = new PositionCursor(source);

	/** Adds the token from `start` to `end`; one that is empty, on several lines, or of a type the legend lacks is left out. */
	public function add(start:Int, end:Int, type:String, modifiers:Array<String>):Void {
		positions.moveTo(start);
		var line = positions.line, character = positions.character;
		positions.moveTo(end);
		var length = positions.character - character,
			typeIndex = LspFeatureHandlers.SEMANTIC_TOKEN_TYPES.indexOf(type);
		if (positions.line != line || length <= 0 || typeIndex < 0)
			return;
		var modifierBits = 0;
		for (modifier in modifiers) {
			var modifierIndex = LspFeatureHandlers.SEMANTIC_TOKEN_MODIFIERS.indexOf(modifier);
			if (modifierIndex >= 0)
				modifierBits |= 1 << modifierIndex;
		}
		data.push(line - previousLine);
		data.push(line == previousLine ? character - previousCharacter : character);
		data.push(length);
		data.push(typeIndex);
		data.push(modifierBits);
		previousLine = line;
		previousCharacter = character;
	}
}

/** Language feature request handlers (navigation, completion, symbols, actions, hierarchy, formatting, semantic tokens). */
@:allow(editor.lsp)
class LspFeatureHandlers {
	static final SEMANTIC_TOKEN_TYPES = [
		"namespace",
		"type",
		"class",
		"enum",
		"interface",
		"struct",
		"typeParameter",
		"parameter",
		"variable",
		"property",
		"enumMember",
		"event",
		"function",
		"method",
		"macro",
		"keyword",
		"modifier",
		"comment",
		"string",
		"number",
		"regexp",
		"operator",
		"decorator"
	];
	static final SEMANTIC_TOKEN_MODIFIERS = [
		"declaration",
		"definition",
		"readonly",
		"static",
		"deprecated",
		"abstract",
		"async",
		"modification",
		"documentation",
		"defaultLibrary"
	];

	final semanticTokenMutex = new sys.thread.Mutex();
	final semanticTokenSnapshots:Map<String, SemanticTokenSnapshot> = [];
	final semanticTokenOrder:Array<String> = [];
	var semanticTokenSequence = 0;
	var completionSnippets = false;

	function new() {}

	function documentSymbols(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = protocol.document(request);
		return protocol.servedOrLocal(document, DocumentSymbols, ByteOffset.ZERO, ByteOffset.ZERO, token, CurrentTypes,
			served -> [for (symbol in served.symbols ?? [])
			({
				name: symbol.name,
				kind: symbolKind(symbol.kind),
				detail: symbol.detail,
				range: LspProtocol.servedRangeJson(symbol.range),
				selectionRange: LspProtocol.servedRangeJson(symbol.range)
			}:Dynamic)],
			local -> [for (symbol in local.documentSymbols(protocol.compilerPath(document)))
			({
				name: symbol.name,
				kind: symbolKind(symbol.kind),
				detail: symbol.detail,
				range: document.spanRange(symbol.span),
				selectionRange: document.spanRange(symbol.span)
			}:Dynamic)]);
	}

	function workspaceSymbols(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Array<Dynamic> {
		protocol.lastQueryServed = false;
		var query = LspProtocol.requiredString(LspProtocol.required(request, "params"), "query"),
			configuration = protocol.currentConfiguration(),
			served = configuration == null
				? null : protocol.servedProgramQuery(configuration, WorkspaceSymbols, token, query);
		// A served symbol has its location whole, so it is not resolved again.
		if (served != null)
			return [for (symbol in served.workspaceSymbols ?? [])
				{
					name: symbol.name,
					kind: symbolKind(symbol.kind),
					containerName: symbol.container,
					tags: symbol.deprecated ? [1] : null,
					location: protocol.servedLocationJson(symbol.range)
				}];
		return [for (symbol in protocol.localService().workspaceSymbols(query, token))
			{
				name: symbol.name,
				kind: symbolKind(symbol.kind),
				containerName: symbol.container,
				tags: symbol.deprecated ? [1] : null,
				location: {uri: protocol.documents.uri(protocol.project.diskPath(symbol.path))},
				data: {identity: symbol.identity, revision: symbol.revision}
			}];
	}

	function resolveWorkspaceSymbol(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Dynamic {
		var item:Dynamic = LspProtocol.required(request, "params"),
			data = LspProtocol.required(item, "data"),
			identity = LspProtocol.requiredString(data, "identity"),
			revision = LspProtocol.requiredInt(data, "revision");
		token.check();
		var symbol = protocol.localService().resolveWorkspaceSymbol(identity, revision);
		if (symbol == null)
			throw new LspRequestError(-32801, "Workspace symbol no longer matches its source revision");
		Reflect.setField(item, "location", {
			uri: protocol.documents.uri(protocol.project.diskPath(symbol.path)),
			range: LspProtocol.sourceRange(symbol.span.file, symbol.span.start, symbol.span.end)
		});
		if (symbol.deprecated)
			Reflect.setField(item, "tags", [1]);
		return item;
	}

	function completion(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Dynamic {
		// Triggers cannot differ by language: the ones for HXON start nothing in Haxeon source.
		var context:Dynamic = Reflect.field(LspProtocol.required(request, "params"), "context"),
			trigger:Dynamic = context == null ? null : Reflect.field(context, "triggerCharacter");
		if (trigger == "\"" || trigger == "#")
			return {isIncomplete: false, items: []};
		var document = protocol.document(request),
			offset = LspProtocol.positionOffset(document, LspProtocol.position(request)),
			start = identifierStart(document.snapshot, offset);
		// A served item comes with the import it adds, so it is not resolved again: its revision is the session's.
		return protocol.servedOrLocal(document, Completion, offset, offset, token, AnyAnalysis,
			served -> ({isIncomplete: served.incomplete == true,
			items: [for (item in served.items ?? []) {
				var result = completionItemJson(document, start, offset, item.label, item.kind, item.detail,
					item.sortText,
					item.insertText);
				if (item.edits.length > 0)
					Reflect.setField(result, "additionalTextEdits", [for (edit in item.edits)
						{
							range: LspProtocol.servedRangeJson(edit.range), newText: edit.text
						}]);
				result;
			}]}:Dynamic),
				local -> {
			var completion = local.completeResult(protocol.compilerPath(document), offset.toInt(), token,
				protocol.documentSync.deferDiagnostics);
			return ({isIncomplete: completion.isIncomplete,
				items: [for (item in completion.items) {
					var result = completionItemJson(document, start, offset, item.label, item.kind, item.detail,
						item.sortText,
						item.insertText);
					if (item.identity != null) Reflect.setField(result, "data", {
						uri: document.uri,
						identity: item.identity,
						revision: item.revision,
						importPath: item.importPath
					});
					result;
				}]}:Dynamic);
		});
	}

	/** A completion item that replaces the identifier from `start` to `offset` of `document`. */
	function completionItemJson(document:LspDocument, start:ByteOffset, offset:ByteOffset, label:String, kind:String,
			detail:String, sortText:Null<String>, insertText:Null<String>):Dynamic {
		var insertion = insertText == null ? label : insertText,
			snippet = completionSnippets && StringTools.endsWith(insertion, "(");
		return {
			label: label,
			kind: completionKind(kind),
			detail: detail,
			sortText: sortText,
			insertTextFormat: snippet ? 2 : 1,
			textEdit: {
				range: document.range(start, offset),
				newText: snippet ? insertion + "${1})" : insertion
			}
		};
	}

	function resolveCompletion(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Dynamic {
		var item:Dynamic = LspProtocol.required(request, "params"),
			data:Dynamic = Reflect.field(item, "data");
		if (data == null)
			return item;
		var uri = LspProtocol.requiredString(data, "uri"),
			document = protocol.documents.get(uri),
			identity = LspProtocol.requiredString(data, "identity"),
			revision = LspProtocol.requiredInt(data, "revision"),
			importPath:Dynamic = Reflect.field(data, "importPath");
		if (importPath != null && !(importPath is String))
			throw new LspRequestError(-32602, "Invalid completion import path");
		token.check();
		var path = protocol.compilerPath(document),
			resolved = protocol.localService().resolveCompletion(path, identity, revision, cast importPath);
		if (resolved == null)
			throw new LspRequestError(-32801, "Completion item no longer matches the current document version");
		Reflect.setField(item, "detail", resolved.detail);
		Reflect.setField(item, "documentation", {kind: "markdown", value: resolved.documentation});
		Reflect.setField(item, "additionalTextEdits", [for (edit in resolved.edits)
			{
				range: document.spanRange(edit.span), newText: edit.replacement
			}]);
		return item;
	}

	function documentHighlights(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = protocol.document(request),
			offset = LspProtocol.positionOffset(document, LspProtocol.position(request));
		return protocol.servedOrLocal(document, DocumentHighlights, offset, offset, token, CurrentTypes,
			served -> [for (highlight in served.highlights ?? [])
			({
				range: LspProtocol.servedRangeJson(highlight.range), kind: highlight.write ? 3 : 2
			}:Dynamic)],
			local -> [
				for (highlight in local.documentHighlights(protocol.compilerPath(document), offset.toInt(), token))
					({
						range: document.spanRange(highlight.span), kind: highlight.write ? 3 : 2
					}:Dynamic)
			]);
	}

	function semanticTokens(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Dynamic {
		var document = protocol.document(request);
		var data = encodedSemanticTokens(protocol, document, token),
			resultId = rememberSemanticTokens(protocol, document.uri, data);
		return allSemanticTokens(data, resultId);
	}

	/** A `SemanticTokens` answer: about a hundred thousand numbers for a large file. */
	static function allSemanticTokens(data:Array<Int>, resultId:String):EncodedResult
		return new EncodedResult('{"data":${integersJson(data)},"resultId":${haxe.Json.stringify(resultId)}}');

	/** `values`, none of them negative, as a JSON array. */
	static function integersJson(values:Array<Int>):String {
		var length = 2;
		for (value in values) {
			var rest = value;
			do {
				length++;
				rest = Std.int(rest / 10);
			} while (rest > 0);
			length++;
		}
		if (values.length > 0)
			length--;
		// Written from the end, where each number's last digit is.
		var text = haxe.io.Bytes.alloc(length), position = length - 1, index = values.length;
		text.set(position, "]".code);
		while (index-- > 0) {
			var rest = values[index];
			do {
				var tenth = Std.int(rest / 10);
				text.set(--position, "0".code + rest - tenth * 10);
				rest = tenth;
			} while (rest > 0);
			if (index > 0)
				text.set(--position, ",".code);
		}
		text.set(0, "[".code);
		return text.getString(0, length);
	}

	/**
	 * The tokens of the range asked for, which an editor shows of the visible lines while the whole file's are on their way. No
	 * delta is relative to them, so they are not remembered.
	 */
	function semanticTokenRange(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Dynamic {
		var document = protocol.document(request),
			range = LspProtocol.required(LspProtocol.required(request, "params"), "range"),
			start = LspProtocol.positionOffset(document, LspProtocol.required(range, "start")),
			end = LspProtocol.positionOffset(document, LspProtocol.required(range, "end"));
		return {data: end.toInt() <= start.toInt() ? [] : encodedSemanticTokens(protocol, document, token, start, end)};
	}

	function semanticTokenDelta(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Dynamic {
		var document = protocol.document(request),
			previousId = LspProtocol.requiredString(LspProtocol.required(request, "params"), "previousResultId"),
			previous = semanticTokenSnapshot(previousId),
			data = encodedSemanticTokens(protocol, document, token),
			resultId = rememberSemanticTokens(protocol, document.uri, data);
		if (previous == null || previous.uri != document.uri
			|| previous.context != semanticTokenContext(protocol, document))
			return allSemanticTokens(data, resultId);
		var oldTokens = Std.int(previous.data.length / 5), newTokens = Std.int(data.length / 5), prefix = 0;
		while (prefix < oldTokens && prefix < newTokens && sameSemanticToken(previous.data, data, prefix, prefix)) {
			token.check();
			prefix++;
		}
		var suffix = 0;
		while (suffix < oldTokens - prefix
			&& suffix < newTokens - prefix
			&& sameSemanticToken(previous.data, data, oldTokens - suffix - 1, newTokens - suffix - 1)) {
			token.check();
			suffix++;
		}
		if (prefix == oldTokens && prefix == newTokens)
			return {edits: [], resultId: resultId};
		// Include the first unchanged suffix token because its delta is relative to the replaced predecessor.
		var rebase = suffix > 0 ? 1 : 0,
			oldEnd = oldTokens - suffix + rebase,
			newEnd = newTokens - suffix + rebase,
			start = prefix * 5,
			deleteCount = (oldEnd - prefix) * 5,
			replacement = data.slice(start, newEnd * 5);
		if (replacement.length + 3 >= data.length)
			return allSemanticTokens(data, resultId);
		return {edits: [{start: start, deleteCount: deleteCount, data: replacement}], resultId: resultId};
	}

	/** `document`'s tokens encoded: those from `start` to `end`, or all of them when no range is given. */
	function encodedSemanticTokens(protocol:LspProtocol, document:LspDocument, token:CancellationToken,
			?start:ByteOffset, ?end:ByteOffset):Array<Int> {
		var from = start ?? ByteOffset.ZERO,
			to = end ?? ByteOffset.ZERO,
			last = end == null ? document.snapshot.byteLength : end.toInt(),
			encoder = new SemanticTokenEncoder(document.snapshot);
		protocol.servedOrLocal(document, SemanticTokens, from, to, token, NavigationSyntax, served -> {
			for (semantic in served.tokens ?? []) {
				token.check();
				// A server from before ranges answers with the whole file's.
				if (semantic.end > from.toInt() && semantic.start < last)
					encoder.add(semantic.start, semantic.end, semantic.type, semantic.modifiers);
			}
			return true;
		}, local -> {
			for (semantic in local.semanticTokens(protocol.compilerPath(document), token, from.toInt(), last)) {
				token.check();
				encoder.add(semantic.span.start, semantic.span.end, semantic.type, semantic.modifiers);
			}
			return true;
		});
		return encoder.data;
	}

	function codeActions(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = protocol.document(request),
			params = LspProtocol.required(request, "params"),
			range = LspProtocol.required(params, "range"),
			start = LspProtocol.positionOffset(document, LspProtocol.required(range, "start")),
			end = LspProtocol.positionOffset(document, LspProtocol.required(range, "end"));
		token.check();
		var actions = protocol.servedOrLocal(document, CodeActions, start, end, token, AnyAnalysis,
			served -> [for (action in served.actions ?? [])
			codeActionJson(protocol, action.title, action.preferred,
			CheckSessions.diagnostics(document.snapshot, [action.diagnostic])[0], [for (edit in action.edits)
			{
				path: edit.range.path,
				range: LspProtocol.servedRangeJson(edit.range),
				newText: edit.text
			}])],
			local -> [for (action in local.codeActions(protocol.compilerPath(document), start.toInt(), end.toInt()))
			codeActionJson(protocol, action.title, action.preferred, action.diagnostic,
			[for (edit in action.edits) codeActionEdit(protocol, edit)])]);
		for (lintAction in protocol.lint.codeActions(document, start.toInt(), end.toInt()))
			actions.push(lintAction);
		return actions;
	}

	/**
	 * An edit of the editor's own code action or rename, in the text of its file the editor holds: the open document's, else the
	 * disk's.
	 */
	function codeActionEdit(protocol:LspProtocol, edit:TextEdit):ActionEdit {
		var diskPath = protocol.project.diskPath(edit.path),
			open = protocol.documents.forPath(diskPath),
			target = open != null ? open.snapshot : protocol.closedSourceForPath(edit.path, diskPath);
		return {
			path: diskPath,
			range: LspProtocol.sourceRange(target, edit.span.start, edit.span.end),
			newText: edit.replacement
		};
	}

	/** A quick fix of `diagnostic` whose edits (`path` on disk, `range` as LSP's) are versioned for the documents open. */
	function codeActionJson(protocol:LspProtocol, title:String, preferred:Bool, diagnostic:Diagnostic,
			edits:Array<ActionEdit>):Dynamic
		return {
			title: title,
			kind: "quickfix",
			diagnostics: [LspDocumentSync.diagnosticJson(diagnostic)],
			isPreferred: preferred,
			edit: workspaceEditJson(protocol, edits)
		};

	/** The workspace edit of `edits` (a code action's or a rename's), by file, versioned for the documents open. */
	function workspaceEditJson(protocol:LspProtocol, edits:Array<ActionEdit>):Dynamic {
		var changes:Map<String, Array<Dynamic>> = [],
			openTargets:Map<String, LspDocument> = [],
			order:Array<String> = [];
		for (edit in edits) {
			var uri = protocol.documents.uri(edit.path),
				open = protocol.documents.forPath(edit.path),
				existing = changes.get(uri);
			if (existing == null) {
				changes.set(uri, existing = []);
				order.push(uri);
			}
			if (open != null)
				openTargets.set(uri, open);
			existing.push({range: edit.range, newText: edit.newText});
		}
		return {documentChanges: [for (uri in order)
			{
				textDocument: {
					uri: uri,
					version: protocol.versionOf(openTargets.get(uri))
				},
				edits: changes.get(uri)
			}]};
	}

	function inlayHints(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = protocol.document(request),
			range = LspProtocol.required(LspProtocol.required(request, "params"), "range"),
			start = LspProtocol.positionOffset(document, LspProtocol.required(range, "start")),
			end = LspProtocol.positionOffset(document, LspProtocol.required(range, "end"));
		return protocol.servedOrLocal(document, InlayHints, start, end, token, CurrentTypes,
			served -> [for (hint in served.hints ?? [])
			inlayHintJson(document, hint.position, hint.label, hint.kind, hint.paddingLeft, hint.paddingRight)],
			local -> [
				for (hint in local.inlayHints(protocol.compilerPath(document), start.toInt(), end.toInt(), token))
					inlayHintJson(document, hint.position, hint.label, hint.kind, hint.paddingLeft, hint.paddingRight)
			]);
	}

	static function inlayHintJson(document:LspDocument, position:Int, label:String, kind:String, paddingLeft:Bool,
			paddingRight:Bool):Dynamic
		return {
			position: document.position(ByteOffset.of(position)),
			label: label,
			kind: kind == "type" ? 1 : 2,
			paddingLeft: paddingLeft,
			paddingRight: paddingRight
		};

	function prepareCallHierarchy(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Dynamic {
		var document = protocol.document(request),
			offset = LspProtocol.positionOffset(document, LspProtocol.position(request));
		return protocol.servedOrLocal(document, PrepareCallHierarchy, offset, offset, token, CurrentTypes,
			function(served):Dynamic {
				var item = served.item;
				return item == null ? null : [servedHierarchyItemJson(protocol, item, document.path)];
			}, function(local):Dynamic {
			var item = local.prepareCallHierarchy(protocol.compilerPath(document), offset.toInt());
			return item == null || LspProtocol.placeholderPath(item.path) ? null : [callHierarchyItem(protocol, item)];
		});
	}

	function callHierarchyCalls(protocol:LspProtocol, request:Dynamic, token:CancellationToken,
			incoming:Bool):Array<Dynamic> {
		var item:Dynamic = LspProtocol.required(LspProtocol.required(request, "params"), "item"),
			data = LspProtocol.required(item, "data"),
			identity = LspProtocol.requiredString(data, "identity");
		protocol.lastQueryServed = false;
		if (Reflect.hasField(data, "servedFor")) {
			var served = servedHierarchyQuery(protocol, data, incoming ? IncomingCalls : OutgoingCalls, identity, token,
				"Call hierarchy item no longer matches its source revision"),
				origin = LspProtocol.requiredString(data, "servedFor");
			return [for (call in served.calls ?? [])
				incoming ? {
					from: servedHierarchyItemJson(protocol, call.item, origin),
					fromRanges: [for (range in call.ranges) LspProtocol.servedRangeJson(range)]
				} : {
					to: servedHierarchyItemJson(protocol, call.item, origin),
					fromRanges: [for (range in call.ranges) LspProtocol.servedRangeJson(range)]
				}];
		}
		var revision = LspProtocol.requiredInt(data, "revision");
		var local = protocol.localService();
		if (!local.isCallHierarchyCurrent(identity, revision))
			throw new LspRequestError(-32801, "Call hierarchy item no longer matches its source revision");
		var relations = incoming ? local.incomingCalls(identity, revision, token) : local.outgoingCalls(identity,
			revision, token);
		relations = [for (relation in relations) if (!LspProtocol.placeholderPath(relation.item.path)) relation];
		return incoming ? [for (relation in relations)
			{
				from: callHierarchyItem(protocol, relation.item),
				fromRanges: [for (range in relation.ranges) LspProtocol.sourceRange(range.file, range.start, range.end)]
			}] : [for (relation in relations)
			{
				to: callHierarchyItem(protocol, relation.item),
				fromRanges: [for (range in relation.ranges) LspProtocol.sourceRange(range.file, range.start, range.end)]
			}];
	}

	function callHierarchyItem(protocol:LspProtocol, item:compiler.service.LanguageService.CallHierarchyItem):Dynamic {
		var range = LspProtocol.sourceRange(item.span.file, item.span.start, item.span.end);
		return {
			name: item.name,
			kind: symbolKind(item.kind),
			detail: item.detail,
			uri: protocol.documents.uri(protocol.project.diskPath(item.path)),
			range: range,
			selectionRange: range,
			data: {
				identity: item.identity,
				revision: item.revision
			}
		};
	}

	function prepareTypeHierarchy(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Dynamic {
		var document = protocol.document(request),
			offset = LspProtocol.positionOffset(document, LspProtocol.position(request));
		return protocol.servedOrLocal(document, PrepareTypeHierarchy, offset, offset, token, CurrentTypes,
			function(served):Dynamic {
				var item = served.item;
				return item == null ? null : [servedHierarchyItemJson(protocol, item, document.path)];
			}, function(local):Dynamic {
			var item = local.prepareTypeHierarchy(protocol.compilerPath(document), offset.toInt());
			return item == null || LspProtocol.placeholderPath(item.path) ? null : [typeHierarchyItem(protocol, item)];
		});
	}

	function typeHierarchyTypes(protocol:LspProtocol, request:Dynamic, token:CancellationToken,
			supertypes:Bool):Array<Dynamic> {
		var item:Dynamic = LspProtocol.required(LspProtocol.required(request, "params"), "item"),
			data = LspProtocol.required(item, "data"),
			identity = LspProtocol.requiredString(data, "identity");
		protocol.lastQueryServed = false;
		if (Reflect.hasField(data, "servedFor")) {
			var served = servedHierarchyQuery(protocol, data, supertypes ? Supertypes : Subtypes, identity, token,
				"Type hierarchy item no longer matches its source revision"),
				origin = LspProtocol.requiredString(data, "servedFor");
			return [for (related in served.types ?? []) servedHierarchyItemJson(protocol, related, origin)];
		}
		var revision = LspProtocol.requiredInt(data, "revision");
		var local = protocol.localService();
		if (!local.isTypeHierarchyCurrent(identity, revision))
			throw new LspRequestError(-32801, "Type hierarchy item no longer matches its source revision");
		var related = supertypes ? local.typeSupertypes(identity, revision, token) : local.typeSubtypes(identity,
			revision, token);
		return [for (entry in related) if (!LspProtocol.placeholderPath(entry.path)) typeHierarchyItem(protocol,
			entry)];
	}

	/**
	 * A hierarchy item a check session answered, whose queries go to the session of the configuration of `origin`, the document it
	 * was prepared in (`servedFor`): its identity holds there across edits, where its revision would not.
	 */
	function servedHierarchyItemJson(protocol:LspProtocol, item:ServedHierarchyItem, origin:String):Dynamic {
		var range = LspProtocol.servedRangeJson(item.range);
		return {
			name: item.name,
			kind: symbolKind(item.kind),
			detail: item.detail,
			uri: protocol.documents.uri(item.range.path),
			range: range,
			selectionRange: range,
			data: {identity: item.identity, servedFor: origin}
		};
	}

	/**
	 * `kind` of the hierarchy item a check session answered (`data`), in the session of the configuration of the document it was
	 * prepared in. The editor's own compilers know neither the session's items nor its revisions: when no session answers now, the
	 * item is reported as changed (`stale`), and the editor prepares it again, from them.
	 */
	function servedHierarchyQuery(protocol:LspProtocol, data:Dynamic, kind:EditorQueryKind, identity:String,
			token:CancellationToken, stale:String):EditorAnswer {
		var configuration = protocol.project.configurationFor(LspProtocol.requiredString(data, "servedFor"),
			protocol.activeConfigurationId),
			served = configuration == null
				? null : protocol.servedProgramQuery(configuration, kind, token, null, identity);
		if (served == null)
			throw new LspRequestError(-32801, stale);
		return served;
	}

	function typeHierarchyItem(protocol:LspProtocol, item:compiler.service.LanguageService.TypeHierarchyItem):Dynamic {
		var range = LspProtocol.sourceRange(item.span.file, item.span.start, item.span.end);
		return {
			name: item.name,
			kind: symbolKind(item.kind),
			detail: item.detail,
			uri: protocol.documents.uri(protocol.project.diskPath(item.path)),
			range: range,
			selectionRange: range,
			data: {
				identity: item.identity,
				revision: item.revision
			}
		};
	}

	/**
	 * The defines `document`'s configuration compiles it with, which decide its conditional compilation for the features that read
	 * only its syntax (`SyntaxFeatures`): those answer of the document's text alone, so no compiler, a session's or the editor's,
	 * loads or analyses anything for them.
	 */
	function syntaxDefines(protocol:LspProtocol, document:LspDocument):Map<String, String> {
		var configuration = protocol.project.configurationFor(document.path, protocol.activeConfigurationId),
			defines = configuration == null
				? compiler.backend.BackendTargets.defines("hl") : configuration.defines.copy();
		return [for (define in defines) define => "1"];
	}

	function foldingRanges(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = protocol.document(request);
		var result:Array<Dynamic> = [];
		for (fold in SyntaxFeatures.foldingRanges(document.snapshot, syntaxDefines(protocol, document))) {
			token.check();
			var start:Dynamic = document.position(ByteOffset.of(fold.span.start)),
				end:Dynamic = document.position(ByteOffset.of(fold.span.end));
			if (start.line < end.line)
				result.push({
					startLine: start.line,
					startCharacter: start.character,
					endLine: end.line,
					endCharacter: end.character,
					kind: fold.kind
				});
		}
		return result;
	}

	function formatting(protocol:LspProtocol, request:Dynamic, token:CancellationToken, ranged:Bool):Array<Dynamic> {
		token.check();
		// The editor's tabSize and insertSpaces are ignored: the project's haxeon.toml decides (ProjectFormat), so a file formats the
		// same from every editor and from `haxeon fmt`. Read fresh per request, so an edit to the setting takes effect at once.
		var document = protocol.document(request),
			params = LspProtocol.required(request, "params"),
			start = ByteOffset.ZERO,
			end = ByteOffset.endOf(document.snapshot);
		if (ranged) {
			var range = LspProtocol.required(params, "range"),
				startPosition = LspProtocol.required(range, "start"),
				endPosition = LspProtocol.required(range, "end");
			start = document.offset(LspProtocol.requiredInt(startPosition, "line"),
				LspProtocol.requiredInt(startPosition, "character"));
			end = document.offset(LspProtocol.requiredInt(endPosition, "line"),
				LspProtocol.requiredInt(endPosition, "character"));
		}
		var edits = SyntaxFeatures.format(protocol.project.compilerPath(document.path), document.snapshot,
			start.toInt(),
			end.toInt(), new compiler.formatter.ProjectFormat().forFile(document.path));
		return [for (edit in edits)
			{
				range: document.spanRange(edit.span), newText: edit.replacement
			}];
	}

	function selectionRanges(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = protocol.document(request),
			positions:Array<Dynamic> = cast LspProtocol.required(LspProtocol.required(request, "params"), "positions"),
			offsets:Array<Int> = [];
		for (position in positions) {
			token.check();
			offsets.push(LspProtocol.positionOffset(document, position).toInt());
		}
		return [
			for (spans in SyntaxFeatures.selectionRanges(document.snapshot, syntaxDefines(protocol, document), offsets))
				selectionRange(document, spans)
		];
	}

	static function selectionRange(document:LspDocument, spans:Array<compiler.core.Source.SourceSpan>):Dynamic {
		var parent:Dynamic = null, index = spans.length - 1;
		while (index >= 0) {
			var item:Dynamic = {range: document.spanRange(spans[index])};
			if (parent != null)
				Reflect.setField(item, "parent", parent);
			parent = item;
			index--;
		}
		return parent;
	}

	function documentLinks(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = protocol.document(request);
		return [for (link in SyntaxFeatures.documentLinks(document.snapshot, syntaxDefines(protocol, document),
			module -> linkedModuleFile(protocol, module), token))
			{
				range: document.spanRange(link.span),
				target: protocol.documents.uri(protocol.project.diskPath(link.targetPath)),
				tooltip: link.tooltip
			}];
	}

	/**
	 * The file an import of `module` opens: a workspace module's or an open document's (`sources`), else the standard library's,
	 * so a link needs no compiler to have loaded it.
	 */
	function linkedModuleFile(protocol:LspProtocol, module:String):Null<String> {
		var path = protocol.sources.pathOf(module);
		if (path != null)
			return path;
		var stdlibRoot = sys.FileSystem.absolutePath(protocol.stdlib),
			parts = module.split("."),
			standard = haxe.io.Path.join([stdlibRoot].concat(parts)) + ".hx";
		if (sys.FileSystem.exists(standard))
			return standard;
		var compat = haxe.io.Path.join([stdlibRoot, "compat"].concat(parts)) + ".hx";
		return sys.FileSystem.exists(compat) ? compat : null;
	}

	function hover(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Dynamic {
		var document = protocol.document(request),
			offset = LspProtocol.positionOffset(document, LspProtocol.position(request));
		return protocol.servedOrLocal(document, Hover, offset, offset, token, AnyAnalysis,
			served -> hoverJson(served.hover, served.documentation),
			local -> {
				var path = protocol.compilerPath(document),
					value = local.hover(path, offset.toInt()),
					documentation = local.hoverDocumentation(path, offset.toInt());
				if (value == null)
					value = local.importHover(path, offset.toInt());
				return hoverJson(value, documentation == null ? null : documentation.markdown);
			});
	}

	/** A hover of `value` (code) and its `documentation` (Markdown, empty or null for none); null without a value. */
	static function hoverJson(value:Null<String>, documentation:Null<String>):Dynamic
		return value == null ? null : documentation == null || documentation.length == 0 ? {
			contents: {kind: "plaintext", value: value}
		} : {
			contents: {kind: "markdown", value: "```haxe\n" + value + "\n```\n\n" + documentation}
		};

	function signatureHelp(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Dynamic {
		var document = protocol.document(request),
			offset = LspProtocol.positionOffset(document, LspProtocol.position(request));
		var signature = protocol.servedOrLocal(document, EditorQueryKind.SignatureHelp, offset, offset, token,
			AnyAnalysis,
			served -> served.signature,
			local -> {
				var value = local.signatureHelp(protocol.compilerPath(document), offset.toInt());
				return (value == null ? null : {
					label: value.label,
					parameters: value.parameters,
					activeParameter: value.activeParameter,
					documentation: value.documentation,
					parameterDocumentation: value.parameterDocumentation
				}:Null<ServedSignature>);
			});
		return signatureHelpJson(signature);
	}

	static function signatureHelpJson(value:Null<ServedSignature>):Dynamic {
		return value == null ? null : {
			signatures: [{
				label: value.label,
				documentation: value.documentation == null ? null : {
					kind: "markdown",
					value: value.documentation
				},
				parameters: [for (index in 0...value.parameters.length)
					{
						label: value.parameters[index],
						documentation: (value.parameterDocumentation == null
							|| value.parameterDocumentation[index] == null) ? null : {
								kind: "markdown",
								value: value.parameterDocumentation[index]
							}
					}]
			}],
			activeSignature: 0,
			activeParameter: value.activeParameter
		};
	}

	function definition(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Dynamic {
		protocol.lastForegroundAnalysisMs = 0;
		var document = protocol.document(request),
			offset = LspProtocol.positionOffset(document, LspProtocol.position(request)),
			served = protocol.servedQuery(document, Definition, offset, offset, token);
		if (served != null) {
			var range = served.definition;
			return range == null ? null : protocol.servedLocationJson(range);
		}
		var path = protocol.compilerPath(document);
		if (!protocol.localService().isCurrent(path)) {
			var fastImport = protocol.localService().importDefinition(path, offset.toInt());
			if (fastImport != null && fastImport.stale != true && !LspProtocol.placeholderPath(fastImport.path))
				return protocol.locationJson(fastImport.path, fastImport.span.start, fastImport.span.end,
					fastImport.span.file);
		}
		protocol.ensureAnalyzed(document, token);
		var local = protocol.localService(),
			location = local.definition(path, offset.toInt());
		if (location == null || location.stale == true)
			location = local.importDefinition(path, offset.toInt());
		if (location == null) {
			protocol.requireNavigationSyntax(document);
			if (!local.isCurrent(path) && protocol.foregroundAnalysisFailure != null)
				throw new LspRequestError(-32801,
					"Definition could not be resolved because analysis failed: " + protocol.foregroundAnalysisFailure);
			return null;
		}
		return (location.stale == true
			|| LspProtocol.placeholderPath(location.path)) ? null : protocol.locationJson(location.path,
			location.span.start, location.span.end, location.span.file);
	}

	function typeDefinition(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Dynamic {
		var document = protocol.document(request),
			offset = LspProtocol.positionOffset(document, LspProtocol.position(request));
		return protocol.servedOrLocal(document, TypeDefinition, offset, offset, token, NavigationSyntax,
			function(served):Dynamic {
				var range = served.definition;
				return range == null ? null : protocol.servedLocationJson(range);
			}, function(local):Dynamic {
			var path = protocol.compilerPath(document),
				location = local.typeDefinition(path, offset.toInt(), token);
			if (location == null && !local.isCurrent(path) && protocol.foregroundAnalysisFailure != null)
				throw new LspRequestError(-32801,
					"Type information is unavailable because analysis failed: " + protocol.foregroundAnalysisFailure);
			return (location == null || location.stale == true
				|| LspProtocol.placeholderPath(location.path)) ? null : protocol.locationJson(location.path,
				location.span.start, location.span.end, location.span.file);
		});
	}

	function implementations(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = protocol.document(request),
			offset = LspProtocol.positionOffset(document, LspProtocol.position(request));
		return protocol.servedOrLocal(document, Implementations, offset, offset, token, CurrentTypes,
			served -> [for (range in served.locations ?? []) protocol.servedLocationJson(range)],
			local -> [
				for (location in local.implementations(protocol.compilerPath(document), offset.toInt(), token))
					if (!LspProtocol.placeholderPath(location.path))
					protocol.locationJson(location.path, location.span.start, location.span.end, location.span.file)
			]);
	}

	function references(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Array<Dynamic> {
		var document = protocol.document(request),
			offset = LspProtocol.positionOffset(document, LspProtocol.position(request));
		return protocol.servedOrLocal(document, References, offset, offset, token, CurrentTypes,
			served -> [for (range in served.locations ?? []) protocol.servedLocationJson(range)],
			local -> [
				for (location in local.references(protocol.compilerPath(document), offset.toInt(), token))
					if (!LspProtocol.placeholderPath(location.path))
					protocol.locationJson(location.path, location.span.start, location.span.end, location.span.file)
			]);
	}

	function prepareRename(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Dynamic {
		var document = protocol.document(request),
			offset = LspProtocol.positionOffset(document, LspProtocol.position(request));
		return protocol.servedOrLocal(document, PrepareRename, offset, offset, token, ResolvedNames,
			function(served):Dynamic {
				var target = served.target;
				return target == null ? null : {
					range: LspProtocol.servedRangeJson(target),
					placeholder: served.placeholder ?? ""
				};
			}, function(local):Dynamic {
			var target = local.renameTarget(protocol.compilerPath(document), offset.toInt());
			return target == null ? null : {
				range: document.spanRange(target.span),
				placeholder: target.name
			};
		});
	}

	function rename(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Dynamic {
		var document = protocol.document(request),
			offset = LspProtocol.positionOffset(document, LspProtocol.position(request)),
			newName = LspProtocol.requiredString(LspProtocol.required(request, "params"), "newName");
		var edits = protocol.servedOrLocal(document, Rename, offset, offset, token, ResolvedNames,
			served -> [for (edit in served.edits ?? [])
			({
				path: edit.range.path,
				range: LspProtocol.servedRangeJson(edit.range),
				newText: edit.text
			}:ActionEdit)],
			local -> [for (edit in local.rename(protocol.compilerPath(document), offset.toInt(), newName, token)) {
				if (edit.stale == true)
					throw new LspRequestError(-32801, "Rename result is based on stale source");
				codeActionEdit(protocol, edit);
			}], newName);
		return workspaceEditJson(protocol, edits);
	}

	/** The start of the identifier (ASCII letters, digits, `_`) that ends at `position` of `source`. */
	static function identifierStart(source:SourceFile, position:ByteOffset):ByteOffset {
		var bytes = source.bytes, start = ByteOffset.min(position, ByteOffset.endOf(source)).toInt();
		while (start > 0) {
			var code = bytes.get(start - 1);
			if (!((code >= 65 && code <= 90) || (code >= 97 && code <= 122) || (code >= 48 && code <= 57)
				|| code == 95))
				break;
			start--;
		}
		return ByteOffset.of(start);
	}

	function rememberSemanticTokens(protocol:LspProtocol, uri:String, data:Array<Int>):String {
		var document = protocol.documents.get(uri),
			context = semanticTokenContext(protocol, document);
		semanticTokenMutex.acquire();
		var id = context + ":" + document.version + ":" + semanticTokenSequence++;
		semanticTokenSnapshots.set(id, {uri: uri, context: context, data: data.copy()});
		semanticTokenOrder.push(id);
		while (semanticTokenOrder.length > 64) {
			var oldest = semanticTokenOrder.shift();
			if (oldest != null)
				semanticTokenSnapshots.remove(oldest);
		}
		semanticTokenMutex.release();
		return id;
	}

	function semanticTokenSnapshot(id:String):Null<SemanticTokenSnapshot> {
		semanticTokenMutex.acquire();
		var snapshot = semanticTokenSnapshots.get(id),
			result:Null<SemanticTokenSnapshot> = snapshot == null ? null : {
				uri: snapshot.uri,
				context: snapshot.context,
				data: snapshot.data.copy()
			};
		semanticTokenMutex.release();
		return result;
	}

	function semanticTokenContext(protocol:LspProtocol, document:LspDocument):String {
		return protocol.diagnosticContext(document.path);
	}

	function clearSemanticTokenSnapshots(uri:String):Void {
		semanticTokenMutex.acquire();
		var retained = [];
		for (id in semanticTokenOrder) {
			var snapshot = semanticTokenSnapshots.get(id);
			if (snapshot != null && snapshot.uri == uri)
				semanticTokenSnapshots.remove(id);
			else
				retained.push(id);
		}
		semanticTokenOrder.truncate(0);
		for (id in retained)
			semanticTokenOrder.push(id);
		semanticTokenMutex.release();
	}

	function clearAllSemanticTokenSnapshots():Void {
		semanticTokenMutex.acquire();
		semanticTokenSnapshots.clear();
		semanticTokenOrder.truncate(0);
		semanticTokenMutex.release();
	}

	static function sameSemanticToken(left:Array<Int>, right:Array<Int>, leftIndex:Int, rightIndex:Int):Bool {
		var leftOffset = leftIndex * 5, rightOffset = rightIndex * 5;
		for (part in 0...5)
			if (left[leftOffset + part] != right[rightOffset + part])
				return false;
		return true;
	}

	static function symbolKind(kind:String):Int
		return switch kind {
			case "class": 5;
			case "struct": 23;
			case "method": 6;
			case "field": 8;
			case "function": 12;
			case "enum": 10;
			case "interface": 11;
			case "type": 26;
			default: 13;
		};

	static function completionKind(kind:String):Int
		return switch kind {
			case "method": 2;
			case "function": 3;
			case "field": 5;
			case "class": 7;
			case "struct": 22;
			case "interface": 8;
			case "enum": 13;
			case "enumCase": 20;
			default: 6;
		};
}
