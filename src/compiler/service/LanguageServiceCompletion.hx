package compiler.service;

import compiler.core.CancellationToken;
import compiler.core.StdlibNames;
import compiler.modules.ModulePath;
import compiler.modules.ModuleState;
import compiler.runtime.BuiltinMethods;
import compiler.types.typing.HaxeStringApi;
import compiler.semantic.EnumConstants;
import compiler.semantic.ModuleCanonicalizer;
import compiler.service.LanguageService.CompletionItem;
import compiler.service.LanguageService.CompletionResult;
import compiler.service.LanguageService.ResolvedCompletion;
import compiler.service.LanguageService.TextEdit;
import compiler.service.LanguageService.WorkspaceCompletionIndex;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstPredicates;
import compiler.syntax.TokenTable;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.DeclarationIndex.DeclarationKind;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;

/**
 * Code completion and completion-item resolution backed by `LanguageService`'s compiler snapshot.
 */
@:allow(compiler.service)
class LanguageServiceCompletion {
	static inline final MAX_COMPLETION_ITEMS = 200;

	public static function complete(service:LanguageService, path:String, position:Int,
			?token:CancellationToken):Array<CompletionItem>
		return completeResult(service, path, position, token).items;

	public static function completeResult(service:LanguageService, path:String, position:Int,
			?token:CancellationToken, allowPartialWorkspaceIndex:Bool = false):CompletionResult {
		if (token != null)
			token.check();
		var state = service.stateFor(path),
			result:Array<CompletionItem> = [],
			seen:Map<String, Bool> = [],
			ast = state == null ? null : LanguageService.effectiveAst(state);
		if (state == null || ast == null)
			return completionResult(result);
		state = service.ensureBodiesIndexed(state, token, position);
		var prefix = LanguageService.identifierPrefix(state.source, position);
		var qualifier = LanguageService.memberQualifier(state.source, position),
			model = service.modelOf(state),
			semanticContext = model == null ? null : model.index.completionContext(position, qualifier);
		var workspaceIndexIncomplete = false;
		if (qualifier != null) {
			if (semanticContext != null && semanticContext.receiver != null)
				addInstanceMembers(service, semanticContext.receiver, prefix, result, seen);
			for (enumDecl in ast.enums)
				if (enumDecl.name == qualifier) {
					for (caseDecl in enumDecl.cases)
						if (prefix.isEmpty() || StringTools.startsWith(caseDecl.name, prefix))
							addMember(caseDecl.name, "enumCase",
								'${enumDecl.name}.${caseDecl.name}(${[for (param in caseDecl.params) (param.optional ? "?" : "") + LanguageService.typeName(param.type)].join(",")})',
								prefix, result, seen);
					// Its static methods, and its static variables, which its storage class keeps (`TypeStatics`).
					addEnumMembers(state, ast, enumDecl, true, prefix, result, seen);
					for (classDecl in ast.classes)
						if (classDecl.name == compiler.semantic.TypeStatics.storageName(enumDecl.name))
							addClassMembers(state, ast, classDecl, true, prefix, result, seen);
				}
			if (model != null)
				for (symbol in service.compiler.semanticWorkspace.visibleSymbols(state, token)) {
					if (symbol.kind != DeclarationKind.EnumCase)
						continue;
					var split = symbol.name.splitOnceLast(".");
					if (split != null && !split.before.isEmpty()
						&& LanguageService.sourceName(split.before) == qualifier)
						addMember(split.after, "enumCase", symbol.name, prefix, result, seen);
				}
			if (semanticContext == null || semanticContext.receiver == null) {
				var qualified = LanguageService.memberQualifier(state.source, position, true);
				if (qualified != null) {
					var owner:String = qualified;
					for (entry in ast.imports)
						if ((entry.alias ?? LanguageService.sourceName(entry.path)) == owner) {
							owner = entry.path;
							break;
						}
					var directModule = service.compiler.modules.get(owner);
					if (directModule != null) {
						var declarations = LanguageService.effectiveAst(directModule);
						if (declarations != null)
							for (classDecl in declarations.classes)
								if ((directModule == state && classDecl.name == owner)
									|| ModuleCanonicalizer.typePath(directModule.name, declarations.packageName,
									classDecl.name, classDecl.visibility) == owner)
									addClassMembers(directModule, declarations, classDecl, true, prefix, result, seen);
					}
					if (result.length == 0)
						for (candidate in service.compiler.modules) {
							var declarations = LanguageService.effectiveAst(candidate);
							if (declarations != null)
								for (classDecl in declarations.classes)
									if ((candidate == state && classDecl.name == owner)
										|| ModuleCanonicalizer.typePath(candidate.name, declarations.packageName,
										classDecl.name, classDecl.visibility) == owner)
										addClassMembers(candidate, declarations, classDecl, true, prefix, result, seen);
						}
				}
			}
			if (result.length > 0) {
				sortCompletion(result);
				LanguageService.tagResults(result, state);
				return completionResult(result);
			}
		}
		if (semanticContext != null)
			for (local in semanticContext.locals)
				if (prefix.isEmpty() || StringTools.startsWith(local.name, prefix))
					addMember(local.name, "variable", local.name + ":" + LanguageService.compilerTypeName(local.type),
						prefix, result, seen, (semanticContext.expected != null
						&& completionTypeCompatible(local.type, semanticContext.expected)) ? 0 : 2);
		var expected = semanticContext != null ? semanticContext.expected : null;
		if (expected != null)
			for (symbol in service.compiler.semanticWorkspace.enumCases(expected, token)) {
				var label = LanguageService.sourceName(symbol.name);
				if (!prefix.isEmpty() && !StringTools.startsWith(label, prefix))
					continue;
				var signature = service.compiler.semanticWorkspace.indexedSignature(symbol.id),
					insertText = signature != null && signature.parameters.length > 0 ? label + "(" : label;
				addMember(label, "enumCase", symbol.name, prefix, result, seen, 1, insertText);
			}
		if (model != null)
			for (symbol in service.compiler.semanticWorkspace.visibleSymbols(state, token))
				if (!symbol.name.contains(".")
					&& (prefix.isEmpty() || StringTools.startsWith(symbol.name, prefix))) {
					var signature = service.compiler.semanticWorkspace.indexedSignature(symbol.id);
					addMember(symbol.name, completionDeclarationKind(symbol.kind), symbol.name, prefix, result, seen, 3,
						signature == null ? null : symbol.name + "(", Std.string(symbol.id));
				}
		var partialWorkspaceIndex = allowPartialWorkspaceIndex == true;
		if (qualifier == null && !partialWorkspaceIndex)
			for (candidate in service.compiler.semanticWorkspace.importableSymbols(state, token)) {
				var symbol = candidate.symbol;
				if (!prefix.isEmpty() && !StringTools.startsWith(symbol.name, prefix))
					continue;
				var signature = service.compiler.semanticWorkspace.indexedSignature(symbol.id);
				addMember(symbol.name, completionDeclarationKind(symbol.kind), symbol.name, prefix, result, seen, 4,
					signature == null ? null : symbol.name + "(",
					Std.string(symbol.id), candidate.importPath);
			}
		if (qualifier == null) {
			var workspace:WorkspaceCompletionIndex;
			if (partialWorkspaceIndex)
				workspace = service.cachedWorkspaceSymbols(prefix, token);
			else
				workspace = {symbols: service.workspaceSymbols(prefix, token), isIncomplete: false};
			var candidates = workspace.symbols, counts:Map<String, Int> = [];
			workspaceIndexIncomplete = workspace.isIncomplete;
			for (candidate in candidates)
				if (candidate.container == null && isImportableCompletionKind(candidate.kind))
					counts.set(candidate.name, (counts.get(candidate.name) ?? 0) + 1);
			for (candidate in candidates) {
				var module = ModulePath.fromFile(candidate.path);
				if (candidate.container == null
					&& isImportableCompletionKind(candidate.kind)
					&& (counts.get(candidate.name) == 1 || workspaceIndexIncomplete)
					&& module != state.name)
					addMember(candidate.name, candidate.kind, candidate.detail, prefix, result, seen, 4, null,
						"workspace|" + candidate.identity,
						workspaceIndexIncomplete ? null : module);
			}
		}
		addDocumentCompletionSymbols(state, ast, prefix, result, seen);
		sortCompletion(result);
		LanguageService.tagResults(result, state);
		return completionResult(result, workspaceIndexIncomplete);
	}

