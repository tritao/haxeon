package compiler.service;

import compiler.core.CancellationToken;
import compiler.core.StdlibNames;
import compiler.modules.ModulePath;
import compiler.modules.ModuleState;
import compiler.runtime.BuiltinMethods;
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
import runtime.ValueText;

/**
 * Code completion and completion-item resolution backed by `LanguageService`'s compiler snapshot.
 */
@:allow(compiler.service)
class LanguageServiceCompletion {
	static inline final MAX_COMPLETION_ITEMS = 200;

	public static function complete(service:LanguageService, path:String, position:Int,
			?token:CancellationToken):Array<CompletionItem>
		return completeResult(service, path, position, token).items;

	/**
	 * Fast-path dot completion (`b.` / `b.pref`) against the last good semantic model when the only change in the
	 * workspace is inserting the dot/qualifier expression right at `position` (zero changes before the expression or
	 * after the cursor, no other dirty modules, concrete receiver type). Returns null to fall back to full analysis.
	 */
	public static function tryFastDotComplete(service:LanguageService, path:String, position:Int,
			?token:CancellationToken):Null<CompletionResult> {
		if (token != null)
			token.check();
		var state = service.stateFor(path);
		if (state == null || state.deferredBodies != null || state.lastGoodRevision <= 0)
			return null;
		var lastGoodModel = state.lastGoodSemanticModel;
		if (lastGoodModel == null || state.lastGoodAst == null)
			return null;
		var snapshot = service.compiler.state;
		var semantic = snapshot.semanticProgram;
		if (semantic == null || semantic.isLazy)
			return null;
		if (snapshot.moduleSetChanges.length > 0 || !compiler.core.Maps.isEmpty(snapshot.removedModules))
			return null;
		if (snapshot.declarationFacts.declarationsChangedAt > snapshot.semanticProgramAt)
			return null;
		var programNames = snapshot.programNames.kept(0);
		if (programNames == null)
			return null;
		// Ensure no other module in the program is dirty (e.g., an edited dependency like Holder.hx).
		for (name in programNames.moduleOrder) {
			if (name == state.name)
				continue;
			var other = snapshot.modules.get(name);
			if (other == null || other.ast == null || other.revision != other.lastGoodRevision)
				return null;
		}
		var qualifier = LanguageService.memberQualifier(state.source, position);
		// Only a name alone is looked up by name: a member of a chain (`a.b.`) is not the local or field of that name.
		if (qualifier == null || !isSimpleIdentifier(qualifier)
			|| qualifier != LanguageService.memberQualifier(state.source, position, true))
			return null;
		var prefix = LanguageService.identifierPrefix(state.source, position);
		var oldFile = lastGoodModel.declarations.fallbackSpan.file;
		var oldBytes = oldFile.bytes, newBytes = state.source.bytes;
		var minLen = oldBytes.length < newBytes.length ? oldBytes.length : newBytes.length;
		var commonPrefix = 0;
		while (commonPrefix < minLen && oldBytes.get(commonPrefix) == newBytes.get(commonPrefix))
			commonPrefix++;
		var maxSuffix = minLen - commonPrefix;
		var commonSuffix = 0;
		while (commonSuffix < maxSuffix
			&& oldBytes.get(oldBytes.length - 1 - commonSuffix) == newBytes.get(newBytes.length - 1 - commonSuffix))
			commonSuffix++;
		var editEnd = newBytes.length - commonSuffix;
		// Require that everything before `commonPrefix` and everything after `editEnd` is unchanged,
		// the only edit before `position` is simple qualifier/dot/whitespace characters, and any
		// inserted bytes after `position` (such as a newly inserted trailing newline) are whitespace only.
		if (commonPrefix > position)
			return null;
		if (editEnd > position)
			for (i in position...editEnd) {
				var ch = newBytes.get(i);
				if (ch != " ".code && ch != "\t".code && ch != "\r".code && ch != "\n".code)
					return null;
			}
		for (i in commonPrefix...position) {
			var ch = newBytes.get(i);
			var ok = (ch >= "a".code && ch <= "z".code)
				|| (ch >= "A".code && ch <= "Z".code)
				|| (ch >= "0".code && ch <= "9".code)
				|| ch == "_".code || ch == ".".code
				|| ch == " ".code || ch == "\t".code || ch == "\r".code || ch == "\n".code;
			if (!ok)
				return null;
		}
		// Reject if `commonPrefix` sits strictly inside a string/regex literal or comment in the last good tokens.
		var tokens = state.lastGoodTokens;
		var prevTokenEnd = 0;
		for (i in 0...tokens.length) {
			var tok = compiler.syntax.TokenTable.TokenId.ofRow(i);
			var ts = tokens.start(tok), te = tokens.end(tok);
			if (ts > commonPrefix)
				break;
			if (commonPrefix > ts && commonPrefix < te) {
				switch tokens.kind(tok) {
					case StringLiteral | RegexLiteral: return null;
					default:
				}
			}
			prevTokenEnd = te;
		}
		if (commonPrefix > prevTokenEnd) {
			// Scan the non-token gap `[prevTokenEnd, commonPrefix)` for an active `//` or unclosed `/*` comment.
			var inLineComment = false, inBlockComment = false, gi = prevTokenEnd;
			while (gi < commonPrefix) {
				var c = oldBytes.get(gi);
				if (inLineComment) {
					if (c == "\n".code)
						inLineComment = false;
					gi++;
				} else if (inBlockComment) {
					if (c == "*".code && gi + 1 < commonPrefix && oldBytes.get(gi + 1) == "/".code) {
						inBlockComment = false;
						gi += 2;
					} else
						gi++;
				} else if (c == "/".code && gi + 1 < commonPrefix) {
					var nextC = oldBytes.get(gi + 1);
					if (nextC == "/".code) {
						inLineComment = true;
						gi += 2;
					} else if (nextC == "*".code) {
						inBlockComment = true;
						gi += 2;
					} else
						gi++;
				} else
					gi++;
			}
			if (inLineComment || inBlockComment)
				return null;
		}
		// Ensure the enclosing body at `commonPrefix` is indexed in `lastGoodModel`.
		var unindexed = state.unindexedBodies();
		if (unindexed != null && !compiler.core.Maps.isEmpty(unindexed)) {
			for (name in [for (k in unindexed.keys()) k]) {
				var fn = state.units.typed(name);
				if (fn != null && commonPrefix >= fn.span.start && commonPrefix <= fn.span.end) {
					unindexed.remove(name);
					lastGoodModel.index.indexTypedFunction(fn, service.compiler.semanticWorkspace.resolveSymbolId,
						service.compiler.semanticWorkspace.resolveEnumCaseId);
				}
			}
		}
		var semanticContext = lastGoodModel.index.completionContext(commonPrefix, qualifier);
		var rawReceiver = semanticContext.receiver;
		if (rawReceiver == null)
			return null;
		var receiver = compiler.types.Monomorphs.follow(rawReceiver);
		switch receiver {
			case TDynamic | TNull | TMonomorph(_): return null;
			default:
		}
		var result:Array<CompletionItem> = [], seen:Map<String, Bool> = [];
		addInstanceMembers(service, receiver, prefix, result, seen);
		if (result.length == 0)
			return null;
		sortCompletion(result);
		LanguageService.tagResults(result, state);
		return completionResult(result);
	}

