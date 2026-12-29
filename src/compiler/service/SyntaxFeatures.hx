package compiler.service;

import compiler.core.CancellationToken;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.formatter.FormatConfig;
import compiler.formatter.Formatter;
import compiler.service.LanguageService.DocumentLink;
import compiler.service.LanguageService.FoldingRegion;
import compiler.service.LanguageService.TextEdit;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import compiler.syntax.TokenTable;

/**
 * The editor features that read only one file's syntax (folding, selection ranges, document links, formatting), of its text alone:
 * no compiler holds it, so a language server whose typed queries a check session answers serves these from an open document's
 * text without loading its workspace into a compiler of its own. The editor's compiler answers them from the module it holds
 * (`LanguageServiceDocumentFeatures`) through the same functions.
 */
@:allow(compiler.service.LanguageServiceDocumentFeatures)
class SyntaxFeatures {
	/** The folding ranges of `source`, lexed with `defines` deciding its conditional compilation. */
	public static function foldingRanges(source:SourceFile, defines:Map<String, String>):Array<FoldingRegion>
		return structure(source, lex(source, defines), []).folds;

	/** For each byte offset of `positions` in `source`, the spans around it, innermost first: its token, blocks, declarations, file. */
	public static function selectionRanges(source:SourceFile, defines:Map<String, String>,
			positions:Array<Int>):Array<Array<SourceSpan>> {
		var tokens = lex(source, defines), ast = tokens == null ? null : parse(tokens);
		return selectionSpans(tokens, structure(source, tokens, ast == null ? [] : declarationSpans(ast)).containers,
			positions);
	}

	/** The imports of `source` that name a module `moduleFile` finds the file of. */
	public static function documentLinks(source:SourceFile, defines:Map<String, String>,
			moduleFile:(String) -> Null<String>, ?token:CancellationToken):Array<DocumentLink>
		return importLinks(source, lex(source, defines), moduleFile, token);

	/**
	 * Edits that format `source`, the file at `path`, between byte offsets `start` and `end`, with `config` (the file's project
	 * setting, `compiler.formatter.ProjectFormat`); `revision` is the module's the edits are of, when a compiler holds it.
	 */
	public static function format(path:String, source:SourceFile, start:Int, end:Int, config:FormatConfig,
			?revision:Int):Array<TextEdit> {
		if (start < 0 || end < start || end > source.bytes.length)
			return [];
		var text = source.text,
			formatted = Formatter.format(text, config, source.stringOffsetForByteOffset(start),
				source.stringOffsetForByteOffset(end), path);
		if (formatted == null || formatted == text)
			return [];
		// Compare the UTF-8 bytes, then widen the changed region to whole code points.
		var before = source.bytes, after = formatted.utf8Bytes();
		var prefix = 0, limit = before.length < after.length ? before.length : after.length;
		while (prefix < limit && before.get(prefix) == after.get(prefix))
			prefix++;
		while (prefix > 0 && prefix < before.length && (before.get(prefix) & 0xC0) == 0x80)
			prefix--;
		var textSuffix = before.length, formattedSuffix = after.length;
		while (textSuffix > prefix
			&& formattedSuffix > prefix
			&& before.get(textSuffix - 1) == after.get(formattedSuffix - 1)) {
			textSuffix--;
			formattedSuffix--;
		}
		while (textSuffix < before.length && (before.get(textSuffix) & 0xC0) == 0x80) {
			textSuffix++;
			formattedSuffix++;
		}
		return [
			{
				path: path,
				span: source.span(prefix, textSuffix),
				replacement: formatted.slice(after.textIndex(prefix), after.textIndex(formattedSuffix)),
				revision: revision,
				stale: false
			}
		];
	}

	/** The tokens of `source` as a build lexes it with `defines`; null when it does not lex. */
	static function lex(source:SourceFile, defines:Map<String, String>):Null<TokenTable> {
		try {
			return new Lexer(source, ConditionalCompilation.process(source, defines).text).tokenizeTable();
		} catch (_:CompileError) {
			return null;
		}
	}

	/** The declarations of `tokens`, repaired where they do not parse; null when not even that parses. */
	static function parse(tokens:TokenTable):Null<AstProgram> {
		try {
			return try new Parser(tokens).parseProgram() catch (_:CompileError) new Parser(tokens)
				.parseProgramRecovering()
				.program;
		} catch (_:CompileError) {
			return null;
		}
	}

	/** The spans of `ast`'s declarations and their members: the ones a selection grows through. */
	static function declarationSpans(ast:AstProgram):Array<SourceSpan> {
		var spans:Array<SourceSpan> = [];
		for (fn in ast.functions)
			spans.push(fn.span);
		for (alias in ast.aliases)
			spans.push(alias.span);
		for (decl in ast.abstracts)
			spans.push(decl.span);
		for (decl in ast.interfaces) {
			spans.push(decl.span);
			for (method in decl.methods)
				spans.push(method.span);
		}
		for (decl in ast.enums) {
			spans.push(decl.span);
			for (item in decl.cases)
				spans.push(item.span);
			for (constant in decl.constants ?? [])
				spans.push(constant.span);
			for (method in decl.methods ?? [])
				spans.push(method.span);
		}
		for (decl in ast.classes) {
			spans.push(decl.span);
			for (field in decl.fields)
				spans.push(field.span);
			for (method in decl.methods)
				spans.push(method.span);
		}
		return spans;
	}

