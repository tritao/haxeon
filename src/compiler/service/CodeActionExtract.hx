package compiler.service;

import compiler.service.CodeActionText;

import compiler.core.Source.SourceSpan;
import compiler.modules.ModuleState;
import compiler.service.LanguageService.CodeAction;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Token.TokenKind;
import compiler.syntax.TokenTable;
import compiler.types.Monomorphs;

/**
 * `Extract to local variable` and `Extract to function` refactoring code actions.
 */
@:allow(compiler.service)
class CodeActionExtract {
	// --- Extract function refactoring (refactor.extract) ---

	static function addExtractFunctionAction(service:LanguageService, state:ModuleState, start:Int, end:Int,
			result:Array<CodeAction>):Void {
		if (end <= start)
			return;
		var file = state.source;
		if (start < 0 || end > file.bytes.length)
			return;
		var selStart = start, selEnd = end;
		while (selStart < selEnd && CodeActionSyntax.isAsciiSpace(file.bytes.get(selStart)))
			selStart++;
		while (selEnd > selStart && CodeActionSyntax.isAsciiSpace(file.bytes.get(selEnd - 1)))
			selEnd--;
		if (selEnd <= selStart)
			return;

		var tokens = LanguageService.effectiveTokens(state);
		if (tokens == null || tokens.length == 0)
			return;

		var firstTok = -1, lastTok = -1;
		for (index in 0...tokens.length) {
			var tok = TokenId.ofRow(index);
			var ts = tokens.start(tok), te = tokens.end(tok);
			if (te <= selStart)
				continue;
			if (ts >= selEnd)
				break;
			if (firstTok < 0)
				firstTok = index;
			lastTok = index;
		}
		if (firstTok < 0 || lastTok < firstTok)
			return;
		if (tokens.start(TokenId.ofRow(firstTok)) != selStart || tokens.end(TokenId.ofRow(lastTok)) != selEnd)
			return;
		if (tokens.kind(TokenId.ofRow(lastTok)) == TokenKind.Eof)
			return;

		state = service.ensureBodiesIndexed(state, null, selStart);
		var ast = LanguageService.effectiveAst(state);
		var model = service.modelOf(state);
		if (ast == null || model == null)
			return;

		var enclosing = findEnclosingFunctionForRange(ast, tokens, selStart, selEnd, firstTok, lastTok);
		if (enclosing == null)
			return;

		if (!validateCompleteStatements(tokens, enclosing.bodyOpen, enclosing.bodyClose, firstTok, lastTok))
			return;

		if (hasUnboundLoopJump(tokens, firstTok, lastTok))
			return;

		var returnInfo = analyzeExtractedReturns(tokens, firstTok, lastTok);
		if (returnInfo == null)
			return;

		// Check single trailing return: resolve return type.
		var returnTypeText = "Void";
		var isReturning = returnInfo.hasTrailingReturn;
		if (isReturning) {
			if (enclosing.fn.result.match(VoidType))
				return;
			var resolvedRet = resolveExtractedReturnType(model, enclosing.fn, tokens, returnInfo.returnExprStartTok);
			if (resolvedRet == null)
				return;
			returnTypeText = resolvedRet;
		}

		// Collect enclosing function locals and classify free variables vs locals declared inside selection.
		var enclosingFnStart = enclosing.fn.span.start;
		var enclosingFnEnd = enclosing.fn.span.end;
		var outerLocalsById:Map<String, compiler.semantic.SemanticIndex.SemanticCompletionLocal> = [];
		var outerLocalsByName:Map<String, {symKey:String,
			local:compiler.semantic.SemanticIndex.SemanticCompletionLocal}> = [];
		var innerLocalsById:Map<String, compiler.semantic.SemanticIndex.SemanticCompletionLocal> = [];
		var allLocalNames:Map<String, Bool> = [];
		for (local in model.index.declaredLocals()) {
			if (local.declaration.start < enclosingFnStart || local.declaration.end > enclosingFnEnd)
				continue;
			allLocalNames.set(local.name, true);
			var symId = model.index.symbolIdAt(local.declaration.start);
			if (symId == null)
				continue;
			var key:String = symId;
			if (local.declaration.end <= selStart) {
				outerLocalsById.set(key, local);
				var existing = outerLocalsByName.get(local.name);
				if (existing == null || local.declaration.start > existing.local.declaration.start)
					outerLocalsByName.set(local.name, {symKey: key, local: local});
			} else if (local.declaration.start >= selStart && local.declaration.end <= selEnd)
				innerLocalsById.set(key, local);
		}

		// Reject if any local declared inside the selection is referenced after the selection.
		for (symKey in innerLocalsById.keys()) {
			var locs = model.index.locations(symKey);
			for (loc in locs)
				if (loc.start > selEnd)
					return;
		}

		// Find free variables read/written in the selection in first-seen order.
		var freeVars:Array<{name:String, typeText:String, symKey:String}> = [];
		var seenFreeKeys:Map<String, Bool> = [];
		var seenFreeNames:Map<String, Bool> = [];
		var mutatedFreeKeys:Map<String, Bool> = [];
		for (i in firstTok...lastTok + 1) {
			var tok = TokenId.ofRow(i);
			var kind = tokens.kind(tok);
			if (kind == TokenKind.StringLiteral) {
				if (!CodeActionSyntax.captureStringInterpolationFreeVars(file, tokens.start(tok), tokens.end(tok),
					outerLocalsByName, freeVars, seenFreeKeys, seenFreeNames))
					return;
				continue;
			}
			if (kind != TokenKind.Identifier)
				continue;
			if (i > 0) {
				var prevKind = tokens.kind(TokenId.ofRow(i - 1));
				if (prevKind == TokenKind.Dot || prevKind == TokenKind.QuestionDot)
					continue;
			}
			var tokStart = tokens.start(tok);
			var symId = model.index.symbolIdAt(tokStart);
			if (symId == null)
				continue;
			var symKey:String = symId;
			var local = outerLocalsById.get(symKey);
			if (local == null)
				continue;
			if (CodeActionSyntax.isWriteOccurrence(tokens, i))
				mutatedFreeKeys.set(symKey, true);
			if (!seenFreeKeys.exists(symKey)) {
				if (seenFreeNames.exists(local.name))
					return;
				var resolvedType = Monomorphs.follow(local.type);
				if (!CodeActionSyntax.isUsableParamType(resolvedType))
					return;
				seenFreeKeys.set(symKey, true);
				seenFreeNames.set(local.name, true);
				freeVars.push({
					name: local.name,
					typeText: LanguageService.compilerTypeName(resolvedType),
					symKey: symKey
				});
			}
		}

		// Reject if any mutated free variable is used after the selection.
		for (symKey in mutatedFreeKeys.keys()) {
			var locs = model.index.locations(symKey);
			for (loc in locs)
				if (loc.start > selEnd)
					return;
		}

		// Reject `this` inside static or module-level functions (shouldn't occur in valid code, guard defensively).
		if (!enclosing.isClassMethod || enclosing.isStatic) {
			for (i in firstTok...lastTok + 1)
				if (tokens.kind(TokenId.ofRow(i)) == TokenKind.This)
					return;
		}

		// Choose non-colliding function name: `extracted`, `extracted2`, ...
		var usedNames = collectExtractFunctionUsedNames(ast, enclosing.cls, allLocalNames);
		var fnName = "extracted";
		var suffix = 2;
		while (usedNames.exists(fnName) || CodeActionSyntax.isReservedKeyword(fnName)) {
			fnName = "extracted" + suffix;
			suffix++;
		}

		var paramsDecl = [for (fv in freeVars) fv.name + ":" + fv.typeText].join(", ");
		var argsCall = [for (fv in freeVars) fv.name].join(", ");
		var modifier = (enclosing.isClassMethod && enclosing.isStatic) ? "static function" : "function";
		var header = '$modifier $fnName($paramsDecl):$returnTypeText';
		var callReplacement = isReturning ? 'return $fnName($argsCall);' : '$fnName($argsCall);';

		var closeBraceEnd = tokens.end(TokenId.ofRow(enclosing.bodyClose));
		var isMultiline = CodeActionText.find(file.text, "\n") >= 0;
		var insertionText = "";
		if (!isMultiline) {
			var rawInline = file.slice(selStart, selEnd);
			insertionText = ' $header { $rawInline }';
		} else {
			var newline = CodeActionText.find(file.text, "\r\n") >= 0 ? "\r\n" : "\n";
			var fnStart = enclosing.fn.span.start;
			var fnLineStart = SourceEdits.lineStartAt(file, fnStart);
			var fnIndent = SourceEdits.isBlank(file, fnLineStart, fnStart) ? file.slice(fnLineStart,
				fnStart) : CodeActionSyntax.leadingWhitespace(file, fnLineStart);
			var stepIndent = CodeActionSyntax.detectStepIndent(file, enclosing.bodyOpen, enclosing.bodyClose, tokens,
				fnIndent);
			var targetBodyIndent = fnIndent + stepIndent;

			var selLineStart = SourceEdits.lineStartAt(file, selStart);
			var selIndent = SourceEdits.isBlank(file, selLineStart, selStart) ? file.slice(selLineStart,
				selStart) : CodeActionSyntax.leadingWhitespace(file, selLineStart);

			var rawBody = file.slice(selStart, selEnd);
			var rawLines = rawBody.split("\n");
			var bodyBuf = new std.text.StringBuilder();
			for (idx in 0...rawLines.length) {
				if (idx > 0)
					bodyBuf.append(newline);
				var line = rawLines[idx];
				if ((line).endsWith("\r"))
					line = CodeActionText.substr(line, 0, line.byteLength() - 1);
				if (idx == 0) {
					bodyBuf.append(targetBodyIndent);
					bodyBuf.append(line);
				} else if ((line).trim().byteLength() == 0) {
					// Preserve blank lines without trailing whitespace.
				} else if (selIndent.byteLength() > 0 && (line).startsWith(selIndent)) {
					bodyBuf.append(targetBodyIndent);
					bodyBuf.append(CodeActionText.substr(line, selIndent.byteLength()));
				} else {
					bodyBuf.append(targetBodyIndent);
					bodyBuf.append(line);
				}
			}
			insertionText = newline + newline + fnIndent + header + " {" + newline + bodyBuf.toString() + newline
				+ fnIndent + "}";
		}

		if (selEnd > closeBraceEnd)
			return;

		result.push({
			id: "refactor.extract:function:" + selStart + ":" + selEnd,
			title: "Extract to function",
			diagnostic: null,
			preferred: false,
			kind: "refactor.extract",
			edits: [
				{
					path: file.path,
					span: new SourceSpan(file, selStart, selEnd),
					replacement: callReplacement,
					revision: state.revision,
					stale: false
				},
				{
					path: file.path,
					span: new SourceSpan(file, closeBraceEnd, closeBraceEnd),
					replacement: insertionText,
					revision: state.revision,
					stale: false
				}
			]
		});
	}