	public static function resolveCompletion(service:LanguageService, path:String, identity:String, revision:Int,
			?importPath:String):Null<ResolvedCompletion> {
		var state = service.stateFor(path);
		if (state == null || state.revision != revision)
			return null;
		if (StringTools.startsWith(identity, "workspace|")) {
			var candidate = LanguageServiceReferences.workspaceSymbolIdentity(service,
				identity.removePrefix("workspace|"));
			if (candidate == null)
				return null;
			var edits:Array<TextEdit> = [],
				edit = importPath == null ? null : importEdit(service, state, importPath);
			if (edit != null)
				edits.push(edit);
			return {
				detail: candidate.detail,
				documentation: candidate.documentation == null
					|| candidate.documentation == "" ? "Declared in " + candidate.path : candidate.documentation,
				edits: edits
			};
		}
		var resolved = service.compiler.semanticWorkspace.indexedSymbol(cast identity);
		if (resolved == null)
			return null;
		var signature = service.compiler.semanticWorkspace.indexedSignature(cast identity),
			edits:Array<TextEdit> = [];
		if (importPath != null) {
			var edit = importEdit(service, state, importPath);
			if (edit != null)
				edits.push(edit);
		}
		var documentation = service.documentationFor(resolved.state, resolved.symbol.declaration);
		return {
			detail: signature == null ? resolved.symbol.name + ":" + Std.string(resolved.symbol.kind) : signature.label,
			documentation: documentation.markdown.isEmpty()
				? "Declared in " + resolved.state.source.path : documentation.markdown,
			edits: edits
		};
	}

