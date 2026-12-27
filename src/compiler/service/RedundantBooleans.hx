package compiler.service;

import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Token.TokenKind;

/** A redundant boolean branch: `cond ? true : false`, `cond ? false : true`, or `if (cond) return true; else return false;`. */
typedef RedundantBoolean = {
	/** Offset where the finding is reported. */
	final start:Int;

	/** Start offset replaced by `--fix`. */
	final replaceStart:Int;

	/** End offset replaced by `--fix`. */
	final replaceEnd:Int;

	/** Simplified replacement text. */
	final replacement:String;

	/** Human-readable explanation. */
	final message:String;
}

/**
 * Finds 100% sound redundant boolean branches:
 * - `cond ? true : false` -> `cond`
 * - `cond ? false : true` -> `!(cond)` (or `!cond` for a simple atomic expression)
 * - `if (cond) return true; else return false;` -> `return cond;`
 * - `if (cond) return false; else return true;` -> `return !(cond);`
 *
 * Intentionally does NOT flag `x == true` / `x == false`, because on `Null<Bool>` or `Dynamic` under strict null safety
 * those comparisons are required rather than redundant.
 */
class RedundantBooleans {
	/** `code` is a file's code tokens (`FormatTokenTools.code`); `source` is the raw file text. */
	public static function find(code:Array<FormatToken>, source:String):Array<RedundantBoolean> {
		var bytes = haxe.io.Bytes.ofString(source), found:Array<RedundantBoolean> = [], i = 0;
		while (i < code.length) {
			// Pattern 1: `if (cond) return true; else return false;` and `if (cond) return true; return false;` (and vice versa).
			if (kindOf(code[i]) == TokenKind.If && i + 1 < code.length
				&& kindOf(code[i + 1]) == TokenKind.LeftParen) {
				var closeParen = matchClosing(code, i + 1, TokenKind.LeftParen, TokenKind.RightParen);
				if (closeParen > i + 2 && closeParen + 6 < code.length
					&& kindOf(code[closeParen + 1]) == TokenKind.Return
					&& isBoolLiteral(code[closeParen + 2])
					&& kindOf(code[closeParen + 3]) == TokenKind.Semicolon) {
					var thenVal = kindOf(code[closeParen + 2]) == TokenKind.BoolTrue;
					// Variant 1a: `if (cond) return true; else return false;`
					if (closeParen + 7 < code.length
						&& kindOf(code[closeParen + 4]) == TokenKind.Else
						&& kindOf(code[closeParen + 5]) == TokenKind.Return
						&& isBoolLiteral(code[closeParen + 6])
						&& kindOf(code[closeParen + 7]) == TokenKind.Semicolon) {
						var elseVal = kindOf(code[closeParen + 6]) == TokenKind.BoolTrue;
						if (thenVal != elseVal && !hasComment(bytes, code[i].start, code[closeParen + 7].end)) {
							var condText = sliceBytes(bytes, code[i + 2].start, code[closeParen - 1].end);
							var expr = thenVal ? condText : negate(code, i + 2, closeParen, condText);
							found.push({
								start: code[i].start,
								replaceStart: code[i].start,
								replaceEnd: code[closeParen + 7].end,
								replacement: 'return $expr;',
								message: 'redundant boolean branch; write "return $expr;"'
							});
							i = closeParen + 8;
							continue;
						}
					}
					// Variant 1b: `if (cond) return true; return false;` (only at a block/statement boundary so an
					// unbraced `for (...)`, `while (...)`, `if (...)`, `else`, or `do` does not absorb the fallthrough).
					var atStatementBoundary = i == 0 || switch kindOf(code[i - 1]) {
						case TokenKind.LeftBrace | TokenKind.RightBrace | TokenKind.Semicolon | TokenKind.Colon:
							true;
						default:
							false;
					};
					if (atStatementBoundary && closeParen + 6 < code.length
						&& kindOf(code[closeParen + 4]) == TokenKind.Return
						&& isBoolLiteral(code[closeParen + 5])
						&& kindOf(code[closeParen + 6]) == TokenKind.Semicolon) {
						var fallthroughVal = kindOf(code[closeParen + 5]) == TokenKind.BoolTrue;
						if (thenVal != fallthroughVal && !hasComment(bytes, code[i].start, code[closeParen + 6].end)) {
							var condText = sliceBytes(bytes, code[i + 2].start, code[closeParen - 1].end);
							var expr = thenVal ? condText : negate(code, i + 2, closeParen, condText);
							found.push({
								start: code[i].start,
								replaceStart: code[i].start,
								replaceEnd: code[closeParen + 6].end,
								replacement: 'return $expr;',
								message: 'redundant boolean branch; write "return $expr;"'
							});
							i = closeParen + 7;
							continue;
						}
					}
				}
			}
			// Pattern 2: `? true : false` / `? false : true`.
			if (kindOf(code[i]) == TokenKind.Question && i > 0 && i + 3 < code.length
				&& isBoolLiteral(code[i + 1])
				&& kindOf(code[i + 2]) == TokenKind.Colon
				&& isBoolLiteral(code[i + 3])) {
				var thenVal = kindOf(code[i + 1]) == TokenKind.BoolTrue;
				var elseVal = kindOf(code[i + 3]) == TokenKind.BoolTrue;
				if (thenVal != elseVal && !hasComment(bytes, code[i].start, code[i + 3].end)) {
					if (thenVal) {
						// `cond ? true : false` -> drop ` ? true : false`.
						found.push({
							start: code[i].start,
							replaceStart: code[i - 1].end,
							replaceEnd: code[i + 3].end,
							replacement: "",
							message: 'redundant "? true : false"; the condition is already Bool'
						});
						i += 4;
						continue;
					}
					var condStart = simpleConditionStart(code, i - 1);
					if (condStart >= 0 && !hasComment(bytes, code[condStart].start, code[i + 3].end)) {
						var condText = sliceBytes(bytes, code[condStart].start, code[i - 1].end);
						var negated = negate(code, condStart, i, condText);
						found.push({
							start: code[i].start,
							replaceStart: code[condStart].start,
							replaceEnd: code[i + 3].end,
							replacement: negated,
							message: 'redundant "? false : true"; write "$negated"'
						});
						i += 4;
						continue;
					}
				}
			}
			i++;
		}
		return found;
	}