	static function findEnclosingFunctionForRange(ast:AstProgram, tokens:TokenTable, selStart:Int, selEnd:Int,
			firstTok:Int, lastTok:Int):Null<{
				fn:AstFunction,
				cls:Null<AstClass>,
				isClassMethod:Bool,
				isStatic:Bool,
				bodyOpen:Int,
				bodyClose:Int
			}> {
		var best:Null<{
			fn:AstFunction,
			cls:Null<AstClass>,
			isClassMethod:Bool,
			isStatic:Bool,
			bodyOpen:Int,
			bodyClose:Int
		}> = null;
		var bestSize = 0x7fffffff;

		function consider(fn:AstFunction, cls:Null<AstClass>, isClassMethod:Bool):Void {
			if (fn.span.start >= selStart || fn.span.end <= selEnd)
				return;
			var size = fn.span.end - fn.span.start;
			if (size >= bestSize)
				return;
			var braces = findFunctionBodyBraces(tokens, fn);
			if (braces == null)
				return;
			if (firstTok <= braces.open || lastTok >= braces.close)
				return;
			bestSize = size;
			best = {
				fn: fn,
				cls: cls,
				isClassMethod: isClassMethod,
				isStatic: isClassMethod && fn.isStatic,
				bodyOpen: braces.open,
				bodyClose: braces.close
			};
		}

		for (fn in ast.functions)
			consider(fn, null, false);
		for (cls in ast.classes)
			for (method in cls.methods)
				consider(method, cls, true);
		return best;
	}

