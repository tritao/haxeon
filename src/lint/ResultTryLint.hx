package lint;

import compiler.core.Source.SourceFile;
import compiler.formatter.FormatScanner;
import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Token.TokenKind;
import std.bytes.Bytes;

/** One boilerplate `Result` propagation `switch` expression found by rule `result-try`. */
typedef ResultTrySwitch = {
	final start:Int;
	final replaceStart:Int;
	final replaceEnd:Int;
	final replacement:String;
	final subject:String;
}

private typedef SwitchArm = {
	final isDefault:Bool;
	final patternStart:Int;
	final patternEnd:Int; // exclusive (the Colon index)
	final colonIdx:Int;
	final bodyStart:Int;
	final bodyEnd:Int; // exclusive
}

/**
 * Opt-in syntax lint rule `result-try`: detects boilerplate `Result` propagation `switch` expressions of the form
 * `switch expr { case Ok(v): v; case Err(e): return Err(e); }` (in either arm order, with optional `(...)` around the
 * subject and optional `{ ... }` around either arm body) and rewrites them to `<expr>?` (or `(<expr>)?` when `<expr>`
 * has lower precedence than postfix `?`, such as binary or ternary expressions) under `--fix`. A switch that ends a statement
 * without a `;` gets one, and `switch ... {}.field` becomes `(<expr>?).field`, since `?.` is another operator.
 *
 * Skips non-trivial arms (`Err(wrap(e))`, extra statements, transformed `Ok` values), guarded arms (`if (...)`),
 * `default:` arms, comments inside the switch, and switches containing `#if` directives.
 */
class ResultTryLint {
	public static function find(path:String, source:String, code:Array<FormatToken>,
			?allTokens:Array<FormatToken>):Array<ResultTrySwitch> {
		var bytes = Bytes.ofString(source);
		var tokens = allTokens != null ? allTokens : new FormatScanner(new SourceFile(path, source)).scan();
		var found:Array<ResultTrySwitch> = [];
		var i = 0;
		while (i < code.length) {
			if (FormatTokenTools.syntaxKind(code[i]) != TokenKind.Switch) {
				i++;
				continue;
			}
			var bodyOpen = findSwitchBodyOpen(code, i + 1);
			if (bodyOpen < 0 || bodyOpen == i + 1) {
				i++;
				continue;
			}
			var bodyClose = matchClosing(code, bodyOpen, TokenKind.LeftBrace, TokenKind.RightBrace);
			if (bodyClose < 0) {
				i++;
				continue;
			}
			if (hasCommentOrDirectiveInRange(tokens, code[i].start, code[bodyClose].end)) {
				i++;
				continue;
			}
			var arms = parseArms(code, bodyOpen + 1, bodyClose);
			if (arms == null || arms.length != 2) {
				i++;
				continue;
			}
			if (!matchesResultPropagationArms(code, arms[0], arms[1])
				&& !matchesResultPropagationArms(code, arms[1], arms[0])) {
				i++;
				continue;
			}
			// Extract subject, unwrapping any outer `(...)` that encloses the entire subject expression.
			var subjStart = i + 1;
			var subjEnd = bodyOpen - 1;
			while (subjEnd > subjStart + 1 && FormatTokenTools.syntaxKind(code[subjStart]) == TokenKind.LeftParen
				&& matchClosing(code, subjStart, TokenKind.LeftParen, TokenKind.RightParen) == subjEnd) {
				subjStart++;
				subjEnd--;
			}
			if (subjEnd < subjStart) {
				i++;
				continue;
			}
			var subjectText = sliceBytes(bytes, code[subjStart].start, code[subjEnd].end);
			var propagated = needsParens(code, subjStart, subjEnd) ? '($subjectText)?' : '$subjectText?';
			var replacement = placed(code, i, bodyClose, propagated);
			if (replacement == null) {
				i++;
				continue;
			}
			found.push({
				start: code[i].start,
				replaceStart: code[i].start,
				replaceEnd: code[bodyClose].end,
				replacement: replacement,
				subject: subjectText
			});
			i = bodyClose + 1;
		}
		return found;
	}

