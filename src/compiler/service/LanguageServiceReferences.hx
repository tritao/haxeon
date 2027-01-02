package compiler.service;

import compiler.core.CancellationToken;
import compiler.core.Diagnostic.CompileError;
import compiler.core.QualifiedName;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.modules.ModuleState;
import compiler.semantic.EnumConstants;
import compiler.semantic.SemanticIndex;
import compiler.semantic.SemanticIndex.SemanticSymbolId;
import compiler.semantic.SemanticModel;
import compiler.service.LanguageService.DocumentHighlight;
import compiler.service.LanguageService.DocumentSymbol;
import compiler.service.LanguageService.SemanticToken;
import compiler.service.LanguageService.SymbolLocation;
import compiler.service.LanguageService.TextEdit;
import compiler.service.LanguageService.WorkspaceCompletionIndex;
import compiler.service.LanguageService.WorkspaceSymbol;
import compiler.service.LanguageServiceNavigation.CursorTarget;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import compiler.syntax.Token.TokenKind;
import compiler.syntax.TokenTable;
import compiler.types.DeclarationIndex.DeclarationKind;
import compiler.types.Monomorphs;
import compiler.types.TypeRelations;

/**
 * References, rename, document highlights, semantic tokens, and document/workspace symbol queries
 * backed by `LanguageService`.
 */
@:allow(compiler.service)
class LanguageServiceReferences {
	static inline final MAX_REFERENCE_RESULTS = 10000;

	public static function references(service:LanguageService, path:String, position:Int,
			?token:CancellationToken):Array<SymbolLocation> {
		var indexed = indexedReferences(service, path, position, true, token);
		return indexed == null ? [] : indexed;
	}

	static function indexedReferences(service:LanguageService, path:String, position:Int, includeAliasUses:Bool,
			?token:CancellationToken):Null<Array<SymbolLocation>> {
		service.indexLeftOutBodies(token);
		var state = service.stateFor(path);
		if (state == null)
			return null;
		state = service.ensureBodiesIndexed(state, token, position);
		var cursor = LanguageServiceNavigation.resolveCursor(service, state, position);
		if (cursor == null)
			return null;
		if (!includeAliasUses && cursor.isAliasUse)
			return null;
		return collectTargetLocations(service, cursor.target, includeAliasUses, token);
	}

