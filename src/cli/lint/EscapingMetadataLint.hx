package cli.lint;

import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Token.TokenKind;

/** One `@:escaping` parameter metadata found by rule `escaping-metadata`. */
typedef EscapingMetadata = {
	final start:Int;
	final replaceStart:Int;
	final replaceEnd:Int;
	final replacement:String;
	final paramName:String;
}

/**
 * Opt-in syntax lint rule `escaping-metadata`: flags `@:escaping` before function and lambda parameters
 * (`@:escaping handler:Void->Void`, `@:escaping ?cb:Int->Void`) and replaces it with the first-class `escaping`
 * parameter modifier under `--fix`.
 */
class EscapingMetadataLint {
	public static function find(code:Array<FormatToken>):Array<EscapingMetadata> {
		var found:Array<EscapingMetadata> = [];
		var i = 0;
		while (i + 2 < code.length) {
			if (FormatTokenTools.syntaxKind(code[i]) == TokenKind.At
				&& FormatTokenTools.syntaxKind(code[i + 1]) == TokenKind.Colon
				&& FormatTokenTools.syntaxKind(code[i + 2]) == TokenKind.Identifier
				&& code[i + 2].text == "escaping") {
				// Skip `@:escaping(...)` with arguments.
				if (i + 3 < code.length && FormatTokenTools.syntaxKind(code[i + 3]) == TokenKind.LeftParen) {
					i += 3;
					continue;
				}
				if (isParameterPosition(code, i)) {
					var paramName = findParamName(code, i + 3);
					if (paramName != null) {
						var needsSpace = i + 3 < code.length && code[i + 2].end == code[i + 3].start;
						found.push({
							start: code[i].start,
							replaceStart: code[i].start,
							replaceEnd: code[i + 2].end,
							replacement: needsSpace ? "escaping " : "escaping",
							paramName: paramName
						});
						i += 3;
						continue;
					}
				}
			}
			i++;
		}
		return found;
	}

	/** Checks that token `metaStart` (`@`) sits at the start of a parameter inside a function or lambda parameter list. */
	static function isParameterPosition(code:Array<FormatToken>, metaStart:Int):Bool {
		if (metaStart <= 0)
			return false;
		// Walk backwards past any preceding metadata on the same parameter.
		var before = skipPrecedingMetadata(code, metaStart - 1);
		if (before < 0)
			return false;
		var prevKind = FormatTokenTools.syntaxKind(code[before]);
		if (prevKind != TokenKind.LeftParen && prevKind != TokenKind.Comma)
			return false;
		// Find the enclosing `(` of this parameter list.
		var openParen = findEnclosingLeftParen(code, metaStart);
		if (openParen < 0)
			return false;
		var closeParen = matchClosing(code, openParen, TokenKind.LeftParen, TokenKind.RightParen);
		if (closeParen < 0)
			return false;
		// Arrow lambda or function type: `(...) -> ...`
		if (closeParen + 1 < code.length && FormatTokenTools.syntaxKind(code[closeParen + 1]) == TokenKind.Arrow)
			return true;
		// Function declaration / expression: `function [name][<...>](...)`
		if (openParen > 0) {
			var cursor = openParen - 1;
			// Optional type parameters `<...>` before `(`
			if (FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Greater) {
				var openAngle = matchOpeningAngle(code, cursor);
				if (openAngle < 0)
					return false;
				cursor = openAngle - 1;
				if (cursor < 0)
					return false;
			}
			var k = FormatTokenTools.syntaxKind(code[cursor]);
			if (k == TokenKind.Function)
				return true;
			if ((k == TokenKind.Identifier || k == TokenKind.New) && cursor > 0
				&& FormatTokenTools.syntaxKind(code[cursor - 1]) == TokenKind.Function)
				return true;
		}
		return false;
	}

	/** Walks backward over any metadata items (`@name`, `@:name`, `@:name(...)`) immediately preceding a parameter. */
	static function skipPrecedingMetadata(code:Array<FormatToken>, index:Int):Int {
		var cursor = index;
		while (cursor >= 0) {
			var k = FormatTokenTools.syntaxKind(code[cursor]);
			if (k == TokenKind.RightParen) {
				var open = matchOpening(code, cursor, TokenKind.LeftParen, TokenKind.RightParen);
				if (open <= 0)
					return cursor;
				var afterMetaName = skipMetadataHeadBackward(code, open - 1);
				if (afterMetaName < open - 1) {
					cursor = afterMetaName;
					continue;
				}
				return cursor;
			}
			var afterMeta = skipMetadataHeadBackward(code, cursor);
			if (afterMeta < cursor) {
				cursor = afterMeta;
				continue;
			}
			break;
		}
		return cursor;
	}