	/**
	 * `propagated` as it is written in place of the switch at `open`, whose body closes at `close`: a statement needs the `;` a
	 * switch does without, and an operator after it must not read its `?` as part of itself or as a ternary's. Null where the
	 * tokens around it do not say whether the next one continues the expression.
	 */
	static function placed(code:Array<FormatToken>, open:Int, close:Int, propagated:String):Null<String> {
		if (close + 1 >= code.length)
			return propagated;
		var before = open == 0 ? null : FormatTokenTools.syntaxKind(code[open - 1]),
			startsStatement = before == TokenKind.Semicolon || before == TokenKind.LeftBrace
				|| before == TokenKind.RightBrace,
			next = code[close + 1];
		switch FormatTokenTools.syntaxKind(next) {
			case TokenKind.Semicolon | TokenKind.Comma | TokenKind.RightParen | TokenKind.RightBracket
				| TokenKind.Colon | TokenKind.Catch:
				return propagated;
			case TokenKind.Else:
				return endsStatementCondition(code, open - 1) ? '$propagated;' : propagated;
			case TokenKind.RightBrace:
				return startsStatement ? '$propagated;' : propagated;
			case TokenKind.Dot | TokenKind.QuestionDot | TokenKind.Question | TokenKind.NullCoalesce
				| TokenKind.Plus | TokenKind.Star | TokenKind.Slash | TokenKind.Percent | TokenKind.EqualEqual
				| TokenKind.NotEqual | TokenKind.Less | TokenKind.Greater | TokenKind.LessEqual
				| TokenKind.GreaterEqual | TokenKind.AndAnd | TokenKind.OrOr | TokenKind.Ampersand | TokenKind.Pipe
				| TokenKind.Caret | TokenKind.DotDotEquals:
				return '($propagated)';
			case TokenKind.Minus | TokenKind.LeftParen | TokenKind.LeftBracket | TokenKind.Increment
				| TokenKind.Decrement:
				// After a statement these start the next one; after an operand, `-` subtracts.
				if (startsStatement)
					return '$propagated;';
				return before == TokenKind.Assign && FormatTokenTools.syntaxKind(next) == TokenKind.Minus
					? '($propagated)' : null;
			case TokenKind.Identifier if (next.text == "is" || next.text == "as" || next.text == "with"):
				return '($propagated)';
			default:
				return '$propagated;';
		}
	}

	/** Whether `close` ends the condition of an `if` that starts a statement, whose branch then ends in a `;` before `else`. */
	static function endsStatementCondition(code:Array<FormatToken>, close:Int):Bool {
		if (close < 0 || FormatTokenTools.syntaxKind(code[close]) != TokenKind.RightParen)
			return false;
		var depth = 0, index = close;
		while (index > 1) {
			var kind = FormatTokenTools.syntaxKind(code[index]);
			if (kind == TokenKind.RightParen)
				depth++;
			else if (kind == TokenKind.LeftParen && --depth == 0) {
				var before = FormatTokenTools.syntaxKind(code[index - 2]);
				return FormatTokenTools.syntaxKind(code[index - 1]) == TokenKind.If
					&& (before == TokenKind.Semicolon || before == TokenKind.LeftBrace
					|| before == TokenKind.RightBrace);
			}
			index--;
		}
		return false;
	}

	/** Checks that `okArm` is `case [Result.]Ok(v): v;` and `errArm` is `case [Result.]Err(e): return [Result.]Err(e);`. */
	static function matchesResultPropagationArms(code:Array<FormatToken>, okArm:SwitchArm, errArm:SwitchArm):Bool {
		if (okArm.isDefault || errArm.isDefault)
			return false;
		var okVar = extractResultPatternVar(code, okArm.patternStart, okArm.patternEnd, "Ok");
		if (okVar == null)
			return false;
		var errVar = extractResultPatternVar(code, errArm.patternStart, errArm.patternEnd, "Err");
		if (errVar == null)
			return false;
		return isOkIdentityBody(code, okArm.bodyStart, okArm.bodyEnd, okVar)
			&& isErrPropagateBody(code, errArm.bodyStart, errArm.bodyEnd, errVar);
	}

