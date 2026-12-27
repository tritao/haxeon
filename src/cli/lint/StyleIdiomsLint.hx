package cli.lint;

import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Token.TokenKind;

/** One text replacement edit produced by a style lint rule. */
typedef StyleEdit = {
	final start:Int;
	final end:Int;
	final text:String;
}

/** One finding produced by a rule in `StyleIdiomsLint`. */
typedef StyleFinding = {
	final start:Int;
	final message:String;
	final edits:Array<StyleEdit>;
}

/**
 * Opt-in syntax style rules with safe `--fix` rewrites:
 * - `single-declarator-per-var`: splits multi-declarator `var a = 1, b = 2;` / `final a = 1, b = 2;` into separate statements
 * - `modern-function-type`: rewrites legacy `Void->R`, `A->R`, `A->B->R` to `() -> R`, `(A) -> R`, `(A, B) -> R`
 * - `prefer-inline-final`: rewrites `static inline var` / `inline static var` to `... final`
 * - `redundant-optional-param`: rewrites `?x:Null<T>` -> `?x:T` and `?x:T = nonNullDefault` -> `x:T = nonNullDefault`
 * - `redundant-same-package-import`: removes `import pkg.Type;` inside `package pkg;`
 * - `redundant-else-after-jump`: removes redundant `else` when the preceding `if` branch unconditionally exits
 */
class StyleIdiomsLint {
	/** `single-declarator-per-var`: flags local `var`/`final` statements declaring 2+ comma-separated bindings. */
	public static function findSingleDeclaratorPerVar(code:Array<FormatToken>, source:String):Array<StyleFinding> {
		var bytes = haxe.io.Bytes.ofString(source);
		var found:Array<StyleFinding> = [];
		var braceDepth = 0;
		var parenDepth = 0;
		var inFunctionBodyDepth:Array<Int> = [];
		var i = 0;
		while (i < code.length) {
			var k = kindOf(code[i]);
			if (k == TokenKind.Function) {
				// Skip to function body `{` if present; track when inside a function body.
				var j = i + 1;
				while (j < code.length && kindOf(code[j]) != TokenKind.LeftBrace
					&& kindOf(code[j]) != TokenKind.Semicolon)
					j++;
				if (j < code.length && kindOf(code[j]) == TokenKind.LeftBrace)
					inFunctionBodyDepth.push(braceDepth + 1);
			} else if (k == TokenKind.LeftBrace) {
				braceDepth++;
			} else if (k == TokenKind.RightBrace) {
				if (inFunctionBodyDepth.length > 0 && inFunctionBodyDepth[inFunctionBodyDepth.length - 1] == braceDepth)
					inFunctionBodyDepth.pop();
				if (braceDepth > 0)
					braceDepth--;
			} else if (k == TokenKind.LeftParen) {
				parenDepth++;
			} else if (k == TokenKind.RightParen) {
				if (parenDepth > 0)
					parenDepth--;
			}
			// Only split local `var`/`final` statements (not class fields or inside parens).
			if ((k == TokenKind.Var || k == TokenKind.Final) && parenDepth == 0 && inFunctionBodyDepth.length > 0
				&& !isFieldModifierBefore(code, i)) {
				var keyword = k == TokenKind.Var ? "var" : "final";
				var commas:Array<Int> = [];
				var dParen = 0, dBracket = 0, dBrace = 0, dAngle = 0;
				var j = i + 1;
				var semi = -1;
				while (j < code.length) {
					var jk = kindOf(code[j]);
					if (jk == TokenKind.LeftParen)
						dParen++;
					else if (jk == TokenKind.RightParen) {
						if (dParen == 0)
							break;
						dParen--;
					} else if (jk == TokenKind.LeftBracket)
						dBracket++;
					else if (jk == TokenKind.RightBracket) {
						if (dBracket == 0)
							break;
						dBracket--;
					} else if (jk == TokenKind.LeftBrace)
						dBrace++;
					else if (jk == TokenKind.RightBrace) {
						if (dBrace == 0)
							break;
						dBrace--;
					} else if (jk == TokenKind.Less && dParen == 0 && dBracket == 0 && dBrace == 0
						&& looksLikeTypeAngleOpen(code, j)) {
						dAngle++;
					} else if (jk == TokenKind.Greater && dAngle > 0 && dParen == 0 && dBracket == 0 && dBrace == 0) {
						dAngle--;
					} else if (jk == TokenKind.Comma && dParen == 0 && dBracket == 0 && dBrace == 0 && dAngle == 0) {
						commas.push(j);
					} else if (jk == TokenKind.Semicolon && dParen == 0 && dBracket == 0 && dBrace == 0) {
						semi = j;
						break;
					}
					j++;
				}
				if (semi > i && commas.length > 0 && commas[commas.length - 1] + 1 < semi) {
					var indent = lineIndentAt(bytes, code[i].start);
					var edits:Array<StyleEdit> = [];
					var valid = true;
					for (cIdx in commas) {
						if (cIdx + 1 >= semi || kindOf(code[cIdx + 1]) != TokenKind.Identifier) {
							valid = false;
							break;
						}
						var between = sliceBytes(bytes, code[cIdx].end, code[cIdx + 1].start);
						if (between.indexOf("//") >= 0 || between.indexOf("/*") >= 0) {
							// Keep any comment between `,` and next identifier intact.
							edits.push({start: code[cIdx].start, end: code[cIdx].end, text: ";"});
							edits.push({start: code[cIdx + 1].start, end: code[cIdx + 1].start, text: '$keyword '});
						} else {
							edits.push({
								start: code[cIdx].start,
								end: code[cIdx + 1].start,
								text: ';\n$indent$keyword '
							});
						}
					}
					if (valid) {
						found.push({
							start: code[i].start,
							message: 'declare one variable per "$keyword" statement instead of ${commas.length + 1} comma-separated declarators',
							edits: edits
						});
					}
					i = semi + 1;
					continue;
				}
			}
			i++;
		}
		return found;
	}