	static function completionDeclarationKind(kind:DeclarationKind):String
		return switch kind {
			case DeclarationKind.Alias: "type";
			case DeclarationKind.EnumCase: "enumCase";
			default: Std.string(kind);
		};

	static function isImportableCompletionKind(kind:String):Bool
		return kind == "type" || kind == "abstract" || kind == "class" || kind == "interface" || kind == "enum"
			|| kind == "function";

	public static function addInstanceMembers(service:LanguageService, type:CompilerType, prefix:String,
			result:Array<CompletionItem>, seen:Map<String, Bool>, ?visitedClasses:Map<String, Bool>):Void {
		switch type {
			case TNullable(element):
				addInstanceMembers(service, element, prefix, result, seen, visitedClasses);
			case TInstance(Class, declaration, _):
				var name = declaration.name,
					visited = visitedClasses ?? [],
					found = false;
				if (visited.exists(name))
					return;
				visited.set(name, true);
				function inspectClassState(state:ModuleState):Void {
					var ast = LanguageService.effectiveAst(state);
					if (ast != null)
						for (classDecl in ast.classes)
							if (classDecl.name == name
								|| ModuleCanonicalizer.typePath(state.name, ast.packageName, classDecl.name,
								classDecl.visibility) == name) {
								found = true;
								addClassMembers(state, ast, classDecl, false, prefix, result, seen);
								if (classDecl.base != null)
									addInstanceMembers(service, TInstance(Class,
										DeclarationId.of(ModuleCanonicalizer.astTypeName(classDecl.base)),
										[]), prefix, result, seen, visited);
							}
				}
				var direct = service.compiler.modules.get(name);
				if (direct != null)
					inspectClassState(direct);
				if (!found) {
					var split = name.splitOnceLast(".");
					if (split != null && !split.before.isEmpty()) {
						var parentMod = service.compiler.modules.get(split.before);
						if (parentMod != null && parentMod != direct)
							inspectClassState(parentMod);
					}
				}
				if (!found)
					for (state in service.compiler.modules)
						inspectClassState(state);
			case TInstance(Interface, declaration, []):
				var name = declaration.name,
					found = false;
				function inspectInterfaceState(state:ModuleState):Void {
					var ast = LanguageService.effectiveAst(state);
					if (ast != null)
						for (interfaceDecl in ast.interfaces)
							if (interfaceDecl.name == name
								|| ModuleCanonicalizer.typePath(state.name, ast.packageName, interfaceDecl.name,
								interfaceDecl.visibility) == name) {
								found = true;
								for (method in interfaceDecl.methods)
									addMember(method.name, "method",
										'${method.name}(${[for (argument in method.arguments) LanguageService.typeName(argument.type)].join(",")}):${LanguageService.typeName(method.result)}',
										prefix, result, seen);
							}
				}
				var direct = service.compiler.modules.get(name);
				if (direct != null)
					inspectInterfaceState(direct);
				if (!found)
					for (state in service.compiler.modules)
						inspectInterfaceState(state);
			case TInstance(Enum, declaration, _):
				var name = declaration.name,
					found = false;
				// A value of an enum: its per-case constants and instance methods (docs/design/ENUM_MEMBERS.md).
				function inspectEnumState(state:ModuleState):Void {
					var ast = LanguageService.effectiveAst(state);
					if (ast != null)
						for (enumDecl in ast.enums)
							if (enumDecl.name == name
								|| ModuleCanonicalizer.typePath(state.name, ast.packageName, enumDecl.name,
								enumDecl.visibility) == name) {
								found = true;
								addEnumMembers(state, ast, enumDecl, false, prefix, result, seen);
							}
				}
				var direct = service.compiler.modules.get(name);
				if (direct != null)
					inspectEnumState(direct);
				if (!found)
					for (state in service.compiler.modules)
						inspectEnumState(state);
			case TArray(_):
				addMember("length", "field", "length:Int", prefix, result, seen);
				addBuiltinMethods(service, StdlibNames.ARRAY_METHODS, type, prefix, result, seen);
			case TMap(_, _):
				addBuiltinMethods(service, StdlibNames.MAP_METHODS, type, prefix, result, seen);
			case TString:
				// Haxe's integer API is a String's only in a program built with it (ADR 0012).
				if (service.activeCompatHaxe)
					addMember("length", "field", "length:Int", prefix, result, seen);
				else
					for (name in HaxeStringApi.MEMBERS)
						seen.set(name, true);
				for (module in BuiltinMethods.modulesOf("String"))
					addBuiltinMethods(service, module, type, prefix, result, seen);
			default:
		}
	}

