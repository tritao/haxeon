package compiler.service;

import compiler.core.CancellationToken;
import compiler.core.Diagnostic.CompileError;
import compiler.core.QualifiedName;
import compiler.core.Source.SourceSpan;
import compiler.doc.ApiText;
import compiler.modules.ModuleState;
import compiler.semantic.EnumConstants;
import compiler.semantic.GeneratedNames;
import compiler.semantic.ModuleCanonicalizer;
import compiler.semantic.SemanticIndex;
import compiler.semantic.SemanticIndex.SemanticSymbolId;
import compiler.semantic.SemanticModel;
import compiler.semantic.SemanticSignature;
import compiler.service.LanguageService.ApiEntry;
import compiler.service.LanguageService.CallHierarchyItem;
import compiler.service.LanguageService.CallHierarchyRelation;
import compiler.service.LanguageService.CompletionItem;
import compiler.service.LanguageService.SignatureHelp;
import compiler.service.LanguageService.SymbolDocumentation;
import compiler.service.LanguageService.SymbolLocation;
import compiler.service.LanguageService.TypeHierarchyItem;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstType;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Token.TokenKind;
import compiler.syntax.TokenTable;
import compiler.types.DeclarationIndex.DeclarationKind;
import compiler.types.Monomorphs;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedAstTools;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedStmtId;
import compiler.types.typing.calls.DefaultArguments;

/** Semantic identity resolved at a cursor position from typed AST, declarations, and module scope. */
enum CursorTarget {
	SymbolTarget(id:SemanticSymbolId);
	LocalTarget(state:ModuleState, fnName:String, localIdentity:String, name:String, declaration:SourceSpan,
		type:Null<CompilerType>);
	TypeParameterTarget(state:ModuleState, ownerKey:String, name:String, declaration:SourceSpan,
		scope:SourceSpan, bounds:Array<CompilerType>);
	AnonymousFieldTarget(aliasId:Null<SemanticSymbolId>, structType:CompilerType, fieldName:String,
		declaration:Null<SourceSpan>, declarationState:Null<ModuleState>, fieldType:CompilerType);
}

/** One compiler-resolved token occurrence in a module. */
typedef TypedOccurrence = {
	final span:SourceSpan;
	final target:CursorTarget;
	final isAliasUse:Bool;
	final isWrite:Bool;
	final exprType:Null<CompilerType>;
}

/** Resolution result at a cursor position. */
typedef ResolvedCursor = {
	final state:ModuleState;
	final model:SemanticModel;
	final target:CursorTarget;
	final isAliasUse:Bool;
	final exprType:Null<CompilerType>;
	final aliasTypeId:Null<SemanticSymbolId>;
}

/** Local binding inside a typed function (including `for`-in, `catch`, `switch`, and comprehension locals). */
private typedef LocalEntry = {
	final identity:String;
	final name:String;
	final declaration:SourceSpan;
	final type:Null<CompilerType>;
	final existingId:Null<SemanticSymbolId>;
}

/** Per-query symbol/type lookup cache for navigation and reference scans. */
typedef NavLookupCache = {
	final canonicalTypes:Map<String, Null<SemanticSymbolId>>;
	final canonicalTypesKnown:Map<String, Bool>;
	final canonicalSymbols:Map<String, Null<SemanticSymbolId>>;
	final canonicalSymbolsKnown:Map<String, Bool>;
	var moduleTypeIndex:Null<Map<String, SemanticSymbolId>>;
	var moduleSymbolIndex:Null<Map<String, SemanticSymbolId>>;
	var typedClassesByName:Null<Map<String, compiler.types.TypedAst.TypedClass>>;
	var anonymousAliases:Null<Array<{name:String, type:CompilerType}>>;
	final resolveAnonymousAliases:Bool;
}

/**
 * Navigation, hover, signature help, and call/type hierarchy queries backed by `LanguageService`.
 */
@:allow(compiler.service)
class LanguageServiceNavigation {
	static function withNavCache<T>(service:LanguageService, resolveAnonymousAliases:Bool, body:() -> T):T {
		var prev = service.activeNavCache;
		service.activeNavCache = {
			canonicalTypes: [],
			canonicalTypesKnown: [],
			canonicalSymbols: [],
			canonicalSymbolsKnown: [],
			moduleTypeIndex: null,
			moduleSymbolIndex: null,
			typedClassesByName: null,
			anonymousAliases: null,
			resolveAnonymousAliases: resolveAnonymousAliases
		};
		try {
			var result = body();
			service.activeNavCache = prev;
			return result;
		} catch (error:Exception) {
			service.activeNavCache = prev;
			throw error;
		}
	}
	public static function hover(service:LanguageService, path:String, position:Int):Null<String> {
		var state = service.stateFor(path),
			ast = state == null ? null : LanguageService.effectiveAst(state);
		if (state == null || ast == null)
			return null;
		state = service.ensureBodiesIndexed(state, null, position);
		var model = service.modelOf(state),
			quantityHit = QuantityHover.hoverAt(service, state, ast, model, position);
		if (quantityHit != null)
			return quantityHit.label;
		var cursor = resolveCursor(service, state, position),
			indexedId:Null<SemanticSymbolId> = switch (cursor == null ? null : cursor.target) {
				case SymbolTarget(id): id;
				case LocalTarget(_, _, _, name, _, type):
					return type == null ? name : name + ":" + QuantityHover.formatType(service, state, type);
				case TypeParameterTarget(_, _, name, _, _, bounds):
					return bounds.length == 0 ? "type parameter " + name : "type parameter " + name + ":"
						+ [for (bound in bounds) QuantityHover.formatType(service, state, bound)].join(" & ");
				case AnonymousFieldTarget(_, _, fieldName, _, _, fieldType):
					return fieldName + ":" + QuantityHover.formatType(service, state, fieldType);
				case null:
					model == null ? null : model.index.symbolIdAt(position);
			};
		var described = indexedId == null ? null : service.apiEntry(indexedId);
		// A declaration is shown as the API reference shows it; a local, or an edit not yet analyzed, as the index has it.
		switch described {
			case TypeEntry(declaration):
				return ApiText.declaration(declaration);
			case MemberEntry(member, _):
				return ApiText.member(member);
			case null:
		}
		var indexedSignature = indexedId == null
			? null : service.compiler.semanticWorkspace.indexedSignature(indexedId);
		if (indexedSignature != null)
			return indexedSignature.label;
		if (indexedId != null && model != null) {
			var resolvedSym = service.compiler.semanticWorkspace.indexedSymbol(indexedId),
				indexed = resolvedSym != null ? resolvedSym.symbol : model.index.symbol(indexedId),
				indexedType = cursor != null && cursor.exprType != null
					? cursor.exprType : effectiveTypeAt(model.index, position);
			if (indexed != null && indexedType != null)
				return LanguageService.sourceName(indexed.name) + ":"
					+ QuantityHover.formatType(service, state, indexedType);
		}
		if (indexedId == null && model != null) {
			var exprType = model.index.typeAt(position);
			if (exprType != null && exprType.match(TQuantity(_)))
				return QuantityHover.formatType(service, state, exprType);
		}
		var name = LanguageService.identifierPrefix(state.source, position);
		if (name.isEmpty())
			return null;
		var qualifier = LanguageService.memberQualifier(state.source, position);
		if (qualifier != null) {
			for (enumDecl in ast.enums)
				if (enumDecl.name == qualifier)
					for (caseDecl in enumDecl.cases)
						if (caseDecl.name == name)
							return '${enumDecl.name}.${caseDecl.name}(${[for (param in caseDecl.params) (param.optional ? "?" : "") + LanguageService.typeName(param.type)].join(",")})';
			for (classDecl in ast.classes)
				if (classDecl.name == qualifier)
					for (field in classDecl.fields)
						if (field.name == name && field.isStatic)
							return '${field.name}:${LanguageService.fieldTypeText(state, ast, classDecl.name, field)}';
			var context = model == null ? null : model.index.completionContext(position, qualifier),
				members:Array<CompletionItem> = [];
			if (context != null && context.receiver != null) {
				var seen:Map<String, Bool> = [];
				LanguageServiceCompletion.addInstanceMembers(service, context.receiver, name, members, seen);
				if (members.length > 0)
					return members[0].detail;
			}
		}
		for (symbol in service.documentSymbols(path))
			if (symbol.name == name)
				return symbol.detail;
		return null;
	}

	public static function hoverDocumentation(service:LanguageService, path:String,
			position:Int):Null<SymbolDocumentation> {
		var state = service.stateFor(path),
			ast = state == null ? null : LanguageService.effectiveAst(state);
		if (state != null && ast != null) {
			state = service.ensureBodiesIndexed(state, null, position);
			var quantityHit = QuantityHover.hoverAt(service, state, ast, service.modelOf(state), position);
			if (quantityHit != null)
				return QuantityHover.documentationOf(service, quantityHit);
		}
		var cursor = state == null ? null : resolveCursor(service, state, position),
			symbolId:Null<SemanticSymbolId> = switch (cursor == null ? null : cursor.target) {
				case SymbolTarget(id): id;
				case _:
					var context = service.semanticQuery(path, position);
					context == null ? null : context.symbol;
			};
		if (symbolId == null)
			return null;
		var resolved = service.compiler.semanticWorkspace.indexedSymbol(symbolId);
		if (resolved == null)
			return null;
		var documentation = service.documentationFor(resolved.state, resolved.symbol.declaration);
		if (documentation.lines.length > 0)
			return documentation;
		// A member without a comment of its own is documented by the one it overrides or implements, as the reference shows.
		return switch service.apiEntry(symbolId) {
			case MemberEntry(member,
				owner) if (member.overrides != null && owner != null && service.apiBuilder != null):
				service.apiBuilder.inheritedDocumentation(owner, member.name) ?? documentation;
			case _:
				documentation;
		};
	}

