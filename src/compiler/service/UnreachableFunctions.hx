package compiler.service;

import compiler.CompilerBase;
import compiler.CompilerBase.BaseAnalysisResult;
import compiler.CompilerBase.BaseCompileResult;
import compiler.core.Source.SourceSpan;
import compiler.ir.Ir.IrProgram;
import compiler.ir.analysis.IrReachability;
import compiler.modules.ModuleReachability;
import compiler.semantic.ModuleCanonicalizer;
import compiler.semantic.ModuleFields;
import compiler.semantic.TypeStatics;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFieldAccess;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.AstVisibility;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.FunctionOriginKind;
import compiler.types.TypedAst.ParameterOperation;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedExprKind;
import compiler.types.TypedBody.TypedStmtKind;

/** A source function the program's entry or library public API never reaches. */
typedef UnreachableFunction = {
	/** Its canonical name, as the program's functions are named (`Box.get`, `app.Tools.used`). */
	final name:String;

	/** The module that declares it. */
	final module:String;

	/** Its name in the source, at its declaration. */
	final span:SourceSpan;
}

/** Result of typed reachability analysis: the functions not reached in the checked modules and every canonical name reached. */
typedef UnreachableAnalysis = {
	final unreached:Array<UnreachableFunction>;
	final reached:Map<String, Bool>;
}

/** Collected roots from AST metadata and library public API declarations. */
private typedef CollectedRoots = {
	final functions:Array<String>;
	final instantiatedClasses:Array<String>;
	final staticInitClasses:Array<String>;
	final dispatches:Array<{type:String, isInterface:Bool, method:String}>;
	final externalOverridesByClass:Map<String, Array<String>>;
}

/** Module-local `@:keep`/`@:expose`/`@:native`/`@:test`/`__init__` roots cached once per module. */
private typedef AlwaysModuleRoots = {
	final functions:Array<String>;
	final instantiatedClasses:Array<String>;
	final staticInitClasses:Array<String>;
	final dispatches:Array<{type:String, isInterface:Bool, method:String}>;
}

/** Pre-indexed metadata for one class in a `TypedReachabilityIndex`. */
private typedef IndexedClass = {
	final name:String;
	final module:Null<String>;
	final isValue:Bool;
	final specializationArguments:Null<Array<CompilerType>>;
	final hasStaticInits:Bool;
}

/**
 * Reusable reachability index built once from a typed `Compiler` analysis (`UnreachableFunctions.indexTyped`), enabling
 * fast per-member reachability queries over a shared multi-member `TypedProgram` with strict module-set isolation.
 */
class TypedReachabilityIndex {
	public final compiler:CompilerBase;
	public final typed:TypedProgram;
	public final exactFunctions:Map<String, TypedFunction> = [];
	public final functionModule:Map<String, Null<String>> = [];
	public final checkedByOrigin:Map<String, Array<TypedFunction>> = [];
	public final keptFunctionsByModule:Map<String, Array<TypedFunction>> = [];
	public final syntheticKeptFunctions:Array<TypedFunction> = [];
	public final classesByModule:Map<String, Array<IndexedClass>> = [];
	public final syntheticClasses:Array<IndexedClass> = [];
	public final classInfo:Map<String, IndexedClass> = [];
	public final classBase:Map<String, String> = [];
	public final classAncestors:Map<String, Array<String>> = [];
	public final classAllInterfaces:Map<String, Array<String>> = [];
	public final classMethods:Map<String, Map<String, String>> = [];
	public final specializationOriginOfClass:Map<String, String> = [];
	public final staticInitsByClass:Map<String, Array<TypedBody>> = [];
	public final instanceInitsByClass:Map<String, Array<TypedBody>> = [];
	public final nativeResults:Map<String, String> = [];
	public final classByName:Map<String, AstClass> = [];
	public final classOwnerModule:Map<String, String> = [];
	public final typeOwnerModule:Map<String, String> = [];
	final moduleByPhysicalPath:Map<String, String> = [];
	final moduleByFilePath:Map<String, String> = [];
	final alwaysRootsCache:Map<String, AlwaysModuleRoots> = [];

	public function new(compiler:CompilerBase, typed:TypedProgram, checkedBodies:Array<TypedFunction>) {
		this.compiler = compiler;
		this.typed = typed;
		buildIndex(checkedBodies);
	}

	function moduleOfSpan(span:SourceSpan):Null<String> {
		var mod = moduleByPhysicalPath.get(span.file.physicalPath);
		if (mod == null) {
			mod = moduleByFilePath.get(span.file.path);
			if (mod == "")
				mod = null;
		}
		return mod;
	}

	function buildIndex(checkedBodies:Array<TypedFunction>):Void {
		var semantic = compiler.state.semanticProgram;
		var declarations = semantic == null ? null : semantic.declarations;
		if (declarations != null)
			for (name => decl in declarations.classes.withoutReads())
				classByName.set(name, decl);

		for (modName => state in compiler.modules) {
			moduleByPhysicalPath.set(state.source.physicalPath, modName);
			if (!moduleByFilePath.exists(state.source.path))
				moduleByFilePath.set(state.source.path, modName);
			else if (moduleByFilePath.get(state.source.path) != modName)
				// Relative source.path is ambiguous across modules; rely on physicalPath.
				moduleByFilePath.set(state.source.path, "");
			if (state.ast == null)
				continue;
			var ast = state.parsedAst();
			for (decl in ast.classes) {
				var owner = ModuleCanonicalizer.typePath(modName, ast.packageName, decl.name, decl.visibility);
				classOwnerModule.set(owner, modName);
				typeOwnerModule.set(owner, modName);
				if (!classByName.exists(owner))
					classByName.set(owner, decl);
			}
			for (decl in ast.interfaces) {
				var owner = ModuleCanonicalizer.typePath(modName, ast.packageName, decl.name, decl.visibility);
				typeOwnerModule.set(owner, modName);
			}
			for (decl in ast.enums) {
				var owner = ModuleCanonicalizer.typePath(modName, ast.packageName, decl.name, decl.visibility);
				typeOwnerModule.set(owner, modName);
			}
			for (decl in ast.abstracts) {
				var owner = ModuleCanonicalizer.typePath(modName, ast.packageName, decl.name, decl.visibility);
				typeOwnerModule.set(owner, modName);
			}
		}

		for (fn in typed.functions) {
			exactFunctions.set(fn.name, fn);
			var mod = moduleOfSpan(fn.span);
			if (mod != null)
				functionModule.set(fn.name, mod);
			if (fn.isKept == true || fn.isExposed == true) {
				if (mod == null)
					syntheticKeptFunctions.push(fn);
				else {
					var list = keptFunctionsByModule.get(mod);
					if (list == null) {
						list = [];
						keptFunctionsByModule.set(mod, list);
					}
					list.push(fn);
				}
			}
		}
		for (fn in checkedBodies) {
			if (!exactFunctions.exists(fn.name)) {
				exactFunctions.set(fn.name, fn);
				var mod = moduleOfSpan(fn.span);
				if (mod != null)
					functionModule.set(fn.name, mod);
			}
			var origin = fn.origin;
			if (origin != null && fn.originKind != FunctionOriginKind.Lambda) {
				var list = checkedByOrigin.get(origin);
				if (list == null) {
					list = [];
					checkedByOrigin.set(origin, list);
				}
				list.push(fn);
			}
		}

		// Interface base chains from typed and semantic declarations.
		var interfaceBases:Map<String, Array<String>> = [];
		for (iface in typed.interfaces)
			interfaceBases.set(iface.name, iface.bases.copy());
		if (declarations != null)
			for (name => decl in declarations.interfaces.withoutReads())
				if (!interfaceBases.exists(name)) {
					var bases:Array<String> = [];
					for (base in decl.bases) {
						var baseName = UnreachableFunctions.baseTypeName(base);
						if (baseName != null)
							bases.push(baseName);
					}
					interfaceBases.set(name, bases);
				}

		function recordMethod(className:String, shortName:String, fnName:String):Void {
			var table = classMethods.get(className);
			if (table == null) {
				table = [];
				classMethods.set(className, table);
			}
			if (!table.exists(shortName))
				table.set(shortName, fnName);
		}

		var classInterfaces:Map<String, Array<String>> = [];
		var allClassNames:Array<String> = [], classSeen:Map<String, Bool> = [];
		var classModuleTemp:Map<String, Null<String>> = [];
		var classIsValueTemp:Map<String, Bool> = [];
		var classSpecArgsTemp:Map<String, Null<Array<CompilerType>>> = [];

		function registerClass(name:String, base:Null<String>, ifaces:Array<String>, isValue:Bool,
				mod:Null<String>, specArgs:Null<Array<CompilerType>>):Void {
			if (!classSeen.exists(name)) {
				classSeen.set(name, true);
				allClassNames.push(name);
			}
			if (mod != null && !classModuleTemp.exists(name))
				classModuleTemp.set(name, mod);
			if (specArgs != null && !classSpecArgsTemp.exists(name))
				classSpecArgsTemp.set(name, specArgs);
			if (base != null && !classBase.exists(name))
				classBase.set(name, base);
			var existing = classInterfaces.get(name);
			if (existing == null)
				classInterfaces.set(name, ifaces.copy());
			else
				for (iface in ifaces)
					if (existing.indexOf(iface) < 0)
						existing.push(iface);
			if (isValue)
				classIsValueTemp.set(name, true);
		}

		for (c in typed.classes) {
			var mod = moduleOfSpan(c.span);
			if (mod == null)
				mod = classOwnerModule.get(c.specializationOrigin ?? c.name);
			registerClass(c.name, c.base, c.interfaces, c.isValue == true, mod, c.specializationArguments);
			if (c.specializationOrigin != null)
				specializationOriginOfClass.set(c.name, c.specializationOrigin);
			for (method in c.methods)
				if (!method.isStatic)
					recordMethod(c.name, UnreachableFunctions.shortNameOf(method.name), method.name);
			for (field in c.fields) {
				var init = field.initializer;
				if (init == null)
					continue;
				if (field.isStatic) {
					var list = staticInitsByClass.get(c.name);
					if (list == null) {
						list = [];
						staticInitsByClass.set(c.name, list);
					}
					list.push(init);
				} else {
					var list = instanceInitsByClass.get(c.name);
					if (list == null) {
						list = [];
						instanceInitsByClass.set(c.name, list);
					}
					list.push(init);
				}
			}
		}

		// Also index generic classes (which may not appear in `typed.classes` when unspecialized).
		if (declarations != null)
			for (name => decl in declarations.classes.withoutReads()) {
				var ifaces:Array<String> = [];
				for (iface in decl.interfaces) {
					var ifaceName = UnreachableFunctions.baseTypeName(iface);
					if (ifaceName != null)
						ifaces.push(ifaceName);
				}
				var mod = classOwnerModule.get(name);
				if (mod == null)
					mod = moduleOfSpan(decl.span);
				registerClass(name, UnreachableFunctions.baseTypeName(decl.base), ifaces, decl.isStruct == true, mod,
					null);
				for (method in decl.methods)
					if (!method.isStatic)
						recordMethod(name, method.name, name + "." + method.name);
			}

		// Ensure any instance methods in `exactFunctions` / `checkedBodies` are in `classMethods`.
		for (fn in exactFunctions)
			if (!fn.isStatic && fn.owner != null) {
				var owner:String = fn.owner;
				var short = UnreachableFunctions.shortNameOf((fn.origin != null
					&& fn.originKind != FunctionOriginKind.Lambda) ? fn.origin : fn.name);
				recordMethod(owner, short, fn.name);
			}

		// Precompute each class's transitive ancestors and transitive implemented interfaces.
		function collectIfaceTransitive(iface:String, visited:Map<String, Bool>, out:Array<String>):Void {
			if (visited.exists(iface))
				return;
			visited.set(iface, true);
			out.push(iface);
			var bases = interfaceBases.get(iface);
			if (bases != null)
				for (base in bases)
					collectIfaceTransitive(base, visited, out);
		}

		for (name in allClassNames) {
			var ancestors:Array<String> = [],
				ifacesOut:Array<String> = [],
				seen:Map<String, Bool> = [],
				ifaceSeen:Map<String, Bool> = [];
			var current:Null<String> = name;
			while (current != null && !seen.exists(current)) {
				seen.set(current, true);
				ancestors.push(current);
				var ifaces = classInterfaces.get(current);
				if (ifaces != null)
					for (iface in ifaces)
						collectIfaceTransitive(iface, ifaceSeen, ifacesOut);
				current = classBase.get(current);
			}
			classAncestors.set(name, ancestors);
			if (ifacesOut.length > 0)
				classAllInterfaces.set(name, ifacesOut);

			var mod = classModuleTemp.get(name);
			var info:IndexedClass = {
				name: name,
				module: mod,
				isValue: classIsValueTemp.exists(name),
				specializationArguments: classSpecArgsTemp.get(name),
				hasStaticInits: staticInitsByClass.exists(name)
			};
			classInfo.set(name, info);
			if (mod == null)
				syntheticClasses.push(info);
			else {
				var list = classesByModule.get(mod);
				if (list == null) {
					list = [];
					classesByModule.set(mod, list);
				}
				list.push(info);
			}
		}

		// Natives returning class instances.
		for (native in typed.natives) {
			var returned = UnreachableFunctions.classNameOfType(native.result);
			if (returned != null)
				nativeResults.set(native.name, returned);
		}
	}