	static function isSimpleIdentifier(name:String):Bool {
		var bytes = name.utf8Bytes();
		if (bytes.length == 0)
			return false;
		var first = bytes.get(0);
		if (!((first >= "a".code && first <= "z".code) || (first >= "A".code && first <= "Z".code)
			|| first == "_".code))
			return false;
		for (i in 1...bytes.length) {
			var ch = bytes.get(i);
			if (!((ch >= "a".code && ch <= "z".code) || (ch >= "A".code && ch <= "Z".code)
				|| (ch >= "0".code && ch <= "9".code) || ch == "_".code))
				return false;
		}
		return true;
	}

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
		var qualifier = LanguageService.memberQualifier(state.source, position)
			?? (dotBefore(service, state, position) < 0 ? null : ""),
			model = service.modelOf(state),
			semanticContext = model == null ? null : model.index.completionContext(position, qualifier);
		var workspaceIndexIncomplete = false;
		if (qualifier != null) {
			var qualifiedModule:Null<ModuleState> = null;
			var receiver = typedReceiver(service, state, model, position);
			if (receiver == null && semanticContext != null)
				receiver = semanticContext.receiver;
			if (receiver == null && model != null)
				receiver = receiverNameBeforeDot(service, state, model, position, qualifier);
			// A field the class inherits is read without `this` too, and its module's index does not hold it.
			if (receiver == null && model != null && isSimpleIdentifier(qualifier))
				receiver = inheritedFieldType(service, model, position, qualifier);
			var hasReceiver = receiver != null;
			if (receiver != null)
				addInstanceMembers(service, receiver, prefix, result, seen);
			if (!hasReceiver || result.length == 0) {
				for (enumDecl in ast.enums)
					if (enumDecl.name == qualifier) {
						for (caseDecl in enumDecl.cases)
							if (prefix.isEmpty() || caseDecl.name.startsWith(prefix))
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
					// An imported module, or one of the package, is written by its short name.
					if (directModule == null)
						for (dependency in state.dependencies)
							if (LanguageService.sourceName(dependency) == owner) {
								directModule = service.compiler.modules.get(dependency);
								owner = dependency;
								break;
							}
					qualifiedModule = directModule;
					if (directModule != null) {
						var declarations = LanguageService.effectiveAst(directModule);
						if (declarations != null)
							for (classDecl in declarations.classes)
								if ((directModule == state && classDecl.name == owner)
									|| ModuleCanonicalizer.typePath(directModule.name, declarations.packageName,
									classDecl.name, classDecl.visibility) == owner)
									addClassMembers(directModule, declarations, classDecl, true, prefix, result, seen);
						if (declarations != null)
							addModuleMembers(directModule, declarations, directModule == state, prefix, result, seen);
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
			// Only the members of the qualifier follow its dot: what is in scope does not, whether or not it has members,
			// unless the dot continues a path of packages.
			if (result.length > 0 || (qualifiedModule == null && !continuesPath(service, state, position))) {
				sortCompletion(result);
				LanguageService.tagResults(result, state);
				return completionResult(result);
			}
		}
		if (semanticContext != null)
			for (local in semanticContext.locals)
				if (prefix.isEmpty() || local.name.startsWith(prefix))
					addMember(local.name, "variable", local.name + ":" + LanguageService.compilerTypeName(local.type),
						prefix, result, seen, (semanticContext.expected != null
						&& completionTypeCompatible(local.type, semanticContext.expected)) ? 0 : 2);
		var expected = semanticContext != null ? semanticContext.expected : null;
		if (expected != null)
			for (symbol in service.compiler.semanticWorkspace.enumCases(expected, token)) {
				var label = LanguageService.sourceName(symbol.name);
				if (!prefix.isEmpty() && !label.startsWith(prefix))
					continue;
				var signature = service.compiler.semanticWorkspace.indexedSignature(symbol.id),
					insertText = signature != null && signature.parameters.length > 0 ? label + "(" : label;
				addMember(label, "enumCase", symbol.name, prefix, result, seen, 1, insertText);
			}
		if (model != null)
			for (symbol in service.compiler.semanticWorkspace.visibleSymbols(state, token))
				if (!symbol.name.contains(".")
					&& (prefix.isEmpty() || symbol.name.startsWith(prefix))) {
					var signature = service.compiler.semanticWorkspace.indexedSignature(symbol.id);
					addMember(symbol.name, completionDeclarationKind(symbol.kind), symbol.name, prefix, result, seen, 3,
						signature == null ? null : symbol.name + "(", '${symbol.id}');
				}
		var partialWorkspaceIndex = allowPartialWorkspaceIndex == true;
		if (qualifier == null && !partialWorkspaceIndex)
			for (candidate in service.compiler.semanticWorkspace.importableSymbols(state, token)) {
				var symbol = candidate.symbol;
				if (!prefix.isEmpty() && !symbol.name.startsWith(prefix))
					continue;
				var signature = service.compiler.semanticWorkspace.indexedSignature(symbol.id);
				addMember(symbol.name, completionDeclarationKind(symbol.kind), symbol.name, prefix, result, seen, 4,
					signature == null ? null : symbol.name + "(",
					'${symbol.id}', candidate.importPath);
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
				var moduleShort = compiler.core.QualifiedName.last(module);
				var importPath = candidate.name == moduleShort ? module : module + "." + candidate.name;
				if (candidate.container == null
					&& isImportableCompletionKind(candidate.kind)
					&& (counts.get(candidate.name) == 1 || workspaceIndexIncomplete)
					&& module != state.name)
					addMember(candidate.name, candidate.kind, candidate.detail, prefix, result, seen, 4, null,
						"workspace|" + candidate.identity,
						counts.get(candidate.name) == 1 ? importPath : null);
			}
		}
		addStdlibImportCompletions(service, state, ast, prefix, result, seen);
		addDocumentCompletionSymbols(state, ast, prefix, result, seen);
		sortCompletion(result);
		LanguageService.tagResults(result, state);
		return completionResult(result, workspaceIndexIncomplete);
	}

	/** The token index of the `.` or `?.` the name being written at `position` follows, on its line or another, or -1. */
	static function dotBefore(service:LanguageService, state:ModuleState, position:Int):Int {
		var tokens = service.tokensOf(state),
			nameStart = position - LanguageService.identifierPrefix(state.source, position).byteLength(),
			low = 0,
			high = tokens.length;
		while (low < high) {
			var middle = (low + high) >>> 1;
			if (tokens.start(TokenId.ofRow(middle)) < nameStart)
				low = middle + 1;
			else
				high = middle;
		}
		var dot = low - 1;
		if (dot < 0 || tokens.end(TokenId.ofRow(dot)) > nameStart)
			return -1;
		return switch tokens.kind(TokenId.ofRow(dot)) {
			case Dot | QuestionDot: dot;
			default: -1;
		};
	}

	/**
	 * The type of the expression before the dot at `position` as the typer gave it: a call, an index, a member of a member, a
	 * construction or a literal, which no name looks up. Null for a name alone (a local, a field, a type), when the model is
	 * not of the current text, and when that expression did not type.
	 */
	static function typedReceiver(service:LanguageService, state:ModuleState,
			model:Null<compiler.semantic.SemanticModel>, position:Int):Null<CompilerType> {
		if (model == null || LanguageService.snapshotRevision(state) != state.revision)
			return null;
		var dot = dotBefore(service, state, position);
		if (dot < 1)
			return null;
		var tokens = service.tokensOf(state), last = dot - 1, first = receiverStart(tokens, last);
		// A name before a `.` is looked up by name, which also finds what a type's name stands for.
		if (first < 0 || (first == last && tokens.kind(TokenId.ofRow(first)) == Identifier
			&& tokens.kind(TokenId.ofRow(dot)) == Dot))
			return null;
		while (first <= last) {
			var types = model.index.typesAcross(tokens.start(TokenId.ofRow(first)), tokens.end(TokenId.ofRow(last)));
			if (types.length > 0)
				return spanType(types);
			// Parentheses that only group are no part of the span of what they hold.
			if (tokens.kind(TokenId.ofRow(first)) != LeftParen || tokens.kind(TokenId.ofRow(last)) != RightParen)
				break;
			first++;
			last--;
		}
		return null;
	}

	/**
	 * The type of the name `qualifier` before the dot, looked up where it is written: an arrow function's scope ends with its
	 * body, before the dot that is being typed after its parameter.
	 */
	static function receiverNameBeforeDot(service:LanguageService, state:ModuleState,
			model:compiler.semantic.SemanticModel, position:Int, qualifier:String):Null<CompilerType> {
		var dot = dotBefore(service, state, position);
		return dot < 1 ? null : model.index.completionContext(service.tokensOf(state)
			.end(TokenId.ofRow(dot - 1)), qualifier).receiver;
	}

	/**
	 * The type of the expression the types of one span (`SemanticIndex.typesAcross`) are of. The outermost comes first: a
	 * conversion, which is the source type of a generic's erased value, over what lowering wrote. The innermost is the
	 * expression's own where both are nominal, as the outer one is then what takes it (a subclass passed as its base).
	 */
	static function spanType(types:Array<CompilerType>):CompilerType {
		var outer:CompilerType = compiler.types.Monomorphs.follow(types[0]),
			inner:CompilerType = compiler.types.Monomorphs.follow(types[types.length - 1]);
		if (outer.match(TInstance(_, _, _)) && inner.match(TInstance(_, _, _)))
			return inner;
		for (type in types) {
			var followed = compiler.types.Monomorphs.follow(type);
			if (!followed.match(TDynamic))
				return followed;
		}
		return outer;
	}

	/** The first token of the postfix expression whose last token is `last`, or -1 when it is none. */
	static function receiverStart(tokens:TokenTable, last:Int):Int {
		var at = last;
		while (at >= 0) {
			switch tokens.kind(TokenId.ofRow(at)) {
				case RightParen | RightBracket:
					var open = openingToken(tokens, at);
					if (open <= 0)
						return open;
					switch tokens.kind(TokenId.ofRow(open - 1)) {
						// A call or an index of what comes before.
						case Identifier | RightParen | RightBracket | Greater:
							at = open - 1;
						default:
							return open;
					}
				case Greater:
					// The type arguments of a call or a construction.
					var depth = 1;
					while (depth > 0 && --at >= 0)
						switch tokens.kind(TokenId.ofRow(at)) {
							case Greater: depth++;
							case Less: depth--;
							default:
						}
					at--;
				case Identifier | This | StringLiteral:
					if (at == 0)
						return at;
					switch tokens.kind(TokenId.ofRow(at - 1)) {
						case Dot | QuestionDot: at -= 2;
						case New: return at - 1;
						default: return at;
					}
				default:
					return -1;
			}
		}
		return -1;
	}

	/** The `(` or `[` that the token `close` closes, or -1. */
	static function openingToken(tokens:TokenTable, close:Int):Int {
		var depth = 0, at = close;
		while (at >= 0) {
			switch tokens.kind(TokenId.ofRow(at)) {
				case RightParen | RightBracket: depth++;
				case LeftParen | LeftBracket:
					if (--depth == 0)
						return at;
				default:
			}
			at--;
		}
		return -1;
	}

	/** Whether the dot before `position` is one of an import's, or of a path naming a package or a module. */
	static function continuesPath(service:LanguageService, state:ModuleState, position:Int):Bool {
		var source = state.source, start = position;
		while (start > 0 && source.bytes.get(start - 1) != "\n".code)
			start--;
		var line = source.slice(start, position).trim();
		if ((line.startsWith("import ") || line.startsWith("using ")) && !line.contains(";"))
			return true;
		var path = LanguageService.memberQualifier(source, position, true);
		if (path == null || path.isEmpty())
			return false;
		var packagePrefix = path + ".";
		for (module in service.compiler.modules)
			if (module.name == path || module.name.startsWith(packagePrefix))
				return true;
		return false;
	}

	public static function resolveCompletion(service:LanguageService, path:String, identity:String, revision:Int,
			?importPath:String):Null<ResolvedCompletion> {
		var state = service.stateFor(path);
		if (state == null || state.revision != revision)
			return null;
		if (identity.startsWith("stdlib|")) {
			var modulePath = CodeActionText.substring(identity, "stdlib|".byteLength());
			var edits:Array<TextEdit> = [],
				edit = importPath == null ? null : importEdit(service, state, importPath);
			if (edit != null)
				edits.push(edit);
			return {
				detail: 'import $modulePath',
				documentation: 'Standard library module `$modulePath`',
				edits: edits
			};
		}
		if (identity.startsWith("workspace|")) {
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
			detail: signature == null ? resolved.symbol.name + ":" + '${resolved.symbol.kind}' : signature.label,
			documentation: documentation.markdown.isEmpty()
				? "Declared in " + resolved.state.source.path : documentation.markdown,
			edits: edits
		};
	}

	static function completionDeclarationKind(kind:DeclarationKind):String
		return switch kind {
			case DeclarationKind.Alias: "type";
			case DeclarationKind.EnumCase: "enumCase";
			default: ValueText.of(kind);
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
					visited = visitedClasses ?? [];
				if (visited.exists(name))
					return;
				visited.set(name, true);
				eachClass(service, name, (state, ast, classDecl) -> {
					addClassMembers(state, ast, classDecl, false, prefix, result, seen);
					if (classDecl.base != null)
						addInstanceMembers(service, TInstance(Class,
							DeclarationId.of(ModuleCanonicalizer.astTypeName(classDecl.base)),
							[]), prefix, result, seen, visited);
				});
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
				for (module in BuiltinMethods.modulesOf("String"))
					addBuiltinMethods(service, module, type, prefix, result, seen);
			default:
		}
	}