	/**
	 * The methods of `receiver`, a built-in type, from the module declaring them (ADR 0020): each function, written without
	 * the receiver it takes first, its type parameters as the receiver binds them (`push(Int):Int` on an `Array<Int>`).
	 */
	static function addBuiltinMethods(service:LanguageService, module:String, receiver:CompilerType, prefix:String,
			result:Array<CompletionItem>, seen:Map<String, Bool>):Void {
		var state = service.compiler.readModule(module);
		if (state == null)
			return;
		var ast = service.parsedAst(state);
		if (ast == null)
			return;
		for (declaration in ast.classes)
			if (LanguageService.sourceName(declaration.name) == LanguageService.sourceName(module))
				for (method in declaration.methods)
					if (method.isStatic && method.visibility.reachable(false) && method.arguments.length > 0
						&& (prefix.isEmpty() || StringTools.startsWith(method.name, prefix))) {
						var names:Map<String, String> = [];
						bindTypeParameters(method.arguments[0].type, receiver, method.typeParameters ?? [], names);
						addMember(method.name, "method",
							'${method.name}(${[for (index in 1...method.arguments.length) (AstPredicates.isOptionalArgument(method.arguments[index]) ? "?" : "") + LanguageService.typeName(method.arguments[index].type, names)].join(",")}):${LanguageService.typeName(method.result, names)}',
							prefix, result, seen);
					}
	}

