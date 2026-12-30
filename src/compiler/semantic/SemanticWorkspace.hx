package compiler.semantic;

import compiler.core.InternalError;
import compiler.core.QualifiedName;
import compiler.core.CancellationToken;
import compiler.core.Source.SourceSpan;
import compiler.modules.ModuleState;
import compiler.semantic.SemanticIndex.IndexedSemanticSymbol;
import compiler.semantic.SemanticIndex.SemanticCallEdge;
import compiler.semantic.SemanticIndex.SemanticSignatureInfo;
import compiler.semantic.SemanticIndex.SemanticSymbolId;
import compiler.types.DeclarationIndex.DeclarationKind;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import runtime.ValueText;

/** A declaration resolved against the effective snapshots of a module workspace. */
typedef WorkspaceDeclaration = {
	final state:ModuleState;
	final key:String;
	final span:SourceSpan;
}

typedef ImportableSymbol = {
	final state:ModuleState;
	final symbol:IndexedSemanticSymbol;
	final importPath:String;
}

/** A lookup either identifies one declaration, no declaration, or an ambiguous set. */
enum WorkspaceResolution {
	Resolved(declaration:WorkspaceDeclaration);
	Ambiguous(declarations:Array<WorkspaceDeclaration>);
	Missing;
}

/** The symbols one name stands for, each with how many modules' entries gave it. */
private class NameCandidates {
	public var first:SemanticSymbolId;
	public var count = 1;

	/** The other ids of the name: a name with any resolves to none. */
	public var others:Null<Map<String, {id:SemanticSymbolId, count:Int}>> = null;

	public function new(first:SemanticSymbolId)
		this.first = first;

	public function add(id:SemanticSymbolId):Void {
		if (id == first) {
			count++;
			return;
		}
		var rest = others;
		if (rest == null)
			others = rest = [];
		var found = rest.get(id);
		if (found == null)
			rest.set(id, {id: id, count: 1});
		else
			found.count++;
	}

	/** Takes back one entry of `id`; returns whether the name has none left. */
	public function remove(id:SemanticSymbolId):Bool {
		var rest = others;
		if (id == first) {
			if (--count > 0)
				return false;
			if (rest == null)
				return true;
			for (key => candidate in rest) {
				first = candidate.id;
				count = candidate.count;
				rest.remove(key);
				break;
			}
		} else if (rest != null) {
			var found = rest.get(id);
			if (found != null && --found.count == 0)
				rest.remove(id);
		}
		if (rest != null && !rest.keys().hasNext())
			others = null;
		return false;
	}

	public function resolved():Null<SemanticSymbolId>
		return others == null ? first : null;
}

/**
 * The names the modules' models give, kept up to date module by module. A session's copy of its state, made for each build, holds
 * the same ones: a workspace reads them only once they are its own (`owner`), reconciled with its modules first.
 */
class NameIndexes {
	public final symbols:Map<String, NameCandidates> = [];
	public final types:Map<String, NameCandidates> = [];

	/** By enum name, as written or qualified by its package, the symbols of each case by index: one when the case resolves. */
	public final enumCases:Map<String, Array<Array<SemanticSymbolId>>> = [];

	/**
	 * The model whose names the maps hold for each module, by module name. Its names are read again to take them back: a model's
	 * declarations stay as they are once made (the symbols of locals, added as bodies are indexed, are in no map).
	 */
	public final modules:Map<String, SemanticModel> = [];

	/** The workspace that last reconciled them with its modules. */
	public var owner:Null<SemanticWorkspace> = null;

	public function new() {}
}

/**
 * Shared cross-module name and member resolution over current or last-good models. In a session whose builds make no models, those
 * an editor's query reads are made on demand (`EditorModels`): what it scans of every module, of its declarations only.
 */
class SemanticWorkspace {
	var cachedOrderedStates:Null<Array<ModuleState>> = null;
	var cachedPackageImportables:Null<Array<ImportableSymbol>> = null;
	final modules:Map<String, ModuleState>;

	/** The models made on demand for modules that have none of their own, or null where every module has one (the editor's). */
	final editorModels:Null<EditorModels>;

