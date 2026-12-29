package compiler.service;

import std.text.StringBuilder;
import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Token.TokenKind;

/** A `var x = new T(...);` immediately followed by 2+ `x.field = expr;` assignments. */
typedef ObjectInitializerCandidate = {
	/** Offset of `var`/`final`, where the finding is reported. */
	final start:Int;

	/** Offset of the `new` construction's replacement start (empty `()` or the `;`). */
	final replaceStart:Int;

	/** Offset past the last `x.field = expr;` semicolon. */
	final replaceEnd:Int;

	/** Replacement text: ` {f1 = e1, f2 = e2};`, or a field a line when that is too long or a value spans lines. */
	final replacement:String;

	/** Local variable name being initialized. */
	final name:String;

	/** Number of field assignments folded into the initializer. */
	final count:Int;
}

/**
 * Finds `var x = new T(...); x.a = e1; x.b = e2;` sequences (2+ consecutive assignments on a fresh `new`) that can be
 * written as an object initializer `var x = new T(...) { a = e1, b = e2, };`.
 *
 * Opt-in rule (`--only object-initializer`): Haxeon-native code (`packages/ui`, apps) can use it directly; stock-Haxe
 * targets cannot. Skips what the initializer would change or lose: a sequence containing comments, `#if` directives or
 * `@formatter:off` regions, duplicate fields, right-hand sides that reference `x` (also in an interpolated string), a `scoped`
 * local, which a right-hand side that throws would leave undisposed, and a local annotated with another type than `T`, whose
 * fields need not be `T`'s.
 */
class ObjectInitializers {
	/** The widest line a one-line initializer may make, the formatter's default. */
	static inline final MAX_WIDTH = 120;

	/** `code` is a file's code tokens (`FormatTokenTools.code`); `source` is the raw file text. */
	public static function find(code:Array<FormatToken>, source:String):Array<ObjectInitializerCandidate> {
		var bytes = std.bytes.Bytes.ofString(source), found:Array<ObjectInitializerCandidate> = [], i = 0;
		while (i < code.length - 8) {
			var kw = kindOf(code[i]);
			if (kw != TokenKind.Var && kw != TokenKind.Final) {
				i++;
				continue;
			}
			// Only standalone `var`/`final` declarations (not preceded by `public`/`private`/`static`/`override`/`inline`).
			if (i > 0) {
				var prev = kindOf(code[i - 1]);
				if (prev == TokenKind.Public || prev == TokenKind.Private || prev == TokenKind.Static
					|| prev == TokenKind.Inline || code[i - 1].text == "scoped") {
					i++;
					continue;
				}
			}
			if (kindOf(code[i + 1]) != TokenKind.Identifier) {
				i++;
				continue;
			}
			var varName = code[i + 1].text;
			var cursor = i + 2, annotated:Null<String> = null;
			// Optional `: Type` annotation (skip simple type until `=`).
			if (cursor < code.length && kindOf(code[cursor]) == TokenKind.Colon) {
				cursor++;
				annotated = lastName(code, cursor);
				var depth = 0;
				while (cursor < code.length) {
					var k = kindOf(code[cursor]);
					if (k == TokenKind.Less || k == TokenKind.LeftParen || k == TokenKind.LeftBrace)
						depth++;
					else if (k == TokenKind.Greater || k == TokenKind.RightParen || k == TokenKind.RightBrace) {
						if (depth == 0)
							break;
						depth--;
					} else if (depth == 0 && (k == TokenKind.Assign || k == TokenKind.Semicolon))
						break;
					cursor++;
				}
			}
			if (cursor + 3 >= code.length || kindOf(code[cursor]) != TokenKind.Assign
				|| kindOf(code[cursor + 1]) != TokenKind.New) {
				i++;
				continue;
			}
			// Scan `new QualifiedName<...>(...)`.
			var newCursor = cursor + 2;
			if (newCursor >= code.length || kindOf(code[newCursor]) != TokenKind.Identifier
				|| (annotated != null && annotated != lastName(code, newCursor))) {
				i++;
				continue;
			}
			newCursor++;
			while (newCursor + 1 < code.length && kindOf(code[newCursor]) == TokenKind.Dot
				&& kindOf(code[newCursor + 1]) == TokenKind.Identifier)
				newCursor += 2;
			// Optional `<TypeArgs>`.
			if (newCursor < code.length && kindOf(code[newCursor]) == TokenKind.Less) {
				var depth = 0;
				while (newCursor < code.length) {
					var k = kindOf(code[newCursor]);
					if (k == TokenKind.Less)
						depth++;
					else if (k == TokenKind.Greater) {
						depth--;
						if (depth == 0) {
							newCursor++;
							break;
						}
					}
					newCursor++;
				}
			}
			if (newCursor >= code.length || kindOf(code[newCursor]) != TokenKind.LeftParen) {
				i++;
				continue;
			}
			var openParen = newCursor;
			var closeParen = matchClosing(code, openParen, TokenKind.LeftParen, TokenKind.RightParen);
			if (closeParen < 0 || closeParen + 1 >= code.length
				|| kindOf(code[closeParen + 1]) != TokenKind.Semicolon
				|| !FormatTokenTools.areAdjacent(code, openParen, closeParen + 1, bytes)) {
				i++;
				continue;
			}
			var emptyParens = closeParen == openParen + 1;
			var declSemi = closeParen + 1;
			// Collect consecutive `varName.field = expr;` statements.
			var fields:Array<{name:String, start:Int, end:Int}> = [];
			var seen:Map<String, Bool> = [];
			var stmtStart = declSemi + 1;
			var lastSemi = declSemi;
			while (stmtStart + 4 < code.length) {
				if (kindOf(code[stmtStart]) != TokenKind.Identifier || code[stmtStart].text != varName
					|| kindOf(code[stmtStart + 1]) != TokenKind.Dot
					|| kindOf(code[stmtStart + 2]) != TokenKind.Identifier
					|| kindOf(code[stmtStart + 3]) != TokenKind.Assign)
					break;
				var fieldName = code[stmtStart + 2].text;
				if (seen.exists(fieldName))
					break;
				var valStart = stmtStart + 4;
				var valEnd = findStatementEnd(code, valStart);
				if (valEnd < 0 || valEnd == valStart)
					break;
				if (referencesName(code, valStart, valEnd, varName))
					break;
				if (!FormatTokenTools.areAdjacent(code, lastSemi, valEnd, bytes))
					break;
				seen.set(fieldName, true);
				fields.push({name: fieldName, start: valStart, end: valEnd});
				lastSemi = valEnd;
				stmtStart = valEnd + 1;
			}
			if (fields.length >= 2) {
				var replaceStart = emptyParens ? code[openParen].start : code[declSemi].start;
				found.push({
					start: code[i].start,
					replaceStart: replaceStart,
					replaceEnd: code[lastSemi].end,
					replacement: initializer(code, bytes, fields, replaceStart),
					name: varName,
					count: fields.length
				});
				i = lastSemi + 1;
				continue;
			}
			i++;
		}
		return found;
	}