	/** Gives `found` each declaration of the class `name`: its module's, else whichever modules declare one of that name. */
	static function eachClass(service:LanguageService, name:String,
			found:(ModuleState, compiler.syntax.Ast.AstProgram, compiler.syntax.Ast.AstClass) -> Void):Void {
		var any = false, written = name;
		function inspect(state:ModuleState):Void {
			var ast = LanguageService.effectiveAst(state);
			if (ast != null)
				for (classDecl in ast.classes)
					if (classDecl.name == written
						|| ModuleCanonicalizer.typePath(state.name, ast.packageName, classDecl.name,
						classDecl.visibility) == name) {
						any = true;
						found(state, ast, classDecl);
					}
		}
		var direct = service.compiler.modules.get(name);
		if (direct != null)
			inspect(direct);
		if (!any) {
			var split = name.splitOnceLast(".");
			if (split != null && !split.before.isEmpty()) {
				var parentMod = service.compiler.modules.get(split.before);
				if (parentMod != null && parentMod != direct) {
					inspect(parentMod);
					// A type a module declares beside the one of its name is also written `Module.Type`.
					if (!any) {
						written = split.after;
						inspect(parentMod);
						written = name;
					}
				}
			}
		}
		if (!any)
			for (state in service.compiler.modules)
				inspect(state);
	}

