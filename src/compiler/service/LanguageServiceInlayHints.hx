package compiler.service;

import compiler.core.CancellationToken;
import compiler.doc.ApiText;
import compiler.modules.ModuleState;
import compiler.semantic.SemanticIndex.SemanticCompletionLocal;
import compiler.semantic.SemanticModel;
import compiler.service.LanguageService.InlayHint;
import compiler.service.LanguageService.SymbolLocation;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.TokenTable;
import compiler.types.Monomorphs;
import compiler.types.Type.CompilerType;

/**
 * Inlay hint computation (inferred local variable types and positional call parameter labels)
 * backed by `LanguageService`.
 */
@:allow(compiler.service)
class LanguageServiceInlayHints {
	static final EMPTY_PARAMS:Array<String> = [];

	public static function inlayHints(service:LanguageService, path:String, start:Int, end:Int,
			?token:CancellationToken):Array<InlayHint> {
		var state = service.stateFor(path),
			result:Array<InlayHint> = [];
		if (state == null)
			return result;
		state = service.ensureBodiesIndexed(state, token);
		var model = service.modelOf(state),
			tokens = service.tokensOf(state),
			ast = LanguageService.effectiveAst(state);
		if (model == null || tokens == null)
			return result;
		var localsByStart:Map<Int, SemanticCompletionLocal> = [];
		for (local in model.index.declaredLocals())
			if (local.declaration.end >= start && local.declaration.start <= end)
				localsByStart.set(local.declaration.start, local);
		var emittedTypes:Map<String, Bool> = [],
			typeLocations:Map<String, SymbolLocation> = [],
			missingLocations:Map<String, Bool> = [],
			paramCache:Map<String, Array<String>> = [];
		for (index in 0...tokens.length) {
			if (token != null)
				token.check();
			var current = TokenId.ofRow(index);
			if (tokens.start(current) > end)
				break;
			var kind = tokens.kind(current);
			if ((kind == Var || kind == Final) && index + 1 < tokens.length
				&& tokens.kind(TokenId.ofRow(index + 1)) == Identifier)
				addLocalTypeHints(service, tokens, index, start, end, localsByStart, emittedTypes, typeLocations,
					missingLocations, result);
			// Unannotated lambda parameters (`x -> ...` and `(a, b) -> ...`).
			if (kind == Arrow)
				addLambdaParameterHints(service, tokens, index, start, end, localsByStart, emittedTypes,
					typeLocations, missingLocations, result);
			// A call's arguments get their parameters' names; a declaration's parameters are named already, and a function
			// whose inferred result its body failed to type has no signature to describe.
			if (kind == LeftParen && isCallOpen(tokens, index))
				addParameterHints(service, state, model, tokens, index, start, end, paramCache, result);
		}
		if (ast != null)
			addReturnTypeHints(service, state, ast, tokens, start, end, emittedTypes, typeLocations, missingLocations,
				result);
		result.sort((left, right) -> Reflect.compare(left.position, right.position));
		return result;
	}

	static function addLambdaParameterHints(service:LanguageService, tokens:TokenTable, arrowIndex:Int, start:Int,
			end:Int, localsByStart:Map<Int, SemanticCompletionLocal>, emittedTypes:Map<String, Bool>,
			typeLocations:Map<String, SymbolLocation>, missingLocations:Map<String, Bool>,
			result:Array<InlayHint>):Void {
		if (arrowIndex < 1)
			return;
		var prev = arrowIndex - 1, prevKind = tokens.kind(TokenId.ofRow(prev));
		if (prevKind == Identifier) {
			if (prev > 0) {
				var before = tokens.kind(TokenId.ofRow(prev - 1));
				if (before == Colon || before == Dot || before == QuestionDot || before == Var || before == Final
					|| before == Function || before == Case)
					return;
			}
			emitLocalTypeHint(service, tokens, prev, start, end, localsByStart, emittedTypes, typeLocations,
				missingLocations, result);
		} else if (prevKind == RightParen) {
			var depth = 0, open = prev;
			while (open >= 0) {
				var k = tokens.kind(TokenId.ofRow(open));
				if (k == RightParen)
					depth++;
				else if (k == LeftParen) {
					depth--;
					if (depth == 0)
						break;
				}
				open--;
			}
			if (open < 0 || depth != 0)
				return;
			var pDepth = 0, argStart = open + 1, cursor = open + 1;
			while (cursor <= prev) {
				var k = tokens.kind(TokenId.ofRow(cursor));
				if (k == LeftParen || k == LeftBracket || k == LeftBrace)
					pDepth++;
				else if (k == RightParen || k == RightBracket || k == RightBrace) {
					if (pDepth == 0 && cursor == prev) {
						if (argStart < cursor && tokens.kind(TokenId.ofRow(argStart)) == Identifier)
							emitLocalTypeHint(service, tokens, argStart, start, end, localsByStart, emittedTypes,
								typeLocations, missingLocations, result);
						break;
					}
					if (pDepth > 0)
						pDepth--;
				} else if (k == Comma && pDepth == 0) {
					if (argStart < cursor && tokens.kind(TokenId.ofRow(argStart)) == Identifier)
						emitLocalTypeHint(service, tokens, argStart, start, end, localsByStart, emittedTypes,
							typeLocations, missingLocations, result);
					argStart = cursor + 1;
				}
				cursor++;
			}
		}
	}