	/**
	 * True when `entryModule` exists in this compiler and defines a valid zero-argument `Int`/`Void` entry point,
	 * matching `ProgramTyper`'s `requireMain` validation.
	 */
	public function hasValidExecutableEntry(entryModule:String):Bool {
		if (entryModule == ModuleReachability.NO_ENTRY || !compiler.modules.exists(entryModule))
			return false;
		var entryPoint = compiler.state.executableEntryPoint(entryModule);
		var fn = exactFunctions.get(entryPoint);
		if (fn == null || fn.arguments.length != 0)
			return false;
		return switch fn.result {
			case TInt | TVoid: true;
			default: false;
		};
	}

	/**
	 * Runs reachability analysis scoped to `programModules` (a single member's reachable module set), returning
	 * unreached functions in `checkedModules` and all canonical names reached by this program.
	 */
	public function findInProgram(programModules:Array<String>, checkedModules:Array<String>,
			?libraryModules:Map<String, Bool>, ?entryModule:String, ?exported:Array<String>,
			isolateProgram:Bool = true):UnreachableAnalysis {
		var programSet:Null<Map<String, Bool>> = isolateProgram ? [for (name in programModules) name => true] : null;
		var extra = collectRootsFor(programModules, libraryModules);
		var entryPoint:Null<String> = null;
		if (entryModule != null && entryModule != ModuleReachability.NO_ENTRY)
			entryPoint = compiler.state.executableEntryPoint(entryModule);
		var walk = new TypedReachability(this, programModules, programSet, extra, entryPoint, exported,
			libraryModules);
		var reached = walk.run();
		return {
			unreached: UnreachableFunctions.collectUnreached(compiler, checkedModules, reached),
			reached: reached
		};
	}

	/** Checks whether every nominal type referenced in `types` belongs to `programSet` (or is external/stdlib). */
	public function typesInProgram(types:Null<Array<CompilerType>>, programSet:Map<String, Bool>):Bool {
		if (types == null || types.length == 0)
			return true;
		var seenAnon:Map<String, Bool> = [];
		for (t in types)
			if (!typeInProgram(t, programSet, seenAnon))
				return false;
		return true;
	}

	function typeInProgram(type:CompilerType, programSet:Map<String, Bool>, seenAnon:Map<String, Bool>):Bool
		return switch type {
			case TNullable(inner) | TArray(inner) | TIterator(inner):
				typeInProgram(inner, programSet, seenAnon);
			case TInstance(_, id, params):
				var owner = typeOwnerModule.get(id.name);
				if (owner != null && !programSet.exists(owner))
					return false;
				for (p in params)
					if (!typeInProgram(p, programSet, seenAnon))
						return false;
				true;
			case TAbstract(id, params, repr):
				var owner = typeOwnerModule.get(id.name);
				if (owner != null && !programSet.exists(owner))
					return false;
				for (p in params)
					if (!typeInProgram(p, programSet, seenAnon))
						return false;
				typeInProgram(repr, programSet, seenAnon);
			case TMap(k, v):
				typeInProgram(k, programSet, seenAnon) && typeInProgram(v, programSet, seenAnon);
			case TKeyPath(root, value, _):
				typeInProgram(root, programSet, seenAnon) && typeInProgram(value, programSet, seenAnon);
			case TFunction(args, ret, _):
				for (a in args)
					if (!typeInProgram(a, programSet, seenAnon))
						return false;
				typeInProgram(ret, programSet, seenAnon);
			case TAnonymous(name, fields):
				if (seenAnon.exists(name))
					return true;
				seenAnon.set(name, true);
				for (f in fields)
					if (!typeInProgram(f.type, programSet, seenAnon))
						return false;
				true;
			case TMonomorph(cell):
				cell.bound == null ? true : typeInProgram(cell.bound, programSet, seenAnon);
			default:
				true;
		};

