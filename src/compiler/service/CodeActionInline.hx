package compiler.service;

import compiler.core.Source.SourceSpan;
import compiler.modules.ModuleState;
import compiler.service.LanguageService.CodeAction;
import compiler.syntax.Token.TokenKind;
import compiler.syntax.TokenTable;

/**
 * `Inline variable` and `Inline function` refactoring code actions with operator-precedence parenthesization,
 * shadowing, mutation, side-effect, interpolation, and shorthand named-argument safety checks.
 */
@:allow(compiler.service)
class CodeActionInline {
	static function addInlineVariableAction(service:LanguageService, state:ModuleState, start:Int, end:Int,
			result:Array<CodeAction>):Void {
		if (end - start > 128 || state.ast == null)
			return;
		var file = state.source;
		state = service.ensureBodiesIndexed(state, null, start);
		var model = service.modelOf(state),
			tokens = LanguageService.effectiveTokens(state);
		if (model == null || tokens == null || tokens.length == 0)
			return;

		var targetLocal:Null<compiler.semantic.SemanticIndex.SemanticCompletionLocal> = null;
		for (local in model.index.declaredLocals()) {
			if (local.declaration.end <= local.declaration.start)
				continue;
			if (start >= local.declaration.start && end <= local.declaration.end) {
				targetLocal = local;
				break;
			}
		}
		if (targetLocal == null)
			return;

		var nameTok = CodeActionSyntax.findTokenAt(tokens, targetLocal.declaration.start, targetLocal.declaration.end);
		if (nameTok < 1)
			return;
		if (tokens.kind(TokenId.ofRow(nameTok)) != TokenKind.Identifier
			|| tokens.text(TokenId.ofRow(nameTok)) != targetLocal.name)
			return;

		// Must be a single `var` or `final` local declaration (not multi-var, not `scoped var`, not parameter).
		var kwKind = tokens.kind(TokenId.ofRow(nameTok - 1));
		if (kwKind != TokenKind.Var && kwKind != TokenKind.Final)
			return;
		if (nameTok >= 2 && tokens.kind(TokenId.ofRow(nameTok - 2)) == TokenKind.Identifier
			&& tokens.text(TokenId.ofRow(nameTok - 2)) == "scoped")
			return;

		var declBounds = parseSingleVarInitializer(tokens, nameTok);
		if (declBounds == null)
			return;

		var symId = model.index.symbolIdAt(targetLocal.declaration.start);
		if (symId == null)
			return;

		var declStart = tokens.start(TokenId.ofRow(nameTok - 1));
		var declEnd = tokens.end(TokenId.ofRow(declBounds.semiTok));
		var initStart = tokens.start(TokenId.ofRow(declBounds.initStartTok));
		var initEnd = tokens.end(TokenId.ofRow(declBounds.initEndTok));
		if (initEnd <= initStart)
			return;
		var initText = file.slice(initStart, initEnd);

		// Collect unique non-declaration reference occurrences.
		var rawLocs = model.index.locations(symId);
		var refs:Array<{span:SourceSpan, tokIdx:Int}> = [];
		var seenSpans:Map<String, Bool> = [];
		var initIsSingleIdent = declBounds.initStartTok == declBounds.initEndTok
			&& tokens.kind(TokenId.ofRow(declBounds.initStartTok)) == TokenKind.Identifier;
		for (loc in rawLocs) {
			if (loc.start == targetLocal.declaration.start && loc.end == targetLocal.declaration.end)
				continue;
			var key = loc.start + ":" + loc.end;
			if (seenSpans.exists(key))
				continue;
			seenSpans.set(key, true);
			if (loc.end > declStart && loc.start < declEnd)
				return;
			var refTok = CodeActionSyntax.findTokenAt(tokens, loc.start, loc.end);
			if (refTok < 0)
				return;
			// Reject reassigned variables.
			if (CodeActionSyntax.isWriteOccurrence(tokens, refTok))
				return;
			// Reject shorthand string interpolation (`'$x'`) unless initializer is a bare identifier.
			var prevIsDollar = (refTok > 0 && tokens.kind(TokenId.ofRow(refTok - 1)) == TokenKind.Dollar)
				|| (loc.start > 0 && file.bytes.get(loc.start - 1) == "$".code);
			if (prevIsDollar && !initIsSingleIdent)
				return;
			// Reject shorthand named call argument (`fn(x:)`).
			if (isShorthandNamedArg(tokens, refTok))
				return;
			refs.push({span: loc, tokIdx: refTok});
		}
		if (refs.length == 0)
			return;

		// Refuse duplicating a potentially side-effecting initializer across multiple uses.
		if (refs.length > 1 && hasPotentialSideEffects(tokens, declBounds.initStartTok, declBounds.initEndTok))
			return;

		// Refuse inlining if any free local referenced in the initializer is shadowed at a use site
		// or mutated between the declaration and a use site.
		var maxRefEnd = 0;
		for (ref in refs)
			if (ref.span.end > maxRefEnd)
				maxRefEnd = ref.span.end;
		var initFreeLocals:Array<{name:String, symKey:String, declStart:Int}> = [];
		var seenInitSym:Map<String, Bool> = [];
		for (i in declBounds.initStartTok...declBounds.initEndTok + 1) {
			var tok = TokenId.ofRow(i);
			if (tokens.kind(tok) != TokenKind.Identifier)
				continue;
			if (i > 0) {
				var prevKind = tokens.kind(TokenId.ofRow(i - 1));
				if (prevKind == TokenKind.Dot || prevKind == TokenKind.QuestionDot)
					continue;
			}
			var tokStart = tokens.start(tok);
			var initSymId = model.index.symbolIdAt(tokStart);
			if (initSymId == null)
				continue;
			var initKey:String = initSymId;
			if (seenInitSym.exists(initKey))
				continue;
			seenInitSym.set(initKey, true);
			var initDeclStart = -1;
			for (local in model.index.declaredLocals())
				if (local.name == tokens.text(tok) && local.declaration.end <= declStart
					&& model.index.symbolIdAt(local.declaration.start) == initSymId) {
					initDeclStart = local.declaration.start;
					break;
				}
			if (initDeclStart < 0)
				continue;
			initFreeLocals.push({name: tokens.text(tok), symKey: initKey, declStart: initDeclStart});
			for (occ in model.index.locations(initKey)) {
				if (occ.start < declEnd || occ.start > maxRefEnd)
					continue;
				var occTok = CodeActionSyntax.findTokenAt(tokens, occ.start, occ.end);
				if (occTok >= 0 && CodeActionSyntax.isWriteOccurrence(tokens, occTok))
					return;
			}
		}
		if (initFreeLocals.length > 0) {
			for (ref in refs) {
				var ctx = model.index.completionContext(ref.span.start);
				for (freeLocal in initFreeLocals)
					for (visible in ctx.locals)
						if (visible.name == freeLocal.name && visible.declaration.start != freeLocal.declStart)
							return;
			}
		}

		// Compute clean deletion range for the declaration statement.
		var lineStart = SourceEdits.lineStartAt(file, declStart);
		var lineEnd = SourceEdits.lineEndAt(file, declEnd);
		var removeStart:Int, removeEnd:Int;
		if (SourceEdits.isBlank(file, lineStart, declStart) && SourceEdits.isBlank(file, declEnd, lineEnd)) {
			removeStart = lineStart;
			removeEnd = lineEnd < file.bytes.length ? lineEnd + 1 : lineEnd;
		} else {
			removeStart = declStart;
			removeEnd = declEnd;
			while (removeEnd < file.bytes.length
				&& (file.bytes.get(removeEnd) == " ".code || file.bytes.get(removeEnd) == "\t".code))
				removeEnd++;
		}

		var initPrec = expressionPrecedence(tokens, declBounds.initStartTok, declBounds.initEndTok);
		var edits:Array<compiler.service.LanguageService.TextEdit> = [
			{
				path: file.path,
				span: new SourceSpan(file, removeStart, removeEnd),
				replacement: "",
				revision: state.revision,
				stale: false
			}
		];
		for (ref in refs) {
			var wrap = needsParensForInline(tokens, ref.tokIdx, initPrec);
			var replacement = wrap ? '($initText)' : initText;
			edits.push({
				path: file.path,
				span: ref.span,
				replacement: replacement,
				revision: state.revision,
				stale: false
			});
		}

		// Guarantee strictly non-overlapping edits sorted by start offset.
		edits.sort((a, b) -> a.span.start != b.span.start ? a.span.start - b.span.start : a.span.end - b.span.end);
		for (i in 1...edits.length)
			if (edits[i].span.start < edits[i - 1].span.end)
				return;

		result.push({
			id: "refactor.inline:variable:" + targetLocal.declaration.start,
			title: 'Inline variable \'${targetLocal.name}\'',
			diagnostic: null,
			preferred: false,
			kind: "refactor.inline",
			edits: edits
		});
	}