	/** The program the session last typed, whose fields' initializers an editor model indexes (`EditorModels.typed`). */
	final lastTypedProgram:() -> Null<compiler.types.TypedAst.TypedProgram>;
	/** The name indexes, which the session's copies of its state share. */
	public final nameIndexes:NameIndexes;

	var resolutionIndexesValid = false;

	public function new(modules:Map<String, ModuleState>, ?editorModels:EditorModels,
			?lastTypedProgram:() -> Null<compiler.types.TypedAst.TypedProgram>, ?nameIndexes:NameIndexes) {
		this.nameIndexes = nameIndexes ?? new NameIndexes();
		this.modules = modules;
		this.editorModels = editorModels;
		this.lastTypedProgram = lastTypedProgram ?? () -> null;
	}

	/** The program the session last typed (`SessionState.lastTypedProgram`), or null. */
	public function typedProgram():Null<compiler.types.TypedAst.TypedProgram>
		return lastTypedProgram();

	/**
	 * `state`'s model with its tokens, for a query in the module: its own, or one made on demand (`EditorModels.full`); null
	 * when it has none and models are not made on demand.
	 */
	public function queriedModel(state:ModuleState, ?token:CancellationToken):Null<SemanticModel> {
		var own = ownModel(state), editor = editorModels;
		return own != null || editor == null ? own : editor.full(state, this, token);
	}

	/** The typed function `name` the model made on demand for `state` reads (`EditorModels.body`), or null. */
	public function editorBody(state:ModuleState, name:String):Null<compiler.types.TypedAst.TypedFunction> {
		var editor = editorModels;
		return editor == null ? null : editor.body(state, name);
	}

	/** The typed bodies `state`'s model made on demand has not indexed yet (`EditorModels.unindexedBodies`), or null. */
	public function unindexedEditorBodies(state:ModuleState):Null<Map<String, Bool>> {
		var editor = editorModels;
		return editor == null || ownModel(state) != null ? null : editor.unindexedBodies(state);
	}

	public function global(from:ModuleState, name:String):Null<WorkspaceDeclaration> {
		return switch globalResolution(from, name) {
			case Resolved(declaration): declaration;
			case Ambiguous(_), Missing: null;
		};
	}

	public function globalResolution(from:ModuleState, name:String):WorkspaceResolution {
		var local = declarationsIn(from, name);
		if (local.length == 1)
			return Resolved(local[0]);
		if (local.length > 1)
			return Ambiguous(local);
		var matches:Array<WorkspaceDeclaration> = [];
		for (dependency in from.dependencies) {
			var state = modules.get(dependency);
			if (state != null) {
				for (declaration in declarationsIn(state, name))
					if (!contains(matches, declaration))
						matches.push(declaration);
			}
		}
		return matches.length == 0 ? Missing : matches.length == 1 ? Resolved(matches[0]) : Ambiguous(matches);
	}

	public function member(type:CompilerType, name:String):Null<WorkspaceDeclaration>
		return memberInner(type, name, []);

	public function resolveSymbolId(name:String):Null<SemanticSymbolId> {
		ensureResolutionIndexes();
		return nameIndexes.symbols.get(name)?.resolved();
	}

	public function resolveTypeSymbolId(name:String):Null<SemanticSymbolId> {
		ensureResolutionIndexes();
		return nameIndexes.types.get(name)?.resolved();
	}

	/** Brings the indexes up to the modules' models: only the modules added, removed or modelled anew since are read again. */
	function ensureResolutionIndexes():Void {
		if (resolutionIndexesValid && nameIndexes.owner == this)
			return;
		for (name in [for (name in nameIndexes.modules.keys()) name])
			if (!modules.exists(name))
				dropModule(name);
		for (name => state in modules) {
			var model = effectiveModel(state);
			if (nameIndexes.modules.get(name) == model)
				continue;
			dropModule(name);
			if (model != null) {
				indexNames(name, model, true);
				nameIndexes.modules.set(name, model);
			}
		}
		resolutionIndexesValid = true;
		nameIndexes.owner = this;
	}

