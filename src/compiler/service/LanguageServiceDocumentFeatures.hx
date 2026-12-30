package compiler.service;

import compiler.service.LanguageService.CodeLensItem;

import compiler.syntax.AstFunctions;

import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Paths;
import compiler.core.Source.SourceSpan;
import compiler.formatter.FormatConfig;
import compiler.modules.ModuleState;
import compiler.service.LanguageService.CodeAction;
import compiler.service.LanguageService.DocumentLink;
import compiler.service.LanguageService.FoldingRegion;
import compiler.service.LanguageService.InlayHint;
import compiler.service.LanguageService.StructuralIndexEntry;
import compiler.service.LanguageService.TextEdit;
import compiler.syntax.TokenTable;
import compiler.types.Type.CompilerType;

/**
 * Document-level IDE features (code actions, inlay hints, formatting, folding, selection ranges,
 * and document links) backed by `LanguageService`.
 */
@:allow(compiler.service)
class LanguageServiceDocumentFeatures {
	public static function codeActions(service:LanguageService, path:String, start:Int, end:Int,
			?failed:Array<Diagnostic>):Array<CodeAction> {
		var state = service.stateFor(path), result:Array<CodeAction> = [];
		if (state == null)
			return result;
		var diagnostics = service.shown(state);
		if (failed != null) {
			var seen:Map<String, Bool> = [for (diagnostic in diagnostics) diagnosticKey(diagnostic) => true];
			for (diagnostic in failed) {
				var shown = diagnostic.severity.match(Warning) ? service.compiler.leveledWarning(state,
					diagnostic) : diagnostic;
				if (shown == null || !Paths.equals(shown.span.file.physicalPath, state.source.physicalPath)
					|| seen.exists(diagnosticKey(shown)))
					continue;
				seen.set(diagnosticKey(shown), true);
				diagnostics.push(shown);
			}
		}
		for (diagnostic in diagnostics) {
			if (diagnostic.span.end < start || diagnostic.span.start > end)
				continue;
			for (fix in diagnostic.fixes)
				result.push({
					id: diagnostic.code + ":" + fix.id,
					title: fix.title,
					diagnostic: diagnostic,
					preferred: true,
					edits: [for (edit in fix.edits)
						{
							path: edit.span.file.path,
							span: edit.span,
							replacement: edit.replacement,
							revision: state.revision,
							stale: false
						}]
				});
			if (diagnostic.importCandidates.length == 0)
				continue;
			var file = diagnostic.span.file;
			var tokens:Null<Array<compiler.syntax.Token>> = null;
			try
				tokens = ImportOrder.tokens(file.path, file.text)
			catch (_:CompileError) {}
			if (tokens != null)
				for (candidate in diagnostic.importCandidates) {
					var insertion = ImportOrder.insertion(file.text, tokens, candidate);
					result.push({
						id: diagnostic.code + ":import:" + candidate,
						title: 'Import $candidate',
						diagnostic: diagnostic,
						preferred: diagnostic.importCandidates.length == 1,
						edits: [
							{
								path: file.path,
								span: new SourceSpan(file, insertion.offset, insertion.offset),
								replacement: insertion.text,
								revision: state.revision,
								stale: false
							}
						]
					});
				}
		}
		return result;
	}

	static function diagnosticKey(diagnostic:Diagnostic):String
		return diagnostic.code + ":" + diagnostic.span.start + ":" + diagnostic.span.end + ":" + diagnostic.message;

	public static function inlayHints(service:LanguageService, path:String, start:Int, end:Int,
			?token:CancellationToken):Array<InlayHint> {
		var state = service.stateFor(path),
			result:Array<InlayHint> = [];
		if (state == null)
			return result;
		state = service.ensureBodiesIndexed(state, token);
		var model = service.modelOf(state),
			tokens = service.tokensOf(state);
		if (model == null || tokens == null)
			return result;
		for (index in 0...tokens.length) {
			if (token != null)
				token.check();
			var current = TokenId.ofRow(index);
			if (tokens.start(current) > end)
				break;
			if (tokens.kind(current) == Var && index + 1 < tokens.length
				&& tokens.kind(TokenId.ofRow(index + 1)) == Identifier) {
				var name = TokenId.ofRow(index + 1),
					typed = index + 2 < tokens.length && tokens.kind(TokenId.ofRow(index + 2)) == Colon;
				if (tokens.end(name) >= start && tokens.end(name) <= end && !typed) {
					var context = model.index.completionContext(tokens.end(name)),
						localType:Null<CompilerType> = null;
					for (local in context.locals)
						if (local.name == tokens.text(name))
							localType = local.type;
					if (localType != null)
						result.push({
							position: tokens.end(name),
							label: ": " + LanguageService.compilerTypeName(localType),
							kind: "type",
							paddingLeft: false,
							paddingRight: false
						});
				}
			}
			// A call's arguments get their parameters' names; a declaration's parameters are named already, and a function
			// whose inferred result its body failed to type has no signature to describe.
			if (tokens.kind(current) == LeftParen && index > 0
				&& ((tokens.kind(TokenId.ofRow(index - 1)) == Identifier
				&& (index < 2 || tokens.kind(TokenId.ofRow(index - 2)) != Function))
				|| tokens.kind(TokenId.ofRow(index - 1)) == New))
				addParameterHints(service, path, tokens, index, start, end, result);
		}
		result.sort((left, right) -> std.Comparison.compare(left.position, right.position));
		return result;
	}

