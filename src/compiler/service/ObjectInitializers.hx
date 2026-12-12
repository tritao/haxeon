package compiler.service;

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

	/** Replacement text (` { f1 = e1, f2 = e2, };`). */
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
 * targets cannot. Skips any sequence containing comments, duplicate fields, or right-hand sides that reference `x`.
 */
@:nullSafety(Strict)
class ObjectInitializers {
	/** `code` is a file's code tokens (`FormatTokenTools.code`); `source` is the raw file text. */
	public static function find(code:Array<FormatToken>, source:String):Array<ObjectInitializerCandidate> {
		var bytes = haxe.io.Bytes.ofString(source), found:Array<ObjectInitializerCandidate> = [], i = 0;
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
					|| prev == TokenKind.Inline) {
					i++;
					continue;
				}
			}
			if (kindOf(code[i + 1]) != TokenKind.Identifier) {
				i++;
				continue;
			}
			var varName = code[i + 1].text;
			var cursor = i + 2;
			// Optional `: Type` annotation (skip simple type until `=`).
			if (cursor < code.length && kindOf(code[cursor]) == TokenKind.Colon) {
				cursor++;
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
			if (newCursor >= code.length || kindOf(code[newCursor]) != TokenKind.Identifier) {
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
				|| kindOf(code[closeParen + 1]) != TokenKind.Semicolon) {
				i++;
				continue;
			}
			var emptyParens = closeParen == openParen + 1;
			var declSemi = closeParen + 1;
			// Collect consecutive `varName.field = expr;` statements.
			var fields:Array<{name:String, value:String}> = [];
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
				// Skip if there is a comment between the previous semicolon and this statement's semicolon.
				if (hasComment(bytes, code[lastSemi].end, code[valEnd].end))
					break;
				seen.set(fieldName, true);
				var valText = sliceBytes(bytes, code[valStart].start, code[valEnd - 1].end);
				fields.push({name: fieldName, value: valText});
				lastSemi = valEnd;
				stmtStart = valEnd + 1;
			}
			if (fields.length >= 2) {
				var replaceStart = emptyParens ? code[openParen].start : code[declSemi].start;
				var parts = [for (f in fields) '${f.name} = ${f.value}'];
				found.push({
					start: code[i].start,
					replaceStart: replaceStart,
					replaceEnd: code[lastSemi].end,
					replacement: ' {${parts.join(", ")}};',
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
		for (idx in start...end)
			if (kindOf(code[idx]) == TokenKind.Identifier && code[idx].text == name
				&& (idx == start || kindOf(code[idx - 1]) != TokenKind.Dot))
				return true;
		return false;
	}

	static function sliceBytes(bytes:haxe.io.Bytes, start:Int, end:Int):String
		return end > start ? bytes.getString(start, end - start) : "";

	static function hasComment(bytes:haxe.io.Bytes, start:Int, end:Int):Bool {
		var slice = sliceBytes(bytes, start, end);
		return slice.indexOf("//") >= 0 || slice.indexOf("/*") >= 0;
	}
}