	static function findFunctionBodyBraces(tokens:TokenTable, fn:AstFunction):Null<{open:Int, close:Int}> {
		// Walk backward from the end of `fn.span` past trailing whitespace/semicolon to find closing `}`.
		var closeIdx = -1;
		for (i in 0...tokens.length) {
			var tok = TokenId.ofRow(tokens.length - 1 - i);
			if (tokens.end(tok) > fn.span.end)
				continue;
			if (tokens.start(tok) < fn.span.start)
				break;
			var kind = tokens.kind(tok);
			if (kind == TokenKind.Semicolon || kind == TokenKind.Eof)
				continue;
			if (kind == TokenKind.RightBrace)
				closeIdx = tokens.length - 1 - i;
			break;
		}
		if (closeIdx < 0)
			return null;
		var depth = 1, openIdx = -1, cursor = closeIdx - 1;
		while (cursor >= 0 && tokens.start(TokenId.ofRow(cursor)) >= fn.span.start) {
			switch tokens.kind(TokenId.ofRow(cursor)) {
				case RightBrace:
					depth++;
				case LeftBrace:
					depth--;
					if (depth == 0) {
						openIdx = cursor;
						break;
					}
				default:
			}
			cursor--;
		}
		if (openIdx < 0)
			return null;
		// Reject expression-bodied functions whose last token happens to be an object literal `{ ... }`.
		if (!CodeActionSyntax.looksLikeFunctionBodyBrace(tokens, openIdx))
			return null;
		return {open: openIdx, close: closeIdx};
	}