	function dropModule(moduleName:String):Void {
		var model = nameIndexes.modules.get(moduleName);
		if (model == null)
			return;
		indexNames(moduleName, model, false);
		nameIndexes.modules.remove(moduleName);
	}

	/** Puts the names `model` of module `moduleName` gives into the maps, or takes them back. */
	function indexNames(moduleName:String, model:SemanticModel, adding:Bool):Void {
		var packagePrefix = model.program.packageName == null ? "" : ValueText.of(model.program.packageName) + ".";
		if (model.program.enums.length > 0)
			indexEnumCases(model, packagePrefix, adding);
		// The declarations, not the model's index: indexing every module of a program to name its symbols cost a third of an
		// editor's first analysis after typing. The index adds only locals to them, which nothing outside their function names.
		for (declaration in model.declarations.symbols) {
			var id = new SemanticSymbolId(moduleName, declaration.id), name = declaration.name;
			indexName(nameIndexes.symbols, name, id, adding);
			indexName(nameIndexes.symbols, moduleName + "." + name, id, adding);
			if (packagePrefix != "")
				indexName(nameIndexes.symbols, packagePrefix + name, id, adding);
			if (isTypeKind(declaration.kind)) {
				indexName(nameIndexes.types, name, id, adding);
				indexName(nameIndexes.types, moduleName + "." + name, id, adding);
				if (packagePrefix != "")
					indexName(nameIndexes.types, packagePrefix + name, id, adding);
			}
		}
	}

	static function indexName(index:Map<String, NameCandidates>, name:String, id:SemanticSymbolId, adding:Bool):Void {
		var candidates = index.get(name);
		if (!adding) {
			if (candidates != null && candidates.remove(id))
				index.remove(name);
		} else if (candidates == null)
			index.set(name, new NameCandidates(id));
		else
			candidates.add(id);
	}

	/** Throws where the indexes, kept up to date module by module, differ from indexes made afresh (`--check-reuse`). */
	public function checkResolutionIndexes():Void {
		var fresh = new SemanticWorkspace(modules, editorModels, lastTypedProgram);
		ensureResolutionIndexes();
		fresh.ensureResolutionIndexes();
		compareNames("symbol", nameIndexes.symbols, fresh.nameIndexes.symbols);
		compareNames("type", nameIndexes.types, fresh.nameIndexes.types);
		for (names in [nameIndexes.enumCases, fresh.nameIndexes.enumCases])
			for (name => cases in names)
				for (index in 0...cases.length)
					if (resolveEnumCaseId(name, index) != fresh.resolveEnumCaseId(name, index))
						throw new InternalError('--check-reuse: the kept index of enum case $name#$index differs from a fresh one');
	}

	static function compareNames(kind:String, kept:Map<String, NameCandidates>,
			fresh:Map<String, NameCandidates>):Void {
		for (name => candidates in fresh) {
			var held = kept.get(name);
			if (held == null || held.resolved() != candidates.resolved())
				throw new InternalError('--check-reuse: the kept $kind name index differs from a fresh one at $name');
		}
		for (name in kept.keys())
			if (!fresh.exists(name))
				throw new InternalError('--check-reuse: the kept $kind name index holds $name, which no module gives');
	}

	static function isTypeKind(kind:DeclarationKind):Bool
		return kind == DeclarationKind.Alias || kind == DeclarationKind.Enum || kind == DeclarationKind.Abstract
			|| kind == DeclarationKind.Interface
			|| kind == DeclarationKind.Class;

	public function resolveEnumCaseId(enumName:String, index:Int):Null<SemanticSymbolId> {
		if (index < 0)
			return null;
		ensureResolutionIndexes();
		var cases = nameIndexes.enumCases.get(enumName),
			matches = cases == null || index >= cases.length ? null : cases[index];
		return matches != null && matches.length == 1 ? matches[0] : null;
	}