	static function addParameterHints(service:LanguageService, path:String, tokens:TokenTable, open:Int, start:Int,
			end:Int, result:Array<InlayHint>):Void {
		var signature = service.signatureHelp(path, tokens.end(TokenId.ofRow(open)));
		if (signature == null || signature.parameters.length == 0)
			return;
		var depth = 1, argument = 0, cursor = open + 1, argumentStart = cursor;
		while (cursor < tokens.length && depth > 0) {
			var kind = tokens.kind(TokenId.ofRow(cursor));
			switch kind {
				case LeftParen, LeftBracket, LeftBrace:
					depth++;
				case RightParen, RightBracket, RightBrace:
					depth--;
					if (depth == 0) {
						addParameterHint(tokens, argumentStart, cursor, argument, signature.parameters, start, end,
							result);
						break;
					}
				case Comma:
					if (depth == 1) {
						addParameterHint(tokens, argumentStart, cursor, argument++, signature.parameters, start, end,
							result);
						argumentStart = cursor + 1;
					}
				default:
			}
			cursor++;
		}
	}

	static function addParameterHint(tokens:TokenTable, startIndex:Int, endIndex:Int, argument:Int,
			parameters:Array<String>, rangeStart:Int, rangeEnd:Int, result:Array<InlayHint>):Void {
		if (argument >= parameters.length || startIndex >= endIndex)
			return;
		var first = TokenId.ofRow(startIndex),
			parameter = parameters[argument],
			split = parameter.splitOnce(":"),
			name = split == null ? parameter : split.before;
		if (tokens.start(first) < rangeStart || tokens.start(first) > rangeEnd || (tokens.kind(first) == Identifier
			&& tokens.text(first) == name))
			return;
		result.push({
			position: tokens.start(first),
			label: name + ":",
			kind: "parameter",
			paddingLeft: false,
			paddingRight: true
		});
	}

	public static function foldingRanges(service:LanguageService, path:String):Array<FoldingRegion> {
		var state = service.stateFor(path);
		return state == null ? [] : indexedStructure(service, state).folds.copy();
	}

	/** Edits that format `path` between byte offsets `start` and `end`, with `config` (the file's project setting, ProjectFormat). */
	public static function format(service:LanguageService, path:String, start:Int, end:Int,
			config:FormatConfig):Array<TextEdit> {
		var state = service.stateFor(path);
		return state == null ? [] : SyntaxFeatures.format(path, state.source, start, end, config, state.revision);
	}

	public static function selectionRanges(service:LanguageService, path:String,
			positions:Array<Int>):Array<Array<SourceSpan>> {
		var state = service.stateFor(path);
		return state == null ? [] : SyntaxFeatures.selectionSpans(LanguageService.effectiveTokens(state),
			indexedStructure(service, state).containers, positions);
	}

	public static function documentLinks(service:LanguageService, path:String,
			?token:CancellationToken):Array<DocumentLink> {
		var state = service.stateFor(path);
		return state == null ? [] : SyntaxFeatures.importLinks(state.source, LanguageService.effectiveTokens(state),
			name -> {
				var target = service.compiler.modules.get(name);
				target == null ? null : target.source.path;
			}, token);
	}

	static function indexedStructure(service:LanguageService, state:ModuleState):StructuralIndexEntry {
		var cached = service.structuralIndex.get(state.name);
		if (cached != null && cached.revision == state.revision)
			return cached;
		var structure = SyntaxFeatures.structure(state.source, LanguageService.effectiveTokens(state),
			[for (symbol in LanguageServiceReferences.indexedWorkspaceSymbols(service, state)) symbol.span]);
		service.structuralIndex.set(state.name, cached = {
			revision: state.revision,
			folds: structure.folds,
			containers: structure.containers
		});
		return cached;
	}
	public static function codeLenses(service:LanguageService, path:String):Array<CodeLensItem> {
		var state = service.stateFor(path);
		if (state == null)
			return [];
		var ast = LanguageService.effectiveAst(state);
		if (ast == null)
			return [];
		var result:Array<CodeLensItem> = [];
		for (fn in ast.functions)
			if (AstFunctions.hasMetadata(fn, "test"))
				result.push({
					span: fn.nameSpan != null ? fn.nameSpan : fn.span,
					title: "▶ Run Test",
					command: "haxeon.runTest",
					arguments: [state.source.path, state.name + "." + fn.name]
				});
		for (cls in ast.classes)
			for (method in cls.methods)
				if (method.isStatic && AstFunctions.hasMetadata(method, "test")) {
					var qualifiedClass = compiler.semantic.ModuleCanonicalizer.declaredTypePath(state.name, ast,
						cls.name);
					result.push({
						span: method.nameSpan != null ? method.nameSpan : method.span,
						title: "▶ Run Test",
						command: "haxeon.runTest",
						arguments: [state.source.path, qualifiedClass + "." + method.name]
					});
				}
		result.sort((left, right) -> left.span.start - right.span.start);
		return result;
	}

}