	static function addReturnTypeHints(service:LanguageService, state:ModuleState, ast:AstProgram, tokens:TokenTable,
			start:Int, end:Int, emittedTypes:Map<String, Bool>, typeLocations:Map<String, SymbolLocation>,
			missingLocations:Map<String, Bool>, result:Array<InlayHint>):Void {
		for (fn in ast.functions)
			emitReturnTypeHint(service, state, ast, null, fn, tokens, start, end, emittedTypes, typeLocations,
				missingLocations, result);
		for (classDecl in ast.classes)
			for (method in classDecl.methods)
				emitReturnTypeHint(service, state, ast, classDecl.name, method, tokens, start, end, emittedTypes,
					typeLocations, missingLocations, result);
		for (enumDecl in ast.enums)
			for (method in enumDecl.methods ?? [])
				emitReturnTypeHint(service, state, ast, enumDecl.name, method, tokens, start, end, emittedTypes,
					typeLocations, missingLocations, result);
		for (abstractDecl in ast.abstracts)
			for (method in abstractDecl.methods)
				emitReturnTypeHint(service, state, ast, abstractDecl.name, method, tokens, start, end, emittedTypes,
					typeLocations, missingLocations, result);
	}

	static function emitReturnTypeHint(service:LanguageService, state:ModuleState, ast:AstProgram, owner:Null<String>,
			fn:AstFunction, tokens:TokenTable, start:Int, end:Int, emittedTypes:Map<String, Bool>,
			typeLocations:Map<String, SymbolLocation>, missingLocations:Map<String, Bool>,
			result:Array<InlayHint>):Void {
		if (fn.name == "new")
			return;
		var omitted = fn.result == null;
		if (!omitted)
			switch fn.result {
				case InferredType: omitted = true;
				default:
			}
		if (!omitted)
			return;
		var sig = LanguageService.inferredSignature(state, ast, owner, fn);
		if (sig == null || sig.result == null)
			return;
		var resolved = Monomorphs.follow(sig.result);
		if (!isUsefulInlayType(resolved))
			return;
		var nameStart = (fn.nameSpan ?? fn.span).start;
		var open = findFunctionOpenParen(tokens, nameStart);
		if (open < 0)
			return;
		var depth = 0, close = -1;
		for (i in open...tokens.length) {
			var k = tokens.kind(TokenId.ofRow(i));
			if (k == LeftParen)
				depth++;
			else if (k == RightParen) {
				depth--;
				if (depth == 0) {
					close = i;
					break;
				}
			}
		}
		if (close < 0)
			return;
		if (close + 1 < tokens.length && tokens.kind(TokenId.ofRow(close + 1)) == Colon)
			return;
		var pos = tokens.end(TokenId.ofRow(close));
		if (pos < start || pos > end)
			return;
		pushTypeHint(service, pos, resolved, emittedTypes, typeLocations, missingLocations, result);
	}