	function alwaysRootsOf(moduleName:String):AlwaysModuleRoots {
		var cached = alwaysRootsCache.get(moduleName);
		if (cached != null)
			return cached;
		var functions:Array<String> = [],
			instantiatedClasses:Array<String> = [],
			staticInitClasses:Array<String> = [],
			dispatches:Array<{type:String, isInterface:Bool, method:String}> = [];
		var state = compiler.modules.get(moduleName);
		if (state != null && state.ast != null && !state.source.isStandardLibrarySource) {
			var ast = state.parsedAst();
			for (fn in ast.functions)
				if (!UnreachableFunctions.isExternFunction(fn) && UnreachableFunctions.hasRootMetadata(fn.metadata))
					functions.push(ModuleCanonicalizer.canonicalName(moduleName, fn.name));
			for (decl in ast.classes) {
				if (decl.isExtern == true)
					continue;
				var owner = ModuleCanonicalizer.typePath(moduleName, ast.packageName, decl.name, decl.visibility);
				var classKept = UnreachableFunctions.hasTypeRootMetadata(decl.metadata);
				if (classKept) {
					instantiatedClasses.push(owner);
					staticInitClasses.push(owner);
				}
				for (method in decl.methods) {
					if (UnreachableFunctions.isExternFunction(method))
						continue;
					if (classKept || UnreachableFunctions.hasRootMetadata(method.metadata)
						|| (method.isStatic && method.name == "__init__")) {
						functions.push(ModuleCanonicalizer.canonicalName(moduleName, owner + "." + method.name));
						if (!method.isStatic && method.name != "new")
							dispatches.push({type: owner, isInterface: false, method: method.name});
					}
				}
			}
			for (decl in ast.abstracts) {
				if (decl.isExtern == true)
					continue;
				var owner = ModuleCanonicalizer.typePath(moduleName, ast.packageName, decl.name, decl.visibility);
				var absKept = UnreachableFunctions.hasTypeRootMetadata(decl.metadata);
				if (absKept)
					staticInitClasses.push(TypeStatics.storageName(owner));
				for (method in decl.methods) {
					if (UnreachableFunctions.isExternFunction(method))
						continue;
					if (absKept || UnreachableFunctions.hasRootMetadata(method.metadata))
						functions.push(ModuleCanonicalizer.canonicalName(moduleName, owner + "." + method.name));
				}
			}
		}
		var built:AlwaysModuleRoots = {
			functions: functions,
			instantiatedClasses: instantiatedClasses,
			staticInitClasses: staticInitClasses,
			dispatches: dispatches
		};
		alwaysRootsCache.set(moduleName, built);
		return built;
	}

	function collectRootsFor(programModules:Array<String>, libraryModules:Null<Map<String, Bool>>):CollectedRoots {
		var functions:Array<String> = [],
			functionSeen:Map<String, Bool> = [],
			instantiatedClasses:Array<String> = [],
			instantiatedSeen:Map<String, Bool> = [],
			staticInitClasses:Array<String> = [],
			staticInitSeen:Map<String, Bool> = [],
			dispatches:Array<{type:String, isInterface:Bool, method:String}> = [],
			dispatchSeen:Map<String, Bool> = [],
			externalOverridesByClass:Map<String, Array<String>> = [];

		inline function addFunction(name:String):Void
			if (!functionSeen.exists(name)) {
				functionSeen.set(name, true);
				functions.push(name);
			}
		inline function addInstantiated(name:String):Void
			if (!instantiatedSeen.exists(name)) {
				instantiatedSeen.set(name, true);
				instantiatedClasses.push(name);
			}
		inline function addStaticInit(name:String):Void
			if (!staticInitSeen.exists(name)) {
				staticInitSeen.set(name, true);
				staticInitClasses.push(name);
			}
		inline function addDispatch(type:String, isInterface:Bool, method:String):Void {
			var key = (isInterface ? "I:" : "C:") + type + "." + method;
			if (!dispatchSeen.exists(key)) {
				dispatchSeen.set(key, true);
				dispatches.push({type: type, isInterface: isInterface, method: method});
			}
		}

		var semantic = compiler.state.semanticProgram;
		var declarations = semantic == null ? null : semantic.declarations;

		function overrideIsLibraryRoot(owner:String, method:AstFunction):{isRoot:Bool, isExternal:Bool} {
			var decl = classByName.get(owner);
			var current = decl == null ? null : UnreachableFunctions.baseTypeName(decl.base);
			var seen:Map<String, Bool> = [];
			while (current != null && !seen.exists(current)) {
				seen.set(current, true);
				var baseDecl = classByName.get(current);
				if (baseDecl == null)
					return {isRoot: true, isExternal: true};
				var baseModule = classOwnerModule.get(current);
				var isExternal = libraryModules == null || baseModule == null || !libraryModules.exists(baseModule);
				var basePublicByDefault = baseDecl.isExtern == true
					|| UnreachableFunctions.hasMeta(baseDecl.metadata, "publicFields");
				for (inherited in baseDecl.methods) {
					if (inherited.name != method.name)
						continue;
					if (isExternal)
						return {isRoot: true, isExternal: true};
					if (inherited.visibility != AstVisibility.Unwritten || inherited.isOverride != true) {
						var basePublic = UnreachableFunctions.isPublicVisibility(inherited.visibility,
							basePublicByDefault);
						return {isRoot: basePublic, isExternal: false};
					}
					break;
				}
				current = UnreachableFunctions.baseTypeName(baseDecl.base);
			}
			return {isRoot: true, isExternal: true};
		}

		var rootedInterfaces:Map<String, Bool> = [];
		function rootInterfaceContract(ifaceName:String):Void {
			if (rootedInterfaces.exists(ifaceName))
				return;
			rootedInterfaces.set(ifaceName, true);
			var decls = declarations;
			if (decls == null)
				return;
			var iface = decls.interfaces.get(ifaceName);
			if (iface == null)
				return;
			for (method in iface.methods)
				if (method.visibility != AstVisibility.Private && method.visibility != AstVisibility.Internal)
					addDispatch(ifaceName, true, method.name);
			for (field in iface.fields)
				if (field.visibility != AstVisibility.Private && field.visibility != AstVisibility.Internal) {
					if (field.readAccess == AstFieldAccess.GetAccess)
						addDispatch(ifaceName, true, "get_" + field.name);
					if (field.writeAccess == AstFieldAccess.SetAccess)
						addDispatch(ifaceName, true, "set_" + field.name);
				}
			for (base in iface.bases) {
				var baseName = UnreachableFunctions.baseTypeName(base);
				if (baseName != null)
					rootInterfaceContract(baseName);
			}
		}

		for (moduleName in programModules) {
			var isLibrary = libraryModules != null && libraryModules.exists(moduleName);
			if (!isLibrary) {
				var always = alwaysRootsOf(moduleName);
				for (fn in always.functions)
					addFunction(fn);
				for (cls in always.instantiatedClasses)
					addInstantiated(cls);
				for (cls in always.staticInitClasses)
					addStaticInit(cls);
				for (d in always.dispatches)
					addDispatch(d.type, d.isInterface, d.method);
				continue;
			}
			var state = compiler.modules.get(moduleName);
			if (state == null || state.ast == null || state.source.isStandardLibrarySource)
				continue;
			var ast = state.parsedAst();

			// Module-level functions (default visibility is public).
			for (fn in ast.functions) {
				if (UnreachableFunctions.isExternFunction(fn))
					continue;
				var name = ModuleCanonicalizer.canonicalName(moduleName, fn.name);
				if (UnreachableFunctions.hasRootMetadata(fn.metadata)
					|| UnreachableFunctions.isPublicVisibility(fn.visibility, true)
					|| UnreachableFunctions.hasMeta(fn.metadata, "allow"))
					addFunction(name);
			}

			// Module-level fields (default visibility is public).
			var moduleFields = ast.fields;
			if (moduleFields != null) {
				var storage = ModuleFields.storageName(moduleName);
				for (field in moduleFields)
					if (UnreachableFunctions.isPublicVisibility(field.visibility, true)
						|| UnreachableFunctions.hasMeta(field.metadata, "allow")) {
						addStaticInit(storage);
						if (field.readAccess == AstFieldAccess.GetAccess)
							addFunction(ModuleCanonicalizer.canonicalName(moduleName, "get_" + field.name));
						if (field.writeAccess == AstFieldAccess.SetAccess)
							addFunction(ModuleCanonicalizer.canonicalName(moduleName, "set_" + field.name));
					}
			}

			// Public interfaces in library modules.
			for (decl in ast.interfaces)
				if (UnreachableFunctions.isPublicVisibility(decl.visibility, true)) {
					var ifaceName = ModuleCanonicalizer.typePath(moduleName, ast.packageName, decl.name,
						decl.visibility);
					rootInterfaceContract(ifaceName);
					for (method in decl.methods)
						if (method.visibility != AstVisibility.Private
							&& method.visibility != AstVisibility.Internal) {
							addDispatch(ifaceName, true, method.name);
							if (method.isDefault == true)
								addFunction(ModuleCanonicalizer.canonicalName(moduleName,
									ifaceName + "." + method.name));
						}
					for (field in decl.fields)
						if (field.visibility != AstVisibility.Private
							&& field.visibility != AstVisibility.Internal) {
							if (field.readAccess == AstFieldAccess.GetAccess)
								addDispatch(ifaceName, true, "get_" + field.name);
							if (field.writeAccess == AstFieldAccess.SetAccess)
								addDispatch(ifaceName, true, "set_" + field.name);
						}
				}

			// Classes and structs.
			for (decl in ast.classes) {
				if (decl.isExtern == true)
					continue;
				var owner = ModuleCanonicalizer.typePath(moduleName, ast.packageName, decl.name, decl.visibility);
				var classKept = UnreachableFunctions.hasTypeRootMetadata(decl.metadata);
				var classIsPublic = UnreachableFunctions.isPublicVisibility(decl.visibility, true);
				var publicByDefault = UnreachableFunctions.hasMeta(decl.metadata, "publicFields");
				var publicAccessors = UnreachableFunctions.collectPublicAccessors(decl.fields, publicByDefault);

				if (classKept || classIsPublic) {
					addInstantiated(owner);
					addStaticInit(owner);
				}

				var canonicalClass = classByName.get(owner);
				if (canonicalClass != null)
					for (iface in canonicalClass.interfaces) {
						var ifaceName = UnreachableFunctions.baseTypeName(iface);
						if (ifaceName != null) {
							var ifaceDecl = declarations == null ? null : declarations.interfaces.get(ifaceName);
							if (ifaceDecl == null
								|| UnreachableFunctions.isPublicVisibility(ifaceDecl.visibility, true))
								rootInterfaceContract(ifaceName);
						}
					}

				for (method in decl.methods) {
					if (UnreachableFunctions.isExternFunction(method))
						continue;
					var fnName = ModuleCanonicalizer.canonicalName(moduleName, owner + "." + method.name);
					var alwaysRoot = classKept || UnreachableFunctions.hasRootMetadata(method.metadata)
						|| (method.isStatic && method.name == "__init__");
					if (alwaysRoot) {
						addFunction(fnName);
						if (!method.isStatic && method.name != "new")
							addDispatch(owner, false, method.name);
						continue;
					}
					if (classIsPublic) {
						var isPublicMethod = UnreachableFunctions.isPublicVisibility(method.visibility,
							publicByDefault)
							|| publicAccessors.exists(method.name)
							|| UnreachableFunctions.hasMeta(method.metadata, "allow")
							|| UnreachableFunctions.hasMeta(method.metadata, "resolve")
							|| method.name == "toString";
						if (!isPublicMethod && method.isOverride == true) {
							var over = overrideIsLibraryRoot(owner, method);
							isPublicMethod = over.isRoot;
						}
						if (isPublicMethod) {
							addFunction(fnName);
							if (!method.isStatic && method.name != "new")
								addDispatch(owner, false, method.name);
						}
					} else if (UnreachableFunctions.hasMeta(method.metadata, "allow")) {
						addFunction(fnName);
						if (!method.isStatic && method.name != "new")
							addDispatch(owner, false, method.name);
					} else if (method.isOverride == true) {
						var over = overrideIsLibraryRoot(owner, method);
						if (over.isExternal) {
							var list = externalOverridesByClass.get(owner);
							if (list == null) {
								list = [];
								externalOverridesByClass.set(owner, list);
							}
							list.push(fnName);
						}
					}
				}
			}

			// Abstracts (including enum abstracts and raw enums).
			for (decl in ast.abstracts) {
				if (decl.isExtern == true)
					continue;
				var owner = ModuleCanonicalizer.typePath(moduleName, ast.packageName, decl.name, decl.visibility);
				var absKept = UnreachableFunctions.hasTypeRootMetadata(decl.metadata);
				var absIsPublic = UnreachableFunctions.isPublicVisibility(decl.visibility, true);
				var publicByDefault = UnreachableFunctions.hasMeta(decl.metadata, "publicFields");
				var publicAccessors = UnreachableFunctions.collectPublicAccessors(decl.fields, publicByDefault);
				if (absKept || absIsPublic)
					addStaticInit(TypeStatics.storageName(owner));
				for (method in decl.methods) {
					if (UnreachableFunctions.isExternFunction(method))
						continue;
					var fnName = ModuleCanonicalizer.canonicalName(moduleName, owner + "." + method.name);
					var alwaysRoot = absKept || UnreachableFunctions.hasRootMetadata(method.metadata);
					if (alwaysRoot) {
						addFunction(fnName);
						continue;
					}
					if (!absIsPublic) {
						if (UnreachableFunctions.hasMeta(method.metadata, "allow"))
							addFunction(fnName);
						continue;
					}
					var isPublicMethod = UnreachableFunctions.isPublicVisibility(method.visibility, publicByDefault)
						|| publicAccessors.exists(method.name)
						|| UnreachableFunctions.hasMeta(method.metadata, "allow")
						|| UnreachableFunctions.hasMeta(method.metadata, "op")
						|| UnreachableFunctions.hasMeta(method.metadata, "from")
						|| UnreachableFunctions.hasMeta(method.metadata, "to")
						|| UnreachableFunctions.hasMeta(method.metadata, "arrayAccess")
						|| UnreachableFunctions.hasMeta(method.metadata, "resolve")
						|| method.name == "toString";
					if (isPublicMethod)
						addFunction(fnName);
				}
			}

			// Public enums in library modules: root static field initializers and any public enum methods.
			for (decl in ast.enums)
				if (UnreachableFunctions.isPublicVisibility(decl.visibility, true)) {
					var owner = ModuleCanonicalizer.typePath(moduleName, ast.packageName, decl.name, decl.visibility);
					addStaticInit(TypeStatics.storageName(owner));
					for (method in decl.methods ?? [])
						if (!UnreachableFunctions.isExternFunction(method)
							&& (UnreachableFunctions.isPublicVisibility(method.visibility, false)
							|| UnreachableFunctions.hasMeta(method.metadata, "allow")
							|| method.name == "toString"))
							addFunction(ModuleCanonicalizer.canonicalName(moduleName, owner + "." + method.name));
				}
		}

		return {
			functions: functions,
			instantiatedClasses: instantiatedClasses,
			staticInitClasses: staticInitClasses,
			dispatches: dispatches,
			externalOverridesByClass: externalOverridesByClass
		};
	}
}

