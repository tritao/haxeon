package compiler.service;

import compiler.core.Source.SourceFile;
import compiler.formatter.FormatScanner;
import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Token.TokenKind;

/** A call `values.resize(0)`, which empties the array. */
typedef ResizeToEmptyCall = {
	/** The offset of `resize`, where it is reported. */
	final start:Int;

	/** Its end: `--fix` writes `truncate` over the name (see SourceEdits). */
	final end:Int;
}

/**
 * Finds `.resize(0)`. Since ADR 0030, `truncate(length)` shortens any array and `resize(length)` exists to grow one with its
 * element type's natural default, so an array is emptied one way, `truncate(0)`, whatever its element type. A `resize`
 * whose length is not the literal 0 may grow the array, and is left alone. `IrColumn` has the same `truncate`.
 *
 * It reads the formatter's lossless tokens (FormatScanner), which lex every branch of a conditional and keep `#if` as a token,
 * so a call inside `#if haxeon ... #else ... #end`, inline or not, is found; the compiler's lexer rejects such a file.
 */
class ResizeToEmpty {
	public static function find(path:String, source:String):Array<ResizeToEmptyCall> {
		var tokens = new FormatScanner(new SourceFile(path, source)).scan(),
			code = [for (token in tokens) if (FormatTokenTools.isSyntax(token)) token],
			found:Array<ResizeToEmptyCall> = [];
		for (index in 1...code.length - 3) {
			var name = code[index];
			if (is(code[index - 1], TokenKind.Dot) && is(name, TokenKind.Identifier) && name.text == "resize"
				&& is(code[index + 1], TokenKind.LeftParen) && is(code[index + 2], TokenKind.Integer)
				&& code[index + 2].text == "0" && is(code[index + 3], TokenKind.RightParen))
				found.push({start: name.start, end: name.end});
		}
		return found;
	}

	static function is(token:FormatToken, kind:TokenKind):Bool
		return FormatTokenTools.syntaxKind(token) == kind;
}