	static function addInlineFunctionAction(service:LanguageService, state:ModuleState, start:Int, end:Int,
			result:Array<CodeAction>):Void {
		if (end - start > 256 || state.ast == null)
			return;
		state = service.ensureBodiesIndexed(state, null, start);
		var model = service.modelOf(state),
			tokens = LanguageService.effectiveTokens(state),
			ast = LanguageService.effectiveAst(state);
		if (model == null || tokens == null || ast == null)
			return;
		var file = state.source;

		// `name(…)`, unqualified, with the cursor on the name or the selection within the call.
		var callTok = -1, closeTok = -1;
		for (i in 1...tokens.length - 1) {
			var tok = TokenId.ofRow(i);
			if (tokens.start(tok) > start)
				break;
			if (tokens.kind(tok) != TokenKind.Identifier || tokens.kind(TokenId.ofRow(i + 1)) != TokenKind.LeftParen)
				continue;
			var previous = tokens.kind(TokenId.ofRow(i - 1));
			if (previous == TokenKind.Dot || previous == TokenKind.QuestionDot || previous == TokenKind.Function
				|| previous == TokenKind.New)
				continue;
			var close = CodeActionSyntax.findMatchingRightParen(tokens, i + 1, tokens.length - 1);
			if (close < 0 || end > tokens.end(TokenId.ofRow(close)))
				continue;
			if (start <= tokens.end(tok) || (start == tokens.start(tok) && end == tokens.end(TokenId.ofRow(close)))) {
				callTok = i;
				closeTok = close;
				break;
			}
		}
		if (callTok < 0)
			return;
		var name = tokens.text(TokenId.ofRow(callTok));
		var callStart = tokens.start(TokenId.ofRow(callTok));
		var visible = model.index.completionContext(callStart).locals;
		for (local in visible)
			if (local.name == name)
				return;

		var enclosing:Null<compiler.syntax.Ast.AstClass> = null;
		for (cls in ast.classes)
			if (callStart >= cls.span.start && callStart <= cls.span.end)
				enclosing = cls;
		var fn:Null<compiler.syntax.Ast.AstFunction> = null;
		if (enclosing != null)
			for (method in enclosing.methods)
				if (method.name == name) {
					// A method a subclass may override is not the one that runs.
					if (!method.isStatic && method.visibility != Private && method.visibility != Unwritten)
						return;
					if (!method.isStatic && isOverridden(service, name))
						return;
					fn = method;
				}
		if (fn == null)
			for (candidate in ast.functions)
				if (candidate.name == name)
					fn = candidate;
		if (fn == null || fn.isDynamic == true || fn.isAsync == true || fn.isUnsafe == true || fn.isExtern == true
			|| (fn.typeParameters != null && fn.typeParameters.length > 0))
			return;

		var declTok = -1;
		for (i in 1...tokens.length) {
			var tok = TokenId.ofRow(i);
			if (tokens.start(tok) > fn.span.end)
				break;
			if (tokens.start(tok) >= fn.span.start && tokens.kind(tok) == TokenKind.Identifier
				&& tokens.text(tok) == name
				&& tokens.kind(TokenId.ofRow(i - 1)) == TokenKind.Function) {
				declTok = i;
				break;
			}
		}
		if (declTok < 0)
			return;
		var body = returnedExpression(tokens, declTok);
		if (body == null || (callTok >= body.first && callTok <= body.last))
			return;

		var args = callArguments(tokens, callTok + 1, closeTok);
		if (args == null || args.length != fn.arguments.length)
			return;

		// The body's names must mean at the call what they mean in the function.
		var uses:Array<{token:Int, argument:Int}> = [];
		for (i in body.first...body.last + 1) {
			var tok = TokenId.ofRow(i);
			switch tokens.kind(tok) {
				case Arrow, Function, Switch, LeftBrace, Assign, PlusAssign, MinusAssign, StarAssign, SlashAssign,
					PercentAssign, AndAssign, OrAssign, XorAssign, Increment, Decrement:
					return;
				default:
			}
			var text = tokens.text(tok);
			if (text.startsWith("'") && text.contains("$"))
				return;
			if (tokens.kind(tok) == TokenKind.Dollar)
				return;
			if (tokens.kind(tok) != TokenKind.Identifier)
				continue;
			var previous = tokens.kind(TokenId.ofRow(i - 1));
			if (previous == TokenKind.Dot || previous == TokenKind.QuestionDot)
				continue;
			if (text == name)
				return;
			var parameter = -1;
			for (index in 0...fn.arguments.length)
				if (fn.arguments[index].name == text)
					parameter = index;
			if (parameter >= 0) {
				uses.push({token: i, argument: parameter});
				continue;
			}
			for (local in visible)
				if (local.name == text)
					return;
			if (enclosing != null && !enclosing.methods.contains(fn)) {
				for (field in enclosing.fields)
					if (field.name == text)
						return;
				for (method in enclosing.methods)
					if (method.name == text)
						return;
			}
		}

		// An argument that does something runs once and before the rest of the body, as it did before the call.
		var effects = 0;
		for (index in 0...args.length) {
			var arg = args[index];
			if (!hasPotentialSideEffects(tokens, arg.first, arg.last))
				continue;
			effects++;
			var count = uses.filter(use -> use.argument == index).length;
			if (effects > 1 || count != 1 || uses[0].argument != index || uses[0].token != body.first)
				return;
		}

		var from = tokens.start(TokenId.ofRow(body.first)), to = tokens.end(TokenId.ofRow(body.last));
		var replacement = new std.text.StringBuilder();
		var copied = from;
		for (use in uses) {
			var arg = args[use.argument];
			var tok = TokenId.ofRow(use.token);
			var argText = file.slice(tokens.start(TokenId.ofRow(arg.first)), tokens.end(TokenId.ofRow(arg.last)));
			var precedence = expressionPrecedence(tokens, arg.first, arg.last);
			replacement.append(file.slice(copied, tokens.start(tok)));
			replacement.append(needsParensForInline(tokens, use.token, precedence) ? '($argText)' : argText);
			copied = tokens.end(tok);
		}
		replacement.append(file.slice(copied, to));
		var text = replacement.toString();

		var statement = tokens.kind(TokenId.ofRow(closeTok + 1)) == TokenKind.Semicolon
			&& switch tokens.kind(TokenId.ofRow(callTok - 1)) {
				case LeftBrace, RightBrace, Semicolon: true;
				default: false;
			};
		var isCall = tokens.kind(TokenId.ofRow(body.last)) == TokenKind.RightParen
			&& tokens.kind(TokenId.ofRow(body.first)) == TokenKind.Identifier;
		if (statement && !isCall)
			return;
		var bodyPrecedence = expressionPrecedence(tokens, body.first, body.last);
		if (needsParensBetween(tokens, callTok - 1, closeTok + 1, bodyPrecedence))
			text = '($text)';

		result.push({
			id: "refactor.inline:function:" + callStart,
			title: 'Inline function \'$name\'',
			diagnostic: null,
			preferred: false,
			kind: "refactor.inline",
			edits: [
				{
					path: file.path,
					span: new SourceSpan(file, callStart, tokens.end(TokenId.ofRow(closeTok))),
					replacement: text,
					revision: state.revision,
					stale: false
				}
			]
		});
	}

