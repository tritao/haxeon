package editor.lsp;

import compiler.core.CancellationError;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import compiler.core.Source.SourceFile;
import compiler.service.EditorMessages.EditorAnswer;
import compiler.service.EditorMessages.EditorQueryKind;
import compiler.service.EditorMessages.ServedHierarchyItem;
import compiler.service.EditorMessages.ServedSignature;
import compiler.service.LanguageService;
import compiler.service.LanguageService.SymbolLocation;
import compiler.service.LanguageService.TextEdit;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspProtocol.LocalRequirement;
import editor.lsp.LspProtocol.LspRequestError;
import editor.lsp.LspWire.FileEdit;
import editor.lsp.LspWire.LspCompletionItem;
import editor.lsp.LspWire.LspJson;
import editor.lsp.LspWire.LspRange;
import runtime.DynamicAccess;
import std.json.JsonWriter;
import std.thread.Mutex;
import workspace.ModuleRenames;
import workspace.ModuleRenames.PathRename;
import workspace.ProjectWorkspace;

/** A whole document's tokens as they were answered under `id`, which a delta can be relative to. */
private typedef SemanticTokenSnapshot = {
	final id:String;
	final context:String;
	final data:Array<Int>;
}

/**
 * A request at a cursor or over a range of its document, which a check session answers, else the editor's own compiler
 * (`LspProtocol.servedOrLocal`).
 */
private class DocumentQuery {
	public final protocol:LspProtocol;
	public final document:LspDocument;
	public final start:ByteOffset;
	public final end:ByteOffset;
	public final token:CancellationToken;

	function new(protocol:LspProtocol, document:LspDocument, start:ByteOffset, end:ByteOffset,
			token:CancellationToken) {
		this.protocol = protocol;
		this.document = document;
		this.start = start;
		this.end = end;
		this.token = token;
	}

	/** Of the `position` parameter of `request`. */
	public static function at(protocol:LspProtocol, request:Dynamic, token:CancellationToken):DocumentQuery {
		var document = protocol.document(request),
			offset = LspWire.positionOffset(document, LspWire.position(request));
		return new DocumentQuery(protocol, document, offset, offset, token);
	}

	/** Of the `range` parameter of `request`. */
	public static function over(protocol:LspProtocol, request:Dynamic, token:CancellationToken):DocumentQuery {
		var document = protocol.document(request),
			range = LspWire.rangeParameter(document, request);
		return new DocumentQuery(protocol, document, range.start, range.end, token);
	}

	/** `local` is given the compiler and the document's path in it. */
	public function answer<T>(kind:EditorQueryKind, requirement:LocalRequirement, served:(EditorAnswer) -> T,
			local:(LanguageService, String) -> T, ?text:String):T
		return protocol.servedOrLocal(document, kind, start, end, token, requirement, served,
			service -> local(service, protocol.compilerPath(document)), text);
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

	/**
	 * How many of its latest token answers a document keeps. An editor asks for changes since the last one it applied, which is
	 * at most a few behind when it gives up requests while its user types; one older is answered in full. A large file's answer
	 * is some 400 KB.
	 */
	static inline final KEPT_TOKEN_RESULTS = 8;

	final semanticTokenMutex = new Mutex();

	/** Each open document's latest token answers, by URI, the oldest first. */
	final semanticTokenSnapshots:Map<String, Array<SemanticTokenSnapshot>> = [];

	var semanticTokenSequence = 0;
	var completionSnippets = false;

	function new() {}

	function documentSymbols(protocol:LspProtocol, request:Dynamic, token:CancellationToken):LspJson {
		var document = protocol.document(request);
		return protocol.servedOrLocal(document, DocumentSymbols, ByteOffset.ZERO, ByteOffset.ZERO, token, CurrentTypes,
			served -> LspWire.list([
				for (symbol in served.symbols ?? [])
					LspWire.documentSymbol(symbol.name, symbol.kind, symbol.detail, LspWire.servedRange(symbol.range))
			]), local -> LspWire.list([
				for (symbol in local.documentSymbols(protocol.compilerPath(document)))
					LspWire.documentSymbol(symbol.name, symbol.kind, symbol.detail,
					LspWire.range(document, symbol.span.start, symbol.span.end))
			]));
	}

