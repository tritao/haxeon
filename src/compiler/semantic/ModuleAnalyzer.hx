package compiler.semantic;

import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.QualifiedName;
import compiler.core.StdlibNames;
import compiler.core.UnresolvedNameKind;
import compiler.modules.ModulePath;
import compiler.modules.ModuleSourceLoader;
import compiler.modules.ModuleState;
import compiler.runtime.NativeRegistry;
import compiler.runtime.PlatformAbi;
import compiler.runtime.RuntimeType;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstVisibility;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import compiler.syntax.Parser.ParserScratch;
import compiler.syntax.TokenTable;
import compiler.types.TypeRegistry;

/** Parses modules and derives their normalized source, type, and semantic dependencies. */
class ModuleAnalyzer {
	final modules:Map<String, ModuleState>;
	final types:TypeRegistry;
	final natives:NativeRegistry;
	final buildSemanticModels:Bool;

	/** The serial graph walk borrows these buffers for one module at a time. Prefetch workers own their own. */
	var parseScratch:Null<ParserScratch> = null;

	public function releaseParseScratch():Void
		parseScratch = null;

	/** Parse a module that does not parse as the parser repairs it (`AnalysisRequest.repairsSyntax`). */
	public var repairsSyntax = false;
	/**
	 * Whether a module keeps its tokens after its parse: a kept session reads them again (`lastGoodTokens`, semantic models), but for
	 * package code (`ModuleState.packageCode`) without semantic models, whose tokens are made again by the parse an edit brings.
	 */
	final keepsTokens:Bool;
	final defines:Map<String, String>;

	/** The target the build is for: what `@:only` keeps (`TargetOnly`). */
	final target:compiler.backend.BackendTarget;
	final sourceLoader:ModuleSourceLoader;
	final declarationOwners:DeclarationOwners;
	// Import resolution reads the declarations of modules that are not parsed yet, once per imported declaration. Each such
	// parse is kept here until the module's own parse adopts it.
	final lookupParses:Map<String, LookupParse> = [];
	final importedMembers:Map<String, {ast:compiler.syntax.Ast.AstProgram, members:Map<String, Bool>}> = [];

	final scriptModule:Null<String>;

	/** Which modules' function-typed parameters escape by default (`CompileOptions.escapesByDefault`); none without options. */
	final options:Null<compiler.CompileOptions>;

	/** The FFI interfaces of the build, whose C type names an unresolved name may be (`suggestImports`), or null. */
	final ffi:Null<compiler.ffi.FfiRegistry>;

	/** The session scope when the build keeps a session, or null on a one-shot build (which never records `resolutionReads`). */
	final session:Null<compiler.compilation.SessionScope>;

	/**
	 * What the dependency resolution in progress read of the set of modules besides the modules it found
	 * (`resolveSourceDependencies`, `addTypeDependencies`), or null.
	 */
	var resolutionReads:Null<Map<Int, Bool>> = null;

	/** The simple names of the types declared by the module `addTypeDependencies` is resolving, or null. */
	var ownTypeNames:Null<Map<String, Bool>> = null;

	public function new(modules:Map<String, ModuleState>, types:TypeRegistry, natives:NativeRegistry,
			defines:Map<String, String>, target:compiler.backend.BackendTarget,
			sourceLoader:ModuleSourceLoader, buildSemanticModels = true, ?declarationOwners:DeclarationOwners,
			keepsTokens = true, ?scriptModule:String, ?options:compiler.CompileOptions,
			?ffi:compiler.ffi.FfiRegistry, ?session:compiler.compilation.SessionScope) {
		this.scriptModule = scriptModule;
		this.options = options;
		this.ffi = ffi;
		this.session = session;
		this.modules = modules;
		this.types = types;
		this.natives = natives;
		var buildModels = buildSemanticModels ?? true;
		this.buildSemanticModels = buildModels;
		this.keepsTokens = (keepsTokens ?? true) || buildModels;
		this.defines = defines;
		this.target = target;
		this.sourceLoader = sourceLoader;
		this.declarationOwners = declarationOwners == null ? new DeclarationOwners() : declarationOwners;
		if (declarationOwners == null)
			for (name => state in modules)
				if (state.ast != null)
					indexDeclarations(name, state.parsedAst());
	}

	/** The words a declaration `suggestImports` can suggest has just before its name. */
	static final DECLARING_WORDS = ["class", "interface", "enum", "abstract", "struct", "typedef", "function"];

	/**
	 * Whether `text` may declare `name`: it has the word after one that declares, or after a comment. Found without parsing, as an
	 * editor asks it of every module at each edit while a name is unknown, and a common one is in most of them.
	 */
	static function mayDeclare(text:String, name:String):Bool {
		var start = text.startIndex(), textEnd = text.endIndex(), at = text.find(name);
		while (at != null) {
			var before = at;
			while (before != start && isSpace(text.codePointAt(text.indexBefore(before))))
				before = text.indexBefore(before);
			var after = at;
			for (_ in name.codePoints())
				after = text.indexAfter(after);
			if (before != start && before != at && (after == textEnd || !isWordPart(text.codePointAt(after)))) {
				var last = text.codePointAt(text.indexBefore(before));
				if (!isWordPart(last)) {
					if (last == "/".code)
						return true;
				} else {
					var word = text.indexBefore(before);
					while (word != start && isWordPart(text.codePointAt(text.indexBefore(word))))
						word = text.indexBefore(word);
					if (DECLARING_WORDS.indexOf(text.slice(word, before)) >= 0)
						return true;
					// The line may be a comment's end, between the word and the name.
					if (text.slice(before, at).contains("\n"))
						return true;
				}
			}
			at = at == textEnd ? null : text.find(name, text.indexAfter(at));
		}
		return false;
	}

	static inline function isSpace(code:Int):Bool
		return code == " ".code || (code > 8 && code < 14);

	static function isWordPart(code:Int):Bool {
		return (code >= "a".code && code <= "z".code) || (code >= "A".code && code <= "Z".code)
			|| (code >= "0".code && code <= "9".code) || code == "_".code;
	}

	/** Suggests import paths for unresolved bare names, including declarations in modules the build never opened. */
	public function suggestImports(diagnostics:Array<compiler.core.Diagnostic>):Void {
		var pending = [];
		for (diagnostic in diagnostics) {
			var unresolved = diagnostic.unresolvedName;
			if (unresolved == null)
				continue;
			var kind = unresolved.kind, name = unresolved.name;
			var namespace = ModulePath.packageName(name);
			if (namespace != null) {
				// The dependency graph prefixes an unresolved bare name with the source module's package.
				if (kind != UnresolvedNameKind.WantedModule
					|| !Lambda.exists(modules, state -> state.source.path == diagnostic.span.file.path
					&& ModulePath.packageName(state.name) == namespace))
					continue;
				name = QualifiedName.last(name);
			}
			pending.push({diagnostic: diagnostic, kind: kind, name: name, paths: []});
		}
		if (pending.length == 0)
			return;

		function inspect(state:ModuleState):Void {
			if (!state.isSourceFile())
				return;
			var ast = state.ast == null ? parseText(state).ast : state.parsedAst();
			for (item in pending) {
				if (state.source.path == item.diagnostic.span.file.path)
					continue;
				var name = item.name;
				var isClass = Lambda.exists(ast.classes,
					decl -> decl.name == name && decl.visibility != AstVisibility.Private);
				var isInterface = Lambda.exists(ast.interfaces,
					decl -> decl.name == name && decl.visibility != AstVisibility.Private);
				var isAbstract = Lambda.exists(ast.abstracts,
					decl -> decl.name == name && decl.visibility != AstVisibility.Private);
				var type = switch item.kind {
					case WantedFunction: false;
					case WantedClass: isClass || isAbstract;
					case WantedInterface: isInterface;
					case WantedBaseClass: isClass;
					case WantedType, WantedVariable, WantedModule: isClass || isInterface || isAbstract
						|| Lambda.exists(ast.aliases,
						decl -> decl.name == name && decl.visibility != AstVisibility.Private)
						|| Lambda.exists(ast.enums,
						decl -> decl.name == name && decl.visibility != AstVisibility.Private);
				};
				if (type || ((item.kind == UnresolvedNameKind.WantedVariable
					|| item.kind == UnresolvedNameKind.WantedFunction)
					&& Lambda.exists(ast.functions,
					decl -> decl.name == name && decl.visibility != AstVisibility.Private))) {
					var path = ModuleCanonicalizer.sourceDeclarationPath(state.name, name);
					if (path != name && item.paths.indexOf(path) < 0)
						item.paths.push(path);
				}
			}
		}

		// A name unknown in many places is looked for once.
		var names:Array<String> = [];
		for (item in pending)
			if (!names.contains(item.name))
				names.push(item.name);

		function matches(text:String):Bool {
			for (name in names)
				if (mayDeclare(text, name))
					return true;
			return false;
		}

		for (state in modules)
			if (matches(state.source.text))
				try inspect(state) catch (_:CompileError) {}
		sourceLoader.visitSources(matches, state -> {
			if (!modules.exists(state.name))
				inspect(state);
		});
		// A C type an FFI interface projects under another name (`geo_point` as `Point`) is suggested by its Haxe name.
		var registry = ffi;
		if (registry != null)
			for (item in pending)
				if (item.paths.length == 0 && item.kind != UnresolvedNameKind.WantedFunction) {
					var projected = registry.projectedType(item.name);
					if (projected == null || projected.name == item.name)
						continue;
					var note =
						'the FFI interface ${projected.interfaceName} names the C type "${item.name}" ${projected.name}';
					if (item.diagnostic.notes.indexOf(note) < 0)
						item.diagnostic.notes.push(note);
					item.paths.push(ModuleCanonicalizer.sourceDeclarationPath(projected.module, projected.name));
				}
		for (item in pending) {
			item.paths.sort(Reflect.compare);
			// A diagnostic an editor's analysis keeps (`FrontendCompilation.carryTolerated`) is suggested for again.
			for (path in item.paths)
				if (item.diagnostic.importCandidates.indexOf(path) < 0)
					item.diagnostic.importCandidates.push(path);
		}
	}

