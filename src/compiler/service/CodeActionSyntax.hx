package compiler.service;

import compiler.service.CodeActionText;

import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceFile;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Token.TokenKind;
import compiler.syntax.TokenTable;
import compiler.types.Monomorphs;
import compiler.types.Type.CompilerType;

/**
 * Shared syntax, indentation, token-boundary, interpolation, and type-formatting helpers
 * for `LanguageServiceCodeActions` and its refactoring modules.
 */
@:allow(compiler.service)
class CodeActionSyntax {
	static function matchLineEnding(text:String, fileText:String):String
		return CodeActionText.find(fileText, "\r\n") >= 0 && CodeActionText.find(text, "\r\n") < 0
			? (text).replace("\n", "\r\n") : text;

	static function leadingWhitespace(file:SourceFile, lineStart:Int):String {
		var cursor = lineStart;
		while (cursor < file.bytes.length) {
			var b = file.bytes.get(cursor);
			if (b == " ".code || b == "\t".code)
				cursor++;
			else
				break;
		}
		return file.slice(lineStart, cursor);
	}

	static function detectStepIndent(file:SourceFile, bodyOpen:Int, bodyClose:Int, tokens:TokenTable,
			fnIndent:String):String {
		for (i in bodyOpen + 1...bodyClose) {
			var tokStart = tokens.start(TokenId.ofRow(i));
			var lineStart = SourceEdits.lineStartAt(file, tokStart);
			if (SourceEdits.isBlank(file, lineStart, tokStart)) {
				var candidate = file.slice(lineStart, tokStart);
				if (candidate.byteLength() > fnIndent.byteLength() && (candidate).startsWith(fnIndent))
					return CodeActionText.substr(candidate, fnIndent.byteLength());
			}
		}
		if (CodeActionText.find(fnIndent, " ") >= 0 && CodeActionText.find(fnIndent, "\t") < 0)
			return fnIndent.byteLength() == 2 ? "  " : "    ";
		return "\t";
	}

	static function isAsciiSpace(b:Int):Bool
		return b == " ".code || b == "\t".code || b == "\r".code || b == "\n".code;

	static function isSimpleIdentifier(text:String):Bool {
		if (text.byteLength() == 0)
			return false;
		var first = CodeActionText.byteAt(text, 0);
		if (!((first >= "a".code && first <= "z".code) || (first >= "A".code && first <= "Z".code)
			|| first == "_".code))
			return false;
		for (i in 1...text.byteLength()) {
			var c = CodeActionText.byteAt(text, i);
			if (!((c >= "a".code && c <= "z".code) || (c >= "A".code && c <= "Z".code)
				|| (c >= "0".code && c <= "9".code) || c == "_".code))
				return false;
		}
		return true;
	}

	static function isCapitalizedIdentifier(text:String):Bool {
		if (!isSimpleIdentifier(text))
			return false;
		var first = CodeActionText.byteAt(text, 0);
		return first >= "A".code && first <= "Z".code;
	}

	static function isReservedKeyword(name:String):Bool
		return switch name {
			case "var", "final", "function", "class", "struct", "enum", "interface", "typedef", "return", "if",
				"else", "for", "while", "do", "switch", "case", "default", "try", "catch", "throw", "defer", "new",
				"this", "super", "true", "false", "null", "in", "break", "continue", "public", "private", "static",
				"inline", "extern", "override", "dynamic", "abstract", "using", "import", "package", "cast", "is",
				"as", "void", "macro", "untyped", "extends", "implements":
				true;
			default:
				false;
		};

	static function editDistance(a:String, b:String):Int {
		var m = a.byteLength(), n = b.byteLength();
		var prev = [for (j in 0...n + 1) j], curr = [for (_ in 0...n + 1) 0];
		for (i in 1...m + 1) {
			curr[0] = i;
			var ca = CodeActionText.byteAt(a, i - 1);
			for (j in 1...n + 1) {
				var cost = ca == CodeActionText.byteAt(b, j - 1) ? 0 : 1;
				var del = prev[j] + 1,
					ins = curr[j - 1] + 1,
					sub = prev[j - 1] + cost;
				var best = del < ins ? del : ins;
				curr[j] = sub < best ? sub : best;
			}
			var tmp = prev;
			prev = curr;
			curr = tmp;
		}
		return prev[n];
	}

	static function stripVerbPrefix(name:String):String {
		for (prefix in ["get", "compute", "calc", "create", "make", "build", "find", "parse", "read"]) {
			if ((name).startsWith(prefix) && name.byteLength() > prefix.byteLength()) {
				var next = CodeActionText.byteAt(name, prefix.byteLength());
				if (next >= "A".code && next <= "Z".code)
					return CodeActionText.substr(name, prefix.byteLength());
			}
		}
		return name;
	}