	function workspaceSymbols(protocol:LspProtocol, request:Dynamic, token:CancellationToken):LspJson {
		protocol.lastQueryServed = false;
		var query = LspWire.requiredString(LspWire.required(request, "params"), "query"),
			configuration = protocol.currentConfiguration(),
			served = configuration == null
				? null : protocol.servedProgramQuery(configuration, WorkspaceSymbols, token, query);
		// A served symbol has its location whole, so it is not resolved again.
		if (served != null)
			return LspWire.list([for (symbol in served.workspaceSymbols ?? []) {
				var location = protocol.servedLocationJson(symbol.range);
				LspWire.workspaceSymbol(symbol.name, symbol.kind, symbol.container, symbol.deprecated,
					location.uri, location.range);
			}]);
		return LspWire.list([
			for (symbol in protocol.localService().workspaceSymbols(query, token))
				LspWire.workspaceSymbol(symbol.name, symbol.kind, symbol.container, symbol.deprecated,
				protocol.documents.uri(protocol.project.diskPath(symbol.path)), null,
				symbolData(symbol.identity, symbol.revision))
		]);
	}

	/** What a follow-up request sends back of an item: the declaration's identity, at its source revision. */
	static function symbolData(identity:String, revision:Int):LspJson
		return LspWire.json(out -> out.beginObject().name("identity").string(identity).name("revision").int(revision)
			.endObject());

	function resolveWorkspaceSymbol(protocol:LspProtocol, request:Dynamic, token:CancellationToken):LspJson {
		var item:Dynamic = LspWire.required(request, "params"),
			data = LspWire.required(item, "data"),
			identity = LspWire.requiredString(data, "identity"),
			revision = LspWire.requiredInt(data, "revision");
		token.check();
		var symbol = protocol.localService().resolveWorkspaceSymbol(identity, revision);
		if (symbol == null)
			throw new LspRequestError(-32801, "Workspace symbol no longer matches its source revision");
		var uri = protocol.documents.uri(protocol.project.diskPath(symbol.path)),
			range = LspProtocol.sourceRange(symbol.span.file, symbol.span.start, symbol.span.end),
			fields = [{name: "location", value: LspWire.json(out -> {
				out.beginObject().name("uri").string(uri);
				LspWire.writeRange(out.name("range"), range);
				out.endObject();
			})}];
		if (symbol.deprecated)
			fields.push({name: "tags", value: LspWire.written("[1]")});
		return LspWire.echo(item, fields);
	}

	function completion(protocol:LspProtocol, request:Dynamic, token:CancellationToken):LspJson {
		// Triggers cannot differ by language: the ones for HXON start nothing in Haxeon source.
		var trigger:Dynamic = LspWire.dig(LspWire.required(request, "params"), ["context", "triggerCharacter"]);
		if (trigger == "\"" || trigger == "#")
			return LspWire.completionList(false, []);
		var query = DocumentQuery.at(protocol, request, token),
			document = query.document,
			offset = query.start,
			start = identifierStart(document.snapshot, offset);
		function formatLocal(local:LanguageService, path:String,
				completion:compiler.service.LanguageService.CompletionResult):LspJson
			return LspWire.completionList(completion.isIncomplete, [for (item in completion.items) {
				var result = completionItemJson(document, start, offset, item.label, item.kind, item.detail,
					item.sortText,
					item.insertText);
				var itemImport = item.importPath, itemIdentity = item.identity, itemRev = item.revision;
				if (itemImport != null && itemIdentity != null && itemRev != null) {
					var resolved = local.resolveCompletion(path, itemIdentity, itemRev, itemImport);
					if (resolved != null && resolved.edits.length > 0)
						result.additionalTextEdits = [
							for (edit in resolved.edits)
								if (edit.span.start >= 0
								&& edit.span.end >= edit.span.start
								&& edit.span.end <= document.snapshot.byteLength)
								LspWire.textEdit(LspWire.range(document, edit.span.start, edit.span.end),
								edit.replacement)
						];
				}
				if (itemIdentity != null)
					result.data = completionData(document.uri, itemIdentity, itemRev, itemImport);
				result;
			}]);
		var served = protocol.servedQuery(document, Completion, offset, offset, token);
		if (served != null)
			return LspWire.completionList(served.incomplete == true, [for (item in served.items ?? []) {
				var result = completionItemJson(document, start, offset, item.label, item.kind, item.detail,
					item.sortText,
					item.insertText);
				if (item.edits.length > 0)
					result.additionalTextEdits = [
						for (edit in item.edits)
							LspWire.textEdit(LspWire.servedRange(edit.range), edit.text)
					];
				result;
			}]);
		var path = protocol.compilerPath(document),
			local = protocol.localService();
		if (trigger == "." || LanguageService.memberQualifier(document.snapshot, offset.toInt()) != null) {
			var fast = local.tryFastDotComplete(path, offset.toInt(), token);
			if (fast != null)
				return formatLocal(local, path, fast);
		}
		protocol.ensureAnalyzed(document, token);
		return formatLocal(local, path,
			local.completeResult(path, offset.toInt(), token, protocol.documentSync.deferDiagnostics));
	}