	public function parse(state:ModuleState):Void {
		if (state.ast != null) {
			if (buildSemanticModels && state.semanticModel == null)
				state.semanticModel = new compiler.semantic.SemanticModel(state.parsedAst(), state.source, state.name,
					state.revision, state.keptTokens());
			return;
		}
		var preScanned:Null<ScannedDependencies> = null;
		var preDeclared:Null<Array<PrecomputedClassDecl>> = null;
		try {
			var repairs:Array<compiler.core.Diagnostic> = [];
			var parsed:LookupParse = try sourceParse(state) catch (error:CompileError) {
				var repaired = repairsSyntax ? repairedParse(state, error, repairs) : null;
				if (repaired == null)
					throw error;
				repaired;
			};
			lookupParses.remove(state.name);
			state.syntaxRepairs = repairs;
			for (diagnostic in repairs)
				state.diagnostics.push(diagnostic);
			state.conditionalDefines = parsed.defines;
			state.embeddedInputs = parsed.embeddedInputs;
			state.parseWarnings = parsed.warnings;
			state.leftOut = parsed.leftOut;
			state.tokens = buildSemanticModels || (keepsTokens && !state.packageCode)
				? parsed.tokens : TokenTable.empty;
			state.ast = parsed.ast;
			state.warningSuppressions = parsed.warningSuppressions != null
				? parsed.warningSuppressions : compiler.WarningRule.WarningSuppressions.of(parsed.ast);
			preScanned = parsed.scanned;
			preDeclared = parsed.declaredClasses;
			declarationOwners.release(state.name);
			if (!state.source.isStandardLibrarySource)
				checkStandardTypeNames(state.name, state.parsedAst());
			indexDeclarations(state.name, state.parsedAst());
			// A type `@:only` left out is still the module's: a name that means it resolves to it, for the error that says so.
			for (declaration in state.leftOut)
				if (declaration.member == null)
					indexDeclaration(declaration.type, state.name);
			if (buildSemanticModels)
				state.semanticModel = new compiler.semantic.SemanticModel(state.parsedAst(), state.source, state.name,
					state.revision, state.tokens);
			state.parseVersion++;
		} catch (error:CompileError) {
			state.diagnostics.push(error.diagnostic);
			throw error;
		}
		resolveSourceDependencies(state, preScanned);
		declareClasses(state, preDeclared);
	}

	/**
	 * Resolves the module's dependencies again from its kept syntax tree, without parsing it: a module whose resolution read a name
	 * that has since entered or left the program (`ModuleState.resolutionReads`).
	 */
	public function resolveAgain(state:ModuleState):Void {
		resolveSourceDependencies(state);
		addTypeDependencies(state);
	}