	static function validateCompleteStatements(tokens:TokenTable, bodyOpen:Int, bodyClose:Int, firstTok:Int,
			lastTok:Int):Bool {
		if (firstTok <= bodyOpen || lastTok >= bodyClose)
			return false;
		// Previous token must be a statement boundary.
		var prevKind = tokens.kind(TokenId.ofRow(firstTok - 1));
		switch prevKind {
			case Semicolon, LeftBrace, RightBrace:
			case Colon:
				if (!CodeActionSyntax.isCaseOrDefaultColon(tokens, firstTok - 1))
					return false;
			default:
				return false;
		}
		// Reject selection starting with tokens that cannot start a standalone statement.
		var firstKind = tokens.kind(TokenId.ofRow(firstTok));
		switch firstKind {
			case Semicolon, RightBrace, RightParen, RightBracket, Comma, Colon, Else, Catch, Case, Default,
				Public, Private, Static, Package, Import, Class, Struct, Interface, Enum, Typedef:
				return false;
			default:
		}
		// Last token must close a statement (`;` or `}`).
		var lastKind = tokens.kind(TokenId.ofRow(lastTok));
		if (lastKind != TokenKind.Semicolon && lastKind != TokenKind.RightBrace)
			return false;
		// Reject splitting `if (...) { ... } else ...`, `try { ... } catch ...`, or `do { ... } while ...`.
		if (lastKind == TokenKind.RightBrace && lastTok + 1 < bodyClose) {
			var nextKind = tokens.kind(TokenId.ofRow(lastTok + 1));
			if (nextKind == TokenKind.Else || nextKind == TokenKind.Catch)
				return false;
			if (firstKind == TokenKind.Do && nextKind == TokenKind.While)
				return false;
		}
		// Verify balanced delimiters across the selection (staying within the same block).
		var paren = 0, bracket = 0, brace = 0;
		for (i in firstTok...lastTok + 1) {
			switch tokens.kind(TokenId.ofRow(i)) {
				case LeftParen: paren++;
				case RightParen:
					paren--;
					if (paren < 0)
						return false;
				case LeftBracket: bracket++;
				case RightBracket:
					bracket--;
					if (bracket < 0)
						return false;
				case LeftBrace: brace++;
				case RightBrace:
					brace--;
					if (brace < 0)
						return false;
				default:
			}
		}
		return paren == 0 && bracket == 0 && brace == 0;
	}

	static function hasUnboundLoopJump(tokens:TokenTable, firstTok:Int, lastTok:Int):Bool {
		var loopRanges:Array<{start:Int, end:Int}> = [];
		var i = firstTok;
		while (i <= lastTok) {
			var kind = tokens.kind(TokenId.ofRow(i));
			if (kind == TokenKind.Do) {
				var bodyStart = i + 1;
				if (bodyStart <= lastTok && tokens.kind(TokenId.ofRow(bodyStart)) == TokenKind.LeftBrace) {
					var close = CodeActionSyntax.findMatchingRightBrace(tokens, bodyStart, lastTok);
					if (close >= 0)
						loopRanges.push({start: bodyStart, end: close});
				}
			} else if (kind == TokenKind.For || kind == TokenKind.While) {
				// Skip `while (...)` tail of a `do { ... } while (...);`.
				var isDoTail = i > firstTok && tokens.kind(TokenId.ofRow(i - 1)) == TokenKind.RightBrace
					&& CodeActionSyntax.isDoWhileTail(tokens, i - 1, firstTok);
				if (!isDoTail) {
					var cur = i + 1;
					if (cur <= lastTok && tokens.kind(TokenId.ofRow(cur)) == TokenKind.LeftParen) {
						var closeParen = CodeActionSyntax.findMatchingRightParen(tokens, cur, lastTok);
						cur = closeParen >= 0 ? closeParen + 1 : lastTok + 1;
					}
					if (cur <= lastTok) {
						if (tokens.kind(TokenId.ofRow(cur)) == TokenKind.LeftBrace) {
							var close = CodeActionSyntax.findMatchingRightBrace(tokens, cur, lastTok);
							if (close >= 0)
								loopRanges.push({start: cur, end: close});
						} else {
							var stmtEnd = CodeActionSyntax.findSingleStmtEnd(tokens, cur, lastTok);
							if (stmtEnd >= cur)
								loopRanges.push({start: cur, end: stmtEnd});
						}
					}
				}
			}
			i++;
		}
		for (k in firstTok...lastTok + 1) {
			var kind = tokens.kind(TokenId.ofRow(k));
			if (kind == TokenKind.Break || kind == TokenKind.Continue) {
				var insideLoop = false;
				for (range in loopRanges)
					if (k >= range.start && k <= range.end) {
						insideLoop = true;
						break;
					}
				if (!insideLoop)
					return true;
			}
		}
		return false;
	}