	/** Maps each of `parameters` that `declared` names to the part of `actual` at its place, as display text. */
	static function bindTypeParameters(declared:Null<AstType>, actual:CompilerType, parameters:Array<String>,
			names:Map<String, String>):Void
		switch [declared, actual] {
			case [NamedType(name), _] if (parameters.indexOf(name) >= 0):
				names.set(name, LanguageService.compilerTypeName(actual));
			case [ArrayType(element), TArray(value)] | [NullableType(element), TNullable(value)]:
				bindTypeParameters(element, value, parameters, names);
			case [MapType(key, value), TMap(actualKey, actualValue)]:
				bindTypeParameters(key, actualKey, parameters, names);
				bindTypeParameters(value, actualValue, parameters, names);
			default:
		}

	static function addClassMembers(state:ModuleState, ast:compiler.syntax.Ast.AstProgram,
			declaration:compiler.syntax.Ast.AstClass, isStatic:Bool, prefix:String, result:Array<CompletionItem>,
			seen:Map<String, Bool>):Void {
		for (field in declaration.fields)
			if (field.isStatic == isStatic && (prefix.isEmpty() || StringTools.startsWith(field.name, prefix)))
				addMember(field.name, "field",
					'${field.name}:${LanguageService.fieldTypeText(state, ast, declaration.name, field)}',
					prefix, result, seen);
		for (method in declaration.methods)
			if (method.isStatic == isStatic && (prefix.isEmpty() || StringTools.startsWith(method.name, prefix)))
				addMember(method.name, "method", LanguageService.methodDetail(state, ast, declaration.name, method),
					prefix, result, seen);
	}

	/** An enum's static members, or a value's per-case constants and instance methods; never a constant's getter. */
	static function addEnumMembers(state:ModuleState, ast:compiler.syntax.Ast.AstProgram,
			declaration:compiler.syntax.Ast.AstEnum, isStatic:Bool, prefix:String, result:Array<CompletionItem>,
			seen:Map<String, Bool>):Void {
		if (!isStatic)
			for (constant in declaration.constants ?? [])
				if (prefix.isEmpty() || StringTools.startsWith(constant.name, prefix))
					addMember(constant.name, "field", '${constant.name}:${LanguageService.typeName(constant.type)}',
						prefix, result, seen);
		for (method in declaration.methods ?? [])
			if (method.isStatic == isStatic && !EnumConstants.isGetter(method.name)
				&& (prefix.isEmpty() || StringTools.startsWith(method.name, prefix)))
				addMember(method.name, "method", LanguageService.methodDetail(state, ast, declaration.name, method),
					prefix, result, seen);
	}

	/** Adds matching document declarations to completion without formatting details for non-matching names. */
	static function addDocumentCompletionSymbols(state:ModuleState, ast:compiler.syntax.Ast.AstProgram, prefix:String,
			result:Array<CompletionItem>, seen:Map<String, Bool>):Void {
		inline function matches(name:String):Bool
			return prefix.isEmpty() || StringTools.startsWith(name, prefix);
		for (fn in ast.functions)
			if (matches(fn.name))
				addMember(fn.name, "function", '${fn.name}():${LanguageService.resultText(state, ast, null, fn)}',
					prefix, result, seen);
		for (alias in ast.aliases)
			if (matches(alias.name))
				addMember(alias.name, "type",
					'typedef ${alias.name}${alias.typeParameters.length == 0 ? "" : "<" + alias.typeParameters.join(",") + ">"}=${LanguageService.typeName(alias.type)}',
					prefix, result, seen);
		for (interfaceDecl in ast.interfaces) {
			if (matches(interfaceDecl.name))
				addMember(interfaceDecl.name, "interface", 'interface ${interfaceDecl.name}', prefix, result, seen);
			for (method in interfaceDecl.methods)
				if (matches(method.name))
					addMember(method.name, "method", '${method.name}():${LanguageService.typeName(method.result)}',
						prefix, result, seen);
		}
		for (enumDecl in ast.enums) {
			if (matches(enumDecl.name))
				addMember(enumDecl.name, "enum", 'enum ${enumDecl.name}', prefix, result, seen);
			for (caseDecl in enumDecl.cases)
				if (matches(caseDecl.name))
					addMember(caseDecl.name, "enumCase",
						'${enumDecl.name}.${caseDecl.name}(${[for (param in caseDecl.params) (param.optional ? "?" : "") + LanguageService.typeName(param.type)].join(",")})',
						prefix, result, seen);
		}
		for (classDecl in ast.classes) {
			if (matches(classDecl.name))
				addMember(classDecl.name, classDecl.isStruct == true ? "struct" : "class",
					'${classDecl.isStruct == true ? "struct" : "class"} ${classDecl.name}', prefix, result, seen);
			for (field in classDecl.fields)
				if (matches(field.name))
					addMember(field.name, "field",
						'${field.name}:${LanguageService.fieldTypeText(state, ast, classDecl.name, field)}',
						prefix, result, seen);
			for (method in classDecl.methods)
				if (matches(method.name))
					addMember(method.name, "method",
						'${method.name}():${LanguageService.resultText(state, ast, classDecl.name, method)}',
						prefix, result, seen);
		}
	}