	/**
	 * The modules the module's syntax tree names (`state.dependencies`): what it imports and what its bodies name, resolved against
	 * the modules there are; `addTypeDependencies` adds what its declarations name. The names they looked for and did not find, and
	 * the packages they listed (as `pack.*`), are recorded with them (`ModuleState.resolutionReads`): with the dependencies found,
	 * that is what the resolution read of the set of modules.
	 */
	function resolveSourceDependencies(state:ModuleState, ?preScanned:ScannedDependencies):Void {
		resolutionReads = session != null ? [] : null;
		var ast = state.parsedAst(),
			scanned = preScanned != null ? preScanned : new ScannedDependencies(),
			dependencies = scanned.required;
		var compatHaxe = options != null && options.compatHaxe;
		var checkCompat = !compatHaxe && !state.source.isStandardLibrarySource;
		// The modules the imports name: an import's path is absolute, so a declaration of the same name here
		// (`typedef Exception = Base` beside `import std.Exception as Base`) neither hides nor requalifies it.
		var importedModules:Map<String, Bool> = [], unresolvedImports:Map<String, Bool> = [];
		for (imported in ast.imports) {
			var importPath = imported.path;
			if (checkCompat && isGatedCompatModule(importModulePath(importPath)))
				rejectCompatModule(state, importModulePath(importPath), imported.span);
			var found = importedSourceModules(importPath);
			if (found.length == 0) {
				dependencies.set(importModulePath(importPath), true);
				unresolvedImports.set(importModulePath(importPath), true);
			} else
				for (importedModule in found) {
					dependencies.set(importedModule, true);
					importedModules.set(importedModule, true);
				}
		}
		if (checkCompat && ast.usings != null)
			for (used in ast.usings)
				if (isGatedCompatModule(importModulePath(used.path)))
					rejectCompatModule(state, importModulePath(used.path), used.span);
		function removeLocal(name:String):Void
			if (!importedModules.exists(name))
				dependencies.remove(name);
		// A type's `@:using(pack.Tools)` names a module as a `using` does: its extensions are resolved from its declarations.
		for (path in StaticExtensionTable.metadataPaths(ast)) {
			if (checkCompat && isGatedCompatModule(importModulePath(path)))
				rejectCompatModule(state, importModulePath(path));
			var importedModules = importedSourceModules(path);
			if (importedModules.length == 0)
				dependencies.set(importModulePath(path), true);
			else
				for (importedModule in importedModules)
					dependencies.set(importedModule, true);
		}
		if (preScanned == null)
			scanBodyDependenciesInto(ast, scanned);
		var companionDeps:Map<String, Bool> = [];
		// A type named only in an annotation, cast or catch clause is a dependency when a source module has that name.
		// The dependency is the module that resolved: for `Types.Kind` in package `pk` that is `pk.Types`, while the
		// dotted type name itself names no module and the later passes do not qualify dotted names.
		for (owner in scanned.companionOwners.keys())
			addCompanionDependencies(owner, companionDeps);
		for (companion in companionDeps.keys())
			dependencies.set(companion, true);
		// A name this module declares names its own declaration, which hides a module of that name, its package's and the
		// prelude's: `case [Any, Any]` over its own `enum Kind { Any; }` names no `std.Any`. A constructor or an abstract's
		// value hides one only where the module writes no type of its name (`removeLocalValue` below).
		var ownNames:Map<String, Bool> = [for (name in declaredTypeNames(ast)) name => true];
		for (enumDecl in ast.enums)
			for (constructor in enumDecl.cases)
				if (!scanned.writtenTypes.exists(constructor.name))
					ownNames.set(constructor.name, true);
		for (abstractDecl in ast.abstracts)
			for (value in abstractDecl.values ?? [])
				if (!scanned.writtenTypes.exists(value.name))
					ownNames.set(value.name, true);
		for (typeName in scanned.optional.keys()) {
			if (ownNames.exists(typeName) && !importedModules.exists(typeName))
				continue;
			var bare = !typeName.contains("."),
				module = bare ? enclosingPackageModule(typeName, ast.packageName) : null;
			if (module == null)
				module = sourceModuleForDependency(typeName);
			if (module == null && !bare && ast.packageName != null)
				module = sourceModuleForDependency(ast.packageName + "." + typeName);
			if (module == null)
				module = preludeModule(typeName);
			if (module != null) {
				if (checkCompat && !scanned.writtenTypes.exists(typeName) && isGatedCompatModule(module)) {
					var target = modules.get(module);
					if (target != null && target.source.isStandardLibrarySource)
						continue;
				}
				dependencies.set(module, true);
			}
		}
		for (classDecl in ast.classes) {
			removeLocal(classDecl.name);
			for (field in classDecl.fields)
				removeLocal(field.name);
		}
		// A value's name names no module in an expression, but still does where only a type can stand (`new Red()`).
		var writtenTypes = scanned.writtenTypes;
		function removeLocalValue(name:String):Void
			if (!writtenTypes.exists(name))
				removeLocal(name);
		// A constructor of this module's enums is a value here too: `Red.getIndex()` names no module.
		for (enumDecl in ast.enums) {
			removeLocal(enumDecl.name);
			for (constructor in enumDecl.cases)
				removeLocalValue(constructor.name);
		}
		// So is a value of its enum abstracts: `Beta.upper()`.
		for (abstractDecl in ast.abstracts) {
			removeLocal(abstractDecl.name);
			for (value in abstractDecl.values ?? [])
				removeLocalValue(value.name);
		}
		// A typedef this module declares is local too: `Code.High` through `typedef Code = ...` names no module.
		for (alias in ast.aliases)
			removeLocal(alias.name);
		// So is each of its types by its path (`pkg.Widget`), which here names the module's own declaration, not a module.
		if (ast.packageName != null && !ast.packageName.isEmpty())
			for (typeName in declaredTypeNames(ast))
				removeLocal(ast.packageName + "." + typeName);
		for (imported in ast.imports) {
			var importPath = imported.path;
			var modulePath = importModulePath(importPath),
				alias = imported.alias == null ? QualifiedName.last(modulePath) : imported.alias;
			if (alias != modulePath)
				dependencies.remove(alias);
			if (isWildcardImport(importPath) && !modules.exists(modulePath))
				dependencies.remove(modulePath);
		}
		for (dependency in [for (dependency in dependencies.keys()) dependency])
			if (natives.hasChild(dependency) && sourceModuleForDependency(dependency) == null)
				dependencies.remove(dependency);
		var packageName = ast.packageName;
		for (dependency in [for (dependency in dependencies.keys()) dependency]) {
			if (importedModules.exists(dependency))
				continue;
			// `Module.SubType` names a module of this package, as a bare type name does.
			if (packageName != null && isModuleRelativePath(dependency)) {
				var relativeModule = sourceModuleForDependency(packageName + "." + dependency);
				if (relativeModule != null) {
					dependencies.remove(dependency);
					dependencies.set(relativeModule, true);
					continue;
				}
			}
			var sourceModule = sourceModuleForDependency(dependency);
			if (sourceModule == null
				&& (PlatformAbi.isType(dependency) || (isPlatformDependency(dependency)
				&& [for (entry in ast.imports) entry.path].indexOf(dependency) < 0))) {
				dependencies.remove(dependency);
				continue;
			}
			if (!dependency.contains(".")) {
				var packageModule = enclosingPackageModule(dependency, packageName);
				if (packageModule != null) {
					dependencies.remove(dependency);
					dependencies.set(packageModule, true);
					continue;
				}
			}
			// `Module.Type` written inside a package names a module of that package, as in Haxe.
			if (sourceModule == null && dependency.contains(".") && packageName != null) {
				var packageModule = sourceModuleForDependency(packageName + "." + dependency);
				if (packageModule != null) {
					dependencies.remove(dependency);
					dependencies.set(packageModule, true);
					continue;
				}
			}
			// A name nothing nearer declares may be the prelude's (`StdlibNames.PRELUDE`), which every module sees last; an import
			// names its module by its full path, so a missing one stays missing.
			var prelude = (sourceModule == null
				&& !unresolvedImports.exists(dependency)) ? preludeModule(dependency) : null;
			if (prelude != null) {
				dependencies.remove(dependency);
				dependencies.set(prelude, true);
				continue;
			}
			if (sourceModule == null && !dependency.contains(".") && hasSourceModuleImport(ast.imports)) {
				dependencies.remove(dependency);
				continue;
			}
			if (sourceModule == null && !dependency.contains(".") && packageName != null) {
				var packageCandidate = packageName + "." + dependency;
				dependencies.remove(dependency);
				dependencies.set(packageCandidate, true);
				continue;
			}
			if (sourceModule != null && sourceModule != dependency) {
				dependencies.remove(dependency);
				dependencies.set(sourceModule, true);
			}
		}
		if (checkCompat)
			for (dependency in dependencies.keys())
				if (!companionDeps.exists(dependency) && isGatedCompatModule(dependency)) {
					var target = modules.get(dependency);
					if (target != null && target.source.isStandardLibrarySource)
						rejectCompatModule(state, dependency);
				}
		state.dependencies = [for (name in dependencies.keys()) name];
		state.dependencies.sort(Reflect.compare);
		if (session != null)
			session.moduleRecord(state).resolutionReads = takeResolutionReads();
	}

	/** What the resolution since `resolutionReads` was set read, which it stops recording. */
	function takeResolutionReads():Array<Int> {
		var reads = resolutionReads;
		resolutionReads = null;
		return reads == null ? [] : [for (key in reads.keys()) key];
	}

	/**
	 * The key a read of the set of modules records for `name` (`ModuleState.resolutionReads`): a 32-bit hash, which a module keeps
	 * instead of the name. Two names with one key only make a module resolve again when it need not.
	 */
	public static function resolutionReadKey(name:String):Int {
		var hash:Int = cast 0x811C9DC5;
		var bytes = name.utf8Bytes();
		for (index in 0...bytes.length)
			hash = (hash ^ bytes.get(index)) * 16777619;
		return hash;
	}

	inline function recordRead(name:String):Void {
		var reads = resolutionReads;
		if (reads != null)
			reads.set(resolutionReadKey(name), true);
	}