/**
 * The functions declared in some modules that their program never runs: neither the entry nor a `@:keep`, `@:expose`,
 * `@:native`, `@:test`, `__init__`, nor (for library modules) a `public` API declaration reaches them (calls, closures,
 * dispatch to classes the program constructs, reflection by name).
 *
 * `find` reads from a compile's whole IR program (`CompileResult.ir`, without inlining and without dropping unreached
 * functions). `findInTyped` runs directly over a typed analysis (`Compiler.analyze` with `readsBodies: true`), which works
 * for standalone libraries without an executable entry point and also walks unspecialized generic and abstract bodies
 * (`AnalysisResult.checkedBodies`).
 *
 * A source function is reached when a function made from it is: itself, or a specialization of it (`GenericSpecialization` /
 * `TypedFunction.origin`). A method a reached override replaces counts as reached: dispatch runs the override, but the method
 * is the contract it fulfils. A function the frontend never typed, which nothing named, is not in the program and so is
 * unreached. Interface methods, extern/native functions and enum methods are not reported.
 */
class UnreachableFunctions {
	/**
	 * The functions of `modules` (module names) that the compile `result` never reaches. A function
	 * a host calls by name (the live host's `start`, `tick`, ...) is reached when the compile exports it
	 * (`Compiler.setExportedFunctions`), as a live build does. When `libraryModules` is given, every `public` API
	 * declaration of those modules is also treated as a reachability root.
	 */
	public static function find(compiler:CompilerBase, result:BaseCompileResult, modules:Array<String>,
			?libraryModules:Map<String, Bool>):Array<UnreachableFunction> {
		var extra = collectRoots(compiler, result.moduleNames, libraryModules);
		var reached = reachedSources(result.ir, extra);
		return collectUnreached(compiler, modules, reached);
	}

	/**
	 * Builds a reusable `TypedReachabilityIndex` over `compiler.lastTypedProgram` and `analysis.checkedBodies` so
	 * multiple workspace members sharing one compiler can query isolated reachability without re-indexing.
	 */
	public static function indexTyped(compiler:CompilerBase, analysis:BaseAnalysisResult):Null<TypedReachabilityIndex> {
		var typed = compiler.lastTypedProgram;
		return typed == null ? null : new TypedReachabilityIndex(compiler, typed, analysis.checkedBodies);
	}

	/**
	 * The functions of `modules` that the typed analysis `analysis` never reaches.
	 *
	 * - When `entryModule` is non-null, its executable entry point (and any `exported` functions such as live host hooks)
	 *   are rooted, as well as all static field initializers of the program.
	 * - When `libraryModules` is non-null, every `public` API declaration in those modules (public module functions,
	 *   public classes/structs/abstracts/enums and their public methods, constructors, property accessors, operators,
	 *   conversions, static initializers, public interface contracts, and member-level `@:allow(...)` friend exports)
	 *   is treated as a reachability root.
	 * - `@:keep`, `@:expose`, `@:native`, `@:test`, and `__init__` are rooted in all modules.
	 */
	public static function findInTyped(compiler:CompilerBase, analysis:BaseAnalysisResult, modules:Array<String>,
			?libraryModules:Map<String, Bool>, ?entryModule:String,
			?exported:Array<String>):UnreachableAnalysis {
		var index = indexTyped(compiler, analysis);
		if (index == null)
			return {unreached: [], reached: []};
		return index.findInProgram(analysis.moduleNames, modules, libraryModules, entryModule, exported, false);
	}