	static function findFunctionOpenParen(tokens:TokenTable, fromOffset:Int):Int {
		var low = 0, high = tokens.length;
		while (low < high) {
			var mid = low + ((high - low) >> 1);
			if (tokens.start(TokenId.ofRow(mid)) < fromOffset)
				low = mid + 1;
			else
				high = mid;
		}
		var i = low;
		if (i < tokens.length && tokens.kind(TokenId.ofRow(i)) == Function)
			i++;
		if (i < tokens.length && tokens.kind(TokenId.ofRow(i)) == Identifier)
			i++;
		if (i < tokens.length && tokens.kind(TokenId.ofRow(i)) == Less) {
			var gDepth = 0;
			while (i < tokens.length) {
				var k = tokens.kind(TokenId.ofRow(i));
				if (k == Less)
					gDepth++;
				else if (k == Greater) {
					gDepth--;
					if (gDepth == 0) {
						i++;
						break;
					}
				}
				i++;
			}
		}
		return i < tokens.length && tokens.kind(TokenId.ofRow(i)) == LeftParen ? i : -1;
	}

	static function addLocalTypeHints(service:LanguageService, tokens:TokenTable, keywordIndex:Int, start:Int,
			end:Int, localsByStart:Map<Int, SemanticCompletionLocal>, emittedTypes:Map<String, Bool>,
			typeLocations:Map<String, SymbolLocation>, missingLocations:Map<String, Bool>,
			result:Array<InlayHint>):Void {
		emitLocalTypeHint(service, tokens, keywordIndex + 1, start, end, localsByStart, emittedTypes, typeLocations,
			missingLocations, result);
		var depth = 0, cursor = keywordIndex + 2;
		while (cursor < tokens.length) {
			var kind = tokens.kind(TokenId.ofRow(cursor));
			switch kind {
				case LeftParen, LeftBracket, LeftBrace:
					depth++;
				case RightParen, RightBracket:
					if (depth > 0)
						depth--;
				case RightBrace:
					if (depth == 0)
						break;
					depth--;
				case Semicolon, Eof:
					if (depth == 0)
						break;
				case Var, Final, Return, If, While, Do, For, Switch, Function, Class, Struct, Interface, Enum,
					Typedef:
					if (depth == 0)
						break;
				case Comma:
					if (depth == 0 && cursor + 1 < tokens.length
						&& tokens.kind(TokenId.ofRow(cursor + 1)) == Identifier)
						emitLocalTypeHint(service, tokens, cursor + 1, start, end, localsByStart, emittedTypes,
							typeLocations, missingLocations, result);
				default:
			}
			cursor++;
		}
	}

	static function emitLocalTypeHint(service:LanguageService, tokens:TokenTable, nameIndex:Int, start:Int, end:Int,
			localsByStart:Map<Int, SemanticCompletionLocal>, emittedTypes:Map<String, Bool>,
			typeLocations:Map<String, SymbolLocation>, missingLocations:Map<String, Bool>,
			result:Array<InlayHint>):Void {
		var name = TokenId.ofRow(nameIndex),
			typed = nameIndex + 1 < tokens.length && tokens.kind(TokenId.ofRow(nameIndex + 1)) == Colon;
		if (typed || tokens.end(name) < start || tokens.end(name) > end)
			return;
		var local = localsByStart.get(tokens.start(name));
		if (local == null || local.declaration.end != tokens.end(name) || local.name != tokens.text(name))
			return;
		var resolved = Monomorphs.follow(local.type);
		if (!isUsefulInlayType(resolved))
			return;
		pushTypeHint(service, tokens.end(name), resolved, emittedTypes, typeLocations, missingLocations, result);
	}

	static function pushTypeHint(service:LanguageService, position:Int, resolved:CompilerType,
			emittedTypes:Map<String, Bool>, typeLocations:Map<String, SymbolLocation>,
			missingLocations:Map<String, Bool>, result:Array<InlayHint>):Void {
		var label = ": " + LanguageService.compilerTypeName(resolved),
			key = position + ":" + label;
		if (emittedTypes.exists(key))
			return;
		emittedTypes.set(key, true);
		var location = resolveTypeLocation(service, resolved, typeLocations, missingLocations);
		if (location != null)
			result.push({
				position: position,
				label: label,
				kind: "type",
				paddingLeft: false,
				paddingRight: false,
				location: location
			});
		else
			result.push({
				position: position,
				label: label,
				kind: "type",
				paddingLeft: false,
				paddingRight: false
			});
	}