	/**
	 * Adds the modules owning every type a declaration names outside a body: supertypes (with their type arguments),
	 * abstract underlying and conversion types, field types and signatures. A module reached only through one of these, such
	 * as a same-package interface that another extends without an import, is otherwise never loaded, and resolving the
	 * declaration fails with an unknown type whenever no other reachable module happens to name it.
	 */
	public function addTypeDependencies(state:ModuleState):Void {
		resolutionReads = session != null ? [for (key in state.resolutionReads()) key => true] : null;
		var dependencies:Map<String, Bool> = [];
		for (name in state.dependencies)
			dependencies.set(name, true);
		var ast = state.parsedAst();
		ownTypeNames = [for (name in declaredTypeNames(ast)) name => true];
		// A type parameter's constraint names a type as a signature does (`class HashMap<K:Hashable, V>`).
		function addConstraints(constraints:Null<Array<compiler.syntax.Ast.AstTypeConstraint>>,
				parameters:Null<Array<String>>):Void
			for (constraint in constraints ?? [])
				addModuleTypeDependency(constraint.type, state, dependencies, parameters);
		for (alias in ast.aliases) {
			addModuleTypeDependency(alias.type, state, dependencies);
			addConstraints(alias.typeConstraints, alias.typeParameters);
		}
		for (enumDecl in ast.enums) {
			addConstraints(enumDecl.typeConstraints, enumDecl.typeParameters);
			if (enumDecl.conformances != null)
				for (conformance in enumDecl.conformances) addModuleTypeDependency(conformance, state, dependencies);
			for (caseDecl in enumDecl.cases)
				for (parameter in caseDecl.params)
					addModuleTypeDependency(parameter.type, state, dependencies);
			if (enumDecl.methods != null)
				for (method in enumDecl.methods)
					addFunctionTypeDependencies(method, state, dependencies, enumDecl.typeParameters);
		}
		for (interfaceDecl in ast.interfaces) {
			addConstraints(interfaceDecl.typeConstraints, interfaceDecl.typeParameters);
			for (base in interfaceDecl.bases)
				addModuleTypeDependency(base, state, dependencies);
			for (method in interfaceDecl.methods)
				addFunctionTypeDependencies(method, state, dependencies, interfaceDecl.typeParameters);
		}
		for (classDecl in ast.classes) {
			addConstraints(classDecl.typeConstraints, classDecl.typeParameters);
			var base = classDecl.base;
			if (base != null)
				addModuleTypeDependency(base, state, dependencies);
			for (interfaceType in classDecl.interfaces)
				addModuleTypeDependency(interfaceType, state, dependencies);
			// An unannotated field names only what its initializer names, which the module's expressions are scanned for.
			for (field in classDecl.fields) {
				var type = field.type;
				if (type != null)
					addModuleTypeDependency(type, state, dependencies);
			}
			for (method in classDecl.methods)
				addFunctionTypeDependencies(method, state, dependencies, classDecl.typeParameters);
		}
		// Extern abstracts can name sibling modules only in their signatures (BytesInput -> Bytes).
		// Those references must participate in reachability just as class signatures do.
		for (abstractDecl in ast.abstracts) {
			addModuleTypeDependency(abstractDecl.underlying, state, dependencies, abstractDecl.typeParameters);
			for (type in abstractDecl.fromTypes.concat(abstractDecl.toTypes))
				addModuleTypeDependency(type, state, dependencies, abstractDecl.typeParameters);
			for (constraint in abstractDecl.typeConstraints ?? [])
				addModuleTypeDependency(constraint.type, state, dependencies, abstractDecl.typeParameters);
			for (field in abstractDecl.fields)
				if (field.type != null)
					addModuleTypeDependency(field.type, state, dependencies, abstractDecl.typeParameters);
			for (method in abstractDecl.methods)
				addFunctionTypeDependencies(method, state, dependencies, abstractDecl.typeParameters);
			for (type in abstractDecl.conformances ?? [])
				addModuleTypeDependency(type, state, dependencies, abstractDecl.typeParameters);
		}
		for (fn in ast.functions)
			addFunctionTypeDependencies(fn, state, dependencies);
		// What typing a use of this module's declarations calls comes with it (`RuntimeType.companionModules`).
		addCompanionDependencies(state.name, dependencies);
		ownTypeNames = null;
		state.dependencies = [for (name in dependencies.keys()) name];
		state.dependencies.sort(Reflect.compare);
		if (session != null)
			session.moduleRecord(state).resolutionReads = takeResolutionReads();
	}

	function addCompanionDependencies(owner:String, dependencies:Map<String, Bool>):Void {
		for (companion in RuntimeType.companionModules(owner)) {
			if (!RuntimeType.hasCompanion(companion, natives.has))
				continue;
			var module = sourceModuleForDependency(companion);
			if (module != null)
				dependencies.set(module, true);
		}
	}

	/**
	 * The names a module's imports bring in. A bare name goes to the most specific import that gives it: one naming the type
	 * (or aliasing it, `as`), then a whole module's types, then a package wildcard's. Position does not matter, so sorting
	 * imports never changes what a name means. Two imports at the same rank that give one name different types make it
	 * ambiguous: it resolves to a marker that is reported where the name is used (`NameMarker`), as Haxe instead lets the
	 * later import silently win.
	 */
	public function importAliases(imports:Array<compiler.syntax.Ast.AstImport>):Map<String, String> {
		var aliases:Map<String, String> = [], ranks:Map<String, Int> = [];
		for (entry in imports) {
			var path = entry.path;
			var modulePath = importModulePath(path);
			if (isWildcardImport(path)) {
				for (sourceModule in importedSourceModules(path))
					addModuleAliases(sourceModule, aliases, ranks, true, QualifiedName.last(sourceModule), true,
						WildcardRank);
				continue;
			}
			var alias = entry.alias == null ? QualifiedName.last(path) : entry.alias,
				importedName = importedDeclarationName(path);
			bindImported(aliases, ranks, alias, importedName, NamedRank);
			aliases.set(path, importedName);
			// `import pack.Module;` brings in each type of the module by name. `import pack.Module as M;` is a namespace: its
			// types are reached only as `M.Type`, so they cannot shadow anything.
			if (modules.exists(modulePath))
				addModuleAliases(modulePath, aliases, ranks, false, alias, alias == QualifiedName.last(path),
					ModuleRank);
		}
		return aliases;
	}

	static inline final NamedRank = 3;
	static inline final ModuleRank = 2;
	static inline final WildcardRank = 1;

	/** Gives the bare name `name` to `target` at `rank`: over a lower rank, and as an ambiguity beside an equal one. */
	static function bindImported(aliases:Map<String, String>, ranks:Map<String, Int>, name:String, target:String,
			rank:Int):Void {
		var current = ranks.get(name);
		if (current == null || rank > current) {
			aliases.set(name, target);
			ranks.set(name, rank);
		} else if (rank == current) {
			var existing = aliases.get(name);
			if (existing != null && existing != target && !compiler.core.NameMarker.isMarker(existing))
				aliases.set(name, compiler.core.NameMarker.ambiguousImports(name, existing, target));
		}
	}

	/** True for the Haxe package/module wildcard form, such as `foo.bar.*`. */
	public static inline function isWildcardImport(path:String):Bool
		return StringTools.endsWith(path, ".*");

	/** Return the module/package portion of an import path. */
	/** The simple names of the types `ast` declares. */
	static function declaredTypeNames(ast:compiler.syntax.Ast.AstProgram):Array<String>
		return [for (decl in ast.classes) decl.name].concat([for (decl in ast.interfaces) decl.name])
			.concat([for (decl in ast.enums) decl.name]).concat([for (decl in ast.abstracts) decl.name])
			.concat([for (decl in ast.aliases) decl.name]);

	public static inline function importModulePath(path:String):String
		return isWildcardImport(path) ? path.removeSuffix(".*") : path;

	function addModuleAliases(moduleName:String, aliases:Map<String, String>, ranks:Map<String, Int>,
			includeFunctions:Bool, moduleAlias:String, bare:Bool, rank:Int):Void {
		var ast = moduleAst(moduleName);
		if (ast == null)
			return;
		for (declaration in ast.aliases)
			addDeclarationAlias(moduleName, declaration.name, aliases, ranks, moduleAlias, bare, rank);
		for (declaration in ast.enums)
			addDeclarationAlias(moduleName, declaration.name, aliases, ranks, moduleAlias, bare, rank);
		for (declaration in ast.abstracts)
			addDeclarationAlias(moduleName, declaration.name, aliases, ranks, moduleAlias, bare, rank);
		for (declaration in ast.interfaces)
			addDeclarationAlias(moduleName, declaration.name, aliases, ranks, moduleAlias, bare, rank);
		for (declaration in ast.classes)
			addDeclarationAlias(moduleName, declaration.name, aliases, ranks, moduleAlias, bare, rank);
		if (includeFunctions)
			for (declaration in ast.functions)
				addDeclarationAlias(moduleName, declaration.name, aliases, ranks, moduleAlias, bare, rank);
	}

	function addDeclarationAlias(moduleName:String, declarationName:String, aliases:Map<String, String>,
			ranks:Map<String, Int>, moduleAlias:String, bare:Bool, rank:Int):Void {
		var sourceName = ModuleCanonicalizer.sourceDeclarationPath(moduleName, declarationName),
			importedName = importedDeclarationName(sourceName);
		if (bare)
			bindImported(aliases, ranks, declarationName, importedName, rank);
		aliases.set(sourceName, importedName);
		aliases.set(moduleAlias + "." + declarationName, importedName);
	}

