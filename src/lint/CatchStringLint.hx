package lint;

import compiler.core.Source.SourceFile;
import compiler.formatter.FormatScanner;
import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenKind;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Token.TokenKind;
import haxe.io.Bytes;

/** One UTF-8 byte replacement produced by `--fix` for `catch-string`. */
typedef CatchStringEdit = {
	final start:Int;
	final end:Int;
	final text:String;
}

/** One `catch (name:String)` clause found by opt-in rule `catch-string`. */
typedef CatchString = {
	final start:Int;
	final binding:String;
	final replacement:String;

	/** Non-null when `--fix` can safely rewrite the catch header and all direct references in its body. */
	final edits:Null<Array<CatchStringEdit>>;

	/** Explains why `--fix` skipped automatic rewriting when `edits == null`. */
	final unsafeReason:Null<String>;
}

/**
 * Opt-in syntax lint rule `catch-string`: detects `catch (name:String)` (including `catch (_:String)` and
 * `catch (name:std.String)`) in non-`compat = ["haxe"]` projects. Because Haxeon auto-lowers `throw (s:String)` to
 * `new std.Exception(s)` outside `compat = ["haxe"]`, `catch (e:String)` is dead code.
 *
 * Under `--fix`:
 * - Rewrites `catch (_:String)` to `catch (_:Exception)` (or `std.Exception` when `Exception` is shadowed).
 * - Rewrites `catch (err:String)` to `catch (err:Exception)` and rewrites safe direct references to `err` in the catch
 *   body (`err.indexOf(...)` -> `err.message.indexOf(...)`, `foo(err)` -> `foo(err.message)`, `'$err'` -> `'${err.message}'`,
 *   keeping bare `throw err;` as `throw err;`).
 * - Leaves complex cases untouched (sibling `Exception` catch, shadowing, reassignment, `#if` directives, or complex
 *   interpolations) with a clear diagnostic explaining why manual migration is needed.
 */