	static function collectTargetLocations(service:LanguageService, target:CursorTarget, includeAliasUses:Bool,
			?token:CancellationToken, ?onlyPath:String):Array<SymbolLocation> {
		var result:Array<SymbolLocation> = [],
			seen:Map<String, Bool> = [];
		inline function addLocation(state:ModuleState, span:SourceSpan):Void {
			if (onlyPath != null && span.file.path != onlyPath)
				return;
			var key = span.file.path + ":" + span.start + ":" + span.end;
			if (!seen.exists(key)) {
				seen.set(key, true);
				result.push({
					path: span.file.path,
					span: span,
					revision: LanguageService.snapshotRevision(state),
					stale: LanguageService.snapshotRevision(state) != state.revision
				});
			}
		}
		var resolveAnonymousAliases = target.match(AnonymousFieldTarget(_, _, _, _, _, _));
		LanguageServiceNavigation.withNavCache(service, resolveAnonymousAliases, () -> {
			switch target {
				case SymbolTarget(id):
					var family = LanguageServiceNavigation.hierarchySymbolFamily(service, id),
						familySet:Map<String, Bool> = [for (memberId in family) '$memberId' => true],
						isLocal = SemanticIndex.isLocal(id),
						ownerModules:Map<String, Bool> = [],
						candidateNeedles:Array<String> = [],
						familyShortNames:Map<String, Bool> = [],
						allowSuper = false,
						canPrefilter = true;
					inline function addNeedle(name:String):Void {
						if (!name.isEmpty() && candidateNeedles.indexOf(name) < 0)
							candidateNeedles.push(name);
					}
					for (memberId in family) {
						var info = service.compiler.semanticWorkspace.indexedSymbol(memberId),
							shortName = "";
						if (info != null) {
							ownerModules.set(info.state.name, true);
							shortName = LanguageService.sourceName(info.symbol.name);
							if (info.symbol.kind == DeclarationKind.Class
								|| info.symbol.kind == DeclarationKind.Interface)
								allowSuper = true;
							if (shortName == "new") {
								allowSuper = true;
								var split = info.symbol.name.splitOnceLast(".");
								if (split != null) {
									var ownerShort = LanguageService.sourceName(split.before);
									addNeedle(ownerShort);
									familyShortNames.set(ownerShort, true);
								}
							}
						} else {
							var raw = '$memberId',
								colon = raw.splitOnceLast(":");
							if (colon != null)
								shortName = LanguageService.sourceName(colon.after);
						}
						if (shortName.isEmpty())
							canPrefilter = false;
						else {
							addNeedle(shortName);
							familyShortNames.set(shortName, true);
							if (shortName.startsWith("get_") || shortName.startsWith("set_")) {
								var prop = shortName.removePrefix(shortName.startsWith("get_") ? "get_" : "set_");
								addNeedle(prop);
								familyShortNames.set(prop, true);
							}
						}
					}
					var indexedHits:Array<{state:ModuleState, span:SourceSpan}> = [],
						indexedModules:Map<String, Bool> = [];
					for (memberId in family) {
						if (token != null)
							token.check();
						for (location in service.compiler.semanticWorkspace.indexedLocations(memberId, token)) {
							if (onlyPath != null && location.span.file.path != onlyPath)
								continue;
							indexedHits.push(location);
							indexedModules.set(location.state.name, true);
						}
					}
					// Track exact TypedBody token-to-target bindings so misplaced SemanticIndex forward matches are excluded.
					var exactNonFamilySpans:Map<String, Bool> = [];
					for (moduleState in service.compiler.modules) {
						if (token != null)
							token.check();
						if (onlyPath != null && moduleState.source.path != onlyPath)
							continue;
						if (isLocal && !ownerModules.exists(moduleState.name))
							continue;
						if (service.readsSession && !LanguageService.isProgramModule(moduleState))
							continue;
						if (moduleState.source.isStandardLibrarySource && !ownerModules.exists(moduleState.name))
							continue;
						if (canPrefilter && !ownerModules.exists(moduleState.name)
							&& !indexedModules.exists(moduleState.name)
							&& !moduleMayMentionSymbol(moduleState, candidateNeedles, allowSuper, familyShortNames))
							continue;
						var typed = LanguageServiceNavigation.collectModuleTypedOccurrences(service, moduleState, null,
							token);
						for (occ in typed) {
							var key = occ.span.file.path + ":" + occ.span.start + ":" + occ.span.end;
							switch occ.target {
								case SymbolTarget(occId) if (familySet.exists('$occId')):
									if (includeAliasUses || !occ.isAliasUse)
										addLocation(moduleState, occ.span);
									else
										exactNonFamilySpans.set(key, true);
								case _:
									exactNonFamilySpans.set(key, true);
							}
						}
						if (!isLocal) {
							var decls = LanguageServiceNavigation.collectModuleDeclarationOccurrences(service,
								moduleState, null, token);
							for (occ in decls) {
								var key = occ.span.file.path + ":" + occ.span.start + ":" + occ.span.end;
								switch occ.target {
									case SymbolTarget(occId) if (familySet.exists('$occId')):
										if (includeAliasUses || !occ.isAliasUse)
											addLocation(moduleState, occ.span);
										else
											exactNonFamilySpans.set(key, true);
									case _:
										exactNonFamilySpans.set(key, true);
								}
							}
						}
					}
					for (location in indexedHits) {
						var key = location.span.file.path + ":" + location.span.start + ":" + location.span.end;
						if (!exactNonFamilySpans.exists(key))
							addLocation(location.state, location.span);
					}
				case LocalTarget(ownerState, fnName, localIdentity, _, declaration, _):
					addLocation(ownerState, declaration);
					for (occ in LanguageServiceNavigation.collectModuleTypedOccurrences(service, ownerState, null,
						token))
						switch occ.target {
							case LocalTarget(_, occFn, occId, _, _, _)
								if (occFn == fnName && occId == localIdentity):
								addLocation(ownerState, occ.span);
							default:
						}
				case TypeParameterTarget(ownerState, ownerKey, name, declaration, _, _):
					addLocation(ownerState, declaration);
					for (occ in LanguageServiceNavigation.collectModuleDeclarationOccurrences(service, ownerState, null,
						token))
						switch occ.target {
							case TypeParameterTarget(_, occOwner, occName, _, _, _)
								if (occOwner == ownerKey && occName == name):
								addLocation(ownerState, occ.span);
							default:
						}
				case AnonymousFieldTarget(aliasId, structType, fieldName, declaration, declarationState, _):
					if (declaration != null && declarationState != null)
						addLocation(declarationState, declaration);
					var followedStruct = Monomorphs.follow(structType);
					for (moduleState in service.compiler.modules) {
						if (token != null)
							token.check();
						if (onlyPath != null && moduleState.source.path != onlyPath)
							continue;
						if (service.readsSession && !LanguageService.isProgramModule(moduleState))
							continue;
						if (moduleState.source.isStandardLibrarySource)
							continue;
						if (!moduleState.source.text.contains(fieldName))
							continue;
						for (occ in LanguageServiceNavigation.collectModuleTypedOccurrences(service, moduleState, null,
							token))
							switch occ.target {
								case AnonymousFieldTarget(occAlias, occStruct, occField, _, _, _)
									if (occField == fieldName && sameAnonymousFieldFamily(aliasId, followedStruct,
									occAlias, occStruct)):
									addLocation(moduleState, occ.span);
								default:
							}
						for (occ in LanguageServiceNavigation.collectModuleDeclarationOccurrences(service, moduleState,
							null, token))
							switch occ.target {
								case AnonymousFieldTarget(occAlias, occStruct, occField, _, _, _)
									if (occField == fieldName && sameAnonymousFieldFamily(aliasId, followedStruct,
									occAlias, occStruct)):
									addLocation(moduleState, occ.span);
								default:
							}
					}
			}
		});
		result.sort((left, right) -> {
			var pathCmp = std.Comparison.compare(left.path, right.path);
			return pathCmp == 0 ? std.Comparison.compare(left.span.start, right.span.start) : pathCmp;
		});
		return result.length > MAX_REFERENCE_RESULTS ? result.slice(0, MAX_REFERENCE_RESULTS) : result;
	}

	/**
	 * Cheap substring + import-alias prefilter: a module can only contain a token referencing `family` if its source
	 * contains one of the candidate short names, `super` (for class/constructor targets), or an active `import ... as Alias`
	 * whose target short name matches the family.
	 */
	static function moduleMayMentionSymbol(moduleState:ModuleState, candidateNeedles:Array<String>, allowSuper:Bool,
			familyShortNames:Map<String, Bool>):Bool {
		var text = moduleState.source.text;
		for (needle in candidateNeedles)
			if (text.contains(needle))
				return true;
		if (allowSuper && text.contains("super"))
			return true;
		var ast = LanguageService.effectiveAst(moduleState);
		if (ast != null)
			for (entry in ast.imports) {
				var alias = entry.alias;
				if (alias != null && familyShortNames.exists(QualifiedName.last(entry.path)) && text.contains(alias))
					return true;
			}
		return false;
	}

	static function sameAnonymousFieldFamily(leftAlias:Null<SemanticSymbolId>,
			leftStruct:compiler.types.Type.CompilerType,
			rightAlias:Null<SemanticSymbolId>, rightStruct:compiler.types.Type.CompilerType):Bool {
		if (leftAlias != null && rightAlias != null)
			return '$leftAlias' == '$rightAlias';
		return TypeRelations.equals(leftStruct, Monomorphs.follow(rightStruct));
	}