	/** What `completionItem/resolve` is sent back of an item of `uri`. */
	static function completionData(uri:String, identity:String, revision:Null<Int>,
			importPath:Null<String>):LspJson
		return LspWire.json(out -> {
			out.beginObject().name("uri").string(uri).name("identity").string(identity).name("revision");
			if (revision == null)
				out.nil();
			else
				out.int(revision);
			out.name("importPath").string(importPath).endObject();
		});

	/** A completion item that replaces the identifier from `start` to `offset` of `document`. */
	function completionItemJson(document:LspDocument, start:ByteOffset, offset:ByteOffset, label:String, kind:String,
			detail:String, sortText:Null<String>, insertText:Null<String>):LspCompletionItem {
		var insertion = insertText == null ? label : insertText,
			snippet = completionSnippets && insertion.endsWith("(");
		return new LspCompletionItem(label, LspWire.completionKind(kind),
			LspWire.textEdit(LspWire.range(document, start.toInt(), offset.toInt()),
			snippet ? insertion + "${1})" : insertion), snippet ? 2 : 1,
			detail, sortText);
	}

	function resolveCompletion(protocol:LspProtocol, request:Dynamic, token:CancellationToken):LspJson {
		var item:Dynamic = LspWire.required(request, "params"),
			data:Dynamic = DynamicAccess.field(item, "data");
		if (data == null)
			return LspWire.untyped(item);
		var uri = LspWire.requiredString(data, "uri"),
			document = protocol.documents.get(uri),
			identity = LspWire.requiredString(data, "identity"),
			revision = LspWire.requiredInt(data, "revision"),
			importPath:Dynamic = DynamicAccess.field(data, "importPath");
		if (importPath != null && !(importPath is String))
			throw new LspRequestError(-32602, "Invalid completion import path");
		token.check();
		var path = protocol.compilerPath(document),
			resolved = protocol.localService().resolveCompletion(path, identity, revision, cast importPath);
		if (resolved == null)
			throw new LspRequestError(-32801, "Completion item no longer matches the current document version");
		var detail = resolved.detail,
			edits = [
				for (edit in resolved.edits)
					LspWire.textEdit(LspWire.range(document, edit.span.start, edit.span.end), edit.replacement)
			];
		return LspWire.echo(item, [
			{name: "detail", value: LspWire.json(out -> out.string(detail))},
			{name: "documentation", value: LspWire.markdown(resolved.documentation)},
			{name: "additionalTextEdits", value: LspWire.json(out -> LspWire.writeTextEdits(out, edits))}
		]);
	}

	function documentHighlights(protocol:LspProtocol, request:Dynamic, token:CancellationToken):LspJson {
		var query = DocumentQuery.at(protocol, request, token), document = query.document;
		return query.answer(DocumentHighlights, CurrentTypes, served -> LspWire.list([
			for (highlight in served.highlights ?? [])
				LspWire.documentHighlight(LspWire.servedRange(highlight.range), highlight.write)
		]), (local, path) -> LspWire.list([
			for (highlight in local.documentHighlights(path, query.start.toInt(), token))
				LspWire.documentHighlight(LspWire.range(document, highlight.span.start, highlight.span.end),
				highlight.write)
		]));
	}

	function semanticTokens(protocol:LspProtocol, request:Dynamic, token:CancellationToken):LspJson {
		var document = protocol.document(request);
		var data = encodedSemanticTokens(protocol, document, token),
			resultId = rememberSemanticTokens(protocol, document.uri, data);
		return allSemanticTokens(data, resultId);
	}

	/** A `SemanticTokens` answer: about a hundred thousand numbers for a large file. */
	static function allSemanticTokens(data:Array<Int>, resultId:String):LspJson
		return LspWire.json(out -> {
			out.beginObject();
			LspWire.writeIntegers(out.name("data"), data);
			out.name("resultId").string(resultId).endObject();
		});

	/**
	 * The tokens of the range asked for, which an editor shows of the visible lines while the whole file's are on their way. No
	 * delta is relative to them, so they are not remembered.
	 */
	function semanticTokenRange(protocol:LspProtocol, request:Dynamic, token:CancellationToken):LspJson {
		var document = protocol.document(request),
			range = LspWire.rangeParameter(document, request);
		return LspWire.semanticTokens(range.end.toInt() <= range.start.toInt()
			? [] : encodedSemanticTokens(protocol, document, token, range.start, range.end));
	}