	function moduleAst(moduleName:String):Null<compiler.syntax.Ast.AstProgram> {
		var state = modules.get(moduleName);
		if (state == null)
			return null;
		if (state.ast != null)
			return state.parsedAst();
		var parsed = sourceParse(state);
		lookupParses.set(moduleName, parsed);
		return parsed.ast;
	}

	/**
	 * Drops the parses kept for lookups into modules this build does not compile, and the imported members worked out from syntax
	 * trees; a later lookup parses again.
	 */
	public function releaseLookupParses():Void {
		lookupParses.clear();
		importedMembers.clear();
	}

	/** Parses the module's current source, or returns the lookup parse of that same source. */
	function sourceParse(state:ModuleState):LookupParse {
		var cached = lookupParses.get(state.name);
		if (cached != null && cached.source == state.source)
			return cached;
		return parseText(state);
	}

	/**
	 * Parses every module of `states` that has neither a syntax tree nor a parse of its current source, on `threads` threads, into
	 * the cache `parse` reads first. Parses read their own source and embedded assets, and the results are kept in the
	 * modules' order, so the program is the same whatever the scheduling. A module whose parse fails is left to `parse`, which
	 * parses it again and reports the error as it always does.
	 */
	public function prefetchParses(states:Array<ModuleState>, threads:Int):Void {
		var pending = [for (state in states) {
			var cached = lookupParses.get(state.name);
			if (state.ast == null && (cached == null || cached.source != state.source))
				state;
		}];
		if (pending.length == 0)
			return;
		var parsed:Array<Null<LookupParse>> = [];
		parsed.resize(pending.length);
		for (index in 0...pending.length)
			parsed[index] = null;
		// Schedule longest sources first (LPT) so large files start early instead of forming straggler tails.
		var order = [for (index in 0...pending.length) index];
		order.sort((left, right) -> pending[right].source.text.byteLength() - pending[left].source.text.byteLength());
		compiler.core.Parallel.forEachWith(pending.length, threads, () -> new ParserScratch(), (slot, scratch) -> {
			var index = order[slot];
			try
				parsed[index] = parseText(pending[index], true, null, scratch)
			catch (_:haxe.Exception) {}
		}, 1);
		for (index in 0...pending.length) {
			var result = parsed[index];
			if (result != null)
				lookupParses.set(pending[index].name, result);
		}
	}

	/**
	 * The parse of `state`'s current source as the parser repairs it (`Parser.parseProgramRecovering`), its syntax errors added to
	 * `repairs`, after its parse failed with `error`; null when it cannot be repaired. A repaired parse is never cached
	 * (`lookupParses`): a build that does not repair fails on the source as it is.
	 */
	function repairedParse(state:ModuleState, error:CompileError,
			repairs:Array<compiler.core.Diagnostic>):Null<LookupParse> {
		if (state.name == scriptModule)
			return null;
		var parsed:Null<LookupParse> = try parseText(state, false, repairs) catch (_:CompileError) null;
		// The analysis fails with them, whatever the parser reported repairing.
		if (parsed != null && repairs.length == 0)
			for (diagnostic in error.diagnostics)
				repairs.push(diagnostic);
		return parsed;
	}

	/**
	 * The parse of `state`'s current source, including any declared embedded inputs; with `repairs`, as the parser repairs it
	 * (`repairedParse`).
	 */
	function parseText(state:ModuleState, preScan = false, ?repairs:Array<compiler.core.Diagnostic>,
			?worker:ParserScratch):LookupParse {
		var scratch = worker ?? parseScratch ?? new ParserScratch();
		if (worker == null)
			parseScratch = null;
		var keepTokens = buildSemanticModels || (keepsTokens && !state.packageCode),
			conditional = ConditionalCompilation.process(state.source, defines),
			tokens = new Lexer(state.source, conditional.text).tokenizeTable(!keepTokens),
			embedded = new compiler.core.EmbeddedText(),
			parser = new Parser(tokens, embedded, conditional.inactive, scratch);
		parser.escapingByDefault = options != null
			&& options.escapesByDefault(state.source.physicalPath, state.source.isStandardLibrarySource);
		var program = try {
			var parsed = if (repairs != null) {
				var recovered = parser.parseProgramRecovering();
				for (diagnostic in recovered.diagnostics)
					repairs.push(diagnostic);
				recovered.program;
			} else state.name == scriptModule ? parser.parseScriptProgram() : parser.parseProgram();
			if (!keepTokens)
				Lexer.releaseBorrowed();
			if (worker == null)
				parseScratch = scratch;
			parsed;
		} catch (error:haxe.Exception) {
			if (!keepTokens)
				Lexer.releaseBorrowed();
			throw error;
		};
		if (!state.source.isStandardLibrarySource)
			compiler.types.analysis.PrivateDeclarationChecker.check(program, state.source, parser.warnings);
		if (program.packageName == null) {
			var packageName = ModulePath.packageName(state.name);
			if (packageName != null)
				program = {
					packageName: packageName,
					imports: program.imports,
					usings: program.usings,
					aliases: program.aliases,
					enums: program.enums,
					abstracts: program.abstracts,
					dimensions: program.dimensions,
					interfaces: program.interfaces,
					classes: program.classes,
					functions: program.functions,
					fields: program.fields
				};
		}
		// A module that marks a declaration `@:only` reads the target, as one that tests it with `#if` does.
		var testedDefines = conditional.defines, leftOut:Array<TargetOnly.LeftOutDeclaration> = [];
		if (TargetOnly.uses(program)) {
			program = TargetOnly.fold(program, state.name, target, leftOut);
			if (testedDefines.indexOf("target") < 0) {
				testedDefines = testedDefines.concat(["target"]);
				testedDefines.sort(Reflect.compare);
			}
		}
		program = ModuleFields.fold(TypeStatics.fold(EnumConstants.fold(program)), state.name);
		declareAnchors(state.source, program);
		var scanned:Null<ScannedDependencies> = null,
			warningSuppressions:Null<compiler.WarningRule.WarningSuppressions> = null,
			declaredClasses:Null<Array<PrecomputedClassDecl>> = null;
		if (preScan) {
			scanned = new ScannedDependencies();
			scanBodyDependenciesInto(program, scanned);
			warningSuppressions = compiler.WarningRule.WarningSuppressions.of(program);
			declaredClasses = buildDeclaredClasses(state.name, program);
		}
		return new LookupParse(state.source, testedDefines, keepTokens ? tokens : TokenTable.empty, program,
			embedded.inputs(), parser.warnings, leftOut, scanned, warningSuppressions, declaredClasses);
	}

	static function scanBodyDependenciesInto(ast:compiler.syntax.Ast.AstProgram, scanned:ScannedDependencies):Void {
		scanFunctionBodies(ast.functions, [], scanned);
		for (classDecl in ast.classes) {
			for (field in classDecl.fields) {
				var initializer = field.initializer;
				if (initializer != null)
					DependencyScanner.scanExpression(initializer, scanned, classDecl.typeParameters);
			}
			scanFunctionBodies(classDecl.methods, classDecl.typeParameters, scanned);
		}
		// An interface's default methods have bodies (`InterfaceDefaults`).
		for (interfaceDecl in ast.interfaces)
			scanFunctionBodies(interfaceDecl.methods, interfaceDecl.typeParameters, scanned);
		for (enumDecl in ast.enums)
			scanFunctionBodies(enumDecl.methods ?? [], enumDecl.typeParameters, scanned);
		for (abstractDecl in ast.abstracts)
			scanFunctionBodies(abstractDecl.methods, abstractDecl.typeParameters, scanned);
		for (abstractDecl in ast.abstracts) {
			if (abstractDecl.values != null)
				for (value in abstractDecl.values)
					DependencyScanner.scanExpression(value.value, scanned);
			if (abstractDecl.dimension != null)
				scanDimensionDependencies(abstractDecl.dimension, scanned);
		}
	}