	public static function rename(service:LanguageService, path:String, position:Int, replacement:String,
			?token:CancellationToken):Array<TextEdit> {
		service.indexLeftOutBodies(token);
		var state = service.stateFor(path),
			name = symbolAt(service, path, position),
			result:Array<TextEdit> = [];
		if (state == null || name == null || !isIdentifier(replacement) || replacement == name)
			return result;
		state = service.ensureBodiesIndexed(state, token, position);
		var cursor = LanguageServiceNavigation.resolveCursor(service, state, position);
		if (cursor == null || cursor.isAliasUse)
			return result;
		var targetReferences = collectTargetLocations(service, cursor.target, false, token);
		if (targetReferences.length == 0)
			return result;
		if (targetRenameCollides(service, cursor.target, replacement, targetReferences))
			return result;
		for (reference in targetReferences)
			result.push({
				path: reference.path,
				span: reference.span,
				replacement: replacement,
				revision: reference.revision,
				stale: reference.stale
			});
		return result;
	}

	static function targetRenameCollides(service:LanguageService, target:CursorTarget, replacement:String,
			affected:Array<SymbolLocation>):Bool {
		return switch target {
			case SymbolTarget(id):
				var family = LanguageServiceNavigation.hierarchySymbolFamily(service, id),
					familySet:Map<String, Bool> = [for (fid in family) '$fid' => true];
				// Check canonical hierarchy owners for an existing member named `replacement`.
				var semantic = service.compiler.state.semanticProgram;
				if (semantic != null) {
					var owners = LanguageServiceNavigation.hierarchyOwnerSet(service, id);
					for (owner in owners.keys())
						if (LanguageServiceNavigation.declaresVirtualMember(semantic, owner, replacement))
							return true;
				}
				indexedRenameCollides(service, family, familySet, replacement, affected);
			case LocalTarget(ownerState, fnName, localIdentity, _, _, _):
				for (occ in LanguageServiceNavigation.collectModuleTypedOccurrences(service, ownerState, null, null))
					switch occ.target {
						case LocalTarget(_, occFn, occId, occName, _, _)
							if (occFn == fnName && occId != localIdentity && occName == replacement):
							return true;
						case SymbolTarget(symId):
							var scope = localCollisionScope(symId);
							if (scope != null && scope.endsWith(":local:" + fnName)
								&& occ.span.file.slice(occ.span.start, occ.span.end) == replacement)
								return true;
						default:
					}
				false;
			case TypeParameterTarget(ownerState, ownerKey, _, _, _, _):
				for (occ in LanguageServiceNavigation.collectModuleDeclarationOccurrences(service, ownerState, null,
					null))
					switch occ.target {
						case TypeParameterTarget(_, occOwner, occName, _, _, _)
							if (occOwner == ownerKey && occName == replacement):
							return true;
						default:
					}
				false;
			case AnonymousFieldTarget(_, structType, _, _, _, _):
				switch Monomorphs.follow(structType) {
					case TAnonymous(_, fields):
						for (field in fields)
							if (field.name == replacement)
								return true;
						false;
					default: false;
				}
		};
	}

	static function indexedRenameCollides(service:LanguageService, targets:Array<SemanticSymbolId>,
			targetSet:Map<String, Bool>, replacement:String, affected:Array<SymbolLocation>):Bool {
		var affectedPaths:Map<String, Bool> = [];
		for (location in affected)
			affectedPaths.set(location.path, true);
		for (state in service.compiler.modules) {
			if (!affectedPaths.exists(state.source.path))
				continue;
			var tokens = service.tokensOf(state),
				model = service.modelOf(state);
			if (tokens != null && model != null)
				for (token in tokens)
					if (tokens.kind(token) == Identifier && tokens.text(token) == replacement) {
						var existing = model.index.symbolIdAt(tokens.start(token) + 1);
						if (existing != null && !targetSet.exists('$existing'))
							for (target in targets)
								if (semanticNamesCollide(service, target, existing))
									return true;
					}
		}
		return false;
	}

	static function semanticNamesCollide(service:LanguageService, left:SemanticSymbolId,
			right:SemanticSymbolId):Bool {
		var leftSymbol = service.compiler.semanticWorkspace.indexedSymbol(left),
			rightSymbol = service.compiler.semanticWorkspace.indexedSymbol(right);
		if (leftSymbol == null || rightSymbol == null)
			return false;
		var leftLocal = localCollisionScope(left),
			rightLocal = localCollisionScope(right);
		if (leftLocal != null || rightLocal != null)
			return leftLocal != null && leftLocal == rightLocal;
		if (leftSymbol.symbol.kind == DeclarationKind.Member && rightSymbol.symbol.kind == DeclarationKind.Member)
			return declarationOwner(leftSymbol.symbol.name) == declarationOwner(rightSymbol.symbol.name);
		return leftSymbol.state.name == rightSymbol.state.name;
	}

	static function localCollisionScope(id:SemanticSymbolId):Null<String> {
		var value = '$id', split = value.splitOnce(":local:");
		if (split == null)
			return null;
		var local = split.after.splitOnce(":$" + "l");
		return local == null ? value : split.before + ":local:" + local.before;
	}

	static function declarationOwner(name:String):String {
		var separator = name.findLast(".");
		return separator == null ? name : name.slice(name.startIndex(), separator);
	}

	static function symbolAt(service:LanguageService, path:String, position:Int):Null<String> {
		var target = renameTarget(service, path, position);
		return target == null ? null : target.name;
	}

	/**
	 * The identifier at `position` of `path` and its text: its module's tokens, or, over a session, those of the model made for the
	 * query (`LanguageService.tokensOf`).
	 */
	public static function renameTarget(service:LanguageService, path:String,
			position:Int):Null<{
				span:SourceSpan,
				name:String
			}> {
		var state = service.stateFor(path);
		if (state == null)
			return null;
		var tokens = service.tokensOf(state);
		for (token in tokens)
			if (tokens.kind(token) == Identifier && position >= tokens.start(token) && position <= tokens.end(token))
				return {span: state.source.span(tokens.start(token), tokens.end(token)), name: tokens.text(token)};
		return null;
	}

