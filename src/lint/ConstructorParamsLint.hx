package lint;

import compiler.core.Source.SourceFile;
import compiler.formatter.FormatScanner;
import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.service.SourceEdits;
import compiler.syntax.Token.TokenKind;
import std.bytes.Bytes;

/** One foldable field + constructor assignment pair found by rule `constructor-params`. */
typedef ConstructorParamCandidate = {
	final start:Int;
	final field:String;
	final suggestion:String;
	final fieldStart:Int;
	final fieldEnd:Int;
	final assignStart:Int;
	final assignEnd:Int;
	final paramInsertOffset:Int;
	final modifiersPrefix:String;
}

private typedef PlainField = {
	final name:String;
	final firstToken:Int;
	final endToken:Int;
	final modifiersText:String;
	final typeTokens:Array<FormatToken>;
}

private typedef CtorParam = {
	final name:String;
	final nameToken:Int;
	final typeTokens:Array<FormatToken>;
}

private typedef CtorInfo = {
	final params:Array<CtorParam>;
	final bodyOpen:Int;
	final bodyClose:Int;
}

/**
 * Opt-in syntax lint rule `constructor-params`: detects simple field + constructor assignment boilerplate in `class`
 * and `struct` declarations where a plain field (`public final x:T;`, `public var x:T;`, `public private(set) var x:T;`,
 * `private final x:T;`, etc. with no initializer, metadata, or doc comment) is directly assigned in `function new` via
 * `this.x = x;` from a parameter with the same name and type.
 *
 * `--fix` folds the field declaration and `this.x = x;` statement into the constructor parameter (`public final x:T`),
 * skipping non-trivial cases (`extern`, `abstract`, conditional `#if`, doc comments, metadata, mismatched types,
 * multiple constructors, or complex/conditional assignments).
 */
class ConstructorParamsLint {
	public static function find(path:String, source:String, code:Array<FormatToken>,
			?allTokens:Array<FormatToken>):Array<ConstructorParamCandidate> {
		var bytes = Bytes.ofString(source);
		var tokens = allTokens != null ? allTokens : new FormatScanner(new SourceFile(path, source)).scan();
		var found:Array<ConstructorParamCandidate> = [];
		var index = 0;
		while (index < code.length) {
			var kind = FormatTokenTools.syntaxKind(code[index]);
			if (kind == TokenKind.Interface || kind == TokenKind.Enum) {
				var open = findTypeBodyOpen(code, index + 1);
				if (open >= 0) {
					var close = matchClosing(code, open, TokenKind.LeftBrace, TokenKind.RightBrace);
					if (close >= 0) {
						index = close + 1;
						continue;
					}
				}
				index++;
				continue;
			}
			if (kind != TokenKind.Class && kind != TokenKind.Struct) {
				index++;
				continue;
			}
			var bodyOpen = findTypeBodyOpen(code, index + 1);
			if (bodyOpen < 0) {
				index++;
				continue;
			}
			var bodyClose = matchClosing(code, bodyOpen, TokenKind.LeftBrace, TokenKind.RightBrace);
			if (bodyClose < 0) {
				index++;
				continue;
			}
			if (!hasExternOrAbstractBeforeType(code, index)
				&& !hasDirectiveInRange(tokens, code[bodyOpen].start, code[bodyClose].end)) {
				analyzeTypeBody(code, tokens, bytes, bodyOpen + 1, bodyClose, found);
			}
			index = bodyClose + 1;
		}
		return found;
	}

	/** Records `--fix` edits for every candidate into `edits`. */
	public static function applyFixes(edits:SourceEdits, candidates:Array<ConstructorParamCandidate>):Void {
		for (candidate in candidates) {
			edits.removeStatement(candidate.fieldStart, candidate.fieldEnd);
			edits.removeStatement(candidate.assignStart, candidate.assignEnd);
			edits.replace(candidate.paramInsertOffset, candidate.paramInsertOffset, candidate.modifiersPrefix + " ");
		}
	}

