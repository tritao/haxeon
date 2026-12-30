package compiler.service;

import compiler.core.Diagnostic;
import compiler.core.Source.SourceSpan;
import compiler.driver.CompilerServerProtocol.EditorAnswer;
import compiler.driver.CompilerServerProtocol.EditorQuery;
import compiler.driver.CompilerServerProtocol.EditorQueryKind;
import compiler.driver.CompilerServerProtocol.ServedCompletionItem;
import compiler.driver.CompilerServerProtocol.ServedDiagnostic;
import compiler.driver.CompilerServerProtocol.ServedEdit;
import compiler.driver.CompilerServerProtocol.ServedHierarchyItem;
import compiler.driver.CompilerServerProtocol.ServedRange;
import compiler.modules.ModuleReachability;
import compiler.modules.ModuleState;

/**
 * Answers an editor's queries (`CompilerServerProtocol.Query`) in the compiler of a build session, the one `haxeon check` keeps
 * (ADR 0003 decision 9), with the language service's own answers (`LanguageService.overSession`): the program is the session's,
 * typed by the session's own analysis, and the semantic models the answers read are made on demand
 * (`compiler.semantic.EditorModels`), so the editor needs no compiler of its own for them. What one file's typing answers (hover,
 * completion, definitions, symbols, signature help, highlights, semantic tokens, code actions, inlay hints) reads that file's
 * model; what reads the program (`readsProgram`: references, implementations, rename, workspace symbols, calls and the types of a
 * hierarchy) reads a model of each of the program's own modules, with every typed body for those that need them
 * (`readsEveryBody`), never the standard library's or a package's.
 *
 * Spans are answered as ranges of the text the session read (the overlay's, else the file's), with editor positions, since the
 * editor may hold no copy of a declaration's file.
 */
class EditorQueries {
	/** How many modules' workspace symbols `indexWorkspace` indexes after an answer, before the server takes its next request. */
	static inline final WORKSPACE_INDEX_CHUNK = 64;

	/** The service over the session's compiler, made again when the session's compiler is another (it was reset). */
	var service:Null<LanguageService> = null;

	public function new() {}

