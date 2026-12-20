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
 * `if (<subject> is <Pattern>) { ... }` under `--fix`.
 *
 * Skips `switch` expressions, tuple switches, `case A | B:`, guarded arms `if (...)`, extractors `=>`, non-enum
 * patterns, non-empty second/default arms, comments in the empty arm, and switches containing `#if` directives.
 */
class SingleArmSwitchLint {
	public static function find(path:String, source:String, code:Array<FormatToken>):Array<SingleArmSwitch> {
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
			if (hasDirectiveInRange(allTokens, code[bodyOpen].start, code[bodyClose].end))
				continue;
			// Skip tuple switch subjects like `switch [a, b]`.
			if (FormatTokenTools.syntaxKind(code[i + 1]) == TokenKind.LeftBracket)
				continue;
			var arms = parseArms(code, bodyOpen + 1, bodyClose);
			if (arms == null || arms.length != 2)
				continue;
			var activeArm:Null<SwitchArm> = null;
			var emptyArm:Null<SwitchArm> = null;
			for (arm in arms) {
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
			// Empty arm must not have a guard (`if (...)`) or comments inside its empty body.
			if (!emptyArm.isDefault && hasGuardInPattern(code, emptyArm.patternStart, emptyArm.patternEnd))
				continue;
			var emptyBodySliceEnd = emptyArm.bodyEnd < code.length
				? code[emptyArm.bodyEnd].start : code[bodyClose].start;
			var emptyBodySlice = sliceBytes(bytes, code[emptyArm.colonIdx].end, emptyBodySliceEnd);
			if (hasComment(emptyBodySlice))
				continue;

			// Extract subject (unwrapping a single outer `(...)` if present).
			var subjStart = i + 1;
			var subjEnd = bodyOpen - 1;
			if (FormatTokenTools.syntaxKind(code[subjStart]) == TokenKind.LeftParen
				&& matchClosing(code, subjStart, TokenKind.LeftParen, TokenKind.RightParen) == subjEnd
				&& subjEnd > subjStart + 1) {
				subjStart++;
				subjEnd--;
			}
			var subjectText = sliceBytes(bytes, code[subjStart].start, code[subjEnd].end);
			var patternText = sliceBytes(bytes, code[activeArm.patternStart].start,
				code[activeArm.patternEnd - 1].end);
			var switchIndent = lineIndentAt(bytes, code[i].start);
			var replacement = buildIfStatement(code, bytes, subjectText, patternText, activeArm.bodyStart,
				activeArm.bodyEnd, switchIndent);
			found.push({
				start: code[i].start,
				replaceStart: code[i].start,
				replaceEnd: code[bodyClose].end,
				replacement: replacement,
				subject: subjectText,
				pattern: patternText
			});
		}
		return found;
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

	/** Ensures the token after `switch { ... }` does not continue an expression (like `.x`, `==`, `;`, `,`, `)`, `]`). */
	static function isStatementAfterClose(code:Array<FormatToken>, closeBrace:Int):Bool {
		if (closeBrace + 1 >= code.length)
			return true;
		return switch FormatTokenTools.syntaxKind(code[closeBrace + 1]) {
			case TokenKind.Dot | TokenKind.QuestionDot | TokenKind.LeftParen | TokenKind.LeftBracket
				| TokenKind.Comma | TokenKind.RightParen | TokenKind.RightBracket | TokenKind.Question
				| TokenKind.NullCoalesce | TokenKind.Plus | TokenKind.Minus | TokenKind.Star | TokenKind.Slash
				| TokenKind.Percent | TokenKind.EqualEqual | TokenKind.NotEqual | TokenKind.Less | TokenKind.Greater
				| TokenKind.LessEqual | TokenKind.GreaterEqual | TokenKind.AndAnd | TokenKind.OrOr | TokenKind.Pipe
				| TokenKind.Ampersand | TokenKind.Caret | TokenKind.Semicolon:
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

	static function buildIfStatement(code:Array<FormatToken>, bytes:Bytes, subject:String, pattern:String,
			bodyStart:Int, bodyEnd:Int, switchIndent:String):String {
		// Unwrap a single outer `{ ... }` block so we don't emit `if (...) { { ... } }`.
		var innerStart = bodyStart;
		var innerEnd = bodyEnd;
		if (FormatTokenTools.syntaxKind(code[innerStart]) == TokenKind.LeftBrace
			&& matchClosing(code, innerStart, TokenKind.LeftBrace, TokenKind.RightBrace) == innerEnd - 1) {
			innerStart++;
			innerEnd--;
		}
		if (innerEnd <= innerStart)
			return 'if ($subject is $pattern) {}';
		var rawBody = sliceBytes(bytes, code[innerStart].start, code[innerEnd - 1].end);
		var firstBodyIndent = lineIndentAt(bytes, code[innerStart].start);
		var targetIndent = switchIndent + "\t";
		var lines = rawBody.split("\n");
		var out:Array<String> = [];
		for (idx in 0...lines.length) {
			var line = lines[idx];
			if (idx == 0) {
				out.push(targetIndent + line);
			} else if (StringTools.trim(line).length == 0) {
				out.push("");
			} else if (firstBodyIndent.length > 0 && StringTools.startsWith(line, firstBodyIndent)) {
				out.push(targetIndent + line.substr(firstBodyIndent.length));
			} else {
				out.push(line);
			}
		}
		return 'if ($subject is $pattern) {\n' + out.join("\n") + '\n$switchIndent}';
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

	static function hasDirectiveInRange(allTokens:Array<FormatToken>, start:Int, end:Int):Bool {
		for (token in allTokens) {
			if (token.start >= end)
				break;
			if (token.start >= start && token.kind == FormatTokenKind.Directive)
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

	static function hasComment(slice:String):Bool
		return slice.indexOf("//") >= 0 || slice.indexOf("/*") >= 0;
}