	/**
	 * Matches `[Result.]<ctor>(<ident>)` with no guard, no or-pattern, no extractor, and a simple lowercase variable binding.
	 * Returns the bound identifier name, or `null` if the pattern does not match.
	 */
	static function extractResultPatternVar(code:Array<FormatToken>, start:Int, end:Int, ctor:String):Null<String> {
		var cursor = start;
		if (cursor + 2 < end && isIdent(code[cursor], "Result")
			&& FormatTokenTools.syntaxKind(code[cursor + 1]) == TokenKind.Dot) {
			cursor += 2;
		}
		// Remaining tokens must be exactly `<ctor> ( <var> )`.
		if (end - cursor != 4)
			return null;
		if (!isIdent(code[cursor], ctor))
			return null;
		if (FormatTokenTools.syntaxKind(code[cursor + 1]) != TokenKind.LeftParen)
			return null;
		if (FormatTokenTools.syntaxKind(code[cursor + 2]) != TokenKind.Identifier)
			return null;
		if (FormatTokenTools.syntaxKind(code[cursor + 3]) != TokenKind.RightParen)
			return null;
		var name = code[cursor + 2].text;
		if (name == "_" || startsUppercase(name))
			return null;
		return name;
	}

	/** Matches `v`, `v;`, `{ v }`, or `{ v; }`. */
	static function isOkIdentityBody(code:Array<FormatToken>, start:Int, end:Int, okVar:String):Bool {
		var inner = unwrapArmBody(code, start, end);
		return inner.end - inner.start == 1 && isIdent(code[inner.start], okVar);
	}

	/** Matches `return [Result.]Err(e)` (with optional `{ ... }` and optional trailing `;`). */
	static function isErrPropagateBody(code:Array<FormatToken>, start:Int, end:Int, errVar:String):Bool {
		var inner = unwrapArmBody(code, start, end);
		var cursor = inner.start;
		var limit = inner.end;
		if (cursor >= limit || FormatTokenTools.syntaxKind(code[cursor]) != TokenKind.Return)
			return false;
		cursor++;
		if (cursor + 2 < limit && isIdent(code[cursor], "Result")
			&& FormatTokenTools.syntaxKind(code[cursor + 1]) == TokenKind.Dot) {
			cursor += 2;
		}
		if (limit - cursor != 4)
			return false;
		return isIdent(code[cursor], "Err") && FormatTokenTools.syntaxKind(code[cursor + 1]) == TokenKind.LeftParen
			&& isIdent(code[cursor + 2], errVar)
			&& FormatTokenTools.syntaxKind(code[cursor + 3]) == TokenKind.RightParen;
	}

	/** Strips a single optional trailing `;`, a single optional `{ ... }` block, and a single optional trailing `;` inside it. */
	static function unwrapArmBody(code:Array<FormatToken>, start:Int, end:Int):{start:Int, end:Int} {
		var s = start;
		var e = end;
		if (e > s && FormatTokenTools.syntaxKind(code[e - 1]) == TokenKind.Semicolon)
			e--;
		if (e - s >= 2 && FormatTokenTools.syntaxKind(code[s]) == TokenKind.LeftBrace
			&& matchClosing(code, s, TokenKind.LeftBrace, TokenKind.RightBrace) == e - 1) {
			s++;
			e--;
			if (e > s && FormatTokenTools.syntaxKind(code[e - 1]) == TokenKind.Semicolon)
				e--;
		}
		return {start: s, end: e};
	}