	/** Collects the declared non-extern functions in `modules` whose canonical name is not in `reached`. */
	@:allow(compiler.service.TypedReachabilityIndex)
	static function collectUnreached(compiler:CompilerBase, modules:Array<String>,
			reached:Map<String, Bool>):Array<UnreachableFunction> {
		var found:Array<UnreachableFunction> = [];
		for (moduleName in modules) {
			var state = compiler.modules.get(moduleName);
			if (state == null || state.ast == null || state.source.isStandardLibrarySource)
				continue;
			var ast = state.parsedAst();
			function check(owner:Null<String>, fn:AstFunction):Void {
				if (isExternFunction(fn))
					return;
				var name = ModuleCanonicalizer.canonicalName(moduleName,
					owner == null ? fn.name : owner + "." + fn.name);
				if (!reached.exists(name))
					found.push({name: name, module: moduleName, span: fn.nameSpan ?? fn.span});
			}
			for (fn in ast.functions)
				check(null, fn);
			for (decl in ast.classes)
				if (decl.isExtern != true)
					for (method in decl.methods)
						check(ModuleCanonicalizer.typePath(moduleName, ast.packageName, decl.name, decl.visibility),
							method);
			for (decl in ast.abstracts)
				if (decl.isExtern != true)
					for (method in decl.methods)
						check(ModuleCanonicalizer.typePath(moduleName, ast.packageName, decl.name, decl.visibility),
							method);
		}
		found.sort((left, right) -> left.span.file.path == right.span.file.path ? left.span.start
			- right.span.start : std.Comparison.compare(left.span.file.path, right.span.file.path));
		return found;
	}

	/**
	 * The canonical names of the source functions `program` runs, counting what a reached override replaces. Besides its entry,
	 * it starts at the functions it keeps whether reached or not: `@:keep`, `@:expose`, exports, and any collected roots.
	 */
	static function reachedSources(program:IrProgram, extra:CollectedRoots):Map<String, Bool> {
		var roots = [for (fn in program.functions) if (fn.retention != Reachable) fn.name];
		for (name in extra.functions)
			roots.push(name);
		var reachable = IrReachability.functions(program, program.entryPoint, roots),
			sources:Map<String, Bool> = [],
			sourceOf:Map<String, String> = [];
		for (name in extra.functions)
			sources.set(name, true);
		for (fn in program.functions)
			switch fn.kind {
				case Ordinary:
					sourceOf.set(fn.name, fn.name);
				case GenericSpecialization(generic):
					sourceOf.set(fn.name, generic);
				default:
			}
		for (name => source in sourceOf)
			if (reachable.exists(compiler.core.Symbol.SymbolTable.intern(name)))
				sources.set(source, true);
		// A reached method makes the methods it overrides reached: walk each class's base chain.
		var objects:Map<String, compiler.ir.Ir.IrObject> =
			[for (object in program.objects) object.name => object];
		for (object in program.objects)
			for (method in object.methods)
				if (reachable.exists(method.functionName.symbolId())) {
					var base = object.base;
					while (base != null) {
						var ancestor = objects.get(base);
						if (ancestor == null)
							break;
						for (inherited in ancestor.methods) {
							var source = sourceOf.get(inherited.functionName.name);
							if (inherited.name == method.name && source != null)
								sources.set(source, true);
						}
						base = ancestor.base;
					}
				}
		return sources;
	}

