package cli.lint;

import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Token.TokenKind;
import haxe.io.Bytes;

/** One redundant `field = field` entry inside an object initializer found by rule `object-init-shorthand`. */
typedef ObjectInitShorthand = {
	final start:Int;
	final removeStart:Int;
	final removeEnd:Int;
	final field:String;
}

/**
 * Opt-in syntax lint rule `object-init-shorthand`: flags redundant `field = field` entries inside object initializers
 * (`LayoutStyle { width = width, height = height }` and `new LayoutStyle { width = width }`), suggesting shorthand
 * `field`, and rewrites `field = field` to `field` under `--fix`.
 *
 * Only inspects verified object initializer blocks `{ ... }` after an UpperCamelCase type name (or `new Type`,
 * optionally with type/constructor arguments), never regular assignment statements, class/struct bodies, or switch
 * bodies.
 */
class ObjectInitShorthandLint {
	public static function find(code:Array<FormatToken>, source:String):Array<ObjectInitShorthand> {
		var bytes = Bytes.ofString(source);
		var found:Array<ObjectInitShorthand> = [];
		for (i in 0...code.length) {
			if (FormatTokenTools.syntaxKind(code[i]) != TokenKind.LeftBrace)
				continue;
			var closeBrace = matchClosing(code, i, TokenKind.LeftBrace, TokenKind.RightBrace);
			if (closeBrace < 0)
				continue;
			if (!isObjectInitializerBrace(code, i, closeBrace))
				continue;
			collectEntries(code, bytes, i + 1, closeBrace, found);
		}
		return found;
	}

	/** Scans top-level comma-separated entries inside an object initializer `{ ... }` for `field = field`. */
	static function collectEntries(code:Array<FormatToken>, bytes:Bytes, start:Int, end:Int,
			found:Array<ObjectInitShorthand>):Void {
		var cursor = start;
		while (cursor < end) {
			if (FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Comma) {
				cursor++;
				continue;
			}
			var entryStart = cursor;
			var entryEnd = findEntryEnd(code, entryStart, end);
			if (entryEnd - entryStart == 3
				&& FormatTokenTools.syntaxKind(code[entryStart]) == TokenKind.Identifier
				&& FormatTokenTools.syntaxKind(code[entryStart + 1]) == TokenKind.Assign
				&& FormatTokenTools.syntaxKind(code[entryStart + 2]) == TokenKind.Identifier
				&& code[entryStart].text == code[entryStart + 2].text) {
				var gap = sliceBytes(bytes, code[entryStart].end, code[entryStart + 2].end);
				if (!hasComment(gap)) {
					found.push({
						start: code[entryStart].start,
						removeStart: code[entryStart].end,
						removeEnd: code[entryStart + 2].end,
						field: code[entryStart].text
					});
				}
			}
			cursor = entryEnd < end ? entryEnd + 1 : end;
		}
	}

	/** Finds the index of the `,` (or `end`) terminating an object initializer entry starting at `start`. */
	static function findEntryEnd(code:Array<FormatToken>, start:Int, end:Int):Int {
		var parens = 0, brackets = 0, braces = 0;
		for (i in start...end) {
			switch FormatTokenTools.syntaxKind(code[i]) {
				case TokenKind.LeftParen:
					parens++;
				case TokenKind.RightParen:
					parens--;
				case TokenKind.LeftBracket:
					brackets++;
				case TokenKind.RightBracket:
					brackets--;
				case TokenKind.LeftBrace:
					braces++;
				case TokenKind.RightBrace:
					braces--;
				case TokenKind.Comma if (parens == 0 && brackets == 0 && braces == 0):
					return i;
				default:
			}
		}
		return end;
	}