	function semanticTokenDelta(protocol:LspProtocol, request:Dynamic, token:CancellationToken):LspJson {
		var document = protocol.document(request),
			previousId = LspWire.requiredString(LspWire.required(request, "params"), "previousResultId"),
			previous = semanticTokenSnapshot(document.uri, previousId),
			data = encodedSemanticTokens(protocol, document, token),
			resultId = rememberSemanticTokens(protocol, document.uri, data);
		if (previous == null || previous.context != semanticTokenContext(protocol, document))
			return allSemanticTokens(data, resultId);
		var oldTokens = (previous.data.length / 5).toInt(), newTokens = (data.length / 5).toInt(), prefix = 0;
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
			return LspWire.json(out -> out.beginObject().name("edits").beginArray().endArray().name("resultId")
				.string(resultId).endObject());
		// Include the first unchanged suffix token because its delta is relative to the replaced predecessor.
		var rebase = suffix > 0 ? 1 : 0,
			oldEnd = oldTokens - suffix + rebase,
			newEnd = newTokens - suffix + rebase,
			start = prefix * 5,
			deleteCount = (oldEnd - prefix) * 5,
			replacement = data.slice(start, newEnd * 5);
		if (replacement.length + 3 >= data.length)
			return allSemanticTokens(data, resultId);
		return LspWire.json(out -> {
			out.beginObject().name("edits").beginArray().beginObject().name("start").int(start).name("deleteCount")
				.int(deleteCount);
			LspWire.writeIntegers(out.name("data"), replacement);
			out.endObject().endArray().name("resultId").string(resultId).endObject();
		});
	}