	static function analyzeTypeBody(code:Array<FormatToken>, allTokens:Array<FormatToken>, bytes:Bytes, bodyStart:Int,
			bodyEnd:Int, found:Array<ConstructorParamCandidate>):Void {
		var fieldsByName:Map<String, PlainField> = [];
		var fieldOrder:Array<String> = [];
		var ctors:Array<CtorInfo> = [];

		var cursor = bodyStart;
		while (cursor < bodyEnd) {
			var firstToken = cursor;
			var hasMetadata = false;
			var isStatic = false,
				isInline = false,
				isOverride = false,
				isExtern = false,
				isDynamic = false,
				isAbstract = false;
			while (cursor < bodyEnd) {
				var k = FormatTokenTools.syntaxKind(code[cursor]);
				if (k == TokenKind.At) {
					hasMetadata = true;
					cursor++;
					if (cursor < bodyEnd && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Colon)
						cursor++;
					if (cursor < bodyEnd && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Identifier) {
						cursor++;
						while (cursor + 1 < bodyEnd && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Dot
							&& FormatTokenTools.syntaxKind(code[cursor + 1]) == TokenKind.Identifier)
							cursor += 2;
					}
					if (cursor < bodyEnd && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.LeftParen) {
						var close = matchClosing(code, cursor, TokenKind.LeftParen, TokenKind.RightParen);
						if (close < 0 || close >= bodyEnd)
							return;
						cursor = close + 1;
					}
					continue;
				}
				if (k == TokenKind.Public) {
					cursor++;
					continue;
				}
				if (k == TokenKind.Private) {
					if (cursor + 3 < bodyEnd && FormatTokenTools.syntaxKind(code[cursor + 1]) == TokenKind.LeftParen
						&& FormatTokenTools.syntaxKind(code[cursor + 2]) == TokenKind.Identifier
						&& code[cursor + 2].text == "set"
						&& FormatTokenTools.syntaxKind(code[cursor + 3]) == TokenKind.RightParen) {
						cursor += 4;
						continue;
					}
					cursor++;
					continue;
				}
				if (k == TokenKind.Static) {
					isStatic = true;
					cursor++;
					continue;
				}
				if (k == TokenKind.Inline) {
					isInline = true;
					cursor++;
					continue;
				}
				if (k == TokenKind.Final) {
					if (cursor + 1 < bodyEnd && FormatTokenTools.syntaxKind(code[cursor + 1]) == TokenKind.Function) {
						cursor++;
						continue;
					}
					break;
				}
				if (k == TokenKind.Identifier) {
					switch code[cursor].text {
						case "internal":
							cursor++;
							continue;
						case "override":
							isOverride = true;
							cursor++;
							continue;
						case "extern":
							isExtern = true;
							cursor++;
							continue;
						case "dynamic":
							isDynamic = true;
							cursor++;
							continue;
						case "abstract":
							isAbstract = true;
							cursor++;
							continue;
						default:
					}
				}
				break;
			}
			if (cursor >= bodyEnd)
				break;
			var memberKind = FormatTokenTools.syntaxKind(code[cursor]);
			if (memberKind == TokenKind.Var || memberKind == TokenKind.Final) {
				var keywordIdx = cursor;
				var memberEnd = skipFieldDeclaration(code, cursor, bodyEnd);
				if (memberEnd < 0)
					return;
				// Eligible plain instance field: no metadata, no doc comment, not static/inline/override/extern/dynamic/abstract,
				// simple `name:Type;` with no initializer, no legacy `(get, set)`, no modern `{ get ... }`, no comma list.
				if (!hasMetadata && !isStatic && !isInline && !isOverride && !isExtern && !isDynamic && !isAbstract
					&& keywordIdx + 3 <= memberEnd
					&& FormatTokenTools.syntaxKind(code[keywordIdx + 1]) == TokenKind.Identifier
					&& FormatTokenTools.syntaxKind(code[keywordIdx + 2]) == TokenKind.Colon
					&& FormatTokenTools.syntaxKind(code[memberEnd]) == TokenKind.Semicolon
					&& !hasDocCommentBefore(allTokens, code[firstToken].start)) {
					var typeStart = keywordIdx + 3;
					var typeEnd = memberEnd; // exclusive
					if (typeEnd > typeStart && isSimpleTypeSlice(code, typeStart, typeEnd)) {
						var name = code[keywordIdx + 1].text;
						var modText = sliceBytes(bytes, code[firstToken].start, code[keywordIdx].end);
						var typeTokens = [for (t in typeStart...typeEnd) code[t]];
						fieldsByName.set(name, {
							name: name,
							firstToken: firstToken,
							endToken: memberEnd,
							modifiersText: modText,
							typeTokens: typeTokens
						});
						fieldOrder.push(name);
					}
				}
				cursor = memberEnd + 1;
				continue;
			}
			if (memberKind == TokenKind.Function) {
				var funcEnd = skipFunctionDeclaration(code, cursor, bodyEnd);
				if (funcEnd < 0)
					return;
				if (!isStatic && cursor + 2 < bodyEnd && FormatTokenTools.syntaxKind(code[cursor + 1]) == TokenKind.New
					&& FormatTokenTools.syntaxKind(code[cursor + 2]) == TokenKind.LeftParen) {
					var openParen = cursor + 2;
					var closeParen = matchClosing(code, openParen, TokenKind.LeftParen, TokenKind.RightParen);
					if (closeParen > openParen && closeParen < funcEnd) {
						var ctorBodyOpen = findCtorBodyOpen(code, closeParen + 1, funcEnd);
						if (ctorBodyOpen >= 0 && FormatTokenTools.syntaxKind(code[funcEnd]) == TokenKind.RightBrace) {
							ctors.push({
								params: parseCtorParams(code, openParen + 1, closeParen),
								bodyOpen: ctorBodyOpen,
								bodyClose: funcEnd
							});
						}
					}
				}
				cursor = funcEnd + 1;
				continue;
			}
			// Unknown member token: advance to avoid infinite loop.
			cursor++;
		}

		// Require exactly one constructor.
		if (ctors.length != 1 || fieldOrder.length == 0)
			return;
		var ctor = ctors[0];
		var paramsByName:Map<String, CtorParam> = [];
		for (p in ctor.params)
			paramsByName.set(p.name, p);

		// Scan top-level statements in the constructor body for `this.x = x;`.
		var assignments = findDirectAssignments(code, ctor.bodyOpen + 1, ctor.bodyClose);

		for (fieldName in fieldOrder) {
			var field = fieldsByName.get(fieldName);
			var param = paramsByName.get(fieldName);
			var assign = assignments.get(fieldName);
			if (field == null || param == null || assign == null)
				continue;
			if (!sameTypeTokens(field.typeTokens, param.typeTokens))
				continue;
			var typeText = sliceBytes(bytes, field.typeTokens[0].start,
				field.typeTokens[field.typeTokens.length - 1].end);
			found.push({
				start: code[field.firstToken].start,
				field: field.name,
				suggestion: '${field.modifiersText} ${field.name}:$typeText',
				fieldStart: code[field.firstToken].start,
				fieldEnd: code[field.endToken].end,
				assignStart: code[assign.startToken].start,
				assignEnd: code[assign.endToken].end,
				paramInsertOffset: code[param.nameToken].start,
				modifiersPrefix: field.modifiersText
			});
		}
	}