	/**
	 * Collects reachability roots from AST metadata (`@:keep`, `@:expose`, `@:native`, `@:test`, `__init__`) across all
	 * `allModules`, plus every `public` API declaration and member-level `@:allow(...)` friend export in `libraryModules`
	 * (if given). Class-level `@:allow(...)` is intentionally not rooted here so unused private helpers remain catchable
	 * while actually-called cross-package members are marked reached by callers.
	 */
	static function collectRoots(compiler:CompilerBase, allModules:Array<String>,
			libraryModules:Null<Map<String, Bool>>):CollectedRoots {
		var functions:Array<String> = [],
			functionSeen:Map<String, Bool> = [],
			instantiatedClasses:Array<String> = [],
			instantiatedSeen:Map<String, Bool> = [],
			staticInitClasses:Array<String> = [],
			staticInitSeen:Map<String, Bool> = [],
			dispatches:Array<{type:String, isInterface:Bool, method:String}> = [],
			dispatchSeen:Map<String, Bool> = [],
			externalOverridesByClass:Map<String, Array<String>> = [];

		inline function addFunction(name:String):Void
			if (!functionSeen.exists(name)) {
				functionSeen.set(name, true);
				functions.push(name);
			}
		inline function addInstantiated(name:String):Void
			if (!instantiatedSeen.exists(name)) {
				instantiatedSeen.set(name, true);
				instantiatedClasses.push(name);
			}
		inline function addStaticInit(name:String):Void
			if (!staticInitSeen.exists(name)) {
				staticInitSeen.set(name, true);
				staticInitClasses.push(name);
			}
		inline function addDispatch(type:String, isInterface:Bool, method:String):Void {
			var key = (isInterface ? "I:" : "C:") + type + "." + method;
			if (!dispatchSeen.exists(key)) {
				dispatchSeen.set(key, true);
				dispatches.push({type: type, isInterface: isInterface, method: method});
			}
		}

		var semantic = compiler.state.semanticProgram;
		var declarations = semantic == null ? null : semantic.declarations;
		var classOwnerModule:Map<String, String> = [];
		var classByName:Map<String, AstClass> = [];
		if (declarations != null) {
			for (name => decl in declarations.classes.withoutReads())
				classByName.set(name, decl);
		}
		for (moduleName in allModules) {
			var state = compiler.modules.get(moduleName);
			if (state == null || state.ast == null)
				continue;
			var ast = state.parsedAst();
			for (decl in ast.classes) {
				var owner = ModuleCanonicalizer.typePath(moduleName, ast.packageName, decl.name, decl.visibility);
				classOwnerModule.set(owner, moduleName);
				if (!classByName.exists(owner))
					classByName.set(owner, decl);
			}
		}

		// Resolves whether an override method on `owner` overrides a public method or a method declared outside `libraryModules`.
		function overrideIsLibraryRoot(owner:String, method:AstFunction):{isRoot:Bool, isExternal:Bool} {
			var decl = classByName.get(owner);
			var current = decl == null ? null : baseTypeName(decl.base);
			var seen:Map<String, Bool> = [];
			while (current != null && !seen.exists(current)) {
				seen.set(current, true);
				var baseDecl = classByName.get(current);
				if (baseDecl == null)
					return {isRoot: true, isExternal: true};
				var baseModule = classOwnerModule.get(current);
				var isExternal = libraryModules == null || baseModule == null || !libraryModules.exists(baseModule);
				var basePublicByDefault = baseDecl.isExtern == true || hasMeta(baseDecl.metadata, "publicFields");
				for (inherited in baseDecl.methods) {
					if (inherited.name != method.name)
						continue;
					if (isExternal)
						return {isRoot: true, isExternal: true};
					if (inherited.visibility != AstVisibility.Unwritten || inherited.isOverride != true) {
						var basePublic = isPublicVisibility(inherited.visibility, basePublicByDefault);
						return {isRoot: basePublic, isExternal: false};
					}
					break;
				}
				current = baseTypeName(baseDecl.base);
			}
			// If the base chain leads outside known local declarations, treat as external contract.
			return {isRoot: true, isExternal: true};
		}

		// Track external/stdlib interfaces implemented by any class in `libraryModules` so their contracts are rooted.
		var rootedInterfaces:Map<String, Bool> = [];
		function rootInterfaceContract(ifaceName:String):Void {
			if (rootedInterfaces.exists(ifaceName))
				return;
			rootedInterfaces.set(ifaceName, true);
			var decls = declarations;
			if (decls == null)
				return;
			var iface = decls.interfaces.get(ifaceName);
			if (iface == null)
				return;
			for (method in iface.methods)
				if (method.visibility != AstVisibility.Private && method.visibility != AstVisibility.Internal)
					addDispatch(ifaceName, true, method.name);
			for (field in iface.fields)
				if (field.visibility != AstVisibility.Private && field.visibility != AstVisibility.Internal) {
					if (field.readAccess == AstFieldAccess.GetAccess)
						addDispatch(ifaceName, true, "get_" + field.name);
					if (field.writeAccess == AstFieldAccess.SetAccess)
						addDispatch(ifaceName, true, "set_" + field.name);
				}
			for (base in iface.bases) {
				var baseName = baseTypeName(base);
				if (baseName != null)
					rootInterfaceContract(baseName);
			}
		}

		for (moduleName in allModules) {
			var state = compiler.modules.get(moduleName);
			if (state == null || state.ast == null || state.source.isStandardLibrarySource)
				continue;
			var ast = state.parsedAst();
			var isLibrary = libraryModules != null && libraryModules.exists(moduleName);

			// Module-level functions (default visibility is public).
			for (fn in ast.functions) {
				if (isExternFunction(fn))
					continue;
				var name = ModuleCanonicalizer.canonicalName(moduleName, fn.name);
				if (hasRootMetadata(fn.metadata)
					|| (isLibrary && (isPublicVisibility(fn.visibility, true) || hasMeta(fn.metadata, "allow"))))
					addFunction(name);
			}

			// Module-level fields (default visibility is public).
			var moduleFields = ast.fields;
			if (isLibrary && moduleFields != null) {
				var storage = ModuleFields.storageName(moduleName);
				for (field in moduleFields)
					if (isPublicVisibility(field.visibility, true) || hasMeta(field.metadata, "allow")) {
						addStaticInit(storage);
						if (field.readAccess == AstFieldAccess.GetAccess)
							addFunction(ModuleCanonicalizer.canonicalName(moduleName, "get_" + field.name));
						if (field.writeAccess == AstFieldAccess.SetAccess)
							addFunction(ModuleCanonicalizer.canonicalName(moduleName, "set_" + field.name));
					}
			}

			// Public interfaces in library modules.
			if (isLibrary)
				for (decl in ast.interfaces)
					if (isPublicVisibility(decl.visibility, true)) {
						var ifaceName = ModuleCanonicalizer.typePath(moduleName, ast.packageName, decl.name,
							decl.visibility);
						rootInterfaceContract(ifaceName);
						for (method in decl.methods)
							if (method.visibility != AstVisibility.Private
								&& method.visibility != AstVisibility.Internal) {
								addDispatch(ifaceName, true, method.name);
								if (method.isDefault == true)
									addFunction(ModuleCanonicalizer.canonicalName(moduleName,
										ifaceName + "." + method.name));
							}
						for (field in decl.fields)
							if (field.visibility != AstVisibility.Private
								&& field.visibility != AstVisibility.Internal) {
								if (field.readAccess == AstFieldAccess.GetAccess)
									addDispatch(ifaceName, true, "get_" + field.name);
								if (field.writeAccess == AstFieldAccess.SetAccess)
									addDispatch(ifaceName, true, "set_" + field.name);
							}
					}

			// Classes and structs.
			for (decl in ast.classes) {
				if (decl.isExtern == true)
					continue;
				var owner = ModuleCanonicalizer.typePath(moduleName, ast.packageName, decl.name, decl.visibility);
				var classKept = hasTypeRootMetadata(decl.metadata);
				var classIsPublic = isLibrary && isPublicVisibility(decl.visibility, true);
				var publicByDefault = hasMeta(decl.metadata, "publicFields");
				var publicAccessors = collectPublicAccessors(decl.fields, publicByDefault);

				if (classKept || classIsPublic) {
					addInstantiated(owner);
					addStaticInit(owner);
				}

				if (isLibrary) {
					// Ensure interfaces implemented by any class in this library have their contracts rooted
					// (e.g. std.Disposable, std.Equatable, or dependency interfaces).
					var canonicalClass = classByName.get(owner);
					if (canonicalClass != null)
						for (iface in canonicalClass.interfaces) {
							var ifaceName = baseTypeName(iface);
							if (ifaceName != null) {
								var ifaceDecl = declarations == null ? null : declarations.interfaces.get(ifaceName);
								if (ifaceDecl == null || isPublicVisibility(ifaceDecl.visibility, true))
									rootInterfaceContract(ifaceName);
							}
						}
				}

				for (method in decl.methods) {
					if (isExternFunction(method))
						continue;
					var fnName = ModuleCanonicalizer.canonicalName(moduleName, owner + "." + method.name);
					var alwaysRoot = classKept || hasRootMetadata(method.metadata)
						|| (method.isStatic && method.name == "__init__");
					if (alwaysRoot) {
						addFunction(fnName);
						if (!method.isStatic && method.name != "new")
							addDispatch(owner, false, method.name);
						continue;
					}
					if (!isLibrary)
						continue;
					if (classIsPublic) {
						var isPublicMethod = isPublicVisibility(method.visibility, publicByDefault)
							|| publicAccessors.exists(method.name)
							|| hasMeta(method.metadata, "allow")
							|| hasMeta(method.metadata, "resolve")
							|| method.name == "toString";
						if (!isPublicMethod && method.isOverride == true) {
							var over = overrideIsLibraryRoot(owner, method);
							isPublicMethod = over.isRoot;
						}
						if (isPublicMethod) {
							addFunction(fnName);
							if (!method.isStatic && method.name != "new")
								addDispatch(owner, false, method.name);
						}
					} else if (hasMeta(method.metadata, "allow")) {
						addFunction(fnName);
						if (!method.isStatic && method.name != "new")
							addDispatch(owner, false, method.name);
					} else if (method.isOverride == true) {
						// For a private/internal subclass overriding an external/stdlib base method, root it once
						// the subclass is constructed (not unconditionally, so unconstructed dead private classes
						// are still flagged).
						var over = overrideIsLibraryRoot(owner, method);
						if (over.isExternal) {
							var list = externalOverridesByClass.get(owner);
							if (list == null) {
								list = [];
								externalOverridesByClass.set(owner, list);
							}
							list.push(fnName);
						}
					}
				}
			}

			// Abstracts (including enum abstracts and raw enums).
			for (decl in ast.abstracts) {
				if (decl.isExtern == true)
					continue;
				var owner = ModuleCanonicalizer.typePath(moduleName, ast.packageName, decl.name, decl.visibility);
				var absKept = hasTypeRootMetadata(decl.metadata);
				var absIsPublic = isLibrary && isPublicVisibility(decl.visibility, true);
				var publicByDefault = hasMeta(decl.metadata, "publicFields");
				var publicAccessors = collectPublicAccessors(decl.fields, publicByDefault);
				if (absKept || absIsPublic)
					addStaticInit(TypeStatics.storageName(owner));
				for (method in decl.methods) {
					if (isExternFunction(method))
						continue;
					var fnName = ModuleCanonicalizer.canonicalName(moduleName, owner + "." + method.name);
					var alwaysRoot = absKept || hasRootMetadata(method.metadata);
					if (alwaysRoot) {
						addFunction(fnName);
						continue;
					}
					if (!absIsPublic) {
						if (isLibrary && hasMeta(method.metadata, "allow"))
							addFunction(fnName);
						continue;
					}
					var isPublicMethod = isPublicVisibility(method.visibility, publicByDefault)
						|| publicAccessors.exists(method.name)
						|| hasMeta(method.metadata, "allow")
						|| hasMeta(method.metadata, "op")
						|| hasMeta(method.metadata, "from")
						|| hasMeta(method.metadata, "to")
						|| hasMeta(method.metadata, "arrayAccess")
						|| hasMeta(method.metadata, "resolve")
						|| method.name == "toString";
					if (isPublicMethod)
						addFunction(fnName);
				}
			}

			// Public enums in library modules: root static field initializers and any public enum methods.
			if (isLibrary)
				for (decl in ast.enums)
					if (isPublicVisibility(decl.visibility, true)) {
						var owner = ModuleCanonicalizer.typePath(moduleName, ast.packageName, decl.name,
							decl.visibility);
						addStaticInit(TypeStatics.storageName(owner));
						for (method in decl.methods ?? [])
							if (!isExternFunction(method)
								&& (isPublicVisibility(method.visibility, false) || hasMeta(method.metadata, "allow")
								|| method.name == "toString"))
								addFunction(ModuleCanonicalizer.canonicalName(moduleName, owner + "." + method.name));
					}
		}

		return {
			functions: functions,
			instantiatedClasses: instantiatedClasses,
			staticInitClasses: staticInitClasses,
			dispatches: dispatches,
			externalOverridesByClass: externalOverridesByClass
		};
	}

	@:allow(compiler.service.TypedReachabilityIndex)
	static function collectPublicAccessors(fields:Array<AstField>, publicByDefault:Bool):Map<String, Bool> {
		var accessors:Map<String, Bool> = [];
		for (field in fields)
			if (isPublicVisibility(field.visibility, publicByDefault) || hasMeta(field.metadata, "allow")) {
				if (field.readAccess == AstFieldAccess.GetAccess)
					accessors.set("get_" + field.name, true);
				if (field.writeAccess == AstFieldAccess.SetAccess)
					accessors.set("set_" + field.name, true);
			}
		return accessors;
	}

	@:allow(compiler.service.TypedReachabilityIndex)
	static function isPublicVisibility(visibility:AstVisibility, defaultPublic:Bool):Bool
		return switch visibility {
			case Public: true;
			case Unwritten: defaultPublic;
			case Private | Internal: false;
		};

	@:allow(compiler.service.TypedReachabilityIndex)
	static function isExternFunction(fn:AstFunction):Bool
		return fn.isExtern == true || hasMeta(fn.metadata, "hlNative") || hasMeta(fn.metadata, "cNative");

	@:allow(compiler.service.TypedReachabilityIndex)
	static function hasRootMetadata(metadata:Null<Array<AstMetadata>>):Bool
		return hasMeta(metadata, "keep") || hasMeta(metadata, "expose") || hasMeta(metadata, "native")
			|| hasMeta(metadata, "test");

	@:allow(compiler.service.TypedReachabilityIndex)
	static function hasTypeRootMetadata(metadata:Null<Array<AstMetadata>>):Bool
		return hasMeta(metadata, "keep") || hasMeta(metadata, "expose") || hasMeta(metadata, "native");

	@:allow(compiler.service.TypedReachabilityIndex)
	static function hasMeta(metadata:Null<Array<AstMetadata>>, name:String):Bool {
		if (metadata == null)
			return false;
		var colon = ":" + name;
		for (entry in metadata)
			if (entry.name == name || entry.name == colon)
				return true;
		return false;
	}

	@:allow(compiler.service.TypedReachabilityIndex)
	static function baseTypeName(type:Null<AstType>):Null<String>
		return switch type {
			case null: null;
			case NamedType(name): name;
			case AppliedType(name, _): name;
			default: null;
		};

	@:allow(compiler.service)
	static function shortNameOf(name:String):String {
		var dot = name.findLast(".");
		return dot == null ? name : name.slice(name.indexAfter(dot));
	}