	static function kindOf(token:FormatToken):Null<TokenKind>
		return FormatTokenTools.codeKind(token);

	static function matchClosing(code:Array<FormatToken>, open:Int, openKind:TokenKind, closeKind:TokenKind):Int {
		var depth = 0;
		for (idx in open...code.length) {
			var k = kindOf(code[idx]);
			if (k == openKind)
				depth++;
			else if (k == closeKind) {
				depth--;
				if (depth == 0)
					return idx;
			}
		}
		return -1;
	}

	static function findStatementEnd(code:Array<FormatToken>, start:Int):Int {
		var parens = 0, brackets = 0, braces = 0;
		for (idx in start...code.length) {
			switch kindOf(code[idx]) {
				case TokenKind.LeftParen: parens++;
				case TokenKind.RightParen:
					if (parens == 0)
						return -1;
					parens--;
				case TokenKind.LeftBracket: brackets++;
				case TokenKind.RightBracket:
					if (brackets == 0)
						return -1;
					brackets--;
				case TokenKind.LeftBrace: braces++;
				case TokenKind.RightBrace:
					if (braces == 0)
						return -1;
					braces--;
				case TokenKind.Semicolon if (parens == 0 && brackets == 0 && braces == 0):
					return idx;
				default:
			}
		}
		return -1;
	}

	static function referencesName(code:Array<FormatToken>, start:Int, end:Int, name:String):Bool {
		for (idx in start...end) {
			var text = code[idx].text;
			if (kindOf(code[idx]) == TokenKind.Identifier && text == name
				&& (idx == start || kindOf(code[idx - 1]) != TokenKind.Dot))
				return true;
			// A string that interpolates may read the local; whether its text only mentions the name is not worth telling.
			if (text.startsWith("'") && text.contains("$") && text.contains(name))
				return true;
		}
		return false;
	}

	/** The last segment of the qualified name at `start`, or null when no name is there. */
	static function lastName(code:Array<FormatToken>, start:Int):Null<String> {
		if (start >= code.length || kindOf(code[start]) != TokenKind.Identifier)
			return null;
		while (start + 2 < code.length && kindOf(code[start + 1]) == TokenKind.Dot
			&& kindOf(code[start + 2]) == TokenKind.Identifier)
			start += 2;
		return code[start].text;
	}

	/** The initializer of `fields`, whose values are code tokens from `start` to before `end`, written at offset `at`. */
	static function initializer(code:Array<FormatToken>, bytes:std.bytes.Bytes,
			fields:Array<{name:String, start:Int, end:Int}>, at:Int):String {
		var lineStart = at;
		while (lineStart > 0 && bytes.get(lineStart - 1) != "\n".code)
			lineStart--;
		var indentEnd = lineStart;
		while (bytes.get(indentEnd) == "\t".code || bytes.get(indentEnd) == " ".code)
			indentEnd++;
		var indent = sliceBytes(bytes, lineStart, indentEnd),
			line =
				' {${[for (f in fields) '${f.name} = ${sliceBytes(bytes, code[f.start].start, code[f.end - 1].end)}'].join(", ")}};',
			width = (indentEnd - lineStart) * 4 + (at - indentEnd) + line.codePointCount();
		if (!line.contains("\n") && width <= MAX_WIDTH)
			return line;
		return " {" + [for (f in fields) '\n$indent\t${f.name} = ${indented(code, bytes, f.start, f.end)}'].join(",")
			+ '\n$indent};';
	}

	/** The tokens from `start` to before `end`, their lines after the first a tab deeper; a string's own lines stay as they are. */
	static function indented(code:Array<FormatToken>, bytes:std.bytes.Bytes, start:Int, end:Int):String {
		var out = new StringBuilder();
		for (index in start...end) {
			if (index > start) {
				var gap = sliceBytes(bytes, code[index - 1].end, code[index].start), lines = gap.splitOnceLast("\n");
				out.append(lines == null ? gap : lines.before + "\n\t" + lines.after);
			}
			out.append(code[index].text);
		}
		return out.toString();
	}

	static function sliceBytes(bytes:std.bytes.Bytes, start:Int, end:Int):String
		return end > start ? bytes.getString(start, end - start) : "";
}