	function indexEnumCases(model:SemanticModel, packagePrefix:String, adding:Bool):Void {
		var byName:Map<String, Array<SemanticSymbolId>> = [];
		for (symbol in model.declarations.symbols) {
			var id = new SemanticSymbolId(model.module, symbol.id), named = byName.get(symbol.name);
			if (named == null)
				byName.set(symbol.name, [id]);
			else
				named.push(id);
		}
		for (declaration in model.program.enums) {
			var names = packagePrefix == "" ? [declaration.name] : [declaration.name, packagePrefix + declaration.name];
			for (name in names) {
				var cases = nameIndexes.enumCases.get(name);
				if (cases == null) {
					cases = [];
					nameIndexes.enumCases.set(name, cases);
				}
				for (index in 0...declaration.cases.length) {
					if (cases.length <= index)
						cases.push([]);
					var symbols = byName.get(declaration.name + "." + declaration.cases[index].name);
					if (symbols != null)
						for (id in symbols)
							if (adding)
								cases[index].push(id);
							else
								cases[index].remove(id);
				}
			}
		}
	}

	/** The next resolution reads again the modules whose models changed. */
	public function invalidateResolutionCache():Void
		resolutionIndexesValid = false;

	/** Swaps a replaced `ModuleState` inside `cachedOrderedStates` after a body-only update without rebuilding resolution indexes. */
	public function replaceModuleState(oldState:ModuleState, newState:ModuleState):Void {
		var ordered = cachedOrderedStates;
		if (ordered != null)
			for (index in 0...ordered.length)
				if (ordered[index] == oldState) {
					ordered[index] = newState;
					break;
				}
		if (oldState.packageCode || newState.packageCode)
			cachedPackageImportables = null;
	}

	/** The symbol `id`, with the module that declares it and that module's index. */
	public function indexedSymbol(id:SemanticSymbolId):Null<{
		state:ModuleState,
		symbol:IndexedSemanticSymbol,
		index:SemanticIndex
	}> {
		// A symbol's id starts with its module's name (`SemanticSymbolId`): that module is read first, so a query reads one model.
		var owner = ownerOf(id),
			model = owner == null ? null : effectiveModel(owner),
			symbol = model == null ? null : model.index.symbol(id);
		if (owner != null && model != null && symbol != null)
			return {state: owner, symbol: symbol, index: model.index};
		for (state in orderedStates()) {
			var model = effectiveModel(state),
				symbol = model == null ? null : model.index.symbol(id);
			if (model != null && symbol != null)
				return {state: state, symbol: symbol, index: model.index};
		}
		return null;
	}

	public function indexedSignature(id:SemanticSymbolId):Null<SemanticSignatureInfo> {
		// Its module's model holds what typing gave it: in a model made on demand, indexed when first asked (`EditorModels.typed`).
		var owner = ownerOf(id), editor = editorModels;
		if (owner != null) {
			var own = ownModel(owner),
				model = own != null || editor == null ? own : editor.typed(owner, this),
				signature = model == null ? null : model.index.signature(id);
			if (signature != null)
				return signature;
		}
		for (state in orderedStates()) {
			var model = effectiveModel(state),
				signature = model == null ? null : model.index.signature(id);
			if (signature != null)
				return signature;
		}
		return null;
	}

	public function indexedLocations(id:SemanticSymbolId, ?token:CancellationToken):Array<{
		state:ModuleState,
		span:SourceSpan
	}> {
		var result = [];
		for (state in orderedStates()) {
			if (token != null)
				token.check();
			var model = effectiveModel(state);
			if (model != null)
				for (span in model.index.locations(id))
					result.push({state: state, span: span});
		}
		return result;
	}

	public function indexedCalls(?token:CancellationToken):Array<{state:ModuleState, edge:SemanticCallEdge}> {
		var result = [];
		for (state in orderedStates()) {
			if (token != null)
				token.check();
			var model = effectiveModel(state);
			if (model != null)
				for (edge in model.index.calls())
					result.push({state: state, edge: edge});
		}
		return result;
	}