	@:allow(compiler.service.TypedReachabilityIndex)
	static function classNameOfType(type:CompilerType):Null<String>
		return switch type {
			case TNullable(inner): classNameOfType(inner);
			case TInstance(NominalKind.Class, id, _): id.name;
			default: null;
		};
}

/**
 * Rapid-type-analysis reachability walk over a prebuilt `TypedReachabilityIndex`, scoped to a single member's
 * `programModules` / `programSet` when running inside a shared multi-member compiler.
 */
private class TypedReachability {
	final index:TypedReachabilityIndex;
	final programModules:Array<String>;
	final programSet:Null<Map<String, Bool>>;
	final extra:CollectedRoots;
	final entryPoint:Null<String>;
	final exported:Null<Array<String>>;
	final libraryModules:Null<Map<String, Bool>>;

	/** Per-program subtype, interface implementor, and active class tables. */
	final subtypes:Map<String, Array<String>> = [];

	final implementors:Map<String, Array<String>> = [];
	final activeClasses:Array<String> = [];
	final activeClassSet:Map<String, Bool> = [];
	final valueClasses:Array<String> = [];
	final valueClassSet:Map<String, Bool> = [];

	/** Walk state. */
	final visitedFunctions:Map<String, Bool> = [];

	final reachedNames:Map<String, Bool> = [];
	final instantiated:Map<String, Bool> = [];
	final touchedClasses:Map<String, Bool> = [];
	final dispatchesByClass:Map<String, Array<String>> = [];
	final dispatchesByInterface:Map<String, Array<String>> = [];
	final dispatchSeen:Map<String, Bool> = [];
	final dynamicMethods:Map<String, Bool> = [];
	final pending:Array<String> = [];
	var stringRoots = false;
	var reflectsMethods = false;

	public function new(index:TypedReachabilityIndex, programModules:Array<String>,
			programSet:Null<Map<String, Bool>>, extra:CollectedRoots, entryPoint:Null<String>,
			exported:Null<Array<String>>, libraryModules:Null<Map<String, Bool>>) {
		this.index = index;
		this.programModules = programModules;
		this.programSet = programSet;
		this.extra = extra;
		this.entryPoint = entryPoint;
		this.exported = exported;
		this.libraryModules = libraryModules;
		buildProgramTables();
	}

	function buildProgramTables():Void {
		inline function addClass(info:IndexedClass):Void {
			var ps = programSet;
			if (ps != null && info.specializationArguments != null
				&& !index.typesInProgram(info.specializationArguments, ps))
				return;
			var name = info.name;
			if (activeClassSet.exists(name))
				return;
			activeClassSet.set(name, true);
			activeClasses.push(name);
			if (info.isValue) {
				valueClassSet.set(name, true);
				valueClasses.push(name);
			}
			var ancestors = index.classAncestors.get(name);
			if (ancestors != null)
				for (anc in ancestors) {
					var list = subtypes.get(anc);
					if (list == null) {
						list = [];
						subtypes.set(anc, list);
					}
					list.push(name);
				}
			var ifaces = index.classAllInterfaces.get(name);
			if (ifaces != null)
				for (iface in ifaces) {
					var list = implementors.get(iface);
					if (list == null) {
						list = [];
						implementors.set(iface, list);
					}
					list.push(name);
				}
		}

		for (info in index.syntheticClasses)
			addClass(info);
		for (modName in programModules) {
			var list = index.classesByModule.get(modName);
			if (list != null)
				for (info in list)
					addClass(info);
		}
	}

	inline function classAllowed(className:String):Bool {
		var ps = programSet;
		if (ps == null)
			return true;
		if (activeClassSet.exists(className))
			return true;
		var info = index.classInfo.get(className);
		if (info == null)
			return true;
		var mod = info.module;
		return (mod == null || ps.exists(mod))
			&& (info.specializationArguments == null || index.typesInProgram(info.specializationArguments, ps));
	}

	inline function functionAllowed(fn:TypedFunction):Bool {
		var ps = programSet;
		if (ps == null)
			return true;
		var mod = index.functionModule.get(fn.name);
		if (mod != null && !ps.exists(mod))
			return false;
		if (fn.owner != null && !classAllowed(fn.owner))
			return false;
		if (fn.typeArguments != null && !index.typesInProgram(fn.typeArguments, ps))
			return false;
		return true;
	}

	public function run():Map<String, Bool> {
		// Seed executable entry & exported host functions.
		if (entryPoint != null) {
			enqueue(entryPoint);
			// In an executable, `__init` runs all static initializers in the program.
			for (className in activeClasses)
				if (index.staticInitsByClass.exists(className))
					touchClass(className);
		}
		if (exported != null)
			for (name in exported)
				enqueue(name);

		// Seed `@:keep` and `@:expose` functions from the program's modules.
		for (fn in index.syntheticKeptFunctions)
			if (functionAllowed(fn))
				enqueue(fn.name);
		for (modName in programModules) {
			var kept = index.keptFunctionsByModule.get(modName);
			if (kept != null)
				for (fn in kept)
					if (functionAllowed(fn))
						enqueue(fn.name);
		}

		// Seed collected metadata & library public API roots.
		for (className in extra.staticInitClasses)
			touchClass(className);
		for (className in extra.instantiatedClasses)
			construct(className);
		for (d in extra.dispatches)
			dispatch(d.type, d.isInterface, d.method);
		for (name in extra.functions)
			enqueue(name);

		// Drain worklist.
		drain();

		// Propagate reached methods up each class's base chain (an override fulfils its base contract).
		for (className in activeClasses) {
			var methods = index.classMethods.get(className);
			if (methods == null)
				continue;
			for (short => fnName in methods) {
				if (!reachedNames.exists(fnName))
					continue;
				var originClass = index.specializationOriginOfClass.get(className);
				if (originClass != null)
					reachedNames.set(originClass + "." + short, true);
				var base = index.classBase.get(className), seen:Map<String, Bool> = [];
				while (base != null && !seen.exists(base)) {
					seen.set(base, true);
					var ancestorMethod = findDirectMethod(base, short);
					if (ancestorMethod != null)
						reachedNames.set(ancestorMethod, true);
					reachedNames.set(base + "." + short, true);
					var baseOrigin = index.specializationOriginOfClass.get(base);
					if (baseOrigin != null)
						reachedNames.set(baseOrigin + "." + short, true);
					base = index.classBase.get(base);
				}
			}
		}

		return reachedNames;
	}

	function enqueue(name:String):Void {
		reachedNames.set(name, true);
		if (!visitedFunctions.exists(name)) {
			visitedFunctions.set(name, true);
			pending.push(name);
		}
	}

	function drain():Void {
		while (pending.length > 0) {
			var name = pending.pop();
			if (name == null)
				break;
			var fn = index.exactFunctions.get(name);
			if (fn != null) {
				if (functionAllowed(fn))
					visitFunction(fn);
			} else {
				var checked = index.checkedByOrigin.get(name);
				if (checked != null)
					for (candidate in checked)
						if (functionAllowed(candidate))
							visitFunction(candidate);
			}
		}
	}

	function visitFunction(fn:TypedFunction):Void {
		reachedNames.set(fn.name, true);
		var origin = fn.origin;
		if (origin != null && fn.originKind != FunctionOriginKind.Lambda)
			reachedNames.set(origin, true);
		if (fn.owner != null)
			touchClass(fn.owner);
		var body = fn.body;
		if (body != null)
			walkBody(body);
		else if (fn.releasedReaches != null)
			fn.releasedReaches.follow(target -> enqueue(target), created -> construct(created));
	}

	function touchClass(className:String):Void {
		if (touchedClasses.exists(className) || !classAllowed(className))
			return;
		touchedClasses.set(className, true);
		var inits = index.staticInitsByClass.get(className);
		if (inits != null)
			for (initBody in inits)
				walkBody(initBody);
		// Also run `__init__` on touched classes if present.
		var initName = className + ".__init__";
		if (index.exactFunctions.exists(initName))
			enqueue(initName);
	}

	function construct(className:String):Void {
		if (instantiated.exists(className) || !classAllowed(className))
			return;
		instantiated.set(className, true);
		touchClass(className);

		var originClass = index.specializationOriginOfClass.get(className);
		if (originClass != null)
			construct(originClass);
		var generic = className.find("$generic:");
		if (generic != null && !generic.equals(className.startIndex()))
			construct(className.slice(className.startIndex(), generic));

		var instanceInits = index.instanceInitsByClass.get(className);
		if (instanceInits != null)
			for (initBody in instanceInits)
				walkBody(initBody);

		var extOverrides = extra.externalOverridesByClass.get(className);
		if (extOverrides != null)
			for (fnName in extOverrides)
				enqueue(fnName);

		if (stringRoots)
			enqueueMethod(className, "toString");
		if (reflectsMethods)
			keepAllMethodsOf(className);
		for (method in dynamicMethods.keys())
			enqueueMethod(className, method);

		var ancestors = index.classAncestors.get(className);
		if (ancestors != null)
			for (anc in ancestors) {
				var methods = dispatchesByClass.get(anc);
				if (methods != null)
					for (method in methods)
						enqueueMethod(className, method);
			}
		var ifaces = index.classAllInterfaces.get(className);
		if (ifaces != null)
			for (iface in ifaces) {
				var methods = dispatchesByInterface.get(iface);
				if (methods != null)
					for (method in methods)
						enqueueMethod(className, method);
			}
	}