	static function isOverridden(service:LanguageService, name:String):Bool {
		for (module in service.compiler.modules) {
			var ast = LanguageService.effectiveAst(module);
			if (ast == null)
				continue;
			for (cls in ast.classes)
				for (method in cls.methods)
					if (method.name == name && method.isOverride == true)
						return true;
		}
		return false;
	}

	/** The expression of a function whose body is one `return`, written with or without braces. */
	static function returnedExpression(tokens:TokenTable, declTok:Int):Null<{first:Int, last:Int}> {
		if (declTok + 1 >= tokens.length || tokens.kind(TokenId.ofRow(declTok + 1)) != TokenKind.LeftParen)
			return null;
		var cursor = CodeActionSyntax.findMatchingRightParen(tokens, declTok + 1, tokens.length - 1);
		if (cursor < 0)
			return null;
		var braced = false;
		// Past the return type, whose own braces open after `:`, `<`, `>` or `,`.
		while (++cursor < tokens.length) {
			var kind = tokens.kind(TokenId.ofRow(cursor));
			if (kind == TokenKind.Return)
				break;
			if (kind == TokenKind.LeftBrace) {
				var previous = tokens.kind(TokenId.ofRow(cursor - 1));
				if (previous != TokenKind.Colon && previous != TokenKind.Less && previous != TokenKind.Comma) {
					braced = true;
					cursor++;
					break;
				}
			}
			if (kind == TokenKind.Function || kind == TokenKind.Eof)
				return null;
		}
		if (cursor + 1 >= tokens.length || tokens.kind(TokenId.ofRow(cursor)) != TokenKind.Return)
			return null;
		var first = cursor + 1, depth = 0;
		for (i in first...tokens.length) {
			switch tokens.kind(TokenId.ofRow(i)) {
				case LeftParen, LeftBracket, LeftBrace:
					depth++;
				case RightParen, RightBracket, RightBrace:
					if (--depth < 0)
						return null;
				case Semicolon if (depth == 0):
					if (i == first
						|| (braced
						&& (i + 1 >= tokens.length || tokens.kind(TokenId.ofRow(i + 1)) != TokenKind.RightBrace)))
						return null;
					return {first: first, last: i - 1};
				default:
			}
		}
		return null;
	}