	static function scanDimensionDependencies(expr:compiler.syntax.Ast.AstDimensionExpr,
			scanned:ScannedDependencies):Void
		switch expr {
			case DimOne(_):
			case DimRef(name, _):
				scanned.optional.set(name, true);
			case DimMul(left, right, _) | DimDiv(left, right, _):
				scanDimensionDependencies(left, scanned);
				scanDimensionDependencies(right, scanned);
			case DimPow(base, _, _):
				scanDimensionDependencies(base, scanned);
		}

	/**
	 * Gives `file` its member declarations as anchors (`SourceAnchor`): the methods, fields and constructors of its types, and its
	 * module-level functions. A class without a constructor of its own has its header as the anchor of the one it is given
	 * (`ImplicitConstructors.constructorSpan`).
	 */
	public static function declareAnchors(file:compiler.core.Source.SourceFile,
			program:compiler.syntax.Ast.AstProgram):Void {
		var starts:Array<Int> = [], ends:Array<Int> = [], keys:Array<String> = [], seen:Map<String, Int> = [];
		function add(type:String, name:String, span:compiler.core.Source.SourceSpan):Void {
			if (span.file != file)
				return;
			var key = type + "." + name, repeat = seen.get(key) ?? 0;
			seen.set(key, repeat + 1);
			starts.push(span.start);
			ends.push(span.end);
			keys.push(repeat == 0 ? key : key + "#" + repeat);
		}
		for (fn in program.functions)
			add("", fn.name, fn.span);
		for (decl in program.classes) {
			if (decl.isExtern != true && !ImplicitConstructors.hasOwnConstructor(decl))
				add(decl.name, "new", ImplicitConstructors.constructorSpan(decl));
			for (field in decl.fields)
				add(decl.name, field.name, field.span);
			for (method in decl.methods)
				add(decl.name, method.name, method.span);
		}
		for (decl in program.enums) {
			for (entry in decl.cases)
				add(decl.name, entry.name, entry.span);
			for (method in decl.methods ?? [])
				add(decl.name, method.name, method.span);
		}
		for (decl in program.abstracts) {
			for (field in decl.fields)
				add(decl.name, field.name, field.span);
			for (method in decl.methods)
				add(decl.name, method.name, method.span);
			for (value in decl.values ?? [])
				add(decl.name, value.name, value.span);
		}
		file.declareAnchors(starts, ends, keys);
	}

	static function scanFunctionBodies(functions:Array<AstFunction>, ownerParameters:Array<String>,
			dependencies:ScannedDependencies):Void {
		for (fn in functions) {
			if (fn.isAsync == true)
				DependencyScanner.scanAsyncDependencies(dependencies);
			var parameters = ownerParameters.length == 0 ? fn.typeParameters
				: ownerParameters.concat(fn.typeParameters ?? []);
			DependencyScanner.scanBody(fn.body, dependencies, parameters);
			// A default value is read where the function is called, but it names what the module needs as a body does.
			for (argument in fn.arguments)
				if (argument.defaultValue != null)
					DependencyScanner.scanExpression(argument.defaultValue, dependencies, parameters);
		}
	}

	function addFunctionTypeDependencies(fn:AstFunction, state:ModuleState, dependencies:Map<String, Bool>,
			?ownerParameters:Array<String>):Void {
		var parameters = (ownerParameters == null ? [] : ownerParameters).concat(fn.typeParameters == null
			? [] : fn.typeParameters);
		for (argument in fn.arguments)
			addModuleTypeDependency(argument.type, state, dependencies, parameters);
		addModuleTypeDependency(fn.result, state, dependencies, parameters);
		for (constraint in fn.typeConstraints ?? [])
			addModuleTypeDependency(constraint.type, state, dependencies, parameters);
	}

	function addModuleTypeDependency(type:compiler.syntax.Ast.AstType, state:ModuleState,
			dependencies:Map<String, Bool>, ?parameters:Array<String>):Void
		switch type {
			case NamedType(name), NativeAbstractType(name, _):
				if (parameters == null || parameters.indexOf(name) < 0) {
					var ast = state.parsedAst(),
						owner = sourceModuleForType(name, ast.packageName);
					if (owner != null && owner != state.name) {
						checkCompatDependency(state, owner);
						dependencies.set(owner, true);
					}
				}
			case AppliedType(name, arguments):
				if (name == "KeyValueIterable")
					addCompanionDependencies(name, dependencies);
				if (parameters == null || parameters.indexOf(name) < 0) {
					var ast = state.parsedAst(),
						owner = sourceModuleForType(name, ast.packageName);
					if (owner != null && owner != state.name) {
						checkCompatDependency(state, owner);
						dependencies.set(owner, true);
					}
				}
				for (argument in arguments)
					addModuleTypeDependency(argument, state, dependencies, parameters);
			case ArrayType(element), NullableType(element):
				addModuleTypeDependency(element, state, dependencies, parameters);
			case MapType(key, value):
				if (DependencyScanner.mayUseObjectMap(key, parameters))
					addCompanionDependencies("Map", dependencies);
				addModuleTypeDependency(key, state, dependencies, parameters);
				addModuleTypeDependency(value, state, dependencies, parameters);
			case FunctionType(arguments, result, _):
				for (argument in arguments)
					addModuleTypeDependency(argument, state, dependencies, parameters);
				addModuleTypeDependency(result, state, dependencies, parameters);
			case AnonymousType(fields):
				for (field in fields) {
					if (field.name == "keyValueIterator")
						addCompanionDependencies("KeyValueIterable", dependencies);
					addModuleTypeDependency(field.type, state, dependencies, parameters);
				}
			default:
		}

	function sourceModuleForType(typeName:String, packageName:Null<String>):Null<String> {
		// `Module.SubType` resolves through this package first, then as an absolute path.
		if (packageName != null && isModuleRelativePath(typeName)) {
			var relative = sourceModuleForDependency(packageName + "." + typeName);
			if (relative != null)
				return relative;
		}
		// A bare name names a type the module declares, which is no other module's; then a module's own type in this package or
		// one around it, then a root module's, then the prelude's (`StdlibNames.PRELUDE`).
		if (!typeName.contains("."))
			return ownTypeNames != null && ownTypeNames.exists(typeName) ? null : enclosingPackageModule(typeName,
				packageName) ?? sourceModuleForDependency(typeName) ?? preludeModule(typeName);
		return sourceModuleForDependency(typeName) ?? preludeModule(typeName);
	}

	/**
	 * The module named `name` in package `packageName` or the nearest package around it: the module whose own type a bare name
	 * names without an import, as in Haxe. A type a module declares beside its own is named through an import or its module's
	 * name (`Controls.Widget`), so whether a name resolves never depends on which other modules the build has loaded. The root
	 * package is left to the caller; null when no such module exists.
	 */
	function enclosingPackageModule(name:String, packageName:Null<String>):Null<String> {
		var current = packageName;
		while (current != null && !current.isEmpty()) {
			var path = current + "." + name;
			sourceLoader.load(path, modules);
			if (modules.exists(path))
				return path;
			recordRead(path);
			current = QualifiedName.parent(current);
		}
		return null;
	}

	/** The prelude's module declaring `name`, a simple name, when the program has it. */
	function preludeModule(name:String):Null<String> {
		var declaration = compiler.core.StdlibNames.preludeDeclaration(name);
		return declaration == null ? null : sourceModuleForDependency(declaration);
	}

	/**
	 * A type's path is its package and name, not its module: a type a module declares beside its main type, at the path of a
	 * standard library type, redefines that type, which Haxe rejects. It is rejected here whether or not the build loads the
	 * standard type, so every target reports it alike. A module at the standard module's own path replaces that module
	 * instead, as an earlier class path does in Haxe. A legacy Haxe 4 module is standard only in a build with Haxe 4
	 * compatibility: without it, its names are free.
	 */
	function checkStandardTypeNames(moduleName:String, ast:compiler.syntax.Ast.AstProgram):Void {
		var compatHaxe = options != null && options.compatHaxe;
		var prefix = ast.packageName == null ? "" : Std.string(ast.packageName) + ".";
		function check(name:String, isPrivate:Bool, span:compiler.core.Source.SourceSpan):Void {
			var path = prefix + name;
			if (!isPrivate && path != moduleName && (compatHaxe || !isGatedCompatModule(path))
				&& sourceLoader.isStandardModule(path))
				throw new CompileError(new compiler.core.Diagnostic(DiagnosticCode.LOOKUP_OR_DECLARATION,
					'Type name $path is redefined from module $moduleName', span));
		}
		for (declaration in ast.aliases)
			check(declaration.name, declaration.visibility == AstVisibility.Private, declaration.span);
		for (declaration in ast.enums)
			check(declaration.name, false, declaration.span);
		for (declaration in ast.abstracts)
			check(declaration.name, false, declaration.span);
		for (declaration in ast.interfaces)
			check(declaration.name, false, declaration.span);
		for (declaration in ast.classes)
			check(declaration.name, declaration.visibility == AstVisibility.Private, declaration.span);
	}