	/**
	 * Parses constructor parameters that are eligible to become constructor parameter properties:
	 * plain `name:Type [= default]` with no `?`, no metadata, and no existing field modifiers.
	 */
	static function parseCtorParams(code:Array<FormatToken>, start:Int, end:Int):Array<CtorParam> {
		var params:Array<CtorParam> = [];
		var cursor = start;
		while (cursor < end) {
			var paramStart = cursor;
			var paramEnd = findCommaOrEnd(code, paramStart, end);
			// Plain param starts with `Identifier` followed by `Colon`.
			if (paramEnd - paramStart >= 3
				&& FormatTokenTools.syntaxKind(code[paramStart]) == TokenKind.Identifier
				&& FormatTokenTools.syntaxKind(code[paramStart + 1]) == TokenKind.Colon) {
				var typeStart = paramStart + 2;
				var typeEnd = findAssignOrEnd(code, typeStart, paramEnd);
				if (typeEnd > typeStart) {
					params.push({
						name: code[paramStart].text,
						nameToken: paramStart,
						typeTokens: [for (t in typeStart...typeEnd) code[t]]
					});
				}
			}
			cursor = paramEnd < end ? paramEnd + 1 : end;
		}
		return params;
	}

	/**
	 * Finds top-level `this.x = x;` statements in the constructor body where `this.x` was not referenced earlier
	 * and parameter `x` was not mutated earlier, and `this.x = x;` occurs only once for `x`.
	 */
	static function findDirectAssignments(code:Array<FormatToken>, start:Int,
			end:Int):Map<String, {
				startToken:Int,
				endToken:Int
			}> {
		var result:Map<String, {startToken:Int, endToken:Int}> = [];
		var disqualified:Map<String, Bool> = [];
		var touchedThisField:Map<String, Bool> = [];
		var mutatedParam:Map<String, Bool> = [];

		var cursor = start;
		while (cursor < end) {
			var stmtStart = cursor;
			var stmtEnd = findStatementEnd(code, stmtStart, end);
			if (stmtEnd < stmtStart)
				break;
			var len = stmtEnd - stmtStart + 1;
			var isDirectAssign = len == 6
				&& FormatTokenTools.syntaxKind(code[stmtStart]) == TokenKind.This
				&& FormatTokenTools.syntaxKind(code[stmtStart + 1]) == TokenKind.Dot
				&& FormatTokenTools.syntaxKind(code[stmtStart + 2]) == TokenKind.Identifier
				&& FormatTokenTools.syntaxKind(code[stmtStart + 3]) == TokenKind.Assign
				&& FormatTokenTools.syntaxKind(code[stmtStart + 4]) == TokenKind.Identifier
				&& FormatTokenTools.syntaxKind(code[stmtStart + 5]) == TokenKind.Semicolon
				&& code[stmtStart + 2].text == code[stmtStart + 4].text;
			if (isDirectAssign) {
				var name = code[stmtStart + 2].text;
				if (!disqualified.exists(name) && !touchedThisField.exists(name) && !mutatedParam.exists(name)) {
					if (result.exists(name)) {
						result.remove(name);
						disqualified.set(name, true);
					} else {
						result.set(name, {startToken: stmtStart, endToken: stmtEnd});
					}
				}
				touchedThisField.set(name, true);
			} else {
				recordStatementEffects(code, stmtStart, stmtEnd, touchedThisField, mutatedParam);
			}
			cursor = stmtEnd + 1;
		}
		return result;
	}

