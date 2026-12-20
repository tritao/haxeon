package cli.lint;

import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.service.SourceEdits;
import compiler.syntax.Token.TokenKind;
import haxe.io.Bytes;

/** One legacy Haxe 4 property declaration `var name(read, write)` found by rule `legacy-property`. */
typedef LegacyProperty = {
	final start:Int;
	final name:String;
	final read:String;
	final write:String;
	final suggestion:String;
}

private typedef LegacyPropMember = {
	final firstToken:Int;
	final endToken:Int;
	final varIdx:Int;
	final nameIdx:Int;
	final rparenIdx:Int;
	final semiIdx:Int;
	final name:String;
	final read:String;
	final write:String;
	final hasType:Bool;
	final hasInitializer:Bool;
	final isPrivate:Bool;
	final isStatic:Bool;
	final isInline:Bool;
	final isOverride:Bool;
	final isExtern:Bool;
	final isDynamic:Bool;
	final isAbstract:Bool;
	final isPrivateSet:Bool;
	final hasIsVar:Bool;
}

private typedef MethodMember = {
	final firstToken:Int;
	final endToken:Int;
	final name:String;
	final isPublic:Bool;
	final isInternal:Bool;
	final isStatic:Bool;
	final isInline:Bool;
	final isOverride:Bool;
	final isExtern:Bool;
	final isDynamic:Bool;
	final isAbstract:Bool;
	final hasMetadata:Bool;
	final hasTypeParams:Bool;
	final paramCount:Int;
	final singleParamName:Null<String>;
	final hasBody:Bool;
	final bodyStartIdx:Int;
	final bodyEndIdx:Int;
}

/**
 * Opt-in syntax lint rule `legacy-property`: flags legacy Haxe 4 property syntax `var name(read, write):T` and suggests
 * modern Haxeon property syntax (`private(set) var` or `var name:T { get ...; set(v) ... }`).
 *
 * `--fix` applies safe mechanical rewrites for the four most common forms:
 * - `var x(default, null):T [= ...];` -> `private(set) var x:T [= ...];`
 * - `var x(default, set):T [= ...];` + matching private `function set_x(v)` -> `var x:T [= ...] { get; [inline] set(v) ... }`
 * - `var x(get, never):T;` + matching private `function get_x()` -> `var x:T { [inline] get ... }`
 * - `var x(get, set):T;` + matching private `function get_x()` and `function set_x(v)` -> `var x:T { [inline] get ...; [inline] set(v) ... }`
 *
 * Non-trivial or ambiguous declarations (`extern`, `override`, `dynamic`, `abstract`, `@:isVar`, interfaces, missing or
 * inherited accessors, metadata on `get_x`/`set_x`, direct references to `get_x`/`set_x`) are reported and skipped safely.
 */
class LegacyPropertyLint {
	public static function find(code:Array<FormatToken>):Array<LegacyProperty> {
		var found:Array<LegacyProperty> = [];
		var index = 0;
		while (index + 6 < code.length) {
			if (FormatTokenTools.syntaxKind(code[index]) == TokenKind.Var
				&& FormatTokenTools.syntaxKind(code[index + 1]) == TokenKind.Identifier
				&& FormatTokenTools.syntaxKind(code[index + 2]) == TokenKind.LeftParen
				&& isAccessMode(code[index + 3])
				&& FormatTokenTools.syntaxKind(code[index + 4]) == TokenKind.Comma
				&& isAccessMode(code[index + 5])
				&& FormatTokenTools.syntaxKind(code[index + 6]) == TokenKind.RightParen) {
				var name = code[index + 1].text,
					read = code[index + 3].text,
					write = code[index + 5].text;
				found.push({
					start: code[index].start,
					name: name,
					read: read,
					write: write,
					suggestion: suggest(name, read, write)
				});
				index += 7;
				continue;
			}
			index++;
		}
		return found;
	}