	static function addMember(label:String, kind:String, detail:String, prefix:String, result:Array<CompletionItem>,
			seen:Map<String, Bool>, rank:Int = 3, ?insertText:String,
			?identity:String, ?importPath:String):Void {
		if ((prefix.isEmpty() || StringTools.startsWith(label, prefix)) && !seen.exists(label)) {
			seen.set(label, true);
			result.push({
				label: label,
				kind: kind,
				detail: detail,
				sortText: Std.string(rank) + "_" + label,
				insertText: insertText,
				identity: identity,
				importPath: importPath
			});
		}
	}

	static function importEdit(service:LanguageService, state:ModuleState, importPath:String):Null<TextEdit> {
		var ast = LanguageService.effectiveAst(state), tokens = service.tokensOf(state);
		if (ast == null || tokens == null || [for (entry in ast.imports) entry.path].indexOf(importPath) >= 0)
			return null;
		var split = importPath.splitOnceLast("."),
			targetPackage = split == null ? "" : split.before,
			currentPackage = ast.packageName == null ? "" : Std.string(ast.packageName);
		if (targetPackage == currentPackage)
			return null;
		var insertion = 0;
		for (index in 0...tokens.length)
			if (tokens.kind(TokenId.ofRow(index)) == Semicolon
				&& index > 0
				&& (tokens.kind(TokenId.ofRow(index - 1)) == Identifier
				|| tokens.kind(TokenId.ofRow(index - 1)) == Package)) {
				var cursor = index - 1;
				while (cursor >= 0
					&& (tokens.kind(TokenId.ofRow(cursor)) == Identifier || tokens.kind(TokenId.ofRow(cursor)) == Dot))
					cursor--;
				if (cursor >= 0
					&& (tokens.kind(TokenId.ofRow(cursor)) == Import || tokens.kind(TokenId.ofRow(cursor)) == Package))
					insertion = tokens.end(TokenId.ofRow(index));
			}
		var replacement = insertion == 0 ? 'import $importPath;\n' : '\nimport $importPath;';
		return {
			path: state.source.path,
			span: state.source.span(insertion, insertion),
			replacement: replacement,
			revision: state.revision,
			stale: false
		};
	}

	static function sortCompletion(result:Array<CompletionItem>):Void
		result.sort((left, right) -> Reflect.compare(left.sortText, right.sortText));

	static function completionResult(result:Array<CompletionItem>, workspaceIncomplete:Bool = false):CompletionResult {
		var incomplete = workspaceIncomplete || result.length > MAX_COMPLETION_ITEMS;
		return {items: incomplete ? result.slice(0, MAX_COMPLETION_ITEMS) : result, isIncomplete: incomplete};
	}

	static function completionTypeCompatible(actual:CompilerType, expected:CompilerType):Bool {
		if (TypeRelations.equals(actual, expected))
			return true;
		return switch expected {
			case TDynamic: true;
			case TNullable(element): completionTypeCompatible(actual, element);
			default: false;
		};
	}
}