	function indexDeclarations(moduleName:String, ast:compiler.syntax.Ast.AstProgram):Void {
		var packageName = ast.packageName;
		for (declaration in ast.aliases)
			indexDeclaration(ModuleCanonicalizer.typePath(moduleName, packageName, declaration.name,
				declaration.visibility),
				moduleName);
		for (declaration in ast.enums)
			indexDeclaration(ModuleCanonicalizer.typePath(moduleName, packageName, declaration.name,
				declaration.visibility),
				moduleName);
		for (declaration in ast.abstracts)
			indexDeclaration(ModuleCanonicalizer.typePath(moduleName, packageName, declaration.name,
				declaration.visibility),
				moduleName);
		for (declaration in ast.interfaces)
			indexDeclaration(ModuleCanonicalizer.typePath(moduleName, packageName, declaration.name,
				declaration.visibility),
				moduleName);
		for (declaration in ast.classes)
			indexDeclaration(ModuleCanonicalizer.typePath(moduleName, packageName, declaration.name,
				declaration.visibility),
				moduleName);
	}

	inline function indexDeclaration(name:String, moduleName:String):Void {
		declarationOwners.claim(name, moduleName);
	}

	function hasSourceModuleImport(imports:Array<compiler.syntax.Ast.AstImport>):Bool {
		for (entry in imports)
			if (importedSourceModules(entry.path).length > 0)
				return true;
		return false;
	}

	function importedDeclarationName(path:String):String {
		var modulePath = importModulePath(path),
			sourceModule = sourceModuleForDependency(modulePath);
		if (sourceModule == null || sourceModule == modulePath)
			return path;
		var packageName = QualifiedName.parentOrEmpty(sourceModule),
			nestedName = modulePath.removePrefix(sourceModule + ".");
		// `import pkg.Module.member` names a function declared in the module or a static member of its main class (as in
		// Haxe), which keeps its module qualifier so that a bare use resolves to it. Types are named by package instead.
		if (!nestedName.contains(".") && isImportedMember(sourceModule, nestedName))
			return sourceModule + "." + nestedName;
		return packageName.isEmpty() ? nestedName : packageName + "." + nestedName;
	}

	/**
	 * Whether `name` is a function declared at the top of the module, or else a static function or field of the class that
	 * shares the module's name with no type of that name declared in the module.
	 */
	function isImportedMember(moduleName:String, name:String):Bool {
		var ast = moduleAst(moduleName);
		if (ast == null)
			return false;
		var entry = importedMembers.get(moduleName);
		if (entry == null || entry.ast != ast) {
			entry = {ast: ast, members: importedMembersOf(moduleName, ast)};
			importedMembers.set(moduleName, entry);
		}
		return entry.members.exists(name);
	}

	/** The names `import module.name` takes as members of `moduleName`, worked out once per parsed module (see `isImportedMember`). */
	static function importedMembersOf(moduleName:String, ast:compiler.syntax.Ast.AstProgram):Map<String, Bool> {
		var members:Map<String, Bool> = [], typeNames:Map<String, Bool> = [];
		for (declaration in ast.functions)
			members.set(declaration.name, true);
		for (declaration in ast.classes)
			typeNames.set(declaration.name, true);
		for (declaration in ast.enums)
			typeNames.set(declaration.name, true);
		for (declaration in ast.abstracts)
			typeNames.set(declaration.name, true);
		for (declaration in ast.interfaces)
			typeNames.set(declaration.name, true);
		for (declaration in ast.aliases)
			typeNames.set(declaration.name, true);
		// Module-level variables are members of the module, as its functions are (ModuleFields).
		if (ast.fields != null)
			for (field in ast.fields)
				members.set(field.name, true);
		var mainName = QualifiedName.last(moduleName);
		for (declaration in ast.classes)
			if (declaration.name == mainName) {
				for (method in declaration.methods)
					if (method.isStatic && !typeNames.exists(method.name))
						members.set(method.name, true);
				for (field in declaration.fields)
					if (field.isStatic && !typeNames.exists(field.name))
						members.set(field.name, true);
			}
		return members;
	}

	function sourceModuleForDependency(path:String):Null<String> {
		var candidate = importModulePath(path);
		while (true) {
			sourceLoader.load(candidate, modules);
			if (modules.exists(candidate))
				return candidate;
			recordRead(candidate);
			var parent = QualifiedName.parentOrEmpty(candidate);
			if (parent.isEmpty())
				return null;
			candidate = parent;
		}
	}

	function importedSourceModules(path:String):Array<String> {
		var modulePath = importModulePath(path);
		if (!isWildcardImport(path)) {
			var sourceModule = sourceModuleForDependency(modulePath);
			return sourceModule == null ? [] : [sourceModule];
		}
		// A wildcard can target either a module (`Module.*`) or a package
		// (`package.*`). Prefer the exact module when one exists.
		sourceLoader.load(modulePath, modules);
		if (modules.exists(modulePath))
			return [modulePath];
		if (resolutionReads != null) {
			recordRead(modulePath);
			recordRead(modulePath + ".*");
		}
		return sourceLoader.loadPackage(modulePath, modules);
	}

	public function loadSourceModuleDependency(path:String):Null<String>
		return sourceModuleForDependency(path);

	/** A dotted type path that starts with a module or type name (capitalised), not a package. */
	static function isModuleRelativePath(path:String):Bool {
		if (!path.contains("."))
			return false;
		var first = path.codePointAt(path.startIndex());
		return first >= "A".code && first <= "Z".code;
	}

	static function isPlatformDependency(path:String):Bool {
		var root = QualifiedName.first(path);
		return root == "haxe" || root == "sys" || root == "hl" || compiler.runtime.BuiltinMethods.isType(root)
			|| root == StdlibNames.REFLECT
			|| root == StdlibNames.STD || root == StdlibNames.STRING_TOOLS || root == "Type";
	}

	function checkCompatDependency(state:ModuleState, moduleName:String):Void {
		if ((options != null && options.compatHaxe) || state.source.isStandardLibrarySource)
			return;
		if (!isGatedCompatModule(moduleName))
			return;
		var target = modules.get(moduleName);
		if (target != null && target.source.isStandardLibrarySource)
			rejectCompatModule(state, moduleName);
	}

	function rejectCompatModule(state:ModuleState, path:String, ?span:compiler.core.Source.SourceSpan):Void {
		var replacement = compatSuggestion(path);
		var diagnostic = new compiler.core.Diagnostic(DiagnosticCode.MISSING_MODULE,
			'Legacy Haxe 4 module "$path" is not enabled by default; use $replacement or enable Haxe 4 compatibility with --compat=haxe (or compat = ["haxe"] in haxeon.toml)',
			span ?? state.source.span(0, 0));
		state.diagnostics.push(diagnostic);
		throw new CompileError(diagnostic);
	}

	/** Whether `path` is a legacy Haxe 4 compatibility module gated behind `--compat=haxe` (ADR 0047). */
	static function isGatedCompatModule(path:String):Bool {
		if (path == "haxe" || StringTools.startsWith(path, "haxe."))
			return true;
		if (path == "sys" || StringTools.startsWith(path, "sys."))
			return true;
		if (path == "hl" || StringTools.startsWith(path, "hl."))
			return true;
		return matchesCompatPath(path, "EReg")
			|| matchesCompatPath(path, "Date")
			|| matchesCompatPath(path, "DateTools")
			|| matchesCompatPath(path, "Lambda")
			|| matchesCompatPath(path, "StringTools")
			|| matchesCompatPath(path, "Xml")
			|| matchesCompatPath(path, "List")
			|| matchesCompatPath(path, "StringBuf")
			|| matchesCompatPath(path, "Sys")
			|| matchesCompatPath(path, "Std")
			|| matchesCompatPath(path, "Type")
			|| matchesCompatPath(path, "Reflect");
	}