	/** Direct nominal parents of a class or interface declaration. */
	public function directTypeSupertypes(id:SemanticSymbolId, ?token:CancellationToken):Array<SemanticSymbolId> {
		var resolved = indexedSymbol(id), result:Array<SemanticSymbolId> = [];
		if (resolved == null || !isTypeKind(resolved.symbol.kind))
			return result;
		var model = effectiveModel(resolved.state),
			parents:Array<compiler.syntax.Ast.AstType> = [];
		if (model == null)
			return result;
		for (decl in model.program.classes)
			if (sameSpan(decl.span, resolved.symbol.declaration)) {
				if (decl.base != null)
					parents.push(decl.base);
				parents = parents.concat(decl.interfaces);
			}
		for (decl in model.program.interfaces)
			if (sameSpan(decl.span, resolved.symbol.declaration))
				parents = parents.concat(decl.bases);
		for (parent in parents) {
			if (token != null)
				token.check();
			var declaration = global(resolved.state, ModuleCanonicalizer.astTypeName(parent)),
				symbol = declaration == null ? null : symbolFor(declaration);
			if (symbol != null)
				addTypeIdentity(result, symbol.id);
		}
		result.sort((left, right) -> std.Comparison.compare(ValueText.of(left), ValueText.of(right)));
		return result;
	}

	/** Direct nominal children of a class or interface declaration. */
	public function directTypeSubtypes(id:SemanticSymbolId, ?token:CancellationToken):Array<SemanticSymbolId> {
		var resolved = indexedSymbol(id), result:Array<SemanticSymbolId> = [];
		if (resolved == null || !isTypeKind(resolved.symbol.kind))
			return result;
		for (state in orderedStates()) {
			if (token != null)
				token.check();
			var model = effectiveModel(state);
			if (model == null)
				continue;
			for (decl in model.program.classes) {
				var parents = decl.interfaces.copy();
				if (decl.base != null)
					parents.push(decl.base);
				if (hasDirectParent(state, parents, id)) {
					var symbol = symbolAt(model, decl.span);
					if (symbol != null)
						addTypeIdentity(result, symbol.id);
				}
			}
			for (decl in model.program.interfaces)
				if (hasDirectParent(state, decl.bases, id)) {
					var symbol = symbolAt(model, decl.span);
					if (symbol != null)
						addTypeIdentity(result, symbol.id);
				}
		}
		result.sort((left, right) -> std.Comparison.compare(ValueText.of(left), ValueText.of(right)));
		return result;
	}

	function hasDirectParent(state:ModuleState, parents:Array<compiler.syntax.Ast.AstType>,
			target:SemanticSymbolId):Bool {
		for (parent in parents) {
			var declaration = global(state, ModuleCanonicalizer.astTypeName(parent)),
				symbol = declaration == null ? null : symbolFor(declaration);
			if (symbol != null && symbol.id == target)
				return true;
		}
		return false;
	}

	function symbolFor(declaration:WorkspaceDeclaration):Null<IndexedSemanticSymbol> {
		var model = effectiveModel(declaration.state);
		return model == null ? null : symbolAt(model, declaration.span);
	}

	static function symbolAt(model:SemanticModel, span:SourceSpan):Null<IndexedSemanticSymbol> {
		for (symbol in model.index.symbols)
			if (sameSpan(symbol.declaration, span) && isTypeKind(symbol.kind))
				return symbol;
		return null;
	}

	static function addTypeIdentity(result:Array<SemanticSymbolId>, identity:SemanticSymbolId):Void {
		for (existing in result)
			if (existing == identity)
				return;
		result.push(identity);
	}

