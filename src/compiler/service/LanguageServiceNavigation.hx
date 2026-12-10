package compiler.service;

import compiler.core.CancellationToken;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceSpan;
import compiler.documentation.ApiText;
import compiler.modules.ModuleReachability;
import compiler.modules.ModuleState;
import compiler.semantic.EnumConstants;
import compiler.semantic.SemanticIndex.SemanticSymbolId;
import compiler.semantic.SemanticModel;
import compiler.service.LanguageService.ApiEntry;
import compiler.service.LanguageService.CallHierarchyItem;
import compiler.service.LanguageService.CallHierarchyRelation;
import compiler.service.LanguageService.CompletionItem;
import compiler.service.LanguageService.SignatureHelp;
import compiler.service.LanguageService.SymbolDocumentation;
import compiler.service.LanguageService.SymbolLocation;
import compiler.service.LanguageService.TypeHierarchyItem;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import compiler.syntax.TokenTable;
import compiler.types.DeclarationIndex.DeclarationKind;
import compiler.types.Type.CompilerType;

/**
 * Navigation, hover, signature help, and call/type hierarchy queries backed by `LanguageService`.
 */
@:allow(compiler.service)
class LanguageServiceNavigation {
	public static function hover(service:LanguageService, path:String, position:Int):Null<String> {
		var state = service.stateFor(path),
			ast = state == null ? null : LanguageService.effectiveAst(state);
		if (state == null || ast == null)
			return null;
		state = service.ensureBodiesIndexed(state, null, position);
		var model = LanguageService.effectiveSemanticModel(state),
			indexedId = model == null ? null : model.index.symbolIdAt(position),
			described = indexedId == null ? null : service.apiEntry(indexedId);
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
			var indexed = model.index.symbol(indexedId),
				indexedType = model.index.typeAt(position);
			if (indexed != null && indexedType != null)
				return indexed.name + ":" + LanguageService.compilerTypeName(indexedType);
		}
		var name = LanguageService.identifierPrefix(state.source, position);
		if (name.length == 0)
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
			var model = LanguageService.effectiveSemanticModel(state),
				context = model == null ? null : model.index.completionContext(position, qualifier),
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
		var context = service.semanticQuery(path, position);
		if (context == null || context.symbol == null)
			return null;
		var resolved = service.compiler.semanticWorkspace.indexedSymbol(context.symbol);
		if (resolved == null)
			return null;
		var documentation = service.documentationFor(resolved.state, resolved.symbol.declaration);
		if (documentation.lines.length > 0)
			return documentation;
		// A member without a comment of its own is documented by the one it overrides or implements, as the reference shows.
		return switch service.apiEntry(context.symbol) {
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
		var tokens = LanguageService.effectiveTokens(state),
			model = LanguageService.effectiveSemanticModel(state);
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
		var id = model.index.symbolIdAt(tokens.start(TokenId.ofRow(callee)) + 1),
			callable = id == null ? null : service.apiCallable(id),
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
		var result:SignatureHelp = {
			label: signature.label,
			parameters: signature.parameters,
			activeParameter: active
		};
		var resolved = service.compiler.semanticWorkspace.indexedSymbol(id),
			documentation = resolved == null ? null : service.documentationFor(resolved.state,
				resolved.symbol.declaration);
		if (documentation != null) {
			Reflect.setField(result, "documentation", documentation.markdown);
			Reflect.setField(result, "parameterDocumentation", [for (parameter in signature.parameters) {
				var separator = parameter.indexOf(":"),
					name = separator < 0 ? parameter : parameter.substring(0, separator);
				documentation.parameters.get(StringTools.startsWith(name, "?") ? name.substr(1) : name);
			}]);
		}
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
		var parts = segments;
		function moduleFor(count:Int):Null<ModuleState> {
			if (count <= 0)
				return null;
			var name = parts.slice(0, count).join("."),
				loaded = service.compiler.modules.get(name);
			if (loaded != null)
				return ModuleReachability.isPlaceholder(loaded) ? null : loaded;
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

	static function parsedAstFor(service:LanguageService, state:ModuleState):Null<compiler.syntax.Ast.AstProgram> {
		var ast = LanguageService.effectiveAst(state);
		if (ast != null)
			return ast;
		try {
			var conditional = ConditionalCompilation.process(state.source, service.editorDefines),
				tokens = new Lexer(state.source, conditional.text).tokenizeTable();
			return try new Parser(tokens).parseProgram() catch (_:CompileError) new Parser(tokens)
				.parseProgramRecovering()
				.program;
		} catch (_:CompileError) {
			return null;
		}
	}

	static function findAstImportDeclaration(service:LanguageService, state:ModuleState, declaration:String,
			ownerType:Null<String>, allowTopLevel:Bool, allowMembers:Bool):Null<{
				span:SourceSpan,
				detail:String,
				symbolName:String
			}> {
		var ast = parsedAstFor(service, state);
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
		var context = service.semanticQuery(path, position);
		if (context == null)
			return null;
		var target:Null<SemanticSymbolId> = null,
			symbol = context.symbol == null ? null : service.compiler.semanticWorkspace.indexedSymbol(context.symbol);
		if (symbol != null && isTypeDeclaration(symbol.symbol.kind))
			target = symbol.symbol.id;
		else {
			var declaration = typeDeclaration(context.model.index.typeAt(position));
			if (declaration != null)
				target = service.isCurrent(path) ? service.compiler.semanticWorkspace.resolveTypeSymbolId(declaration)
					: recoveredTypeSymbol(service, context.model, declaration,
					symbol == null ? position : symbol.symbol.declaration.start);
		}
		if (target == null)
			return null;
		var resolved = service.compiler.semanticWorkspace.indexedSymbol(target);
		return resolved == null ? null : definitionLocation(service, resolved.state, resolved.symbol);
	}

	/** Resolve syntax-only type names in their declaring file; never guess between imports. */
	static function recoveredTypeSymbol(service:LanguageService, model:SemanticModel, name:String,
			position:Int):Null<SemanticSymbolId> {
		var methods = model.program.functions.copy();
		for (owner in model.program.classes) {
			if (position >= owner.span.start && position <= owner.span.end && owner.typeParameters.indexOf(name) >= 0)
				return null;
			methods = methods.concat(owner.methods);
		}
		for (owner in model.program.abstracts) {
			if (position >= owner.span.start && position <= owner.span.end && owner.typeParameters.indexOf(name) >= 0)
				return null;
			methods = methods.concat(owner.methods);
		}
		for (owner in model.program.interfaces) {
			if (position >= owner.span.start && position <= owner.span.end && owner.typeParameters.indexOf(name) >= 0)
				return null;
			methods = methods.concat(owner.methods);
		}
		for (method in methods)
			if (position >= method.span.start && position <= method.span.end
				&& method.typeParameters.indexOf(name) >= 0)
				return null;
		if (name.indexOf(".") >= 0)
			return service.compiler.semanticWorkspace.resolveTypeSymbolId(name);
		for (symbol in model.index.symbols)
			if (symbol.name == name && isTypeDeclaration(symbol.kind))
				return symbol.id;
		var imports:Array<String> = [];
		for (entry in model.program.imports)
			if ((entry.alias == name || entry.alias == null && StringTools.endsWith(entry.path, "." + name))
				&& imports.indexOf(entry.path) < 0)
				imports.push(entry.path);
		if (imports.length > 0)
			return imports.length == 1 ? service.compiler.semanticWorkspace.resolveTypeSymbolId(imports[0]) : null;
		var prefix = model.program.packageName == null ? "" : Std.string(model.program.packageName) + ".";
		return service.compiler.semanticWorkspace.resolveTypeSymbolId(prefix + name);
	}

	public static function implementations(service:LanguageService, path:String, position:Int,
			?token:CancellationToken):Array<SymbolLocation> {
		service.indexLeftOutBodies(token);
		var context = service.semanticQuery(path, position);
		if (context == null || context.symbol == null)
			return [];
		return [for (implementation in service.compiler.semanticWorkspace.implementations(context.symbol, token))
			{
				path: implementation.span.file.path,
				span: implementation.span,
				revision: LanguageService.snapshotRevision(implementation.state),
				stale: LanguageService.snapshotRevision(implementation.state) != implementation.state.revision
			}];
	}

	static function typeDeclaration(type:Null<CompilerType>):Null<String>
		return switch type {
			case TNullable(element): typeDeclaration(element);
			case TAbstract(declaration, _, _), TInstance(_, declaration, _): declaration.name;
			default: null;
		};

	static function isTypeDeclaration(kind:DeclarationKind):Bool
		return kind == DeclarationKind.Alias || kind == DeclarationKind.Enum || kind == DeclarationKind.Abstract
			|| kind == DeclarationKind.Interface
			|| kind == DeclarationKind.Class;

	static function indexedDefinition(service:LanguageService, path:String, position:Int):Null<SymbolLocation> {
		var context = service.semanticQuery(path, position);
		if (context == null)
			return null;
		var resolved = context.symbol == null ? null : service.compiler.semanticWorkspace.indexedSymbol(context.symbol);
		return resolved == null ? null : definitionLocation(service, resolved.state, resolved.symbol);
	}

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
		var context = service.semanticQuery(path, position);
		if (context == null || context.symbol == null)
			return null;
		return callHierarchyItem(service, context.symbol);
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
		var context = service.semanticQuery(path, position);
		if (context == null || context.symbol == null)
			return null;
		return typeHierarchyItem(service, context.symbol);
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
		if (documentation.markdown.length > 0)
			detail += " — " + documentation.markdown.split("\n")[0];
		return {
			identity: Std.string(identity),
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
				matches = incoming ? Std.string(edge.callee) == identity : Std.string(edge.caller) == identity;
			if (!matches)
				continue;
			var relatedId = incoming ? edge.caller : edge.callee,
				key = Std.string(relatedId),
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
		result.sort((left, right) -> Reflect.compare(left.item.identity, right.item.identity));
		for (relation in result)
			relation.ranges.sort((left, right) -> Reflect.compare(left.start, right.start));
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
			identity: Std.string(identity),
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
			var name = Reflect.compare(left.name, right.name);
			return name == 0 ? Reflect.compare(left.identity, right.identity) : name;
		});
		return result;
	}
}