	static function isIdentifier(value:String):Bool {
		var bytes = value.utf8Bytes();
		if (bytes.length == 0 || !LanguageService.isIdentifierStart(bytes.get(0)))
			return false;
		for (i in 1...bytes.length)
			if (!LanguageService.isIdentifierPart(bytes.get(i)))
				return false;
		return true;
	}

	public static function documentHighlights(service:LanguageService, path:String, position:Int,
			?token:CancellationToken):Array<DocumentHighlight> {
		if (token != null)
			token.check();
		var state = service.stateFor(path),
			result:Array<DocumentHighlight> = [];
		if (state == null)
			return result;
		state = service.ensureBodiesIndexed(state, token, position);
		var model = service.modelOf(state),
			cursor = LanguageServiceNavigation.resolveCursor(service, state, position);
		if (model == null || cursor == null)
			return result;
		var declSpans:Array<SourceSpan> = [];
		switch cursor.target {
			case SymbolTarget(id):
				for (fid in LanguageServiceNavigation.hierarchySymbolFamily(service, id)) {
					var decl = model.index.symbol(fid);
					if (decl != null)
						declSpans.push(decl.declaration);
				}
			case LocalTarget(_, _, _, _, declaration, _):
				declSpans.push(declaration);
			case TypeParameterTarget(_, _, _, declaration, _, _):
				declSpans.push(declaration);
			case AnonymousFieldTarget(_, _, _, declaration, _, _):
				if (declaration != null)
					declSpans.push(declaration);
		}
		var source = state.source;
		for (location in collectTargetLocations(service, cursor.target, true, token, state.source.path)) {
			if (token != null)
				token.check();
			var span = location.span,
				isDecl = false;
			for (d in declSpans)
				if (sameSpan(span, d)) {
					isDecl = true;
					break;
				}
			result.push({
				span: span,
				write: isDecl || assignmentFollows(source, span.end)
			});
		}
		result.sort((left, right) -> std.Comparison.compare(left.span.start, right.span.start));
		return result;
	}

	/** The tokens of `path` in order, or, given `from` and `to` (byte offsets), those that touch that range. */
	public static function semanticTokens(service:LanguageService, path:String, ?token:CancellationToken,
			from:Int = 0, to:Int = 0x7fffffff):Array<SemanticToken> {
		var state = service.stateFor(path),
			result:Array<SemanticToken> = [];
		if (state == null)
			return result;
		state = service.ensureBodiesIndexed(state, token);
		var tokens = service.tokensOf(state),
			model = service.modelOf(state),
			ast = LanguageService.effectiveAst(state);
		var semanticTypes:Map<String, String> = [];
		var dimKeywordStarts:Map<Int, Bool> = [],
			dimNameStarts:Map<Int, Bool> = [],
			dimRefStarts:Map<Int, Bool> = [],
			unitKeywordStarts:Map<Int, Bool> = [],
			unitNameStarts:Map<Int, Bool> = [];
		if (ast != null)
			collectQuantitySyntaxPositions(ast, tokens, dimKeywordStarts, dimNameStarts, dimRefStarts,
				unitKeywordStarts, unitNameStarts);
		if (tokens == null)
			return result;
		var comments = commentSpans(state.source, from, to), nextComment = 0;
		for (index in firstTokenEndingAfter(tokens, from)...tokens.length) {
			var lexical = TokenId.ofRow(index);
			if (token != null)
				token.check();
			if (tokens.start(lexical) >= to)
				break;
			// The `=` of a `>=`, which is one operator with its `>`.
			if (tokens.kind(lexical) == Eof || (index > 0 && tokens.startsGreaterEqual(TokenId.ofRow(index - 1))))
				continue;
			var tokenStart = tokens.start(lexical),
				extraModifiers:Null<Array<String>> = null;
			var type:Null<String> = if (dimKeywordStarts.exists(tokenStart) || unitKeywordStarts.exists(tokenStart)) {
				"keyword";
			} else if (dimNameStarts.exists(tokenStart)) {
				extraModifiers = ["declaration"];
				"type";
			} else if (dimRefStarts.exists(tokenStart)) {
				"type";
			} else if (unitNameStarts.exists(tokenStart)) {
				extraModifiers = ["declaration", "readonly"];
				"property";
			} else switch tokens.kind(lexical) {
				case Identifier: var semantic = semanticTokenType(service, model, tokenStart, semanticTypes);
					if (semantic != "variable")
						semantic;
					else if (isParameterToken(tokens, index))
						"parameter";
					else if (model == null || model.index.symbolIdAt(tokenStart + 1) == null)
						// The language's own types and their methods have no declaration to find.
						nameType(tokens, index) ?? (startsLowercase(tokens.text(lexical)) ? semantic : "class");
					else
						semantic;
				case kind: lexicalType(kind);
			};
			if (type != null) {
				// Only identifiers are bound to symbols (`SemanticIndex.declarationToken`, `referenceToken`).
				var indexed = model == null || extraModifiers != null || tokens.kind(lexical) != Identifier
					? null : model.index.symbolAt(tokenStart),
					modifiers = extraModifiers != null ? extraModifiers : [];
				if (model != null && indexed != null
					&& boundFirstAt(model, indexed.id, tokenStart, tokens.end(lexical))) {
					modifiers.push("declaration");
					if (service.documentationFor(state, indexed.declaration).deprecated)
						modifiers.push("deprecated");
					if (hasDeclarationModifier(tokens, index, Static))
						modifiers.push("static");
					if (hasDeclarationModifier(tokens, index, Final))
						modifiers.push("readonly");
				}
				var end = tokens.startsGreaterEqual(lexical)
					? tokens.end(TokenId.ofRow(index + 1)) : tokens.end(lexical);
				while (nextComment < comments.length && comments[nextComment].start < tokenStart) {
					var comment = comments[nextComment++];
					addSemanticSpan(state.source, comment.start, comment.end, "comment", [], result);
				}
				addSemanticSpan(state.source, tokenStart, end, type, modifiers, result);
			}
		}
		while (nextComment < comments.length) {
			var comment = comments[nextComment++];
			addSemanticSpan(state.source, comment.start, comment.end, "comment", [], result);
		}
		return result;
	}