	static function analyzeExtractedReturns(tokens:TokenTable, firstTok:Int,
			lastTok:Int):Null<{
				hasTrailingReturn:Bool,
				returnExprStartTok:Int
			}> {
		// Ignore `return` inside nested functions or braced arrow lambdas.
		var nestedFnRanges:Array<{start:Int, end:Int}> = [];
		for (i in firstTok...lastTok + 1) {
			var kind = tokens.kind(TokenId.ofRow(i));
			if (kind == TokenKind.Function) {
				var cur = i + 1;
				var pDepth = 0, kDepth = 0;
				while (cur <= lastTok) {
					var ck = tokens.kind(TokenId.ofRow(cur));
					if (ck == TokenKind.LeftParen)
						pDepth++;
					else if (ck == TokenKind.RightParen && pDepth > 0)
						pDepth--;
					else if (ck == TokenKind.LeftBracket)
						kDepth++;
					else if (ck == TokenKind.RightBracket && kDepth > 0)
						kDepth--;
					else if (pDepth == 0 && kDepth == 0) {
						if (ck == TokenKind.LeftBrace) {
							var prevK = tokens.kind(TokenId.ofRow(cur - 1));
							if (prevK != TokenKind.Colon) {
								var close = CodeActionSyntax.findMatchingRightBrace(tokens, cur, lastTok);
								if (close >= 0)
									nestedFnRanges.push({start: cur, end: close});
								break;
							}
						} else if (ck == TokenKind.Semicolon) {
							break;
						}
					}
					cur++;
				}
			} else if (kind == TokenKind.Arrow && i + 1 <= lastTok
				&& tokens.kind(TokenId.ofRow(i + 1)) == TokenKind.LeftBrace) {
				var close = CodeActionSyntax.findMatchingRightBrace(tokens, i + 1, lastTok);
				if (close >= 0)
					nestedFnRanges.push({start: i + 1, end: close});
			}
		}

		var returns:Array<{idx:Int, braceDepth:Int}> = [];
		var braceDepth = 0;
		for (i in firstTok...lastTok + 1) {
			var kind = tokens.kind(TokenId.ofRow(i));
			if (kind == TokenKind.LeftBrace)
				braceDepth++;
			else if (kind == TokenKind.RightBrace && braceDepth > 0)
				braceDepth--;
			else if (kind == TokenKind.Return) {
				var inNested = false;
				for (range in nestedFnRanges)
					if (i >= range.start && i <= range.end) {
						inNested = true;
						break;
					}
				if (!inNested)
					returns.push({idx: i, braceDepth: braceDepth});
			}
		}
		if (returns.length == 0)
			return {hasTrailingReturn: false, returnExprStartTok: -1};
		if (returns.length > 1)
			return null;
		var single = returns[0];
		if (single.braceDepth != 0)
			return null;
		// Bare `return;` is rejected.
		if (single.idx + 1 >= lastTok)
			return null;
		// Confirm the `return expr;` runs straight to `lastTok` (the trailing `;`).
		var p = 0, k = 0, b = 0, semi = -1;
		for (i in single.idx + 1...lastTok + 1) {
			switch tokens.kind(TokenId.ofRow(i)) {
				case LeftParen: p++;
				case RightParen: if (p > 0) p--;
				case LeftBracket: k++;
				case RightBracket: if (k > 0) k--;
				case LeftBrace: b++;
				case RightBrace: if (b > 0) b--;
				case Semicolon:
					if (p == 0 && k == 0 && b == 0) {
						semi = i;
						break;
					}
				default:
			}
		}
		if (semi != lastTok)
			return null;
		return {hasTrailingReturn: true, returnExprStartTok: single.idx + 1};
	}

	static function resolveExtractedReturnType(model:compiler.semantic.SemanticModel, fn:AstFunction,
			tokens:TokenTable, exprStartTok:Int):Null<String> {
		if (!fn.result.match(InferredType) && !fn.result.match(ErrorType(_)) && !fn.result.match(VoidType))
			return CodeActionSyntax.formatStubType(fn.result, null);
		if (fn.nameSpan != null) {
			var fnSymId = model.index.symbolIdAt(fn.nameSpan.start);
			if (fnSymId != null) {
				var sig = model.index.signature(fnSymId);
				if (sig != null && sig.result.byteLength() > 0 && sig.result != "_" && sig.result != "Void")
					return sig.result;
			}
		}
		if (exprStartTok >= 0 && exprStartTok < tokens.length) {
			var exprType = model.index.typeAt(tokens.start(TokenId.ofRow(exprStartTok)));
			if (exprType != null) {
				var resolved = Monomorphs.follow(exprType);
				if (CodeActionSyntax.isUsableParamType(resolved))
					return LanguageService.compilerTypeName(resolved);
			}
		}
		return null;
	}

