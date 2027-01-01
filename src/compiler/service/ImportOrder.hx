package compiler.service;

import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceFile;
import compiler.service.UnusedImports.ImportTarget;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Token.TokenKind;
import compiler.syntax.TokenTable;
import compiler.syntax.TokenTable.TokenId;

/** A run of import lines that is not in order, with the same lines sorted, or why it is left as written. */
typedef ImportBlock = {
	/** Byte offsets of the whole lines the run occupies, from the start of its first line to the end of its last (no newline). */
	final start:Int;

	final end:Int;

	/** The lines in order, or null when sorting could change what a name means (see `unsafe`). */
	final sorted:Null<String>;

	final unsafe:Null<String>;
}

/**
 * Keeps import statements in order: within each run of consecutive import lines, sorted by path (ASCII, so `compiler.core.Diagnostic` comes
 * before `compiler.ffi.hxi.HxiAbi`). A run ends at anything that is not an import line: a blank line, a comment, a conditional-compilation
 * line, a `using`, or an import that shares its line with other code. Those boundaries stay where they are, so grouping and `#if`
 * blocks are preserved.
 *
 * A later import of a name wins over an earlier one, so a run is only sorted when no two of its imports make the same short name
 * visible: the alias, or the type an import names, or for a whole module every name it declares (resolved like `UnusedImports`).
 * A run with a package wildcard (`pack.*`) is never sorted, since what it brings is not known here.
 */
class ImportOrder {
	/**
	 * Tokens of `source` with its conditional directives blanked out (offsets preserved), so a file with `#if` can be read. The
	 * directive lines are still text in `source`, so they still end a run. A table makes no `SourceSpan`, so the scan's files
	 * stay out of the process-wide table of files, which keeps what it holds.
	 */
	public static function tokens(path:String, source:String):TokenTable {
		var file = new SourceFile(path, source), processed:Null<SourceFile> = null;
		try {
			var blanked = new SourceFile(path, ConditionalCompilation.process(file, [], false).text);
			processed = blanked;
			return new Lexer(blanked).tokenizeTable();
		} catch (error:CompileError) {
			// Its diagnostic's span does put the file in that table: without the text.
			file.releaseText(true);
			if (processed != null)
				processed.releaseText(true);
			throw error;
		}
	}

	/** The runs of `source` that are out of order; `tokens` come from `tokens(path, source)`. */
	public static function find(source:String, tokens:TokenTable,
			resolve:(String) -> Null<ImportTarget>):Array<ImportBlock> {
		var blocks:Array<ImportBlock> = [], file = new SourceFile("", source);
		for (run in runs(file, tokens, 2)) {
			var keys = run.map(line -> line.key);
			var ordered = keys.copy();
			ordered.sort(compare);
			if (ordered.join("\n") == keys.join("\n"))
				continue;
			var start = run[0].start,
				end = run[run.length - 1].end,
				unsafe = conflict(run, resolve);
			var sorted:Null<String> = null;
			if (unsafe == null) {
				var lines = run.copy();
				lines.sort((a, b) -> compare(a.key, b.key));
				sorted = lines.map(line -> file.slice(line.start, line.end)).join("\n");
			}
			blocks.push({
				start: start,
				end: end,
				sorted: sorted,
				unsafe: unsafe
			});
		}
		return blocks;
	}

	/** `source` with every run that can be sorted safely sorted. */
	public static function sort(source:String, tokens:TokenTable, resolve:(String) -> Null<ImportTarget>):String {
		var edits = new SourceEdits(new SourceFile("", source));
		for (block in find(source, tokens, resolve))
			if (block.sorted != null)
				edits.replace(block.start, block.end, block.sorted);
		return edits.apply();
	}

	/**
	 * Where `import path;` goes in `source`, as the text to insert at an offset: in order within the file's first run of import
	 * lines outside any `#if` block, else on its own after the package declaration, else at the start. An import inside a
	 * conditional block would exist only where its condition holds. `tokens` come from `tokens(path, source)`.
	 */
	public static function insertion(source:String, tokens:TokenTable, path:String):{offset:Int, text:String} {
		var file = new SourceFile("", source),
			statement = 'import $path;',
			imports = runs(file, tokens, 1).filter(run -> !insideConditional(file, run[0].start));
		if (imports.length > 0) {
			var run = imports[0];
			for (line in run)
				if (compare(path, line.key) < 0)
					return {offset: line.start, text: statement + "\n"};
			return {offset: run[run.length - 1].end, text: "\n" + statement};
		}
		for (index in 0...tokens.length) {
			if (tokens.kind(TokenId.ofRow(index)) != TokenKind.Package)
				continue;
			var end = index;
			while (end < tokens.length && tokens.kind(TokenId.ofRow(end)) != TokenKind.Semicolon
				&& tokens.kind(TokenId.ofRow(end)) != TokenKind.Eof)
				end++;
			if (end < tokens.length && tokens.kind(TokenId.ofRow(end)) == TokenKind.Semicolon)
				return {offset: SourceEdits.lineEndAt(file, tokens.end(TokenId.ofRow(end))), text: "\n\n" + statement};
			break;
		}
		return {offset: 0, text: statement + "\n\n"};
	}