	/** The row of the first token that ends after `offset`; `tokens.length` when none does. */
	static function firstTokenEndingAfter(tokens:TokenTable, offset:Int):Int {
		var low = 0, high = tokens.length;
		while (low < high) {
			var middle = low + ((high - low) >> 1);
			if (tokens.end(TokenId.ofRow(middle)) <= offset)
				low = middle + 1;
			else
				high = middle;
		}
		return low;
	}

	static function sameSpan(left:SourceSpan, right:SourceSpan):Bool
		return left.file.path == right.file.path && left.start == right.start && left.end == right.end;

	static function collectQuantitySyntaxPositions(ast:compiler.syntax.Ast.AstProgram, tokens:Null<TokenTable>,
			dimKeywords:Map<Int, Bool>, dimNames:Map<Int, Bool>, dimRefs:Map<Int, Bool>,
			unitKeywords:Map<Int, Bool>, unitNames:Map<Int, Bool>):Void {
		function markKeywordBefore(offset:Int, word:String):Void {
			if (tokens == null)
				return;
			for (i in 0...tokens.length) {
				var tok = TokenId.ofRow(i);
				if (tokens.start(tok) == offset) {
					var cursor = i - 1;
					while (word == "dimension" && cursor >= 0 && tokens.kind(TokenId.ofRow(cursor)) == LeftParen)
						cursor--;
					if (cursor >= 0) {
						var prev = TokenId.ofRow(cursor);
						if (tokens.kind(prev) == Identifier && tokens.text(prev) == word)
							if (word == "dimension")
								dimKeywords.set(tokens.start(prev), true);
							else
								unitKeywords.set(tokens.start(prev), true);
					}
					return;
				}
			}
		}
		function collectDimRefs(expr:compiler.syntax.Ast.AstDimensionExpr):Void
			switch expr {
				case DimOne(_):
				case DimRef(_, span): dimRefs.set(span.start, true);
				case DimMul(left, right, _), DimDiv(left, right, _):
					collectDimRefs(left);
					collectDimRefs(right);
				case DimPow(base, _, _):
					collectDimRefs(base);
			}
		var dimensions = ast.dimensions;
		if (dimensions != null)
			for (dim in dimensions) {
				var nameSpan = dim.nameSpan ?? dim.span;
				dimNames.set(nameSpan.start, true);
				markKeywordBefore(nameSpan.start, "dimension");
			}
		for (decl in ast.abstracts) {
			var dimExpr = decl.dimension;
			if (dimExpr != null) {
				var firstStart = firstDimExprStart(dimExpr);
				if (firstStart != null)
					markKeywordBefore(firstStart, "dimension");
				collectDimRefs(dimExpr);
			}
			var units = decl.units;
			if (units != null)
				for (unit in units) {
					unitNames.set(unit.nameSpan.start, true);
					markKeywordBefore(unit.nameSpan.start, "unit");
				}
		}
	}

	static function firstDimExprStart(expr:compiler.syntax.Ast.AstDimensionExpr):Null<Int>
		return switch expr {
			case DimOne(span), DimRef(_, span): span.start;
			case DimMul(left, _, _), DimDiv(left, _, _), DimPow(left, _, _): firstDimExprStart(left);
		};

	static function assignmentFollows(source:SourceFile, position:Int):Bool {
		while (position < source.bytes.length) {
			var code = source.bytes.get(position);
			if (code != 32 && code != 9 && code != 10 && code != 13)
				break;
			position++;
		}
		if (position >= source.bytes.length)
			return false;
		var current = source.bytes.get(position),
			next = position + 1 < source.bytes.length ? source.bytes.get(position + 1) : -1;
		if (current == "=".code)
			return next != "=".code && next != ">".code;
		return (current == "+".code || current == "-".code || current == "*".code || current == "/".code
			|| current == "%".code || current == "&".code
			|| current == "|".code || current == "^".code)
			&& next == "=".code;
	}

	static function semanticTokenType(service:LanguageService, model:Null<SemanticModel>, position:Int,
			cache:Map<String, String>):String {
		if (model == null)
			return "variable";
		var id = model.index.symbolIdAt(position + 1);
		if (id == null)
			return "variable";
		var key:String = id, cached = cache.get(key);
		if (cached != null)
			return cached;
		var symbol = model.index.symbol(id), declaring = model.index;
		if (symbol == null) {
			var resolved = service.compiler.semanticWorkspace.indexedSymbol(id);
			if (resolved != null) {
				symbol = resolved.symbol;
				declaring = resolved.index;
			}
		}
		if (symbol == null) {
			cache.set(key, "variable");
			return "variable";
		}
		var type = switch symbol.kind {
			case DeclarationKind.Alias, DeclarationKind.Abstract: "type";
			case DeclarationKind.Class: "class";
			case DeclarationKind.Interface: "interface";
			case DeclarationKind.Enum: "enum";
			case DeclarationKind.EnumCase: "enumMember";
			case DeclarationKind.TypeParameter: "typeParameter";
			case DeclarationKind.Function: "function";
			case DeclarationKind.Member:
				key.contains(":local:") ? "variable" : declaring.declaresMethod(symbol) ? "method" : "property";
		};
		cache.set(key, type);
		return type;
	}

	/** The type of a token that is no name. */
	public static function lexicalType(kind:TokenKind):String {
		return switch kind {
			case TypeInt, TypeBool, TypeFloat, TypeString, Void: "type";
			case Integer, Float, QuantityLiteral: "number";
			case StringLiteral: "string";
			case LeftParen, RightParen, LeftBrace, RightBrace, Colon, Semicolon, Comma, Dot, Assign, PlusAssign,
				MinusAssign, Increment, Decrement, Plus, Minus, Arrow, Star, Slash, Percent, Less, Greater, LessEqual,
				GreaterEqual, EqualEqual, NotEqual, Not, BitNot, AndAnd, OrOr, Ampersand, Pipe, Caret, LeftBracket,
				RightBracket, Question, At: "operator";
			default: "keyword";
		};
	}

