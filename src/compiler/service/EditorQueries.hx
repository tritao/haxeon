package compiler.service;

import compiler.core.Source.SourceSpan;
import compiler.driver.CompilerServerProtocol.EditorAnswer;
import compiler.driver.CompilerServerProtocol.EditorQuery;
import compiler.driver.CompilerServerProtocol.ServedCompletionItem;
import compiler.driver.CompilerServerProtocol.ServedEdit;
import compiler.driver.CompilerServerProtocol.ServedRange;
import compiler.driver.CompilerServerProtocol.ServedSymbol;
import compiler.modules.ModuleReachability;
import compiler.modules.ModuleState;

/**
 * Answers an editor's queries (`CompilerServerProtocol.Query`: hover, completion, definition, document symbols) in the compiler of
 * a build session, the one `haxeon check` keeps (ADR 0003 decision 9), with the language service's own answers
 * (`LanguageService.overSession`): the program is the session's, typed by the session's own analysis, and the semantic models the
 * answers read are made on demand (`compiler.semantic.EditorModels`), so the editor needs no compiler of its own for them.
 *
 * Spans are answered as ranges of the text the session read (the overlay's, else the file's), with editor positions, since the
 * editor may hold no copy of a declaration's file.
 */
@:nullSafety(Strict)
class EditorQueries {
	/** How many modules' workspace symbols `indexWorkspace` indexes after an answer, before the server takes its next request. */
	static inline final WORKSPACE_INDEX_CHUNK = 64;

	/** The service over the session's compiler, made again when the session's compiler is another (it was reset). */
	var service:Null<LanguageService> = null;

	public function new() {}

	/**
	 * Answers `query` in `session`, the compiler a check's request prepared and its analysis typed, with the query's file a root and
	 * the overlays in place (`cli.CompilerServer`). `stdlib` is the request's standard library.
	 */
	public function answer(session:Compiler, stdlib:String, query:EditorQuery):EditorAnswer {
		var service = serviceOver(session, stdlib),
			state = service.stateFor(query.file);
		if (state == null || ModuleReachability.isPlaceholder(state))
			return unloaded();
		var path = state.source.path,
			position = query.position < 0 ? 0 : query.position > state.source.bytes.length
				? state.source.bytes.length : query.position;
		return switch query.kind {
			case Hover:
				var value = service.hover(path, position), documentation = service.hoverDocumentation(path, position);
				if (value == null)
					value = service.importHover(path, position);
				answered(value, value == null || documentation == null ? null : documentation.markdown, null, null,
					false, null);
			case Definition:
				var location = service.definition(path, position);
				if (location == null || location.stale == true)
					location = service.importDefinition(path, position);
				answered(null, null, location == null || location.stale == true
					|| StringTools.startsWith(location.path, ModuleReachability.PLACEHOLDER_PREFIX)
					? null : range(location.span),
					null, false, null);
			case Completion:
				// The workspace's symbols as far as they are indexed (`indexWorkspace` goes on after each answer): a completion never
				// waits on indexing every module.
				var completion = service.completeResult(path, position, null, true);
				answered(null, null, null, [for (item in completion.items) completionItem(service, state, item)],
					completion.isIncomplete, null);
			case DocumentSymbols:
				answered(null, null, null, null, false, [for (symbol in service.documentSymbols(path))
					{
						name: symbol.name,
						kind: symbol.kind,
						detail: symbol.detail,
						range: range(symbol.span)
					}]);
		};
	}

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

	static function unloaded():EditorAnswer
		return {
			loaded: false,
			hover: null,
			documentation: null,
			definition: null,
			items: null,
			incomplete: false,
			symbols: null
		};

	/** The answer for a loaded file: each field but the one of the query's kind is null (or false). */
	static function answered(hover:Null<String>, documentation:Null<String>, definition:Null<ServedRange>,
			items:Null<Array<ServedCompletionItem>>, incomplete:Bool, symbols:Null<Array<ServedSymbol>>):EditorAnswer
		return {
			loaded: true,
			hover: hover,
			documentation: documentation,
			definition: definition,
			items: items,
			incomplete: incomplete,
			symbols: symbols
		};
}