	/** The token ranges of a call's arguments, or null when one is named. */
	static function callArguments(tokens:TokenTable, open:Int, close:Int):Null<Array<{first:Int, last:Int}>> {
		var args:Array<{first:Int, last:Int}> = [], depth = 0, first = open + 1;
		for (i in open + 1...close + 1) {
			var kind = tokens.kind(TokenId.ofRow(i));
			if (i == close || (kind == TokenKind.Comma && depth == 0)) {
				if (i == first)
					return i == close ? args : null;
				if (tokens.kind(TokenId.ofRow(first)) == TokenKind.Identifier && first + 1 < i
					&& tokens.kind(TokenId.ofRow(first + 1)) == TokenKind.Colon)
					return null;
				args.push({first: first, last: i - 1});
				first = i + 1;
				continue;
			}
			switch kind {
				case LeftParen, LeftBracket, LeftBrace:
					depth++;
				case RightParen, RightBracket, RightBrace:
					depth--;
				default:
			}
		}
		return args;
	}

	static function parseSingleVarInitializer(tokens:TokenTable,
			nameTok:Int):Null<{
				initStartTok:Int,
				initEndTok:Int,
				semiTok:Int
			}> {
		var cur = nameTok + 1;
		// Skip optional `: Type`.
		if (cur < tokens.length && tokens.kind(TokenId.ofRow(cur)) == TokenKind.Colon) {
			cur++;
			var p = 0, k = 0, b = 0, a = 0;
			while (cur < tokens.length) {
				var kind = tokens.kind(TokenId.ofRow(cur));
				if (kind == TokenKind.LeftParen)
					p++;
				else if (kind == TokenKind.RightParen && p > 0)
					p--;
				else if (kind == TokenKind.LeftBracket)
					k++;
				else if (kind == TokenKind.RightBracket && k > 0)
					k--;
				else if (kind == TokenKind.LeftBrace)
					b++;
				else if (kind == TokenKind.RightBrace && b > 0)
					b--;
				else if (kind == TokenKind.Less)
					a++;
				else if (kind == TokenKind.Greater && a > 0)
					a--;
				else if (p == 0 && k == 0 && b == 0 && a == 0) {
					if (kind == TokenKind.Assign)
						break;
					if (kind == TokenKind.Semicolon || kind == TokenKind.Comma || kind == TokenKind.Eof)
						return null;
				}
				cur++;
			}
		}
		if (cur >= tokens.length || tokens.kind(TokenId.ofRow(cur)) != TokenKind.Assign)
			return null;
		var initStartTok = cur + 1;
		cur = initStartTok;
		var p = 0, k = 0, b = 0;
		while (cur < tokens.length) {
			var kind = tokens.kind(TokenId.ofRow(cur));
			switch kind {
				case LeftParen: p++;
				case RightParen:
					if (p == 0)
						return null;
					p--;
				case LeftBracket: k++;
				case RightBracket:
					if (k == 0)
						return null;
					k--;
				case LeftBrace: b++;
				case RightBrace:
					if (b == 0)
						return null;
					b--;
				case Comma:
					if (p == 0 && k == 0 && b == 0)
						return null;
				case Semicolon:
					if (p == 0 && k == 0 && b == 0)
						return cur - 1 >= initStartTok ? {initStartTok: initStartTok, initEndTok: cur - 1,
							semiTok: cur} : null;
				case Eof:
					return null;
				default:
			}
			cur++;
		}
		return null;
	}