	/**
	 * What the name at `row` is by the tokens beside it, for one no symbol is known of; null when they do not tell, as for `Name`
	 * where a value is expected, which may be an enum's. `properties` are the fields the file declares, when known.
	 */
	public static function nameType(tokens:TokenTable, row:Int, ?properties:Map<String, Bool>):Null<String> {
		function kindAt(index:Int):TokenKind
			return index < 0 || index >= tokens.length ? Eof : tokens.kind(TokenId.ofRow(index));
		var name = tokens.text(TokenId.ofRow(row)),
			before = kindAt(row - 1),
			after = kindAt(row + 1),
			field = properties != null && properties.exists(name);
		switch before {
			case Class | Struct:
				return "class";
			case Interface:
				return "interface";
			case Enum:
				return "enum";
			case Typedef:
				return "type";
			case Function:
				return "method";
			case At:
				return null;
			case Colon if (kindAt(row - 2) == At):
				return null;
			default:
		}
		if (!startsLowercase(name)) {
			// A name of capitals is a constant, a type's or a case's.
			if (name.byteLength() > 1 && name.toUpperCase() == name)
				return field ? "property" : null;
			if (before == Dot)
				return null;
			return switch before {
				case New | Colon | Less | Arrow | Extends | Implements: "class";
				case _: after == Dot || after == Less ? "class" : null;
			};
		}
		if (before != Dot && isContextualWord(name, after))
			return "keyword";
		if (after == LeftParen)
			return "method";
		if (before == Dot)
			return "property";
		if (isParameterToken(tokens, row))
			return "parameter";
		return field ? "property" : "variable";
	}

	static function startsLowercase(name:String):Bool {
		if (name.isEmpty())
			return false;
		var first = name.utf8Bytes().get(0);
		return first < "A".code || first > "Z".code;
	}

	/** Whether `name`, which the lexer reads as a name, is a word of the language before a token of kind `after`. */
	static function isContextualWord(name:String, after:TokenKind):Bool {
		return switch name {
			case "null" | "cast": true;
			case "as": after == Question;
			case "unsafe":
				switch after {
					case LeftBrace | Identifier | Function | Static | Inline | Public | Private | Final: true;
					case _: false;
				};
			case "override" | "extern" | "abstract" | "macro" | "dynamic" | "async" | "await" | "internal" | "is"
				| "using"
				| "untyped" | "escaping" | "scoped" | "from" | "to":
				switch after {
					case Identifier | TypeInt | TypeBool | TypeFloat | TypeString | Void | Function | Var | Final
						| Static | Inline
						| Public | Private | Class | Struct | Interface | Enum | Typedef | This | New: true;
					case _: false;
				};
			case _: false;
		};
	}

	public static function isParameterToken(tokens:TokenTable, index:Int):Bool {
		if (index + 1 >= tokens.length || tokens.kind(TokenId.ofRow(index + 1)) != Colon)
			return false;
		var depth = 0, cursor = index - 1;
		while (cursor >= 0) {
			switch tokens.kind(TokenId.ofRow(cursor)) {
				case RightParen:
					depth++;
				case LeftParen:
					if (depth == 0)
						return cursor > 0 && (tokens.kind(TokenId.ofRow(cursor - 1)) == Identifier
							|| tokens.kind(TokenId.ofRow(cursor - 1)) == New);
					depth--;
				case LeftBrace, RightBrace, Semicolon:
					return false;
				default:
			}
			cursor--;
		}
		return false;
	}

	static function hasDeclarationModifier(tokens:TokenTable, index:Int, modifier:TokenKind):Bool {
		var cursor = index - 1;
		while (cursor >= 0) {
			var kind = tokens.kind(TokenId.ofRow(cursor));
			if (kind == modifier)
				return true;
			if (kind == LeftBrace || kind == RightBrace || kind == Semicolon)
				return false;
			cursor--;
		}
		return false;
	}

	/** Whether the name from `start` to `end` in `model`'s file is the one that declares `id` (`SemanticIndex.firstLocation`). */
	static function boundFirstAt(model:SemanticModel, id:SemanticSymbolId, start:Int, end:Int):Bool {
		var first = model.index.firstLocation(id);
		return first != null && first.start == start && first.end == end;
	}

	/** The comments of `file` that touch `from` to `to`, in order. */
	public static function commentSpans(file:SourceFile, from:Int, to:Int):Array<{start:Int, end:Int}> {
		var result:Array<{start:Int, end:Int}> = [], bytes = file.bytes, length = bytes.length, position = 0;
		while (position + 1 < length && position < to) {
			var code = bytes.get(position);
			if (code == "\"".code || code == "'".code) {
				position++;
				while (position < length) {
					var inner = bytes.get(position);
					position += inner == "\\".code ? 2 : 1;
					if (inner == code)
						break;
				}
				continue;
			}
			var next = bytes.get(position + 1), start = position;
			if (code == "/".code && next == "/".code) {
				position += 2;
				while (position < length && bytes.get(position) != "\n".code)
					position++;
			} else if (code == "/".code && next == "*".code) {
				position += 2;
				while (position + 1 < length
					&& !(bytes.get(position) == "*".code && bytes.get(position + 1) == "/".code))
					position++;
				position = position + 2 > length ? length : position + 2;
			} else {
				position++;
				continue;
			}
			if (position > from)
				result.push({start: start, end: position});
		}
		return result;
	}

	/** Adds the tokens of `start` to `end`, one for each line: they share `modifiers`. */
	static function addSemanticSpan(file:SourceFile, start:Int, end:Int, type:String, modifiers:Array<String>,
			result:Array<SemanticToken>):Void {
		var partStart = start, position = start;
		while (position < end) {
			if (file.bytes.get(position) == "\n".code) {
				if (position > partStart)
					result.push({span: file.span(partStart, position), type: type, modifiers: modifiers});
				partStart = position + 1;
			}
			position++;
		}
		if (end > partStart)
			result.push({span: file.span(partStart, end), type: type, modifiers: modifiers});
	}

