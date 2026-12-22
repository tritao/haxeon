package cli.lint;

import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Token.TokenKind;

/** One `catch (name:Dynamic)` clause found by opt-in rule `catch-exception`. */
typedef CatchDynamic = {
	final start:Int;
	final binding:String;
	final replaceStart:Int;
	final replaceEnd:Int;
	final replacement:String;
}

/**
 * Opt-in syntax lint rule `catch-exception`: detects `catch (name:Dynamic)` (including `catch (_:Dynamic)`) and
 * rewrites the caught type to `Exception` (or `std.Exception` when the file shadows `Exception`) under `--fix`.
 *
 * Skips any `catch (name:Dynamic)` whose enclosing `try` already has a sibling `catch` for `Exception` (including
 * `std.Exception`, `haxe.Exception`, or bare `catch (name)`) so `--fix` never introduces duplicate catch arms.
 */
class CatchExceptionLint {
	public static function find(code:Array<FormatToken>):Array<CatchDynamic> {
		var replacement = shadowsException(code) ? "std.Exception" : "Exception";
		var found:Array<CatchDynamic> = [];
		var i = 0;
		while (i + 5 < code.length) {
			if (FormatTokenTools.syntaxKind(code[i]) != TokenKind.Catch) {
				i++;
				continue;
			}
			if (i > 0) {
				var prev = FormatTokenTools.syntaxKind(code[i - 1]);
				if (prev == TokenKind.Dot || prev == TokenKind.QuestionDot) {
					i++;
					continue;
				}
			}
			if (FormatTokenTools.syntaxKind(code[i + 1]) == TokenKind.LeftParen
				&& FormatTokenTools.syntaxKind(code[i + 2]) == TokenKind.Identifier
				&& FormatTokenTools.syntaxKind(code[i + 3]) == TokenKind.Colon
				&& FormatTokenTools.syntaxKind(code[i + 4]) == TokenKind.Identifier
				&& code[i + 4].text == "Dynamic"
				&& FormatTokenTools.syntaxKind(code[i + 5]) == TokenKind.RightParen) {
				if (!hasSiblingExceptionCatch(code, i)) {
					found.push({
						start: code[i].start,
						binding: code[i + 2].text,
						replaceStart: code[i + 4].start,
						replaceEnd: code[i + 4].end,
						replacement: replacement
					});
				}
				i += 6;
				continue;
			}
			i++;
		}
		return found;
	}

	/**
	 * Whether the file declares its own type named `Exception` or imports a non-standard `*.Exception` (or alias
	 * `as Exception`), in which case the fix qualifies the prelude type as `std.Exception`.
	 */
	public static function shadowsException(code:Array<FormatToken>):Bool {
		var i = 0;
		while (i < code.length) {
			var kind = FormatTokenTools.syntaxKind(code[i]);
			switch kind {
				case TokenKind.Class | TokenKind.Struct | TokenKind.Interface | TokenKind.Enum | TokenKind.Typedef:
					if (i + 1 < code.length && FormatTokenTools.syntaxKind(code[i + 1]) == TokenKind.Identifier
						&& code[i + 1].text == "Exception")
						return true;
				case TokenKind.Identifier if (code[i].text == "abstract"):
					if (i + 1 < code.length && FormatTokenTools.syntaxKind(code[i + 1]) == TokenKind.Identifier
						&& code[i + 1].text == "Exception")
						return true;
				case TokenKind.Import:
					var cursor = i + 1,
						segments:Array<String> = [],
						alias:Null<String> = null;
					while (cursor < code.length) {
						var k = FormatTokenTools.syntaxKind(code[cursor]);
						if (k == TokenKind.Semicolon)
							break;
						if (k == TokenKind.Identifier && (code[cursor].text == "as" || code[cursor].text == "in")) {
							if (cursor + 1 < code.length
								&& FormatTokenTools.syntaxKind(code[cursor + 1]) == TokenKind.Identifier)
								alias = code[cursor + 1].text;
							cursor += 2;
							continue;
						}
						if (k == TokenKind.Identifier)
							segments.push(code[cursor].text);
						cursor++;
					}
					var full = segments.join(".");
					if (alias == "Exception" && full != "std.Exception" && full != "haxe.Exception")
						return true;
					if (alias == null && segments.length > 0 && segments[segments.length - 1] == "Exception"
						&& full != "std.Exception" && full != "haxe.Exception")
						return true;
					i = cursor;
				default:
			}
			i++;
		}
		return false;
	}