	/** `prefer-inline-final`: flags `static inline var` and `inline static var`. */
	public static function findPreferInlineFinal(code:Array<FormatToken>):Array<StyleFinding> {
		var found:Array<StyleFinding> = [];
		var i = 0;
		while (i + 2 < code.length) {
			var k0 = kindOf(code[i]);
			var k1 = kindOf(code[i + 1]);
			var k2 = kindOf(code[i + 2]);
			if (((k0 == TokenKind.Static && k1 == TokenKind.Inline)
				|| (k0 == TokenKind.Inline && k1 == TokenKind.Static))
				&& k2 == TokenKind.Var) {
				found.push({
					start: code[i + 2].start,
					message: 'use "final" instead of "var" for static inline constant',
					edits: [{start: code[i + 2].start, end: code[i + 2].end, text: "final"}]
				});
				i += 3;
				continue;
			}
			i++;
		}
		return found;
	}

	/** `redundant-optional-param`: flags `?x:Null<T>` and `?x:T = nonNullDefault` in function parameter lists. */
	public static function findRedundantOptionalParam(code:Array<FormatToken>, source:String):Array<StyleFinding> {
		var bytes = haxe.io.Bytes.ofString(source);
		var found:Array<StyleFinding> = [];
		var i = 0;
		var depth = 0;
		var inTypeBody = false;
		var typeImplements = false;
		var pendingTypeHeader = false;
		var pendingImplements = false;
		while (i < code.length) {
			var k = kindOf(code[i]);
			if (depth == 0 && (k == TokenKind.Class || k == TokenKind.Struct || k == TokenKind.Interface
				|| k == TokenKind.Enum || (k == TokenKind.Identifier && code[i].text == "abstract"))) {
				pendingTypeHeader = true;
				pendingImplements = false;
			} else if (pendingTypeHeader && k == TokenKind.Implements) {
				pendingImplements = true;
			} else if (k == TokenKind.LeftBrace) {
				if (depth == 0 && pendingTypeHeader) {
					inTypeBody = true;
					typeImplements = pendingImplements;
					pendingTypeHeader = false;
				}
				depth++;
			} else if (k == TokenKind.RightBrace) {
				if (depth > 0)
					depth--;
				if (depth == 0) {
					inTypeBody = false;
					typeImplements = false;
				}
			} else if (k == TokenKind.Function) {
				// Find parameter `(`.
				var p = i + 1;
				var isConstructor = false;
				if (p < code.length && (kindOf(code[p]) == TokenKind.Identifier || kindOf(code[p]) == TokenKind.New)) {
					isConstructor = kindOf(code[p]) == TokenKind.New;
					p++;
				}
				if (p < code.length && kindOf(code[p]) == TokenKind.Less) {
					var closeAngle = matchAngle(code, p);
					if (closeAngle > p)
						p = closeAngle + 1;
				}
				if (p < code.length && kindOf(code[p]) == TokenKind.LeftParen) {
					var closeParen = matchClosing(code, p, TokenKind.LeftParen, TokenKind.RightParen);
					if (closeParen > p) {
						var isLocal = (inTypeBody && depth > 1) || (!inTypeBody && depth > 0);
						var isStatic = hasModifierBefore(code, i, TokenKind.Static);
						var isInterfaceMethod = inTypeBody && depth == 1 && typeImplements && !isStatic
							&& !isConstructor;
						scanParamList(code, bytes, p + 1, closeParen, !isLocal && !isInterfaceMethod, found);
						i = closeParen + 1;
						continue;
					}
				}
			}
			i++;
		}
		return found;
	}

	static function hasModifierBefore(code:Array<FormatToken>, fnIdx:Int, mod:TokenKind):Bool {
		var j = fnIdx - 1;
		while (j >= 0) {
			var k = kindOf(code[j]);
			if (k == mod)
				return true;
			if (k == TokenKind.Public || k == TokenKind.Private || k == TokenKind.Static || k == TokenKind.Inline
				|| (k == TokenKind.Identifier && (code[j].text == "internal" || code[j].text == "abstract"
				|| code[j].text == "async" || code[j].text == "override" || code[j].text == "dynamic"
				|| code[j].text == "extern"))) {
				j--;
				continue;
			}
			break;
		}
		return false;
	}