	static function kindOf(token:FormatToken):Null<TokenKind>
		return FormatTokenTools.codeKind(token);

	static function isBoolLiteral(token:FormatToken):Bool {
		var k = kindOf(token);
		return k == TokenKind.BoolTrue || k == TokenKind.BoolFalse;
	}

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

	static function negate(code:Array<FormatToken>, start:Int, end:Int, text:String):String {
		if (end - start == 1 && kindOf(code[start]) == TokenKind.Identifier)
			return '!$text';
		if (end - start == 2 && kindOf(code[start]) == TokenKind.Not && kindOf(code[start + 1]) == TokenKind.Identifier)
			return code[start + 1].text;
		return '!($text)';
	}

	/**
	 * For `cond ? false : true`, finds the start token of `cond` when `cond` is a simple atomic identifier (optionally
	 * negated) or parenthesized expression bounded by an unambiguous delimiter so `--fix` cannot mis-parse precedence.
	 */
	static function simpleConditionStart(code:Array<FormatToken>, end:Int):Int {
		if (end < 0)
			return -1;
		var start = -1;
		var k = kindOf(code[end]);
		if (k == TokenKind.Identifier) {
			start = end;
			if (start > 0 && kindOf(code[start - 1]) == TokenKind.Not)
				start--;
		} else if (k == TokenKind.RightParen) {
			var depth = 0;
			var idx = end;
			while (idx >= 0) {
				var tk = kindOf(code[idx]);
				if (tk == TokenKind.RightParen)
					depth++;
				else if (tk == TokenKind.LeftParen) {
					depth--;
					if (depth == 0) {
						start = idx;
						break;
					}
				}
				idx--;
			}
			// Do not match a function call `foo(x)` whose `(` follows an identifier.
			if (start > 0 && (kindOf(code[start - 1]) == TokenKind.Identifier
				|| kindOf(code[start - 1]) == TokenKind.RightParen
				|| kindOf(code[start - 1]) == TokenKind.RightBracket))
				return -1;
		} else {
			return -1;
		}
		if (start <= 0)
			return start;
		return switch kindOf(code[start - 1]) {
			case TokenKind.Assign | TokenKind.Return | TokenKind.LeftParen | TokenKind.Comma | TokenKind.Colon
				| TokenKind.LeftBracket | TokenKind.LeftBrace | TokenKind.Semicolon | TokenKind.Arrow:
				start;
			default:
				-1;
		};
	}

	static function sliceBytes(bytes:haxe.io.Bytes, start:Int, end:Int):String
		return end > start ? bytes.getString(start, end - start) : "";

	static function hasComment(bytes:haxe.io.Bytes, start:Int, end:Int):Bool {
		var slice = sliceBytes(bytes, start, end);
		return slice.indexOf("//") >= 0 || slice.indexOf("/*") >= 0;
	}
}