	/**
	 * The folds of `source` (its braces, its imports, comments and conditional compilation) and the spans a selection grows
	 * through: the folded blocks, `declarations`, and the whole file.
	 */
	static function structure(source:SourceFile, tokens:Null<TokenTable>,
			declarations:Array<SourceSpan>):{
				folds:Array<FoldingRegion>,
				containers:Array<SourceSpan>
			} {
		var folds:Array<FoldingRegion> = [], containers:Array<SourceSpan> = [];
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
		for (span in commentSpans(source)) {
			folds.push({span: span, kind: "comment"});
			containers.push(span);
		}
		addConditionalFolds(source, folds, containers);
		for (span in declarations)
			containers.push(span);
		containers.push(source.span(0, source.bytes.length));
		folds.sort((left, right) -> Reflect.compare(left.span.start, right.span.start));
		return {folds: folds, containers: containers};
	}

	/** For each of `positions`, its token in `tokens` and the `containers` around it, innermost first, each span once. */
	static function selectionSpans(tokens:Null<TokenTable>, containers:Array<SourceSpan>,
			positions:Array<Int>):Array<Array<SourceSpan>> {
		var result:Array<Array<SourceSpan>> = [];
		for (position in positions) {
			var spans:Array<SourceSpan> = [];
			if (tokens != null)
				for (token in tokens)
					if (tokens.kind(token) != Eof && position >= tokens.start(token) && position <= tokens.end(token)) {
						spans.push(tokens.span(token));
						break;
					}
			for (span in containers)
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

	/**
	 * The imports among `tokens` of `source` whose module `moduleFile` finds a file for, the longest prefix of the import path that
	 * names one (`import pack.Module.Type` links to `pack.Module`).
	 */
	static function importLinks(source:SourceFile, tokens:Null<TokenTable>, moduleFile:(String) -> Null<String>,
			?token:CancellationToken):Array<DocumentLink> {
		var result:Array<DocumentLink> = [];
		if (tokens == null)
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
			var importPath = parts.join("."), target = importTarget(importPath, moduleFile);
			if (target != null) {
				var targetPath:String = target;
				result.push({span: source.span(start, end), targetPath: targetPath, tooltip: "Open " + importPath});
			}
		}
		return result;
	}

	/** The file `moduleFile` finds for the longest prefix of `importPath` that names a module, or null. */
	static function importTarget(importPath:String, moduleFile:(String) -> Null<String>):Null<String> {
		var candidate = importPath;
		while (!candidate.isEmpty()) {
			var found = moduleFile(candidate);
			if (found != null)
				return found;
			var separator = candidate.findLast(".");
			candidate = separator == null ? "" : candidate.slice(candidate.startIndex(), separator);
		}
		return null;
	}

	static function commentSpans(file:SourceFile):Array<SourceSpan> {
		var bytes = file.bytes, result:Array<SourceSpan> = [], position = 0;
		while (position + 1 < bytes.length) {
			var quote = bytes.get(position);
			if (quote == "\"".code || quote == "'".code) {
				position++;
				while (position < bytes.length)
					if (bytes.get(position) == "\\".code)
						position += 2;
					else if (bytes.get(position++) == quote)
						break;
				continue;
			}
			var next = bytes.get(position + 1), start = position;
			if (quote == "/".code && next == "/".code) {
				position += 2;
				while (position < bytes.length && bytes.get(position) != "\n".code)
					position++;
				result.push(file.span(start, position));
			} else if (quote == "/".code && next == "*".code) {
				position += 2;
				while (position + 1 < bytes.length
					&& !(bytes.get(position) == "*".code && bytes.get(position + 1) == "/".code))
					position++;
				position = position + 1 < bytes.length ? position + 2 : bytes.length;
				result.push(file.span(start, position));
			} else
				position++;
		}
		return result;
	}

	static function addConditionalFolds(file:SourceFile, folds:Array<FoldingRegion>,
			containers:Array<SourceSpan>):Void {
		var bytes = file.bytes, offset = 0, stack:Array<Int> = [];
		while (offset < bytes.length) {
			var end = offset;
			while (end < bytes.length && bytes.get(end) != "\n".code)
				end++;
			if (end < bytes.length)
				end++;
			var line = StringTools.trim(file.slice(offset, end));
			if (StringTools.startsWith(line, "#if"))
				stack.push(offset);
			else if (StringTools.startsWith(line, "#end")) {
				var start = stack.pop();
				if (start != null) {
					var span = file.span(start, end);
					folds.push({span: span, kind: "region"});
					containers.push(span);
				}
			}
			offset = end;
		}
	}
}