	static function scanParamList(code:Array<FormatToken>, bytes:haxe.io.Bytes, start:Int, end:Int,
			allowDropQuestion:Bool, found:Array<StyleFinding>):Void {
		var idx = start;
		while (idx < end) {
			// Skip metadata on parameter.
			while (idx < end && kindOf(code[idx]) == TokenKind.At) {
				idx++;
				if (idx < end && kindOf(code[idx]) == TokenKind.Colon)
					idx++;
				if (idx < end && kindOf(code[idx]) == TokenKind.Identifier)
					idx++;
				if (idx < end && kindOf(code[idx]) == TokenKind.LeftParen) {
					var cp = matchClosing(code, idx, TokenKind.LeftParen, TokenKind.RightParen);
					if (cp > idx)
						idx = cp + 1;
				}
			}
			// Find end of this parameter (top-level comma or `end`).
			var paramStart = idx;
			var paramEnd = idx;
			var dP = 0, dB = 0, dBr = 0, dA = 0;
			while (paramEnd < end) {
				var k = kindOf(code[paramEnd]);
				if (k == TokenKind.LeftParen) dP++;
				else if (k == TokenKind.RightParen) dP--;
				else if (k == TokenKind.LeftBracket) dB++;
				else if (k == TokenKind.RightBracket) dB--;
				else if (k == TokenKind.LeftBrace) dBr++;
				else if (k == TokenKind.RightBrace) dBr--;
				else if (k == TokenKind.Less && dP == 0 && dB == 0 && dBr == 0) dA++;
				else if (k == TokenKind.Greater && dA > 0 && dP == 0 && dB == 0 && dBr == 0) dA--;
				else if (k == TokenKind.Comma && dP == 0 && dB == 0 && dBr == 0 && dA == 0) break;
				paramEnd++;
			}
			// Skip visibility/final modifiers (constructor params).
			var q = paramStart;
			while (q < paramEnd && (kindOf(code[q]) == TokenKind.Public || kindOf(code[q]) == TokenKind.Private
				|| kindOf(code[q]) == TokenKind.Final || kindOf(code[q]) == TokenKind.Var))
				q++;
			if (q < paramEnd && kindOf(code[q]) == TokenKind.Question && q + 1 < paramEnd
				&& kindOf(code[q + 1]) == TokenKind.Identifier) {
				var name = code[q + 1].text;
				// Find top-level `:` and `=` within [q+2, paramEnd).
				var colonIdx = -1, assignIdx = -1;
				var dp = 0, db = 0, dbr = 0, da = 0;
				for (t in q + 2...paramEnd) {
					var tk = kindOf(code[t]);
					if (tk == TokenKind.LeftParen) dp++;
					else if (tk == TokenKind.RightParen) dp--;
					else if (tk == TokenKind.LeftBracket) db++;
					else if (tk == TokenKind.RightBracket) db--;
					else if (tk == TokenKind.LeftBrace) dbr++;
					else if (tk == TokenKind.RightBrace) dbr--;
					else if (tk == TokenKind.Less && dp == 0 && db == 0 && dbr == 0) da++;
					else if (tk == TokenKind.Greater && da > 0 && dp == 0 && db == 0 && dbr == 0) da--;
					else if (dp == 0 && db == 0 && dbr == 0 && da == 0) {
						if (tk == TokenKind.Colon && colonIdx < 0)
							colonIdx = t;
						else if (tk == TokenKind.Assign && assignIdx < 0)
							assignIdx = t;
					}
				}
				// Case 1: `?x:Null<T>` (no default, or with `= null`).
				if (colonIdx > 0 && colonIdx + 2 < paramEnd && kindOf(code[colonIdx + 1]) == TokenKind.Identifier
					&& code[colonIdx + 1].text == "Null" && kindOf(code[colonIdx + 2]) == TokenKind.Less) {
					var closeNull = matchAngle(code, colonIdx + 2);
					var typeEnd = assignIdx > 0 ? assignIdx : paramEnd;
					if (closeNull == typeEnd - 1 && closeNull > colonIdx + 3) {
						var innerType = sliceBytes(bytes, code[colonIdx + 3].start, code[closeNull - 1].end);
						found.push({
							start: code[q].start,
							message: 'redundant Null<...> on optional parameter "?$name:Null<$innerType>"; write "?$name:$innerType"',
							edits: [{
								start: code[colonIdx + 1].start,
								end: code[closeNull].end,
								text: innerType
							}]
						});
					}
				} else if (allowDropQuestion && assignIdx > 0 && assignIdx + 1 < paramEnd
					&& code[assignIdx + 1].text != "null") {
					// Case 2: `?x:T = nonNullDefault` -> `x:T = nonNullDefault`
					found.push({
						start: code[q].start,
						message: 'redundant "?" on parameter "$name" that already has a default value',
						edits: [{start: code[q].start, end: code[q].end, text: ""}]
					});
				}
			}
			idx = paramEnd + 1;
		}
	}

	/**
	 * `modern-function-type`: flags legacy Haxe 3 arrow function types (`Void->R`, `A->R`, `A->B->R`) in type
	 * annotations and rewrites them to parenthesized syntax (`() -> R`, `(A) -> R`, `(A, B) -> R`).
	 */
	public static function findModernFunctionType(code:Array<FormatToken>, source:String):Array<StyleFinding> {
		var bytes = haxe.io.Bytes.ofString(source);
		var found:Array<StyleFinding> = [];
		var i = 0;
		while (i < code.length) {
			if (kindOf(code[i]) == TokenKind.Arrow && i > 0 && i + 1 < code.length) {
				// Modern function types and parenthesized lambdas already have `)` before `->`.
				// Single-param lambdas like `x -> expr` have a lowercase identifier before `->` in expression context.
				// Check if this `->` is inside a type position by finding the start of the arrow chain.
				var chain = parseLegacyArrowType(code, i);
				if (chain != null) {
					var raw = sliceBytes(bytes, code[chain.start].start, code[chain.end].end);
					if (raw.indexOf("//") < 0 && raw.indexOf("/*") < 0) {
						var paramTexts:Array<String> = [];
						for (part in chain.params) {
							var text = sliceBytes(bytes, code[part.start].start, code[part.end].end);
							if (chain.params.length == 1 && text == "Void")
								continue;
							paramTexts.push(text);
						}
						var retText = sliceBytes(bytes, code[chain.retStart].start, code[chain.retEnd].end);
						var replacement = '(${paramTexts.join(", ")}) -> $retText';
						found.push({
							start: code[chain.start].start,
							message: 'legacy function type "$raw" is written "$replacement"',
							edits: [{
								start: code[chain.start].start,
								end: code[chain.end].end,
								text: replacement
							}]
						});
						i = chain.end + 1;
						continue;
					}
				}
			}
			i++;
		}
		return found;
	}