	static function collectExtractFunctionUsedNames(ast:AstProgram, enclosingClass:Null<AstClass>,
			localNames:Map<String, Bool>):Map<String, Bool> {
		var used:Map<String, Bool> = [];
		for (name in localNames.keys())
			used.set(name, true);
		if (enclosingClass != null) {
			for (field in enclosingClass.fields)
				used.set(field.name, true);
			for (method in enclosingClass.methods)
				used.set(method.name, true);
		} else {
			for (fn in ast.functions)
				used.set(fn.name, true);
			for (cls in ast.classes)
				used.set(cls.name, true);
			for (en in ast.enums)
				used.set(en.name, true);
			for (iface in ast.interfaces)
				used.set(iface.name, true);
			for (alias in ast.aliases)
				used.set(alias.name, true);
			for (abs in ast.abstracts)
				used.set(abs.name, true);
			for (entry in ast.imports)
				used.set(entry.alias != null ? entry.alias : LanguageService.sourceName(entry.path), true);
		}
		return used;
	}

	// --- Extract local variable refactoring (refactor.extract) ---

	static function addExtractLocalVariableAction(service:LanguageService, state:ModuleState, start:Int, end:Int,
			result:Array<CodeAction>):Void {
		if (end <= start)
			return;
		var file = state.source;
		if (start < 0 || end > file.bytes.length)
			return;
		// Trim leading and trailing ASCII whitespace inside the selection.
		var selStart = start, selEnd = end;
		while (selStart < selEnd && CodeActionSyntax.isAsciiSpace(file.bytes.get(selStart)))
			selStart++;
		while (selEnd > selStart && CodeActionSyntax.isAsciiSpace(file.bytes.get(selEnd - 1)))
			selEnd--;
		if (selEnd <= selStart)
			return;

		var tokens = LanguageService.effectiveTokens(state);
		if (tokens == null || tokens.length == 0)
			return;

		// Match exact token boundaries for the trimmed selection.
		var firstTok = -1, lastTok = -1;
		for (index in 0...tokens.length) {
			var tok = TokenId.ofRow(index);
			var ts = tokens.start(tok), te = tokens.end(tok);
			if (te <= selStart)
				continue;
			if (ts >= selEnd)
				break;
			if (firstTok < 0)
				firstTok = index;
			lastTok = index;
		}
		if (firstTok < 0 || lastTok < firstTok)
			return;
		if (tokens.start(TokenId.ofRow(firstTok)) != selStart || tokens.end(TokenId.ofRow(lastTok)) != selEnd)
			return;

		if (!isExtractableExpression(tokens, firstTok, lastTok))
			return;

		var stmtInfo = findEnclosingBlockStatement(tokens, firstTok);
		if (stmtInfo == null)
			return;

		var exprText = file.slice(selStart, selEnd);
		var baseName = suggestExtractedName(tokens, firstTok, lastTok);
		var usedNames = collectLocalNamesInScope(service, state, stmtInfo.blockOpen, stmtInfo.blockClose,
			stmtInfo.stmtStart);
		var name = baseName;
		var suffix = 2;
		while (usedNames.exists(name) || CodeActionSyntax.isReservedKeyword(name)) {
			name = baseName + suffix;
			suffix++;
		}

		var stmtOffset = tokens.start(TokenId.ofRow(stmtInfo.stmtStart));
		var lineStart = SourceEdits.lineStartAt(file, stmtOffset);
		var onOwnLine = SourceEdits.isBlank(file, lineStart, stmtOffset);
		var newline = CodeActionText.find(file.text, "\r\n") >= 0 ? "\r\n" : "\n";
		var indent = onOwnLine ? file.slice(lineStart, stmtOffset) : "";
		var insertOffset = stmtOffset;
		var sep = onOwnLine ? (newline + indent) : " ";

		var edits:Array<compiler.service.LanguageService.TextEdit>;
		if (insertOffset == selStart) {
			edits = [
				{
					path: file.path,
					span: new SourceSpan(file, selStart, selEnd),
					replacement: 'final $name = $exprText;$sep$name',
					revision: state.revision,
					stale: false
				}
			];
		} else {
			edits = [
				{
					path: file.path,
					span: new SourceSpan(file, insertOffset, insertOffset),
					replacement: 'final $name = $exprText;$sep',
					revision: state.revision,
					stale: false
				},
				{
					path: file.path,
					span: new SourceSpan(file, selStart, selEnd),
					replacement: name,
					revision: state.revision,
					stale: false
				}
			];
		}

		result.push({
			id: "refactor.extract:local-variable:" + selStart + ":" + selEnd,
			title: "Extract to local variable",
			diagnostic: null,
			preferred: false,
			kind: "refactor.extract",
			edits: edits
		});
	}