	/** If `index` ends `@[:]ident[.ident]*`, returns the index before `@`; otherwise returns `index`. */
	static function skipMetadataHeadBackward(code:Array<FormatToken>, index:Int):Int {
		var cursor = index;
		if (cursor < 0 || FormatTokenTools.syntaxKind(code[cursor]) != TokenKind.Identifier)
			return index;
		cursor--;
		while (cursor >= 1 && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Dot
			&& FormatTokenTools.syntaxKind(code[cursor - 1]) == TokenKind.Identifier)
			cursor -= 2;
		if (cursor >= 0 && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Colon)
			cursor--;
		if (cursor >= 0 && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.At)
			return cursor - 1;
		return index;
	}

	/** Reads the parameter name following `@:escaping` (skipping optional further metadata and `?`). */
	static function findParamName(code:Array<FormatToken>, start:Int):Null<String> {
		var cursor = start;
		while (cursor < code.length) {
			var k = FormatTokenTools.syntaxKind(code[cursor]);
			if (k == TokenKind.At) {
				cursor++;
				if (cursor < code.length && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Colon)
					cursor++;
				if (cursor < code.length && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Identifier) {
					cursor++;
					while (cursor + 1 < code.length && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Dot
						&& FormatTokenTools.syntaxKind(code[cursor + 1]) == TokenKind.Identifier)
						cursor += 2;
				}
				if (cursor < code.length && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.LeftParen) {
					var close = matchClosing(code, cursor, TokenKind.LeftParen, TokenKind.RightParen);
					if (close < 0)
						return null;
					cursor = close + 1;
				}
				continue;
			}
			if (k == TokenKind.Question) {
				cursor++;
				continue;
			}
			if (k == TokenKind.Identifier) {
				// Confirm the token after the parameter name is `:`, `=`, `,`, or `)`.
				if (cursor + 1 < code.length) {
					var after = FormatTokenTools.syntaxKind(code[cursor + 1]);
					if (after == TokenKind.Colon || after == TokenKind.Assign || after == TokenKind.Comma
						|| after == TokenKind.RightParen)
						return code[cursor].text;
				}
				return null;
			}
			return null;
		}
		return null;
	}

	static function findEnclosingLeftParen(code:Array<FormatToken>, index:Int):Int {
		var parens = 0, brackets = 0, braces = 0;
		var i = index - 1;
		while (i >= 0) {
			switch FormatTokenTools.syntaxKind(code[i]) {
				case TokenKind.RightParen:
					parens++;
				case TokenKind.LeftParen:
					if (parens == 0 && brackets == 0 && braces == 0)
						return i;
					if (parens == 0)
						return -1;
					parens--;
				case TokenKind.RightBracket:
					brackets++;
				case TokenKind.LeftBracket:
					if (brackets == 0)
						return -1;
					brackets--;
				case TokenKind.RightBrace:
					braces++;
				case TokenKind.LeftBrace:
					if (braces == 0)
						return -1;
					braces--;
				default:
			}
			i--;
		}
		return -1;
	}

	static function matchClosing(code:Array<FormatToken>, open:Int, openKind:TokenKind, closeKind:TokenKind):Int {
		var depth = 0;
		for (idx in open...code.length) {
			var k = FormatTokenTools.syntaxKind(code[idx]);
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

	static function matchOpening(code:Array<FormatToken>, close:Int, openKind:TokenKind, closeKind:TokenKind):Int {
		var depth = 0;
		var idx = close;
		while (idx >= 0) {
			var k = FormatTokenTools.syntaxKind(code[idx]);
			if (k == closeKind)
				depth++;
			else if (k == openKind) {
				depth--;
				if (depth == 0)
					return idx;
			}
			idx--;
		}
		return -1;
	}

	static function matchOpeningAngle(code:Array<FormatToken>, close:Int):Int {
		var angles = 0, parens = 0, braces = 0, brackets = 0;
		var idx = close;
		while (idx >= 0) {
			switch FormatTokenTools.syntaxKind(code[idx]) {
				case TokenKind.Greater:
					angles++;
				case TokenKind.Less:
					if (angles == 0)
						return -1;
					angles--;
					if (angles == 0 && parens == 0 && braces == 0 && brackets == 0)
						return idx;
				case TokenKind.RightParen:
					parens++;
				case TokenKind.LeftParen:
					if (parens == 0)
						return -1;
					parens--;
				case TokenKind.RightBrace:
					braces++;
				case TokenKind.LeftBrace:
					if (braces == 0)
						return -1;
					braces--;
				case TokenKind.RightBracket:
					brackets++;
				case TokenKind.LeftBracket:
					if (brackets == 0)
						return -1;
					brackets--;
				case TokenKind.Semicolon:
					return -1;
				default:
			}
			idx--;
		}
		return -1;
	}
}