	/**
	 * The type of the field `name` that the class whose function holds `position` inherits: the nearest superclass declaring
	 * that name decides, and one declaring a method of it gives none. Each class is visited once, as a program that does not
	 * type may extend itself.
	 */
	static function inheritedFieldType(service:LanguageService, model:compiler.semantic.SemanticModel, position:Int,
			name:String):Null<CompilerType> {
		var className = model.index.classAt(position),
			visited:Map<String, Bool> = [],
			result:Null<CompilerType> = null,
			declared = false;
		while (className != null && !declared && !visited.exists(className)) {
			visited.set(className, true);
			var next:Null<String> = null;
			eachClass(service, className, (state, ast, classDecl) -> {
				if (declared)
					return;
				var base = classDecl.base;
				if (base != null)
					next = ModuleCanonicalizer.astTypeName(base);
				if (classDecl.methods.exists(method -> method.name == name)) {
					declared = true;
					return;
				}
				for (field in classDecl.fields)
					if (field.name == name && !field.isStatic) {
						declared = true;
						var owner = service.modelOf(state);
						if (owner != null)
							result = owner.index.memberType(classDecl.name, name) ?? owner.index
								.memberType(ModuleCanonicalizer.typePath(state.name, ast.packageName, classDecl.name,
								classDecl.visibility), name);
						return;
					}
			});
			className = next;
		}
		return result;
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
						&& (prefix.isEmpty() || method.name.startsWith(prefix))) {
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
			if (field.isStatic == isStatic && (prefix.isEmpty() || field.name.startsWith(prefix)))
				addMember(field.name, "field",
					'${field.name}:${LanguageService.fieldTypeText(state, ast, declaration.name, field)}',
					prefix, result, seen);
		for (method in declaration.methods)
			if (method.isStatic == isStatic && (prefix.isEmpty() || method.name.startsWith(prefix)))
				addMember(method.name, "method", LanguageService.methodDetail(state, ast, declaration.name, method),
					prefix, result, seen);
	}