	static function isExtractableExpression(tokens:TokenTable, firstTok:Int, lastTok:Int):Bool {
		var firstKind = tokens.kind(TokenId.ofRow(firstTok));
		// Reject statement/declaration keywords at the start of selection.
		switch firstKind {
			case Var, Final, Function, Class, Struct, Interface, Enum, Typedef, Package, Import, Public, Private,
				Static, Inline, Defer, Throw, For, While, Do, Break, Continue, Case, Default, Return, Catch,
				Semicolon, Comma, Colon, RightParen, RightBracket, RightBrace, Dot, QuestionDot:
				return false;
			default:
		}
		// Reject an entire `{ ... }` block statement.
		if (firstKind == LeftBrace) {
			var depth = 0, i = firstTok;
			while (i <= lastTok) {
				switch tokens.kind(TokenId.ofRow(i)) {
					case LeftBrace: depth++;
					case RightBrace:
						depth--;
						if (depth == 0 && i == lastTok)
							return false;
					default:
				}
				i++;
			}
		}
		// Reject trivial single identifier / this / bool / null.
		if (firstTok == lastTok) {
			switch firstKind {
				case Identifier, This, BoolTrue, BoolFalse:
					return false;
				case Integer, Float, StringLiteral, RegexLiteral:
					return true;
				default:
					return false;
			}
		}
		// Reject trailing member access (`obj.foo` when only `foo` is selected).
		if (firstTok > 0) {
			var prevKind = tokens.kind(TokenId.ofRow(firstTok - 1));
			if (prevKind == Dot || prevKind == QuestionDot)
				return false;
		}
		// Reject assignment LHS or increment/decrement target.
		if (lastTok + 1 < tokens.length) {
			switch tokens.kind(TokenId.ofRow(lastTok + 1)) {
				case Assign, PlusAssign, MinusAssign, StarAssign, SlashAssign, PercentAssign, AndAssign, OrAssign,
					XorAssign, Increment, Decrement:
					return false;
				default:
			}
		}
		// Check balanced delimiters and disallow top-level semicolons or assignment operators.
		var paren = 0, bracket = 0, brace = 0;
		for (i in firstTok...lastTok + 1) {
			var kind = tokens.kind(TokenId.ofRow(i));
			switch kind {
				case LeftParen: paren++;
				case RightParen:
					paren--;
					if (paren < 0)
						return false;
				case LeftBracket: bracket++;
				case RightBracket:
					bracket--;
					if (bracket < 0)
						return false;
				case LeftBrace: brace++;
				case RightBrace:
					brace--;
					if (brace < 0)
						return false;
				case Semicolon, Assign, PlusAssign, MinusAssign, StarAssign, SlashAssign, PercentAssign, AndAssign,
					OrAssign, XorAssign:
					if (paren == 0 && bracket == 0 && brace == 0)
						return false;
				default:
			}
		}
		return paren == 0 && bracket == 0 && brace == 0;
	}

	/**
	 * Finds the enclosing statement inside a function body `{ ... }` block.
	 * Returns null if the selection is outside a function body block, inside a `case <pattern>:` pattern,
	 * or inside an expression-only function body without braces.
	 */
	static function findEnclosingBlockStatement(tokens:TokenTable, firstTok:Int):Null<{
		stmtStart:Int,
		blockOpen:Int,
		blockClose:Int
	}> {
		var pDepth = 0, kDepth = 0, bDepth = 0;
		var stmtStart = -1;
		var blockOpen = -1;
		var i = firstTok - 1;
		while (i >= 0) {
			var kind = tokens.kind(TokenId.ofRow(i));
			switch kind {
				case RightParen:
					// Refuse hoisting out of braceless `if (...) stmt;`, `for (...) stmt;`, or `while (...) stmt;`.
					if (pDepth == 0 && kDepth == 0 && bDepth == 0 && stmtStart < 0) {
						var matchOpen = CodeActionSyntax.findMatchingLeftParen(tokens, i);
						if (matchOpen > 0) {
							var beforeParen = tokens.kind(TokenId.ofRow(matchOpen - 1));
							if (beforeParen == If || beforeParen == For || beforeParen == While)
								return null;
						}
					}
					pDepth++;
				case LeftParen:
					if (pDepth > 0)
						pDepth--;
				case RightBracket:
					kDepth++;
				case LeftBracket:
					if (kDepth > 0)
						kDepth--;
				case Arrow, Else, Do, AndAnd, OrOr, NullCoalesce:
					// Refuse hoisting out of arrow lambda bodies, braceless `else`/`do`, or short-circuit guards.
					if (pDepth == 0 && kDepth == 0 && bDepth == 0 && stmtStart < 0)
						return null;
				case RightBrace:
					if (pDepth == 0 && kDepth == 0 && bDepth == 0 && stmtStart < 0)
						stmtStart = i + 1;
					bDepth++;
				case LeftBrace:
					if (pDepth == 0 && kDepth == 0 && bDepth == 0) {
						if (stmtStart < 0)
							stmtStart = i + 1;
						blockOpen = i;
						break;
					}
					if (bDepth > 0)
						bDepth--;
				case Semicolon:
					if (pDepth == 0 && kDepth == 0 && bDepth == 0 && stmtStart < 0)
						stmtStart = i + 1;
				case Colon:
					if (pDepth == 0 && kDepth == 0 && bDepth == 0 && stmtStart < 0) {
						// Only treat `:` as statement boundary when it closes a `case`/`default` arm.
						if (CodeActionSyntax.isCaseOrDefaultColon(tokens, i))
							stmtStart = i + 1;
					}
				case Case:
					// Selection is inside a `case <pattern>:` pattern before the `:`.
					if (pDepth == 0 && kDepth == 0 && bDepth == 0 && stmtStart < 0)
						return null;
				default:
			}
			i--;
		}
		if (blockOpen < 0 || stmtStart < 0 || stmtStart > firstTok)
			return null;
		// Verify `blockOpen` is actually a function body (or nested block inside a function body), not a class/type body.
		if (!CodeActionSyntax.isInsideFunctionBody(tokens, blockOpen))
			return null;
		// Find matching closing brace for `blockOpen`.
		var depth = 1, blockClose = -1, c = blockOpen + 1;
		while (c < tokens.length && depth > 0) {
			switch tokens.kind(TokenId.ofRow(c)) {
				case LeftBrace: depth++;
				case RightBrace:
					depth--;
					if (depth == 0) {
						blockClose = c;
						break;
					}
				default:
			}
			c++;
		}
		if (blockClose < 0)
			return null;
		if (tokens.kind(TokenId.ofRow(stmtStart)) == Else)
			return null;
		return {stmtStart: stmtStart, blockOpen: blockOpen, blockClose: blockClose};
	}