	static function isShorthandNamedArg(tokens:TokenTable, refTok:Int):Bool {
		if (refTok <= 0 || refTok + 2 >= tokens.length)
			return false;
		var prev = tokens.kind(TokenId.ofRow(refTok - 1));
		var next = tokens.kind(TokenId.ofRow(refTok + 1));
		var after = tokens.kind(TokenId.ofRow(refTok + 2));
		return (prev == TokenKind.LeftParen || prev == TokenKind.Comma) && next == TokenKind.Colon
			&& (after == TokenKind.Comma || after == TokenKind.RightParen);
	}

	static function expressionPrecedence(tokens:TokenTable, firstTok:Int, lastTok:Int):Int {
		if (firstTok == lastTok)
			return 10;
		// Check if the entire expression is wrapped in a single matching `(...)`.
		if (tokens.kind(TokenId.ofRow(firstTok)) == TokenKind.LeftParen
			&& CodeActionSyntax.findMatchingRightParen(tokens, firstTok, lastTok) == lastTok)
			return 10;
		var firstKind = tokens.kind(TokenId.ofRow(firstTok));
		if (firstKind == TokenKind.If || firstKind == TokenKind.Switch || firstKind == TokenKind.Try
			|| (firstKind == TokenKind.Identifier && tokens.text(TokenId.ofRow(firstTok)) == "cast"))
			return 0;
		if (firstKind == TokenKind.New)
			return 9;

		var minPrec = 10;
		var p = 0, k = 0, b = 0;
		for (i in firstTok...lastTok + 1) {
			var tok = TokenId.ofRow(i);
			var kind = tokens.kind(tok);
			switch kind {
				case LeftParen: p++;
					continue;
				case RightParen: if (p > 0) p--;
					continue;
				case LeftBracket: k++;
					continue;
				case RightBracket: if (k > 0) k--;
					continue;
				case LeftBrace: b++;
					continue;
				case RightBrace: if (b > 0) b--;
					continue;
				default:
			}
			if (p != 0 || k != 0 || b != 0)
				continue;
			var prec = 10;
			if (i == firstTok && (kind == TokenKind.Not || kind == TokenKind.Minus || kind == TokenKind.Plus
				|| kind == TokenKind.BitNot || kind == TokenKind.Increment || kind == TokenKind.Decrement)) {
				prec = 9;
			} else if (kind == TokenKind.Question || kind == TokenKind.Arrow) {
				prec = 0;
			} else if (kind == TokenKind.NullCoalesce) {
				prec = 1;
			} else if (kind == TokenKind.OrOr) {
				prec = 2;
			} else if (kind == TokenKind.AndAnd) {
				prec = 3;
			} else if (kind == TokenKind.EqualEqual || kind == TokenKind.NotEqual || kind == TokenKind.Less
				|| kind == TokenKind.LessEqual || kind == TokenKind.Greater || kind == TokenKind.GreaterEqual
				|| (kind == TokenKind.Identifier && tokens.text(tok) == "is")) {
				prec = 4;
			} else if (kind == TokenKind.Pipe || kind == TokenKind.Caret || kind == TokenKind.Ampersand) {
				prec = 5;
			} else if (kind == TokenKind.DotDotEquals
				|| (kind == TokenKind.Dot && i + 2 <= lastTok
				&& tokens.kind(TokenId.ofRow(i + 1)) == TokenKind.Dot
				&& tokens.kind(TokenId.ofRow(i + 2)) == TokenKind.Dot)) {
				prec = 6;
			} else if (kind == TokenKind.Plus || kind == TokenKind.Minus) {
				prec = 7;
			} else if (kind == TokenKind.Star || kind == TokenKind.Slash || kind == TokenKind.Percent) {
				prec = 8;
			} else if (kind == TokenKind.Increment || kind == TokenKind.Decrement) {
				prec = 9;
			}
			if (prec < minPrec)
				minPrec = prec;
		}
		return minPrec;
	}