	static function parseLegacyArrowType(code:Array<FormatToken>, firstArrow:Int):Null<{
		start:Int,
		end:Int,
		params:Array<{start:Int, end:Int}>,
		retStart:Int,
		retEnd:Int
	}> {
		// Left operand of the first `->` must end a type atom (NOT `)` — modern syntax uses `(...) ->`).
		var leftEnd = firstArrow - 1;
		if (kindOf(code[leftEnd]) == TokenKind.RightParen)
			return null;
		var leftStart = walkBackTypeAtom(code, leftEnd);
		if (leftStart < 0)
			return null;
		// Verify the token before `leftStart` puts us unambiguously in a type position (`:`, `<`, `,` inside `<...>` or `typedef T =`).
		if (!isTypePositionBefore(code, leftStart))
			return null;
		// Must look like a type name (uppercase, Void, Int, Float, Bool, String, `?Type`, or `pkg.Type`), never a lowercase lambda param `x ->`.
		if (!startsLikeTypeAtom(code, leftStart, leftEnd))
			return null;
		var parts:Array<{start:Int, end:Int}> = [{start: leftStart, end: leftEnd}];
		var cursor = firstArrow;
		while (cursor < code.length && kindOf(code[cursor]) == TokenKind.Arrow) {
			var nextStart = cursor + 1;
			if (nextStart >= code.length)
				return null;
			var nextEnd = walkForwardTypeAtom(code, nextStart);
			if (nextEnd < 0)
				return null;
			parts.push({start: nextStart, end: nextEnd});
			cursor = nextEnd + 1;
		}
		if (parts.length < 2)
			return null;
		var ret = parts.pop();
		if (ret == null)
			return null;
		return {
			start: leftStart,
			end: ret.end,
			params: parts,
			retStart: ret.start,
			retEnd: ret.end
		};
	}

	static function walkBackTypeAtom(code:Array<FormatToken>, end:Int):Int {
		var cur = end;
		if (kindOf(code[cur]) == TokenKind.Greater) {
			var open = matchAngleBack(code, cur);
			if (open <= 0)
				return -1;
			cur = open - 1;
		}
		if (!isTypeHeadToken(code[cur]))
			return -1;
		// Walk back through dotted package path `a.b.Type`.
		while (cur >= 2 && kindOf(code[cur - 1]) == TokenKind.Dot && kindOf(code[cur - 2]) == TokenKind.Identifier)
			cur -= 2;
		// Optional `?Type` in legacy function types.
		if (cur > 0 && kindOf(code[cur - 1]) == TokenKind.Question)
			cur--;
		return cur;
	}

	static function walkForwardTypeAtom(code:Array<FormatToken>, start:Int):Int {
		var cur = start;
		if (kindOf(code[cur]) == TokenKind.Question)
			cur++;
		if (cur >= code.length)
			return -1;
		if (kindOf(code[cur]) == TokenKind.LeftBrace) {
			return matchClosing(code, cur, TokenKind.LeftBrace, TokenKind.RightBrace);
		}
		if (kindOf(code[cur]) == TokenKind.LeftParen) {
			return matchClosing(code, cur, TokenKind.LeftParen, TokenKind.RightParen);
		}
		if (!isTypeHeadToken(code[cur]))
			return -1;
		while (cur + 2 < code.length && kindOf(code[cur + 1]) == TokenKind.Dot
			&& kindOf(code[cur + 2]) == TokenKind.Identifier)
			cur += 2;
		if (cur + 1 < code.length && kindOf(code[cur + 1]) == TokenKind.Less) {
			var close = matchAngle(code, cur + 1);
			if (close < 0)
				return -1;
			cur = close;
		}
		return cur;
	}

	static function isTypeHeadToken(token:FormatToken):Bool
		return switch kindOf(token) {
			case TokenKind.Identifier | TokenKind.Void | TokenKind.TypeInt | TokenKind.TypeFloat
				| TokenKind.TypeBool | TokenKind.TypeString:
				true;
			default:
				false;
		};

	static function startsLikeTypeAtom(code:Array<FormatToken>, start:Int, end:Int):Bool {
		var s = kindOf(code[start]) == TokenKind.Question ? start + 1 : start;
		if (s > end)
			return false;
		switch kindOf(code[s]) {
			case TokenKind.Void | TokenKind.TypeInt | TokenKind.TypeFloat | TokenKind.TypeBool
				| TokenKind.TypeString:
				return true;
			case TokenKind.Identifier:
				// Check the final identifier before any `<...>` is capitalized (e.g. `T`, `String`, `std.Result`).
				var head = s;
				while (head + 2 <= end && kindOf(code[head + 1]) == TokenKind.Dot
					&& kindOf(code[head + 2]) == TokenKind.Identifier)
					head += 2;
				var text = code[head].text;
				if (text.length == 0)
					return false;
				var ch = text.charCodeAt(0);
				return ch != null && ch >= "A".code && ch <= "Z".code;
			default:
				return false;
		}
	}