	static function lowerFirst(name:String):String {
		if (name.byteLength() == 0)
			return name;
		var first = CodeActionText.substr(name, 0, 1);
		return first.toLowerCase() + CodeActionText.substr(name, 1);
	}

	static function findTokenAt(tokens:TokenTable, start:Int, end:Int):Int {
		for (index in 0...tokens.length) {
			var tok = TokenId.ofRow(index);
			var tokStart = tokens.start(tok);
			if (tokStart > start)
				break;
			if (tokStart == start && tokens.end(tok) == end)
				return index;
		}
		return -1;
	}

	static function findMatchingRightBrace(tokens:TokenTable, openIdx:Int, maxIdx:Int):Int {
		var depth = 0;
		for (i in openIdx...maxIdx + 1) {
			switch tokens.kind(TokenId.ofRow(i)) {
				case LeftBrace: depth++;
				case RightBrace:
					depth--;
					if (depth == 0)
						return i;
				default:
			}
		}
		return -1;
	}

	static function findMatchingRightParen(tokens:TokenTable, openIdx:Int, maxIdx:Int):Int {
		var depth = 0;
		for (i in openIdx...maxIdx + 1) {
			switch tokens.kind(TokenId.ofRow(i)) {
				case LeftParen: depth++;
				case RightParen:
					depth--;
					if (depth == 0)
						return i;
				default:
			}
		}
		return -1;
	}

	static function findMatchingLeftParen(tokens:TokenTable, closeIdx:Int):Int {
		var depth = 0, i = closeIdx;
		while (i >= 0) {
			switch tokens.kind(TokenId.ofRow(i)) {
				case RightParen: depth++;
				case LeftParen:
					depth--;
					if (depth == 0)
						return i;
				default:
			}
			i--;
		}
		return -1;
	}

	static function findSingleStmtEnd(tokens:TokenTable, startIdx:Int, maxIdx:Int):Int {
		var p = 0, b = 0, k = 0;
		for (i in startIdx...maxIdx + 1) {
			var kind = tokens.kind(TokenId.ofRow(i));
			switch kind {
				case LeftParen: p++;
				case RightParen: if (p > 0) p--;
				case LeftBracket: k++;
				case RightBracket: if (k > 0) k--;
				case LeftBrace: b++;
				case RightBrace:
					if (b > 0) {
						b--;
						if (b == 0 && p == 0 && k == 0) {
							if (i + 1 <= maxIdx && (tokens.kind(TokenId.ofRow(i + 1)) == TokenKind.Else
								|| tokens.kind(TokenId.ofRow(i + 1)) == TokenKind.Catch))
								continue;
							return i;
						}
					}
				case Semicolon:
					if (p == 0 && b == 0 && k == 0)
						return i;
				default:
			}
		}
		return maxIdx;
	}

	static function isDoWhileTail(tokens:TokenTable, closeBrace:Int, minIdx:Int):Bool {
		var depth = 1, cursor = closeBrace - 1;
		while (cursor >= minIdx) {
			switch tokens.kind(TokenId.ofRow(cursor)) {
				case RightBrace: depth++;
				case LeftBrace:
					depth--;
					if (depth == 0)
						return cursor > minIdx && tokens.kind(TokenId.ofRow(cursor - 1)) == TokenKind.Do;
				default:
			}
			cursor--;
		}
		return false;
	}

	static function isCaseOrDefaultColon(tokens:TokenTable, colonIdx:Int):Bool {
		var pDepth = 0, kDepth = 0, bDepth = 0, i = colonIdx - 1;
		while (i >= 0) {
			switch tokens.kind(TokenId.ofRow(i)) {
				case RightParen: pDepth++;
				case LeftParen: if (pDepth > 0) pDepth--;
					else return false;
				case RightBracket: kDepth++;
				case LeftBracket: if (kDepth > 0) kDepth--;
					else return false;
				case RightBrace: bDepth++;
				case LeftBrace: if (bDepth > 0) bDepth--;
					else return false;
				case Case, Default:
					if (pDepth == 0 && kDepth == 0 && bDepth == 0)
						return true;
				case Semicolon, Question:
					if (pDepth == 0 && kDepth == 0 && bDepth == 0)
						return false;
				default:
			}
			i--;
		}
		return false;
	}

	static function isInsideFunctionBody(tokens:TokenTable, blockOpen:Int):Bool {
		// Walk backward across nested `{` blocks looking for a `Function` keyword header (or control-flow inside one).
		var current = blockOpen;
		var hops = 0;
		while (current >= 0 && hops < 16) {
			hops++;
			if (looksLikeFunctionBodyBrace(tokens, current))
				return true;
			// Reject class/struct/interface/enum/typedef declarations directly owning this brace.
			if (looksLikeTypeDeclBrace(tokens, current))
				return false;
			// Walk out to enclosing `{`.
			var depth = 0, scan = current - 1, parent = -1;
			while (scan >= 0) {
				switch tokens.kind(TokenId.ofRow(scan)) {
					case RightBrace: depth++;
					case LeftBrace:
						if (depth == 0) {
							parent = scan;
							break;
						}
						depth--;
					default:
				}
				scan--;
			}
			current = parent;
		}
		return false;
	}