	/** Plans and records safe `--fix` edits into `edits` for all eligible legacy properties in `source`. */
	public static function applyFixes(edits:SourceEdits, code:Array<FormatToken>, source:String):Void {
		var bytes = Bytes.ofString(source);
		var index = 0;
		while (index < code.length) {
			var kind = FormatTokenTools.syntaxKind(code[index]);
			var isTypeDecl = kind == TokenKind.Class || kind == TokenKind.Struct
				|| (kind == TokenKind.Identifier && code[index].text == "abstract" && index + 1 < code.length
				&& FormatTokenTools.syntaxKind(code[index + 1]) == TokenKind.Identifier);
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
			if (!isTypeDecl) {
				index++;
				continue;
			}
			var isExternType = hasExternBeforeType(code, index);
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
			if (!isExternType)
				fixTypeBody(edits, code, bytes, bodyOpen + 1, bodyClose);
			index = bodyClose + 1;
		}
	}

	static function fixTypeBody(edits:SourceEdits, code:Array<FormatToken>, bytes:Bytes, bodyStart:Int,
			bodyEnd:Int):Void {
		var props:Array<LegacyPropMember> = [];
		var methodsByName:Map<String, Array<MethodMember>> = [];
		var cursor = bodyStart;
		while (cursor < bodyEnd) {
			var firstToken = cursor;
			var hasMetadata = false, hasIsVar = false;
			var isPublic = false,
				isPrivate = false,
				isInternal = false,
				isStatic = false,
				isInline = false,
				isOverride = false,
				isExtern = false,
				isDynamic = false,
				isAbstract = false,
				isPrivateSet = false;
			while (cursor < bodyEnd) {
				var k = FormatTokenTools.syntaxKind(code[cursor]);
				if (k == TokenKind.At) {
					hasMetadata = true;
					var metaStart = cursor;
					cursor++;
					if (cursor < bodyEnd && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Colon)
						cursor++;
					if (cursor < bodyEnd && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Identifier) {
						if (code[cursor].text == "isVar" && cursor == metaStart + 2)
							hasIsVar = true;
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
					isPublic = true;
					cursor++;
					continue;
				}
				if (k == TokenKind.Private) {
					if (cursor + 3 < bodyEnd && FormatTokenTools.syntaxKind(code[cursor + 1]) == TokenKind.LeftParen
						&& FormatTokenTools.syntaxKind(code[cursor + 2]) == TokenKind.Identifier
						&& code[cursor + 2].text == "set"
						&& FormatTokenTools.syntaxKind(code[cursor + 3]) == TokenKind.RightParen) {
						isPrivateSet = true;
						cursor += 4;
						continue;
					}
					isPrivate = true;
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
					// `final` can be a modifier on a function or a field keyword itself.
					if (cursor + 1 < bodyEnd && FormatTokenTools.syntaxKind(code[cursor + 1]) == TokenKind.Function) {
						cursor++;
						continue;
					}
					break;
				}
				if (k == TokenKind.Identifier) {
					switch code[cursor].text {
						case "internal":
							isInternal = true;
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
			if (memberKind == TokenKind.Var) {
				var varIdx = cursor;
				var isLegacy = varIdx + 6 < bodyEnd
					&& FormatTokenTools.syntaxKind(code[varIdx + 1]) == TokenKind.Identifier
					&& FormatTokenTools.syntaxKind(code[varIdx + 2]) == TokenKind.LeftParen
					&& isAccessMode(code[varIdx + 3])
					&& FormatTokenTools.syntaxKind(code[varIdx + 4]) == TokenKind.Comma
					&& isAccessMode(code[varIdx + 5])
					&& FormatTokenTools.syntaxKind(code[varIdx + 6]) == TokenKind.RightParen;
				var scan = isLegacy ? varIdx + 7 : varIdx + 1;
				var hasType = false, hasInitializer = false, semiIdx = -1, endToken = -1;
				var parens = 0, brackets = 0, braces = 0;
				while (scan < bodyEnd) {
					var sk = FormatTokenTools.syntaxKind(code[scan]);
					if (parens == 0 && brackets == 0 && braces == 0) {
						if (sk == TokenKind.Colon && !hasInitializer)
							hasType = true;
						else if (sk == TokenKind.Assign)
							hasInitializer = true;
						else if (sk == TokenKind.Semicolon) {
							semiIdx = scan;
							endToken = scan;
							break;
						} else if (sk == TokenKind.LeftBrace && !hasInitializer) {
							var close = matchClosing(code, scan, TokenKind.LeftBrace, TokenKind.RightBrace);
							if (close < 0 || close >= bodyEnd)
								return;
							endToken = close;
							break;
						}
					}
					if (sk == TokenKind.LeftParen)
						parens++;
					else if (sk == TokenKind.RightParen && parens > 0)
						parens--;
					else if (sk == TokenKind.LeftBracket)
						brackets++;
					else if (sk == TokenKind.RightBracket && brackets > 0)
						brackets--;
					else if (sk == TokenKind.LeftBrace)
						braces++;
					else if (sk == TokenKind.RightBrace && braces > 0)
						braces--;
					scan++;
				}
				if (endToken < 0)
					return;
				if (isLegacy) {
					props.push({
						firstToken: firstToken,
						endToken: endToken,
						varIdx: varIdx,
						nameIdx: varIdx + 1,
						rparenIdx: varIdx + 6,
						semiIdx: semiIdx,
						name: code[varIdx + 1].text,
						read: code[varIdx + 3].text,
						write: code[varIdx + 5].text,
						hasType: hasType,
						hasInitializer: hasInitializer,
						isPrivate: isPrivate,
						isStatic: isStatic,
						isInline: isInline,
						isOverride: isOverride,
						isExtern: isExtern,
						isDynamic: isDynamic,
						isAbstract: isAbstract,
						isPrivateSet: isPrivateSet,
						hasIsVar: hasIsVar
					});
				}
				cursor = endToken + 1;
				continue;
			}
			if (memberKind == TokenKind.Function) {
				var fnEnd = parseMethodMember(code, cursor, bodyEnd, firstToken, isPublic, isInternal, isStatic,
					isInline, isOverride, isExtern, isDynamic, isAbstract, hasMetadata, methodsByName);
				if (fnEnd < 0)
					return;
				cursor = fnEnd + 1;
				continue;
			}
			if (memberKind == TokenKind.Final) {
				var endToken = findMemberEnd(code, cursor + 1, bodyEnd);
				if (endToken < 0)
					return;
				cursor = endToken + 1;
				continue;
			}
			// Skip unrecognized token safely.
			if (memberKind == TokenKind.LeftBrace) {
				var close = matchClosing(code, cursor, TokenKind.LeftBrace, TokenKind.RightBrace);
				if (close < 0 || close >= bodyEnd)
					return;
				cursor = close + 1;
			} else if (memberKind == TokenKind.LeftParen) {
				var close = matchClosing(code, cursor, TokenKind.LeftParen, TokenKind.RightParen);
				if (close < 0 || close >= bodyEnd)
					return;
				cursor = close + 1;
			} else
				cursor++;
		}

		var consumed:Map<Int, Bool> = [];
		for (prop in props) {
			if (prop.isOverride || prop.isExtern || prop.isDynamic || prop.isAbstract || prop.isPrivateSet
				|| prop.semiIdx < 0)
				continue;
			if (hasDirective(sliceBytes(bytes, code[prop.firstToken].start, code[prop.endToken].end)))
				continue;

			if (prop.read == "default" && prop.write == "null") {
				if (prop.isPrivate || prop.isInline)
					continue;
				edits.replace(code[prop.varIdx].start, code[prop.varIdx].start, "private(set) ");
				edits.replace(code[prop.nameIdx].end, code[prop.rparenIdx].end, "");
			} else if (prop.read == "get" && prop.write == "never") {
				if (!prop.hasType || prop.hasInitializer || prop.hasIsVar)
					continue;
				var getter = findSingleEligibleAccessor(methodsByName, "get_" + prop.name, prop.isStatic, 0, consumed,
					code, bytes);
				if (getter == null)
					continue;
				consumed.set(getter.firstToken, true);
				var typeText = sliceBytes(bytes, code[prop.rparenIdx].end, code[prop.semiIdx].start);
				var indent = lineIndentAt(bytes, code[prop.firstToken].start);
				var getInline = getter.isInline && !prop.isInline ? "inline " : "";
				var getBody = sliceBytes(bytes, code[getter.bodyStartIdx].start, code[getter.bodyEndIdx].end);
				var replacement = '$typeText {\n${indent}\t${getInline}get ${getBody}\n$indent}';
				edits.replace(code[prop.nameIdx].end, code[prop.semiIdx].end, replacement);
				edits.removeStatement(code[getter.firstToken].start, code[getter.endToken].end);
			} else if (prop.read == "get" && prop.write == "set") {
				if (!prop.hasType || prop.hasInitializer || prop.hasIsVar)
					continue;
				var getter = findSingleEligibleAccessor(methodsByName, "get_" + prop.name, prop.isStatic, 0, consumed,
					code, bytes);
				var setter = findSingleEligibleAccessor(methodsByName, "set_" + prop.name, prop.isStatic, 1, consumed,
					code, bytes);
				if (getter == null || setter == null || setter.singleParamName == null)
					continue;
				consumed.set(getter.firstToken, true);
				consumed.set(setter.firstToken, true);
				var typeText = sliceBytes(bytes, code[prop.rparenIdx].end, code[prop.semiIdx].start);
				var indent = lineIndentAt(bytes, code[prop.firstToken].start);
				var getInline = getter.isInline && !prop.isInline ? "inline " : "";
				var setInline = setter.isInline && !prop.isInline ? "inline " : "";
				var getBody = sliceBytes(bytes, code[getter.bodyStartIdx].start, code[getter.bodyEndIdx].end);
				var setBody = sliceBytes(bytes, code[setter.bodyStartIdx].start, code[setter.bodyEndIdx].end);
				var replacement =
					'$typeText {\n${indent}\t${getInline}get ${getBody}\n${indent}\t${setInline}set(${setter.singleParamName}) ${setBody}\n$indent}';
				edits.replace(code[prop.nameIdx].end, code[prop.semiIdx].end, replacement);
				edits.removeStatement(code[getter.firstToken].start, code[getter.endToken].end);
				edits.removeStatement(code[setter.firstToken].start, code[setter.endToken].end);
			} else if (prop.read == "default" && prop.write == "set") {
				if (!prop.hasType || prop.hasIsVar)
					continue;
				var setter = findSingleEligibleAccessor(methodsByName, "set_" + prop.name, prop.isStatic, 1, consumed,
					code, bytes);
				if (setter == null || setter.singleParamName == null)
					continue;
				consumed.set(setter.firstToken, true);
				var tailText = sliceBytes(bytes, code[prop.rparenIdx].end, code[prop.semiIdx].start);
				var indent = lineIndentAt(bytes, code[prop.firstToken].start);
				var setInline = setter.isInline && !prop.isInline ? "inline " : "";
				var setBody = sliceBytes(bytes, code[setter.bodyStartIdx].start, code[setter.bodyEndIdx].end);
				var replacement =
					'$tailText {\n${indent}\tget;\n${indent}\t${setInline}set(${setter.singleParamName}) ${setBody}\n$indent}';
				edits.replace(code[prop.nameIdx].end, code[prop.semiIdx].end, replacement);
				edits.removeStatement(code[setter.firstToken].start, code[setter.endToken].end);
			}
		}
	}

	static function findSingleEligibleAccessor(methodsByName:Map<String, Array<MethodMember>>, name:String,
			expectStatic:Bool, expectParams:Int, consumed:Map<Int, Bool>, code:Array<FormatToken>,
			bytes:Bytes):Null<MethodMember> {
		var list = methodsByName.get(name);
		if (list == null || list.length != 1)
			return null;
		var method = list[0];
		if (consumed.exists(method.firstToken))
			return null;
		if (!method.hasBody || method.isPublic || method.isInternal || method.isOverride || method.isExtern
			|| method.isDynamic || method.isAbstract || method.hasMetadata || method.hasTypeParams)
			return null;
		if (method.isStatic != expectStatic || method.paramCount != expectParams)
			return null;
		if (expectParams == 1 && method.singleParamName == null)
			return null;
		if (hasDirective(sliceBytes(bytes, code[method.firstToken].start, code[method.endToken].end)))
			return null;
		if (isMethodReferencedDirectly(code, name))
			return null;
		return method;
	}

	/** Whether `name` appears as an identifier anywhere outside `function <name>` declarations. */
	static function isMethodReferencedDirectly(code:Array<FormatToken>, name:String):Bool {
		for (i in 0...code.length) {
			if (FormatTokenTools.syntaxKind(code[i]) == TokenKind.Identifier && code[i].text == name) {
				if (i > 0 && FormatTokenTools.syntaxKind(code[i - 1]) == TokenKind.Function)
					continue;
				return true;
			}
		}
		return false;
	}

	static function parseMethodMember(code:Array<FormatToken>, fnIdx:Int, bodyEnd:Int, firstToken:Int, isPublic:Bool,
			isInternal:Bool, isStatic:Bool, isInline:Bool, isOverride:Bool, isExtern:Bool, isDynamic:Bool,
			isAbstract:Bool, hasMetadata:Bool, methodsByName:Map<String, Array<MethodMember>>):Int {
		var cursor = fnIdx + 1;
		if (cursor >= bodyEnd)
			return -1;
		var nameKind = FormatTokenTools.syntaxKind(code[cursor]);
		var name:Null<String> = null;
		if (nameKind == TokenKind.Identifier) {
			name = code[cursor].text;
			cursor++;
		} else if (nameKind == TokenKind.New)
			cursor++;
		else
			return -1;

		var hasTypeParams = false;
		if (cursor < bodyEnd && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Less) {
			hasTypeParams = true;
			var close = matchClosing(code, cursor, TokenKind.Less, TokenKind.Greater);
			if (close < 0 || close >= bodyEnd)
				return -1;
			cursor = close + 1;
		}
		if (cursor >= bodyEnd || FormatTokenTools.syntaxKind(code[cursor]) != TokenKind.LeftParen)
			return -1;
		var lparen = cursor;
		var rparen = matchClosing(code, lparen, TokenKind.LeftParen, TokenKind.RightParen);
		if (rparen < 0 || rparen >= bodyEnd)
			return -1;
		var paramInfo = parseParamInfo(code, lparen, rparen);
		cursor = rparen + 1;

		if (cursor < bodyEnd && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Colon) {
			var afterType = skipType(code, cursor + 1);
			if (afterType < 0 || afterType >= bodyEnd)
				return -1;
			cursor = afterType;
		}
		if (cursor >= bodyEnd)
			return -1;

		var bodyStartIdx = cursor;
		var bodyEndIdx = -1;
		var hasBody = false;
		var bk = FormatTokenTools.syntaxKind(code[bodyStartIdx]);
		if (bk == TokenKind.Semicolon) {
			bodyEndIdx = bodyStartIdx;
			hasBody = false;
		} else if (bk == TokenKind.LeftBrace) {
			var close = matchClosing(code, bodyStartIdx, TokenKind.LeftBrace, TokenKind.RightBrace);
			if (close < 0 || close >= bodyEnd)
				return -1;
			bodyEndIdx = close;
			hasBody = true;
		} else {
			var semi = findStatementEnd(code, bodyStartIdx, bodyEnd);
			if (semi < 0)
				return -1;
			var unsafeSingle = bk == TokenKind.If || bk == TokenKind.For || bk == TokenKind.While
				|| bk == TokenKind.Try || bk == TokenKind.Switch;
			var nextIsContinuation = semi + 1 < bodyEnd
				&& (FormatTokenTools.syntaxKind(code[semi + 1]) == TokenKind.Else
				|| FormatTokenTools.syntaxKind(code[semi + 1]) == TokenKind.Catch);
			bodyEndIdx = semi;
			hasBody = !unsafeSingle && !nextIsContinuation;
		}

		if (name != null) {
			var list = methodsByName.get(name);
			if (list == null) {
				list = [];
				methodsByName.set(name, list);
			}
			list.push({
				firstToken: firstToken,
				endToken: bodyEndIdx,
				name: name,
				isPublic: isPublic,
				isInternal: isInternal,
				isStatic: isStatic,
				isInline: isInline,
				isOverride: isOverride,
				isExtern: isExtern,
				isDynamic: isDynamic,
				isAbstract: isAbstract,
				hasMetadata: hasMetadata,
				hasTypeParams: hasTypeParams,
				paramCount: paramInfo.count,
				singleParamName: paramInfo.singleName,
				hasBody: hasBody,
				bodyStartIdx: bodyStartIdx,
				bodyEndIdx: bodyEndIdx
			});
		}
		return bodyEndIdx;
	}

	static function parseParamInfo(code:Array<FormatToken>, lparen:Int,
			rparen:Int):{count:Int, singleName:Null<String>} {
		if (rparen == lparen + 1)
			return {count: 0, singleName: null};
		// Count top-level commas and check if there is a single simple required parameter `name[:Type]`.
		var parens = 0, brackets = 0, braces = 0, angles = 0, commas = 0, hasDefault = false;
		for (i in (lparen + 1)...rparen) {
			var k = FormatTokenTools.syntaxKind(code[i]);
			if (k == TokenKind.LeftParen)
				parens++;
			else if (k == TokenKind.RightParen && parens > 0)
				parens--;
			else if (k == TokenKind.LeftBracket)
				brackets++;
			else if (k == TokenKind.RightBracket && brackets > 0)
				brackets--;
			else if (k == TokenKind.LeftBrace)
				braces++;
			else if (k == TokenKind.RightBrace && braces > 0)
				braces--;
			else if (k == TokenKind.Less)
				angles++;
			else if (k == TokenKind.Greater && angles > 0)
				angles--;
			else if (parens == 0 && brackets == 0 && braces == 0 && angles == 0) {
				if (k == TokenKind.Comma)
					commas++;
				else if (k == TokenKind.Assign)
					hasDefault = true;
			}
		}
		if (commas > 0)
			return {count: commas + 1, singleName: null};
		if (hasDefault || FormatTokenTools.syntaxKind(code[lparen + 1]) != TokenKind.Identifier)
			return {count: 1, singleName: null};
		if (lparen + 2 < rparen && FormatTokenTools.syntaxKind(code[lparen + 2]) != TokenKind.Colon)
			return {count: 1, singleName: null};
		return {count: 1, singleName: code[lparen + 1].text};
	}

	static function hasExternBeforeType(code:Array<FormatToken>, typeIdx:Int):Bool {
		var i = typeIdx - 1;
		while (i >= 0) {
			var k = FormatTokenTools.syntaxKind(code[i]);
			if (k == TokenKind.Public || k == TokenKind.Private || k == TokenKind.Final) {
				i--;
				continue;
			}
			if (k == TokenKind.Identifier) {
				switch code[i].text {
					case "extern": return true;
					case "internal", "abstract":
						i--;
						continue;
					default:
						return false;
				}
			}
			return false;
		}
		return false;
	}

	static function findTypeBodyOpen(code:Array<FormatToken>, start:Int):Int {
		var parens = 0, angles = 0;
		for (i in start...code.length) {
			var k = FormatTokenTools.syntaxKind(code[i]);
			if (k == TokenKind.LeftParen)
				parens++;
			else if (k == TokenKind.RightParen && parens > 0)
				parens--;
			else if (k == TokenKind.Less)
				angles++;
			else if (k == TokenKind.Greater && angles > 0)
				angles--;
			else if (parens == 0 && angles == 0) {
				if (k == TokenKind.LeftBrace)
					return i;
				if (k == TokenKind.Semicolon)
					return -1;
			}
		}
		return -1;
	}

	static function findMemberEnd(code:Array<FormatToken>, start:Int, limit:Int):Int {
		var parens = 0, brackets = 0, braces = 0;
		for (i in start...limit) {
			var k = FormatTokenTools.syntaxKind(code[i]);
			if (parens == 0 && brackets == 0 && braces == 0 && k == TokenKind.Semicolon)
				return i;
			if (k == TokenKind.LeftParen)
				parens++;
			else if (k == TokenKind.RightParen && parens > 0)
				parens--;
			else if (k == TokenKind.LeftBracket)
				brackets++;
			else if (k == TokenKind.RightBracket && brackets > 0)
				brackets--;
			else if (k == TokenKind.LeftBrace)
				braces++;
			else if (k == TokenKind.RightBrace && braces > 0)
				braces--;
		}
		return -1;
	}

	static function findStatementEnd(code:Array<FormatToken>, start:Int, limit:Int):Int
		return findMemberEnd(code, start, limit);

	static function skipType(code:Array<FormatToken>, start:Int):Int {
		var cursor = start;
		while (cursor < code.length) {
			cursor = skipTypeAtom(code, cursor);
			if (cursor < 0)
				return -1;
			if (cursor < code.length && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Arrow) {
				cursor++;
				continue;
			}
			break;
		}
		return cursor;
	}

	static function skipTypeAtom(code:Array<FormatToken>, start:Int):Int {
		var cursor = start;
		if (cursor >= code.length)
			return -1;
		if (FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Question)
			cursor++;
		if (cursor >= code.length)
			return -1;
		switch FormatTokenTools.syntaxKind(code[cursor]) {
			case TokenKind.LeftParen:
				var close = matchClosing(code, cursor, TokenKind.LeftParen, TokenKind.RightParen);
				return close < 0 ? -1 : close + 1;
			case TokenKind.LeftBrace:
				var close = matchClosing(code, cursor, TokenKind.LeftBrace, TokenKind.RightBrace);
				return close < 0 ? -1 : close + 1;
			case TokenKind.Identifier | TokenKind.TypeInt | TokenKind.TypeBool | TokenKind.TypeFloat
				| TokenKind.TypeString | TokenKind.Void:
				cursor++;
				while (cursor + 1 < code.length && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Dot
					&& FormatTokenTools.syntaxKind(code[cursor + 1]) == TokenKind.Identifier)
					cursor += 2;
				if (cursor < code.length && FormatTokenTools.syntaxKind(code[cursor]) == TokenKind.Less) {
					var close = matchClosing(code, cursor, TokenKind.Less, TokenKind.Greater);
					if (close < 0)
						return -1;
					cursor = close + 1;
				}
				return cursor;
			default:
				return -1;
		}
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

	static function lineIndentAt(bytes:Bytes, offset:Int):String {
		var lineStart = offset;
		while (lineStart > 0 && bytes.get(lineStart - 1) != "\n".code)
			lineStart--;
		var cursor = lineStart;
		while (cursor < offset && (bytes.get(cursor) == " ".code || bytes.get(cursor) == "\t".code))
			cursor++;
		return sliceBytes(bytes, lineStart, cursor);
	}

	static function hasDirective(slice:String):Bool
		return slice.indexOf("#if") >= 0 || slice.indexOf("#else") >= 0 || slice.indexOf("#elseif") >= 0
			|| slice.indexOf("#end") >= 0;

	static function isAccessMode(token:FormatToken):Bool {
		return switch FormatTokenTools.syntaxKind(token) {
			case TokenKind.Default: true;
			case TokenKind.Identifier:
				switch token.text {
					case "null", "never", "get", "set", "dynamic": true;
					default: false;
				}
			default: false;
		};
	}

	static function suggest(name:String, read:String, write:String):String {
		return switch [read, write] {
			case ["default", "null"]: 'use "private(set) var $name"';
			case ["get", "never"]: 'use "var $name:T { get ... }"';
			case ["get", "set"]: 'use "var $name:T { get ...; set(v) ... }"';
			case ["default", "set"]: 'use "var $name:T { get; set(v) ... }"';
			case ["never", "set"]: 'use "var $name:T { set(v) ... }"';
			case ["default", "never"]: 'use "final $name" or "private(set) var $name"';
			default: 'prefer modern property syntax "{ get ...; set(v) ... }" or "private(set) var"';
		};
	}
}