	static function isTypePositionBefore(code:Array<FormatToken>, pos:Int):Bool {
		if (pos <= 0)
			return false;
		var prev = kindOf(code[pos - 1]);
		if (prev == TokenKind.Colon) {
			// Ensure this `:` isn't a ternary or `case` colon: check token before `:` isn't a literal/expression end
			// that could be a case pattern (`case Foo: Bar -> ...`) or object literal (`{f: x -> ...}`).
			// If `:` is after `)` (function return type) or an identifier in param/var/field decl, it's a type colon.
			if (pos >= 2) {
				var beforeColon = kindOf(code[pos - 2]);
				if (beforeColon == TokenKind.RightParen)
					return true;
				if (beforeColon == TokenKind.Identifier) {
					// Avoid `{ field: A -> B }`? In Haxe `{ field: ... }` an uppercase type wouldn't be a lambda param anyway,
					// and `startsLikeTypeAtom` already rejected lowercase lambda params!
					return true;
				}
			}
			return false;
		}
		if (prev == TokenKind.Less)
			return true;
		if (prev == TokenKind.Assign && pos >= 3 && kindOf(code[pos - 3]) == TokenKind.Typedef)
			return true;
		return false;
	}

	/** `redundant-same-package-import`: flags `import pkg.Type;` when inside `package pkg;` and `Type.hx` defines a single non-enum type. */
	public static function findRedundantSamePackageImports(code:Array<FormatToken>, source:String,
			?filePath:String):Array<StyleFinding> {
		var found:Array<StyleFinding> = [];
		var i = 0;
		var pkg:Null<String> = null;
		// Read `package a.b;` header.
		if (i < code.length && kindOf(code[i]) == TokenKind.Package) {
			i++;
			var parts:Array<String> = [];
			while (i < code.length && kindOf(code[i]) != TokenKind.Semicolon) {
				if (kindOf(code[i]) == TokenKind.Identifier)
					parts.push(code[i].text);
				i++;
			}
			if (i < code.length && kindOf(code[i]) == TokenKind.Semicolon)
				i++;
			if (parts.length > 0)
				pkg = parts.join(".");
		}
		if (pkg == null)
			return found;
		var prefix = pkg + ".";
		var dir = filePath != null ? haxe.io.Path.directory(filePath) : null;
		var fileExistsOnDisk = filePath != null && sys.FileSystem.exists(filePath);
		while (i < code.length) {
			var k = kindOf(code[i]);
			if (k == TokenKind.Import) {
				var startOffset = code[i].start;
				var j = i + 1;
				var segs:Array<String> = [];
				var hasAlias = false;
				var hasStar = false;
				while (j < code.length && kindOf(code[j]) != TokenKind.Semicolon) {
					var jk = kindOf(code[j]);
					if (jk == TokenKind.In || (jk == TokenKind.Identifier && code[j].text == "as"))
						hasAlias = true;
					else if (jk == TokenKind.Star)
						hasStar = true;
					else if (jk == TokenKind.Identifier)
						segs.push(code[j].text);
					j++;
				}
				if (j < code.length && kindOf(code[j]) == TokenKind.Semicolon) {
					var full = segs.join(".");
					if (!hasAlias && !hasStar && StringTools.startsWith(full, prefix)) {
						var rest = full.substr(prefix.length);
						// Exactly one segment after package (top-level type in same package, not `pkg.Mod.SubType`).
						if (rest.length > 0 && rest.indexOf(".") < 0) {
							var firstCh = rest.charCodeAt(0);
							if (firstCh != null && firstCh >= "A".code && firstCh <= "Z".code) {
								var safe = true;
								if (dir != null) {
									var sibling = haxe.io.Path.join([dir, rest + ".hx"]);
									if (sys.FileSystem.exists(sibling))
										safe = isSafeSingleTypeModule(sibling);
									else if (fileExistsOnDisk)
										safe = false;
								}
								if (safe) {
									found.push({
										start: startOffset,
										message: 'redundant import "$full" from current package "$pkg"',
										edits: [{start: startOffset, end: code[j].end, text: ""}]
									});
								}
							}
						}
					}
					i = j + 1;
					continue;
				}
			} else if (k == TokenKind.Class || k == TokenKind.Interface || k == TokenKind.Enum
				|| k == TokenKind.Typedef || k == TokenKind.Struct || k == TokenKind.Function) {
				break;
			}
			i++;
		}
		return found;
	}

	/**
	 * Returns true iff `siblingPath` declares exactly one top-level non-enum type (no secondary types,
	 * no enum constructors, and no module-level functions/vars whose unqualified names depend on `import pkg.Mod;`).
	 */
	static function isSafeSingleTypeModule(siblingPath:String):Bool {
		var src:String;
		var tokens:Array<FormatToken>;
		try {
			src = sys.io.File.getContent(siblingPath);
			tokens = FormatTokenTools.code(siblingPath, src);
		} catch (_:haxe.Exception) {
			return false;
		}
		var declCount = 0;
		var depth = 0;
		for (t in tokens) {
			var k = kindOf(t);
			if (k == TokenKind.LeftBrace) {
				depth++;
			} else if (k == TokenKind.RightBrace) {
				if (depth > 0)
					depth--;
			} else if (depth == 0) {
				if (k == TokenKind.Enum || k == TokenKind.Function || k == TokenKind.Var || k == TokenKind.Final)
					return false;
				if (k == TokenKind.Class || k == TokenKind.Interface || k == TokenKind.Typedef
					|| k == TokenKind.Struct || (k == TokenKind.Identifier && t.text == "abstract")) {
					declCount++;
					if (declCount > 1)
						return false;
				}
			}
		}
		return declCount == 1;
	}