	public function implementations(id:SemanticSymbolId, ?token:CancellationToken):Array<WorkspaceDeclaration> {
		var resolved = indexedSymbol(id);
		if (resolved == null)
			return [];
		var owner:Null<String> = null,
			member:Null<String> = null,
			targetIsType = false;
		for (state in orderedStates()) {
			var model = effectiveModel(state);
			if (model == null)
				continue;
			for (decl in model.program.classes)
				if (sameSpan(decl.span, resolved.symbol.declaration)) {
					owner = qualifiedType(state, model, decl.name, decl.visibility);
					targetIsType = true;
				} else
					for (method in decl.methods)
						if (sameSpan(method.span, resolved.symbol.declaration)) {
							owner = qualifiedType(state, model, decl.name, decl.visibility);
							member = method.name;
						}
			for (decl in model.program.interfaces)
				if (sameSpan(decl.span, resolved.symbol.declaration)) {
					owner = qualifiedType(state, model, decl.name, decl.visibility);
					targetIsType = true;
				} else
					for (method in decl.methods)
						if (sameSpan(method.span, resolved.symbol.declaration)) {
							owner = qualifiedType(state, model, decl.name, decl.visibility);
							member = method.name;
						}
		}
		if (owner == null)
			return [];
		var result:Array<WorkspaceDeclaration> = [],
			seen:Map<String, Bool> = [];
		for (state in orderedStates()) {
			if (token != null)
				token.check();
			var model = effectiveModel(state);
			if (model == null)
				continue;
			for (decl in model.program.classes) {
				var identity = qualifiedType(state, model, decl.name, decl.visibility);
				if (identity == owner || !inheritsFrom(identity, owner, []))
					continue;
				if (targetIsType)
					addImplementation(result, seen, state, 'class:${decl.name}', decl.span);
				else
					for (method in decl.methods)
						if (method.name == member)
							addImplementation(result, seen, state, 'class:${decl.name}:method:$member', method.span);
			}
		}
		result.sort((left, right) -> {
			var path = std.Comparison.compare(left.span.file.path, right.span.file.path);
			return path == 0 ? left.span.start - right.span.start : path;
		});
		return result;
	}

	function inheritsFrom(candidate:String, target:String, visiting:Map<String, Bool>):Bool {
		if (candidate == target)
			return true;
		if (visiting.exists(candidate))
			return false;
		visiting.set(candidate, true);
		for (state in orderedStates()) {
			var model = effectiveModel(state);
			if (model == null)
				continue;
			for (decl in model.program.classes)
				if (qualifiedType(state, model, decl.name, decl.visibility) == candidate) {
					var parents = decl.interfaces.copy();
					if (decl.base != null)
						parents.push(decl.base);
					for (parent in parents) {
						var name = ModuleCanonicalizer.astTypeName(parent);
						if (typeNameMatches(name, target)
							|| inheritsFrom(resolveTypeIdentity(state, name), target, visiting))
							return true;
					}
				}
			for (decl in model.program.interfaces)
				if (qualifiedType(state, model, decl.name, decl.visibility) == candidate)
					for (base in decl.bases) {
						var name = ModuleCanonicalizer.astTypeName(base);
						if (typeNameMatches(name, target)
							|| inheritsFrom(resolveTypeIdentity(state, name), target, visiting))
							return true;
					}
		}
		return false;
	}

	function resolveTypeIdentity(from:ModuleState, name:String):String {
		var declaration = global(from, name);
		if (declaration == null)
			return name;
		var model = effectiveModel(declaration.state);
		if (model == null)
			return name;
		for (decl in model.program.classes)
			if (decl.span.start == declaration.span.start && decl.span.end == declaration.span.end)
				return qualifiedType(declaration.state, model, decl.name, decl.visibility);
		for (decl in model.program.interfaces)
			if (decl.span.start == declaration.span.start && decl.span.end == declaration.span.end)
				return qualifiedType(declaration.state, model, decl.name, decl.visibility);
		return name;
	}

	static function qualifiedType(state:ModuleState, model:SemanticModel, name:String,
			visibility:compiler.syntax.Ast.AstVisibility):String
		return ModuleCanonicalizer.typePath(state.name, model.program.packageName, name, visibility);

	static function typeNameMatches(name:String, target:String):Bool
		return name == target || name == QualifiedName.last(target);

	static function sameSpan(left:SourceSpan, right:SourceSpan):Bool
		return left.file.path == right.file.path && left.start == right.start && left.end == right.end;

	static function addImplementation(result:Array<WorkspaceDeclaration>, seen:Map<String, Bool>, state:ModuleState,
			key:String, span:SourceSpan):Void {
		var identity = span.file.path + ":" + span.start + ":" + span.end;
		if (!seen.exists(identity)) {
			seen.set(identity, true);
			result.push({state: state, key: key, span: span});
		}
	}