	static inline function matchesCompatPath(path:String, prefix:String):Bool
		return path == prefix || StringTools.startsWith(path, prefix + ".");

	static function compatSuggestion(path:String):String {
		if (matchesCompatPath(path, "haxe.PosInfos"))
			return "std.SourceLocation";
		if (matchesCompatPath(path, "haxe.CallStack"))
			return "std.StackTrace";
		if (matchesCompatPath(path, "haxe.Int64"))
			return "Int64 or std.Int64";
		if (matchesCompatPath(path, "haxe.Exception"))
			return "Exception (std.Exception)";
		if (matchesCompatPath(path, "haxe.ValueException"))
			return "ValueException (std.ValueException)";
		if (matchesCompatPath(path, "haxe.Rest"))
			return "std.Rest";
		if (matchesCompatPath(path, "haxe.Json"))
			return "std.json.Json";
		if (matchesCompatPath(path, "haxe.io.Bytes"))
			return "std.bytes.Bytes";
		if (matchesCompatPath(path, "haxe.io.Path"))
			return "std.fs.Path";
		if (matchesCompatPath(path, "haxe.crypto.Sha256"))
			return "std.crypto.Sha256";
		if (matchesCompatPath(path, "haxe.crypto.Base64"))
			return "std.encoding.Base64";
		if (matchesCompatPath(path, "haxe.Timer"))
			return "std.time.Instant or std.time.Clock";
		if (matchesCompatPath(path, "sys.FileSystem") || matchesCompatPath(path, "sys.io.File"))
			return "std.fs.Files";
		if (matchesCompatPath(path, "sys.io.Process"))
			return "std.process.Command";
		if (StringTools.startsWith(path, "sys.net."))
			return "std.net.*";
		if (StringTools.startsWith(path, "sys.thread."))
			return "std.thread.*";
		if (matchesCompatPath(path, "hl.Gc"))
			return "std.memory.Collector";
		if (matchesCompatPath(path, "hl.Bytes"))
			return "runtime.RawBytes or runtime.memory.RawPtr";
		if (matchesCompatPath(path, "hl.Abstract"))
			return "runtime.NativeHandle";
		if (matchesCompatPath(path, "hl"))
			return "std.memory.Collector, runtime.RawBytes, or runtime.NativeHandle";
		if (matchesCompatPath(path, "EReg"))
			return "std.regex.Regex";
		if (matchesCompatPath(path, "Date"))
			return "std.time.DateTime or std.time.Clock";
		if (matchesCompatPath(path, "DateTools"))
			return "std.time.*";
		if (matchesCompatPath(path, "Lambda"))
			return "Array methods or std.iter.*";
		if (matchesCompatPath(path, "StringTools"))
			return "String methods or std.text.*";
		if (matchesCompatPath(path, "Xml"))
			return "std.*";
		if (matchesCompatPath(path, "List"))
			return "Array or std.collections.Deque";
		if (matchesCompatPath(path, "StringBuf"))
			return "std.text.StringBuilder or std.bytes.BytesBuffer";
		if (matchesCompatPath(path, "Sys"))
			return "println, std.process.*, std.io.Stdio, or std.fs.*";
		if (matchesCompatPath(path, "Std"))
			return "'$value', Math.trunc, is, Int.parse/Float.parse, or std.random.*";
		if (matchesCompatPath(path, "Type"))
			return "is, std.Class, std.Enum, or pattern matching";
		if (matchesCompatPath(path, "Reflect"))
			return "std.Comparison, std.json.JsonValue, or typed fields";
		return "std.*";
	}

	/** Declares the module's classes, with their fields and methods, in the session's registry of runtime types. */
	function declareClasses(state:ModuleState, ?precomputed:Array<PrecomputedClassDecl>):Void {
		var declarations = precomputed != null ? precomputed : buildDeclaredClasses(state.name, state.parsedAst());
		for (entry in declarations)
			types.declareClass(entry.className, entry.base, entry.fields, entry.methods, entry.isValue);
	}

	static function buildDeclaredClasses(moduleName:String,
			ast:compiler.syntax.Ast.AstProgram):Array<PrecomputedClassDecl> {
		if (ast.classes.length == 0)
			return [];
		var definitions:Map<String, compiler.syntax.Ast.AstType> = [
			for (alias in ast.aliases) alias.name => alias.type
		];
		var result:Array<PrecomputedClassDecl> = [];
		for (classDecl in ast.classes) {
			var className = ModuleCanonicalizer.typePath(moduleName, ast.packageName, classDecl.name,
				classDecl.visibility),
				base = classDecl.base;
			var fields:Array<compiler.types.TypeRegistry.DeclaredField> = [for (field in classDecl.fields)
				{
					name: field.name,
					type: SemanticSignature.parsedWithDefinitions(field.type
						?? compiler.syntax.Ast.AstType.InferredType,
						definitions)
				}],
				methods:Array<compiler.types.TypeRegistry.DeclaredMethod> = [for (method in classDecl.methods)
					{
						name: method.name,
						signature: SemanticSignature.parsedFunctionWithDefinitions(method, definitions)
					}];
			var isValue = classDecl.isStruct == true, isNativeValue = false;
			for (metadata in classDecl.metadata)
				if (metadata.name == "value")
					isValue = true;
				else if (metadata.name == "repr" && metadata.arguments.length == 1)
					switch metadata.arguments[0] {
						case compiler.syntax.Ast.AstExpression.StringLiteral("C", _):
							isNativeValue = true;
						case _:
					}
			result.push({
				className: className,
				base: base == null ? null : SemanticSignature.parsedWithDefinitions(base, definitions),
				fields: fields,
				methods: methods,
				isValue: isValue && !isNativeValue
			});
		}
		return result;
	}
}

private typedef PrecomputedClassDecl = {
	final className:String;
	final base:Null<String>;
	final fields:Array<compiler.types.TypeRegistry.DeclaredField>;
	final methods:Array<compiler.types.TypeRegistry.DeclaredMethod>;
	final isValue:Bool;
}

/** A module's source parsed ahead of its own parse, for an import lookup. */
private class LookupParse {
	public final source:compiler.core.Source.SourceFile;
	public final defines:Array<String>;
	public final tokens:TokenTable;
	public final ast:compiler.syntax.Ast.AstProgram;

	public final embeddedInputs:Array<compiler.core.EmbeddedText.EmbeddedInput>;

	/** The parser's warnings (`Parser.warnings`). */
	public final warnings:Array<compiler.core.Diagnostic>;

	/** What `@:only` left out for this target (`TargetOnly`). */
	public final leftOut:Array<TargetOnly.LeftOutDeclaration>;

	/** Pre-scanned body dependencies from parallel `prefetchParses`, or null for lookup-only parses. */
	public final scanned:Null<ScannedDependencies>;

	/** Pre-extracted warning suppressions from parallel `prefetchParses`, or null for lookup-only parses. */
	public final warningSuppressions:Null<compiler.WarningRule.WarningSuppressions>;

	/** Precomputed `TypeRegistry.declareClass` payloads from parallel `prefetchParses`. */
	public final declaredClasses:Null<Array<PrecomputedClassDecl>>;

	public function new(source, defines, tokens, ast, embeddedInputs, warnings, leftOut,
			?scanned:ScannedDependencies, ?warningSuppressions:compiler.WarningRule.WarningSuppressions,
			?declaredClasses:Array<PrecomputedClassDecl>) {
		this.source = source;
		this.defines = defines;
		this.tokens = tokens;
		this.ast = ast;
		this.embeddedInputs = embeddedInputs;
		this.warnings = warnings;
		this.leftOut = leftOut;
		this.scanned = scanned;
		this.warningSuppressions = warningSuppressions;
		this.declaredClasses = declaredClasses;
	}
}