	/**
	 * `redundant-qualified-name`: flags fully-qualified references (`pkg.Type`) when `Type` is already imported in the
	 * same file without an alias and is not declared locally with the same short name.
	 */
	public static function findRedundantQualifiedNames(code:Array<FormatToken>, source:String):Array<StyleFinding> {
		var found:Array<StyleFinding> = [];
		// 1. Collect non-aliased, non-wildcard imports: fullPath -> shortName, plus count shortName collisions.
		var importedPaths:Map<String, String> = [];
		var shortCounts:Map<String, Int> = [];
		var i = 0;
		var bodyStart = 0;
		while (i < code.length) {
			var k = kindOf(code[i]);
			if (k == TokenKind.Package) {
				while (i < code.length && kindOf(code[i]) != TokenKind.Semicolon)
					i++;
				if (i < code.length)
					i++;
				bodyStart = i;
				continue;
			}
			if (k == TokenKind.Import) {
				var j = i + 1;
				var segs:Array<String> = [];
				var hasAlias = false;
				var hasStar = false;
				while (j < code.length && kindOf(code[j]) != TokenKind.Semicolon) {
					var jk = kindOf(code[j]);
					if (jk == TokenKind.In || (jk == TokenKind.Identifier && code[j].text == "as"))
						hasAlias = true;
					else if (jk == TokenKind.Star)
						hasStar = true;
					else if (jk == TokenKind.Identifier)
						segs.push(code[j].text);
					j++;
				}
				if (!hasAlias && !hasStar && segs.length >= 2) {
					var last = segs[segs.length - 1];
					var ch = last.length > 0 ? last.charCodeAt(0) : null;
					if (ch != null && ch >= "A".code && ch <= "Z".code) {
						var full = segs.join(".");
						if (!importedPaths.exists(full)) {
							importedPaths.set(full, last);
							shortCounts.set(last, (shortCounts.get(last) ?? 0) + 1);
						}
					}
				}
				i = j + 1;
				bodyStart = i;
				continue;
			}
			if (k == TokenKind.Identifier && code[i].text == "using") {
				while (i < code.length && kindOf(code[i]) != TokenKind.Semicolon)
					i++;
				if (i < code.length)
					i++;
				bodyStart = i;
				continue;
			}
			break;
		}
		if (!importedPaths.keys().hasNext())
			return found;

		// Exclude any short name that collides with another import or a locally declared type.
		var blocked:Map<String, Bool> = [];
		for (shortName in shortCounts.keys())
			if ((shortCounts.get(shortName) ?? 0) > 1)
				blocked.set(shortName, true);
		for (idx in bodyStart...code.length - 1) {
			var k = kindOf(code[idx]);
			if ((k == TokenKind.Class || k == TokenKind.Interface || k == TokenKind.Enum || k == TokenKind.Typedef
				|| k == TokenKind.Struct) && kindOf(code[idx + 1]) == TokenKind.Identifier)
				blocked.set(code[idx + 1].text, true);
		}

		// Map first segment -> list of matching {segs, full, shortName}.
		var byFirst:Map<String, Array<{segs:Array<String>, full:String, shortName:String}>> = [];
		for (full in importedPaths.keys()) {
			var shortName = importedPaths.get(full);
			if (shortName == null || blocked.exists(shortName))
				continue;
			var segs = full.split(".");
			var list = byFirst.get(segs[0]);
			if (list == null) {
				list = [];
				byFirst.set(segs[0], list);
			}
			list.push({segs: segs, full: full, shortName: shortName});
		}
		// Match longest paths first so `a.b.Mod.Sub` beats `a.b.Mod`.
		for (list in byFirst)
			list.sort((a, b) -> b.segs.length - a.segs.length);

		// 2. Scan tokens after the import block for matching `seg0.seg1...Type` chains.
		var pos = bodyStart;
		while (pos < code.length) {
			// Skip `@:meta(...)` / `@meta(...)` annotations (metadata paths like `@:allow(pkg.Type)` must stay qualified).
			if (kindOf(code[pos]) == TokenKind.At) {
				pos++;
				if (pos < code.length && kindOf(code[pos]) == TokenKind.Colon)
					pos++;
				if (pos < code.length && kindOf(code[pos]) == TokenKind.Identifier)
					pos++;
				if (pos < code.length && kindOf(code[pos]) == TokenKind.LeftParen) {
					var closeMeta = matchClosing(code, pos, TokenKind.LeftParen, TokenKind.RightParen);
					if (closeMeta > pos)
						pos = closeMeta + 1;
				}
				continue;
			}
			if (kindOf(code[pos]) == TokenKind.Identifier) {
				// Skip if preceded by `.` or `?.` or `import`/`package`.
				var prevK = pos > 0 ? kindOf(code[pos - 1]) : null;
				if (prevK != TokenKind.Dot && prevK != TokenKind.QuestionDot && prevK != TokenKind.Import
					&& prevK != TokenKind.Package) {
					var candidates = byFirst.get(code[pos].text);
					if (candidates != null) {
						var matched = false;
						for (cand in candidates) {
							var n = cand.segs.length;
							var endIdx = pos + (n - 1) * 2;
							if (endIdx >= code.length)
								continue;
							var ok = true;
							for (s in 0...n) {
								if (kindOf(code[pos + s * 2]) != TokenKind.Identifier
									|| code[pos + s * 2].text != cand.segs[s]) {
									ok = false;
									break;
								}
								if (s + 1 < n && kindOf(code[pos + s * 2 + 1]) != TokenKind.Dot) {
									ok = false;
									break;
								}
							}
							// Skip `pkg.Mod.SubType` (where `SubType` is a PascalCase secondary type on `Mod`,
							// since `Mod.SubType` without its package fails with E2001 Missing module).
							if (ok && endIdx + 2 < code.length && kindOf(code[endIdx + 1]) == TokenKind.Dot
								&& kindOf(code[endIdx + 2]) == TokenKind.Identifier
								&& isPascalCaseIdent(code[endIdx + 2].text)) {
								ok = false;
							}
							if (ok) {
								var startOff = code[pos].start;
								var endOff = code[endIdx].end;
								found.push({
									start: startOff,
									message: 'redundant qualification "${cand.full}"; "${cand.shortName}" is already imported',
									edits: [{start: startOff, end: endOff, text: cand.shortName}]
								});
								pos = endIdx + 1;
								matched = true;
								break;
							}
						}
						if (matched)
							continue;
					}
				}
			}
			pos++;
		}
		return found;
	}