	public function visibleSymbols(from:ModuleState, ?token:CancellationToken):Array<IndexedSemanticSymbol> {
		var visibleModules = [from.name => true],
			result:Array<IndexedSemanticSymbol> = [],
			seen:Map<String, Bool> = [];
		for (dependency in from.dependencies)
			visibleModules.set(dependency, true);
		var names = [for (name in visibleModules.keys()) name];
		std.Comparison.sort(names);
		for (name in names) {
			if (token != null)
				token.check();
			var state = modules.get(name);
			if (state == null)
				continue;
			var model = effectiveModel(state);
			if (model != null)
				for (symbol in model.index.symbols)
					if (!seen.exists(symbol.id)) {
						seen.set(symbol.id, true);
						result.push(symbol);
					}
		}
		result.sort((left, right) -> std.Comparison.compare(left.name, right.name));
		return result;
	}

	/** Unique top-level declarations outside the current module's visibility set. */
	public function importableSymbols(from:ModuleState, ?token:CancellationToken):Array<ImportableSymbol> {
		var visible:Map<String, Bool> = [from.name => true],
			byName:Map<String, Array<ImportableSymbol>> = [];
		for (dependency in from.dependencies)
			visible.set(dependency, true);
		for (state in orderedStates()) {
			if (token != null)
				token.check();
			if (visible.exists(state.name))
				continue;
			var model = effectiveModel(state);
			if (model == null)
				continue;
			var moduleShort = compiler.core.QualifiedName.last(state.name);
			for (symbol in model.index.symbols)
				if (!symbol.name.contains(".")
					&& (isTypeKind(symbol.kind) || symbol.kind == DeclarationKind.Function)) {
					var matches = byName.get(symbol.name);
					if (matches == null)
						byName.set(symbol.name, matches = []);
					var importPath = symbol.name == moduleShort ? state.name : state.name + "." + symbol.name;
					matches.push({state: state, symbol: symbol, importPath: importPath});
				}
		}
		var result:Array<ImportableSymbol> = [];
		for (matches in byName)
			if (matches.length == 1)
				result.push(matches[0]);
		result.sort((left, right) -> std.Comparison.compare(left.symbol.name, right.symbol.name));
		return result;
	}

	public function enumCases(type:CompilerType, ?token:CancellationToken):Array<IndexedSemanticSymbol> {
		var enumName = switch type {
			case TNullable(element): return enumCases(element, token);
			case TInstance(NominalKind.Enum, name, _): name.name;
			default: return [];
		};
		var result:Array<IndexedSemanticSymbol> = [];
		for (state in orderedStates()) {
			if (token != null)
				token.check();
			var model = effectiveModel(state);
			if (model == null)
				continue;
			var packagePrefix = model.program.packageName == null ? "" : ValueText.of(model.program.packageName) + ".";
			for (symbol in model.index.symbols)
				if (symbol.kind == DeclarationKind.EnumCase) {
					var separator = symbol.name.findLast("."),
						owner = separator == null ? "" : symbol.name.slice(symbol.name.startIndex(), separator);
					if (owner == enumName || packagePrefix + owner == enumName)
						result.push(symbol);
				}
		}
		result.sort((left, right) -> std.Comparison.compare(left.name, right.name));
		return result;
	}

	function memberInner(type:CompilerType, name:String, visiting:Map<String, Bool>):Null<WorkspaceDeclaration> {
		return switch type {
			case TNullable(element): memberInner(element, name, visiting);
			case TInstance(kind, declaration, _):
				switch kind {
					case NominalKind.Class: classMember(declaration.name, name, visiting);
					case NominalKind.Interface: interfaceMember(declaration.name, name, visiting);
					case NominalKind.NativeValue: classMember(declaration.name, name, visiting);
					default: null;
				}
			default: null;
		};
	}