	public static function signatureHelp(service:LanguageService, path:String, position:Int):Null<SignatureHelp> {
		var state = service.stateFor(path);
		if (state == null)
			return null;
		state = service.ensureBodiesIndexed(state, null, position);
		var tokens = service.tokensOf(state),
			model = service.modelOf(state);
		if (tokens == null || model == null)
			return null;
		var open = callOpenToken(tokens, position);
		if (open < 1)
			return null;
		var callee = open - 1;
		// A call's type arguments sit between its callee and its parenthesis (`decode<User>(bytes)`).
		if (callee >= 0 && tokens.kind(TokenId.ofRow(callee)) == Greater) {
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
		var id = model.index.symbolIdAt(tokens.start(TokenId.ofRow(callee)) + 1);
		// A construction that does not type yet binds nothing: its class is the one the name stands for here.
		if (id == null && callee > 0 && tokens.kind(TokenId.ofRow(callee - 1)) == New) {
			var start = tokens.start(TokenId.ofRow(callee)),
				written = state.source.slice(start, tokens.end(TokenId.ofRow(callee)));
			for (symbol in service.compiler.semanticWorkspace.visibleSymbols(state))
				if (id == null && symbol.name == written && symbol.kind == DeclarationKind.Class)
					id = symbol.id;
		}
		var callable = id == null ? null : service.apiCallable(id),
			described:Null<compiler.semantic.SemanticIndex.SemanticSignatureInfo> = callable == null ? null : {
				label: ApiText.member(callable),
				parameters: [for (argument in callable.arguments ?? []) ApiText.argument(argument)],
				result: callable.result == null ? "" : ApiText.type(callable.result)
			},
			signature = described != null ? described : id == null
				? null : service.compiler.semanticWorkspace.indexedSignature(id);
		if (signature == null)
			return null;
		var active = activeCallParameter(tokens, open, position);
		if (signature.parameters.length > 0 && active >= signature.parameters.length)
			active = signature.parameters.length - 1;
		var resolved = id == null ? null : service.compiler.semanticWorkspace.indexedSymbol(id),
			documentation = resolved == null ? null : service.documentationFor(resolved.state,
				resolved.symbol.declaration);
		var result:SignatureHelp = {label: signature.label,
			parameters: signature.parameters,
			activeParameter: active,
			documentation: documentation == null ? null : documentation.markdown,
			parameterDocumentation: documentation == null ? null : [for (parameter in signature.parameters) {
				var split = parameter.splitOnce(":"),
					name = split == null ? parameter : split.before;
				documentation.parameters.get(name.removePrefix("?"));
			}]};
		LanguageService.tagResults([result], state);
		return result;
	}

	static function callOpenToken(tokens:TokenTable, position:Int):Int {
		var depth = 0;
		var index = tokens.length - 1;
		while (index >= 0 && tokens.start(TokenId.ofRow(index)) >= position)
			index--;
		while (index >= 0) {
			switch tokens.kind(TokenId.ofRow(index)) {
				case RightParen:
					depth++;
				case LeftParen:
					if (depth == 0)
						return index;
					depth--;
				default:
			}
			index--;
		}
		return -1;
	}

	static function activeCallParameter(tokens:TokenTable, open:Int, position:Int):Int {
		var depth = 0, active = 0;
		for (index in open + 1...tokens.length) {
			var token = TokenId.ofRow(index);
			if (tokens.start(token) >= position)
				break;
			switch tokens.kind(token) {
				case LeftParen, LeftBracket, LeftBrace:
					depth++;
				case RightParen, RightBracket, RightBrace:
					if (depth > 0)
						depth--;
				case Comma:
					if (depth == 0)
						active++;
				default:
			}
		}
		return active;
	}

	public static function definition(service:LanguageService, path:String, position:Int):Null<SymbolLocation>
		return indexedDefinition(service, path, position);

	public static function importDefinition(service:LanguageService, path:String, position:Int):Null<SymbolLocation> {
		var resolved = resolveImportTarget(service, path, position);
		return resolved == null ? null : resolved.location;
	}

	public static function importHover(service:LanguageService, path:String, position:Int):Null<String> {
		var resolved = resolveImportTarget(service, path, position);
		return resolved == null ? null : resolved.detail;
	}

	static function resolveImportTarget(service:LanguageService, path:String,
			position:Int):Null<{
				location:SymbolLocation,
				detail:String
			}> {
		var state = service.stateFor(path);
		if (state == null)
			return null;
		var tokens = LanguageService.effectiveTokens(state);
		if (tokens.length == 0) {
			try {
				var conditional = ConditionalCompilation.process(state.source, service.editorDefines);
				tokens = new Lexer(state.source, conditional.text).tokenizeTable();
			} catch (_:CompileError) {
				return null;
			}
		}
		var index = 0, segments:Null<Array<String>> = null, hit = -1;
		while (index < tokens.length) {
			var tok = TokenId.ofRow(index),
				kind = tokens.kind(tok);
			if (kind != Import && !(kind == Identifier && tokens.text(tok) == "using")) {
				index++;
				continue;
			}
			index++;
			if (index >= tokens.length || tokens.kind(TokenId.ofRow(index)) != Identifier)
				continue;
			var parts:Array<String> = [], matched = -1;
			while (index < tokens.length && tokens.kind(TokenId.ofRow(index)) == Identifier) {
				var partTok = TokenId.ofRow(index);
				if (position >= tokens.start(partTok) && position <= tokens.end(partTok))
					matched = parts.length;
				parts.push(tokens.text(partTok));
				index++;
				if (index + 1 < tokens.length && tokens.kind(TokenId.ofRow(index)) == Dot
					&& tokens.kind(TokenId.ofRow(index + 1)) == Identifier)
					index++;
				else
					break;
			}
			// `import a.B as Alias` / `import a.B in Alias`: cursor on `Alias` navigates to `a.B`.
			if (index + 1 < tokens.length
				&& (tokens.kind(TokenId.ofRow(index)) == In
				|| (tokens.kind(TokenId.ofRow(index)) == Identifier && tokens.text(TokenId.ofRow(index)) == "as"))
				&& tokens.kind(TokenId.ofRow(index + 1)) == Identifier) {
				var aliasTok = TokenId.ofRow(index + 1);
				if (position >= tokens.start(aliasTok) && position <= tokens.end(aliasTok))
					matched = parts.length - 1;
				index += 2;
			}
			if (matched >= 0) {
				segments = parts;
				hit = matched;
				break;
			}
		}
		if (segments == null || hit < 0)
			return null;
		var parts:Array<String> = segments;
		function moduleFor(count:Int):Null<ModuleState> {
			if (count <= 0)
				return null;
			var name = parts.slice(0, count).join("."),
				loaded = service.compiler.modules.get(name);
			if (loaded != null)
				return loaded.isSourceFile() ? loaded : null;
			return service.compiler.readModule(name);
		}
		var declaration = parts[hit],
			target = moduleFor(hit + 1),
			ownerType:Null<String> = null,
			allowTopLevel = true,
			allowMembers = false;
		if (target == null) {
			target = moduleFor(hit);
			if (target != null) {
				ownerType = LanguageService.sourceName(target.name);
				allowMembers = true;
			}
		}
		if (target == null && hit >= 2) {
			target = moduleFor(hit - 1);
			if (target != null) {
				ownerType = parts[hit - 1];
				allowTopLevel = false;
				allowMembers = true;
			}
		}
		if (target == null)
			return null;
		var found = findAstImportDeclaration(service, target, declaration, ownerType, allowTopLevel, allowMembers),
			span = found != null ? found.span : target.source.span(0, 0),
			detail = found != null ? found.detail : "module " + target.name,
			symbolName = found != null ? found.symbolName : declaration,
			origin = service.compiler.ffi.sourceOrigin(target.source.path, symbolName);
		var location:SymbolLocation = origin == null ? {
			path: target.source.path,
			span: span,
			revision: LanguageService.snapshotRevision(target),
			stale: false
		} : {
			path: origin.file.path,
			span: origin,
			revision: 0,
			stale: false
		};
		return {location: location, detail: detail};
	}

	static function findAstImportDeclaration(service:LanguageService, state:ModuleState, declaration:String,
			ownerType:Null<String>, allowTopLevel:Bool, allowMembers:Bool):Null<{
				span:SourceSpan,
				detail:String,
				symbolName:String
			}> {
		var ast = service.parsedAst(state);
		if (ast == null)
			return null;
		if (allowTopLevel) {
			for (decl in ast.classes)
				if (decl.name == declaration)
					return {
						span: decl.nameSpan ?? decl.span,
						detail: (decl.isStruct == true ? "struct " : "class ") + decl.name,
						symbolName: decl.name
					};
			for (decl in ast.interfaces)
				if (decl.name == declaration)
					return {
						span: decl.nameSpan ?? decl.span,
						detail: "interface " + decl.name,
						symbolName: decl.name
					};
			for (decl in ast.enums)
				if (decl.name == declaration)
					return {
						span: decl.nameSpan ?? decl.span,
						detail: "enum " + decl.name,
						symbolName: decl.name
					};
			var astDimensions = ast.dimensions;
			if (astDimensions != null)
				for (decl in astDimensions)
					if (decl.name == declaration)
						return {
							span: decl.nameSpan ?? decl.span,
							detail: "dimension " + decl.name,
							symbolName: decl.name
						};
			for (decl in ast.abstracts)
				if (decl.name == declaration)
					return {
						span: decl.nameSpan ?? decl.span,
						detail: (decl.values == null ? "abstract " : "enum abstract ") + decl.name,
						symbolName: decl.name
					};
			for (alias in ast.aliases)
				if (alias.name == declaration)
					return {
						span: alias.nameSpan ?? alias.span,
						detail: 'typedef ${alias.name}=${LanguageService.typeName(alias.type)}',
						symbolName: alias.name
					};
			for (fn in ast.functions)
				if (fn.name == declaration)
					return {
						span: fn.nameSpan ?? fn.span,
						detail: '${fn.name}():${LanguageService.resultText(state, ast, null, fn)}',
						symbolName: fn.name
					};
			var moduleFields = ast.fields;
			if (moduleFields != null)
				for (field in moduleFields)
					if (field.name == declaration)
						return {
							span: field.nameSpan ?? field.span,
							detail: '${field.name}:${LanguageService.typeName(field.type)}',
							symbolName: field.name
						};
		}
		if (allowMembers) {
			for (decl in ast.classes)
				if (ownerType == null || decl.name == ownerType) {
					for (field in decl.fields)
						if (field.isStatic && field.name == declaration)
							return {
								span: field.nameSpan ?? field.span,
								detail: '${field.name}:${LanguageService.fieldTypeText(state, ast, decl.name, field)}',
								symbolName: decl.name + "." + field.name
							};
					for (method in decl.methods)
						if (method.isStatic && method.name == declaration)
							return {
								span: method.nameSpan ?? method.span,
								detail: LanguageService.methodDetail(state, ast, decl.name, method),
								symbolName: decl.name + "." + method.name
							};
				}
			for (decl in ast.enums)
				if (ownerType == null || decl.name == ownerType) {
					for (item in decl.cases)
						if (item.name == declaration)
							return {
								span: item.span,
								detail: decl.name + "." + item.name,
								symbolName: decl.name + "." + item.name
							};
					var enumFields = decl.fields;
					if (enumFields != null)
						for (field in enumFields)
							if (field.isStatic && field.name == declaration)
								return {
									span: field.nameSpan ?? field.span,
									detail: '${field.name}:${LanguageService.typeName(field.type)}',
									symbolName: decl.name + "." + field.name
								};
					var enumMethods = decl.methods;
					if (enumMethods != null)
						for (method in enumMethods)
							if (method.isStatic && !EnumConstants.isGetter(method.name) && method.name == declaration)
								return {
									span: method.nameSpan ?? method.span,
									detail: LanguageService.methodDetail(state, ast, decl.name, method),
									symbolName: decl.name + "." + method.name
								};
				}
			var astDimensions = ast.dimensions;
			if (astDimensions != null)
				for (decl in astDimensions)
					if (decl.name == declaration)
						return {
							span: decl.nameSpan ?? decl.span,
							detail: "dimension " + decl.name,
							symbolName: decl.name
						};
			for (decl in ast.abstracts)
				if (ownerType == null || decl.name == ownerType) {
					var values = decl.values;
					if (values != null)
						for (value in values)
							if (value.name == declaration)
								return {
									span: value.span,
									detail: decl.name + "." + value.name,
									symbolName: decl.name + "." + value.name
								};
					for (field in decl.fields)
						if (field.isStatic && field.name == declaration)
							return {
								span: field.nameSpan ?? field.span,
								detail: '${field.name}:${LanguageService.typeName(field.type)}',
								symbolName: decl.name + "." + field.name
							};
					for (method in decl.methods)
						if (method.isStatic && method.name == declaration)
							return {
								span: method.nameSpan ?? method.span,
								detail: LanguageService.methodDetail(state, ast, decl.name, method),
								symbolName: decl.name + "." + method.name
							};
				}
		}
		return null;
	}

	public static function typeDefinition(service:LanguageService, path:String, position:Int,
			?token:CancellationToken):Null<SymbolLocation> {
		if (token != null)
			token.check();
		var state = service.stateFor(path);
		if (state == null)
			return null;
		state = service.ensureBodiesIndexed(state, token, position);
		var model = service.modelOf(state);
		if (model == null)
			return null;
		var cursor = resolveCursor(service, state, position),
			target:Null<SemanticSymbolId> = null;
		if (cursor != null) {
			switch cursor.target {
				case SymbolTarget(id):
					var symbol = service.compiler.semanticWorkspace.indexedSymbol(id);
					if (symbol != null && isTypeDeclaration(symbol.symbol.kind))
						target = symbol.symbol.id;
					else if (cursor.aliasTypeId != null)
						target = cursor.aliasTypeId;
				case AnonymousFieldTarget(_, _, _, _, _, fieldType):
					var declaration = typeDeclaration(service, fieldType);
					if (declaration != null)
						target = resolveTypeInScope(service, state, declaration);
				case LocalTarget(_, _, _, _, _, type):
					if (cursor.aliasTypeId != null)
						target = cursor.aliasTypeId;
					else if (type != null) {
						var declaration = typeDeclaration(service, type);
						if (declaration != null)
							target = resolveTypeInScope(service, state, declaration);
					}
				case TypeParameterTarget(_, _, _, _, _, _):
					return null;
			}
			if (target == null && cursor.exprType != null) {
				var exprType = Monomorphs.follow(cursor.exprType);
				if (exprType.match(TTypeParameter(_, _)))
					return null;
				if (cursor.aliasTypeId != null && exprType.match(TAnonymous(_, _)))
					target = cursor.aliasTypeId;
				else {
					var declaration = typeDeclaration(service, exprType);
					if (declaration != null)
						target = resolveTypeInScope(service, state, declaration);
				}
			}
		}
		if (target == null) {
			var fallbackType = effectiveTypeAt(model.index, position);
			if (fallbackType != null) {
				var followed = Monomorphs.follow(fallbackType);
				if (followed.match(TTypeParameter(_, _)))
					return null;
				var declaration = typeDeclaration(service, followed);
				if (declaration != null)
					target = resolveTypeInScope(service, state, declaration);
			}
		}
		if (target == null)
			return null;
		var resolved = service.compiler.semanticWorkspace.indexedSymbol(target);
		return resolved == null ? null : definitionLocation(service, resolved.state, resolved.symbol);
	}

	public static function implementations(service:LanguageService, path:String, position:Int,
			?token:CancellationToken):Array<SymbolLocation> {
		service.indexLeftOutBodies(token);
		var state = service.stateFor(path);
		if (state == null)
			return [];
		state = service.ensureBodiesIndexed(state, token, position);
		var cursor = resolveCursor(service, state, position),
			symbolId:Null<SemanticSymbolId> = switch (cursor == null ? null : cursor.target) {
				case SymbolTarget(id): id;
				case _:
					var model = service.modelOf(state);
					model == null ? null : model.index.symbolIdAt(position);
			};
		if (symbolId == null)
			return [];
		var canonical = canonicalImplementations(service, symbolId, token);
		if (canonical != null)
			return canonical;
		return [for (implementation in service.compiler.semanticWorkspace.implementations(symbolId, token))
			{
				path: implementation.span.file.path,
				span: implementation.span,
				revision: LanguageService.snapshotRevision(implementation.state),
				stale: LanguageService.snapshotRevision(implementation.state) != implementation.state.revision
			}];
	}

	static function typeDeclaration(service:LanguageService, type:Null<CompilerType>):Null<String> {
		if (type == null)
			return null;
		return switch Monomorphs.follow(type) {
			case TNullable(element): typeDeclaration(service, element);
			case TAbstract(declaration, _, _), TInstance(_, declaration, _):
				GeneratedNames.ownerSpecializationDeclaration(declaration.name) ?? declaration.name;
			case TAnonymous(name, _):
				if (SemanticSignature.isRecursiveAnonymousName(name))
					name.removePrefix("recursive:");
				else {
					var semantic = service.compiler.state.semanticProgram;
					semantic != null && semantic.declarations.aliases.withoutReads().exists(name) ? name : null;
				}
			default: null;
		};
	}

	static function isTypeDeclaration(kind:DeclarationKind):Bool
		return kind == DeclarationKind.Alias || kind == DeclarationKind.Enum || kind == DeclarationKind.Abstract
			|| kind == DeclarationKind.Interface
			|| kind == DeclarationKind.Class;

	static function indexedDefinition(service:LanguageService, path:String, position:Int):Null<SymbolLocation> {
		var state = service.stateFor(path);
		if (state == null)
			return null;
		state = service.ensureBodiesIndexed(state, null, position);
		var cursor = resolveCursor(service, state, position);
		if (cursor == null)
			return null;
		return switch cursor.target {
			case SymbolTarget(id):
				var resolved = service.compiler.semanticWorkspace.indexedSymbol(id);
				resolved == null ? null : definitionLocation(service, resolved.state, resolved.symbol);
			case LocalTarget(ownerState, _, _, _, declaration, _):
				spanLocation(ownerState, declaration);
			case TypeParameterTarget(ownerState, _, _, declaration, _, _):
				spanLocation(ownerState, declaration);
			case AnonymousFieldTarget(aliasId, _, _, declaration, declarationState, _):
				if (declaration != null && declarationState != null)
					spanLocation(declarationState, declaration);
				else if (aliasId != null) {
					var resolved = service.compiler.semanticWorkspace.indexedSymbol(aliasId);
					resolved == null ? null : definitionLocation(service, resolved.state, resolved.symbol);
				} else
					null;
		};
	}

	static function spanLocation(state:ModuleState, span:SourceSpan):SymbolLocation
		return {
			path: span.file.path,
			span: span,
			revision: LanguageService.snapshotRevision(state),
			stale: LanguageService.snapshotRevision(state) != state.revision
		};

	static function definitionLocation(service:LanguageService, state:ModuleState,
			symbol:compiler.semantic.SemanticIndex.IndexedSemanticSymbol):SymbolLocation {
		var origin = service.compiler.ffi.sourceOrigin(symbol.declaration.file.path, symbol.name);
		return origin == null ? {
			path: symbol.declaration.file.path,
			span: symbol.declaration,
			revision: LanguageService.snapshotRevision(state),
			stale: LanguageService.snapshotRevision(state) != state.revision
		} : {
			path: origin.file.path,
			span: origin,
			revision: 0,
			stale: false
		};
	}

	public static function prepareCallHierarchy(service:LanguageService, path:String,
			position:Int):Null<CallHierarchyItem> {
		var state = service.stateFor(path);
		if (state == null)
			return null;
		state = service.ensureBodiesIndexed(state, null, position);
		var cursor = resolveCursor(service, state, position),
			id:Null<SemanticSymbolId> = switch (cursor == null ? null : cursor.target) {
				case SymbolTarget(symbolId): symbolId;
				case _: null;
			};
		return id == null ? null : callHierarchyItem(service, id);
	}

	public static function incomingCalls(service:LanguageService, identity:String, revision:Int,
			?token:CancellationToken):Array<CallHierarchyRelation>
		return hierarchyCalls(service, identity, revision, true, token);

	public static function outgoingCalls(service:LanguageService, identity:String, revision:Int,
			?token:CancellationToken):Array<CallHierarchyRelation>
		return hierarchyCalls(service, identity, revision, false, token);

	public static function isCallHierarchyCurrent(service:LanguageService, identity:String, revision:Int):Bool {
		var item = callHierarchyItem(service, cast identity);
		return item != null && item.revision == revision;
	}

	public static function prepareTypeHierarchy(service:LanguageService, path:String,
			position:Int):Null<TypeHierarchyItem> {
		var state = service.stateFor(path);
		if (state == null)
			return null;
		state = service.ensureBodiesIndexed(state, null, position);
		var cursor = resolveCursor(service, state, position),
			id:Null<SemanticSymbolId> = switch (cursor == null ? null : cursor.target) {
				case SymbolTarget(symbolId): symbolId;
				case _: null;
			};
		return id == null ? null : typeHierarchyItem(service, id);
	}

	public static function typeSupertypes(service:LanguageService, identity:String, revision:Int,
			?token:CancellationToken):Array<TypeHierarchyItem>
		return hierarchyTypes(service, identity, revision, true, token);

	public static function typeSubtypes(service:LanguageService, identity:String, revision:Int,
			?token:CancellationToken):Array<TypeHierarchyItem>
		return hierarchyTypes(service, identity, revision, false, token);

	public static function isTypeHierarchyCurrent(service:LanguageService, identity:String, revision:Int):Bool {
		var item = typeHierarchyItem(service, cast identity);
		return item != null && item.revision == revision;
	}

	static function callHierarchyItem(service:LanguageService, identity:SemanticSymbolId):Null<CallHierarchyItem> {
		var resolved = service.compiler.semanticWorkspace.indexedSymbol(identity);
		if (resolved == null)
			return null;
		var signature = service.compiler.semanticWorkspace.indexedSignature(identity),
			kind = switch resolved.symbol.kind {
				case DeclarationKind.Function: "function";
				case DeclarationKind.Class: "class";
				case DeclarationKind.Member if (signature != null): "method";
				default: return null;
			},
				documentation = service.documentationFor(resolved.state, resolved.symbol.declaration),
				detail = signature == null ? resolved.symbol.name : signature.label;
		if (!documentation.markdown.isEmpty())
			detail += " — " + documentation.markdown.split("\n")[0];
		return {
			identity: '$identity',
			name: LanguageService.sourceName(resolved.symbol.name),
			kind: kind,
			detail: detail,
			path: resolved.state.source.path,
			span: resolved.symbol.declaration,
			revision: resolved.state.revision,
			documentation: documentation.markdown
		};
	}

	static function hierarchyCalls(service:LanguageService, identity:String, revision:Int, incoming:Bool,
			?token:CancellationToken):Array<CallHierarchyRelation> {
		service.indexLeftOutBodies(token);
		var origin = callHierarchyItem(service, cast identity),
			grouped:Map<String, CallHierarchyRelation> = [];
		if (origin == null || origin.revision != revision)
			return [];
		for (located in service.compiler.semanticWorkspace.indexedCalls(token)) {
			var edge = located.edge,
				matches = incoming ? '${edge.callee}' == identity : '${edge.caller}' == identity;
			if (!matches)
				continue;
			var relatedId = incoming ? edge.caller : edge.callee,
				key = '$relatedId',
				relation = grouped.get(key);
			if (relation == null) {
				var item = callHierarchyItem(service, relatedId);
				if (item == null)
					continue;
				grouped.set(key, relation = {item: item, ranges: []});
			}
			relation.ranges.push(edge.span);
		}
		var result = [for (relation in grouped) relation];
		result.sort((left, right) -> std.Comparison.compare(left.item.identity, right.item.identity));
		for (relation in result)
			relation.ranges.sort((left, right) -> std.Comparison.compare(left.start, right.start));
		return result;
	}

	static function typeHierarchyItem(service:LanguageService, identity:SemanticSymbolId):Null<TypeHierarchyItem> {
		var resolved = service.compiler.semanticWorkspace.indexedSymbol(identity);
		if (resolved == null)
			return null;
		var kind = switch resolved.symbol.kind {
			case DeclarationKind.Class: "class";
			case DeclarationKind.Interface: "interface";
			default: return null;
		};
		return {
			identity: '$identity',
			name: LanguageService.sourceName(resolved.symbol.name),
			kind: kind,
			detail: resolved.symbol.name,
			path: resolved.state.source.path,
			span: resolved.symbol.declaration,
			revision: resolved.state.revision
		};
	}

	static function hierarchyTypes(service:LanguageService, identity:String, revision:Int, supertypes:Bool,
			?token:CancellationToken):Array<TypeHierarchyItem> {
		var origin = typeHierarchyItem(service, cast identity);
		if (origin == null || origin.revision != revision)
			return [];
		var identities = supertypes ? service.compiler.semanticWorkspace.directTypeSupertypes(cast identity,
			token) : service.compiler.semanticWorkspace.directTypeSubtypes(cast identity, token),
			result:Array<TypeHierarchyItem> = [];
		for (related in identities) {
			var item = typeHierarchyItem(service, related);
			if (item != null)
				result.push(item);
		}
		result.sort((left, right) -> {
			var name = std.Comparison.compare(left.name, right.name);
			return name == 0 ? std.Comparison.compare(left.identity, right.identity) : name;
		});
		return result;
	}

	/**
	 * Resolves the exact compiler semantic target at byte offset `position` of `state` from typed bodies,
	 * type-parameter scopes, `typedef` anonymous fields, module-scoped type references, and the semantic index.
	 */
	static function resolveCursor(service:LanguageService, state:ModuleState, position:Int):Null<ResolvedCursor> {
		return withNavCache(service, true, () -> resolveCursorUncached(service, state, position));
	}

	static function resolveCursorUncached(service:LanguageService, state:ModuleState,
			position:Int):Null<ResolvedCursor> {
		var model = service.modelOf(state);
		if (model == null)
			return null;
		var tokens = service.tokensOf(state),
			ast = LanguageService.effectiveAst(state);
		// 1. Exact typed-AST occurrence inside the enclosing function(s) / field initializer(s).
		var typed = collectModuleTypedOccurrences(service, state, position, null),
			bestTyped = bestOccurrenceAt(typed, position);
		if (bestTyped != null) {
			var aliasTypeId = resolveAliasTypeAt(service, state, ast, tokens, position, bestTyped.target,
				bestTyped.exprType);
			return {
				state: state,
				model: model,
				target: bestTyped.target,
				isAliasUse: bestTyped.isAliasUse,
				exprType: bestTyped.exprType,
				aliasTypeId: aliasTypeId
			};
		}
		// 2. Type parameter declarations & references, typedef anonymous fields, and module-scoped type references.
		var declRefs = collectModuleDeclarationOccurrences(service, state, position, null),
			bestDecl = bestOccurrenceAt(declRefs, position);
		if (bestDecl != null)
			return {
				state: state,
				model: model,
				target: bestDecl.target,
				isAliasUse: bestDecl.isAliasUse,
				exprType: bestDecl.exprType,
				aliasTypeId: null
			};
		// 3. Semantic index fallback (declarations, normal locals, recovered models).
		var indexedId = model.index.symbolIdAt(position);
		if (indexedId == null)
			return null;
		// When `position` is on an ambiguous type reference (e.g. two imports with the same short name), do not guess.
		var tokenRow = tokenIndexAtPosition(tokens, position);
		if (tokenRow >= 0 && isTypeReferenceToken(tokens, tokenRow)
			&& isAmbiguousImportName(ast, tokens.text(TokenId.ofRow(tokenRow))))
			return null;
		var exprType = effectiveTypeAt(model.index, position),
			target = SymbolTarget(indexedId),
			aliasTypeId = resolveAliasTypeAt(service, state, ast, tokens, position, target, exprType);
		return {
			state: state,
			model: model,
			target: target,
			isAliasUse: false,
			exprType: exprType,
			aliasTypeId: aliasTypeId
		};
	}

	static function bestOccurrenceAt(occurrences:Array<TypedOccurrence>, position:Int):Null<TypedOccurrence> {
		var best:Null<TypedOccurrence> = null,
			bestWidth = 0x7fffffff;
		for (entry in occurrences) {
			if (position >= entry.span.start && position <= entry.span.end) {
				var width = entry.span.end - entry.span.start;
				if (best == null || width < bestWidth) {
					best = entry;
					bestWidth = width;
				}
			}
		}
		return best;
	}

	/**
	 * Collects all compiler-typed occurrences in `state` (from typed bodies and field initializers).
	 * When `position != null`, only functions/initializers whose span contains `position` are walked.
	 */
	static function collectModuleTypedOccurrences(service:LanguageService, state:ModuleState,
			position:Null<Int>, token:Null<CancellationToken>):Array<TypedOccurrence> {
		var result:Array<TypedOccurrence> = [],
			tokens = service.tokensOf(state),
			model = service.modelOf(state);
		if (tokens == null || tokens.length == 0 || model == null)
			return result;
		final activeModel:SemanticModel = model;
		var ast = LanguageService.effectiveAst(state),
			cache = service.activeNavCache,
			resolveAliases = cache == null || cache.resolveAnonymousAliases,
			aliasHints:Map<String, SemanticSymbolId> = resolveAliases
				? buildModuleAliasHints(service, state, ast) : [],
			seenFunctions:Map<String, Bool> = [];
		function visitFn(fn:TypedFunction):Void {
			if (token != null)
				token.check();
			if (fn.releasedReaches != null || seenFunctions.exists(fn.name))
				return;
			if (!isMatchingSource(fn.span, state))
				return;
			if (position != null && (position < fn.span.start || position > fn.span.end))
				return;
			seenFunctions.set(fn.name, true);
			collectFunctionOccurrences(service, state, activeModel, ast, tokens, fn, aliasHints, result);
		}
		var snapshotRev = LanguageService.snapshotRevision(state);
		for (name => unit in state.units.all) {
			if (token != null)
				token.check();
			var fn = service.readsSession && state.semanticModel == null ? service.typedBody(state, name) : unit.typed;
			if (fn != null && (unit.typedAt == snapshotRev || fn.span.file == state.source
				|| fn.span.file.text == state.source.text))
				visitFn(fn);
		}
		// Field initializers from the last typed program (e.g. `var x = getFoo().bar;`).
		var typedProgram = service.compiler.semanticWorkspace.typedProgram();
		if (typedProgram != null && ast != null && ast.classes.length > 0) {
			var byName = cache == null ? null : cache.typedClassesByName;
			if (cache != null && byName == null) {
				byName = [];
				for (decl in typedProgram.classes)
					byName.set(decl.name, decl);
				cache.typedClassesByName = byName;
			}
			var moduleClasses:Array<compiler.types.TypedAst.TypedClass> = [];
			if (byName != null) {
				for (decl in ast.classes) {
					var canonical = ModuleCanonicalizer.typePath(state.name, ast.packageName, decl.name,
						decl.visibility),
						found = byName.get(canonical);
					if (found != null)
						moduleClasses.push(found);
				}
			} else {
				var owned:Map<String, Bool> = [];
				for (decl in ast.classes)
					owned.set(ModuleCanonicalizer.typePath(state.name, ast.packageName, decl.name, decl.visibility),
						true);
				for (decl in typedProgram.classes)
					if (owned.exists(decl.name))
						moduleClasses.push(decl);
			}
			for (decl in moduleClasses) {
				for (field in decl.fields) {
					var initBody = field.initializer;
					if (initBody == null)
						continue;
					var rootExpr = TypedBody.initializerExpr(initBody),
						rootSpan = initBody.decodeExprSpan(rootExpr);
					if (!isMatchingSource(rootSpan, state))
						continue;
					if (position != null && (position < rootSpan.start || position > rootSpan.end))
						continue;
					var synthetic:TypedFunction = {
						name: decl.name + "." + field.name,
						role: UserFunction,
						owner: decl.name,
						isStatic: field.isStatic,
						isConstructor: false,
						arguments: [],
						result: initBody.types[initBody.exprTypeAt(rootExpr)],
						cells: [],
						cellCaptures: [],
						span: rootSpan
					};
					var locals:Map<String, LocalEntry> = [];
					walkExpression(service, state, model, ast, tokens, synthetic, initBody, rootExpr, locals,
						aliasHints, result);
				}
			}
		}
		return result;
	}

	static inline function isMatchingSource(span:SourceSpan, state:ModuleState):Bool
		return span.file == state.source
			|| (span.file.path == state.source.path && span.file.text == state.source.text);

	static function collectFunctionOccurrences(service:LanguageService, state:ModuleState, model:SemanticModel,
			ast:Null<AstProgram>, tokens:TokenTable, fn:TypedFunction, aliasHints:Map<String, SemanticSymbolId>,
			out:Array<TypedOccurrence>):Void {
		var locals:Map<String, LocalEntry> = [];
		function registerLocal(identity:String, within:SourceSpan, type:Null<CompilerType>,
				afterOpenParen:Bool):Void {
			if (identity == "this" || locals.exists(identity))
				return;
			var shortName = stripLocalPrefix(identity),
				existingId = new SemanticSymbolId(state.name, "local:" + fn.name + ":" + identity),
				existing = model.index.symbol(existingId),
				declSpan:Null<SourceSpan> = existing != null ? existing.declaration : null;
			if (declSpan == null) {
				var tok = afterOpenParen
					? declarationTokenAfterParen(tokens, within, shortName)
					: declarationTokenInSpan(tokens, within, shortName);
				if (tok != null)
					declSpan = tok;
			}
			if (declSpan == null)
				return;
			var entry:LocalEntry = {
				identity: identity,
				name: shortName,
				declaration: declSpan,
				type: type,
				existingId: existing != null ? existingId : null
			};
			locals.set(identity, entry);
			out.push({
				span: declSpan,
				target: existing != null ? SymbolTarget(existingId) : LocalTarget(state, fn.name, identity, shortName,
					declSpan, type),
				isAliasUse: false,
				isWrite: true,
				exprType: type
			});
		}
		for (argument in fn.arguments)
			registerLocal(argument.local.text, fn.span, argument.type, false);
		TypedAstTools.withBody(fn, body -> {
			collectBodyLocals(body, body.rootStart, body.rootCount, registerLocal);
			walkStatements(service, state, model, ast, tokens, fn, body, body.rootStart, body.rootCount, locals,
				aliasHints, out);
		});
	}

	static function collectBodyLocals(body:TypedBody, start:Int, count:Int,
			register:(String, SourceSpan, Null<CompilerType>, Bool) -> Void):Void {
		for (i in 0...count) {
			var id:TypedStmtId = body.poolAt(start + i);
			switch body.stmtKindAt(id) {
				case SDeclare:
					register(body.locals[body.stmtArg0At(id)].text, body.decodeStmtSpan(id),
						body.types[body.stmtArg1At(id)], false);
				case SVar:
					var valId:TypedExprId = body.stmtArg1At(id);
					register(body.locals[body.stmtArg0At(id)].text, body.decodeStmtSpan(id),
						body.types[body.exprTypeAt(valId)], false);
					collectExprLocals(body, valId, register);
				case SExpression | SReturn | SThrow:
					collectExprLocals(body, body.stmtArg0At(id), register);
				case SAssign | SCapturedAssign:
					collectExprLocals(body, body.stmtArg1At(id), register);
				case SFieldAssign | SStaticFieldAssign:
					collectExprLocals(body, body.stmtArg2At(id), register);
				case SIndexAssign | SMapAssign:
					collectExprLocals(body, body.stmtArg0At(id), register);
					collectExprLocals(body, body.stmtArg1At(id), register);
					collectExprLocals(body, body.stmtArg2At(id), register);
				case SIf:
					collectExprLocals(body, body.stmtArg0At(id), register);
					var meta = body.stmtArg1At(id);
					collectBodyLocals(body, body.poolAt(meta), body.poolAt(meta + 1), register);
					collectBodyLocals(body, body.poolAt(meta + 2), body.poolAt(meta + 3), register);
				case SWhile | SDoWhile:
					collectExprLocals(body, body.stmtArg0At(id), register);
					collectBodyLocals(body, body.stmtArg1At(id), body.stmtArg2At(id), register);
				case SForIn:
					var span = body.decodeStmtSpan(id),
						iterId:TypedExprId = body.stmtArg0At(id),
						iterableType = Monomorphs.follow(body.types[body.exprTypeAt(iterId)]),
						meta = body.stmtArg1At(id),
						kId = body.poolAt(meta),
						vId = body.poolAt(meta + 1);
					collectExprLocals(body, iterId, register);
					if (kId >= 0) {
						var keyType:Null<CompilerType> = switch iterableType {
							case TArray(element), TIterator(element), TMap(element, _): element;
							default: null;
						};
						register(body.locals[kId].text, span, keyType, true);
					}
					if (vId >= 0) {
						var valueType:Null<CompilerType> = switch iterableType {
							case TMap(_, value): value;
							default: null;
						};
						register(body.locals[vId].text, span, valueType, true);
					}
					collectBodyLocals(body, body.poolAt(meta + 2), body.poolAt(meta + 3), register);
				case STry:
					collectBodyLocals(body, body.stmtArg0At(id), body.stmtArg1At(id), register);
					var meta = body.stmtArg2At(id),
						cStart = body.poolAt(meta),
						cCount = body.poolAt(meta + 1),
						coldData = body.cold,
						catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (j in 0...cCount) {
							var caught = catchTable[cStart + j],
								caughtSpan = new SourceSpan(body.files[caught.spanFile], caught.spanStart,
									caught.spanEnd);
							register(body.locals[caught.local].text, caughtSpan, body.types[caught.type], true);
							collectBodyLocals(body, caught.stmtsStart, caught.stmtsCount, register);
						}
				case SDefer:
					collectBodyLocals(body, body.stmtArg0At(id), body.stmtArg1At(id), register);
				case SSwitch:
					collectExprLocals(body, body.stmtArg0At(id), register);
					var meta = body.stmtArg1At(id),
						cStart = body.poolAt(meta),
						cCount = body.poolAt(meta + 1),
						coldData = body.cold,
						caseTable = coldData == null ? null : coldData.switchCases,
						armTable = coldData == null ? null : coldData.switchArms;
					if (caseTable != null && armTable != null)
						for (j in 0...cCount) {
							var item = caseTable[cStart + j],
								first = armTable[item.armsStart],
								firstSpan = new SourceSpan(body.files[first.spanFile], first.spanStart, first.spanEnd);
							for (binding in first.bindings)
								register(binding.local.text, firstSpan, binding.type, true);
							collectBodyLocals(body, item.stmtsStart, item.stmtsCount, register);
						}
					collectBodyLocals(body, body.poolAt(meta + 2), body.poolAt(meta + 3), register);
				default:
			}
		}
	}

	static function collectExprLocals(body:TypedBody, id:TypedExprId,
			register:(String, SourceSpan, Null<CompilerType>, Bool) -> Void):Void {
		if (id == TypedExprId.NONE)
			return;
		switch body.exprKindAt(id) {
			case KBlockExpression:
				collectBodyLocals(body, body.exprArg0At(id), body.exprArg1At(id), register);
				collectExprLocals(body, body.exprAuxAt(id), register);
			case KArrayComprehension:
				var span = body.decodeExprSpan(id),
					iterId:TypedExprId = body.exprArg0At(id),
					iterableType = Monomorphs.follow(body.types[body.exprTypeAt(iterId)]),
					meta = body.exprAuxAt(id),
					kId = body.poolAt(meta),
					vId = body.poolAt(meta + 1),
					condId:TypedExprId = body.poolAt(meta + 2);
				collectExprLocals(body, iterId, register);
				if (kId >= 0) {
					var keyType:Null<CompilerType> = switch iterableType {
						case TArray(element), TIterator(element), TMap(element, _): element;
						case TRange: TInt;
						default: null;
					};
					register(body.locals[kId].text, span, keyType, true);
				}
				if (vId >= 0) {
					var valueType:Null<CompilerType> = switch iterableType {
						case TMap(_, value): value;
						default: null;
					};
					register(body.locals[vId].text, span, valueType, true);
				}
				if (condId != TypedExprId.NONE)
					collectExprLocals(body, condId, register);
				collectExprLocals(body, body.exprArg1At(id), register);
			case KMapComprehension:
				var span = body.decodeExprSpan(id),
					iterId:TypedExprId = body.exprArg0At(id),
					iterableType = Monomorphs.follow(body.types[body.exprTypeAt(iterId)]),
					meta = body.exprAuxAt(id),
					kId = body.poolAt(meta),
					vId = body.poolAt(meta + 1),
					condId:TypedExprId = body.poolAt(meta + 2),
					valId:TypedExprId = body.poolAt(meta + 3);
				collectExprLocals(body, iterId, register);
				if (kId >= 0) {
					var keyType:Null<CompilerType> = switch iterableType {
						case TArray(element), TIterator(element), TMap(element, _): element;
						case TRange: TInt;
						default: null;
					};
					register(body.locals[kId].text, span, keyType, true);
				}
				if (vId >= 0) {
					var valueType:Null<CompilerType> = switch iterableType {
						case TMap(_, value): value;
						default: null;
					};
					register(body.locals[vId].text, span, valueType, true);
				}
				if (condId != TypedExprId.NONE)
					collectExprLocals(body, condId, register);
				collectExprLocals(body, body.exprArg1At(id), register);
				collectExprLocals(body, valId, register);
			case KSwitchExpression:
				collectExprLocals(body, body.exprArg0At(id), register);
				var meta = body.exprAuxAt(id),
					coldData = body.cold,
					caseTable = coldData == null ? null : coldData.switchExprCases,
					armTable = coldData == null ? null : coldData.switchArms;
				if (meta >= 0 && caseTable != null && armTable != null) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					for (i in 0...cCount) {
						var item = caseTable[cStart + i],
							first = armTable[item.armsStart],
							firstSpan = new SourceSpan(body.files[first.spanFile], first.spanStart, first.spanEnd);
						for (binding in first.bindings)
							register(binding.local.text, firstSpan, binding.type, true);
						collectExprLocals(body, item.resultExpr, register);
					}
				}
				var fallback = body.exprArg1At(id);
				if (fallback != TypedExprId.NONE)
					collectExprLocals(body, fallback, register);
			case KConditional:
				collectExprLocals(body, body.exprArg0At(id), register);
				collectExprLocals(body, body.exprArg1At(id), register);
				collectExprLocals(body, body.exprAuxAt(id), register);
			case KField | KPostfixField | KMethodRef | KEnumDynamicBox | KEnumDynamicView | KCopy | KNullableWrap
				| KIntToFloat | KIntToInt64 | KFloatToInt | KToDynamic | KNegate | KNot | KThrowExpression
				| KNoReturn | KCast | KAbiCast | KToInterface | KParameterConversion | KArrayLength | KStringLength
				| KEnumIndex | KEnumField | KTypeTest | KStringFromCharCode | KArrayPop:
				collectExprLocals(body, body.exprArg0At(id), register);
			case KNewArray:
				collectExprLocals(body, body.exprArg1At(id), register);
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KEqual | KAnd | KOr | KIndex | KPostfixIndex | KMapGet
				| KStringIndexOf | KStringCharAt | KStringCharCodeAt | KArrayPush | KArrayUnshift | KRange | KArraySort:
				collectExprLocals(body, body.exprArg0At(id), register);
				collectExprLocals(body, body.exprArg1At(id), register);
			case KStringSubstring:
				collectExprLocals(body, body.exprArg0At(id), register);
				collectExprLocals(body, body.exprArg1At(id), register);
				var endId:TypedExprId = body.exprAuxAt(id);
				if (endId != TypedExprId.NONE)
					collectExprLocals(body, endId, register);
			case KMethodCall | KCollectionCall:
				collectExprLocals(body, body.exprArg0At(id), register);
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var aStart = body.poolAt(meta), aCount = body.poolAt(meta + 1);
					for (i in 0...aCount)
						collectExprLocals(body, body.poolAt(aStart + i), register);
				}
			case KCall | KCNativeCall | KSuperCall | KParameterOperation:
				var aStart = body.exprArg1At(id), aCount = body.exprAuxAt(id);
				for (i in 0...aCount)
					collectExprLocals(body, body.poolAt(aStart + i), register);
			case KClosureCall:
				collectExprLocals(body, body.exprArg0At(id), register);
				var aStart = body.exprArg1At(id), aCount = body.exprAuxAt(id);
				for (i in 0...aCount)
					collectExprLocals(body, body.poolAt(aStart + i), register);
			case KNew | KEnumConstruct:
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var aStart = body.poolAt(meta), aCount = body.poolAt(meta + 1);
					for (i in 0...aCount)
						collectExprLocals(body, body.poolAt(aStart + i), register);
				}
			case KArrayLiteral | KTuple:
				var aStart = body.exprArg0At(id), aCount = body.exprArg1At(id);
				for (i in 0...aCount)
					collectExprLocals(body, body.poolAt(aStart + i), register);
			case KMapLiteral:
				var aStart = body.exprArg0At(id), aCount = body.exprArg1At(id);
				for (i in 0...aCount) {
					collectExprLocals(body, body.poolAt(aStart + i * 2), register);
					collectExprLocals(body, body.poolAt(aStart + i * 2 + 1), register);
				}
			case KObjectLiteral:
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var aStart = body.poolAt(meta), aCount = body.poolAt(meta + 1);
					for (i in 0...aCount)
						collectExprLocals(body, body.poolAt(aStart + i * 2 + 1), register);
				}
			default:
		}
	}

	static function walkStatements(service:LanguageService, state:ModuleState, model:SemanticModel,
			ast:Null<AstProgram>, tokens:TokenTable, fn:TypedFunction, body:TypedBody, start:Int, count:Int,
			locals:Map<String, LocalEntry>, aliasHints:Map<String, SemanticSymbolId>,
			out:Array<TypedOccurrence>):Void {
		for (i in 0...count) {
			var id:TypedStmtId = body.poolAt(start + i),
				stmtSpan = body.decodeStmtSpan(id);
			switch body.stmtKindAt(id) {
				case SVar:
					walkExpression(service, state, model, ast, tokens, fn, body, body.stmtArg1At(id), locals,
						aliasHints, out);
				case SReturn | SThrow | SExpression:
					walkExpression(service, state, model, ast, tokens, fn, body, body.stmtArg0At(id), locals,
						aliasHints, out);
				case SAssign:
					emitLocalOccurrence(state, fn, locals, body.locals[body.stmtArg0At(id)].text, stmtSpan, tokens,
						true, out);
					walkExpression(service, state, model, ast, tokens, fn, body, body.stmtArg1At(id), locals,
						aliasHints, out);
				case SCapturedAssign:
					walkExpression(service, state, model, ast, tokens, fn, body, body.stmtArg1At(id), locals,
						aliasHints, out);
				case SIncrement:
					emitLocalOccurrence(state, fn, locals, body.locals[body.stmtArg0At(id)].text, stmtSpan, tokens,
						true, out);
				case SFieldAssign:
					var objId:TypedExprId = body.stmtArg0At(id),
						fieldName = body.strings[body.stmtArg1At(id)],
						valId:TypedExprId = body.stmtArg2At(id),
						objType = body.types[body.exprTypeAt(objId)],
						valType = body.types[body.exprTypeAt(valId)],
						objSpan = body.decodeExprSpan(objId),
						valSpan = body.decodeExprSpan(valId),
						memberSpan = memberTokenForAssign(tokens, objSpan, stmtSpan, valSpan, fieldName);
					if (memberSpan != null && isMatchingSource(memberSpan, state)) {
						var aliasId = inferAnonymousAlias(service, state, ast, tokens, fn, body, objId, objType,
							aliasHints);
						var target = resolveMemberTarget(service, state, objType, fieldName, aliasId);
						if (target != null)
							out.push({
								span: memberSpan,
								target: target,
								isAliasUse: false,
								isWrite: true,
								exprType: valType
							});
					}
					walkExpression(service, state, model, ast, tokens, fn, body, objId, locals, aliasHints, out);
					walkExpression(service, state, model, ast, tokens, fn, body, valId, locals, aliasHints, out);
				case SStaticFieldAssign:
					var owner = normalizeTypeName(body.strings[body.stmtArg0At(id)]),
						fieldName = body.strings[body.stmtArg1At(id)],
						valId:TypedExprId = body.stmtArg2At(id),
						valType = body.types[body.exprTypeAt(valId)],
						valSpan = body.decodeExprSpan(valId),
						fieldSpan = staticMemberTokenInSpan(tokens, stmtSpan, valSpan.start, fieldName);
					if (fieldSpan != null && isMatchingSource(fieldSpan, state)) {
						var sym = resolveQualifiedMember(service, owner, fieldName);
						if (sym != null)
							out.push({
								span: fieldSpan,
								target: SymbolTarget(sym),
								isAliasUse: false,
								isWrite: true,
								exprType: valType
							});
						emitQualifierBeforeMember(service, state, tokens, fieldSpan, owner, out);
					}
					walkExpression(service, state, model, ast, tokens, fn, body, valId, locals, aliasHints, out);
				case SIndexAssign | SMapAssign:
					walkExpression(service, state, model, ast, tokens, fn, body, body.stmtArg0At(id), locals,
						aliasHints, out);
					walkExpression(service, state, model, ast, tokens, fn, body, body.stmtArg1At(id), locals,
						aliasHints, out);
					walkExpression(service, state, model, ast, tokens, fn, body, body.stmtArg2At(id), locals,
						aliasHints, out);
				case SIf:
					walkExpression(service, state, model, ast, tokens, fn, body, body.stmtArg0At(id), locals,
						aliasHints, out);
					var meta = body.stmtArg1At(id);
					walkStatements(service, state, model, ast, tokens, fn, body, body.poolAt(meta),
						body.poolAt(meta + 1), locals, aliasHints, out);
					walkStatements(service, state, model, ast, tokens, fn, body, body.poolAt(meta + 2),
						body.poolAt(meta + 3), locals, aliasHints, out);
				case SWhile:
					walkExpression(service, state, model, ast, tokens, fn, body, body.stmtArg0At(id), locals,
						aliasHints, out);
					walkStatements(service, state, model, ast, tokens, fn, body, body.stmtArg1At(id),
						body.stmtArg2At(id), locals, aliasHints, out);
				case SDoWhile:
					walkStatements(service, state, model, ast, tokens, fn, body, body.stmtArg1At(id),
						body.stmtArg2At(id), locals, aliasHints, out);
					walkExpression(service, state, model, ast, tokens, fn, body, body.stmtArg0At(id), locals,
						aliasHints, out);
				case SForIn:
					walkExpression(service, state, model, ast, tokens, fn, body, body.stmtArg0At(id), locals,
						aliasHints, out);
					var meta = body.stmtArg1At(id);
					walkStatements(service, state, model, ast, tokens, fn, body, body.poolAt(meta + 2),
						body.poolAt(meta + 3), locals, aliasHints, out);
				case STry:
					walkStatements(service, state, model, ast, tokens, fn, body, body.stmtArg0At(id),
						body.stmtArg1At(id), locals, aliasHints, out);
					var meta = body.stmtArg2At(id),
						cStart = body.poolAt(meta),
						cCount = body.poolAt(meta + 1),
						coldData = body.cold,
						catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (j in 0...cCount) {
							var caught = catchTable[cStart + j];
							walkStatements(service, state, model, ast, tokens, fn, body, caught.stmtsStart,
								caught.stmtsCount, locals, aliasHints, out);
						}
				case SDefer:
					walkStatements(service, state, model, ast, tokens, fn, body, body.stmtArg0At(id),
						body.stmtArg1At(id), locals, aliasHints, out);
				case SSwitch:
					walkExpression(service, state, model, ast, tokens, fn, body, body.stmtArg0At(id), locals,
						aliasHints, out);
					var meta = body.stmtArg1At(id),
						cStart = body.poolAt(meta),
						cCount = body.poolAt(meta + 1),
						coldData = body.cold,
						caseTable = coldData == null ? null : coldData.switchCases,
						armTable = coldData == null ? null : coldData.switchArms;
					if (caseTable != null)
						for (j in 0...cCount) {
							var item = caseTable[cStart + j];
							if (armTable != null)
								for (k in 0...item.armsCount) {
									var arm = armTable[item.armsStart + k];
									walkExpression(service, state, model, ast, tokens, fn, body, arm.valueExpr, locals,
										aliasHints, out);
									if (arm.guardExpr != TypedExprId.NONE)
										walkExpression(service, state, model, ast, tokens, fn, body, arm.guardExpr,
											locals, aliasHints, out);
									if (arm.enumName >= 0 && arm.constructorIndex >= 0) {
										var enumName = body.strings[arm.enumName],
											armSpan = new SourceSpan(body.files[arm.spanFile], arm.spanStart,
												arm.spanEnd);
										emitEnumCaseOccurrence(service, state, tokens, enumName, arm.constructorIndex,
											armSpan, out);
									}
								}
							walkStatements(service, state, model, ast, tokens, fn, body, item.stmtsStart,
								item.stmtsCount, locals, aliasHints, out);
						}
					walkStatements(service, state, model, ast, tokens, fn, body, body.poolAt(meta + 2),
						body.poolAt(meta + 3), locals, aliasHints, out);
				default:
			}
		}
	}

	static function walkExpression(service:LanguageService, state:ModuleState, model:SemanticModel,
			ast:Null<AstProgram>, tokens:TokenTable, fn:TypedFunction, body:TypedBody, id:TypedExprId,
			locals:Map<String, LocalEntry>, aliasHints:Map<String, SemanticSymbolId>,
			out:Array<TypedOccurrence>):Void {
		if (id == TypedExprId.NONE)
			return;
		var span = body.decodeExprSpan(id),
			exprType = body.types[body.exprTypeAt(id)],
			inThisFile = isMatchingSource(span, state);
		var extraIdx = body.exprExtraAt(id);
		if (inThisFile && extraIdx >= 0) {
			var coldData = body.cold;
			if (coldData != null && coldData.extras != null) {
				var semRef = coldData.extras[extraIdx].semanticReference;
				if (semRef >= 0) {
					var refName = normalizeCallableName(body.strings[semRef]),
						sym = resolveCanonicalSymbol(service, refName, false),
						shortName = QualifiedName.last(refName),
						tokSpan = rightmostTokenInSpan(tokens, span, shortName);
					if (sym != null && tokSpan != null) {
						out.push({
							span: tokSpan,
							target: SymbolTarget(sym),
							isAliasUse: false,
							isWrite: false,
							exprType: exprType
						});
						var split = refName.splitOnceLast(".");
						if (split != null && !split.before.isEmpty())
							emitQualifierBeforeMember(service, state, tokens, tokSpan, split.before, out);
					}
				}
			}
		}
		switch body.exprKindAt(id) {
			case KLocal:
				if (inThisFile)
					emitLocalOccurrence(state, fn, locals, body.locals[body.exprArg0At(id)].text, span, tokens, false,
						out);
			case KPostfixLocal:
				if (inThisFile)
					emitLocalOccurrence(state, fn, locals, body.locals[body.exprArg0At(id)].text, span, tokens, true,
						out);
			case KField | KPostfixField:
				var objId:TypedExprId = body.exprArg0At(id),
					fieldName = body.strings[body.exprArg1At(id)],
					objType = body.types[body.exprTypeAt(objId)],
					objSpan = body.decodeExprSpan(objId),
					isWrite = body.exprKindAt(id) == KPostfixField;
				if (inThisFile) {
					var memberSpan = memberTokenAfterReceiver(tokens, objSpan, span, fieldName);
					if (memberSpan == null && objSpan.start == span.start && objSpan.end == span.end)
						memberSpan = rightmostTokenInSpan(tokens, span, fieldName);
					if (memberSpan != null) {
						var aliasId = inferAnonymousAlias(service, state, ast, tokens, fn, body, objId, objType,
							aliasHints);
						var target = resolveMemberTarget(service, state, objType, fieldName, aliasId);
						if (target != null)
							out.push({
								span: memberSpan,
								target: target,
								isAliasUse: false,
								isWrite: isWrite,
								exprType: exprType
							});
					}
				}
				walkExpression(service, state, model, ast, tokens, fn, body, objId, locals, aliasHints, out);
			case KMethodCall:
				var objId:TypedExprId = body.exprArg0At(id),
					rawMethod = body.strings[body.exprArg1At(id)],
					origin = normalizeCallableName(rawMethod),
					objType = body.types[body.exprTypeAt(objId)],
					objSpan = body.decodeExprSpan(objId);
				if (inThisFile)
					emitMethodCallOccurrence(service, state, tokens, objType, objSpan, span, origin, exprType, out);
				walkExpression(service, state, model, ast, tokens, fn, body, objId, locals, aliasHints, out);
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var aStart = body.poolAt(meta), aCount = body.poolAt(meta + 1);
					for (i in 0...aCount)
						walkExpression(service, state, model, ast, tokens, fn, body, body.poolAt(aStart + i), locals,
							aliasHints, out);
				}
			case KCall | KCNativeCall:
				var rawCallee = body.strings[body.exprArg0At(id)],
					aStart = body.exprArg1At(id),
					aCount = body.exprAuxAt(id);
				if (inThisFile)
					emitCallOccurrence(service, state, ast, tokens, body, rawCallee, aStart, aCount, span, exprType,
						out);
				for (i in 0...aCount)
					walkExpression(service, state, model, ast, tokens, fn, body, body.poolAt(aStart + i), locals,
						aliasHints, out);
			case KSuperCall:
				var baseName = normalizeTypeName(body.strings[body.exprArg0At(id)]),
					aStart = body.exprArg1At(id),
					aCount = body.exprAuxAt(id);
				if (inThisFile) {
					var superTok = identifierTokenAtStart(tokens, span, "super");
					if (superTok != null) {
						var sym = resolveCanonicalSymbol(service, baseName + ".new", false)
							?? resolveCanonicalSymbol(service, baseName, true);
						if (sym != null)
							out.push({
								span: superTok,
								target: SymbolTarget(sym),
								isAliasUse: false,
								isWrite: false,
								exprType: exprType
							});
					}
				}
				for (i in 0...aCount)
					walkExpression(service, state, model, ast, tokens, fn, body, body.poolAt(aStart + i), locals,
						aliasHints, out);
			case KStaticField | KPostfixStaticField:
				var owner = normalizeTypeName(body.strings[body.exprArg0At(id)]),
					fieldName = body.strings[body.exprArg1At(id)],
					isWrite = body.exprKindAt(id) == KPostfixStaticField;
				if (inThisFile) {
					var fieldSpan = rightmostTokenInSpan(tokens, span, fieldName);
					if (fieldSpan != null) {
						var sym = resolveQualifiedMember(service, owner, fieldName);
						if (sym != null)
							out.push({
								span: fieldSpan,
								target: SymbolTarget(sym),
								isAliasUse: false,
								isWrite: isWrite,
								exprType: exprType
							});
						emitQualifierBeforeMember(service, state, tokens, fieldSpan, owner, out);
					}
				}
			case KNew:
				var className = normalizeTypeName(body.strings[body.exprArg0At(id)]),
					meta = body.exprAuxAt(id);
				if (inThisFile) {
					var newTok = newTypeTokenInSpan(tokens, span);
					if (newTok != null) {
						var sym = resolveCanonicalSymbol(service, className, true),
							shortName = QualifiedName.last(className),
							written = state.source.slice(newTok.start, newTok.end);
						if (sym != null)
							out.push({
								span: newTok,
								target: SymbolTarget(sym),
								isAliasUse: written != shortName,
								isWrite: false,
								exprType: exprType
							});
					}
				}
				if (meta >= 0) {
					var aStart = body.poolAt(meta), aCount = body.poolAt(meta + 1);
					for (i in 0...aCount)
						walkExpression(service, state, model, ast, tokens, fn, body, body.poolAt(aStart + i), locals,
							aliasHints, out);
				}
			case KEnumLiteral:
				if (inThisFile)
					emitEnumCaseOccurrence(service, state, tokens, body.strings[body.exprArg0At(id)],
						body.exprArg1At(id), span, out, exprType);
			case KEnumConstruct:
				if (inThisFile)
					emitEnumCaseOccurrence(service, state, tokens, body.strings[body.exprArg0At(id)],
						body.exprArg1At(id), span, out, exprType);
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var aStart = body.poolAt(meta), aCount = body.poolAt(meta + 1);
					for (i in 0...aCount)
						walkExpression(service, state, model, ast, tokens, fn, body, body.poolAt(aStart + i), locals,
							aliasHints, out);
				}
			case KMethodRef:
				var objId:TypedExprId = body.exprArg0At(id),
					origin = normalizeCallableName(body.strings[body.exprArg1At(id)]),
					objType = body.types[body.exprTypeAt(objId)],
					objSpan = body.decodeExprSpan(objId),
					shortName = QualifiedName.last(origin);
				if (inThisFile) {
					var tokSpan = memberTokenAfterReceiver(tokens, objSpan, span, shortName);
					if (tokSpan == null)
						tokSpan = rightmostTokenInSpan(tokens, span, shortName);
					var sym = resolveCanonicalSymbol(service, origin, false)
						?? resolveMemberSymbolOnly(service, objType, shortName);
					if (tokSpan != null && sym != null)
						out.push({
							span: tokSpan,
							target: SymbolTarget(sym),
							isAliasUse: false,
							isWrite: false,
							exprType: exprType
						});
				}
				walkExpression(service, state, model, ast, tokens, fn, body, objId, locals, aliasHints, out);
			case KFunctionRef:
				var origin = normalizeCallableName(body.strings[body.exprArg0At(id)]),
					shortName = QualifiedName.last(origin);
				if (inThisFile) {
					var tokSpan = rightmostTokenInSpan(tokens, span, shortName),
						isAlias = false;
					if (tokSpan == null) {
						tokSpan = singleIdentifierInSpan(tokens, span);
						isAlias = tokSpan != null;
					}
					var sym = resolveCanonicalSymbol(service, origin, false);
					if (tokSpan != null && sym != null) {
						out.push({
							span: tokSpan,
							target: SymbolTarget(sym),
							isAliasUse: isAlias,
							isWrite: false,
							exprType: exprType
						});
						var split = origin.splitOnceLast(".");
						if (split != null && !split.before.isEmpty() && !isAlias)
							emitQualifierBeforeMember(service, state, tokens, tokSpan, split.before, out);
					}
				}
			case KClassRef:
				var className = normalizeTypeName(body.strings[body.exprArg0At(id)]),
					shortName = QualifiedName.last(className);
				if (inThisFile) {
					var tokSpan = rightmostTokenInSpan(tokens, span, shortName),
						isAlias = false;
					if (tokSpan == null) {
						tokSpan = singleIdentifierInSpan(tokens, span);
						isAlias = tokSpan != null;
					}
					var sym = resolveCanonicalSymbol(service, className, true);
					if (tokSpan != null && sym != null)
						out.push({
							span: tokSpan,
							target: SymbolTarget(sym),
							isAliasUse: isAlias,
							isWrite: false,
							exprType: exprType
						});
				}
			case KTypeTest:
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprArg0At(id), locals, aliasHints,
					out);
				if (inThisFile) {
					var tested = typeDeclaration(service, body.types[body.exprArg1At(id)]);
					if (tested != null) {
						var shortName = QualifiedName.last(tested),
							tokSpan = rightmostTokenInSpan(tokens, span, shortName),
							sym = resolveCanonicalSymbol(service, tested, true);
						if (tokSpan != null && sym != null)
							out.push({
								span: tokSpan,
								target: SymbolTarget(sym),
								isAliasUse: false,
								isWrite: false,
								exprType: body.types[body.exprArg1At(id)]
							});
					}
				}
			case KObjectLiteral:
				var meta = body.exprAuxAt(id),
					followedType = Monomorphs.follow(exprType),
					literalAliasId = resolveAnonymousAliasForType(service, state, followedType);
				if (meta >= 0) {
					var fStart = body.poolAt(meta), fCount = body.poolAt(meta + 1);
					for (i in 0...fCount) {
						var fieldName = body.strings[body.poolAt(fStart + i * 2)],
							valId:TypedExprId = body.poolAt(fStart + i * 2 + 1),
							valSpan = body.decodeExprSpan(valId),
							valType = body.types[body.exprTypeAt(valId)];
						if (inThisFile) {
							var keySpan = objectLiteralKeyToken(tokens, span, valSpan.start, fieldName);
							if (keySpan != null) {
								var target = resolveMemberTarget(service, state, followedType, fieldName,
									literalAliasId);
								if (target != null)
									out.push({
										span: keySpan,
										target: target,
										isAliasUse: false,
										isWrite: true,
										exprType: valType
									});
							}
						}
						walkExpression(service, state, model, ast, tokens, fn, body, valId, locals, aliasHints, out);
					}
				}
			case KParameterOperation:
				var aStart = body.exprArg1At(id), aCount = body.exprAuxAt(id);
				for (i in 0...aCount)
					walkExpression(service, state, model, ast, tokens, fn, body, body.poolAt(aStart + i), locals,
						aliasHints, out);
			case KCollectionCall:
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprArg0At(id), locals, aliasHints,
					out);
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var aStart = body.poolAt(meta), aCount = body.poolAt(meta + 1);
					for (i in 0...aCount)
						walkExpression(service, state, model, ast, tokens, fn, body, body.poolAt(aStart + i), locals,
							aliasHints, out);
				}
			case KClosureCall:
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprArg0At(id), locals, aliasHints,
					out);
				var aStart = body.exprArg1At(id), aCount = body.exprAuxAt(id);
				for (i in 0...aCount)
					walkExpression(service, state, model, ast, tokens, fn, body, body.poolAt(aStart + i), locals,
						aliasHints, out);
			case KSwitchExpression:
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprArg0At(id), locals, aliasHints,
					out);
				var meta = body.exprAuxAt(id),
					coldData = body.cold,
					caseTable = coldData == null ? null : coldData.switchExprCases,
					armTable = coldData == null ? null : coldData.switchArms;
				if (meta >= 0 && caseTable != null) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					for (i in 0...cCount) {
						var item = caseTable[cStart + i];
						if (armTable != null) {
							for (j in 0...item.armsCount) {
								var arm = armTable[item.armsStart + j];
								if (arm.enumName >= 0 && arm.constructorIndex >= 0)
									emitEnumCaseOccurrence(service, state, tokens, body.strings[arm.enumName],
										arm.constructorIndex, body.decodeExprSpan(arm.valueExpr), out);
								walkExpression(service, state, model, ast, tokens, fn, body, arm.valueExpr, locals,
									aliasHints, out);
							}
							var guard = armTable[item.armsStart].guardExpr;
							if (guard != TypedExprId.NONE)
								walkExpression(service, state, model, ast, tokens, fn, body, guard, locals, aliasHints,
									out);
						}
						walkExpression(service, state, model, ast, tokens, fn, body, item.resultExpr, locals,
							aliasHints, out);
					}
				}
				var fallback = body.exprArg1At(id);
				if (fallback != TypedExprId.NONE)
					walkExpression(service, state, model, ast, tokens, fn, body, fallback, locals, aliasHints, out);
			case KBlockExpression:
				walkStatements(service, state, model, ast, tokens, fn, body, body.exprArg0At(id), body.exprArg1At(id),
					locals, aliasHints, out);
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprAuxAt(id), locals, aliasHints,
					out);
			case KConditional:
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprArg0At(id), locals, aliasHints,
					out);
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprArg1At(id), locals, aliasHints,
					out);
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprAuxAt(id), locals, aliasHints,
					out);
			case KArrayComprehension:
				var meta = body.exprAuxAt(id),
					condId:TypedExprId = body.poolAt(meta + 2);
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprArg0At(id), locals, aliasHints,
					out);
				if (condId != TypedExprId.NONE)
					walkExpression(service, state, model, ast, tokens, fn, body, condId, locals, aliasHints, out);
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprArg1At(id), locals, aliasHints,
					out);
			case KMapComprehension:
				var meta = body.exprAuxAt(id),
					condId:TypedExprId = body.poolAt(meta + 2),
					valId:TypedExprId = body.poolAt(meta + 3);
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprArg0At(id), locals, aliasHints,
					out);
				if (condId != TypedExprId.NONE)
					walkExpression(service, state, model, ast, tokens, fn, body, condId, locals, aliasHints, out);
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprArg1At(id), locals, aliasHints,
					out);
				walkExpression(service, state, model, ast, tokens, fn, body, valId, locals, aliasHints, out);
			case KArrayLiteral | KTuple:
				var aStart = body.exprArg0At(id), aCount = body.exprArg1At(id);
				for (i in 0...aCount)
					walkExpression(service, state, model, ast, tokens, fn, body, body.poolAt(aStart + i), locals,
						aliasHints, out);
			case KMapLiteral:
				var aStart = body.exprArg0At(id), aCount = body.exprArg1At(id);
				for (i in 0...aCount) {
					walkExpression(service, state, model, ast, tokens, fn, body, body.poolAt(aStart + i * 2), locals,
						aliasHints, out);
					walkExpression(service, state, model, ast, tokens, fn, body, body.poolAt(aStart + i * 2 + 1),
						locals, aliasHints, out);
				}
			case KNewArray:
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprArg1At(id), locals, aliasHints,
					out);
			case KStringSubstring:
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprArg0At(id), locals, aliasHints,
					out);
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprArg1At(id), locals, aliasHints,
					out);
				var endId:TypedExprId = body.exprAuxAt(id);
				if (endId != TypedExprId.NONE)
					walkExpression(service, state, model, ast, tokens, fn, body, endId, locals, aliasHints, out);
			case KAbiCast:
				if (inThisFile)
					emitEnumAbstractLiteralOccurrence(service, state, tokens, exprType, span, out);
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprArg0At(id), locals, aliasHints,
					out);
			case KEnumDynamicBox | KEnumDynamicView | KCopy | KNullableWrap | KIntToFloat | KIntToInt64 | KFloatToInt
				| KToDynamic | KNegate | KNot | KThrowExpression | KNoReturn | KCast | KToInterface
				| KParameterConversion | KArrayLength | KStringLength | KEnumIndex | KEnumField | KStringFromCharCode
				| KArrayPop:
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprArg0At(id), locals, aliasHints,
					out);
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KEqual | KAnd | KOr | KIndex | KPostfixIndex | KMapGet
				| KStringIndexOf | KStringCharAt | KStringCharCodeAt | KArrayPush | KArrayUnshift | KRange
				| KArraySort:
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprArg0At(id), locals, aliasHints,
					out);
				walkExpression(service, state, model, ast, tokens, fn, body, body.exprArg1At(id), locals, aliasHints,
					out);
			case KIntLiteral | KInt64Literal | KFloatLiteral | KStringLiteral | KBoolLiteral:
				if (inThisFile)
					emitEnumAbstractLiteralOccurrence(service, state, tokens, exprType, span, out);
			default:
		}
	}

	static function emitEnumAbstractLiteralOccurrence(service:LanguageService, state:ModuleState, tokens:TokenTable,
			exprType:CompilerType, span:SourceSpan, out:Array<TypedOccurrence>):Void {
		switch Monomorphs.follow(exprType) {
			case TAbstract(declId, _, _):
				var lastRow = tokenIndexAtOrAfter(tokens, span.end) - 1;
				if (lastRow >= 0 && tokens.start(TokenId.ofRow(lastRow)) >= span.start
					&& tokens.end(TokenId.ofRow(lastRow)) <= span.end
					&& tokens.kind(TokenId.ofRow(lastRow)) == Identifier) {
					var valTok = tokens.span(TokenId.ofRow(lastRow)),
						valName = tokens.text(TokenId.ofRow(lastRow)),
						owner = normalizeTypeName(declId.name),
						sym = resolveQualifiedMember(service, owner, valName);
					if (sym != null) {
						out.push({
							span: valTok,
							target: SymbolTarget(sym),
							isAliasUse: false,
							isWrite: false,
							exprType: exprType
						});
						emitQualifierBeforeMember(service, state, tokens, valTok, owner, out);
					}
				}
			default:
		}
	}

	static function emitLocalOccurrence(state:ModuleState, fn:TypedFunction, locals:Map<String, LocalEntry>,
			identity:String, span:SourceSpan, tokens:TokenTable, isWrite:Bool, out:Array<TypedOccurrence>):Void {
		if (identity == "this")
			return;
		var entry = locals.get(identity);
		if (entry == null)
			return;
		var tokSpan = declarationTokenInSpan(tokens, span, entry.name);
		if (tokSpan == null) {
			if (span.end - span.start == entry.name.byteLength()
				&& span.file.utf8LengthAt(span.start, entry.name) == entry.name.byteLength())
				tokSpan = span;
			else
				return;
		}
		var existingId = entry.existingId;
		out.push({
			span: tokSpan,
			target: existingId != null ? SymbolTarget(existingId) : LocalTarget(state, fn.name, entry.identity,
				entry.name, entry.declaration, entry.type),
			isAliasUse: false,
			isWrite: isWrite,
			exprType: entry.type
		});
	}

	static function emitMethodCallOccurrence(service:LanguageService, state:ModuleState, tokens:TokenTable,
			objType:CompilerType, objSpan:SourceSpan, exprSpan:SourceSpan, origin:String, exprType:CompilerType,
			out:Array<TypedOccurrence>):Void {
		var split = origin.splitOnceLast("."),
			memberName = split == null ? origin : split.after,
			ownerName = split == null ? null : split.before;
		// Property getter/setter access (`obj.prop` / `obj.prop = v`) lowers to `KMethodCall(obj, "Owner.get_prop"|"Owner.set_prop")`.
		if (memberName.startsWith("get_") || memberName.startsWith("set_")) {
			var propName = memberName.removePrefix(memberName.startsWith("get_") ? "get_" : "set_"),
				isSet = memberName.startsWith("set_"),
				propTok = memberTokenAfterReceiver(tokens, objSpan, exprSpan, propName);
			if (propTok == null && objSpan.start == exprSpan.start && objSpan.end == exprSpan.end)
				propTok = identifierBeforeAssignOrEnd(tokens, exprSpan, propName);
			if (propTok != null) {
				var propSym = (ownerName == null ? null : resolveQualifiedMember(service, ownerName, propName))
					?? resolveMemberSymbolOnly(service, objType, propName);
				if (propSym != null) {
					out.push({
						span: propTok,
						target: SymbolTarget(propSym),
						isAliasUse: false,
						isWrite: isSet,
						exprType: exprType
					});
					return;
				}
			}
		}
		var callTok = memberTokenAfterReceiver(tokens, objSpan, exprSpan, memberName);
		if (callTok == null)
			callTok = calleeTokenForCall(tokens, exprSpan, memberName);
		if (callTok == null)
			return;
		var sym = resolveCanonicalSymbol(service, origin, false)
			?? resolveMemberSymbolOnly(service, objType, memberName);
		if (sym != null)
			out.push({
				span: callTok,
				target: SymbolTarget(sym),
				isAliasUse: false,
				isWrite: false,
				exprType: exprType
			});
	}

	static function emitCallOccurrence(service:LanguageService, state:ModuleState, ast:Null<AstProgram>,
			tokens:TokenTable, body:TypedBody, rawCallee:String, aStart:Int, aCount:Int, exprSpan:SourceSpan,
			exprType:CompilerType, out:Array<TypedOccurrence>):Void {
		// Erased generic member operations (`$generic-erased:Owner:op:member`) have receiver as `args[0]`.
		if (GeneratedNames.isErasedOperation(rawCallee)) {
			var parts = GeneratedNames.erasedOperationPath(rawCallee).split(":");
			if (parts.length == 3 && aCount >= 1) {
				var owner = parts[0],
					op = parts[1],
					member = parts[2],
					recvId:TypedExprId = body.poolAt(aStart),
					recvSpan = body.decodeExprSpan(recvId),
					recvType = body.types[body.exprTypeAt(recvId)],
					memberTok = memberTokenAfterReceiver(tokens, recvSpan, exprSpan, member);
				if (memberTok != null) {
					var sym = resolveQualifiedMember(service, owner, member)
						?? resolveMemberSymbolOnly(service, recvType, member);
					if (sym != null)
						out.push({
							span: memberTok,
							target: SymbolTarget(sym),
							isAliasUse: false,
							isWrite: op == "set",
							exprType: exprType
						});
				}
			}
			return;
		}
		var origin = normalizeCallableName(rawCallee),
			split = origin.splitOnceLast("."),
			shortName = split == null ? origin : split.after,
			ownerName = split == null ? null : split.before;
		// 1. Static extension (`using Tools; x.extMethod(a)`) or abstract instance method (`m.toKm()`) or abstract property accessor:
		// `args[0]` is the receiver before `.` / `?.`.
		if (aCount >= 1) {
			var arg0Id:TypedExprId = body.poolAt(aStart),
				arg0Span = body.decodeExprSpan(arg0Id);
			if (isMatchingSource(arg0Span, state) && arg0Span.end < exprSpan.end) {
				// Abstract property getter/setter (`m.prop` -> `KCall("Abstract.get_prop", [m])`).
				if (shortName.startsWith("get_") || shortName.startsWith("set_")) {
					var propName = shortName.removePrefix(shortName.startsWith("get_") ? "get_" : "set_"),
						isSet = shortName.startsWith("set_"),
						propTok = memberTokenAfterReceiver(tokens, arg0Span, exprSpan, propName);
					if (propTok != null) {
						var propSym = (ownerName == null ? null : resolveQualifiedMember(service, ownerName, propName))
							?? resolveMemberSymbolOnly(service, body.types[body.exprTypeAt(arg0Id)], propName);
						if (propSym != null) {
							out.push({
								span: propTok,
								target: SymbolTarget(propSym),
								isAliasUse: false,
								isWrite: isSet,
								exprType: exprType
							});
							return;
						}
					}
				}
				var extTok = memberTokenAfterReceiver(tokens, arg0Span, exprSpan, shortName);
				if (extTok != null) {
					var extSym = resolveCanonicalSymbol(service, origin, false);
					if (extSym != null) {
						out.push({
							span: extTok,
							target: SymbolTarget(extSym),
							isAliasUse: false,
							isWrite: false,
							exprType: exprType
						});
						return;
					}
				}
			}
		}
		// 2. Static property getter/setter (`Cls.prop` / `Cls.prop = v` -> `KCall("Cls.get_prop", ...)`).
		if (shortName.startsWith("get_") || shortName.startsWith("set_")) {
			var propName = shortName.removePrefix(shortName.startsWith("get_") ? "get_" : "set_"),
				isSet = shortName.startsWith("set_"),
				propTok = identifierBeforeAssignOrEnd(tokens, exprSpan, propName);
			if (propTok != null && ownerName != null) {
				var propSym = resolveQualifiedMember(service, ownerName, propName);
				if (propSym != null) {
					out.push({
						span: propTok,
						target: SymbolTarget(propSym),
						isAliasUse: false,
						isWrite: isSet,
						exprType: exprType
					});
					emitQualifierBeforeMember(service, state, tokens, propTok, ownerName, out);
					return;
				}
			}
		}
		// 3. Direct, qualified, `super.method(...)`, or aliased call (`foo()`, `Cls.make()`, `Alias.make()`, `aliasFn()`).
		var callTok = calleeTokenForCall(tokens, exprSpan, shortName),
			isAlias = false;
		if (callTok == null) {
			var anyTok = anyCalleeTokenForCall(tokens, exprSpan);
			if (anyTok != null && ast != null) {
				var written = state.source.slice(anyTok.start, anyTok.end);
				for (entry in ast.imports)
					if (entry.alias == written && (entry.path == origin
						|| QualifiedName.last(entry.path) == shortName)) {
						callTok = anyTok;
						isAlias = true;
						break;
					}
			}
		}
		if (callTok == null)
			return;
		var sym = resolveCanonicalSymbol(service, origin, false);
		if (sym != null) {
			out.push({
				span: callTok,
				target: SymbolTarget(sym),
				isAliasUse: isAlias,
				isWrite: false,
				exprType: exprType
			});
			if (ownerName != null && !isAlias)
				emitQualifierBeforeMember(service, state, tokens, callTok, ownerName, out);
		}
	}

	static function emitEnumCaseOccurrence(service:LanguageService, state:ModuleState, tokens:TokenTable,
			enumName:String, caseIndex:Int, span:SourceSpan, out:Array<TypedOccurrence>,
			?exprType:CompilerType):Void {
		if (!isMatchingSource(span, state))
			return;
		var caseSym = resolveEnumCase(service, enumName, caseIndex);
		if (caseSym == null)
			return;
		var resolved = service.compiler.semanticWorkspace.indexedSymbol(caseSym);
		if (resolved == null)
			return;
		var caseName = LanguageService.sourceName(resolved.symbol.name),
			tokSpan = enumCaseTokenInSpan(tokens, span, caseName);
		if (tokSpan == null)
			return;
		out.push({
			span: tokSpan,
			target: SymbolTarget(caseSym),
			isAliasUse: false,
			isWrite: false,
			exprType: exprType
		});
		emitQualifierBeforeMember(service, state, tokens, tokSpan, enumName, out);
	}

	/**
	 * When a member/static/enum-case token is immediately preceded by `Qualifier.` (e.g. `Foo.make()`, `Alias.make()`,
	 * `pkg.Foo.COUNT`, `Kind.One`), binds `Qualifier` to its owner type symbol.
	 */
	static function emitQualifierBeforeMember(service:LanguageService, state:ModuleState, tokens:TokenTable,
			memberSpan:SourceSpan, ownerCanonical:String, out:Array<TypedOccurrence>):Void {
		var row = tokenIndexAtStart(tokens, memberSpan.start);
		if (row < 2)
			return;
		var prevKind = tokens.kind(TokenId.ofRow(row - 1));
		if (prevKind != Dot && prevKind != QuestionDot)
			return;
		var qualRow = row - 2;
		if (tokens.kind(TokenId.ofRow(qualRow)) != Identifier)
			return;
		var qualSpan = tokens.span(TokenId.ofRow(qualRow)),
			qualText = tokens.text(TokenId.ofRow(qualRow)),
			ownerSym = resolveCanonicalSymbol(service, ownerCanonical, true);
		if (ownerSym == null)
			return;
		var ownerShort = QualifiedName.last(ownerCanonical);
		out.push({
			span: qualSpan,
			target: SymbolTarget(ownerSym),
			isAliasUse: qualText != ownerShort,
			isWrite: false,
			exprType: null
		});
	}

	/**
	 * Collects declaration-level occurrences in `state` that `SemanticIndex` misses or leaves ambiguous:
	 * type parameter declarations & references, `typedef` anonymous struct fields, and module-scoped type references
	 * (including `import ... as Alias`, wildcard `import pkg.*;`, package-qualified types, and `using`).
	 */
	static function collectModuleDeclarationOccurrences(service:LanguageService, state:ModuleState,
			position:Null<Int>, token:Null<CancellationToken>):Array<TypedOccurrence> {
		var result:Array<TypedOccurrence> = [],
			ast = LanguageService.effectiveAst(state),
			tokens = service.tokensOf(state);
		if (ast == null || tokens == null || tokens.length == 0)
			return result;
		// 1. Type parameters declared on classes, interfaces, enums, abstracts, typedefs, methods, and functions.
		var scopes = collectTypeParameterScopes(service, state, ast, tokens);
		for (scope in scopes) {
			if (token != null)
				token.check();
			if (position != null && (position < scope.scope.start || position > scope.scope.end))
				continue;
			result.push({
				span: scope.declaration,
				target: TypeParameterTarget(state, scope.ownerKey, scope.name, scope.declaration, scope.scope,
					scope.bounds),
				isAliasUse: false,
				isWrite: true,
				exprType: null
			});
		}
		// 2. Anonymous structure field declarations inside `typedef Name = { field:Type, ... };`.
		var cache = service.activeNavCache,
			resolveAliases = cache == null || cache.resolveAnonymousAliases;
		for (alias in ast.aliases) {
			if (token != null)
				token.check();
			if (position != null && (position < alias.span.start || position > alias.span.end))
				continue;
			switch alias.type {
				case AnonymousType(fields):
					if (!resolveAliases) {
						for (field in fields) {
							var fieldSpan = anonymousFieldTokenInAlias(tokens, alias.span, field.name);
							if (fieldSpan != null)
								result.push({
									span: fieldSpan,
									target: AnonymousFieldTarget(null, TDynamic, field.name, fieldSpan, state,
										TDynamic),
									isAliasUse: false,
									isWrite: true,
									exprType: TDynamic
								});
						}
						continue;
					}
					var aliasCanonical = ModuleCanonicalizer.typePath(state.name, ast.packageName, alias.name,
						alias.visibility),
						aliasId = resolveCanonicalSymbol(service, aliasCanonical, true),
						aliasResolved = resolveAliasCompilerType(service, aliasCanonical);
					if (aliasResolved != null) {
						var fieldTypes:Map<String, CompilerType> = [];
						switch Monomorphs.follow(aliasResolved) {
							case TAnonymous(_, resolvedFields):
								for (f in resolvedFields)
									fieldTypes.set(f.name, f.type);
							default:
						}
						for (field in fields) {
							var fieldSpan = anonymousFieldTokenInAlias(tokens, alias.span, field.name);
							if (fieldSpan != null) {
								var fieldType = fieldTypes.get(field.name) ?? TDynamic;
								result.push({
									span: fieldSpan,
									target: AnonymousFieldTarget(aliasId, aliasResolved, field.name, fieldSpan, state,
										fieldType),
									isAliasUse: false,
									isWrite: true,
									exprType: fieldType
								});
							}
						}
					}
				default:
			}
		}
		// 3. Type reference tokens (type annotations, extends/implements, type args, typedef RHS, import/using).
		var startIdx = 0, endIdx = tokens.length;
		if (position != null) {
			var row = tokenIndexAtPosition(tokens, position);
			if (row < 0)
				return result;
			startIdx = row;
			endIdx = row + 1;
		}
		for (index in startIdx...endIdx) {
			if (token != null && (index & 63) == 0)
				token.check();
			var tok = TokenId.ofRow(index);
			if (tokens.kind(tok) != Identifier)
				continue;
			var tokStart = tokens.start(tok),
				tokEnd = tokens.end(tok),
				tokText = tokens.text(tok),
				tokSpan = tokens.span(tok);
			if (!isTypeReferenceToken(tokens, index) && !isUsingTypeToken(tokens, index))
				continue;
			// Check enclosing type parameters first (innermost wins, e.g. method `<T>` shadows class `<T>`).
			var matchedParam = innermostTypeParameter(scopes, tokStart, tokText);
			if (matchedParam != null && !isInImportOrUsing(tokens, index)) {
				if (tokStart != matchedParam.declaration.start || tokEnd != matchedParam.declaration.end)
					result.push({
						span: tokSpan,
						target: TypeParameterTarget(state, matchedParam.ownerKey, matchedParam.name,
							matchedParam.declaration, matchedParam.scope, matchedParam.bounds),
						isAliasUse: false,
						isWrite: false,
						exprType: null
					});
				continue;
			}
			// Skip unqualified builtin type names outside `import` / `using`.
			if ((index == 0 || tokens.kind(TokenId.ofRow(index - 1)) != Dot) && !isInImportOrUsing(tokens, index))
				switch tokText {
					case "Int" | "Float" | "Bool" | "String" | "Void" | "Dynamic" | "Null" | "Any" | "Array" | "Map":
						continue;
					default:
				}
			// Module-scoped type resolution (handles import aliases, wildcards, and cross-package disambiguation).
			var qualified = qualifiedTokenName(tokens, index),
				resolved = resolveTypeRefInModule(service, state, ast, tokens, index, qualified, tokText);
			if (resolved != null)
				result.push({
					span: tokSpan,
					target: SymbolTarget(resolved.id),
					isAliasUse: resolved.isAliasUse,
					isWrite: false,
					exprType: null
				});
		}
		return result;
	}

	static function collectTypeParameterScopes(service:LanguageService, state:ModuleState, ast:AstProgram,
			tokens:TokenTable):Array<{
				ownerKey:String,
				name:String,
				declaration:SourceSpan,
				scope:SourceSpan,
				bounds:Array<CompilerType>
			}> {
		var scopes:Array<{
			ownerKey:String,
			name:String,
			declaration:SourceSpan,
			scope:SourceSpan,
			bounds:Array<CompilerType>
		}> = [];
		var semantic = service.compiler.state.semanticProgram;
		function addParams(ownerKey:String, params:Null<Array<String>>, scope:SourceSpan):Void {
			if (params == null || params.length == 0)
				return;
			for (param in params) {
				var declSpan = typeParamDeclarationToken(tokens, scope, param);
				if (declSpan == null)
					continue;
				var bounds:Array<CompilerType> = [],
					currentSemantic = semantic;
				if (currentSemantic != null)
					bounds = currentSemantic.declarations
						.typeParameterBounds(TTypeParameter(compiler.types.DeclarationIndex.DeclarationId.of(ownerKey),
						param));
				scopes.push({
					ownerKey: ownerKey,
					name: param,
					declaration: declSpan,
					scope: scope,
					bounds: bounds
				});
			}
		}
		for (decl in ast.classes) {
			var owner = ModuleCanonicalizer.typePath(state.name, ast.packageName, decl.name, decl.visibility);
			addParams(owner, decl.typeParameters, decl.span);
			for (method in decl.methods)
				addParams(owner + "." + method.name, method.typeParameters, method.span);
		}
		for (decl in ast.interfaces) {
			var owner = ModuleCanonicalizer.typePath(state.name, ast.packageName, decl.name, decl.visibility);
			addParams(owner, decl.typeParameters, decl.span);
			for (method in decl.methods)
				addParams(owner + "." + method.name, method.typeParameters, method.span);
		}
		for (decl in ast.enums) {
			var owner = ModuleCanonicalizer.typePath(state.name, ast.packageName, decl.name, decl.visibility);
			addParams(owner, decl.typeParameters, decl.span);
			for (method in decl.methods ?? [])
				addParams(owner + "." + method.name, method.typeParameters, method.span);
		}
		for (decl in ast.abstracts) {
			var owner = ModuleCanonicalizer.typePath(state.name, ast.packageName, decl.name, decl.visibility);
			addParams(owner, decl.typeParameters, decl.span);
			for (method in decl.methods)
				addParams(owner + "." + method.name, method.typeParameters, method.span);
		}
		for (alias in ast.aliases) {
			var owner = ModuleCanonicalizer.typePath(state.name, ast.packageName, alias.name, alias.visibility);
			addParams(owner, alias.typeParameters, alias.span);
		}
		for (fn in ast.functions)
			addParams(state.name + "." + fn.name, fn.typeParameters, fn.span);
		return scopes;
	}

	static function innermostTypeParameter(scopes:Array<{
		ownerKey:String,
		name:String,
		declaration:SourceSpan,
		scope:SourceSpan,
		bounds:Array<CompilerType>
	}>, offset:Int, name:String):Null<{
		ownerKey:String,
		name:String,
		declaration:SourceSpan,
		scope:SourceSpan,
		bounds:Array<CompilerType>
	}> {
		var best:Null<{
			ownerKey:String,
			name:String,
			declaration:SourceSpan,
			scope:SourceSpan,
			bounds:Array<CompilerType>
		}> = null,
			bestWidth = 0x7fffffff;
		for (entry in scopes)
			if (entry.name == name && offset >= entry.scope.start && offset <= entry.scope.end) {
				var width = entry.scope.end - entry.scope.start;
				if (best == null || width < bestWidth) {
					best = entry;
					bestWidth = width;
				}
			}
		return best;
	}

	static function resolveTypeRefInModule(service:LanguageService, state:ModuleState, ast:AstProgram,
			tokens:TokenTable, index:Int, qualified:String, shortName:String):Null<{
				id:SemanticSymbolId,
				isAliasUse:Bool
			}> {
		// On an `import a.B as Alias` or `using a.B` line, only resolve the full path segment that names a type.
		if (isInImportOrUsing(tokens, index)) {
			// Skip the alias identifier right after `as` / `in` for rename safety; `importDefinition` still jumps on it.
			if (index > 0 && (tokens.kind(TokenId.ofRow(index - 1)) == In
				|| (tokens.kind(TokenId.ofRow(index - 1)) == Identifier
				&& tokens.text(TokenId.ofRow(index - 1)) == "as")))
				return null;
			var id = resolveCanonicalSymbol(service, qualified, true)
				?? resolveCanonicalSymbol(service, qualified, false);
			return id == null ? null : {id: id, isAliasUse: false};
		}
		// Qualified reference like `pkg.Foo`: resolve directly by full canonical path.
		if (qualified.contains(".")) {
			var id = resolveCanonicalSymbol(service, qualified, true);
			return id == null ? null : {id: id, isAliasUse: false};
		}
		// Unqualified type name: check explicit import aliases, same-module declarations, explicit imports,
		// wildcard imports, same-package types, then unique workspace type.
		var aliasMatches:Array<String> = [],
			directMatches:Array<String> = [];
		for (entry in ast.imports) {
			if (entry.alias != null) {
				if (entry.alias == shortName && aliasMatches.indexOf(entry.path) < 0)
					aliasMatches.push(entry.path);
			} else if (!entry.path.endsWith(".*") && QualifiedName.last(entry.path) == shortName
				&& directMatches.indexOf(entry.path) < 0)
				directMatches.push(entry.path);
		}
		if (aliasMatches.length == 1) {
			var id = resolveCanonicalSymbol(service, aliasMatches[0], true);
			if (id != null)
				return {id: id, isAliasUse: true};
		}
		if (aliasMatches.length > 1 || directMatches.length > 1)
			return null;
		if (directMatches.length == 1) {
			var id = resolveCanonicalSymbol(service, directMatches[0], true);
			if (id != null)
				return {id: id, isAliasUse: false};
		}
		// Local declaration in the current module.
		var localId = resolveTypeInModuleState(service, state, shortName);
		if (localId != null)
			return {id: localId, isAliasUse: false};
		// Wildcard imports (`import pkg.*;`).
		var wildcardIds:Array<SemanticSymbolId> = [],
			wildcardSeen:Map<String, Bool> = [];
		for (entry in ast.imports)
			if (entry.path.endsWith(".*")) {
				var base = entry.path.removeSuffix(".*"),
					candidate = resolveCanonicalSymbol(service, base + "." + shortName, true);
				if (candidate != null && !wildcardSeen.exists('$candidate')) {
					wildcardSeen.set('$candidate', true);
					wildcardIds.push(candidate);
				}
			}
		if (wildcardIds.length == 1)
			return {id: wildcardIds[0], isAliasUse: false};
		if (wildcardIds.length > 1)
			return null;
		// Same-package sibling module.
		if (ast.packageName != null && !('${ast.packageName}').isEmpty()) {
			var pkgId = resolveCanonicalSymbol(service, '${ast.packageName}.$shortName', true);
			if (pkgId != null)
				return {id: pkgId, isAliasUse: false};
		}
		// Unique workspace / stdlib type.
		var fallback = service.compiler.semanticWorkspace.resolveTypeSymbolId(shortName);
		return fallback == null ? null : {id: fallback, isAliasUse: false};
	}

	static function isAmbiguousImportName(ast:Null<AstProgram>, name:String):Bool {
		if (ast == null)
			return false;
		var count = 0;
		for (entry in ast.imports) {
			var bound = entry.alias ?? (entry.path.endsWith(".*") ? null : QualifiedName.last(entry.path));
			if (bound == name)
				count++;
		}
		return count > 1;
	}

	static function resolveTypeInScope(service:LanguageService, state:ModuleState,
			typeName:String):Null<SemanticSymbolId> {
		var normalized = normalizeTypeName(typeName);
		if (normalized.contains("."))
			return resolveCanonicalSymbol(service, normalized, true);
		var ast = LanguageService.effectiveAst(state);
		if (ast != null) {
			if (isAmbiguousImportName(ast, normalized))
				return null;
			var resolved = resolveTypeRefInModule(service, state, ast, TokenTable.empty, 0, normalized, normalized);
			if (resolved != null)
				return resolved.id;
		}
		return resolveCanonicalSymbol(service, normalized, true);
	}

	/**
	 * Resolves a canonical type or member name (e.g. `left.Widget`, `left.Widget.render`, `Main.helper`) to its
	 * exact `SemanticSymbolId`, even when another package declares a type with the same short name.
	 */
	static function resolveCanonicalSymbol(service:LanguageService, canonicalName:String,
			preferType:Bool):Null<SemanticSymbolId> {
		if (canonicalName.isEmpty())
			return null;
		switch canonicalName {
			case "Int" | "Float" | "Bool" | "String" | "Void" | "Dynamic" | "Null" | "Any" | "Array" | "Map":
				return null;
			default:
		}
		var cache = service.activeNavCache;
		if (cache != null) {
			if (preferType) {
				if (cache.canonicalTypesKnown.exists(canonicalName))
					return cache.canonicalTypes.get(canonicalName);
			} else if (cache.canonicalSymbolsKnown.exists(canonicalName))
				return cache.canonicalSymbols.get(canonicalName);
		}
		inline function finish(found:Null<SemanticSymbolId>):Null<SemanticSymbolId> {
			if (cache != null) {
				if (preferType) {
					cache.canonicalTypesKnown.set(canonicalName, true);
					cache.canonicalTypes.set(canonicalName, found);
				} else {
					cache.canonicalSymbolsKnown.set(canonicalName, true);
					cache.canonicalSymbols.set(canonicalName, found);
				}
			}
			return found;
		}
		var ws = service.compiler.semanticWorkspace,
			direct = preferType ? ws.resolveTypeSymbolId(canonicalName) : ws.resolveSymbolId(canonicalName);
		if (direct != null)
			return finish(direct);
		if (preferType) {
			var anyDirect = ws.resolveSymbolId(canonicalName);
			if (anyDirect != null) {
				var info = ws.indexedSymbol(anyDirect);
				if (info != null && isTypeDeclaration(info.symbol.kind))
					return finish(anyDirect);
			}
		}
		// Exact scan over loaded modules matching the canonical module/package/type path (never forces full EditorModels).
		var moduleHit = service.compiler.modules.get(canonicalName);
		if (moduleHit != null) {
			var found = findSymbolInModule(moduleHit, canonicalName, preferType);
			if (found != null)
				return finish(found);
		}
		var split = canonicalName.splitOnceLast(".");
		if (split != null && !split.before.isEmpty()) {
			var parentMod = service.compiler.modules.get(split.before);
			if (parentMod != null) {
				var found = findSymbolInModule(parentMod, canonicalName, preferType);
				if (found != null)
					return finish(found);
			}
			var grandSplit = split.before.splitOnceLast(".");
			if (grandSplit != null && !grandSplit.before.isEmpty()) {
				var grandMod = service.compiler.modules.get(grandSplit.before);
				if (grandMod != null) {
					var found = findSymbolInModule(grandMod, canonicalName, preferType);
					if (found != null)
						return finish(found);
				}
			}
		}
		if (cache != null) {
			var index = ensureModuleSymbolIndex(service, cache, preferType);
			return finish(index.get(canonicalName));
		}
		for (candidate in service.compiler.modules) {
			var found = findSymbolInModule(candidate, canonicalName, preferType);
			if (found != null)
				return found;
		}
		return null;
	}

	/** Builds a flat O(1) lookup index over all loaded modules once per query, avoiding O(N_modules) fallback scans. */
	static function ensureModuleSymbolIndex(service:LanguageService, cache:NavLookupCache,
			preferType:Bool):Map<String, SemanticSymbolId> {
		var existing = preferType ? cache.moduleTypeIndex : cache.moduleSymbolIndex;
		if (existing != null)
			return existing;
		var typeIndex:Map<String, SemanticSymbolId> = [],
			symIndex:Map<String, SemanticSymbolId> = [];
		for (state in service.compiler.modules) {
			var model = LanguageService.effectiveSemanticModel(state);
			if (model != null) {
				var pkg = model.program.packageName == null ? "" : '${model.program.packageName}.';
				for (symbol in model.index.symbols) {
					if (SemanticIndex.isLocal(symbol.id))
						continue;
					indexModuleEntry(state.name, pkg, symbol.name, symbol.id, isTypeDeclaration(symbol.kind),
						typeIndex, symIndex);
				}
				continue;
			}
			var ast = LanguageService.effectiveAst(state);
			if (ast == null)
				continue;
			var pkg = ast.packageName == null ? "" : '${ast.packageName}.';
			for (decl in ast.classes) {
				indexModuleEntry(state.name, pkg, decl.name,
					new SemanticSymbolId(state.name, '${DeclarationKind.Class}:${decl.name}'), true, typeIndex,
					symIndex);
				for (field in decl.fields)
					indexModuleEntry(state.name, pkg, decl.name + "." + field.name,
						new SemanticSymbolId(state.name, '${DeclarationKind.Member}:${decl.name}.${field.name}'),
						false, typeIndex, symIndex);
				for (method in decl.methods)
					indexModuleEntry(state.name, pkg, decl.name + "." + method.name,
						new SemanticSymbolId(state.name, '${DeclarationKind.Member}:${decl.name}.${method.name}'),
						false, typeIndex, symIndex);
			}
			for (decl in ast.interfaces) {
				indexModuleEntry(state.name, pkg, decl.name,
					new SemanticSymbolId(state.name, '${DeclarationKind.Interface}:${decl.name}'), true, typeIndex,
					symIndex);
				for (field in decl.fields)
					indexModuleEntry(state.name, pkg, decl.name + "." + field.name,
						new SemanticSymbolId(state.name, '${DeclarationKind.Member}:${decl.name}.${field.name}'),
						false, typeIndex, symIndex);
				for (method in decl.methods)
					indexModuleEntry(state.name, pkg, decl.name + "." + method.name,
						new SemanticSymbolId(state.name, '${DeclarationKind.Member}:${decl.name}.${method.name}'),
						false, typeIndex, symIndex);
			}
			for (decl in ast.enums) {
				indexModuleEntry(state.name, pkg, decl.name,
					new SemanticSymbolId(state.name, '${DeclarationKind.Enum}:${decl.name}'), true, typeIndex,
					symIndex);
				for (item in decl.cases)
					indexModuleEntry(state.name, pkg, decl.name + "." + item.name,
						new SemanticSymbolId(state.name, '${DeclarationKind.EnumCase}:${decl.name}.${item.name}'),
						false, typeIndex, symIndex);
			}
			for (decl in ast.abstracts) {
				indexModuleEntry(state.name, pkg, decl.name,
					new SemanticSymbolId(state.name, '${DeclarationKind.Abstract}:${decl.name}'), true, typeIndex,
					symIndex);
				for (value in decl.values ?? [])
					indexModuleEntry(state.name, pkg, decl.name + "." + value.name,
						new SemanticSymbolId(state.name, '${DeclarationKind.Member}:${decl.name}.${value.name}'),
						false, typeIndex, symIndex);
				for (method in decl.methods)
					indexModuleEntry(state.name, pkg, decl.name + "." + method.name,
						new SemanticSymbolId(state.name, '${DeclarationKind.Member}:${decl.name}.${method.name}'),
						false, typeIndex, symIndex);
			}
			for (alias in ast.aliases)
				indexModuleEntry(state.name, pkg, alias.name,
					new SemanticSymbolId(state.name, '${DeclarationKind.Alias}:${alias.name}'), true, typeIndex,
					symIndex);
			for (fn in ast.functions)
				indexModuleEntry(state.name, pkg, fn.name,
					new SemanticSymbolId(state.name, '${DeclarationKind.Function}:${fn.name}'), false, typeIndex,
					symIndex);
		}
		cache.moduleTypeIndex = typeIndex;
		cache.moduleSymbolIndex = symIndex;
		return preferType ? typeIndex : symIndex;
	}

	static inline function indexModuleEntry(moduleName:String, pkgPrefix:String, name:String, id:SemanticSymbolId,
			isType:Bool, typeIndex:Map<String, SemanticSymbolId>, symIndex:Map<String, SemanticSymbolId>):Void {
		var fullPkg = pkgPrefix.isEmpty() ? name : pkgPrefix + name,
			fullMod = moduleName + "." + name;
		if (!symIndex.exists(fullPkg))
			symIndex.set(fullPkg, id);
		if (!symIndex.exists(fullMod))
			symIndex.set(fullMod, id);
		if (pkgPrefix.isEmpty() && !symIndex.exists(name))
			symIndex.set(name, id);
		if (isType) {
			if (!typeIndex.exists(fullPkg))
				typeIndex.set(fullPkg, id);
			if (!typeIndex.exists(fullMod))
				typeIndex.set(fullMod, id);
			if (pkgPrefix.isEmpty() && !typeIndex.exists(name))
				typeIndex.set(name, id);
		}
	}

	/** Looks up `canonicalName` in `state` without forcing on-demand full `EditorModels` on other modules. */
	static function findSymbolInModule(state:ModuleState, canonicalName:String,
			preferType:Bool):Null<SemanticSymbolId> {
		var model = LanguageService.effectiveSemanticModel(state);
		if (model != null) {
			var pkg = model.program.packageName == null ? "" : '${model.program.packageName}.';
			for (symbol in model.index.symbols) {
				if (SemanticIndex.isLocal(symbol.id))
					continue;
				if (preferType && !isTypeDeclaration(symbol.kind))
					continue;
				var fullPkg = pkg.isEmpty() ? symbol.name : pkg + symbol.name,
					fullMod = state.name + "." + symbol.name;
				if (fullPkg == canonicalName || fullMod == canonicalName
					|| (pkg.isEmpty() && symbol.name == canonicalName))
					return symbol.id;
			}
			return null;
		}
		// Over a build session (`readsSession`), inspect the already-parsed AST to construct the declaration symbol id.
		var ast = LanguageService.effectiveAst(state);
		if (ast == null)
			return null;
		var pkg = ast.packageName == null ? "" : '${ast.packageName}.';
		inline function matches(declName:String):Bool {
			var fullPkg = pkg.isEmpty() ? declName : pkg + declName,
				fullMod = state.name + "." + declName;
			return fullPkg == canonicalName || fullMod == canonicalName || (pkg.isEmpty() && declName == canonicalName);
		}
		for (decl in ast.classes) {
			if (matches(decl.name))
				return new SemanticSymbolId(state.name, '${DeclarationKind.Class}:${decl.name}');
			if (!preferType) {
				for (field in decl.fields)
					if (matches(decl.name + "." + field.name))
						return new SemanticSymbolId(state.name,
							'${DeclarationKind.Member}:${decl.name}.${field.name}');
				for (method in decl.methods)
					if (matches(decl.name + "." + method.name))
						return new SemanticSymbolId(state.name,
							'${DeclarationKind.Member}:${decl.name}.${method.name}');
			}
		}
		for (decl in ast.interfaces) {
			if (matches(decl.name))
				return new SemanticSymbolId(state.name, '${DeclarationKind.Interface}:${decl.name}');
			if (!preferType) {
				for (field in decl.fields)
					if (matches(decl.name + "." + field.name))
						return new SemanticSymbolId(state.name,
							'${DeclarationKind.Member}:${decl.name}.${field.name}');
				for (method in decl.methods)
					if (matches(decl.name + "." + method.name))
						return new SemanticSymbolId(state.name,
							'${DeclarationKind.Member}:${decl.name}.${method.name}');
			}
		}
		for (decl in ast.enums) {
			if (matches(decl.name))
				return new SemanticSymbolId(state.name, '${DeclarationKind.Enum}:${decl.name}');
			if (!preferType)
				for (item in decl.cases)
					if (matches(decl.name + "." + item.name))
						return new SemanticSymbolId(state.name,
							'${DeclarationKind.EnumCase}:${decl.name}.${item.name}');
		}
		for (decl in ast.abstracts) {
			if (matches(decl.name))
				return new SemanticSymbolId(state.name, '${DeclarationKind.Abstract}:${decl.name}');
			if (!preferType) {
				for (value in decl.values ?? [])
					if (matches(decl.name + "." + value.name))
						return new SemanticSymbolId(state.name,
							'${DeclarationKind.Member}:${decl.name}.${value.name}');
				for (method in decl.methods)
					if (matches(decl.name + "." + method.name))
						return new SemanticSymbolId(state.name,
							'${DeclarationKind.Member}:${decl.name}.${method.name}');
			}
		}
		for (alias in ast.aliases)
			if (matches(alias.name))
				return new SemanticSymbolId(state.name, '${DeclarationKind.Alias}:${alias.name}');
		if (!preferType)
			for (fn in ast.functions)
				if (matches(fn.name))
					return new SemanticSymbolId(state.name, '${DeclarationKind.Function}:${fn.name}');
		return null;
	}

	static function resolveTypeInModuleState(service:LanguageService, state:ModuleState,
			shortName:String):Null<SemanticSymbolId> {
		var model = service.modelOf(state);
		if (model == null)
			return null;
		for (symbol in model.index.symbols)
			if (isTypeDeclaration(symbol.kind) && symbol.name == shortName)
				return symbol.id;
		return null;
	}

	static function resolveEnumCase(service:LanguageService, enumName:String,
			caseIndex:Int):Null<SemanticSymbolId> {
		if (caseIndex < 0)
			return null;
		var direct = service.compiler.semanticWorkspace.resolveEnumCaseId(enumName, caseIndex);
		if (direct != null)
			return direct;
		var enumSym = resolveCanonicalSymbol(service, enumName, true);
		if (enumSym == null)
			return null;
		var resolved = service.compiler.semanticWorkspace.indexedSymbol(enumSym);
		if (resolved == null)
			return null;
		var ast = LanguageService.effectiveAst(resolved.state);
		if (ast == null)
			return null;
		for (decl in ast.enums)
			if (decl.name == resolved.symbol.name && caseIndex < decl.cases.length)
				return new SemanticSymbolId(resolved.state.name,
					'${DeclarationKind.EnumCase}:${decl.name}.${decl.cases[caseIndex].name}');
		return null;
	}

	/** Resolves an instance or static member `memberName` on canonical nominal type `ownerName`, walking inheritance. */
	static function resolveQualifiedMember(service:LanguageService, ownerName:String,
			memberName:String):Null<SemanticSymbolId> {
		var normalized = normalizeTypeName(ownerName),
			visited:Map<String, Bool> = [];
		return resolveMemberOnOwner(service, normalized, memberName, visited);
	}

	static function resolveMemberOnOwner(service:LanguageService, ownerName:String, memberName:String,
			visited:Map<String, Bool>):Null<SemanticSymbolId> {
		if (ownerName.isEmpty() || visited.exists(ownerName))
			return null;
		visited.set(ownerName, true);
		var direct = resolveCanonicalSymbol(service, ownerName + "." + memberName, false);
		if (direct != null)
			return direct;
		var semantic = service.compiler.state.semanticProgram;
		if (semantic == null)
			return null;
		var classDecl = semantic.declarations.classes.withoutReads().get(ownerName);
		if (classDecl != null) {
			if (classDecl.base != null) {
				var inherited = resolveMemberOnOwner(service, astTypeCanonicalName(classDecl.base), memberName,
					visited);
				if (inherited != null)
					return inherited;
			}
			for (iface in classDecl.interfaces) {
				var fromIface = resolveMemberOnOwner(service, astTypeCanonicalName(iface), memberName, visited);
				if (fromIface != null)
					return fromIface;
			}
			return null;
		}
		var interfaceDecl = semantic.declarations.interfaces.withoutReads().get(ownerName);
		if (interfaceDecl != null)
			for (base in interfaceDecl.bases) {
				var inherited = resolveMemberOnOwner(service, astTypeCanonicalName(base), memberName, visited);
				if (inherited != null)
					return inherited;
			}
		return null;
	}

	static function resolveMemberSymbolOnly(service:LanguageService, receiverType:CompilerType,
			memberName:String):Null<SemanticSymbolId> {
		var visited:Map<String, Bool> = [];
		return resolveMemberSymbolInner(service, receiverType, memberName, visited);
	}

	static function resolveMemberSymbolInner(service:LanguageService, receiverType:CompilerType, memberName:String,
			visited:Map<String, Bool>):Null<SemanticSymbolId> {
		return switch Monomorphs.follow(receiverType) {
			case TNullable(element):
				resolveMemberSymbolInner(service, element, memberName, visited);
			case TInstance(_, declaration, _):
				resolveMemberOnOwner(service, normalizeTypeName(declaration.name), memberName, visited);
			case TAbstract(declaration, _, representation):
				var own = resolveMemberOnOwner(service, normalizeTypeName(declaration.name), memberName, visited);
				own != null ? own : resolveMemberSymbolInner(service, representation, memberName, visited);
			case TTypeParameter(_, _):
				var semantic = service.compiler.state.semanticProgram;
				if (semantic != null)
					for (bound in semantic.declarations.typeParameterBounds(Monomorphs.follow(receiverType))) {
						var found = resolveMemberSymbolInner(service, bound, memberName, visited);
						if (found != null)
							return found;
					}
				null;
			default:
				null;
		};
	}

	static function resolveMemberTarget(service:LanguageService, state:ModuleState, receiverType:CompilerType,
			memberName:String, aliasHint:Null<SemanticSymbolId>):Null<CursorTarget> {
		var followed = Monomorphs.follow(receiverType);
		switch followed {
			case TNullable(element):
				return resolveMemberTarget(service, state, element, memberName, aliasHint);
			case TAnonymous(_, fields):
				var cache = service.activeNavCache,
					resolveAliases = cache == null || cache.resolveAnonymousAliases;
				for (field in fields)
					if (field.name == memberName) {
						if (!resolveAliases)
							return AnonymousFieldTarget(null, followed, memberName, null, null, field.type);
						var aliasId = aliasHint ?? resolveAnonymousAliasForType(service, state, followed),
							decl = aliasId == null ? null : anonymousFieldDeclaration(service, aliasId, memberName);
						return AnonymousFieldTarget(aliasId, followed, memberName,
							decl == null ? null : decl.span, decl == null ? null : decl.state, field.type);
					}
				return null;
			default:
				var sym = resolveMemberSymbolOnly(service, followed, memberName);
				return sym == null ? null : SymbolTarget(sym);
		}
	}

	/**
	 * Computes the connected virtual/interface hierarchy family for `symbolId` using canonical `SemanticProgram`
	 * declarations: when `symbolId` is an instance method or property on an interface or class, returns all
	 * connected declarations in its inheritance/interface hierarchy (and NEVER unrelated types sharing the name).
	 */
	static function hierarchySymbolFamily(service:LanguageService,
			symbolId:SemanticSymbolId):Array<SemanticSymbolId> {
		var resolved = service.compiler.semanticWorkspace.indexedSymbol(symbolId);
		if (resolved == null || SemanticIndex.isLocal(symbolId) || resolved.symbol.kind != DeclarationKind.Member)
			return [symbolId];
		var semantic = service.compiler.state.semanticProgram;
		if (semantic == null)
			return [symbolId];
		var split = resolved.symbol.name.splitOnceLast(".");
		if (split == null || split.before.isEmpty() || split.after == "new")
			return [symbolId];
		var memberName = split.after,
			ast = LanguageService.effectiveAst(resolved.state),
			ownerCanonical = canonicalOwnerOfSymbol(resolved.state, ast, split.before);
		if (ownerCanonical == null || !declaresVirtualMember(semantic, ownerCanonical, memberName))
			return [symbolId];
		// Build supertype -> subtype adjacency over canonical classes & interfaces.
		var classes = semantic.declarations.classes.withoutReads(),
			interfaces = semantic.declarations.interfaces.withoutReads(),
			supertypes:Map<String, Array<String>> = [],
			subtypes:Map<String, Array<String>> = [];
		inline function addEdge(parent:String, child:String):Void {
			if (parent.isEmpty() || parent == child)
				return;
			var parents = supertypes.get(child);
			if (parents == null)
				supertypes.set(child, parents = []);
			if (parents.indexOf(parent) < 0)
				parents.push(parent);
			var children = subtypes.get(parent);
			if (children == null)
				subtypes.set(parent, children = []);
			if (children.indexOf(child) < 0)
				children.push(child);
		}
		for (decl in classes) {
			if (decl.base != null)
				addEdge(astTypeCanonicalName(decl.base), decl.name);
			for (iface in decl.interfaces)
				addEdge(astTypeCanonicalName(iface), decl.name);
		}
		for (decl in interfaces)
			for (base in decl.bases)
				addEdge(astTypeCanonicalName(base), decl.name);
		// Fixed-point connected component of types declaring `memberName` linked via a supertype that also declares `memberName`.
		var familyOwners:Map<String, Bool> = [ownerCanonical => true],
			queue:Array<String> = [ownerCanonical],
			cursor = 0;
		while (cursor < queue.length) {
			var current = queue[cursor++];
			// Walk all transitive ancestors of `current`: any ancestor declaring `memberName` is connected.
			var upQueue = [current], upSeen:Map<String, Bool> = [current => true], u = 0;
			while (u < upQueue.length) {
				var node = upQueue[u++];
				for (parent in supertypes.get(node) ?? []) {
					if (upSeen.exists(parent))
						continue;
					upSeen.set(parent, true);
					upQueue.push(parent);
					if (declaresVirtualMember(semantic, parent, memberName) && !familyOwners.exists(parent)) {
						familyOwners.set(parent, true);
						queue.push(parent);
					}
				}
			}
			// Walk all transitive descendants of `current`: since `current` declares `memberName`, every descendant declaring it overrides/implements it.
			var downQueue = [current], downSeen:Map<String, Bool> = [current => true], d = 0;
			while (d < downQueue.length) {
				var node = downQueue[d++];
				for (child in subtypes.get(node) ?? []) {
					if (downSeen.exists(child))
						continue;
					downSeen.set(child, true);
					downQueue.push(child);
					if (declaresVirtualMember(semantic, child, memberName) && !familyOwners.exists(child)) {
						familyOwners.set(child, true);
						queue.push(child);
					}
				}
			}
		}
		var result:Array<SemanticSymbolId> = [symbolId],
			seenIds:Map<String, Bool> = ['$symbolId' => true];
		for (owner in familyOwners.keys()) {
			var id = resolveCanonicalSymbol(service, owner + "." + memberName, false);
			if (id != null && !seenIds.exists('$id')) {
				seenIds.set('$id', true);
				result.push(id);
			}
		}
		return result;
	}

	/** All canonical type owners connected to `symbolId`'s hierarchy (for rename collision checking). */
	static function hierarchyOwnerSet(service:LanguageService, symbolId:SemanticSymbolId):Map<String, Bool> {
		var owners:Map<String, Bool> = [],
			semantic = service.compiler.state.semanticProgram;
		if (semantic == null)
			return owners;
		var classes = semantic.declarations.classes.withoutReads(),
			interfaces = semantic.declarations.interfaces.withoutReads(),
			supertypes:Map<String, Array<String>> = [],
			subtypes:Map<String, Array<String>> = [];
		inline function addEdge(parent:String, child:String):Void {
			if (parent.isEmpty() || parent == child)
				return;
			var parents = supertypes.get(child);
			if (parents == null)
				supertypes.set(child, parents = []);
			if (parents.indexOf(parent) < 0)
				parents.push(parent);
			var children = subtypes.get(parent);
			if (children == null)
				subtypes.set(parent, children = []);
			if (children.indexOf(child) < 0)
				children.push(child);
		}
		for (decl in classes) {
			if (decl.base != null)
				addEdge(astTypeCanonicalName(decl.base), decl.name);
			for (iface in decl.interfaces)
				addEdge(astTypeCanonicalName(iface), decl.name);
		}
		for (decl in interfaces)
			for (base in decl.bases)
				addEdge(astTypeCanonicalName(base), decl.name);
		for (familyId in hierarchySymbolFamily(service, symbolId)) {
			var info = service.compiler.semanticWorkspace.indexedSymbol(familyId);
			if (info == null)
				continue;
			var split = info.symbol.name.splitOnceLast(".");
			if (split == null)
				continue;
			var owner = canonicalOwnerOfSymbol(info.state, LanguageService.effectiveAst(info.state), split.before);
			if (owner == null)
				continue;
			var queue = [owner], cursor = 0;
			owners.set(owner, true);
			while (cursor < queue.length) {
				var cur = queue[cursor++];
				for (parent in supertypes.get(cur) ?? [])
					if (!owners.exists(parent)) {
						owners.set(parent, true);
						queue.push(parent);
					}
				for (child in subtypes.get(cur) ?? [])
					if (!owners.exists(child)) {
						owners.set(child, true);
						queue.push(child);
					}
			}
		}
		return owners;
	}

	/**
	 * Canonical `textDocument/implementation` resolution backed by `SemanticProgram.declarations` (resolves import
	 * aliases and avoids short-name cross-package collisions).
	 */
	static function canonicalImplementations(service:LanguageService, symbolId:SemanticSymbolId,
			token:Null<CancellationToken>):Null<Array<SymbolLocation>> {
		var semantic = service.compiler.state.semanticProgram,
			resolved = service.compiler.semanticWorkspace.indexedSymbol(symbolId);
		if (semantic == null || resolved == null || SemanticIndex.isLocal(symbolId))
			return null;
		var ast = LanguageService.effectiveAst(resolved.state),
			ownerCanonical:Null<String> = null,
			memberName:Null<String> = null,
			targetIsType = false;
		if (resolved.symbol.kind == DeclarationKind.Class || resolved.symbol.kind == DeclarationKind.Interface) {
			ownerCanonical = canonicalOwnerOfSymbol(resolved.state, ast, resolved.symbol.name);
			targetIsType = true;
		} else if (resolved.symbol.kind == DeclarationKind.Member) {
			var split = resolved.symbol.name.splitOnceLast(".");
			if (split != null && !split.before.isEmpty() && split.after != "new") {
				ownerCanonical = canonicalOwnerOfSymbol(resolved.state, ast, split.before);
				memberName = split.after;
			}
		}
		if (ownerCanonical == null)
			return null;
		if (!targetIsType && memberName != null && !declaresVirtualMember(semantic, ownerCanonical, memberName))
			return [];
		var classes = semantic.declarations.classes.withoutReads(),
			interfaces = semantic.declarations.interfaces.withoutReads(),
			subtypes:Map<String, Array<String>> = [];
		inline function addEdge(parent:String, child:String):Void {
			if (parent.isEmpty() || parent == child)
				return;
			var children = subtypes.get(parent);
			if (children == null)
				subtypes.set(parent, children = []);
			if (children.indexOf(child) < 0)
				children.push(child);
		}
		for (decl in classes) {
			if (decl.base != null)
				addEdge(astTypeCanonicalName(decl.base), decl.name);
			for (iface in decl.interfaces)
				addEdge(astTypeCanonicalName(iface), decl.name);
		}
		for (decl in interfaces)
			for (base in decl.bases)
				addEdge(astTypeCanonicalName(base), decl.name);
		var queue = [ownerCanonical],
			visited:Map<String, Bool> = [ownerCanonical => true],
			cursor = 0,
			result:Array<SymbolLocation> = [],
			seenLocations:Map<String, Bool> = [];
		while (cursor < queue.length) {
			if (token != null)
				token.check();
			var current = queue[cursor++];
			for (child in subtypes.get(current) ?? []) {
				if (visited.exists(child))
					continue;
				visited.set(child, true);
				queue.push(child);
				var childClass = classes.get(child);
				if (childClass == null)
					continue;
				var implId = targetIsType
					? resolveCanonicalSymbol(service, child, true)
					: (memberName != null && declaresVirtualMember(semantic, child, memberName)
					? resolveCanonicalSymbol(service, child + "." + memberName, false) : null);
				if (implId == null)
					continue;
				var implInfo = service.compiler.semanticWorkspace.indexedSymbol(implId);
				if (implInfo == null)
					continue;
				var span = implInfo.symbol.declaration,
					key = span.file.path + ":" + span.start + ":" + span.end;
				if (!seenLocations.exists(key)) {
					seenLocations.set(key, true);
					result.push(definitionLocation(service, implInfo.state, implInfo.symbol));
				}
			}
		}
		result.sort((left, right) -> {
			var path = std.Comparison.compare(left.path, right.path);
			return path == 0 ? std.Comparison.compare(left.span.start, right.span.start) : path;
		});
		return result;
	}

	static function declaresVirtualMember(semantic:compiler.semantic.SemanticProgram, owner:String,
			memberName:String):Bool {
		var classDecl = semantic.declarations.classes.withoutReads().get(owner);
		if (classDecl != null) {
			for (method in classDecl.methods)
				if (!method.isStatic && method.name == memberName && method.name != "new")
					return true;
			for (field in classDecl.fields)
				if (!field.isStatic && field.name == memberName)
					return true;
			return false;
		}
		var interfaceDecl = semantic.declarations.interfaces.withoutReads().get(owner);
		if (interfaceDecl != null) {
			for (method in interfaceDecl.methods)
				if (!method.isStatic && method.name == memberName)
					return true;
			for (field in interfaceDecl.fields)
				if (!field.isStatic && field.name == memberName)
					return true;
		}
		return false;
	}

	static function canonicalOwnerOfSymbol(state:ModuleState, ast:Null<AstProgram>,
			localTypeName:String):Null<String> {
		if (ast == null)
			return state.name + "." + localTypeName;
		for (decl in ast.classes)
			if (decl.name == localTypeName)
				return ModuleCanonicalizer.typePath(state.name, ast.packageName, decl.name, decl.visibility);
		for (decl in ast.interfaces)
			if (decl.name == localTypeName)
				return ModuleCanonicalizer.typePath(state.name, ast.packageName, decl.name, decl.visibility);
		for (decl in ast.enums)
			if (decl.name == localTypeName)
				return ModuleCanonicalizer.typePath(state.name, ast.packageName, decl.name, decl.visibility);
		for (decl in ast.abstracts)
			if (decl.name == localTypeName)
				return ModuleCanonicalizer.typePath(state.name, ast.packageName, decl.name, decl.visibility);
		return ModuleCanonicalizer.declaredTypePath(state.name, ast, localTypeName);
	}

	static function astTypeCanonicalName(type:AstType):String
		return ModuleCanonicalizer.astTypeName(type);

	static function normalizeTypeName(name:String):String
		return GeneratedNames.ownerSpecializationDeclaration(name) ?? name;

	static function normalizeCallableName(name:String):String {
		var current = DefaultArguments.dispatchTarget(name) ?? name;
		current = GeneratedNames.specializationOrigin(current);
		current = DefaultArguments.dispatchTarget(current) ?? current;
		return current;
	}

	static inline function stripLocalPrefix(identity:String):String
		return compiler.ir.gen.DebugNames.stripLocalPrefix(identity);

	static function effectiveTypeAt(index:SemanticIndex, position:Int):Null<CompilerType> {
		var direct = index.typeAt(position);
		if (direct == null)
			return null;
		return Monomorphs.follow(direct);
	}

	static function resolveAliasCompilerType(service:LanguageService, aliasCanonical:String):Null<CompilerType> {
		var semantic = service.compiler.state.semanticProgram;
		if (semantic == null)
			return null;
		var aliasDecl = semantic.declarations.aliases.withoutReads().get(aliasCanonical);
		if (aliasDecl == null)
			return null;
		return try semantic.declarations.resolve(NamedType(aliasCanonical), aliasDecl.span) catch (_:Exception) null;
	}

	static function resolveAnonymousAliasForType(service:LanguageService, state:ModuleState,
			type:CompilerType):Null<SemanticSymbolId> {
		var cache = service.activeNavCache;
		if (cache != null && !cache.resolveAnonymousAliases)
			return null;
		var followed = Monomorphs.follow(type);
		return switch followed {
			case TNullable(element): resolveAnonymousAliasForType(service, state, element);
			case TAnonymous(name, _):
				if (SemanticSignature.isRecursiveAnonymousName(name))
					return resolveCanonicalSymbol(service, name.removePrefix("recursive:"), true);
				var semantic = service.compiler.state.semanticProgram;
				if (semantic == null)
					return null;
				var aliases = cache == null ? null : cache.anonymousAliases;
				if (aliases == null) {
					aliases = [];
					for (alias in semantic.declarations.aliases.withoutReads()) {
						if (alias.typeParameters.length > 0)
							continue;
						var resolved:Null<CompilerType> = try semantic.declarations.resolve(NamedType(alias.name),
							alias.span) catch (_:Exception) null;
						if (resolved != null) {
							var followedAlias = Monomorphs.follow(resolved);
							if (followedAlias.match(TAnonymous(_, _)))
								aliases.push({name: alias.name, type: followedAlias});
						}
					}
					if (cache != null)
						cache.anonymousAliases = aliases;
				}
				var matched:Array<String> = [];
				for (entry in aliases)
					if (TypeRelations.equals(entry.type, followed))
						matched.push(entry.name);
				matched.length == 1 ? resolveCanonicalSymbol(service, matched[0], true) : null;
			default: null;
		};
	}

	static function buildModuleAliasHints(service:LanguageService, state:ModuleState,
			ast:Null<AstProgram>):Map<String, SemanticSymbolId> {
		var hints:Map<String, SemanticSymbolId> = [];
		if (ast == null)
			return hints;
		function recordAstType(key:String, type:Null<AstType>):Void {
			if (type == null)
				return;
			var inner = switch type {
				case NullableType(el): el;
				default: type;
			};
			switch inner {
				case NamedType(name) | AppliedType(name, _):
					var sym = resolveTypeInScope(service, state, name);
					if (sym != null) {
						var info = service.compiler.semanticWorkspace.indexedSymbol(sym);
						if (info != null && info.symbol.kind == DeclarationKind.Alias)
							hints.set(key, sym);
					}
				default:
			}
		}
		for (fn in ast.functions) {
			recordAstType(state.name + "." + fn.name, fn.result);
			for (arg in fn.arguments)
				recordAstType(state.name + "." + fn.name + "::" + arg.name, arg.type);
		}
		for (decl in ast.classes) {
			var owner = ModuleCanonicalizer.typePath(state.name, ast.packageName, decl.name, decl.visibility);
			for (field in decl.fields)
				recordAstType(owner + "." + field.name, field.type);
			for (method in decl.methods) {
				recordAstType(owner + "." + method.name, method.result);
				for (arg in method.arguments)
					recordAstType(owner + "." + method.name + "::" + arg.name, arg.type);
			}
		}
		return hints;
	}

	static function inferAnonymousAlias(service:LanguageService, state:ModuleState, ast:Null<AstProgram>,
			tokens:TokenTable, fn:TypedFunction, body:TypedBody, objId:TypedExprId, objType:CompilerType,
			aliasHints:Map<String, SemanticSymbolId>):Null<SemanticSymbolId> {
		var cache = service.activeNavCache;
		if (cache != null && !cache.resolveAnonymousAliases)
			return null;
		var followed = Monomorphs.follow(objType);
		if (!followed.match(TAnonymous(_, _)) && !followed.match(TNullable(TAnonymous(_, _))))
			return null;
		switch body.exprKindAt(objId) {
			case KLocal:
				var localName = stripLocalPrefix(body.locals[body.exprArg0At(objId)].text),
					argHint = aliasHints.get(fn.name + "::" + localName);
				if (argHint != null)
					return argHint;
				var declAlias = localDeclaredAlias(service, state, tokens, fn.span, localName);
				if (declAlias != null)
					return declAlias;
			case KCall:
				var callee = normalizeCallableName(body.strings[body.exprArg0At(objId)]),
					hint = aliasHints.get(callee);
				if (hint != null)
					return hint;
			case KMethodCall:
				var callee = normalizeCallableName(body.strings[body.exprArg1At(objId)]),
					hint = aliasHints.get(callee);
				if (hint != null)
					return hint;
			case KField:
				var owner = typeDeclaration(service, body.types[body.exprTypeAt(body.exprArg0At(objId))]),
					fieldName = body.strings[body.exprArg1At(objId)];
				if (owner != null) {
					var hint = aliasHints.get(owner + "." + fieldName);
					if (hint != null)
						return hint;
				}
			default:
		}
		return resolveAnonymousAliasForType(service, state, followed);
	}

	static function resolveAliasTypeAt(service:LanguageService, state:ModuleState, ast:Null<AstProgram>,
			tokens:TokenTable, position:Int, target:CursorTarget,
			exprType:Null<CompilerType>):Null<SemanticSymbolId> {
		if (exprType == null)
			return null;
		var followed = Monomorphs.follow(exprType);
		switch followed {
			case TAnonymous(_, _) | TNullable(TAnonymous(_, _)):
			default: return null;
		}
		switch target {
			case SymbolTarget(id):
				var str:String = id;
				if (str.contains(":local:")) {
					var sym = service.compiler.semanticWorkspace.indexedSymbol(id);
					if (sym != null) {
						var alias = localDeclaredAlias(service, state, tokens,
							state.source.span(0, state.source.bytes.length), sym.symbol.name, sym.symbol.declaration);
						if (alias != null)
							return alias;
					}
				} else {
					var hints = buildModuleAliasHints(service, state, ast),
						sym = service.compiler.semanticWorkspace.indexedSymbol(id);
					if (sym != null) {
						var owner = sym.state == state ? hints : buildModuleAliasHints(service, sym.state,
							LanguageService.effectiveAst(sym.state));
						var pkg = LanguageService.effectiveAst(sym.state)?.packageName,
							key = pkg == null || '$pkg'.isEmpty() ? sym.symbol.name : '$pkg.' + sym.symbol.name,
							hint = owner.get(key) ?? owner.get(sym.state.name + "." + sym.symbol.name);
						if (hint != null)
							return hint;
					}
				}
			case LocalTarget(_, _, _, name, declSpan, _):
				var alias = localDeclaredAlias(service, state, tokens,
					state.source.span(0, state.source.bytes.length), name, declSpan);
				if (alias != null)
					return alias;
			default:
		}
		return resolveAnonymousAliasForType(service, state, followed);
	}

	static function localDeclaredAlias(service:LanguageService, state:ModuleState, tokens:TokenTable,
			within:SourceSpan, localName:String, ?declSpan:SourceSpan):Null<SemanticSymbolId> {
		var row = declSpan != null ? tokenIndexAtStart(tokens, declSpan.start) : -1;
		if (row < 0) {
			var found = declarationTokenInSpan(tokens, within, localName);
			if (found != null)
				row = tokenIndexAtStart(tokens, found.start);
		}
		if (row < 0 || row + 2 >= tokens.length || tokens.kind(TokenId.ofRow(row + 1)) != Colon)
			return null;
		var typeRow = row + 2;
		if (tokens.kind(TokenId.ofRow(typeRow)) != Identifier)
			return null;
		while (typeRow + 2 < tokens.length && tokens.kind(TokenId.ofRow(typeRow + 1)) == Dot
			&& tokens.kind(TokenId.ofRow(typeRow + 2)) == Identifier)
			typeRow += 2;
		var qualified = qualifiedTokenName(tokens, typeRow),
			sym = resolveTypeInScope(service, state, qualified);
		if (sym == null)
			return null;
		var info = service.compiler.semanticWorkspace.indexedSymbol(sym);
		return info != null && info.symbol.kind == DeclarationKind.Alias ? sym : null;
	}

	static function anonymousFieldDeclaration(service:LanguageService, aliasId:SemanticSymbolId,
			fieldName:String):Null<{
				state:ModuleState,
				span:SourceSpan
			}> {
		var resolved = service.compiler.semanticWorkspace.indexedSymbol(aliasId);
		if (resolved == null)
			return null;
		var tokens = service.tokensOf(resolved.state),
			ast = LanguageService.effectiveAst(resolved.state);
		if (tokens == null || ast == null)
			return null;
		for (alias in ast.aliases)
			if (alias.name == resolved.symbol.name) {
				var span = anonymousFieldTokenInAlias(tokens, alias.span, fieldName);
				if (span != null)
					return {state: resolved.state, span: span};
			}
		return null;
	}

	// ---- Exact Token-Table Helpers ----

	static function tokenIndexAtOrAfter(tokens:TokenTable, offset:Int):Int {
		var low = 0, high = tokens.length;
		while (low < high) {
			var middle = low + ((high - low) >> 1);
			if (tokens.start(TokenId.ofRow(middle)) < offset)
				low = middle + 1;
			else
				high = middle;
		}
		return low;
	}

	static function tokenIndexAtStart(tokens:TokenTable, start:Int):Int {
		var idx = tokenIndexAtOrAfter(tokens, start);
		return idx < tokens.length && tokens.start(TokenId.ofRow(idx)) == start ? idx : -1;
	}

	static function tokenIndexAtPosition(tokens:TokenTable, position:Int):Int {
		var idx = tokenIndexAtOrAfter(tokens, position);
		if (idx < tokens.length && position >= tokens.start(TokenId.ofRow(idx))
			&& position <= tokens.end(TokenId.ofRow(idx)) && tokens.kind(TokenId.ofRow(idx)) == Identifier)
			return idx;
		if (idx > 0) {
			var prev = TokenId.ofRow(idx - 1);
			if (position >= tokens.start(prev) && position <= tokens.end(prev) && tokens.kind(prev) == Identifier)
				return idx - 1;
		}
		return -1;
	}

	static function declarationTokenInSpan(tokens:TokenTable, span:SourceSpan, name:String):Null<SourceSpan> {
		var idx = tokenIndexAtOrAfter(tokens, span.start);
		while (idx < tokens.length) {
			var tok = TokenId.ofRow(idx++);
			if (tokens.start(tok) >= span.end)
				break;
			if (tokens.end(tok) <= span.end && tokens.kind(tok) == Identifier && tokens.text(tok) == name)
				return tokens.span(tok);
		}
		return null;
	}

	static function declarationTokenAfterParen(tokens:TokenTable, span:SourceSpan, name:String):Null<SourceSpan> {
		var idx = tokenIndexAtOrAfter(tokens, span.start),
			seenParen = false;
		while (idx < tokens.length) {
			var tok = TokenId.ofRow(idx++);
			if (tokens.start(tok) >= span.end)
				break;
			if (tokens.kind(tok) == LeftParen) {
				seenParen = true;
				continue;
			}
			if (seenParen && tokens.end(tok) <= span.end && tokens.kind(tok) == Identifier
				&& tokens.text(tok) == name)
				return tokens.span(tok);
		}
		return declarationTokenInSpan(tokens, span, name);
	}

	static function rightmostTokenInSpan(tokens:TokenTable, span:SourceSpan, name:String):Null<SourceSpan> {
		var idx = tokenIndexAtOrAfter(tokens, span.start),
			found:Null<SourceSpan> = null;
		while (idx < tokens.length) {
			var tok = TokenId.ofRow(idx++);
			if (tokens.start(tok) >= span.end)
				break;
			if (tokens.end(tok) <= span.end && tokens.kind(tok) == Identifier && tokens.text(tok) == name)
				found = tokens.span(tok);
		}
		return found;
	}

	static function singleIdentifierInSpan(tokens:TokenTable, span:SourceSpan):Null<SourceSpan> {
		var idx = tokenIndexAtOrAfter(tokens, span.start),
			found:Null<SourceSpan> = null;
		while (idx < tokens.length) {
			var tok = TokenId.ofRow(idx++);
			if (tokens.start(tok) >= span.end)
				break;
			if (tokens.end(tok) <= span.end && tokens.kind(tok) == Identifier) {
				if (found != null)
					return null;
				found = tokens.span(tok);
			}
		}
		return found;
	}

	static function identifierTokenAtStart(tokens:TokenTable, span:SourceSpan, name:String):Null<SourceSpan> {
		var idx = tokenIndexAtOrAfter(tokens, span.start);
		if (idx < tokens.length && tokens.end(TokenId.ofRow(idx)) <= span.end
			&& tokens.kind(TokenId.ofRow(idx)) == Identifier && tokens.text(TokenId.ofRow(idx)) == name)
			return tokens.span(TokenId.ofRow(idx));
		return null;
	}

	/**
	 * Finds the exact member identifier token `name` immediately after `receiverSpan` inside `exprSpan`
	 * (handling `.`, `?.` where `receiverSpan` ends at `?.`, and parenthesized receivers `(expr).member`).
	 */
	static function memberTokenAfterReceiver(tokens:TokenTable, receiverSpan:SourceSpan, exprSpan:SourceSpan,
			name:String):Null<SourceSpan> {
		if (receiverSpan.file.path != exprSpan.file.path || receiverSpan.end >= exprSpan.end)
			return null;
		var idx = tokenIndexAtOrAfter(tokens, receiverSpan.end);
		while (idx < tokens.length && tokens.kind(TokenId.ofRow(idx)) == RightParen
			&& tokens.end(TokenId.ofRow(idx)) <= exprSpan.end)
			idx++;
		if (idx < tokens.length && (tokens.kind(TokenId.ofRow(idx)) == Dot
			|| tokens.kind(TokenId.ofRow(idx)) == QuestionDot))
			idx++;
		if (idx < tokens.length && tokens.end(TokenId.ofRow(idx)) <= exprSpan.end
			&& tokens.kind(TokenId.ofRow(idx)) == Identifier && tokens.text(TokenId.ofRow(idx)) == name)
			return tokens.span(TokenId.ofRow(idx));
		return null;
	}

	static function memberTokenForAssign(tokens:TokenTable, objSpan:SourceSpan, stmtSpan:SourceSpan,
			valSpan:SourceSpan, name:String):Null<SourceSpan> {
		var afterRecv = memberTokenAfterReceiver(tokens, objSpan, stmtSpan, name);
		if (afterRecv != null)
			return afterRecv;
		return staticMemberTokenInSpan(tokens, stmtSpan, valSpan.start, name);
	}

	static function staticMemberTokenInSpan(tokens:TokenTable, span:SourceSpan, limitEnd:Int,
			name:String):Null<SourceSpan> {
		var end = limitEnd > span.start && limitEnd <= span.end ? limitEnd : span.end,
			idx = tokenIndexAtOrAfter(tokens, span.start),
			found:Null<SourceSpan> = null;
		while (idx < tokens.length) {
			var tok = TokenId.ofRow(idx++);
			if (tokens.start(tok) >= end)
				break;
			if (tokens.end(tok) <= end && tokens.kind(tok) == Identifier && tokens.text(tok) == name)
				found = tokens.span(tok);
		}
		return found;
	}

	static function identifierBeforeAssignOrEnd(tokens:TokenTable, span:SourceSpan, name:String):Null<SourceSpan> {
		var idx = tokenIndexAtOrAfter(tokens, span.start),
			found:Null<SourceSpan> = null;
		while (idx < tokens.length) {
			var tok = TokenId.ofRow(idx++);
			if (tokens.start(tok) >= span.end)
				break;
			var kind = tokens.kind(tok);
			if (kind == Assign || kind == PlusAssign || kind == MinusAssign)
				break;
			if (tokens.end(tok) <= span.end && kind == Identifier && tokens.text(tok) == name)
				found = tokens.span(tok);
		}
		return found;
	}

	/** Finds the exact callee identifier token of the outermost call covering `exprSpan` (matching its closing `)`). */
	static function calleeTokenForCall(tokens:TokenTable, exprSpan:SourceSpan, name:String):Null<SourceSpan> {
		var tok = anyCalleeTokenForCall(tokens, exprSpan);
		if (tok != null && tok.file.slice(tok.start, tok.end) == name)
			return tok;
		return null;
	}

	static function anyCalleeTokenForCall(tokens:TokenTable, exprSpan:SourceSpan):Null<SourceSpan> {
		var idx = tokenIndexAtOrAfter(tokens, exprSpan.end) - 1;
		while (idx >= 0 && tokens.start(TokenId.ofRow(idx)) >= exprSpan.start
			&& tokens.kind(TokenId.ofRow(idx)) != RightParen)
			idx--;
		if (idx < 0 || tokens.start(TokenId.ofRow(idx)) < exprSpan.start)
			return null;
		// Match closing `)` back to its opening `(`.
		var depth = 0;
		while (idx >= 0 && tokens.start(TokenId.ofRow(idx)) >= exprSpan.start) {
			switch tokens.kind(TokenId.ofRow(idx)) {
				case RightParen: depth++;
				case LeftParen:
					if (--depth == 0)
						break;
				default:
			}
			idx--;
		}
		if (idx <= 0 || tokens.kind(TokenId.ofRow(idx)) != LeftParen)
			return null;
		idx--;
		// Skip optional `<...>` type arguments between callee name and `(`.
		if (idx >= 0 && tokens.kind(TokenId.ofRow(idx)) == Greater) {
			var tDepth = 0;
			while (idx >= 0 && tokens.start(TokenId.ofRow(idx)) >= exprSpan.start) {
				var k = tokens.kind(TokenId.ofRow(idx));
				if (k == Greater)
					tDepth++;
				else if (k == Less && --tDepth == 0) {
					idx--;
					break;
				}
				idx--;
			}
		}
		if (idx >= 0 && tokens.start(TokenId.ofRow(idx)) >= exprSpan.start
			&& tokens.kind(TokenId.ofRow(idx)) == Identifier)
			return tokens.span(TokenId.ofRow(idx));
		return null;
	}

	static function newTypeTokenInSpan(tokens:TokenTable, span:SourceSpan):Null<SourceSpan> {
		var idx = tokenIndexAtOrAfter(tokens, span.start);
		if (idx >= tokens.length || tokens.kind(TokenId.ofRow(idx)) != New)
			return null;
		idx++;
		var lastIdent:Null<SourceSpan> = null;
		while (idx < tokens.length && tokens.end(TokenId.ofRow(idx)) <= span.end) {
			var kind = tokens.kind(TokenId.ofRow(idx));
			if (kind == Identifier)
				lastIdent = tokens.span(TokenId.ofRow(idx));
			else if (kind != Dot)
				break;
			idx++;
		}
		return lastIdent;
	}

	static function enumCaseTokenInSpan(tokens:TokenTable, span:SourceSpan, caseName:String):Null<SourceSpan> {
		var callTok = calleeTokenForCall(tokens, span, caseName);
		if (callTok != null)
			return callTok;
		var idx = tokenIndexAtOrAfter(tokens, span.start);
		while (idx < tokens.length) {
			var tok = TokenId.ofRow(idx++);
			if (tokens.start(tok) >= span.end)
				break;
			if (tokens.end(tok) <= span.end && tokens.kind(tok) == Identifier && tokens.text(tok) == caseName)
				return tokens.span(tok);
		}
		return null;
	}

	static function objectLiteralKeyToken(tokens:TokenTable, literalSpan:SourceSpan, valueStart:Int,
			fieldName:String):Null<SourceSpan> {
		var idx = tokenIndexAtOrAfter(tokens, valueStart) - 1;
		while (idx >= 0 && tokens.start(TokenId.ofRow(idx)) >= literalSpan.start) {
			if (tokens.kind(TokenId.ofRow(idx)) == Colon && idx > 0
				&& tokens.kind(TokenId.ofRow(idx - 1)) == Identifier
				&& tokens.text(TokenId.ofRow(idx - 1)) == fieldName)
				return tokens.span(TokenId.ofRow(idx - 1));
			if (tokens.kind(TokenId.ofRow(idx)) == Comma || tokens.kind(TokenId.ofRow(idx)) == LeftBrace)
				break;
			idx--;
		}
		return null;
	}

	static function anonymousFieldTokenInAlias(tokens:TokenTable, aliasSpan:SourceSpan,
			fieldName:String):Null<SourceSpan> {
		var idx = tokenIndexAtOrAfter(tokens, aliasSpan.start),
			depth = 0;
		while (idx < tokens.length) {
			var tok = TokenId.ofRow(idx);
			if (tokens.start(tok) >= aliasSpan.end)
				break;
			switch tokens.kind(tok) {
				case LeftBrace: depth++;
				case RightBrace: depth--;
				case Identifier if (depth == 1 && tokens.text(tok) == fieldName && idx + 1 < tokens.length
					&& (tokens.kind(TokenId.ofRow(idx + 1)) == Colon
					|| tokens.kind(TokenId.ofRow(idx + 1)) == LeftParen)):
					return tokens.span(tok);
				default:
			}
			idx++;
		}
		return null;
	}

	static function typeParamDeclarationToken(tokens:TokenTable, declSpan:SourceSpan,
			paramName:String):Null<SourceSpan> {
		var idx = tokenIndexAtOrAfter(tokens, declSpan.start),
			depth = 0;
		while (idx < tokens.length) {
			var tok = TokenId.ofRow(idx++);
			if (tokens.start(tok) >= declSpan.end)
				break;
			var kind = tokens.kind(tok);
			if (depth == 0 && (kind == LeftBrace || kind == LeftParen || kind == Assign || kind == Semicolon))
				break;
			if (kind == Less)
				depth++;
			else if (kind == Greater) {
				if (--depth == 0)
					break;
			} else if (depth == 1 && kind == Identifier && tokens.text(tok) == paramName) {
				// Ensure this is the parameter name, not a constraint type after `:`.
				var prevRow = idx - 2;
				if (prevRow >= 0 && (tokens.kind(TokenId.ofRow(prevRow)) == Less
					|| tokens.kind(TokenId.ofRow(prevRow)) == Comma))
					return tokens.span(tok);
			}
		}
		return null;
	}

	static function qualifiedTokenName(tokens:TokenTable, index:Int):String {
		var start = index;
		while (start >= 2 && tokens.kind(TokenId.ofRow(start - 1)) == Dot
			&& tokens.kind(TokenId.ofRow(start - 2)) == Identifier)
			start -= 2;
		var parts:Array<String> = [];
		for (cursor in start...index + 1)
			if (tokens.kind(TokenId.ofRow(cursor)) == Identifier)
				parts.push(tokens.text(TokenId.ofRow(cursor)));
		return parts.join(".");
	}

	static function isTypeReferenceToken(tokens:TokenTable, index:Int):Bool {
		if (index <= 0 || index >= tokens.length)
			return false;
		var previous = tokens.kind(TokenId.ofRow(index - 1));
		if (previous == Colon || previous == Extends || previous == Implements || previous == Less)
			return true;
		if (previous == Assign)
			return precededBy(tokens, Typedef, index);
		if (previous == Dot)
			return typePathStartsInContext(tokens, index);
		if (previous == Comma)
			return insideTypeArguments(tokens, index)
				|| precededBy(tokens, Extends, index) || precededBy(tokens, Implements, index);
		return precededBy(tokens, Import, index) && followedBy(tokens, Semicolon, index);
	}

	static function isUsingTypeToken(tokens:TokenTable, index:Int):Bool {
		var cursor = index - 1;
		while (cursor >= 0) {
			var kind = tokens.kind(TokenId.ofRow(cursor));
			if (kind == Identifier && tokens.text(TokenId.ofRow(cursor)) == "using")
				return followedBy(tokens, Semicolon, index);
			if (kind != Dot && kind != Identifier)
				return false;
			cursor--;
		}
		return false;
	}

	static function isInImportOrUsing(tokens:TokenTable, index:Int):Bool
		return precededBy(tokens, Import, index) || isUsingTypeToken(tokens, index);

	static function typePathStartsInContext(tokens:TokenTable, index:Int):Bool {
		var start = index;
		while (start >= 2 && tokens.kind(TokenId.ofRow(start - 1)) == Dot
			&& tokens.kind(TokenId.ofRow(start - 2)) == Identifier)
			start -= 2;
		if (start == 0)
			return false;
		var kind = tokens.kind(TokenId.ofRow(start - 1));
		return kind == Colon || kind == Extends || kind == Implements || kind == Less
			|| (kind == Assign && precededBy(tokens, Typedef, start))
			|| precededBy(tokens, Import, start) || isUsingTypeToken(tokens, start);
	}

	static function insideTypeArguments(tokens:TokenTable, index:Int):Bool {
		var depth = 0, cursor = index - 1;
		while (cursor >= 0) {
			switch tokens.kind(TokenId.ofRow(cursor)) {
				case Greater: depth++;
				case Less:
					if (depth == 0)
						return true;
					depth--;
				case Semicolon, LeftBrace, RightBrace, Assign:
					return false;
				default:
			}
			cursor--;
		}
		return false;
	}

	static function precededBy(tokens:TokenTable, kind:TokenKind, index:Int):Bool {
		var cursor = index - 1;
		while (cursor >= 0) {
			var candidate = tokens.kind(TokenId.ofRow(cursor));
			if (candidate == kind)
				return true;
			if (candidate == Semicolon || candidate == LeftBrace || candidate == RightBrace)
				return false;
			cursor--;
		}
		return false;
	}

	static function followedBy(tokens:TokenTable, kind:TokenKind, index:Int):Bool {
		var cursor = index + 1;
		while (cursor < tokens.length) {
			var candidate = tokens.kind(TokenId.ofRow(cursor));
			if (candidate == kind)
				return true;
			if (candidate == In || (candidate == Identifier && tokens.text(TokenId.ofRow(cursor)) == "as"))
				return true;
			if (candidate != Dot && candidate != Identifier)
				return false;
			cursor++;
		}
		return false;
	}
}
