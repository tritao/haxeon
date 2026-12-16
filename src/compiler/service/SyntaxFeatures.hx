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
@:nullSafety(Strict)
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
			moduleFile:String->Null<String>, ?token:CancellationToken):Array<DocumentLink>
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
		var prefix = 0, limit = Std.int(Math.min(text.length, formatted.length));
		while (prefix < limit && text.charCodeAt(prefix) == formatted.charCodeAt(prefix))
			prefix++;
		var textSuffix = text.length, formattedSuffix = formatted.length;
		while (textSuffix > prefix
			&& formattedSuffix > prefix
			&& text.charCodeAt(textSuffix - 1) == formatted.charCodeAt(formattedSuffix - 1)) {
			textSuffix--;
			formattedSuffix--;
		}
		return [
			{
				path: path,
				span: source.span(source.byteOffsetForStringOffset(prefix),
					source.byteOffsetForStringOffset(textSuffix)),
				replacement: formatted.substring(prefix, formattedSuffix),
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
		for (span in commentSpans(source.text, source)) {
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
	static function importLinks(source:SourceFile, tokens:Null<TokenTable>, moduleFile:String->Null<String>,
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
	static function importTarget(importPath:String, moduleFile:String->Null<String>):Null<String> {
		var candidate = importPath;
		while (candidate.length > 0) {
			var found = moduleFile(candidate);
			if (found != null)
				return found;
			var separator = candidate.lastIndexOf(".");
			candidate = separator < 0 ? "" : candidate.substring(0, separator);
		}
		return null;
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
