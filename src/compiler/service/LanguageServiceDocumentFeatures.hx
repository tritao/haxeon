package compiler.service;

import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.formatter.FormatConfig;
import compiler.formatter.Formatter;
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
@:nullSafety(Strict)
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
			if (tokens.kind(current) == LeftParen && index > 0
				&& (tokens.kind(TokenId.ofRow(index - 1)) == Identifier
				|| tokens.kind(TokenId.ofRow(index - 1)) == New))
				addParameterHints(service, path, tokens, index, start, end, result);
		}
		result.sort((left, right) -> Reflect.compare(left.position, right.position));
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
			separator = parameter.indexOf(":"),
			name = separator < 0 ? parameter : parameter.substring(0, separator);
		if (tokens.start(first) < rangeStart || tokens.start(first) > rangeEnd || tokens.kind(first) == Identifier
			&& tokens.text(first) == name)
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
		if (state == null || start < 0 || end < start || end > state.source.bytes.length)
			return [];
		var source = state.source.text,
			formatted = Formatter.format(source, config, state.source.stringOffsetForByteOffset(start),
				state.source.stringOffsetForByteOffset(end), path);
		if (formatted == null || formatted == source)
			return [];
		var prefix = 0, limit = Std.int(Math.min(source.length, formatted.length));
		while (prefix < limit && source.charCodeAt(prefix) == formatted.charCodeAt(prefix))
			prefix++;
		var sourceSuffix = source.length, formattedSuffix = formatted.length;
		while (sourceSuffix > prefix
			&& formattedSuffix > prefix
			&& source.charCodeAt(sourceSuffix - 1) == formatted.charCodeAt(formattedSuffix - 1)) {
			sourceSuffix--;
			formattedSuffix--;
		}
		return [
			{
				path: path,
				span: state.source.span(state.source.byteOffsetForStringOffset(prefix),
					state.source.byteOffsetForStringOffset(sourceSuffix)),
				replacement: formatted.substring(prefix, formattedSuffix),
				revision: state.revision,
				stale: false
			}
		];
	}

	public static function selectionRanges(service:LanguageService, path:String,
			positions:Array<Int>):Array<Array<SourceSpan>> {
		var state = service.stateFor(path), result:Array<Array<SourceSpan>> = [];
		if (state == null)
			return result;
		var structure = indexedStructure(service, state),
			tokens = LanguageService.effectiveTokens(state);
		for (position in positions) {
			var spans:Array<SourceSpan> = [];
			if (tokens != null)
				for (token in tokens)
					if (tokens.kind(token) != Eof && position >= tokens.start(token) && position <= tokens.end(token)) {
						spans.push(tokens.span(token));
						break;
					}
			for (span in structure.containers)
				if (position >= span.start && position <= span.end)
					spans.push(span);
			spans.sort((left, right) -> Reflect.compare(left.end - left.start, right.end - right.start));
			var unique:Array<SourceSpan> = [];
			for (span in spans)
				if (unique.length == 0 || unique[unique.length - 1].start != span.start
					|| unique[unique.length - 1].end != span.end)
					unique.push(span);
			result.push(unique);
		}
		return result;
	}

	public static function documentLinks(service:LanguageService, path:String,
			?token:CancellationToken):Array<DocumentLink> {
		var state = service.stateFor(path),
			tokens = state == null ? null : LanguageService.effectiveTokens(state),
			result:Array<DocumentLink> = [];
		if (state == null || tokens == null)
			return result;
		var index = 0;
		while (index < tokens.length) {
			if (token != null)
				token.check();
			if (tokens.kind(TokenId.ofRow(index)) != Import) {
				index++;
				continue;
			}
			index++;
			if (index >= tokens.length || tokens.kind(TokenId.ofRow(index)) != Identifier)
				continue;
			var start = tokens.start(TokenId.ofRow(index)),
				end = tokens.end(TokenId.ofRow(index)),
				parts = [tokens.text(TokenId.ofRow(index))];
			index++;
			while (index + 1 < tokens.length && tokens.kind(TokenId.ofRow(index)) == Dot
				&& tokens.kind(TokenId.ofRow(index + 1)) == Identifier) {
				parts.push(tokens.text(TokenId.ofRow(index + 1)));
				end = tokens.end(TokenId.ofRow(index + 1));
				index += 2;
			}
			var importPath = parts.join("."),
				target = importedModule(service, importPath);
			if (target != null)
				result.push({
					span: state.source.span(start, end),
					targetPath: target.source.path,
					tooltip: "Open " + importPath
				});
		}
		return result;
	}

	static function importedModule(service:LanguageService, importPath:String):Null<ModuleState> {
		var candidate = importPath;
		while (candidate.length > 0) {
			var state = service.compiler.modules.get(candidate);
			if (state != null)
				return state;
			var separator = candidate.lastIndexOf(".");
			if (separator < 0)
				break;
			candidate = candidate.substring(0, separator);
		}
		return null;
	}

	static function indexedStructure(service:LanguageService, state:ModuleState):StructuralIndexEntry {
		var cached = service.structuralIndex.get(state.name);
		if (cached != null && cached.revision == state.revision)
			return cached;
		var folds:Array<FoldingRegion> = [],
			containers:Array<SourceSpan> = [],
			tokens = LanguageService.effectiveTokens(state),
			source = state.source;
		if (tokens != null) {
			var braces:Array<TokenId> = [],
				firstImport:Null<Int> = null,
				lastImport:Null<Int> = null,
				inImport = false;
			for (row in 0...tokens.length) {
				var token = TokenId.ofRow(row);
				switch tokens.kind(token) {
					case LeftBrace:
						braces.push(token);
					case RightBrace:
						var open = braces.pop();
						if (open != null) {
							var span = source.span(tokens.start(open), tokens.end(token));
							folds.push({span: span, kind: "region"});
							containers.push(span);
						}
					case Import:
						inImport = true;
						if (firstImport == null)
							firstImport = tokens.start(token);
					case Semicolon:
						if (inImport) {
							lastImport = tokens.end(token);
							inImport = false;
						}
					default:
				}
			}
			if (firstImport != null && lastImport != null)
				folds.push({span: source.span(firstImport, lastImport), kind: "imports"});
		}
		for (span in commentSpans(source.text, source)) {
			folds.push({span: span, kind: "comment"});
			containers.push(span);
		}
		addConditionalFolds(source, folds, containers);
		for (symbol in LanguageServiceReferences.indexedWorkspaceSymbols(service, state))
			containers.push(symbol.span);
		containers.push(source.span(0, source.bytes.length));
		folds.sort((left, right) -> Reflect.compare(left.span.start, right.span.start));
		service.structuralIndex.set(state.name, cached = {
			revision: state.revision,
			folds: folds,
			containers: containers
		});
		return cached;
	}

	static function commentSpans(text:String, file:SourceFile):Array<SourceSpan> {
		var result:Array<SourceSpan> = [], position = 0;
		while (position + 1 < text.length) {
			var quote = text.charAt(position);
			if (quote == "\"" || quote == "'") {
				position++;
				while (position < text.length)
					if (text.charAt(position) == "\\")
						position += 2;
					else if (text.charAt(position++) == quote)
						break;
				continue;
			}
			var marker = text.substr(position, 2), start = position;
			if (marker == "//") {
				var newline = text.indexOf("\n", position + 2);
				position = newline < 0 ? text.length : newline;
				result.push(file.span(file.byteOffsetForStringOffset(start), file.byteOffsetForStringOffset(position)));
			} else if (marker == "/*") {
				var close = text.indexOf("*/", position + 2);
				position = close < 0 ? text.length : close + 2;
				result.push(file.span(file.byteOffsetForStringOffset(start), file.byteOffsetForStringOffset(position)));
			} else
				position++;
		}
		return result;
	}

	static function addConditionalFolds(file:SourceFile, folds:Array<FoldingRegion>,
			containers:Array<SourceSpan>):Void {
		var source = file.text, offset = 0, stack:Array<Int> = [];
		while (offset < source.length) {
			var newline = source.indexOf("\n", offset),
				end = newline < 0 ? source.length : newline + 1,
				line = StringTools.trim(source.substring(offset, end));
			if (StringTools.startsWith(line, "#if"))
				stack.push(offset);
			else if (StringTools.startsWith(line, "#end")) {
				var start = stack.pop();
				if (start != null) {
					var span = file.span(file.byteOffsetForStringOffset(start), file.byteOffsetForStringOffset(end));
					folds.push({span: span, kind: "region"});
					containers.push(span);
				}
			}
			offset = end;
		}
	}
}