	static function needsParensForInline(tokens:TokenTable, refTok:Int, initPrec:Int):Bool
		return needsParensBetween(tokens, refTok - 1, refTok + 1, initPrec);

	/** Whether an expression of precedence `initPrec` needs parentheses between the tokens `prevTok` and `nextTok`. */
	static function needsParensBetween(tokens:TokenTable, prevTok:Int, nextTok:Int, initPrec:Int):Bool {
		if (initPrec >= 10)
			return false;
		if (nextTok < tokens.length) {
			var next = TokenId.ofRow(nextTok);
			var nextKind = tokens.kind(next);
			if (nextKind == TokenKind.Dot || nextKind == TokenKind.QuestionDot || nextKind == TokenKind.LeftBracket
				|| nextKind == TokenKind.LeftParen)
				return true;
			var rightPrec = binaryOpPrec(nextKind, tokens.text(next));
			if (rightPrec >= 0) {
				if (initPrec < rightPrec)
					return true;
				if (initPrec == rightPrec && rightPrec <= 1)
					return true;
			}
		}
		if (prevTok >= 0) {
			var prev = TokenId.ofRow(prevTok);
			var prevKind = tokens.kind(prev);
			if (prevKind == TokenKind.Not || prevKind == TokenKind.BitNot || prevKind == TokenKind.Increment
				|| prevKind == TokenKind.Decrement)
				return initPrec < 10;
			if (prevKind == TokenKind.Minus || prevKind == TokenKind.Plus) {
				// Wrap unary or lower-precedence initializers so e.g. `-(-a)` never turns into `--a`.
				return initPrec <= 9;
			}
			var leftPrec = binaryOpPrec(prevKind, tokens.text(prev));
			if (leftPrec >= 0) {
				// Right operand of a left-associative binary op: wrap when initPrec <= leftPrec so e.g. `10 - (a + b)` stays safe.
				if (initPrec <= leftPrec)
					return true;
			}
		}
		return false;
	}

	static function binaryOpPrec(kind:TokenKind, text:String):Int
		return switch kind {
			case Question: 0;
			case NullCoalesce: 1;
			case OrOr: 2;
			case AndAnd: 3;
			case EqualEqual, NotEqual, Less, LessEqual, Greater, GreaterEqual: 4;
			case Identifier if (text == "is"): 4;
			case Pipe, Caret, Ampersand: 5;
			case DotDotEquals: 6;
			case Plus, Minus: 7;
			case Star, Slash, Percent: 8;
			default: -1;
		};

	static function hasPotentialSideEffects(tokens:TokenTable, firstTok:Int, lastTok:Int):Bool {
		for (i in firstTok...lastTok + 1) {
			var kind = tokens.kind(TokenId.ofRow(i));
			switch kind {
				case New, Throw, Try, Increment, Decrement, Assign, PlusAssign, MinusAssign, StarAssign,
					SlashAssign, PercentAssign, AndAssign, OrAssign, XorAssign:
					return true;
				case LeftParen:
					if (i > firstTok) {
						switch tokens.kind(TokenId.ofRow(i - 1)) {
							case Identifier, RightParen, RightBracket, This:
								return true;
							default:
						}
					}
				default:
			}
		}
		return false;
	}
}
