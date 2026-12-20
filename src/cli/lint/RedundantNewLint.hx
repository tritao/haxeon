package cli.lint;

import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Token.TokenKind;
import haxe.io.Bytes;

/** One redundant `new` keyword before a type construction found by rule `redundant-new`. */
typedef RedundantNew = {
	final start:Int;
	final removeStart:Int;
	final removeEnd:Int;
	final typeName:String;
}

/**
 * Opt-in syntax lint rule `redundant-new`: flags `new Type(...)`, `new pack.Type(...)`, `new Type<T>(...)`, and
 * `new Type { ... }` where `new` is redundant in Haxeon, and strips `new ` with `--fix`.
 *
 * Skips constructor declarations (`function new`, `override function new`), comments/strings (dropped by
 * `FormatTokenTools.code`), and `new` inside a `switch` subject before `{` where omitting `new` would make `Type {`
 * ambiguous with the `switch` body.
 */
class RedundantNewLint {
	public static function find(code:Array<FormatToken>, source:String):Array<RedundantNew> {
		var bytes = Bytes.ofString(source);
		var found:Array<RedundantNew> = [];
		for (i in 0...code.length) {
			if (FormatTokenTools.syntaxKind(code[i]) != TokenKind.New)
				continue;
			if (i > 0) {
				var prev = FormatTokenTools.syntaxKind(code[i - 1]);
				if (prev == TokenKind.Function || prev == TokenKind.Dot || prev == TokenKind.QuestionDot)
					continue;
			}
			var typeStart = i + 1;
			if (typeStart >= code.length || FormatTokenTools.syntaxKind(code[typeStart]) != TokenKind.Identifier)
				continue;
			var lastSegment = code[typeStart].text;
			var cursor = typeStart + 1;
			while (cursor + 1 < code.length && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Dot
				&& FormatTokenTools.syntaxKind(code[cursor + 1]) == TokenKind.Identifier) {
				lastSegment = code[cursor + 1].text;
				cursor += 2;
			}
			var typeEnd = cursor - 1;
			if (!startsUppercase(lastSegment))
				continue;
			if (cursor < code.length && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Less) {
				var closeAngle = matchAngles(code, cursor);
				if (closeAngle < 0)
					continue;
				cursor = closeAngle + 1;
			}
			if (cursor >= code.length)
				continue;
			var nextKind = FormatTokenTools.syntaxKind(code[cursor]);
			if (nextKind != TokenKind.LeftParen && nextKind != TokenKind.LeftBrace)
				continue;
			if (inSwitchSubject(code, i)) {
				if (nextKind == TokenKind.LeftBrace)
					continue;
				var closeParen = matchClosing(code, cursor, TokenKind.LeftParen, TokenKind.RightParen);
				if (closeParen >= 0 && closeParen + 1 < code.length
					&& FormatTokenTools.syntaxKind(code[closeParen + 1]) == TokenKind.LeftBrace) {
					var closeBrace = matchClosing(code, closeParen + 1, TokenKind.LeftBrace, TokenKind.RightBrace);
					if (closeBrace >= 0 && closeBrace + 1 < code.length
						&& FormatTokenTools.syntaxKind(code[closeBrace + 1]) == TokenKind.LeftBrace)
						continue;
				}
			}
			var gap = sliceBytes(bytes, code[i].end, code[typeStart].start);
			var removeEnd = hasComment(gap) ? code[i].end : code[typeStart].start;
			found.push({
				start: code[i].start,
				removeStart: code[i].start,
				removeEnd: removeEnd,
				typeName: sliceBytes(bytes, code[typeStart].start, code[typeEnd].end)
			});
		}
		return found;
	}

	static function startsUppercase(name:String):Bool {
		if (name.length == 0)
			return false;
		var c = name.charCodeAt(0);
		return c != null && c >= "A".code && c <= "Z".code;
	}

	static function inSwitchSubject(code:Array<FormatToken>, index:Int):Bool {
		var parens = 0, brackets = 0, braces = 0;
		var i = index - 1;
		while (i >= 0) {
			switch FormatTokenTools.syntaxKind(code[i]) {
				case TokenKind.RightParen:
					parens++;
				case TokenKind.LeftParen:
					if (parens == 0)
						return false;
					parens--;
				case TokenKind.RightBracket:
					brackets++;
				case TokenKind.LeftBracket:
					if (brackets == 0)
						return false;
					brackets--;
				case TokenKind.RightBrace:
					braces++;
				case TokenKind.LeftBrace:
					if (braces == 0)
						return false;
					braces--;
				case TokenKind.Switch if (parens == 0 && brackets == 0 && braces == 0):
					return true;
				case TokenKind.Semicolon | TokenKind.Colon | TokenKind.Comma | TokenKind.Assign | TokenKind.Return
					| TokenKind.Throw | TokenKind.Case | TokenKind.Default | TokenKind.Var | TokenKind.Final
					| TokenKind.Function | TokenKind.Class | TokenKind.Struct | TokenKind.Interface | TokenKind.Enum
					| TokenKind.Typedef | TokenKind.Package | TokenKind.Import
					if (parens == 0 && brackets == 0 && braces == 0):
					return false;
				default:
			}
			i--;
		}
		return false;
	}

	static function matchAngles(code:Array<FormatToken>, open:Int):Int {
		var angles = 0, parens = 0, braces = 0, brackets = 0;
		for (idx in open...code.length) {
			switch FormatTokenTools.syntaxKind(code[idx]) {
				case TokenKind.Less:
					angles++;
				case TokenKind.Greater:
					if (angles == 0)
						return -1;
					angles--;
					if (angles == 0 && parens == 0 && braces == 0 && brackets == 0)
						return idx;
				case TokenKind.LeftParen:
					parens++;
				case TokenKind.RightParen:
					if (parens == 0)
						return -1;
					parens--;
				case TokenKind.LeftBrace:
					braces++;
				case TokenKind.RightBrace:
					if (braces == 0)
						return -1;
					braces--;
				case TokenKind.LeftBracket:
					brackets++;
				case TokenKind.RightBracket:
					if (brackets == 0)
						return -1;
					brackets--;
				case TokenKind.Semicolon:
					return -1;
				default:
			}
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

	static function sliceBytes(bytes:Bytes, start:Int, end:Int):String
		return end > start ? bytes.getString(start, end - start) : "";

	static function hasComment(slice:String):Bool
		return slice.indexOf("//") >= 0 || slice.indexOf("/*") >= 0;
}