	/** `document`'s tokens encoded: those from `start` to `end`, or all of them when no range is given. */
	function encodedSemanticTokens(protocol:LspProtocol, document:LspDocument, token:CancellationToken,
			?start:ByteOffset, ?end:ByteOffset):Array<Int> {
		var from = start ?? ByteOffset.ZERO,
			to = end ?? ByteOffset.ZERO,
			last = end == null ? document.snapshot.byteLength : end.toInt(),
			encoder = new SemanticTokenEncoder(document.snapshot, protocol.coldColors.augments);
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

	function codeActions(protocol:LspProtocol, request:Dynamic, token:CancellationToken):LspJson {
		var query = DocumentQuery.over(protocol, request, token),
			document = query.document,
			start = query.start.toInt(),
			end = query.end.toInt();
		token.check();
		var actions = query.answer(CodeActions, AnyAnalysis, served -> [for (action in served.actions ?? []) {
			var diag = action.diagnostic;
			codeActionJson(protocol, action.title, action.preferred,
				diag == null ? null : CheckSessions.diagnostics(document.snapshot, [diag])[0], [
					for (edit in action.edits)
						({path: edit.range.path, range: LspWire.servedRange(edit.range), newText: edit.text}:FileEdit)
				]);
		}], (local, path) -> [
			for (action in local.codeActions(path, start, end))
				codeActionJson(protocol, action.title, action.preferred, action.diagnostic,
				[for (edit in action.edits) codeActionEdit(protocol, edit)], action.kind)
		]);
		for (lintAction in protocol.lint.codeActions(document, start, end, token))
			actions.push(lintAction);
		return LspWire.list(actions);
	}

	/**
	 * An edit of the editor's own code action or rename, in the text of its file the editor holds: the open document's, else the
	 * disk's.
	 */
	function codeActionEdit(protocol:LspProtocol, edit:TextEdit):FileEdit {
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
	function codeActionJson(protocol:LspProtocol, title:String, preferred:Bool, diagnostic:Null<Diagnostic>,
			edits:Array<FileEdit>, ?kind:Null<String>):LspJson
		return LspWire.codeAction(title, kind ?? "quickfix", LspWire.workspaceEdit(protocol.documents, edits),
			diagnostic == null ? [] : [LspDocumentSync.diagnosticJson(diagnostic)], preferred);

	/**
	 * The edits to make before the files of a `workspace/willRenameFiles` request are renamed (`ModuleRenames`): null when the
	 * request names no files. A failure leaves the rename to go ahead unedited rather than failing it.
	 */
	function willRenameFiles(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Null<LspJson> {
		var files:Dynamic = LspWire.dig(request, ["params", "files"]);
		if (!(files is Array))
			return null;
		var renames:Array<PathRename> = [];
		for (file in cast(files, Array<Dynamic>)) {
			var oldUri:Dynamic = DynamicAccess.field(file, "oldUri"),
				newUri:Dynamic = DynamicAccess.field(file, "newUri");
			if ((oldUri is String) && (newUri is String) && cast(oldUri, String).startsWith("file://")
				&& cast(newUri, String).startsWith("file://"))
				renames.push({
					oldPath: ProjectWorkspace.pathFromUri(cast oldUri),
					newPath: ProjectWorkspace.pathFromUri(cast newUri)
				});
		}
		if (renames.length == 0)
			return null;
		try {
			var texts = protocol.project.editableSources();
			for (path in [for (path in texts.keys()) path]) {
				var document = protocol.documents.forPath(path);
				if (document != null)
					texts.set(path, document.source);
			}
			// Documents not saved yet have no source on disk.
			for (document in protocol.documents) {
				var path = ProjectWorkspace.pathFromUri(document.uri);
				if (path.endsWith(".hx") && !protocol.project.isBundledSource(path))
					texts.set(protocol.project.diskPath(path), document.source);
			}
			token.check();
			var snapshots:Map<String, SourceFile> = [], result:Array<FileEdit> = [];
			for (edit in new ModuleRenames(protocol.project, texts).plan(renames)) {
				var source = snapshots.get(edit.path)
					?? renamedSnapshot(protocol, edit.path, texts.get(edit.path) ?? "");
				snapshots.set(edit.path, source);
				result.push({
					path: edit.path,
					range: LspProtocol.sourceRange(source, edit.start, edit.end),
					newText: edit.newText
				});
			}
			return LspWire.workspaceEdit(protocol.documents, result);
		} catch (cancelled:CancellationError) {
			throw cancelled;
		} catch (_:Exception) {
			return null;
		}
	}

	/** The text a rename edits of the file at `path`: the open document's, else `text`, the file's. */
	static function renamedSnapshot(protocol:LspProtocol, path:String, text:String):SourceFile {
		var document = protocol.documents.forPath(path);
		if (document != null)
			return document.snapshot;
		return new SourceFile(path, text, false, path);
	}

	function inlayHints(protocol:LspProtocol, request:Dynamic, token:CancellationToken):LspJson {
		var query = DocumentQuery.over(protocol, request, token), document = query.document;
		return query.answer(InlayHints, CurrentTypes, served -> LspWire.list([
			for (hint in served.hints ?? [])
				if (hint.position >= 0 && hint.position <= document.snapshot.byteLength)
				LspWire.inlayHint(document, hint.position, hint.label, hint.kind, hint.paddingLeft, hint.paddingRight)
		]), (local, path) -> LspWire.list([
			for (hint in local.inlayHints(path, query.start.toInt(), query.end.toInt(), token))
				if (hint.position >= 0 && hint.position <= document.snapshot.byteLength)
				LspWire.inlayHint(document, hint.position, hint.label, hint.kind, hint.paddingLeft, hint.paddingRight)
		]));
	}

	function prepareCallHierarchy(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Null<LspJson>
		return prepareHierarchy(protocol, request, token, PrepareCallHierarchy, (local, path, offset) -> {
			var item = local.prepareCallHierarchy(path, offset);
			return item == null || LspProtocol.placeholderPath(item.path) ? null : callHierarchyItem(protocol, item);
		});

	function prepareTypeHierarchy(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Null<LspJson>
		return prepareHierarchy(protocol, request, token, PrepareTypeHierarchy, (local, path, offset) -> {
			var item = local.prepareTypeHierarchy(path, offset);
			return item == null || LspProtocol.placeholderPath(item.path) ? null : typeHierarchyItem(protocol, item);
		});

	/** The hierarchy item at the cursor, as a list of one; null for none. `local` gives the editor's compiler's. */
	function prepareHierarchy(protocol:LspProtocol, request:Dynamic, token:CancellationToken, kind:EditorQueryKind,
			local:(LanguageService, String, Int) -> Null<LspJson>):Null<LspJson> {
		var query = DocumentQuery.at(protocol, request, token);
		return query.answer(kind, CurrentTypes, served -> {
			var item = served.item;
			return item == null ? null : LspWire.list([servedHierarchyItemJson(protocol, item, query.document.path)]);
		}, (service, path) -> {
			var item = local(service, path, query.start.toInt());
			return item == null ? null : LspWire.list([item]);
		});
	}

	function callHierarchyCalls(protocol:LspProtocol, request:Dynamic, token:CancellationToken,
			incoming:Bool):LspJson {
		var data = hierarchyData(protocol, request),
			identity = LspWire.requiredString(data, "identity"),
			stale = "Call hierarchy item no longer matches its source revision";
		var direction = incoming ? "from" : "to";
		if (DynamicAccess.hasField(data, "servedFor")) {
			var served = servedHierarchyQuery(protocol, data, incoming ? IncomingCalls : OutgoingCalls, identity, token,
				stale),
				origin = LspWire.requiredString(data, "servedFor");
			return LspWire.list([
				for (related in served.calls ?? [])
					LspWire.hierarchyCall(direction, servedHierarchyItemJson(protocol, related.item, origin),
					[for (range in related.ranges) LspWire.servedRange(range)])
			]);
		}
		var revision = LspWire.requiredInt(data, "revision");
		var local = protocol.localService();
		if (!local.isCallHierarchyCurrent(identity, revision))
			throw new LspRequestError(-32801, stale);
		var relations = incoming ? local.incomingCalls(identity, revision, token) : local.outgoingCalls(identity,
			revision, token);
		return LspWire.list([
			for (relation in relations)
				if (!LspProtocol.placeholderPath(relation.item.path))
				LspWire.hierarchyCall(direction, callHierarchyItem(protocol, relation.item),
				[for (range in relation.ranges) LspProtocol.sourceRange(range.file, range.start, range.end)])
		]);
	}

	function typeHierarchyTypes(protocol:LspProtocol, request:Dynamic, token:CancellationToken,
			supertypes:Bool):LspJson {
		var data = hierarchyData(protocol, request),
			identity = LspWire.requiredString(data, "identity"),
			stale = "Type hierarchy item no longer matches its source revision";
		if (DynamicAccess.hasField(data, "servedFor")) {
			var served = servedHierarchyQuery(protocol, data, supertypes ? Supertypes : Subtypes, identity, token,
				stale),
				origin = LspWire.requiredString(data, "servedFor");
			return LspWire.list([for (related in served.types ?? []) servedHierarchyItemJson(protocol, related,
				origin)]);
		}
		var revision = LspWire.requiredInt(data, "revision");
		var local = protocol.localService();
		if (!local.isTypeHierarchyCurrent(identity, revision))
			throw new LspRequestError(-32801, stale);
		var related = supertypes ? local.typeSupertypes(identity, revision, token) : local.typeSubtypes(identity,
			revision, token);
		return LspWire.list([
			for (entry in related)
				if (!LspProtocol.placeholderPath(entry.path)) typeHierarchyItem(protocol, entry)
		]);
	}

	/** The `data` of the hierarchy item that `request` follows. */
	static function hierarchyData(protocol:LspProtocol, request:Dynamic):Dynamic {
		var data = LspWire.required(LspWire.required(LspWire.required(request, "params"), "item"), "data");
		protocol.lastQueryServed = false;
		return data;
	}

	function callHierarchyItem(protocol:LspProtocol, item:compiler.service.LanguageService.CallHierarchyItem):LspJson
		return LspWire.hierarchyItem(item.name, item.kind, item.detail,
			protocol.documents.uri(protocol.project.diskPath(item.path)),
			LspProtocol.sourceRange(item.span.file, item.span.start, item.span.end),
			symbolData(item.identity, item.revision));

	/**
	 * A hierarchy item a check session answered, whose queries go to the session of the configuration of `origin`, the document it
	 * was prepared in (`servedFor`): its identity holds there across edits, where its revision would not.
	 */
	function servedHierarchyItemJson(protocol:LspProtocol, item:ServedHierarchyItem, origin:String):LspJson
		return LspWire.hierarchyItem(item.name, item.kind, item.detail, protocol.documents.uri(item.range.path),
			LspWire.servedRange(item.range), servedData(item.identity, origin));

	static function servedData(identity:String, servedFor:String):LspJson
		return LspWire.json(out -> out.beginObject().name("identity").string(identity).name("servedFor")
			.string(servedFor)
			.endObject());

	/**
	 * `kind` of the hierarchy item a check session answered (`data`), in the session of the configuration of the document it was
	 * prepared in. The editor's own compilers know neither the session's items nor its revisions: when no session answers now, the
	 * item is reported as changed (`stale`), and the editor prepares it again, from them.
	 */
	function servedHierarchyQuery(protocol:LspProtocol, data:Dynamic, kind:EditorQueryKind, identity:String,
			token:CancellationToken, stale:String):EditorAnswer {
		var configuration = protocol.project.configurationFor(LspWire.requiredString(data, "servedFor"),
			protocol.activeConfigurationId),
			served = configuration == null
				? null : protocol.servedProgramQuery(configuration, kind, token, null, identity);
		if (served == null)
			throw new LspRequestError(-32801, stale);
		return served;
	}

	function typeHierarchyItem(protocol:LspProtocol, item:compiler.service.LanguageService.TypeHierarchyItem):LspJson
		return LspWire.hierarchyItem(item.name, item.kind, item.detail,
			protocol.documents.uri(protocol.project.diskPath(item.path)),
			LspProtocol.sourceRange(item.span.file, item.span.start, item.span.end),
			symbolData(item.identity, item.revision));

	function hover(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Null<LspJson> {
		var query = DocumentQuery.at(protocol, request, token);
		return query.answer(Hover, AnyAnalysis, served -> hoverJson(served.hover, served.documentation),
			(local, path) -> {
				var offset = query.start.toInt(),
					value = local.hover(path, offset),
					documentation = local.hoverDocumentation(path, offset);
				if (value == null)
					value = local.importHover(path, offset);
				return hoverJson(value, documentation == null ? null : documentation.markdown);
			});
	}

	/** A hover of `value` (code) and its `documentation` (Markdown, empty or null for none); null without a value. */
	static function hoverJson(value:Null<String>, documentation:Null<String>):Null<LspJson>
		return value == null ? null : documentation == null || documentation.isEmpty()
			? LspWire.hover(LspWire.markup("plaintext", value))
			: LspWire.hover(LspWire.markdown("```haxe\n" + value + "\n```\n\n" + documentation));

	function signatureHelp(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Null<LspJson> {
		var query = DocumentQuery.at(protocol, request, token);
		var signature = query.answer(EditorQueryKind.SignatureHelp, AnyAnalysis, served -> served.signature,
			(local, path) -> {
				var value = local.signatureHelp(path, query.start.toInt());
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

	static function signatureHelpJson(value:Null<ServedSignature>):Null<LspJson> {
		if (value == null)
			return null;
		var signature:ServedSignature = value;
		return LspWire.json(out -> {
			out.beginObject().name("signatures").beginArray().beginObject().name("label").string(signature.label);
			writeDocumentation(out.name("documentation"), signature.documentation);
			out.name("parameters").beginArray();
			var documented = signature.parameterDocumentation;
			for (index in 0...signature.parameters.length) {
				out.beginObject();
				writeDocumentation(out.name("documentation"), documented == null ? null : documented[index]);
				out.name("label").string(signature.parameters[index]).endObject();
			}
			out.endArray().endObject().endArray().name("activeSignature").int(0).name("activeParameter")
				.int(signature.activeParameter).endObject();
		});
	}

	static function writeDocumentation(out:JsonWriter, documentation:Null<String>):Void {
		if (documentation == null)
			out.nil();
		else
			LspWire.markdown(documentation).write(out);
	}

	function definition(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Null<LspJson> {
		protocol.lastForegroundAnalysisMs = 0;
		var query = DocumentQuery.at(protocol, request, token),
			document = query.document,
			offset = query.start,
			served = protocol.servedQuery(document, Definition, offset, offset, token);
		if (served != null)
			return servedDefinitionJson(protocol, served);
		var path = protocol.compilerPath(document);
		if (!protocol.localService().isCurrent(path)) {
			var fastImport = protocol.localService().importDefinition(path, offset.toInt());
			if (fastImport != null && fastImport.stale != true && !LspProtocol.placeholderPath(fastImport.path))
				return locationJson(protocol, fastImport);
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
		return currentLocationJson(protocol, location);
	}

	function typeDefinition(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Null<LspJson> {
		var query = DocumentQuery.at(protocol, request, token);
		return query.answer(TypeDefinition, NavigationSyntax, served -> servedDefinitionJson(protocol, served),
			(local, path) -> {
				var location = local.typeDefinition(path, query.start.toInt(), token);
				if (location == null && !local.isCurrent(path) && protocol.foregroundAnalysisFailure != null)
					throw new LspRequestError(-32801,
						"Type information is unavailable because analysis failed: "
						+ protocol.foregroundAnalysisFailure);
				return currentLocationJson(protocol, location);
			});
	}

	function implementations(protocol:LspProtocol, request:Dynamic, token:CancellationToken):LspJson {
		var query = DocumentQuery.at(protocol, request, token);
		return query.answer(Implementations, CurrentTypes, served -> servedLocationsJson(protocol, served),
			(local, path) -> locationsJson(protocol, local.implementations(path, query.start.toInt(), token)));
	}

	function references(protocol:LspProtocol, request:Dynamic, token:CancellationToken):LspJson {
		var query = DocumentQuery.at(protocol, request, token);
		return query.answer(References, CurrentTypes, served -> servedLocationsJson(protocol, served),
			(local, path) -> locationsJson(protocol, local.references(path, query.start.toInt(), token)));
	}

	static function servedDefinitionJson(protocol:LspProtocol, served:EditorAnswer):Null<LspJson> {
		var range = served.definition;
		return range == null ? null : LspWire.location(protocol.servedLocationJson(range));
	}

	static function servedLocationsJson(protocol:LspProtocol, served:EditorAnswer):LspJson
		return LspWire.list([
			for (range in served.locations ?? []) LspWire.location(protocol.servedLocationJson(range))
		]);

	static function locationJson(protocol:LspProtocol, location:SymbolLocation):LspJson
		return LspWire.location(protocol.locationJson(location.path, location.span.start, location.span.end,
			location.span.file));

	/** The location a definition request answers: null for none, a stale one, and a placeholder module's. */
	static function currentLocationJson(protocol:LspProtocol, location:Null<SymbolLocation>):Null<LspJson>
		return location == null || location.stale == true || LspProtocol.placeholderPath(location.path)
			? null : locationJson(protocol, location);

	static function locationsJson(protocol:LspProtocol, locations:Array<SymbolLocation>):LspJson
		return LspWire.list([
			for (location in locations)
				if (!LspProtocol.placeholderPath(location.path)) locationJson(protocol, location)
		]);

	function prepareRename(protocol:LspProtocol, request:Dynamic, token:CancellationToken):Null<LspJson> {
		var query = DocumentQuery.at(protocol, request, token), document = query.document;
		return query.answer(PrepareRename, ResolvedNames, served -> {
			var target = served.target;
			return target == null ? null : LspWire.renameTarget(LspWire.servedRange(target), served.placeholder ?? "");
		}, (local, path) -> {
			var target = local.renameTarget(path, query.start.toInt());
			return target == null ? null : LspWire.renameTarget(LspWire.range(document, target.span.start,
				target.span.end), target.name);
		});
	}

	function rename(protocol:LspProtocol, request:Dynamic, token:CancellationToken):LspJson {
		var query = DocumentQuery.at(protocol, request, token),
			newName = LspWire.requiredString(LspWire.required(request, "params"), "newName");
		var edits = query.answer(Rename, ResolvedNames, served -> [
			for (edit in served.edits ?? [])
				({path: edit.range.path, range: LspWire.servedRange(edit.range), newText: edit.text}:FileEdit)
		], (local, path) -> [for (edit in local.rename(path, query.start.toInt(), newName, token)) {
			if (edit.stale == true)
				throw new LspRequestError(-32801, "Rename result is based on stale source");
			codeActionEdit(protocol, edit);
		}], newName);
		return LspWire.workspaceEdit(protocol.documents, edits);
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
		var id = context + ":" + document.version + ":" + semanticTokenSequence++,
			kept = semanticTokenSnapshots.get(uri);
		if (kept == null)
			semanticTokenSnapshots.set(uri, kept = []);
		kept.push({id: id, context: context, data: data.copy()});
		while (kept.length > KEPT_TOKEN_RESULTS)
			kept.shift();
		semanticTokenMutex.release();
		return id;
	}

	/** The answer to `uri` kept under `id`, or null. Its data is not written once kept. */
	function semanticTokenSnapshot(uri:String, id:String):Null<SemanticTokenSnapshot> {
		semanticTokenMutex.acquire();
		var found:Null<SemanticTokenSnapshot> = null;
		for (snapshot in semanticTokenSnapshots.get(uri) ?? [])
			if (snapshot.id == id)
				found = snapshot;
		semanticTokenMutex.release();
		return found;
	}

	function semanticTokenSnapshotCount(uri:String):Int {
		semanticTokenMutex.acquire();
		var count = semanticTokenSnapshots.get(uri)?.length ?? 0;
		semanticTokenMutex.release();
		return count;
	}

	function semanticTokenContext(protocol:LspProtocol, document:LspDocument):String {
		return protocol.diagnosticContext(document.path);
	}

	function clearSemanticTokenSnapshots(uri:String):Void {
		semanticTokenMutex.acquire();
		semanticTokenSnapshots.remove(uri);
		semanticTokenMutex.release();
	}

	function clearAllSemanticTokenSnapshots():Void {
		semanticTokenMutex.acquire();
		semanticTokenSnapshots.clear();
		semanticTokenMutex.release();
	}

	static function sameSemanticToken(left:Array<Int>, right:Array<Int>, leftIndex:Int, rightIndex:Int):Bool {
		var leftOffset = leftIndex * 5, rightOffset = rightIndex * 5;
		for (part in 0...5)
			if (left[leftOffset + part] != right[rightOffset + part])
				return false;
		return true;
	}

	function codeLenses(protocol:LspProtocol, request:Dynamic, token:CancellationToken):LspJson {
		var document = protocol.document(request);
		protocol.ensureAnalyzed(document, token);
		var local = protocol.localService();
		return LspWire.list([for (lens in local.codeLenses(protocol.compilerPath(document)))
			if (lens.span.start >= 0 && lens.span.end >= lens.span.start
			&& lens.span.end <= document.snapshot.byteLength) {
				var args:Array<String> = lens.arguments.copy();
				if (args.length > 0)
					args[0] = document.path;
				codeLens(LspWire.range(document, lens.span.start, lens.span.end), lens.title, lens.command, args);
			}]);
	}

	static function codeLens(range:LspRange, title:String, command:String, arguments:Array<String>):LspJson
		return LspWire.json(out -> {
			out.beginObject();
			LspWire.writeRange(out.name("range"), range);
			out.name("command").beginObject().name("title").string(title).name("command").string(command)
				.name("arguments").strings(arguments).endObject().endObject();
		});
}