	static function resolveTypeLocation(service:LanguageService, type:CompilerType,
			typeLocations:Map<String, SymbolLocation>, missingLocations:Map<String, Bool>):Null<SymbolLocation> {
		var declaration = LanguageServiceNavigation.typeDeclaration(type);
		if (declaration == null)
			return null;
		var cached = typeLocations.get(declaration);
		if (cached != null)
			return cached;
		if (missingLocations.exists(declaration))
			return null;
		var target = service.compiler.semanticWorkspace.resolveTypeSymbolId(declaration);
		var resolved = target == null ? null : service.compiler.semanticWorkspace.indexedSymbol(target);
		var location = resolved == null ? null : LanguageServiceNavigation.definitionLocation(service, resolved.state,
			resolved.symbol);
		if (location != null)
			typeLocations.set(declaration, location);
		else
			missingLocations.set(declaration, true);
		return location;
	}

	static function isUsefulInlayType(type:CompilerType):Bool
		return switch type {
			case TDynamic, TVoid, TNull, TNever, TMonomorph(_): false;
			default: true;
		};

	static function isCallOpen(tokens:TokenTable, openIndex:Int):Bool {
		if (openIndex < 1)
			return false;
		var prev = openIndex - 1, prevKind = tokens.kind(TokenId.ofRow(prev));
		if (prevKind == Greater) {
			var depth = 0, cursor = prev;
			while (cursor >= 0) {
				var kind = tokens.kind(TokenId.ofRow(cursor));
				switch kind {
					case Greater:
						depth++;
					case Less:
						depth--;
						if (depth == 0)
							break;
					case Identifier, TypeInt, TypeBool, TypeFloat, TypeString, Void, Comma, Dot, Question:
					default:
						return false;
				}
				cursor--;
			}
			if (depth != 0 || cursor < 1)
				return false;
			prev = cursor - 1;
			prevKind = tokens.kind(TokenId.ofRow(prev));
		}
		if (prevKind != Identifier && prevKind != New)
			return false;
		return prev < 1 || tokens.kind(TokenId.ofRow(prev - 1)) != Function;
	}

	static function addParameterHints(service:LanguageService, state:ModuleState, model:SemanticModel,
			tokens:TokenTable, open:Int, start:Int, end:Int, paramCache:Map<String, Array<String>>,
			result:Array<InlayHint>):Void {
		var depth = 1,
			argument = 0,
			cursor = open + 1,
			argumentStart = cursor,
			candidates:Array<{startIndex:Int, endIndex:Int, argument:Int}> = [];
		while (cursor < tokens.length && depth > 0) {
			var kind = tokens.kind(TokenId.ofRow(cursor));
			switch kind {
				case LeftParen, LeftBracket, LeftBrace:
					depth++;
				case RightParen, RightBracket, RightBrace:
					depth--;
					if (depth == 0) {
						collectParameterCandidate(tokens, argumentStart, cursor, argument, start, end, candidates);
						break;
					}
				case Comma:
					if (depth == 1) {
						collectParameterCandidate(tokens, argumentStart, cursor, argument, start, end, candidates);
						argument++;
						argumentStart = cursor + 1;
					}
				default:
			}
			cursor++;
		}
		if (candidates.length == 0)
			return;
		var parameters = resolveCallParameters(service, state, model, tokens, open, paramCache);
		if (parameters == null || parameters.length == 0)
			return;
		if (isSuppressedSingleParamCall(tokens, open, parameters.length))
			return;
		for (candidate in candidates)
			addParameterHint(tokens, candidate.startIndex, candidate.endIndex, candidate.argument,
				parameters, result);
	}