	static function suggestExtractedName(tokens:TokenTable, firstTok:Int, lastTok:Int):String {
		// Pattern 1: `new TypeName(...)` -> `typeName`
		if (tokens.kind(TokenId.ofRow(firstTok)) == New && firstTok + 1 <= lastTok) {
			var cur = firstTok + 1;
			while (cur + 2 <= lastTok && tokens.kind(TokenId.ofRow(cur + 1)) == Dot)
				cur += 2;
			if (tokens.kind(TokenId.ofRow(cur)) == Identifier) {
				var candidate = CodeActionSyntax.lowerFirst(tokens.text(TokenId.ofRow(cur)));
				if (CodeActionSyntax.isSimpleIdentifier(candidate) && !CodeActionSyntax.isReservedKeyword(candidate))
					return candidate;
			}
		}
		// Pattern 2: Call expression ending with `)` -> derive from callee name.
		if (tokens.kind(TokenId.ofRow(lastTok)) == RightParen) {
			var depth = 0, openIdx = -1, i = lastTok;
			while (i >= firstTok) {
				switch tokens.kind(TokenId.ofRow(i)) {
					case RightParen: depth++;
					case LeftParen:
						depth--;
						if (depth == 0) {
							openIdx = i;
							break;
						}
					default:
				}
				i--;
			}
			if (openIdx > firstTok && tokens.kind(TokenId.ofRow(openIdx - 1)) == Identifier) {
				var raw = tokens.text(TokenId.ofRow(openIdx - 1));
				var stripped = CodeActionSyntax.stripVerbPrefix(raw);
				var candidate = CodeActionSyntax.lowerFirst(stripped);
				if (CodeActionSyntax.isSimpleIdentifier(candidate) && !CodeActionSyntax.isReservedKeyword(candidate))
					return candidate;
			}
		}
		// Pattern 3: Member access chain ending with `.field`.
		if (lastTok >= firstTok + 2 && tokens.kind(TokenId.ofRow(lastTok)) == Identifier
			&& (tokens.kind(TokenId.ofRow(lastTok - 1)) == Dot
			|| tokens.kind(TokenId.ofRow(lastTok - 1)) == QuestionDot)) {
			var field = CodeActionSyntax.lowerFirst(tokens.text(TokenId.ofRow(lastTok)));
			if (CodeActionSyntax.isSimpleIdentifier(field) && !CodeActionSyntax.isReservedKeyword(field))
				return field;
		}
		return "value";
	}

	static function collectLocalNamesInScope(service:LanguageService, state:ModuleState, blockOpen:Int,
			blockClose:Int, stmtStart:Int):Map<String, Bool> {
		var names:Map<String, Bool> = [];
		var tokens = LanguageService.effectiveTokens(state);
		if (tokens != null) {
			for (i in blockOpen + 1...blockClose) {
				var kind = tokens.kind(TokenId.ofRow(i));
				if ((kind == Var || kind == Final) && i + 1 < blockClose
					&& tokens.kind(TokenId.ofRow(i + 1)) == Identifier)
					names.set(tokens.text(TokenId.ofRow(i + 1)), true);
			}
			var model = service.modelOf(state);
			if (model != null) {
				var pos = tokens.start(TokenId.ofRow(stmtStart));
				for (local in model.index.completionContext(pos).locals)
					names.set(local.name, true);
			}
		}
		return names;
	}
}