	public static function documentSymbols(service:LanguageService, path:String):Array<DocumentSymbol> {
		var state = service.stateFor(path),
			result:Array<DocumentSymbol> = [],
			ast = state == null ? null : LanguageService.effectiveAst(state);
		if (state == null || ast == null)
			return result;
		for (fn in ast.functions)
			result.push({
				name: fn.name,
				kind: "function",
				detail: '${fn.name}():${LanguageService.resultText(state, ast, null, fn)}',
				span: fn.span
			});
		var astDimensions = ast.dimensions;
		if (astDimensions != null)
			for (dim in astDimensions)
				result.push({
					name: dim.name,
					kind: "type",
					detail: 'dimension ${dim.name}',
					span: dim.span
				});
		for (alias in ast.aliases)
			result.push({
				name: alias.name,
				kind: "type",
				detail: 'typedef ${alias.name}${alias.typeParameters.length == 0 ? "" : "<" + alias.typeParameters.join(",") + ">"}=${LanguageService.typeName(alias.type)}',
				span: alias.span
			});
		for (interfaceDecl in ast.interfaces) {
			result.push({
				name: interfaceDecl.name,
				kind: "interface",
				detail: 'interface ${interfaceDecl.name}',
				span: interfaceDecl.span
			});
			for (method in interfaceDecl.methods)
				result.push({
					name: method.name,
					kind: "method",
					detail: '${method.name}():${LanguageService.typeName(method.result)}',
					span: method.span
				});
		}
		for (enumDecl in ast.enums) {
			result.push({
				name: enumDecl.name,
				kind: "enum",
				detail: 'enum ${enumDecl.name}',
				span: enumDecl.span
			});
			for (caseDecl in enumDecl.cases)
				result.push({
					name: caseDecl.name,
					kind: "enumCase",
					detail: '${enumDecl.name}.${caseDecl.name}(${[for (param in caseDecl.params) (param.optional ? "?" : "") + LanguageService.typeName(param.type)].join(",")})',
					span: caseDecl.span
				});
		}
		for (classDecl in ast.classes) {
			result.push({
				name: classDecl.name,
				kind: classDecl.isStruct == true ? "struct" : "class",
				detail: '${classDecl.isStruct == true ? "struct" : "class"} ${classDecl.name}',
				span: classDecl.span
			});
			for (field in classDecl.fields)
				result.push({
					name: field.name,
					kind: "field",
					detail: '${field.name}:${LanguageService.fieldTypeText(state, ast, classDecl.name, field)}',
					span: field.span
				});
			for (method in classDecl.methods)
				result.push({
					name: method.name,
					kind: "method",
					detail: '${method.name}():${LanguageService.resultText(state, ast, classDecl.name, method)}',
					span: method.span
				});
		}
		result.sort((a, b) -> std.Comparison.compare(a.name, b.name));
		LanguageService.tagResults(result, state);
		return result;
	}

	public static function workspaceSymbols(service:LanguageService, query:String,
			?token:CancellationToken):Array<WorkspaceSymbol> {
		var normalized = query.toLowerCase(),
			result:Array<WorkspaceSymbol> = [];
		for (state in service.compiler.modules) {
			if (token != null)
				token.check();
			if (!state.isSourceFile())
				continue;
			for (symbol in indexedWorkspaceSymbols(service, state))
				if (normalized.isEmpty() || symbol.name.toLowerCase().contains(normalized))
					result.push(symbol);
		}
		service.workspaceIndexComplete = true;
		service.workspaceIndexScanActive = false;
		service.workspaceIndexOrder = [];
		service.workspaceIndexCoverage = [];
		service.workspaceIndexCursor = 0;
		result.sort((left, right) -> {
			var leftPrefix = left.name.toLowerCase().startsWith(normalized),
				rightPrefix = right.name.toLowerCase().startsWith(normalized);
			if (leftPrefix != rightPrefix)
				return leftPrefix ? -1 : 1;
			var name = std.Comparison.compare(left.name, right.name);
			return name == 0 ? std.Comparison.compare(left.identity, right.identity) : name;
		});
		return result.length > 200 ? result.slice(0, 200) : result;
	}

	/** Index a bounded number of workspace files for low-priority editor queries. */
	public static function indexWorkspaceSymbolsChunk(service:LanguageService, limit:Int,
			?token:CancellationToken):Bool {
		if (service.workspaceIndexComplete && !service.workspaceIndexScanActive)
			return false;
		if (limit < 1)
			return true;
		if (!service.workspaceIndexScanActive) {
			service.workspaceIndexOrder =
				[for (name => state in service.compiler.modules) if (state.isSourceFile()) name];
			std.Comparison.sort(service.workspaceIndexOrder);
			service.workspaceIndexCoverage = [for (name in service.workspaceIndexOrder) name => true];
			service.workspaceIndexCursor = 0;
			service.workspaceIndexScanActive = true;
		}
		var indexed = 0;
		while (service.workspaceIndexCursor < service.workspaceIndexOrder.length && indexed < limit) {
			if (token != null)
				token.check();
			var name = service.workspaceIndexOrder[service.workspaceIndexCursor++],
				state = service.compiler.modules.get(name);
			if (state == null)
				continue;
			var cached = service.workspaceIndex.get(name);
			if (cached == null || cached.revision != state.revision) {
				indexedWorkspaceSymbols(service, state);
				indexed++;
			}
		}
		if (service.workspaceIndexCursor >= service.workspaceIndexOrder.length) {
			service.workspaceIndexComplete = true;
			service.workspaceIndexScanActive = false;
			service.workspaceIndexOrder = [];
			service.workspaceIndexCoverage = [];
			service.workspaceIndexCursor = 0;
			return false;
		}
		return true;
	}

	public static function workspaceSymbolsIndexNeedsWork(service:LanguageService):Bool
		return !service.workspaceIndexComplete || service.workspaceIndexScanActive;