	static function resolveCallParameters(service:LanguageService, state:ModuleState, model:SemanticModel,
			tokens:TokenTable, open:Int, paramCache:Map<String, Array<String>>):Null<Array<String>> {
		if (open < 1)
			return null;
		var callee = open - 1;
		if (tokens.kind(TokenId.ofRow(callee)) == Greater) {
			var depth = 0;
			while (callee >= 0) {
				var kind = tokens.kind(TokenId.ofRow(callee));
				if (kind == Greater)
					depth++;
				else if (kind == Less && --depth == 0)
					break;
				callee--;
			}
		}
		while (callee >= 0 && tokens.kind(TokenId.ofRow(callee)) != Identifier)
			callee--;
		if (callee < 0)
			return null;
		var prevKind = callee > 0 ? tokens.kind(TokenId.ofRow(callee - 1)) : null,
			isMemberCall = prevKind == Dot || prevKind == QuestionDot,
			id = model.index.symbolIdAt(tokens.start(TokenId.ofRow(callee)) + 1);
		if (id != null) {
			var cacheKey = isMemberCall ? Std.string(id) + "|m" : Std.string(id);
			var cached = paramCache.get(cacheKey);
			if (cached != null)
				return cached == EMPTY_PARAMS ? null : cached;
			var callable = service.apiCallable(id);
			var params:Null<Array<String>> = null;
			var isStaticLabel = false;
			if (callable != null) {
				var args = callable.arguments;
				if (args != null)
					params = [for (argument in args) ApiText.argument(argument)];
				isStaticLabel = StringTools.startsWith(ApiText.member(callable), "static ");
			} else {
				var sig = service.compiler.semanticWorkspace.indexedSignature(id);
				if (sig != null) {
					params = sig.parameters;
					isStaticLabel = StringTools.startsWith(sig.label, "static ");
				}
			}
			if (isMemberCall && params != null && isStaticLabel) {
				var receiverSig = LanguageServiceSignature.resolveFallbackSignature(service, state, model, tokens,
					callee);
				if (receiverSig != null)
					params = receiverSig.signature.parameters;
			}
			if (params == null) {
				var fallback = LanguageServiceSignature.resolveFallbackSignature(service, state, model, tokens,
					callee);
				if (fallback != null)
					params = fallback.signature.parameters;
			}
			paramCache.set(cacheKey, params ?? EMPTY_PARAMS);
			return params;
		}
		var fallback = LanguageServiceSignature.resolveFallbackSignature(service, state, model, tokens, callee);
		return fallback == null ? null : fallback.signature.parameters;
	}

	static function isSuppressedSingleParamCall(tokens:TokenTable, open:Int, parameterCount:Int):Bool {
		if (parameterCount != 1 || open < 1)
			return false;
		var callee = open - 1;
		if (tokens.kind(TokenId.ofRow(callee)) != Identifier)
			return false;
		if (callee > 0) {
			var prevKind = tokens.kind(TokenId.ofRow(callee - 1));
			if (prevKind == Dot || prevKind == QuestionDot)
				return false;
		}
		var name = tokens.text(TokenId.ofRow(callee));
		return name == "println" || name == "print" || name == "trace";
	}

	static function collectParameterCandidate(tokens:TokenTable, startIndex:Int, endIndex:Int, argument:Int,
			rangeStart:Int, rangeEnd:Int,
			candidates:Array<{startIndex:Int, endIndex:Int, argument:Int}>):Void {
		if (startIndex >= endIndex)
			return;
		var first = TokenId.ofRow(startIndex),
			pos = tokens.start(first);
		if (pos < rangeStart || pos > rangeEnd)
			return;
		// Skip already-named arguments (`col: 1` or shorthand `col:`).
		if (tokens.kind(first) == Identifier && startIndex + 1 < endIndex
			&& tokens.kind(TokenId.ofRow(startIndex + 1)) == Colon)
			return;
		candidates.push({startIndex: startIndex, endIndex: endIndex, argument: argument});
	}

	static function addParameterHint(tokens:TokenTable, startIndex:Int, endIndex:Int, argument:Int,
			parameters:Array<String>, result:Array<InlayHint>):Void {
		if (argument >= parameters.length || startIndex >= endIndex)
			return;
		var first = TokenId.ofRow(startIndex),
			parameter = parameters[argument],
			separator = parameter.indexOf(":"),
			name = separator < 0 ? parameter : parameter.substring(0, separator);
		if (StringTools.startsWith(name, "?"))
			name = name.substr(1);
		if (name.length == 0)
			return;
		var lowerName = name.toLowerCase(),
			last = TokenId.ofRow(endIndex - 1);
		if (tokens.kind(last) == Identifier && tokens.text(last).toLowerCase() == lowerName)
			return;
		result.push({
			position: tokens.start(first),
			label: name + ":",
			kind: "parameter",
			paddingLeft: false,
			paddingRight: true
		});
	}
}