	/**
	 * Returns true if `<expr>?` requires parentheses around `<expr>` to preserve precedence (binary, ternary,
	 * assignment, prefix unary, control-flow, lambda, or trailing `?` expressions).
	 */
	public static function needsParens(code:Array<FormatToken>, start:Int, end:Int):Bool {
		if (start > end)
			return false;
		// Leading prefix unary or keyword expressions have lower precedence than postfix `?`.
		switch FormatTokenTools.syntaxKind(code[start]) {
			case TokenKind.Not | TokenKind.BitNot | TokenKind.Minus | TokenKind.Plus | TokenKind.Increment
				| TokenKind.Decrement | TokenKind.Try | TokenKind.New | TokenKind.If | TokenKind.Switch
				| TokenKind.Throw | TokenKind.Return:
				return true;
			default:
		}
		// Prefix words apply to what `?` gives: `await f()?` awaits `f()?`. `cast(x, T)` is a call.
		if (start < end && FormatTokenTools.syntaxKind(code[start]) == TokenKind.At)
			return true;
		if (start < end && FormatTokenTools.syntaxKind(code[start]) == TokenKind.Identifier)
			switch code[start].text {
				case "await" | "cast" | "untyped":
					switch FormatTokenTools.syntaxKind(code[start + 1]) {
						case TokenKind.Dot | TokenKind.QuestionDot | TokenKind.LeftBracket:
						case TokenKind.LeftParen if (code[start].text == "cast" && isCheckedCast(code, start + 1, end)):
						default:
							return true;
					}
				default:
			}
		// Avoid emitting `??` if the subject already ends with `?`.
		if (FormatTokenTools.syntaxKind(code[end]) == TokenKind.Question)
			return true;
		var parens = 0, brackets = 0, braces = 0;
		var idx = start;
		while (idx <= end) {
			var kind = FormatTokenTools.syntaxKind(code[idx]);
			switch kind {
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
				default:
					if (parens == 0 && brackets == 0 && braces == 0) {
						// Skip generic call type arguments like `decode<User>(bytes)` so `<` is not treated as `<`.
						if (kind == TokenKind.Less && idx > start
							&& FormatTokenTools.syntaxKind(code[idx - 1]) == TokenKind.Identifier) {
							var typeArgClose = matchTypeArgumentsEnd(code, idx, end);
							if (typeArgClose > idx) {
								idx = typeArgClose + 1;
								continue;
							}
						}
						if (isLowerPrecedenceTopLevelToken(code[idx], kind))
							return true;
					}
			}
			idx++;
		}
		return false;
	}

	/** Whether the parentheses at `open` hold a comma of their own, `cast(value, Type)`. */
	static function isCheckedCast(code:Array<FormatToken>, open:Int, end:Int):Bool {
		var depth = 0;
		for (index in open...end + 1)
			switch FormatTokenTools.syntaxKind(code[index]) {
				case TokenKind.LeftParen | TokenKind.LeftBracket | TokenKind.LeftBrace:
					depth++;
				case TokenKind.RightParen | TokenKind.RightBracket | TokenKind.RightBrace:
					depth--;
					if (depth == 0)
						return false;
				case TokenKind.Comma if (depth == 1):
					return true;
				default:
			}
		return false;
	}

	static function isLowerPrecedenceTopLevelToken(token:FormatToken, kind:Null<TokenKind>):Bool {
		if (kind == TokenKind.Identifier && (token.text == "is" || token.text == "as"))
			return true;
		return switch kind {
			case TokenKind.Plus | TokenKind.Minus | TokenKind.Star | TokenKind.Slash | TokenKind.Percent
				| TokenKind.Less | TokenKind.Greater | TokenKind.LessEqual | TokenKind.GreaterEqual
				| TokenKind.EqualEqual | TokenKind.NotEqual | TokenKind.AndAnd | TokenKind.OrOr
				| TokenKind.Ampersand | TokenKind.Pipe | TokenKind.Caret | TokenKind.NullCoalesce
				| TokenKind.Question | TokenKind.Colon | TokenKind.Assign | TokenKind.PlusAssign
				| TokenKind.MinusAssign | TokenKind.StarAssign | TokenKind.SlashAssign | TokenKind.PercentAssign
				| TokenKind.AndAssign | TokenKind.OrAssign | TokenKind.XorAssign | TokenKind.Arrow | TokenKind.In
				| TokenKind.If | TokenKind.Else | TokenKind.Switch | TokenKind.Try | TokenKind.New:
				true;
			default:
				false;
		};
	}