	/** Records any `this.field` reference or parameter mutation inside `code[start...end+1]`. */
	static function recordStatementEffects(code:Array<FormatToken>, start:Int, end:Int,
			touchedThisField:Map<String, Bool>, mutatedParam:Map<String, Bool>):Void {
		for (i in start...(end + 1)) {
			var k = FormatTokenTools.syntaxKind(code[i]);
			if (k == TokenKind.This && i + 2 <= end && FormatTokenTools.syntaxKind(code[i + 1]) == TokenKind.Dot
				&& FormatTokenTools.syntaxKind(code[i + 2]) == TokenKind.Identifier) {
				touchedThisField.set(code[i + 2].text, true);
			} else if (k == TokenKind.Identifier) {
				var isFieldAccess = i > start && (FormatTokenTools.syntaxKind(code[i - 1]) == TokenKind.Dot
					|| FormatTokenTools.syntaxKind(code[i - 1]) == TokenKind.QuestionDot);
				if (!isFieldAccess) {
					if (i + 1 <= end && isMutationOp(FormatTokenTools.syntaxKind(code[i + 1])))
						mutatedParam.set(code[i].text, true);
					else if (i > start && isPrefixIncDec(FormatTokenTools.syntaxKind(code[i - 1])))
						mutatedParam.set(code[i].text, true);
				}
			}
		}
	}

	static function isMutationOp(k:Null<TokenKind>):Bool
		return switch k {
			case TokenKind.Assign | TokenKind.PlusAssign | TokenKind.MinusAssign | TokenKind.StarAssign
				| TokenKind.SlashAssign | TokenKind.PercentAssign | TokenKind.AndAssign | TokenKind.OrAssign
				| TokenKind.XorAssign | TokenKind.Increment | TokenKind.Decrement:
				true;
			default:
				false;
		};