	static function isPascalCaseIdent(text:String):Bool {
		if (text.length < 2)
			return false;
		var c0 = StringTools.fastCodeAt(text, 0);
		var c1 = StringTools.fastCodeAt(text, 1);
		return c0 >= "A".code && c0 <= "Z".code && c1 >= "a".code && c1 <= "z".code;
	}

	/**
	 * `redundant-else-after-jump`: flags `if (cond) { ... return/throw/continue/break; } else { ... }` (or `else if`)
	 * in statement position.
	 */
	public static function findRedundantElseAfterJump(code:Array<FormatToken>, source:String):Array<StyleFinding> {
		var bytes = haxe.io.Bytes.ofString(source);
		var found:Array<StyleFinding> = [];
		var i = 0;
		while (i < code.length) {
			if (kindOf(code[i]) == TokenKind.If && i + 1 < code.length && kindOf(code[i + 1]) == TokenKind.LeftParen
				&& isStatementPosition(code, i)) {
				var closeParen = matchClosing(code, i + 1, TokenKind.LeftParen, TokenKind.RightParen);
				if (closeParen > i + 1 && closeParen + 1 < code.length) {
					var bodyStart = closeParen + 1;
					var afterThen = -1;
					var jumps = false;
					if (kindOf(code[bodyStart]) == TokenKind.LeftBrace) {
						var closeBrace = matchClosing(code, bodyStart, TokenKind.LeftBrace, TokenKind.RightBrace);
						if (closeBrace > bodyStart) {
							jumps = blockEndsWithJump(code, bodyStart + 1, closeBrace);
							afterThen = closeBrace + 1;
						}
					} else if (isJumpKeyword(kindOf(code[bodyStart]))
						&& !(kindOf(code[bodyStart]) == TokenKind.Return && bodyStart + 1 < code.length
						&& kindOf(code[bodyStart + 1]) == TokenKind.If)) {
						var semi = findStatementEnd(code, bodyStart);
						if (semi > bodyStart) {
							jumps = true;
							afterThen = semi + 1;
						}
					}
					if (jumps && afterThen > 0 && afterThen < code.length && kindOf(code[afterThen]) == TokenKind.Else
						&& afterThen + 1 < code.length) {
						var elseTok = code[afterThen];
						var nextAfterElse = afterThen + 1;
						if (kindOf(code[nextAfterElse]) == TokenKind.If) {
							// `else if (...)` -> `if (...)`
							var between = sliceBytes(bytes, code[afterThen - 1].end, code[nextAfterElse].start);
							if (between.indexOf("//") < 0 && between.indexOf("/*") < 0) {
								var indent = lineIndentAt(bytes, code[i].start);
								found.push({
									start: elseTok.start,
									message: 'redundant "else" after jump statement; write a separate "if"',
									edits: [{
										start: code[afterThen - 1].end,
										end: code[nextAfterElse].start,
										text: '\n$indent'
									}]
								});
							}
						} else if (kindOf(code[nextAfterElse]) == TokenKind.LeftBrace) {
							var elseClose = matchClosing(code, nextAfterElse, TokenKind.LeftBrace,
								TokenKind.RightBrace);
							if (elseClose > nextAfterElse) {
								var between = sliceBytes(bytes, code[afterThen - 1].end, code[nextAfterElse].end);
								if (between.indexOf("//") < 0 && between.indexOf("/*") < 0) {
									var innerStart = nextAfterElse + 1;
									var inner = innerStart < elseClose
										? StringTools.trim(sliceBytes(bytes, code[innerStart].start,
										code[elseClose - 1].end)) : "";
									var indent = lineIndentAt(bytes, code[i].start);
									found.push({
										start: elseTok.start,
										message: 'redundant "else" block after jump statement; unnest it',
										edits: [{
											start: code[afterThen - 1].end,
											end: code[elseClose].end,
											text: inner.length > 0 ? '\n$indent$inner' : ""
										}]
									});
								}
							}
						}
					}
				}
			}
			i++;
		}
		return found;
	}