	/**
	 * Answers `query` in `session`, the compiler a check's request prepared and its analysis typed, with the query's file a root and
	 * the overlays in place (`cli.CompilerServer`). `stdlib` is the request's standard library. `failed` are the diagnostics of a
	 * typing that failed, which the modules may not hold, and whose fixes a code action offers.
	 */
	public function answer(session:Compiler, stdlib:String, query:EditorQuery, failed:Array<Diagnostic>):EditorAnswer {
		var service = serviceOver(session, stdlib);
		switch query.kind {
			case WorkspaceSymbols:
				return {
					loaded: true,
					workspaceSymbols: [for (symbol in service.workspaceSymbols(query.text ?? ""))
						if (!placeholder(symbol.path))
						{
							name: symbol.name,
							kind: symbol.kind,
							container: symbol.container,
							deprecated: symbol.deprecated,
							range: range(symbol.span)
						}]
				};
			case IncomingCalls, OutgoingCalls:
				var identity = query.identity ?? "", origin = service.callHierarchyItem(identity);
				if (origin == null)
					return {loaded: true, refused: "Call hierarchy item no longer matches its source revision"};
				var relations = query.kind == IncomingCalls ? service.incomingCalls(identity,
					origin.revision) : service.outgoingCalls(identity, origin.revision);
				return {
					loaded: true,
					calls: [for (relation in relations)
						if (!placeholder(relation.item.path))
						{item: callItem(relation.item), ranges: [for (span in relation.ranges) range(span)]}]
				};
			case Supertypes, Subtypes:
				var identity = query.identity ?? "", origin = service.typeHierarchyItem(identity);
				if (origin == null)
					return {loaded: true, refused: "Type hierarchy item no longer matches its source revision"};
				var related = query.kind == Supertypes ? service.typeSupertypes(identity,
					origin.revision) : service.typeSubtypes(identity, origin.revision);
				return {
					loaded: true,
					types: [for (item in related) if (!placeholder(item.path)) typeItem(item)]
				};
			case _:
		}
		var state = service.stateFor(query.file);
		if (state == null || !state.isSourceFile())
			return {loaded: false};
		var path = state.source.path,
			length = state.source.bytes.length,
			position = clamp(query.position, length),
			end = clamp(query.end, length);
		switch query.kind {
			case Hover:
				var value = service.hover(path, position) ?? service.importHover(path, position),
					documentation = service.hoverDocumentation(path, position);
				return {
					loaded: true,
					hover: value,
					documentation: value == null || documentation == null ? null : documentation.markdown
				};
			case Definition:
				var location = service.definition(path, position);
				if (location == null || location.stale == true)
					location = service.importDefinition(path, position);
				var found = (location == null || location.stale == true
					|| placeholder(location.path)) ? null : range(location.span);
				return {loaded: true, definition: found};
			case Completion:
				// The workspace's symbols as far as they are indexed (`indexWorkspace` goes on after each answer): a completion never
				// waits on indexing every module.
				var completion = service.completeResult(path, position, null, true);
				return {
					loaded: true,
					items: [for (item in completion.items) completionItem(service, state, item)],
					incomplete: completion.isIncomplete
				};
			case DocumentSymbols:
				return {
					loaded: true,
					symbols: [for (symbol in service.documentSymbols(path))
						{
							name: symbol.name,
							kind: symbol.kind,
							detail: symbol.detail,
							range: range(symbol.span)
						}]
				};
			case SignatureHelp:
				var help = service.signatureHelp(path, position);
				return {
					loaded: true,
					signature: help == null ? null : {
						label: help.label,
						parameters: help.parameters,
						activeParameter: help.activeParameter,
						documentation: help.documentation,
						parameterDocumentation: help.parameterDocumentation
					}
				};
			case DocumentHighlights:
				return {
					loaded: true,
					highlights: [for (highlight in service.documentHighlights(path, position))
						{range: range(highlight.span), write: highlight.write}]
				};
			case SemanticTokens:
				return {
					loaded: true,
					tokens: [for (token in end > position ? service.semanticTokens(path, null, position, end)
						: service.semanticTokens(path))
						{
							start: token.span.start,
							end: token.span.end,
							type: token.type,
							modifiers: token.modifiers
						}]
				};
			case CodeActions:
				return {
					loaded: true,
					actions: [for (action in service.codeActions(path, position, end, failed))
						{
							title: action.title,
							preferred: action.preferred,
							kind: action.kind,
							diagnostic: action.diagnostic == null ? null : servedDiagnostic(action.diagnostic),
							edits: [for (edit in action.edits) {range: range(edit.span), text: edit.replacement}]
						}]
				};
			case InlayHints:
				return {
					loaded: true,
					hints: [for (hint in service.inlayHints(path, position, end))
						{
							position: hint.position,
							label: hint.label,
							kind: hint.kind,
							paddingLeft: hint.paddingLeft,
							paddingRight: hint.paddingRight
						}]
				};
			case TypeDefinition:
				var location = service.typeDefinition(path, position);
				return {
					loaded: true,
					definition: location == null || location.stale == true || placeholder(location.path)
						? null : range(location.span)
				};
			case References:
				return {loaded: true, locations: locations(service.references(path, position))};
			case Implementations:
				return {loaded: true, locations: locations(service.implementations(path, position))};
			case PrepareRename:
				var refusal = renameRefusal(failed);
				if (refusal != null)
					return {loaded: true, refused: refusal};
				var target = service.renameTarget(path, position);
				return {
					loaded: true,
					target: target == null ? null : range(target.span),
					placeholder: target == null ? null : target.name
				};
			case Rename:
				var refusal = renameRefusal(failed);
				if (refusal != null)
					return {loaded: true, refused: refusal};
				var edits = service.rename(path, position, query.text ?? "");
				for (edit in edits)
					if (edit.stale == true)
						return {loaded: true, refused: "Rename result is based on stale source"};
				return {
					loaded: true,
					edits: [for (edit in edits) if (!placeholder(edit.path)) {
						range: range(edit.span),
						text: edit.replacement
					}]
				};
			case PrepareCallHierarchy:
				var item = service.prepareCallHierarchy(path, position);
				return {loaded: true, item: item == null || placeholder(item.path) ? null : callItem(item)};
			case PrepareTypeHierarchy:
				var item = service.prepareTypeHierarchy(path, position);
				return {loaded: true, item: item == null || placeholder(item.path) ? null : typeItem(item)};
			case WorkspaceSymbols, IncomingCalls, OutgoingCalls, Supertypes, Subtypes:
				throw new compiler.core.InternalError("A query of the program was answered as one of a file");
		}
	}

	/**
	 * Whether the analysis before `kind` types the program, not only the query's file: the kinds that read every module, and
	 * a rename's preparation, which is refused when the program does not type.
	 */
	public static function readsProgram(kind:EditorQueryKind):Bool
		return switch kind {
			case References, Implementations, PrepareRename, Rename, WorkspaceSymbols, IncomingCalls, OutgoingCalls,
				Supertypes, Subtypes: true;
			case _: false;
		};