	/**
	 * Whether another `catch` arm on the same `try` statement already catches `Exception` (explicitly or as a bare
	 * `catch (e)`).
	 */
	public static function hasSiblingExceptionCatch(code:Array<FormatToken>, catchIdx:Int,
			?closeParenIdx:Int):Bool {
		// Walk backward over preceding sibling `catch (...) { ... }` arms.
		var cursor = catchIdx - 1;
		while (cursor >= 0 && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.RightBrace) {
			var openBrace = matchOpeningBrace(code, cursor);
			if (openBrace <= 0)
				break;
			var beforeBrace = openBrace - 1;
			if (FormatTokenTools.syntaxKind(code[beforeBrace]) != TokenKind.RightParen)
				break;
			var openParen = matchOpeningParen(code, beforeBrace);
			if (openParen <= 0 || FormatTokenTools.syntaxKind(code[openParen - 1]) != TokenKind.Catch)
				break;
			var prevCatch = openParen - 1;
			if (isExceptionCatchHeader(code, openParen, beforeBrace))
				return true;
			cursor = prevCatch - 1;
		}
		// Walk forward over following sibling `catch (...) { ... }` arms.
		var closeParen = closeParenIdx ?? (catchIdx + 5);
		var next = closeParen + 1;
		if (next < code.length && FormatTokenTools.syntaxKind(code[next]) == TokenKind.LeftBrace) {
			var bodyClose = matchClosingBrace(code, next);
			if (bodyClose >= 0) {
				var scan = bodyClose + 1;
				while (scan + 2 < code.length && FormatTokenTools.syntaxKind(code[scan]) == TokenKind.Catch
					&& FormatTokenTools.syntaxKind(code[scan + 1]) == TokenKind.LeftParen) {
					var headerClose = matchClosingParen(code, scan + 1);
					if (headerClose < 0)
						break;
					if (isExceptionCatchHeader(code, scan + 1, headerClose))
						return true;
					var afterHeader = headerClose + 1;
					if (afterHeader < code.length
						&& FormatTokenTools.syntaxKind(code[afterHeader]) == TokenKind.LeftBrace) {
						var nextClose = matchClosingBrace(code, afterHeader);
						if (nextClose < 0)
							break;
						scan = nextClose + 1;
					} else
						break;
				}
			}
		}
		return false;
	}

	/** Checks whether `( ... )` of a `catch` header is bare `(name)` or typed as `Exception` / `std.Exception` / `haxe.Exception`. */
	static function isExceptionCatchHeader(code:Array<FormatToken>, openParen:Int, closeParen:Int):Bool {
		var count = closeParen - openParen - 1;
		if (count == 1 && FormatTokenTools.syntaxKind(code[openParen + 1]) == TokenKind.Identifier)
			return true; // Bare `catch (e)` catches Exception in Haxe 4.2+ / Haxeon.
		if (count < 3 || FormatTokenTools.syntaxKind(code[openParen + 1]) != TokenKind.Identifier
			|| FormatTokenTools.syntaxKind(code[openParen + 2]) != TokenKind.Colon)
			return false;
		var parts:Array<String> = [];
		var idx = openParen + 3;
		while (idx < closeParen) {
			var k = FormatTokenTools.syntaxKind(code[idx]);
			if (k == TokenKind.Identifier)
				parts.push(code[idx].text);
			else if (k != TokenKind.Dot)
				return false;
			idx++;
		}
		var typeName = parts.join(".");
		return typeName == "Exception" || typeName == "std.Exception" || typeName == "haxe.Exception";
	}

	static function matchOpeningBrace(code:Array<FormatToken>, closeIdx:Int):Int
		return matchOpening(code, closeIdx, TokenKind.LeftBrace, TokenKind.RightBrace);

	static function matchOpeningParen(code:Array<FormatToken>, closeIdx:Int):Int
		return matchOpening(code, closeIdx, TokenKind.LeftParen, TokenKind.RightParen);

	static function matchClosingBrace(code:Array<FormatToken>, openIdx:Int):Int
		return matchClosing(code, openIdx, TokenKind.LeftBrace, TokenKind.RightBrace);

	static function matchClosingParen(code:Array<FormatToken>, openIdx:Int):Int
		return matchClosing(code, openIdx, TokenKind.LeftParen, TokenKind.RightParen);

	public static function matchOpening(code:Array<FormatToken>, closeIdx:Int, openKind:TokenKind,
			closeKind:TokenKind):Int {
		var depth = 0, i = closeIdx;
		while (i >= 0) {
			var k = FormatTokenTools.syntaxKind(code[i]);
			if (k == closeKind)
				depth++;
			else if (k == openKind) {
				depth--;
				if (depth == 0)
					return i;
			}
			i--;
		}
		return -1;
	}

	public static function matchClosing(code:Array<FormatToken>, openIdx:Int, openKind:TokenKind,
			closeKind:TokenKind):Int {
		var depth = 0;
		for (i in openIdx...code.length) {
			var k = FormatTokenTools.syntaxKind(code[i]);
			if (k == openKind)
				depth++;
			else if (k == closeKind) {
				depth--;
				if (depth == 0)
					return i;
			}
		}
		return -1;
	}
}
