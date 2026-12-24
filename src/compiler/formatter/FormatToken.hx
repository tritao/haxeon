package compiler.formatter;

import compiler.syntax.Token.TokenKind;

/** Token kinds used by the formatter's lossless source representation. */
enum FormatTokenKind {
	Syntax(kind:TokenKind);
	Whitespace;
	Newline;
	LineComment;
	BlockComment;
	DocComment;
	Directive;
	FormatterOff;
}

/** A formatter token whose span is measured in UTF-8 source bytes. */
typedef FormatToken = {
	final kind:FormatTokenKind;
	final text:String;
	final start:Int;
	final end:Int;
}

class FormatTokenTools {
	/** The index of the nearest code token before `index`, or -1: comments, whitespace and line breaks are skipped. */
	public static function previousSyntax(tokens:Array<FormatToken>, index:Int):Int {
		var previous = index - 1;
		while (previous >= 0 && !isSyntax(tokens[previous]))
			previous--;
		return previous;
	}

	/** The index of the nearest code token after `index`, or -1. */
	public static function nextSyntax(tokens:Array<FormatToken>, index:Int):Int {
		var next = index + 1;
		while (next < tokens.length && !isSyntax(tokens[next]))
			next++;
		return next < tokens.length ? next : -1;
	}

	/**
	 * A file's code tokens: comments, whitespace, line breaks and directives dropped. Every branch of a conditional is lexed,
	 * so a syntax rule reading these sees code in an inactive branch and in a file the compiler's lexer rejects for its `#if`.
	 */
	public static function code(path:String, source:String):Array<FormatToken>
		return [
			for (token in new FormatScanner(new compiler.core.Source.SourceFile(path, source)).scan())
				if (isSyntax(token)) token
		];

	/**
	 * Whether only whitespace separates the code tokens from index `first` to `last` (`code` of the text in `bytes`): no comment,
	 * directive or `@formatter:off` region, which an edit that moves the tokens would lose or misplace.
	 */
	public static function areAdjacent(code:Array<FormatToken>, first:Int, last:Int, bytes:haxe.io.Bytes):Bool {
		for (index in first...last)
			for (offset in code[index].end...code[index + 1].start)
				switch bytes.get(offset) {
					case " ".code | "\t".code | "\r".code | "\n".code:
					default: return false;
				}
		return true;
	}

	public static function isSyntax(token:FormatToken):Bool
		return switch token.kind {
			case Syntax(_): true;
			default: false;
		};

	/** The kind of a code token, one `code` returns. */
	public static function codeKind(token:FormatToken):TokenKind
		return switch token.kind {
			case Syntax(kind): kind;
			default: throw new compiler.core.InternalError('"${token.text}" is not a code token');
		};

	public static function syntaxKind(token:FormatToken):Null<TokenKind>
		return switch token.kind {
			case Syntax(kind): kind;
			default: null;
		};

	public static function hasNewline(token:FormatToken):Bool
		return token.kind.match(Newline) || token.text.indexOf("\n") >= 0 || token.text.indexOf("\r") >= 0;
}