class CatchStringLint {
	public static function find(path:String, source:String, code:Array<FormatToken>):Array<CatchString> {
		var replacement = CatchExceptionLint.shadowsException(code) ? "std.Exception" : "Exception";
		var bytes = Bytes.ofString(source);
		var allTokens:Null<Array<FormatToken>> = null;
		var found:Array<CatchString> = [];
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
			if (FormatTokenTools.syntaxKind(code[i + 1]) != TokenKind.LeftParen
				|| FormatTokenTools.syntaxKind(code[i + 2]) != TokenKind.Identifier
				|| FormatTokenTools.syntaxKind(code[i + 3]) != TokenKind.Colon) {
				i++;
				continue;
			}
			var typeStartIdx = i + 4;
			var typeEndIdx = -1;
			var closeParen = -1;
			if (FormatTokenTools.syntaxKind(code[typeStartIdx]) == TokenKind.TypeString
				&& FormatTokenTools.syntaxKind(code[typeStartIdx + 1]) == TokenKind.RightParen) {
				typeEndIdx = typeStartIdx;
				closeParen = typeStartIdx + 1;
			} else if (typeStartIdx + 3 < code.length
				&& FormatTokenTools.syntaxKind(code[typeStartIdx]) == TokenKind.Identifier
				&& code[typeStartIdx].text == "std"
				&& FormatTokenTools.syntaxKind(code[typeStartIdx + 1]) == TokenKind.Dot
				&& FormatTokenTools.syntaxKind(code[typeStartIdx + 2]) == TokenKind.TypeString
				&& FormatTokenTools.syntaxKind(code[typeStartIdx + 3]) == TokenKind.RightParen) {
				typeEndIdx = typeStartIdx + 2;
				closeParen = typeStartIdx + 3;
			}
			if (closeParen < 0) {
				i++;
				continue;
			}

			var binding = code[i + 2].text;
			var headerEdit:CatchStringEdit = {
				start: code[typeStartIdx].start,
				end: code[typeEndIdx].end,
				text: replacement
			};

			if (CatchExceptionLint.hasSiblingExceptionCatch(code, i, closeParen)) {
				found.push({
					start: code[i].start,
					binding: binding,
					replacement: replacement,
					edits: null,
					unsafeReason: "a sibling Exception catch arm already exists; remove or merge this dead catch arm manually"
				});
				i = closeParen + 1;
				continue;
			}

			if (binding == "_") {
				found.push({
					start: code[i].start,
					binding: binding,
					replacement: replacement,
					edits: [headerEdit],
					unsafeReason: null
				});
				i = closeParen + 1;
				continue;
			}

			var bodyRange = findCatchBodyRange(code, closeParen);
			if (bodyRange == null) {
				found.push({
					start: code[i].start,
					binding: binding,
					replacement: replacement,
					edits: null,
					unsafeReason: "catch body uses unbraced control flow; update manually"
				});
				i = closeParen + 1;
				continue;
			}

			if (bodyRange.end > bodyRange.start) {
				if (allTokens == null)
					allTokens = new FormatScanner(new SourceFile(path, source)).scan();
				if (hasDirectiveInRange(allTokens, code[bodyRange.start].start, code[bodyRange.end - 1].end)) {
					found.push({
						start: code[i].start,
						binding: binding,
						replacement: replacement,
						edits: null,
						unsafeReason: "catch body contains conditional compilation directives; update manually"
					});
					i = closeParen + 1;
					continue;
				}
			}

			var bodyResult = collectSafeBodyEdits(code, bytes, bodyRange.start, bodyRange.end, bodyRange.blockOpenIdx,
				binding);
			if (bodyResult.unsafeReason != null) {
				found.push({
					start: code[i].start,
					binding: binding,
					replacement: replacement,
					edits: null,
					unsafeReason: bodyResult.unsafeReason
				});
			} else {
				var allEdits:Array<CatchStringEdit> = [headerEdit];
				for (edit in bodyResult.edits)
					allEdits.push(edit);
				found.push({
					start: code[i].start,
					binding: binding,
					replacement: replacement,
					edits: allEdits,
					unsafeReason: null
				});
			}
			i = closeParen + 1;
		}
		return found;
	}

	/**
	 * Locates the token range `[start, end)` of a `catch (...)` body, supporting both braced `{ ... }` blocks and
	 * simple single-statement/expression bodies (e.g. `catch (e:String) return e.indexOf("x") >= 0;`).
	 */
	static function findCatchBodyRange(code:Array<FormatToken>,
			closeParen:Int):Null<{
				start:Int,
				end:Int,
				blockOpenIdx:Int
			}> {
		var start = closeParen + 1;
		if (start >= code.length)
			return null;
		var first = FormatTokenTools.syntaxKind(code[start]);
		if (first == TokenKind.LeftBrace) {
			var closeBrace = CatchExceptionLint.matchClosing(code, start, TokenKind.LeftBrace, TokenKind.RightBrace);
			if (closeBrace < 0)
				return null;
			return {start: start + 1, end: closeBrace, blockOpenIdx: start};
		}
		switch first {
			case TokenKind.If | TokenKind.While | TokenKind.Do | TokenKind.For | TokenKind.Switch | TokenKind.Try
				| TokenKind.Var | TokenKind.Final:
				return null;
			default:
		}
		var parens = 0, brackets = 0, braces = 0;
		var idx = start;
		while (idx < code.length) {
			var k = FormatTokenTools.syntaxKind(code[idx]);
			switch k {
				case TokenKind.LeftParen:
					parens++;
				case TokenKind.RightParen:
					if (parens == 0)
						return {start: start, end: idx, blockOpenIdx: -1};
					parens--;
				case TokenKind.LeftBracket:
					brackets++;
				case TokenKind.RightBracket:
					if (brackets == 0)
						return {start: start, end: idx, blockOpenIdx: -1};
					brackets--;
				case TokenKind.LeftBrace:
					braces++;
				case TokenKind.RightBrace:
					if (braces == 0)
						return {start: start, end: idx, blockOpenIdx: -1};
					braces--;
				case TokenKind.Semicolon | TokenKind.Catch | TokenKind.Else | TokenKind.Comma | TokenKind.Colon
					if (parens == 0 && brackets == 0 && braces == 0):
					return {start: start, end: idx, blockOpenIdx: -1};
				default:
			}
			idx++;
		}
		return {start: start, end: code.length, blockOpenIdx: -1};
	}

	/**
	 * Walks `[start, end)` to collect safe `binding` -> `binding.message` edits, or returns an `unsafeReason` if
	 * shadowing, reassignment, shorthand object initializer, or complex string interpolation makes auto-rewrite unsafe.
	 */
	static function collectSafeBodyEdits(code:Array<FormatToken>, bytes:Bytes, start:Int, end:Int, blockOpenIdx:Int,
			binding:String):{
				edits:Array<CatchStringEdit>,
				unsafeReason:Null<String>
			} {
		var edits:Array<CatchStringEdit> = [];
		var braceStack:Array<Int> = [];
		if (blockOpenIdx >= 0)
			braceStack.push(blockOpenIdx);
		var k = start;
		while (k < end) {
			var kind = FormatTokenTools.syntaxKind(code[k]);
			if (kind == TokenKind.LeftBrace) {
				braceStack.push(k);
				k++;
				continue;
			}
			if (kind == TokenKind.RightBrace) {
				if (braceStack.length > 0)
					braceStack.pop();
				k++;
				continue;
			}

			// Detect local shadowing: `var`/`final`, `for`, `catch`, `function`, arrow lambda, or `case` pattern.
			if (kind == TokenKind.Var || kind == TokenKind.Final) {
				if (declaresBindingInVar(code, k + 1, end, binding))
					return {edits: [], unsafeReason: 'catch variable "$binding" is shadowed inside the catch body'};
			} else if (kind == TokenKind.For && k + 1 < end
				&& FormatTokenTools.syntaxKind(code[k + 1]) == TokenKind.LeftParen) {
				if (declaresBindingInFor(code, k + 1, end, binding))
					return {edits: [], unsafeReason: 'catch variable "$binding" is shadowed inside the catch body'};
			} else if (kind == TokenKind.Catch && k + 2 < end
				&& FormatTokenTools.syntaxKind(code[k + 1]) == TokenKind.LeftParen
				&& FormatTokenTools.syntaxKind(code[k + 2]) == TokenKind.Identifier
				&& code[k + 2].text == binding) {
				return {edits: [], unsafeReason: 'catch variable "$binding" is shadowed inside the catch body'};
			} else if (kind == TokenKind.Function) {
				if (declaresBindingInFunction(code, k + 1, end, binding))
					return {edits: [], unsafeReason: 'catch variable "$binding" is shadowed inside the catch body'};
			} else if (kind == TokenKind.LeftParen) {
				var closeParen = CatchExceptionLint.matchClosing(code, k, TokenKind.LeftParen, TokenKind.RightParen);
				if (closeParen > k && closeParen + 1 < end
					&& FormatTokenTools.syntaxKind(code[closeParen + 1]) == TokenKind.Arrow
					&& hasParamNamed(code, k + 1, closeParen, binding))
					return {edits: [], unsafeReason: 'catch variable "$binding" is shadowed inside the catch body'};
			} else if (kind == TokenKind.Case) {
				if (bindsInCasePattern(code, k + 1, end, binding))
					return {edits: [], unsafeReason: 'catch variable "$binding" is shadowed inside the catch body'};
			}

			// Single-quoted string interpolation: `'$err'` or `'${err}'`.
			if (kind == TokenKind.StringLiteral && code[k].start < code[k].end
				&& bytes.get(code[k].start) == "'".code) {
				var interp = collectSingleQuotedEdits(bytes, code[k].start, code[k].end, binding);
				if (interp.unsafeReason != null)
					return {edits: [], unsafeReason: interp.unsafeReason};
				for (edit in interp.edits)
					edits.push(edit);
				k++;
				continue;
			}

			if (kind == TokenKind.Identifier && code[k].text == binding) {
				var prevKind = k > 0 ? FormatTokenTools.syntaxKind(code[k - 1]) : null;
				var nextKind = k + 1 < end ? FormatTokenTools.syntaxKind(code[k + 1]) : null;
				// Property access `obj.err` or `obj?.err`: not a reference to the catch variable.
				if (prevKind == TokenKind.Dot || prevKind == TokenKind.QuestionDot) {
					k++;
					continue;
				}
				// Single-param arrow lambda `err -> ...`: shadows `binding`.
				if (nextKind == TokenKind.Arrow)
					return {edits: [], unsafeReason: 'catch variable "$binding" is shadowed inside the catch body'};
				// Object literal key `{ err: val }` or named argument `f(err: val)`: not a variable reference.
				if (nextKind == TokenKind.Colon
					&& (prevKind == TokenKind.LeftBrace || prevKind == TokenKind.Comma
					|| prevKind == TokenKind.LeftParen)) {
					k++;
					continue;
				}
				// Reassignment or mutation (`err = ...`, `err += ...`, `err++`, `++err`): cannot rewrite to `err.message`.
				if (prevKind == TokenKind.Increment || prevKind == TokenKind.Decrement
					|| isAssignmentOrMutation(nextKind))
					return {
						edits: [],
						unsafeReason: 'catch variable "$binding" is reassigned inside the catch body'
					};
				// Object initializer shorthand `Foo { err }`: rewriting to `Foo { err.message }` would be invalid syntax.
				if ((prevKind == TokenKind.LeftBrace || prevKind == TokenKind.Comma)
					&& (nextKind == TokenKind.RightBrace || nextKind == TokenKind.Comma)
					&& braceStack.length > 0 && isObjectInitializerBrace(code, braceStack[braceStack.length - 1],
					blockOpenIdx))
					return {
						edits: [],
						unsafeReason: 'catch variable "$binding" is used in object initializer shorthand'
					};
				// Bare `throw err;` rethrows the caught Exception directly without unwrapping `.message`.
				if (prevKind == TokenKind.Throw
					&& (nextKind == null || nextKind == TokenKind.Semicolon || nextKind == TokenKind.RightBrace)) {
					k++;
					continue;
				}
				edits.push({
					start: code[k].start,
					end: code[k].end,
					text: binding + ".message"
				});
			}
			k++;
		}
		return {edits: edits, unsafeReason: null};
	}

	static function isAssignmentOrMutation(kind:Null<TokenKind>):Bool
		return switch kind {
			case TokenKind.Assign | TokenKind.PlusAssign | TokenKind.MinusAssign | TokenKind.StarAssign
				| TokenKind.SlashAssign | TokenKind.PercentAssign | TokenKind.AndAssign | TokenKind.OrAssign
				| TokenKind.XorAssign | TokenKind.Increment | TokenKind.Decrement:
				true;
			default:
				false;
		};

	/** Whether `{` at `openBraceIdx` is an inner object initializer (`new T { ... }` / `T { ... }`), not a block. */
	static function isObjectInitializerBrace(code:Array<FormatToken>, openBraceIdx:Int,
			catchBlockOpenIdx:Int):Bool {
		if (openBraceIdx <= 0 || openBraceIdx == catchBlockOpenIdx)
			return false;
		var before = FormatTokenTools.syntaxKind(code[openBraceIdx - 1]);
		if (before == TokenKind.Identifier || before == TokenKind.Greater)
			return true;
		if (before == TokenKind.RightParen) {
			var openParen = CatchExceptionLint.matchOpening(code, openBraceIdx - 1, TokenKind.LeftParen,
				TokenKind.RightParen);
			if (openParen <= 0)
				return false;
			return switch FormatTokenTools.syntaxKind(code[openParen - 1]) {
				case TokenKind.If | TokenKind.While | TokenKind.For | TokenKind.Catch | TokenKind.Switch
					| TokenKind.Function:
					false;
				default:
					true;
			};
		}
		return false;
	}

	static function declaresBindingInVar(code:Array<FormatToken>, start:Int, end:Int, binding:String):Bool {
		var expectName = true;
		var parens = 0, brackets = 0, braces = 0;
		for (i in start...end) {
			var k = FormatTokenTools.syntaxKind(code[i]);
			if (parens == 0 && brackets == 0 && braces == 0) {
				if (k == TokenKind.Semicolon)
					return false;
				if (expectName) {
					if (k == TokenKind.Identifier && code[i].text == binding)
						return true;
					expectName = false;
				} else if (k == TokenKind.Comma) {
					expectName = true;
				}
			}
			switch k {
				case TokenKind.LeftParen: parens++;
				case TokenKind.RightParen: parens--;
				case TokenKind.LeftBracket: brackets++;
				case TokenKind.RightBracket: brackets--;
				case TokenKind.LeftBrace: braces++;
				case TokenKind.RightBrace: braces--;
				default:
			}
		}
		return false;
	}

	static function declaresBindingInFor(code:Array<FormatToken>, openParen:Int, end:Int, binding:String):Bool {
		var closeParen = CatchExceptionLint.matchClosing(code, openParen, TokenKind.LeftParen, TokenKind.RightParen);
		if (closeParen < 0 || closeParen >= end)
			return false;
		for (i in openParen + 1...closeParen) {
			var k = FormatTokenTools.syntaxKind(code[i]);
			if (k == TokenKind.In)
				return false;
			if (k == TokenKind.Identifier && code[i].text == binding)
				return true;
		}
		return false;
	}

	static function declaresBindingInFunction(code:Array<FormatToken>, start:Int, end:Int, binding:String):Bool {
		var idx = start;
		if (idx < end && FormatTokenTools.syntaxKind(code[idx]) == TokenKind.Identifier) {
			if (code[idx].text == binding)
				return true;
			idx++;
		}
		// Skip optional `<T>` type parameters.
		if (idx < end && FormatTokenTools.syntaxKind(code[idx]) == TokenKind.Less) {
			var closeAngle = CatchExceptionLint.matchClosing(code, idx, TokenKind.Less, TokenKind.Greater);
			if (closeAngle > idx && closeAngle < end)
				idx = closeAngle + 1;
		}
		if (idx < end && FormatTokenTools.syntaxKind(code[idx]) == TokenKind.LeftParen) {
			var closeParen = CatchExceptionLint.matchClosing(code, idx, TokenKind.LeftParen, TokenKind.RightParen);
			if (closeParen > idx && closeParen < end)
				return hasParamNamed(code, idx + 1, closeParen, binding);
		}
		return false;
	}

	static function hasParamNamed(code:Array<FormatToken>, start:Int, end:Int, binding:String):Bool {
		var expectName = true;
		var parens = 0, brackets = 0, braces = 0;
		for (i in start...end) {
			var k = FormatTokenTools.syntaxKind(code[i]);
			if (parens == 0 && brackets == 0 && braces == 0) {
				if (k == TokenKind.Comma) {
					expectName = true;
					continue;
				}
				if (expectName) {
					if (k == TokenKind.Question || k == TokenKind.At)
						continue;
					if (k == TokenKind.Identifier && code[i].text == "escaping")
						continue;
					if (k == TokenKind.Identifier && code[i].text == binding)
						return true;
					expectName = false;
				}
			}
			switch k {
				case TokenKind.LeftParen: parens++;
				case TokenKind.RightParen: parens--;
				case TokenKind.LeftBracket: brackets++;
				case TokenKind.RightBracket: brackets--;
				case TokenKind.LeftBrace: braces++;
				case TokenKind.RightBrace: braces--;
				default:
			}
		}
		return false;
	}

	static function bindsInCasePattern(code:Array<FormatToken>, start:Int, end:Int, binding:String):Bool {
		var parens = 0, brackets = 0, braces = 0;
		for (i in start...end) {
			var k = FormatTokenTools.syntaxKind(code[i]);
			if (parens == 0 && brackets == 0 && braces == 0) {
				if (k == TokenKind.Colon || k == TokenKind.If)
					return false;
			}
			if (k == TokenKind.Identifier && code[i].text == binding) {
				var prev = i > start ? FormatTokenTools.syntaxKind(code[i - 1]) : null;
				if (prev != TokenKind.Dot)
					return true;
			}
			switch k {
				case TokenKind.LeftParen: parens++;
				case TokenKind.RightParen: parens--;
				case TokenKind.LeftBracket: brackets++;
				case TokenKind.RightBracket: brackets--;
				case TokenKind.LeftBrace: braces++;
				case TokenKind.RightBrace: braces--;
				default:
			}
		}
		return false;
	}

	/**
	 * Scans a single-quoted string literal (`bytes[start...end]`) at UTF-8 byte offsets, rewriting `$binding` and
	 * `${binding}` to `${binding.message}` and refusing complex `${...binding...}` interpolations.
	 */
	static function collectSingleQuotedEdits(bytes:Bytes, start:Int, end:Int,
			binding:String):{
				edits:Array<CatchStringEdit>,
				unsafeReason:Null<String>
			} {
		var edits:Array<CatchStringEdit> = [];
		var pos = start + 1;
		var limit = end - 1;
		while (pos < limit) {
			var ch = bytes.get(pos);
			if (ch == "\\".code) {
				pos += 2;
				continue;
			}
			if (ch != "$".code) {
				pos++;
				continue;
			}
			if (pos + 1 >= limit)
				break;
			var next = bytes.get(pos + 1);
			if (next == "$".code) {
				pos += 2;
				continue;
			}
			if (next == "{".code) {
				var depth = 1;
				var scan = pos + 2;
				while (scan < limit && depth > 0) {
					var c = bytes.get(scan);
					if (c == "\\".code) {
						scan += 2;
						continue;
					}
					if (c == "{".code)
						depth++;
					else if (c == "}".code)
						depth--;
					scan++;
				}
				if (depth != 0)
					break;
				var inner = StringTools.trim(bytes.getString(pos + 2, (scan - 1) - (pos + 2)));
				if (inner == binding) {
					edits.push({
						start: pos,
						end: scan,
						text: "${" + binding + ".message}"
					});
				} else if (containsWholeWord(inner, binding)) {
					return {
						edits: [],
						unsafeReason: 'catch variable "$binding" is used inside a complex string interpolation'
					};
				}
				pos = scan;
				continue;
			}
			if (isIdentStart(next)) {
				var identStart = pos + 1;
				var identEnd = identStart + 1;
				while (identEnd < limit && isIdentPart(bytes.get(identEnd)))
					identEnd++;
				var ident = bytes.getString(identStart, identEnd - identStart);
				if (ident == binding) {
					edits.push({
						start: pos,
						end: identEnd,
						text: "${" + binding + ".message}"
					});
				}
				pos = identEnd;
				continue;
			}
			pos++;
		}
		return {edits: edits, unsafeReason: null};
	}

	static function containsWholeWord(text:String, word:String):Bool {
		var bytes = text.utf8Bytes(), from = text.startIndex();
		while (true) {
			var found = text.find(word, from);
			if (found == null)
				return false;
			var idx = text.slice(text.startIndex(), found).byteLength();
			var beforeOk = idx == 0 || !isIdentPart(bytes.get(idx - 1));
			var afterIdx = idx + word.byteLength();
			var afterOk = afterIdx >= bytes.length || !isIdentPart(bytes.get(afterIdx));
			if (beforeOk && afterOk)
				return true;
			from = text.indexAfter(found);
		}
	}

	static function isIdentStart(c:Null<Int>):Bool
		return c != null && ((c >= "a".code && c <= "z".code) || (c >= "A".code && c <= "Z".code) || c == "_".code);

	static function isIdentPart(c:Null<Int>):Bool
		return isIdentStart(c) || (c != null && c >= "0".code && c <= "9".code);

	static function hasDirectiveInRange(allTokens:Array<FormatToken>, start:Int, end:Int):Bool {
		for (token in allTokens) {
			if (token.start >= end)
				break;
			if (token.start >= start && token.kind == FormatTokenKind.Directive)
				return true;
		}
		return false;
	}
}