	/** Whether `offset` lies inside a `#if` … `#end` block of `file`, by its directive lines. */
	static function insideConditional(file:SourceFile, offset:Int):Bool {
		var depth = 0;
		for (line in file.slice(0, offset).split("\n")) {
			var directive = line.trim();
			if (directive.startsWith("#if"))
				depth++;
			else if (directive.startsWith("#end") && depth > 0)
				depth--;
		}
		return depth > 0;
	}

	static function compare(a:String, b:String):Int
		return a < b ? -1 : a > b ? 1 : 0;

	/** Consecutive whole-line import statements, as runs of at least `minimum`. */
	static function runs(file:SourceFile, tokens:TokenTable, minimum:Int):Array<Array<ImportLine>> {
		var result:Array<Array<ImportLine>> = [], current:Array<ImportLine> = [], index = 0;
		function close() {
			if (current.length >= minimum)
				result.push(current);
			current = [];
		}
		while (index < tokens.length) {
			if (tokens.kind(TokenId.ofRow(index)) != TokenKind.Import) {
				index++;
				continue;
			}
			var first = index, parts:Array<String> = [], alias:Null<String> = null, wildcard = false;
			index++;
			while (index < tokens.length && tokens.kind(TokenId.ofRow(index)) != TokenKind.Semicolon
				&& tokens.kind(TokenId.ofRow(index)) != TokenKind.Eof) {
				var token = TokenId.ofRow(index), kind = tokens.kind(token);
				if (kind == TokenKind.Star)
					wildcard = true;
				else if (kind == TokenKind.Identifier && tokens.text(token) == "as" && parts.length > 0)
					alias = index + 1 < tokens.length ? tokens.text(TokenId.ofRow(index + 1)) : null;
				else if (kind == TokenKind.Identifier && alias == null)
					parts.push(tokens.text(token));
				index++;
			}
			if (index >= tokens.length || tokens.kind(TokenId.ofRow(index)) != TokenKind.Semicolon) {
				close();
				continue;
			}
			var statementStart = tokens.start(TokenId.ofRow(first)),
				statementEnd = tokens.end(TokenId.ofRow(index));
			var lineStart = SourceEdits.lineStartAt(file, statementStart),
				lineEnd = SourceEdits.lineEndAt(file, statementEnd);
			var alone = SourceEdits.isBlank(file, lineStart, statementStart)
				&& SourceEdits.isBlank(file, statementEnd, lineEnd);
			if (!alone) {
				close();
				continue;
			}
			// Only a newline may separate two lines of one run: a blank line, comment or directive between them ends it.
			if (current.length > 0 && lineStart != current[current.length - 1].end + 1)
				close();
			var path = parts.join(".") + (wildcard ? ".*" : "");
			current.push({
				start: lineStart,
				end: lineEnd,
				key: path + (alias != null ? ' as $alias' : ""),
				path: parts.join("."),
				alias: alias,
				wildcard: wildcard
			});
		}
		close();
		return result;
	}

	/** Why sorting the run could change what a name means, or null when it cannot. */
	static function conflict(run:Array<ImportLine>, resolve:(String) -> Null<ImportTarget>):Null<String> {
		var owners = new Map<String, String>();
		for (line in run) {
			if (line.wildcard && resolve(line.path) == null)
				return '${line.path}.* imports names that are not known here';
			for (name in bound(line, resolve)) {
				var other = owners.get(name);
				if (other != null && other != line.key)
					return '$name is imported by both $other and ${line.key}';
				owners.set(name, line.key);
			}
		}
		return null;
	}

	/** The short names an import line makes visible. */
	static function bound(line:ImportLine, resolve:(String) -> Null<ImportTarget>):Array<String> {
		if (line.alias != null)
			return [line.alias];
		var parts = line.path.split("."), last = parts[parts.length - 1];
		var target = resolve(line.path);
		if (target == null)
			return line.wildcard ? [] : [last];
		var names = UnusedImports.visibleNames(target.program, line.wildcard ? null : target.member);
		if (names == null)
			return line.wildcard ? [] : [last];
		if (!line.wildcard && names.indexOf(last) < 0)
			names.push(last);
		return names;
	}
}

private typedef ImportLine = {
	final start:Int;
	final end:Int;

	/** What the run is sorted by: the path, `.*` for a wildcard, and ` as Alias`. */
	final key:String;

	final path:String;
	final alias:Null<String>;
	final wildcard:Bool;
}