	static function looksLikeFunctionBodyBrace(tokens:TokenTable, braceIdx:Int):Bool {
		var pDepth = 0, kDepth = 0, angleDepth = 0, i = braceIdx - 1;
		while (i >= 0) {
			var kind = tokens.kind(TokenId.ofRow(i));
			switch kind {
				case RightParen: pDepth++;
				case LeftParen: if (pDepth > 0) pDepth--;
					else return false;
				case RightBracket: kDepth++;
				case LeftBracket: if (kDepth > 0) kDepth--;
					else return false;
				case Greater: angleDepth++;
				case Less: if (angleDepth > 0) angleDepth--;
				case Function:
					if (pDepth == 0 && kDepth == 0 && angleDepth == 0)
						return true;
				case Arrow:
					if (pDepth == 0 && kDepth == 0 && angleDepth == 0)
						return true;
				case Class, Struct, Interface, Enum, Typedef, Semicolon, LeftBrace, RightBrace:
					if (pDepth == 0 && kDepth == 0 && angleDepth == 0)
						return false;
				default:
			}
			i--;
		}
		return false;
	}

	static function looksLikeTypeDeclBrace(tokens:TokenTable, braceIdx:Int):Bool {
		var pDepth = 0, kDepth = 0, angleDepth = 0, i = braceIdx - 1;
		while (i >= 0) {
			var kind = tokens.kind(TokenId.ofRow(i));
			switch kind {
				case RightParen: pDepth++;
				case LeftParen: if (pDepth > 0) pDepth--;
					else return false;
				case RightBracket: kDepth++;
				case LeftBracket: if (kDepth > 0) kDepth--;
					else return false;
				case Greater: angleDepth++;
				case Less: if (angleDepth > 0) angleDepth--;
				case Class, Struct, Interface, Enum, Typedef:
					if (pDepth == 0 && kDepth == 0 && angleDepth == 0)
						return true;
				case Semicolon, LeftBrace, RightBrace, Function, If, Else, For, While, Do, Switch, Try, Catch:
					if (pDepth == 0 && kDepth == 0 && angleDepth == 0)
						return false;
				default:
			}
			i--;
		}
		return false;
	}

	static function isWriteOccurrence(tokens:TokenTable, tokIdx:Int):Bool {
		if (tokIdx + 1 < tokens.length) {
			switch tokens.kind(TokenId.ofRow(tokIdx + 1)) {
				case Assign, PlusAssign, MinusAssign, StarAssign, SlashAssign, PercentAssign, AndAssign, OrAssign,
					XorAssign, Increment, Decrement:
					return true;
				default:
			}
		}
		if (tokIdx > 0) {
			switch tokens.kind(TokenId.ofRow(tokIdx - 1)) {
				case Increment, Decrement:
					return true;
				default:
			}
		}
		return false;
	}

	static function isVarOrFinalDeclarator(tokens:TokenTable, nameIndex:Int):Bool {
		if (nameIndex < 1)
			return false;
		var prevKind = tokens.kind(TokenId.ofRow(nameIndex - 1));
		if (prevKind == TokenKind.Var || prevKind == TokenKind.Final)
			return true;
		if (prevKind != TokenKind.Comma)
			return false;
		var depth = 0, cursor = nameIndex - 1;
		while (cursor >= 0) {
			var kind = tokens.kind(TokenId.ofRow(cursor));
			switch kind {
				case RightParen, RightBracket, RightBrace:
					depth++;
				case LeftParen, LeftBracket:
					if (depth > 0)
						depth--;
					else
						return false;
				case LeftBrace:
					if (depth == 0)
						return false;
					depth--;
				case Semicolon, Return, If, While, Do, For, Switch, Function, Class, Struct, Interface, Enum,
					Typedef:
					if (depth == 0)
						return false;
				case Var, Final:
					if (depth == 0)
						return true;
				default:
			}
			cursor--;
		}
		return false;
	}

	static function isUsefulExplicitType(type:CompilerType):Bool
		return switch type {
			case TDynamic, TVoid, TNull, TNever, TMonomorph(_): false;
			default: true;
		};

	static function isUsableParamType(type:CompilerType):Bool
		return switch type {
			case TVoid, TNull, TNever, TMonomorph(_): false;
			default: true;
		};