	static function isStatementPosition(code:Array<FormatToken>, ifIdx:Int):Bool {
		if (ifIdx == 0)
			return true;
		return switch kindOf(code[ifIdx - 1]) {
			case TokenKind.Semicolon | TokenKind.LeftBrace | TokenKind.RightBrace | TokenKind.Colon:
				// Avoid `case X: var y = if ...` (already caught because `=` would be `ifIdx - 1`).
				true;
			default:
				false;
		};
	}

	static function isJumpKeyword(k:Null<TokenKind>):Bool
		return k == TokenKind.Return || k == TokenKind.Throw || k == TokenKind.Continue || k == TokenKind.Break;

	static function blockEndsWithJump(code:Array<FormatToken>, start:Int, end:Int):Bool {
		if (start >= end)
			return false;
		// Walk top-level statements inside the block and check the last one starts with return/throw/continue/break.
		var lastStmtStart = start;
		var depth = 0;
		var i = start;
		while (i < end) {
			var k = kindOf(code[i]);
			if (k == TokenKind.LeftParen || k == TokenKind.LeftBrace || k == TokenKind.LeftBracket)
				depth++;
			else if (k == TokenKind.RightParen || k == TokenKind.RightBrace || k == TokenKind.RightBracket) {
				depth--;
				if (depth == 0 && k == TokenKind.RightBrace && i + 1 < end && kindOf(code[i + 1]) != TokenKind.Else
					&& kindOf(code[i + 1]) != TokenKind.Catch && kindOf(code[i + 1]) != TokenKind.Semicolon)
					lastStmtStart = i + 1;
			} else if (depth == 0 && k == TokenKind.Semicolon && i + 1 < end) {
				lastStmtStart = i + 1;
			}
			i++;
		}
		return isJumpKeyword(kindOf(code[lastStmtStart]));
	}

	static function findStatementEnd(code:Array<FormatToken>, start:Int):Int {
		var depth = 0;
		for (i in start...code.length) {
			var k = kindOf(code[i]);
			if (k == TokenKind.LeftParen || k == TokenKind.LeftBrace || k == TokenKind.LeftBracket)
				depth++;
			else if (k == TokenKind.RightParen || k == TokenKind.RightBrace || k == TokenKind.RightBracket) {
				if (depth == 0)
					return -1;
				depth--;
			} else if (depth == 0 && k == TokenKind.Semicolon)
				return i;
		}
		return -1;
	}

	static function isFieldModifierBefore(code:Array<FormatToken>, pos:Int):Bool {
		if (pos <= 0)
			return false;
		return switch kindOf(code[pos - 1]) {
			case TokenKind.Public | TokenKind.Private | TokenKind.Static | TokenKind.Inline | TokenKind.Final:
				true;
			default:
				false;
		};
	}

	static function looksLikeTypeAngleOpen(code:Array<FormatToken>, pos:Int):Bool {
		if (pos <= 0 || kindOf(code[pos - 1]) != TokenKind.Identifier)
			return false;
		var text = code[pos - 1].text;
		if (text.length == 0)
			return false;
		var ch = text.charCodeAt(0);
		return ch != null && ch >= "A".code && ch <= "Z".code;
	}

	static function matchClosing(code:Array<FormatToken>, open:Int, openKind:TokenKind, closeKind:TokenKind):Int {
		var depth = 0;
		for (idx in open...code.length) {
			var k = kindOf(code[idx]);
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

	static function matchAngle(code:Array<FormatToken>, open:Int):Int {
		var depth = 0;
		for (idx in open...code.length) {
			var k = kindOf(code[idx]);
			if (k == TokenKind.Less)
				depth++;
			else if (k == TokenKind.Greater) {
				depth--;
				if (depth == 0)
					return idx;
			} else if (k == TokenKind.Semicolon || k == TokenKind.LeftBrace)
				return -1;
		}
		return -1;
	}

	static function matchAngleBack(code:Array<FormatToken>, close:Int):Int {
		var depth = 0;
		var idx = close;
		while (idx >= 0) {
			var k = kindOf(code[idx]);
			if (k == TokenKind.Greater)
				depth++;
			else if (k == TokenKind.Less) {
				depth--;
				if (depth == 0)
					return idx;
			} else if (k == TokenKind.Semicolon || k == TokenKind.LeftBrace || k == TokenKind.RightBrace)
				return -1;
			idx--;
		}
		return -1;
	}

	static function lineIndentAt(bytes:haxe.io.Bytes, offset:Int):String {
		var lineStart = offset;
		while (lineStart > 0 && bytes.get(lineStart - 1) != "\n".code)
			lineStart--;
		var end = lineStart;
		while (end < offset && (bytes.get(end) == " ".code || bytes.get(end) == "\t".code))
			end++;
		return end > lineStart ? bytes.getString(lineStart, end - lineStart) : "";
	}

	static function sliceBytes(bytes:haxe.io.Bytes, start:Int, end:Int):String
		return end > start && start >= 0 && end <= bytes.length ? bytes.getString(start, end - start) : "";

	static function kindOf(token:FormatToken):Null<TokenKind>
		return FormatTokenTools.codeKind(token);
}
