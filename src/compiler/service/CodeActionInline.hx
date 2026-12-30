package compiler.service;

import compiler.core.Source.SourceSpan;
import compiler.modules.ModuleState;
import compiler.service.LanguageService.CodeAction;
import compiler.syntax.Token.TokenKind;
import compiler.syntax.TokenTable;

/**
 * `Inline variable` refactoring code action with operator-precedence parenthesization,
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

	static function needsParensForInline(tokens:TokenTable, refTok:Int, initPrec:Int):Bool {
		if (initPrec >= 10)
			return false;
		if (refTok + 1 < tokens.length) {
			var next = TokenId.ofRow(refTok + 1);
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
		if (refTok > 0) {
			var prev = TokenId.ofRow(refTok - 1);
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