	inline function hasInstances(className:String):Bool
		return instantiated.exists(className) || valueClassSet.exists(className);

	function dispatch(typeName:String, isInterface:Bool, method:String):Void {
		var key = (isInterface ? "I:" : "C:") + typeName + "." + method;
		if (dispatchSeen.exists(key))
			return;
		dispatchSeen.set(key, true);
		var byType = isInterface ? dispatchesByInterface : dispatchesByClass;
		var dispatched = byType.get(typeName);
		if (dispatched == null) {
			dispatched = [];
			byType.set(typeName, dispatched);
		}
		dispatched.push(method);
		var candidates = isInterface ? implementors.get(typeName) : subtypes.get(typeName);
		if (candidates != null)
			for (candidate in candidates)
				if (hasInstances(candidate))
					enqueueMethod(candidate, method);
		if (!isInterface && callerSupplies(typeName))
			enqueueMethod(typeName, method);
	}

	/**
	 * Whether instances of `className` come from a library's callers: a class of a dependency, which the library may be given
	 * (`new HttpClient(events)`) without a construction of it in reach.
	 */
	function callerSupplies(className:String):Bool {
		var own = libraryModules;
		if (own == null)
			return false;
		var info = index.classInfo.get(className);
		return info != null && info.module != null && !own.exists(info.module);
	}

	function dispatchDynamic(method:String):Void {
		if (dynamicMethods.exists(method))
			return;
		dynamicMethods.set(method, true);
		for (className in instantiated.keys())
			enqueueMethod(className, method);
		for (className in valueClasses)
			enqueueMethod(className, method);
	}

	function keepAllToStrings():Void {
		if (stringRoots)
			return;
		stringRoots = true;
		for (className in instantiated.keys())
			enqueueMethod(className, "toString");
		for (className in valueClasses)
			enqueueMethod(className, "toString");
	}

	function enableReflection():Void {
		if (reflectsMethods)
			return;
		reflectsMethods = true;
		for (className in instantiated.keys())
			keepAllMethodsOf(className);
		for (className in valueClasses)
			keepAllMethodsOf(className);
	}

	function keepAllMethodsOf(className:String):Void {
		var current:Null<String> = className, seen:Map<String, Bool> = [];
		while (current != null && !seen.exists(current)) {
			seen.set(current, true);
			var methods = index.classMethods.get(current);
			if (methods != null)
				for (fnName in methods)
					enqueue(fnName);
			current = index.classBase.get(current);
		}
	}

	function enqueueMethod(className:String, method:String):Void {
		var resolved = findMethod(className, method);
		if (resolved != null)
			enqueue(resolved);
	}

	inline function findDirectMethod(className:String, method:String):Null<String> {
		var methods = index.classMethods.get(className);
		return methods == null ? null : methods.get(method);
	}

	function findMethod(className:String, method:String):Null<String> {
		var current:Null<String> = className, seen:Map<String, Bool> = [];
		while (current != null && !seen.exists(current)) {
			seen.set(current, true);
			var found = findDirectMethod(current, method);
			if (found != null)
				return found;
			current = index.classBase.get(current);
		}
		return null;
	}

	function walkBody(body:TypedBody):Void {
		body.walk(stmtId -> {
			switch body.stmtKindAt(stmtId) {
				case TypedStmtKind.SStaticFieldAssign:
					var owner = body.strings[body.stmtArg0At(stmtId)];
					var field = body.strings[body.stmtArg1At(stmtId)];
					touchClass(owner);
					var setter = owner + ".set_" + field;
					if (index.exactFunctions.exists(setter))
						enqueue(setter);
				case TypedStmtKind.SForIn:
					var iterId = body.stmtArg0At(stmtId);
					dispatchForType(body.types[body.exprTypeAt(iterId)], "iterator");
					dispatchForType(body.types[body.exprTypeAt(iterId)], "keyValueIterator");
					dispatchForType(body.types[body.exprTypeAt(iterId)], "hasNext");
					dispatchForType(body.types[body.exprTypeAt(iterId)], "next");
				default:
			}
		}, exprId -> {
			switch body.exprKindAt(exprId) {
				case TypedExprKind.KCall:
					var name = body.strings[body.exprArg0At(exprId)];
					enqueue(name);
					var made = index.nativeResults.get(name);
					if (made != null)
						construct(made);
					if (name == "__std_string")
						keepAllToStrings();
					else if (name == "__reflect_field" || name == "__reflect_call_method"
						|| name == "__reflect_get_property")
						enableReflection();
				case TypedExprKind.KCNativeCall:
					var name = body.strings[body.exprArg0At(exprId)];
					var made = index.nativeResults.get(name);
					if (made != null)
						construct(made);
				case TypedExprKind.KFunctionRef:
					var name = body.strings[body.exprArg0At(exprId)];
					enqueue(name);
					if (name == "__reflect_field" || name == "__reflect_call_method")
						enableReflection();
				case TypedExprKind.KLambda:
					enqueue(body.strings[body.exprArg0At(exprId)]);
				case TypedExprKind.KNew:
					var className = body.strings[body.exprArg0At(exprId)];
					construct(className);
					enqueue(className + ".new");
				case TypedExprKind.KSuperCall:
					var owner = body.strings[body.exprArg0At(exprId)];
					enqueue(owner + ".new");
				case TypedExprKind.KMethodRef:
					var fnName = body.strings[body.exprArg1At(exprId)];
					enqueue(fnName);
					var objId = body.exprArg0At(exprId);
					dispatchForType(body.types[body.exprTypeAt(objId)], UnreachableFunctions.shortNameOf(fnName));
				case TypedExprKind.KMethodCall:
					var objId = body.exprArg0At(exprId);
					var fnName = body.strings[body.exprArg1At(exprId)];
					var short = UnreachableFunctions.shortNameOf(fnName);
					var objType = unwrapNullable(body.types[body.exprTypeAt(objId)]);
					switch objType {
						case TInstance(NominalKind.Class, id, _):
							var className = id.name;
							dispatch(className, false, short);
							// Specialized generic method calls or methods whose canonical name differs from `className.short`.
							if (fnName.contains("$generic:") || (index.exactFunctions.exists(fnName)
								&& !index.classMethods.exists(className)))
								enqueue(fnName);
						case TInstance(NominalKind.Interface, id, _):
							dispatch(id.name, true, short);
						case TInstance(NominalKind.Enum, _, _):
							enqueue(fnName);
						case TDynamic | TAnonymous(_, _) | TTypeParameter(_, _):
							enqueue(fnName);
							dispatchDynamic(short);
						default:
							enqueue(fnName);
					}
				case TypedExprKind.KStaticField | TypedExprKind.KPostfixStaticField:
					var owner = body.strings[body.exprArg0At(exprId)];
					var field = body.strings[body.exprArg1At(exprId)];
					touchClass(owner);
					var getter = owner + ".get_" + field;
					if (index.exactFunctions.exists(getter))
						enqueue(getter);
				case TypedExprKind.KClassRef:
					touchClass(body.strings[body.exprArg0At(exprId)]);
				case TypedExprKind.KToDynamic | TypedExprKind.KEnumDynamicBox:
					keepAllToStrings();
				case TypedExprKind.KEqual:
					var leftType = body.types[body.exprTypeAt(body.exprArg0At(exprId))];
					dispatchForType(leftType, "equals");
				case TypedExprKind.KCollectionCall:
					var objId = body.exprArg0At(exprId);
					switch unwrapNullable(body.types[body.exprTypeAt(objId)]) {
						case TMap(keyType, _):
							dispatchForType(keyType, "hashCode");
							dispatchForType(keyType, "equals");
						default:
					}
				case TypedExprKind.KParameterOperation:
					var cold = body.cold;
					var ops = cold == null ? null : cold.paramOps;
					if (ops != null) {
						var op = ops[body.exprArg0At(exprId)];
						switch op {
							case ParameterOperation.GenericCall(call):
								enqueue(call.baseName);
								if (call.hasReceiver && !call.isStatic && call.owner != null)
									dispatch(call.owner, false, UnreachableFunctions.shortNameOf(call.baseName));
							case ParameterOperation.ToString:
								keepAllToStrings();
							case ParameterOperation.Equality(_):
								dispatchDynamic("equals");
							case ParameterOperation.Hash:
								dispatchDynamic("hashCode");
							case ParameterOperation.Compare:
								dispatchDynamic("compare");
								dispatchDynamic("compareTo");
							default:
						}
					}
				default:
			}
		});
	}

	function dispatchForType(type:CompilerType, method:String):Void
		switch unwrapNullable(type) {
			case TInstance(NominalKind.Class, id, _):
				dispatch(id.name, false, method);
			case TInstance(NominalKind.Interface, id, _):
				dispatch(id.name, true, method);
			case TAnonymous(_, _) | TDynamic | TTypeParameter(_, _):
				dispatchDynamic(method);
			default:
		}

	static function unwrapNullable(type:CompilerType):CompilerType
		return switch type {
			case TNullable(inner): unwrapNullable(inner);
			default: type;
		};
}