	/** An enum's static members, or a value's per-case constants and instance methods; never a constant's getter. */
	static function addEnumMembers(state:ModuleState, ast:compiler.syntax.Ast.AstProgram,
			declaration:compiler.syntax.Ast.AstEnum, isStatic:Bool, prefix:String, result:Array<CompletionItem>,
			seen:Map<String, Bool>):Void {
		if (!isStatic)
			for (constant in declaration.constants ?? [])
				if (prefix.isEmpty() || constant.name.startsWith(prefix))
					addMember(constant.name, "field", '${constant.name}:${LanguageService.typeName(constant.type)}',
						prefix, result, seen);
		for (method in declaration.methods ?? [])
			if (method.isStatic == isStatic && !EnumConstants.isGetter(method.name)
				&& (prefix.isEmpty() || method.name.startsWith(prefix)))
				addMember(method.name, "method", LanguageService.methodDetail(state, ast, declaration.name, method),
					prefix, result, seen);
	}

	/** The functions of a module and the types it declares beside the one of its name, which follow its name and a dot. */
	static function addModuleMembers(state:ModuleState, ast:compiler.syntax.Ast.AstProgram, own:Bool, prefix:String,
			result:Array<CompletionItem>, seen:Map<String, Bool>):Void {
		var main = LanguageService.sourceName(state.name);
		inline function type(name:String, kind:String):Void
			if (LanguageService.sourceName(name) != main && (prefix.isEmpty() || name.startsWith(prefix)))
				addMember(name, kind, '$kind $name', prefix, result, seen);
		for (fn in ast.functions)
			if ((own || fn.visibility.reachable(true)) && (prefix.isEmpty() || fn.name.startsWith(prefix)))
				addMember(fn.name, "function", LanguageService.methodDetail(state, ast, null, fn), prefix, result, seen,
					2, fn.name + "(");
		for (field in ast.fields ?? [])
			if ((own || field.visibility.reachable(true)) && (prefix.isEmpty() || field.name.startsWith(prefix)))
				addMember(field.name, "field", '${field.name}:${LanguageService.typeName(field.type)}', prefix, result,
					seen);
		for (classDecl in ast.classes)
			type(classDecl.name, classDecl.isStruct == true ? "struct" : "class");
		for (enumDecl in ast.enums)
			type(enumDecl.name, "enum");
		for (interfaceDecl in ast.interfaces)
			type(interfaceDecl.name, "interface");
		for (alias in ast.aliases)
			type(alias.name, "type");
	}

