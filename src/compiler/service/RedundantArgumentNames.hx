package compiler.service;

import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Token.TokenKind;

/** A named argument that passes the variable of its own name, `enabled: enabled`, which `enabled:` says. */
typedef RedundantArgumentName = {
	final name:String;

	/** The offset of the argument's name, where it is reported. */
	final start:Int;

	/** What to remove for the short form, from the end of the colon to the end of the repeated name (see SourceEdits). */
	final removeStart:Int;

	final removeEnd:Int;
}

/**
 * Finds call arguments written `name: name`. The short form `name:` passes the same variable (NAMED_ARGUMENTS.md), so a name
 * the call repeats says nothing a reader needs. Only an argument that is that and nothing more counts: `name: name.field` or
 * `name: name + 1` passes something else. Parentheses are tracked, so an object literal's `{name: name}` is not an argument.
 */
@:nullSafety(Strict)
class RedundantArgumentNames {
	/** `code` is a file's code tokens, every branch of its conditionals included (`FormatTokenTools.code`). */
	public static function find(code:Array<FormatToken>):Array<RedundantArgumentName> {
		var found:Array<RedundantArgumentName> = [], open:Array<TokenKind> = [];
		for (index in 0...code.length) {
			var kind = kindAt(code, index);
			switch kind {
				case TokenKind.LeftParen | TokenKind.LeftBrace | TokenKind.LeftBracket:
					open.push(kind);
				case TokenKind.RightParen | TokenKind.RightBrace | TokenKind.RightBracket:
					open.pop();
				case TokenKind.Identifier if (open.length > 0 && open[open.length - 1] == TokenKind.LeftParen
					&& index > 0 && index + 3 < code.length):
					var before = kindAt(code, index - 1), after = kindAt(code, index + 3);
					if ((before == TokenKind.LeftParen || before == TokenKind.Comma)
						&& kindAt(code, index + 1) == TokenKind.Colon
						&& kindAt(code, index + 2) == TokenKind.Identifier
						&& (after == TokenKind.Comma || after == TokenKind.RightParen)) {
						var name = code[index].text;
						if (code[index + 2].text == name)
							found.push({
								name: name,
								start: code[index].start,
								removeStart: code[index + 1].end,
								removeEnd: code[index + 2].end
							});
					}
				default:
			}
		}
		return found;
	}

	static inline function kindAt(code:Array<FormatToken>, index:Int):TokenKind
		return FormatTokenTools.codeKind(code[index]);
}