	function classMember(className:String, name:String, visiting:Map<String, Bool>):Null<WorkspaceDeclaration> {
		var visitKey = 'class:$className';
		if (visiting.exists(visitKey))
			return null;
		visiting.set(visitKey, true);
		for (state in orderedStates()) {
			var model = effectiveModel(state);
			if (model == null)
				continue;
			for (decl in model.program.classes)
				if (ownsType(state, model, decl.name, className)) {
					for (field in decl.fields)
						if (field.name == name)
							return {state: state, key: 'class:${decl.name}:field:$name', span: field.span};
					for (method in decl.methods)
						if (method.name == name)
							return {state: state, key: 'class:${decl.name}:method:$name', span: method.span};
					var base = decl.base;
					if (base != null) {
						var inherited = classMember(ModuleCanonicalizer.astTypeName(base), name, visiting);
						if (inherited != null)
							return inherited;
					}
				}
		}
		return null;
	}

	function interfaceMember(interfaceName:String, name:String, visiting:Map<String, Bool>):Null<WorkspaceDeclaration> {
		var visitKey = 'interface:$interfaceName';
		if (visiting.exists(visitKey))
			return null;
		visiting.set(visitKey, true);
		for (state in orderedStates()) {
			var model = effectiveModel(state);
			if (model == null)
				continue;
			for (decl in model.program.interfaces)
				if (ownsType(state, model, decl.name, interfaceName)) {
					for (method in decl.methods)
						if (method.name == name)
							return {state: state, key: 'interface:${decl.name}:method:$name', span: method.span};
					for (base in decl.bases) {
						var inherited = interfaceMember(ModuleCanonicalizer.astTypeName(base), name, visiting);
						if (inherited != null)
							return inherited;
					}
				}
		}
		return null;
	}

	function orderedStates():Array<ModuleState> {
		var names = [for (name in modules.keys()) name];
		std.Comparison.sort(names);
		var result:Array<ModuleState> = [];
		for (name in names) {
			var state = modules.get(name);
			if (state != null)
				result.push(state);
		}
		return result;
	}

	function declarationsIn(state:ModuleState, name:String):Array<WorkspaceDeclaration> {
		var result:Array<WorkspaceDeclaration> = [],
			model = effectiveModel(state);
		if (model != null) {
			var kinds:Array<DeclarationKind> = [
				DeclarationKind.Alias,
				DeclarationKind.Function,
				DeclarationKind.Class,
				DeclarationKind.Interface,
				DeclarationKind.Enum,
				DeclarationKind.Abstract
			];
			for (kind in kinds) {
				var declaration = model.declarations.symbol(kind, name);
				if (declaration != null)
					result.push({state: state, key: declaration.id, span: declaration.span});
			}
		}
		return result;
	}

	static function contains(declarations:Array<WorkspaceDeclaration>, candidate:WorkspaceDeclaration):Bool {
		for (declaration in declarations)
			if (declaration.state == candidate.state && declaration.key == candidate.key)
				return true;
		return false;
	}

	static function ownsType(state:ModuleState, model:compiler.semantic.SemanticModel, declaredName:String,
			requestedName:String):Bool {
		if (requestedName == declaredName || requestedName == state.name)
			return true;
		var packageName = model.program.packageName;
		return packageName != null && requestedName == packageName + "." + declaredName;
	}

	/** The module of the symbol `id`, by the module name its id starts with, or null. */
	function ownerOf(id:SemanticSymbolId):Null<ModuleState> {
		var text:String = id, separator = text.find(":");
		return separator == null || separator == text.startIndex()
			? null : modules.get(text.slice(text.startIndex(), separator));
	}

	/** `state`'s model: its own, or, made on demand, one of its declarations (`EditorModels.declared`). */
	function effectiveModel(state:ModuleState):Null<compiler.semantic.SemanticModel> {
		var own = ownModel(state), editor = editorModels;
		return own != null || editor == null ? own : editor.declared(state);
	}

	/** The model `state` holds itself: its current one, else the one of its recovered syntax, else its last good one. */
	static function ownModel(state:ModuleState):Null<compiler.semantic.SemanticModel>
		return state.ast != null ? state.semanticModel : state.recoveredSemanticModel != null
			? state.recoveredSemanticModel : state.lastGoodSemanticModel;
}