	/** Adds matching document declarations to completion without formatting details for non-matching names. */
	static function addDocumentCompletionSymbols(state:ModuleState, ast:compiler.syntax.Ast.AstProgram, prefix:String,
			result:Array<CompletionItem>, seen:Map<String, Bool>):Void {
		inline function matches(name:String):Bool
			return prefix.isEmpty() || name.startsWith(prefix);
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
		if ((prefix.isEmpty() || label.startsWith(prefix)) && !seen.exists(label)) {
			seen.set(label, true);
			result.push({
				label: label,
				kind: kind,
				detail: detail,
				sortText: '$rank' + "_" + label,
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
			currentPackage = ast.packageName == null ? "" : '${ast.packageName}';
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
		result.sort((left, right) -> std.Comparison.compare(left.sortText, right.sortText));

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
	/** Returns stdlib module paths (e.g. `std.fs.Files`) whose file name matches `name`. */
	public static function stdlibModulePaths(stdlib:String, name:String):Array<String> {
		var result:Array<String> = [];
		#if !wasm
		var target = name + ".hx";
		function walk(dir:String, prefix:String):Void {
			var entries = try compiler.core.DiskFiles.readDirectory(dir) catch (_:Exception) {
				return;
			}
			if (entries == null) return;
			for (entry in entries) {
				var full = compiler.core.Paths.join([dir, entry]);
				if (entry == target)
					result.push(prefix.isEmpty() ? name : prefix + "." + name);
				else if (!entry.contains(".") && compiler.core.DiskFiles.isDirectory(full))
					walk(full, prefix.isEmpty() ? entry : prefix + "." + entry);
			}
		}
		walk(stdlib, "");
		#end
		return result;
	}

	static function addStdlibImportCompletions(service:LanguageService, state:ModuleState,
			ast:Null<compiler.syntax.Ast.AstProgram>,
			prefix:String, result:Array<CompletionItem>, seen:Map<String, Bool>):Void {
		if (prefix.byteLength() < 2)
			return;
		var imported:Map<String, Bool> = [];
		if (ast != null)
			for (imp in ast.imports)
				imported.set(imp.path, true);
		var currentPkg = ast == null || ast.packageName == null ? "" : '${ast.packageName}';
		var entries:Array<{name:String, path:String}> = [];
		#if !wasm
		collectStdlibModules(service.stdlib, "", entries);
		#end
		for (entry in entries) {
			if (!entry.name.startsWith(prefix) || seen.exists(entry.name))
				continue;
			if (imported.exists(entry.path) || entry.path == state.name)
				continue;
			var dot = CodeActionText.findLast(entry.path, ".");
			var pkg = dot <= 0 ? "" : CodeActionText.substring(entry.path, 0, dot);
			if (pkg == currentPkg)
				continue;
			var detail = !pkg.isEmpty() ? '${entry.name} ($pkg)' : entry.name;
			addMember(entry.name, "type", detail, prefix, result, seen, 5, null, "stdlib|" + entry.path, entry.path);
		}
	}

	#if !wasm
	static function collectStdlibModules(dir:String, pkgPrefix:String,
			out:Array<{name:String, path:String}>):Void {
		var entries:Null<Array<String>> = try compiler.core.DiskFiles.readDirectory(dir) catch (_:Exception) null;
		if (entries == null)
			return;
		for (entry in entries) {
			var full = compiler.core.Paths.join([dir, entry]);
			if (entry.endsWith(".hx") && entry != "import.hx") {
				var modName = entry.removeSuffix(".hx");
				var modPath = pkgPrefix.isEmpty() ? modName : pkgPrefix + "." + modName;
				out.push({name: modName, path: modPath});
			} else if (!entry.contains(".") && compiler.core.DiskFiles.isDirectory(full)) {
				collectStdlibModules(full, pkgPrefix.isEmpty() ? entry : pkgPrefix + "." + entry, out);
			}
		}
	}
	#end

}