	static function formatStubType(type:Null<AstType>, subst:Null<Map<String, String>>):String {
		if (type == null)
			return "Dynamic";
		return switch type {
			case ErrorType(_), InferredType: "Dynamic";
			case IntType: "Int";
			case BoolType: "Bool";
			case FloatType: "Float";
			case StringType: "String";
			case VoidType: "Void";
			case NativeAbstractType(declaration, tag): '$declaration<"$tag">';
			case NamedType(name): subst != null && subst.exists(name) ? subst.get(name) : name;
			case AppliedType(name, args):
				'$name<${[for (arg in args) formatStubType(arg, subst)].join(", ")}>';
			case ArrayType(element): 'Array<${formatStubType(element, subst)}>';
			case MapType(key, value):
				'Map<${formatStubType(key, subst)}, ${formatStubType(value, subst)}>';
			case NullableType(element): 'Null<${formatStubType(element, subst)}>';
			case FunctionType(args, ret, _):
				var argText = [for (arg in args) formatStubType(arg, subst)].join(", ");
				args.length == 1 ? '$argText -> ${formatStubType(ret, subst)}'
					: '($argText) -> ${formatStubType(ret, subst)}';
			case AnonymousType(fields):
				var items = [
					for (field in fields)
						(field.optional ? "?" : "") + field.name + ":" + formatStubType(field.type, subst)
				];
				'{ ${items.join(", ")} }';
		};
	}

	static function captureStringInterpolationFreeVars(file:SourceFile, start:Int, end:Int,
			outerLocalsByName:Map<String, {symKey:String,
		local:compiler.semantic.SemanticIndex.SemanticCompletionLocal}>,
			freeVars:Array<{name:String, typeText:String, symKey:String}>,
			seenFreeKeys:Map<String, Bool>, seenFreeNames:Map<String, Bool>):Bool {
		if (end - start < 3)
			return true;
		var raw = file.slice(start, end);
		if (CodeActionText.byteAt(raw, 0) != "'".code || CodeActionText.find(raw, "$") < 0)
			return true;
		function recordName(name:String):Bool {
			var entry = outerLocalsByName.get(name);
			if (entry == null || seenFreeKeys.exists(entry.symKey))
				return true;
			if (seenFreeNames.exists(name))
				return false;
			var resolvedType = Monomorphs.follow(entry.local.type);
			if (!isUsableParamType(resolvedType))
				return false;
			seenFreeKeys.set(entry.symKey, true);
			seenFreeNames.set(name, true);
			freeVars.push({
				name: name,
				typeText: LanguageService.compilerTypeName(resolvedType),
				symKey: entry.symKey
			});
			return true;
		}
		var i = 1, limit = raw.byteLength() - 1;
		while (i < limit) {
			var c = CodeActionText.byteAt(raw, i);
			if (c == "\\".code) {
				i += 2;
				continue;
			}
			if (c != "$".code || i + 1 >= limit) {
				i++;
				continue;
			}
			var next = CodeActionText.byteAt(raw, i + 1);
			if (next == "$".code) {
				i += 2;
				continue;
			}
			if (next == "{".code) {
				var exprStart = i + 2, depth = 1, j = exprStart;
				while (j < limit && depth > 0) {
					var cc = CodeActionText.byteAt(raw, j);
					if (cc == "{".code)
						depth++;
					else if (cc == "}".code)
						depth--;
					j++;
				}
				if (depth == 0) {
					var inner = CodeActionText.substring(raw, exprStart, j - 1);
					var innerTokens:Null<Array<compiler.syntax.Token>> = null;
					try
						innerTokens = new compiler.syntax.Lexer(new SourceFile(file.path, inner)).tokenize()
					catch (_:CompileError) {}
					if (innerTokens != null) {
						for (k in 0...innerTokens.length) {
							var tok = innerTokens[k];
							if (tok.kind != TokenKind.Identifier)
								continue;
							if (k > 0 && (innerTokens[k - 1].kind == TokenKind.Dot
								|| innerTokens[k - 1].kind == TokenKind.QuestionDot))
								continue;
							if (!recordName(tok.text))
								return false;
						}
					}
					i = j;
					continue;
				}
			}
			if ((next >= "a".code && next <= "z".code) || (next >= "A".code && next <= "Z".code)
				|| next == "_".code) {
				var idStart = i + 1, j = idStart + 1;
				while (j < limit) {
					var cc = CodeActionText.byteAt(raw, j);
					if ((cc >= "a".code && cc <= "z".code) || (cc >= "A".code && cc <= "Z".code)
						|| (cc >= "0".code && cc <= "9".code) || cc == "_".code)
						j++;
					else
						break;
				}
				if (!recordName(CodeActionText.substring(raw, idStart, j)))
					return false;
				i = j;
				continue;
			}
			i++;
		}
		return true;
	}
}