	/** Returns true when `code[openBrace...closeBrace]` is an object initializer block `{ ... }`. */
	static function isObjectInitializerBrace(code:Array<FormatToken>, openBrace:Int, closeBrace:Int):Bool {
		if (openBrace <= 0 || closeBrace <= openBrace + 1)
			return false;
		// Verify the block body has no statement/switch keywords or semicolons at top-level depth 0.
		if (!hasObjectInitializerBodyShape(code, openBrace + 1, closeBrace))
			return false;
		var cursor = openBrace - 1;
		// Optional constructor arguments `(...)` before `{`.
		if (FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.RightParen) {
			var openParen = matchOpening(code, cursor, TokenKind.LeftParen, TokenKind.RightParen);
			if (openParen <= 0)
				return false;
			cursor = openParen - 1;
		}
		// Optional type arguments `<...>` before `(` or `{`.
		if (FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Greater) {
			var openAngle = matchOpeningAngle(code, cursor);
			if (openAngle <= 0)
				return false;
			cursor = openAngle - 1;
		}
		// Required UpperCamelCase type name, optionally package-qualified (`pack.Type`).
		if (FormatTokenTools.syntaxKind(code[cursor]) != TokenKind.Identifier)
			return false;
		if (!startsUppercase(code[cursor].text))
			return false;
		var typeStart = cursor;
		while (typeStart >= 2 && FormatTokenTools.syntaxKind(code[typeStart - 1]) == TokenKind.Dot
			&& FormatTokenTools.syntaxKind(code[typeStart - 2]) == TokenKind.Identifier)
			typeStart -= 2;
		// Check the token immediately before `[new] [pack.]Type`.
		var beforeIdx = typeStart - 1;
		var hasNew = beforeIdx >= 0 && FormatTokenTools.syntaxKind(code[beforeIdx]) == TokenKind.New;
		if (hasNew)
			beforeIdx--;
		if (beforeIdx >= 0) {
			var beforeKind = FormatTokenTools.syntaxKind(code[beforeIdx]);
			switch beforeKind {
				case TokenKind.Class | TokenKind.Struct | TokenKind.Interface | TokenKind.Enum | TokenKind.Extends
					| TokenKind.Implements | TokenKind.Typedef | TokenKind.Package | TokenKind.Import
					| TokenKind.Catch:
					return false;
				case TokenKind.Colon:
					// `:Type {` is a function return type followed by a block, unless inside an expression like `case X: Type { ... }`
					// or `{ field: Type { ... } }` or `cond ? a : Type { ... }`.
					if (isReturnTypeColon(code, beforeIdx))
						return false;
				case TokenKind.Identifier:
					if (code[beforeIdx].text == "abstract")
						return false;
				case TokenKind.Switch:
					// `switch Type { case ... }` is a switch body, whereas `switch Type { a = a } { case ... }` has another `{` after.
					if (closeBrace + 1 >= code.length
						|| FormatTokenTools.syntaxKind(code[closeBrace + 1]) != TokenKind.LeftBrace)
						return false;
				default:
			}
		}
		return true;
	}

	/** Checks that `colonIdx` is a function return-type colon `function ...(...): Type {` rather than `case` / ternary / anon field. */
	static function isReturnTypeColon(code:Array<FormatToken>, colonIdx:Int):Bool {
		if (colonIdx <= 0)
			return false;
		if (FormatTokenTools.syntaxKind(code[colonIdx - 1]) != TokenKind.RightParen)
			return false;
		var openParen = matchOpening(code, colonIdx - 1, TokenKind.LeftParen, TokenKind.RightParen);
		if (openParen <= 0)
			return false;
		var cursor = openParen - 1;
		if (FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Greater) {
			var openAngle = matchOpeningAngle(code, cursor);
			if (openAngle <= 0)
				return false;
			cursor = openAngle - 1;
		}
		var k = FormatTokenTools.syntaxKind(code[cursor]);
		if (k == TokenKind.Function)
			return true;
		if ((k == TokenKind.Identifier || k == TokenKind.New) && cursor > 0
			&& FormatTokenTools.syntaxKind(code[cursor - 1]) == TokenKind.Function)
			return true;
		return false;
	}

	/** Ensures the `{ ... }` body contains no top-level semicolons or statement/switch keywords. */
	static function hasObjectInitializerBodyShape(code:Array<FormatToken>, start:Int, end:Int):Bool {
		var parens = 0, brackets = 0, braces = 0;
		for (i in start...end) {
			var k = FormatTokenTools.syntaxKind(code[i]);
			switch k {
				case TokenKind.LeftParen:
					parens++;
				case TokenKind.RightParen:
					parens--;
				case TokenKind.LeftBracket:
					brackets++;
				case TokenKind.RightBracket:
					brackets--;
				case TokenKind.LeftBrace:
					braces++;
				case TokenKind.RightBrace:
					braces--;
				case TokenKind.Semicolon | TokenKind.Case | TokenKind.Default | TokenKind.Var | TokenKind.Final
					| TokenKind.Function | TokenKind.Return | TokenKind.Throw | TokenKind.If | TokenKind.While
					| TokenKind.For | TokenKind.Do | TokenKind.Switch | TokenKind.Try
					if (parens == 0 && brackets == 0 && braces == 0):
					return false;
				default:
			}
		}
		return parens == 0 && brackets == 0 && braces == 0;
	}

	static function startsUppercase(name:String):Bool {
		if (name.length == 0)
			return false;
		var c = name.charCodeAt(0);
		return c != null && c >= "A".code && c <= "Z".code;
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

	static function sliceBytes(bytes:Bytes, start:Int, end:Int):String
		return end > start ? bytes.getString(start, end - start) : "";

	static function hasComment(slice:String):Bool
		return slice.indexOf("//") >= 0 || slice.indexOf("/*") >= 0;
}