	/** If `code[open]` is `<` starting call/initializer type arguments (`<T>(...)` or `<T>{...}`), returns the matching `>` index. */
	static function matchTypeArgumentsEnd(code:Array<FormatToken>, open:Int, limit:Int):Int {
		var depth = 0;
		for (i in open...limit + 1) {
			var k = FormatTokenTools.syntaxKind(code[i]);
			switch k {
				case TokenKind.Less:
					depth++;
				case TokenKind.Greater:
					depth--;
					if (depth == 0) {
						if (i + 1 <= limit) {
							var next = FormatTokenTools.syntaxKind(code[i + 1]);
							if (next == TokenKind.LeftParen || next == TokenKind.LeftBrace)
								return i;
						}
						return -1;
					}
				case TokenKind.Identifier | TokenKind.TypeInt | TokenKind.TypeBool | TokenKind.TypeFloat
					| TokenKind.TypeString | TokenKind.Void | TokenKind.Dot | TokenKind.Comma | TokenKind.Arrow
					| TokenKind.LeftParen | TokenKind.RightParen | TokenKind.LeftBrace | TokenKind.RightBrace
					| TokenKind.Colon | TokenKind.Question:
				default:
					return -1;
			}
		}
		return -1;
	}

	static function findSwitchBodyOpen(code:Array<FormatToken>, start:Int):Int {
		var parens = 0, brackets = 0;
		for (i in start...code.length) {
			switch FormatTokenTools.syntaxKind(code[i]) {
				case TokenKind.LeftParen:
					parens++;
				case TokenKind.RightParen:
					parens--;
				case TokenKind.LeftBracket:
					brackets++;
				case TokenKind.RightBracket:
					brackets--;
				case TokenKind.LeftBrace if (parens == 0 && brackets == 0):
					return i;
				case TokenKind.Semicolon if (parens == 0 && brackets == 0):
					return -1;
				default:
			}
		}
		return -1;
	}

	static function parseArms(code:Array<FormatToken>, start:Int, end:Int):Null<Array<SwitchArm>> {
		var arms:Array<SwitchArm> = [];
		var parens = 0, brackets = 0, braces = 0;
		var armStarts:Array<Int> = [];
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
				case TokenKind.Case | TokenKind.Default if (parens == 0 && brackets == 0 && braces == 0):
					armStarts.push(i);
				default:
			}
		}
		if (armStarts.length == 0 || armStarts[0] != start)
			return null;
		for (a in 0...armStarts.length) {
			var armStart = armStarts[a];
			var armEnd = a + 1 < armStarts.length ? armStarts[a + 1] : end;
			var isDefault = FormatTokenTools.syntaxKind(code[armStart]) == TokenKind.Default;
			var colonIdx = findArmColon(code, armStart + 1, armEnd);
			if (colonIdx < 0)
				return null;
			if (isDefault && colonIdx != armStart + 1)
				return null;
			arms.push({
				isDefault: isDefault,
				patternStart: armStart + 1,
				patternEnd: colonIdx,
				colonIdx: colonIdx,
				bodyStart: colonIdx + 1,
				bodyEnd: armEnd
			});
		}
		return arms;
	}

	static function findArmColon(code:Array<FormatToken>, start:Int, end:Int):Int {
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
				case TokenKind.Colon if (parens == 0 && brackets == 0 && braces == 0):
					return i;
				default:
			}
		}
		return -1;
	}

	static function hasCommentOrDirectiveInRange(allTokens:Array<FormatToken>, start:Int, end:Int):Bool {
		for (token in allTokens) {
			if (token.start >= end)
				break;
			if (token.start >= start) {
				switch token.kind {
					case FormatTokenKind.LineComment | FormatTokenKind.BlockComment | FormatTokenKind.DocComment
						| FormatTokenKind.Directive | FormatTokenKind.FormatterOff:
						return true;
					default:
				}
			}
		}
		return false;
	}

	static function isIdent(token:FormatToken, name:String):Bool
		return FormatTokenTools.syntaxKind(token) == TokenKind.Identifier && token.text == name;

	static function startsUppercase(name:String):Bool {
		if (name.isEmpty())
			return false;
		var c = name.utf8Bytes().get(0);
		return c >= "A".code && c <= "Z".code;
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
}