	/** Whether `kind` reads the query's file and position: those of a hierarchy item and workspace symbols read neither. */
	public static function readsFile(kind:EditorQueryKind):Bool
		return switch kind {
			case WorkspaceSymbols, IncomingCalls, OutgoingCalls, Supertypes, Subtypes: false;
			case _: true;
		};

	/**
	 * Whether `kind` reads the typed bodies of every module of the program (`LanguageService.indexLeftOutBodies`), which its
	 * analysis types again where the session holds none (`AnalysisRequest.readsBodies`): the uses and calls it finds are in them.
	 */
	public static function readsEveryBody(kind:EditorQueryKind):Bool
		return switch kind {
			case References, Rename, IncomingCalls, OutgoingCalls: true;
			case _: false;
		};

	/** The program's own modules in `session` (`LanguageService.isProgramModule`), sorted. */
	public static function programModules(session:Compiler):Array<String> {
		var names = [for (name => state in session.modules) if (LanguageService.isProgramModule(state)) name];
		std.Comparison.sort(names);
		return names;
	}

	/**
	 * Why a rename is refused: the query's typing of the program failed, and a rename must find every use, which a module typed
	 * from other text or a name that did not resolve would hide; null when it typed.
	 */
	static function renameRefusal(failed:Array<Diagnostic>):Null<String> {
		for (diagnostic in failed)
			if (!diagnostic.severity.match(Warning))
				return "Rename needs every name in the workspace resolved: " + diagnostic.format();
		return null;
	}

	static function callItem(item:LanguageService.CallHierarchyItem):ServedHierarchyItem
		return {
			identity: item.identity,
			name: item.name,
			kind: item.kind,
			detail: item.detail,
			range: range(item.span)
		};

	static function typeItem(item:LanguageService.TypeHierarchyItem):ServedHierarchyItem
		return {
			identity: item.identity,
			name: item.name,
			kind: item.kind,
			detail: item.detail,
			range: range(item.span)
		};

	/** `found` as ranges, but for those in placeholder modules. */
	static function locations(found:Array<LanguageService.SymbolLocation>):Array<ServedRange>
		return [for (location in found) if (!placeholder(location.path)) range(location.span)];

	/** Whether `path` is a placeholder module's (`ModuleReachability.placeholder`), which no editor can open. */
	static function placeholder(path:String):Bool
		return path.startsWith(ModuleReachability.PLACEHOLDER_PREFIX);

	/**
	 * Indexes more of the workspace's symbols, which completion offers from other modules, after an answer was sent and before the
	 * server takes its next request: a few modules at a time, so no query waits on all of them.
	 */
	public function indexWorkspace():Void {
		var current = service;
		if (current != null && current.workspaceSymbolsIndexNeedsWork())
			current.indexWorkspaceSymbolsChunk(WORKSPACE_INDEX_CHUNK);
	}

	function serviceOver(session:Compiler, stdlib:String):LanguageService {
		var current = service;
		if (current != null && current.compiler == session && current.stdlib == stdlib)
			return current;
		var made = LanguageService.overSession(session, stdlib);
		service = made;
		return made;
	}

	static function completionItem(service:LanguageService, state:ModuleState,
			item:LanguageService.CompletionItem):ServedCompletionItem {
		var edits:Array<ServedEdit> = [], importPath = item.importPath;
		if (importPath != null) {
			var edit = LanguageServiceCompletion.importEdit(service, state, importPath);
			if (edit != null)
				edits.push({range: range(edit.span), text: edit.replacement});
		}
		return {
			label: item.label,
			kind: item.kind,
			detail: item.detail,
			sortText: item.sortText,
			insertText: item.insertText,
			edits: edits
		};
	}

	static function range(span:SourceSpan):ServedRange {
		var file = span.file, start = file.lspPosition(span.start), end = file.lspPosition(span.end);
		return {
			path: file.physicalPath,
			start: span.start,
			end: span.end,
			startLine: start.line,
			startCharacter: start.character,
			endLine: end.line,
			endCharacter: end.character
		};
	}

	static function servedDiagnostic(diagnostic:Diagnostic):ServedDiagnostic
		return {
			start: diagnostic.span.start,
			end: diagnostic.span.end,
			severity: diagnostic.severity.match(Warning) ? "Warning" : "Error",
			code: diagnostic.code,
			message: diagnostic.message
		};

	static inline function clamp(offset:Int, length:Int):Int
		return offset < 0 ? 0 : offset > length ? length : offset;
}
