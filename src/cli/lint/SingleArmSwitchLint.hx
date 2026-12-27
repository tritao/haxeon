package cli.lint;

import compiler.core.Source.SourceFile;
import compiler.formatter.FormatScanner;
import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Token.TokenKind;
import haxe.io.Bytes;

/** One single-arm enum `switch` statement found by rule `single-arm-switch`. */
typedef SingleArmSwitch = {
	final start:Int;
	final replaceStart:Int;
	final replaceEnd:Int;
	final replacement:String;
	final subject:String;
	final pattern:String;

	/** The condition the `if` tests: `subject is Pattern(...)`, or `subject == Constructor` for one without a payload. */
	final condition:String;

	/** Whether the other arm is a `default` with statements, which `replacement` has as its `else` (`find` with `withElse`). */
	final hasElse:Bool;
}

/** The comments of a rewritten switch that its subject, pattern and body do not hold, by where the `if` body takes them. */
private typedef MovedComments = {
	final leading:Array<FormatToken>;
	final trailing:Array<FormatToken>;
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
 * Opt-in syntax lint rule `single-arm-switch`: detects simple statement-level 1-arm enum `switch` statements whose
 * other arm is empty (`case Ok(v): use(v); case Err(_):` or `default:` with empty body) and rewrites them to
 * `if (<subject> is <Pattern>) { ... }` under `--fix`. A pattern without a payload is compared, `<subject> == Ready`: after
 * `is` a bare name is a type, and `.match` is not available on the enum abstracts and constants such a pattern can also name.
 *
 * Comments around the subject, the pattern and the body move into the `if` body. A switch with a comment on its empty arm is
 * skipped, since that arm has no place in the `if`.
 *
 * Skips `switch` expressions, tuple switches, `case A | B:`, guarded arms `if (...)`, extractors `=>`, non-enum
 * patterns, non-empty second/default arms, a switch an `else` follows (it would join the new `if`), and switches containing
 * `#if` directives or `@formatter:off` regions.
 */
class SingleArmSwitchLint {
	/**
	 * The findings of `found` that no other one holds. Their edits do not overlap; a switch nested in one of them is found again
	 * once the outer one is rewritten.
	 */
	public static function outermost(found:Array<SingleArmSwitch>):Array<SingleArmSwitch> {
		var result:Array<SingleArmSwitch> = [], end = 0;
		for (item in found)
			if (item.replaceStart >= end) {
				result.push(item);
				end = item.replaceEnd;
			}
		return result;
	}

	/**
	 * The single-arm switches of `source` in source order, an outer one before those nested in it. With `withElse` also those
	 * whose second arm is a `default:` or `case _:` with statements, as an `if` with an `else`: the rule reports none of these,
	 * and the editor offers the rewrite. One with a comment outside its two bodies is left out.
	 */
	public static function find(path:String, source:String, code:Array<FormatToken>,
			withElse:Bool = false):Array<SingleArmSwitch> {
		var bytes = Bytes.ofString(source);
		var allTokens = new FormatScanner(new SourceFile(path, source)).scan();
		var found:Array<SingleArmSwitch> = [];
		for (i in 0...code.length) {
			if (FormatTokenTools.syntaxKind(code[i]) != TokenKind.Switch)
				continue;
			if (!isStatementPosition(code, i))
				continue;
			var bodyOpen = findSwitchBodyOpen(code, i + 1);
			if (bodyOpen < 0 || bodyOpen == i + 1)
				continue;
			var bodyClose = matchClosing(code, bodyOpen, TokenKind.LeftBrace, TokenKind.RightBrace);
			if (bodyClose < 0)
				continue;
			if (!isStatementAfterClose(code, bodyClose))
				continue;
			if (hasUnmovableInRange(allTokens, code[i].start, code[bodyClose].end))
				continue;
			// Skip tuple switch subjects like `switch [a, b]`.
			if (FormatTokenTools.syntaxKind(code[i + 1]) == TokenKind.LeftBracket)
				continue;
			var arms = parseArms(code, bodyOpen + 1, bodyClose);
			if (arms == null || arms.length != 2)
				continue;
			var activeArm:Null<SwitchArm> = null;
			var emptyArm:Null<SwitchArm> = null;
			var elseArm = (withElse && arms[0].bodyEnd > arms[0].bodyStart && arms[1].bodyEnd > arms[1].bodyStart
				&& isCatchAll(code, arms[1])) ? arms[1] : null;
			if (elseArm != null) {
				activeArm = arms[0];
				emptyArm = elseArm;
			} else for (arm in arms) {
				if (arm.bodyEnd > arm.bodyStart) {
					if (activeArm != null) {
						activeArm = null;
						break;
					}
					activeArm = arm;
				} else {
					emptyArm = arm;
				}
			}
			if (activeArm == null || emptyArm == null)
				continue;
			// Active arm must be a simple `case EnumPattern:` arm.
			if (activeArm.isDefault)
				continue;
			if (!isSimpleEnumPattern(code, activeArm.patternStart, activeArm.patternEnd))
				continue;
			// Empty arm must not have a guard (`if (...)`).
			if (!emptyArm.isDefault && hasGuardInPattern(code, emptyArm.patternStart, emptyArm.patternEnd))
				continue;

			// Extract subject, unwrapping any `(...)` around the whole of it.
			var subjStart = i + 1;
			var subjEnd = bodyOpen - 1;
			while (subjEnd > subjStart + 1 && FormatTokenTools.syntaxKind(code[subjStart]) == TokenKind.LeftParen
				&& matchClosing(code, subjStart, TokenKind.LeftParen, TokenKind.RightParen) == subjEnd) {
				subjStart++;
				subjEnd--;
			}
			var content = contentOf(code, activeArm), contentStart = content.start, contentEnd = content.end;
			var otherwise = elseArm == null ? null : contentOf(code, elseArm);
			var loose = [
				for (token in allTokens)
					if (isComment(token) && token.start >= code[i].start && token.end <= code[bodyClose].end
					&& !isInside(token, code[subjStart].start, code[subjEnd].end)
					&& !isInside(token, code[activeArm.patternStart].start, code[activeArm.patternEnd - 1].end)
					&& !isInside(token, contentStart, contentEnd)
					&& !(otherwise != null && isInside(token, otherwise.start, otherwise.end)))
					token
			];
			if (otherwise != null && loose.length > 0)
				continue;
			var moved = moveComments(bytes, loose, code[bodyOpen].end, code[activeArm.patternStart - 1].start,
				code[emptyArm.patternStart - 1].start, contentStart, contentEnd);
			if (moved == null)
				continue;
			var subjectText = sliceBytes(bytes, code[subjStart].start, code[subjEnd].end);
			var patternText = sliceBytes(bytes, code[activeArm.patternStart].start,
				code[activeArm.patternEnd - 1].end);
			var switchIndent = lineIndentAt(bytes, code[i].start);
			var operand = ResultTryLint.needsParens(code, subjStart, subjEnd) ? '($subjectText)' : subjectText;
			var hasPayload = FormatTokenTools.syntaxKind(code[activeArm.patternEnd - 1]) == TokenKind.RightParen;
			var condition = hasPayload ? '$operand is $patternText' : '$operand == $patternText';
			var replacement = buildIfStatement(bytes, allTokens, condition, contentStart, contentEnd, moved,
				switchIndent);
			if (otherwise != null) {
				var indent = switchIndent + "\t";
				replacement += " else {\n" + indent
					+ reindent(bytes, allTokens, otherwise.start, otherwise.end, indent) + '\n$switchIndent}';
			}
			found.push({
				start: code[i].start,
				replaceStart: code[i].start,
				replaceEnd: code[bodyClose].end,
				replacement: replacement,
				subject: subjectText,
				pattern: patternText,
				condition: condition,
				hasElse: elseArm != null
			});
		}
		return found;
	}

	/** Whether `arm` takes every value the arm before it leaves: `default:` or `case _:`. */
	static function isCatchAll(code:Array<FormatToken>, arm:SwitchArm):Bool
		return arm.isDefault || (arm.patternEnd == arm.patternStart + 1 && code[arm.patternStart].text == "_");

	/** The offsets of what `arm`, which has a body, does: without a `{ ... }` around it, which the `if` writes itself. */
	static function contentOf(code:Array<FormatToken>, arm:SwitchArm):{start:Int, end:Int} {
		var first = arm.bodyStart, end = arm.bodyEnd;
		if (FormatTokenTools.syntaxKind(code[first]) == TokenKind.LeftBrace
			&& matchClosing(code, first, TokenKind.LeftBrace, TokenKind.RightBrace) == end - 1) {
			first++;
			end--;
		}
		return end > first ? {start: code[first].start, end: code[end - 1].end}
			: {start: code[first - 1].end, end: code[first - 1].end};
	}

	/** Checks that `switch` at `swIdx` sits in statement position rather than expression position. */
	static function isStatementPosition(code:Array<FormatToken>, swIdx:Int):Bool {
		if (swIdx <= 0)
			return false;
		var prev = FormatTokenTools.syntaxKind(code[swIdx - 1]);
		return switch prev {
			case TokenKind.LeftBrace | TokenKind.Semicolon | TokenKind.RightBrace | TokenKind.Else:
				true;
			case TokenKind.Colon:
				// Only a `case ...:` or `default:` label, not ternary `c ? a : switch` or anon field `{ a: switch }`.
				isCaseOrDefaultColon(code, swIdx - 1);
			case TokenKind.RightParen:
				// Only `if (...) switch ...`, `while (...) switch ...`, `for (...) switch ...`.
				var openParen = matchOpening(code, swIdx - 1, TokenKind.LeftParen, TokenKind.RightParen);
				if (openParen <= 0) false;
				else switch FormatTokenTools.syntaxKind(code[openParen - 1]) {
					case TokenKind.If | TokenKind.While | TokenKind.For: true;
					default: false;
				}
			default:
				false;
		};
	}

	/**
	 * Ensures the token after `switch { ... }` does not continue an expression (like `.x`, `==`, `;`, `,`, `)`, `]`) and is not
	 * the `else` of an `if` around it, which would become the new `if`'s.
	 */
	static function isStatementAfterClose(code:Array<FormatToken>, closeBrace:Int):Bool {
		if (closeBrace + 1 >= code.length)
			return true;
		return switch FormatTokenTools.syntaxKind(code[closeBrace + 1]) {
			case TokenKind.Dot | TokenKind.QuestionDot | TokenKind.LeftParen | TokenKind.LeftBracket
				| TokenKind.Comma | TokenKind.RightParen | TokenKind.RightBracket | TokenKind.Question
				| TokenKind.NullCoalesce | TokenKind.Plus | TokenKind.Minus | TokenKind.Star | TokenKind.Slash
				| TokenKind.Percent | TokenKind.EqualEqual | TokenKind.NotEqual | TokenKind.Less | TokenKind.Greater
				| TokenKind.LessEqual | TokenKind.GreaterEqual | TokenKind.AndAnd | TokenKind.OrOr | TokenKind.Pipe
				| TokenKind.Ampersand | TokenKind.Caret | TokenKind.Semicolon | TokenKind.Else:
				false;
			default:
				true;
		};
	}

	static function isCaseOrDefaultColon(code:Array<FormatToken>, colonIdx:Int):Bool {
		var parens = 0, brackets = 0, braces = 0;
		var i = colonIdx - 1;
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
				case TokenKind.Case | TokenKind.Default if (parens == 0 && brackets == 0 && braces == 0):
					return true;
				case TokenKind.Semicolon | TokenKind.Question | TokenKind.Comma | TokenKind.Assign | TokenKind.Return
					if (parens == 0 && brackets == 0 && braces == 0):
					return false;
				default:
			}
			i--;
		}
		return false;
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

	/**
	 * Accepts simple enum patterns like `Ok(value)`, `Ready`, `Result.Ok(v)`, `Pair(a, b)`, `Some(Inner(x))`.
	 * Rejects or-patterns (`|`), guards (`if`), extractors (`=>`), aliases (`=`), literals, wildcards, and structures.
	 */
	static function isSimpleEnumPattern(code:Array<FormatToken>, start:Int, end:Int):Bool {
		if (end <= start)
			return false;
		// Disallow `|`, `if`, `=` anywhere in the pattern.
		for (i in start...end) {
			switch FormatTokenTools.syntaxKind(code[i]) {
				case TokenKind.Pipe | TokenKind.If | TokenKind.Assign:
					return false;
				default:
			}
		}
		// Must begin with `[pack.]UpperIdent`.
		var cursor = start;
		if (FormatTokenTools.syntaxKind(code[cursor]) != TokenKind.Identifier)
			return false;
		var lastSegment = code[cursor].text;
		cursor++;
		while (cursor + 1 < end && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Dot
			&& FormatTokenTools.syntaxKind(code[cursor + 1]) == TokenKind.Identifier) {
			lastSegment = code[cursor + 1].text;
			cursor += 2;
		}
		if (!startsUppercase(lastSegment))
			return false;
		// Optional `(...)` payload pattern must consume the rest of the pattern exactly.
		if (cursor == end)
			return true;
		if (FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.LeftParen) {
			var closeParen = matchClosing(code, cursor, TokenKind.LeftParen, TokenKind.RightParen);
			return closeParen == end - 1;
		}
		return false;
	}

	static function hasGuardInPattern(code:Array<FormatToken>, start:Int, end:Int):Bool {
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
				case TokenKind.If if (parens == 0 && brackets == 0 && braces == 0):
					return true;
				default:
			}
		}
		return false;
	}

	/**
	 * Where the `if` body takes the comments `loose`, or null when one belongs to the empty arm, which the rewrite drops: a
	 * comment on that arm, or on a line of its own before it that is not indented as the active arm's body.
	 */
	static function moveComments(bytes:Bytes, loose:Array<FormatToken>, bodyOpenEnd:Int, activeCase:Int, emptyCase:Int,
			contentStart:Int, contentEnd:Int):Null<MovedComments> {
		var leading:Array<FormatToken> = [], trailing:Array<FormatToken> = [];
		for (comment in loose) {
			if (comment.start < contentStart) {
				var beforeActive = emptyCase < activeCase && comment.start >= bodyOpenEnd && comment.start < activeCase;
				if (beforeActive && (comment.start > emptyCase || hasNewline(bytes, bodyOpenEnd, comment.start)))
					return null;
				leading.push(comment);
			} else {
				if (emptyCase > activeCase && (comment.start > emptyCase
					|| (hasNewline(bytes, contentEnd, comment.start)
					&& lineIndentAt(bytes, comment.start).length <= lineIndentAt(bytes, activeCase).length)))
					return null;
				trailing.push(comment);
			}
		}
		return {leading: leading, trailing: trailing};
	}

	static function buildIfStatement(bytes:Bytes, allTokens:Array<FormatToken>, condition:String, contentStart:Int,
			contentEnd:Int, moved:MovedComments, switchIndent:String):String {
		var targetIndent = switchIndent + "\t";
		var out = [
			for (comment in moved.leading)
				targetIndent + reindent(bytes, allTokens, comment.start, comment.end, targetIndent)
		];
		if (contentEnd > contentStart)
			out.push(targetIndent + reindent(bytes, allTokens, contentStart, contentEnd, targetIndent));
		var previousEnd = contentEnd;
		for (comment in moved.trailing) {
			var text = reindent(bytes, allTokens, comment.start, comment.end, targetIndent);
			// A comment that ends a line of the body stays on it.
			if (contentEnd > contentStart && !hasNewline(bytes, previousEnd, comment.start))
				out.push(out.pop() + " " + text);
			else
				out.push(targetIndent + text);
			previousEnd = comment.end;
		}
		return out.length == 0 ? 'if ($condition) {}' : 'if ($condition) {\n' + out.join("\n") + '\n$switchIndent}';
	}

	/** The text of `start...end`, its lines after the first moved from the indentation of the line it starts on to `indent`. */
	static function reindent(bytes:Bytes, allTokens:Array<FormatToken>, start:Int, end:Int, indent:String):String {
		var from = lineIndentAt(bytes, start), lines = sliceBytes(bytes, start, end).split("\n"), offset = start;
		var literals = [
			for (token in allTokens)
				if (token.start < end && token.end > start && FormatTokenTools.isSyntax(token)
				&& hasNewline(bytes, token.start, token.end))
				token
		];
		return [for (index in 0...lines.length) {
			var line = lines[index], lineStart = offset;
			offset += Bytes.ofString(line).length + 1;
			// A line that starts inside a string literal is part of its value.
			if (index == 0 || Lambda.exists(literals, token -> token.start < lineStart && token.end > lineStart)) line;
			else if (StringTools.trim(line).length == 0) "";
			else if (from.length > 0 && StringTools.startsWith(line, from)) indent + line.substr(from.length);
			else line;
		}].join("\n");
	}

	static function lineIndentAt(bytes:Bytes, offset:Int):String {
		var lineStart = offset;
		while (lineStart > 0 && bytes.get(lineStart - 1) != "\n".code)
			lineStart--;
		var cursor = lineStart;
		while (cursor < offset && (bytes.get(cursor) == " ".code || bytes.get(cursor) == "\t".code))
			cursor++;
		return sliceBytes(bytes, lineStart, cursor);
	}

	static function startsUppercase(name:String):Bool {
		if (name.length == 0)
			return false;
		var c = name.charCodeAt(0);
		return c != null && c >= "A".code && c <= "Z".code;
	}

	/** Whether `start...end` holds a directive or a region the formatter leaves alone, whose code the rule does not see. */
	static function hasUnmovableInRange(allTokens:Array<FormatToken>, start:Int, end:Int):Bool {
		for (token in allTokens) {
			if (token.start >= end)
				break;
			if (token.end > start && token.kind.match(Directive | FormatterOff))
				return true;
		}
		return false;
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

	static function sliceBytes(bytes:Bytes, start:Int, end:Int):String
		return end > start ? bytes.getString(start, end - start) : "";

	static function isComment(token:FormatToken):Bool
		return token.kind.match(LineComment | BlockComment | DocComment);

	static function isInside(token:FormatToken, start:Int, end:Int):Bool
		return token.start >= start && token.end <= end;

	static function hasNewline(bytes:Bytes, start:Int, end:Int):Bool {
		for (offset in start...end)
			if (bytes.get(offset) == "\n".code)
				return true;
		return false;
	}
}