	/** Return only indexed workspace candidates; never parse files on a completion request. */
	public static function cachedWorkspaceSymbols(service:LanguageService, query:String,
			?token:CancellationToken):WorkspaceCompletionIndex {
		var normalized = query.toLowerCase(),
			result:Array<WorkspaceSymbol> = [],
			incomplete = !service.workspaceIndexComplete;
		for (state in service.compiler.modules) {
			if (token != null)
				token.check();
			if (!state.isSourceFile())
				continue;
			var cached = service.workspaceIndex.get(state.name);
			if (cached == null || cached.revision != state.revision) {
				incomplete = true;
				continue;
			}
			for (symbol in cached.symbols)
				if (normalized.isEmpty() || symbol.name.toLowerCase().contains(normalized))
					result.push(symbol);
		}
		result.sort((left, right) -> {
			var leftPrefix = left.name.toLowerCase().startsWith(normalized),
				rightPrefix = right.name.toLowerCase().startsWith(normalized);
			if (leftPrefix != rightPrefix)
				return leftPrefix ? -1 : 1;
			var name = std.Comparison.compare(left.name, right.name);
			return name == 0 ? std.Comparison.compare(left.identity, right.identity) : name;
		});
		if (result.length > 200) {
			result.truncate(200);
			incomplete = true;
		}
		return {symbols: result, isIncomplete: incomplete};
	}

	public static function resolveWorkspaceSymbol(service:LanguageService, identity:String,
			revision:Int):Null<WorkspaceSymbol> {
		for (state in service.compiler.modules)
			if (state.revision == revision && state.isSourceFile())
				for (symbol in indexedWorkspaceSymbols(service, state))
					if (symbol.identity == identity)
						return symbol;
		return null;
	}

	public static function workspaceSymbolIdentity(service:LanguageService, identity:String):Null<WorkspaceSymbol> {
		for (state in service.compiler.modules)
			if (state.isSourceFile())
				for (symbol in indexedWorkspaceSymbols(service, state))
					if (symbol.identity == identity)
						return symbol;
		return null;
	}

	public static function indexedWorkspaceSymbols(service:LanguageService,
			state:ModuleState):Array<WorkspaceSymbol> {
		var cached = service.workspaceIndex.get(state.name);
		if (cached != null && cached.revision == state.revision)
			return cached.symbols;
		var ast = LanguageService.effectiveAst(state);
		if (ast == null)
			try {
				var conditional = ConditionalCompilation.process(state.source, service.editorDefines);
				ast = new Parser(new Lexer(state.source, conditional.text).tokenizeTable()).parseDeclarationsOnly();
			} catch (_:CompileError) {}
		var result:Array<WorkspaceSymbol> = [];
		if (ast != null) {
			for (fn in ast.functions)
				addWorkspaceSymbol(service, result, state, fn.name, "function", null,
					'${fn.name}():${LanguageService.resultText(state, ast, null, fn)}',
					fn.span);
			var astDimensions = ast.dimensions;
			if (astDimensions != null)
				for (dim in astDimensions)
					addWorkspaceSymbol(service, result, state, dim.name, "type", null, 'dimension ${dim.name}',
						dim.span);
			for (alias in ast.aliases)
				addWorkspaceSymbol(service, result, state, alias.name, "type", null,
					'typedef ${alias.name}=${LanguageService.typeName(alias.type)}', alias.span);
			for (decl in ast.abstracts)
				addWorkspaceSymbol(service, result, state, decl.name, "type", null,
					(decl.values == null ? 'abstract ' : 'enum abstract ') + decl.name, decl.span);
			for (decl in ast.interfaces) {
				addWorkspaceSymbol(service, result, state, decl.name, "interface", null, 'interface ${decl.name}',
					decl.span);
				for (method in decl.methods)
					addWorkspaceSymbol(service, result, state, method.name, "method", decl.name,
						'${method.name}():${LanguageService.typeName(method.result)}', method.span);
			}
			for (decl in ast.enums) {
				addWorkspaceSymbol(service, result, state, decl.name, "enum", null, 'enum ${decl.name}', decl.span);
				for (item in decl.cases)
					addWorkspaceSymbol(service, result, state, item.name, "enumCase", decl.name,
						decl.name + "." + item.name, item.span);
				for (constant in decl.constants ?? [])
					addWorkspaceSymbol(service, result, state, constant.name, "field", decl.name,
						'${constant.name}:${LanguageService.typeName(constant.type)}', constant.span);
				for (method in decl.methods ?? [])
					if (!EnumConstants.isGetter(method.name))
						addWorkspaceSymbol(service, result, state, method.name, "method", decl.name,
							'${method.name}():${LanguageService.resultText(state, ast, decl.name, method)}',
							method.span);
			}
			for (decl in ast.classes) {
				addWorkspaceSymbol(service, result, state, decl.name, "class", null, 'class ${decl.name}', decl.span);
				for (field in decl.fields)
					addWorkspaceSymbol(service, result, state, field.name, "field", decl.name,
						'${field.name}:${LanguageService.fieldTypeText(state, ast, decl.name, field)}', field.span);
				for (method in decl.methods)
					addWorkspaceSymbol(service, result, state, method.name, "method", decl.name,
						'${method.name}():${LanguageService.resultText(state, ast, decl.name, method)}', method.span);
			}
		}
		service.workspaceIndex.set(state.name, {revision: state.revision, symbols: result});
		return result;
	}

	static function addWorkspaceSymbol(service:LanguageService, result:Array<WorkspaceSymbol>, state:ModuleState,
			name:String, kind:String, container:Null<String>, detail:String, span:SourceSpan):Void {
		var documentation = service.documentationFor(state, span);
		result.push({
			identity: state.name + ":" + kind + ":" + (container == null ? "" : container + ".") + name,
			name: name,
			kind: kind,
			container: container,
			detail: detail,
			path: state.source.path,
			span: span,
			revision: state.revision,
			documentation: documentation.markdown,
			deprecated: documentation.deprecated
		});
	}
}