	static function isPrefixIncDec(k:Null<TokenKind>):Bool
		return k == TokenKind.Increment || k == TokenKind.Decrement;

	/** Finds the inclusive end token index of a top-level statement starting at `start` within `[start, end)`. */
	static function findStatementEnd(code:Array<FormatToken>, start:Int, end:Int):Int {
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
					if (parens == 0 && brackets == 0 && braces == 0) {
						// Check for `else` / `catch` continuation after a block statement.
						if (i + 1 < end) {
							var next = FormatTokenTools.syntaxKind(code[i + 1]);
							if (next == TokenKind.Else || next == TokenKind.Catch)
								continue;
						}
						return i;
					}
				case TokenKind.Semicolon if (parens == 0 && brackets == 0 && braces == 0):
					return i;
				default:
			}
		}
		return end - 1;
	}

	static function sameTypeTokens(a:Array<FormatToken>, b:Array<FormatToken>):Bool {
		if (a.length != b.length)
			return false;
		for (i in 0...a.length)
			if (FormatTokenTools.syntaxKind(a[i]) != FormatTokenTools.syntaxKind(b[i]) || a[i].text != b[i].text)
				return false;
		return true;
	}

	/** Ensures a field type slice contains no `=`, `,`, or `{` at depth 0 (no initializer, multi-var, or property block). */
	static function isSimpleTypeSlice(code:Array<FormatToken>, start:Int, end:Int):Bool {
		var parens = 0, brackets = 0, braces = 0, angles = 0;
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
				case TokenKind.Less:
					angles++;
				case TokenKind.Greater:
					if (angles > 0)
						angles--;
				case TokenKind.Assign | TokenKind.Comma
					if (parens == 0 && brackets == 0 && braces == 0 && angles == 0):
					return false;
				default:
			}
		}
		return parens == 0 && brackets == 0 && braces == 0 && angles == 0;
	}

	static function findCommaOrEnd(code:Array<FormatToken>, start:Int, end:Int):Int {
		var parens = 0, brackets = 0, braces = 0, angles = 0;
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
				case TokenKind.Less:
					angles++;
				case TokenKind.Greater:
					if (angles > 0)
						angles--;
				case TokenKind.Comma if (parens == 0 && brackets == 0 && braces == 0 && angles == 0):
					return i;
				default:
			}
		}
		return end;
	}

	static function findAssignOrEnd(code:Array<FormatToken>, start:Int, end:Int):Int {
		var parens = 0, brackets = 0, braces = 0, angles = 0;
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
				case TokenKind.Less:
					angles++;
				case TokenKind.Greater:
					if (angles > 0)
						angles--;
				case TokenKind.Assign if (parens == 0 && brackets == 0 && braces == 0 && angles == 0):
					return i;
				default:
			}
		}
		return end;
	}

	static function findCtorBodyOpen(code:Array<FormatToken>, start:Int, end:Int):Int {
		var cursor = start;
		while (cursor <= end) {
			var k = FormatTokenTools.syntaxKind(code[cursor]);
			if (k == TokenKind.LeftBrace)
				return cursor;
			if (k == TokenKind.Semicolon)
				return -1;
			cursor++;
		}
		return -1;
	}

	static function skipFieldDeclaration(code:Array<FormatToken>, start:Int, bodyEnd:Int):Int {
		var parens = 0, brackets = 0, braces = 0;
		var i = start;
		while (i < bodyEnd) {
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
					// Check for modern property block `{ get ...; set ... }` at depth 0 (after `:Type` or initializer).
					if (parens == 0 && brackets == 0 && braces == 0 && i > start
						&& FormatTokenTools.syntaxKind(code[i - 1]) != TokenKind.Assign) {
						var close = matchClosing(code, i, TokenKind.LeftBrace, TokenKind.RightBrace);
						if (close < 0 || close >= bodyEnd)
							return -1;
						// If followed by `;`, consume it; otherwise the `}` ends the property block.
						return (close + 1 < bodyEnd
							&& FormatTokenTools.syntaxKind(code[close + 1]) == TokenKind.Semicolon)
							? close + 1 : close;
					}
					braces++;
				case TokenKind.RightBrace:
					braces--;
				case TokenKind.Semicolon if (parens == 0 && brackets == 0 && braces == 0):
					return i;
				default:
			}
			i++;
		}
		return -1;
	}

	static function skipFunctionDeclaration(code:Array<FormatToken>, start:Int, bodyEnd:Int):Int {
		var i = start + 1;
		// Find parameter `(`.
		while (i < bodyEnd && FormatTokenTools.syntaxKind(code[i]) != TokenKind.LeftParen)
			i++;
		if (i >= bodyEnd)
			return -1;
		var closeParen = matchClosing(code, i, TokenKind.LeftParen, TokenKind.RightParen);
		if (closeParen < 0 || closeParen >= bodyEnd)
			return -1;
		i = closeParen + 1;
		// Skip optional return type `: T`.
		if (i < bodyEnd && FormatTokenTools.syntaxKind(code[i]) == TokenKind.Colon) {
			i++;
			var parens = 0, brackets = 0, braces = 0, angles = 0;
			while (i < bodyEnd) {
				var k = FormatTokenTools.syntaxKind(code[i]);
				if (parens == 0 && brackets == 0 && braces == 0 && angles == 0) {
					if (k == TokenKind.LeftBrace || k == TokenKind.Semicolon || k == TokenKind.Return
						|| k == TokenKind.Throw || k == TokenKind.If || k == TokenKind.Switch
						|| k == TokenKind.While || k == TokenKind.For || k == TokenKind.Do || k == TokenKind.Try)
						break;
				}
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
					case TokenKind.Less:
						angles++;
					case TokenKind.Greater:
						if (angles > 0)
							angles--;
					default:
				}
				i++;
			}
		}
		if (i >= bodyEnd)
			return -1;
		var bodyStartKind = FormatTokenTools.syntaxKind(code[i]);
		if (bodyStartKind == TokenKind.LeftBrace) {
			var close = matchClosing(code, i, TokenKind.LeftBrace, TokenKind.RightBrace);
			return (close >= 0 && close < bodyEnd) ? close : -1;
		}
		if (bodyStartKind == TokenKind.Semicolon)
			return i;
		// Single-statement expression body (e.g. `function f():Int return x;`).
		return findStatementEnd(code, i, bodyEnd);
	}

	static function hasExternOrAbstractBeforeType(code:Array<FormatToken>, typeKeywordIdx:Int):Bool {
		var i = typeKeywordIdx - 1;
		while (i >= 0) {
			var k = FormatTokenTools.syntaxKind(code[i]);
			if (k == TokenKind.Identifier && (code[i].text == "extern" || code[i].text == "abstract"))
				return true;
			if (k == TokenKind.Public || k == TokenKind.Private || k == TokenKind.Final
				|| (k == TokenKind.Identifier && code[i].text == "internal")) {
				i--;
				continue;
			}
			break;
		}
		return false;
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

	static function hasDocCommentBefore(allTokens:Array<FormatToken>, syntaxStart:Int):Bool {
		for (i in 0...allTokens.length) {
			if (allTokens[i].start == syntaxStart && FormatTokenTools.isSyntax(allTokens[i])) {
				var prev = i - 1;
				while (prev >= 0
					&& (allTokens[prev].kind == FormatTokenKind.Whitespace
					|| allTokens[prev].kind == FormatTokenKind.Newline))
					prev--;
				return prev >= 0 && allTokens[prev].kind == FormatTokenKind.DocComment;
			}
		}
		return false;
	}

	static function findTypeBodyOpen(code:Array<FormatToken>, start:Int):Int {
		var parens = 0, brackets = 0, angles = 0;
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
				case TokenKind.Less:
					angles++;
				case TokenKind.Greater:
					if (angles > 0)
						angles--;
				case TokenKind.LeftBrace if (parens == 0 && brackets == 0 && angles == 0):
					return i;
				case TokenKind.Semicolon if (parens == 0 && brackets == 0 && angles == 0):
					return -1;
				default:
			}
		}
		return -1;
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
