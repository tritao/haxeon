package compiler.service;

import compiler.Compiler.AnalysisResult;
import compiler.Compiler.CompileResult;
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
	public static function find(compiler:Compiler, result:CompileResult, modules:Array<String>,
			?libraryModules:Map<String, Bool>):Array<UnreachableFunction> {
		var extra = collectRoots(compiler, result.moduleNames, libraryModules);
		var reached = reachedSources(result.ir, extra);
		return collectUnreached(compiler, modules, reached);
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
	public static function findInTyped(compiler:Compiler, analysis:AnalysisResult, modules:Array<String>,
			?libraryModules:Map<String, Bool>, ?entryModule:String,
			?exported:Array<String>):UnreachableAnalysis {
		var typed = compiler.lastTypedProgram;
		if (typed == null)
			return {unreached: [], reached: []};
		var extra = collectRoots(compiler, analysis.moduleNames, libraryModules);
		var entryPoint:Null<String> = null;
		if (entryModule != null && entryModule != ModuleReachability.NO_ENTRY)
			entryPoint = compiler.state.executableEntryPoint(entryModule);
		var walk = new TypedReachability(compiler, typed, analysis.checkedBodies, extra, entryPoint, exported,
			libraryModules);
		var reached = walk.run();
		return {
			unreached: collectUnreached(compiler, modules, reached),
			reached: reached
		};
	}

	/** Collects the declared non-extern functions in `modules` whose canonical name is not in `reached`. */
	static function collectUnreached(compiler:Compiler, modules:Array<String>,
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
			- right.span.start : Reflect.compare(left.span.file.path, right.span.file.path));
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
	static function collectRoots(compiler:Compiler, allModules:Array<String>,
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

	static function isPublicVisibility(visibility:AstVisibility, defaultPublic:Bool):Bool
		return switch visibility {
			case Public: true;
			case Unwritten: defaultPublic;
			case Private | Internal: false;
		};

	static function isExternFunction(fn:AstFunction):Bool
		return fn.isExtern == true || hasMeta(fn.metadata, "hlNative") || hasMeta(fn.metadata, "cNative");

	static function hasRootMetadata(metadata:Null<Array<AstMetadata>>):Bool
		return hasMeta(metadata, "keep") || hasMeta(metadata, "expose") || hasMeta(metadata, "native")
			|| hasMeta(metadata, "test");

	static function hasTypeRootMetadata(metadata:Null<Array<AstMetadata>>):Bool
		return hasMeta(metadata, "keep") || hasMeta(metadata, "expose") || hasMeta(metadata, "native");

	static function hasMeta(metadata:Null<Array<AstMetadata>>, name:String):Bool {
		if (metadata == null)
			return false;
		var colon = ":" + name;
		for (entry in metadata)
			if (entry.name == name || entry.name == colon)
				return true;
		return false;
	}

	static function baseTypeName(type:Null<AstType>):Null<String>
		return switch type {
			case null: null;
			case NamedType(name): name;
			case AppliedType(name, _): name;
			default: null;
		};
}

/**
 * Rapid-type-analysis reachability walk directly over a `TypedProgram` and its `checkedBodies` (generics, uncalled
 * abstract members, and interface defaults). Supports both executable roots and library public-API roots without
 * requiring IR lowering or an executable entry point.
 */
private class TypedReachability {
	final compiler:Compiler;
	final typed:TypedProgram;
	final extra:CollectedRoots;
	final entryPoint:Null<String>;
	final exported:Null<Array<String>>;
	final libraryModules:Null<Map<String, Bool>>;

	/** Functions indexed by exact canonical/specialized name (`typed.functions`, then `checkedBodies`). */
	final exactFunctions:Map<String, TypedFunction> = [];

	/** Checked bodies indexed by their declaration origin (e.g. uncalled abstract member `Meters.length`). */
	final checkedByOrigin:Map<String, Array<TypedFunction>> = [];

	/** Class hierarchy and method tables across typed classes and generic class declarations. */
	final classBase:Map<String, String> = [];

	final classInterfaces:Map<String, Array<String>> = [];
	final subtypes:Map<String, Array<String>> = [];
	final implementors:Map<String, Array<String>> = [];
	final classMethods:Map<String, Map<String, String>> = [];
	final isValueClass:Map<String, Bool> = [];
	final specializationOriginOfClass:Map<String, String> = [];
	final staticInitsByClass:Map<String, Array<TypedBody>> = [];
	final instanceInitsByClass:Map<String, Array<TypedBody>> = [];
	final nativeResults:Map<String, String> = [];

	/** Walk state. */
	final visitedFunctions:Map<String, Bool> = [];

	final reachedNames:Map<String, Bool> = [];
	final instantiated:Map<String, Bool> = [];
	final touchedClasses:Map<String, Bool> = [];
	final dispatches:Array<{type:String, isInterface:Bool, method:String}> = [];
	final dispatchSeen:Map<String, Bool> = [];
	final dynamicMethods:Map<String, Bool> = [];
	final pending:Array<String> = [];
	var stringRoots = false;
	var reflectsMethods = false;

	public function new(compiler:Compiler, typed:TypedProgram, checkedBodies:Array<TypedFunction>,
			extra:CollectedRoots, entryPoint:Null<String>, exported:Null<Array<String>>,
			libraryModules:Null<Map<String, Bool>>) {
		this.compiler = compiler;
		this.typed = typed;
		this.extra = extra;
		this.entryPoint = entryPoint;
		this.exported = exported;
		this.libraryModules = libraryModules;
		indexProgram(checkedBodies);
	}

	function indexProgram(checkedBodies:Array<TypedFunction>):Void {
		for (fn in typed.functions)
			exactFunctions.set(fn.name, fn);
		for (fn in checkedBodies) {
			if (!exactFunctions.exists(fn.name))
				exactFunctions.set(fn.name, fn);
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
		var semantic = compiler.state.semanticProgram;
		if (semantic != null)
			for (name => decl in semantic.declarations.interfaces.withoutReads())
				if (!interfaceBases.exists(name)) {
					var bases:Array<String> = [];
					for (base in decl.bases) {
						var baseName = astTypeName(base);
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

		var allClassNames:Array<String> = [], classSeen:Map<String, Bool> = [];
		function registerClass(name:String, base:Null<String>, ifaces:Array<String>, isValue:Bool):Void {
			if (!classSeen.exists(name)) {
				classSeen.set(name, true);
				allClassNames.push(name);
			}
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
				isValueClass.set(name, true);
		}

		for (c in typed.classes) {
			registerClass(c.name, c.base, c.interfaces, c.isValue == true);
			if (c.specializationOrigin != null)
				specializationOriginOfClass.set(c.name, c.specializationOrigin);
			for (method in c.methods)
				if (!method.isStatic)
					recordMethod(c.name, shortName(method.name), method.name);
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
		if (semantic != null)
			for (name => decl in semantic.declarations.classes.withoutReads()) {
				var ifaces:Array<String> = [];
				for (iface in decl.interfaces) {
					var ifaceName = astTypeName(iface);
					if (ifaceName != null)
						ifaces.push(ifaceName);
				}
				registerClass(name, astTypeName(decl.base), ifaces, decl.isStruct == true);
				for (method in decl.methods)
					if (!method.isStatic)
						recordMethod(name, method.name, name + "." + method.name);
			}

		// Ensure any instance methods in `exactFunctions` / `checkedBodies` are in `classMethods`.
		for (fn in exactFunctions)
			if (!fn.isStatic && fn.owner != null) {
				var owner:String = fn.owner;
				var short = shortName(fn.origin != null
					&& fn.originKind != FunctionOriginKind.Lambda ? fn.origin : fn.name);
				recordMethod(owner, short, fn.name);
			}

		// Build transitive subtype and interface implementor tables.
		function addSubtype(ancestor:String, sub:String):Void {
			var list = subtypes.get(ancestor);
			if (list == null) {
				list = [];
				subtypes.set(ancestor, list);
			}
			if (list.indexOf(sub) < 0)
				list.push(sub);
		}
		function addImplementor(iface:String, impl:String, visited:Map<String, Bool>):Void {
			if (visited.exists(iface))
				return;
			visited.set(iface, true);
			var list = implementors.get(iface);
			if (list == null) {
				list = [];
				implementors.set(iface, list);
			}
			if (list.indexOf(impl) < 0)
				list.push(impl);
			var bases = interfaceBases.get(iface);
			if (bases != null)
				for (base in bases)
					addImplementor(base, impl, visited);
		}

		for (name in allClassNames) {
			var current:Null<String> = name, seen:Map<String, Bool> = [], ifaceSeen:Map<String, Bool> = [];
			while (current != null && !seen.exists(current)) {
				seen.set(current, true);
				addSubtype(current, name);
				var ifaces = classInterfaces.get(current);
				if (ifaces != null)
					for (iface in ifaces)
						addImplementor(iface, name, ifaceSeen);
				current = classBase.get(current);
			}
		}

		// Natives returning class instances.
		for (native in typed.natives) {
			var returned = classNameOfType(native.result);
			if (returned != null)
				nativeResults.set(native.name, returned);
		}
	}

	public function run():Map<String, Bool> {
		// Seed executable entry & exported host functions.
		if (entryPoint != null) {
			enqueue(entryPoint);
			// In an executable, `__init` runs all static initializers in the program.
			for (className in staticInitsByClass.keys())
				touchClass(className);
		}
		if (exported != null)
			for (name in exported)
				enqueue(name);

		// Seed `@:keep` and `@:expose` functions from typed program.
		for (fn in typed.functions)
			if (fn.isKept == true || fn.isExposed == true)
				enqueue(fn.name);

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
		for (className => methods in classMethods) {
			for (short => fnName in methods) {
				if (!reachedNames.exists(fnName))
					continue;
				var originClass = specializationOriginOfClass.get(className);
				if (originClass != null)
					reachedNames.set(originClass + "." + short, true);
				var base = classBase.get(className), seen:Map<String, Bool> = [];
				while (base != null && !seen.exists(base)) {
					seen.set(base, true);
					var ancestorMethod = findDirectMethod(base, short);
					if (ancestorMethod != null)
						reachedNames.set(ancestorMethod, true);
					reachedNames.set(base + "." + short, true);
					var baseOrigin = specializationOriginOfClass.get(base);
					if (baseOrigin != null)
						reachedNames.set(baseOrigin + "." + short, true);
					base = classBase.get(base);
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
			var fn = exactFunctions.get(name);
			if (fn != null) {
				visitFunction(fn);
			} else {
				var checked = checkedByOrigin.get(name);
				if (checked != null)
					for (candidate in checked)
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
		if (touchedClasses.exists(className))
			return;
		touchedClasses.set(className, true);
		var inits = staticInitsByClass.get(className);
		if (inits != null)
			for (initBody in inits)
				walkBody(initBody);
		// Also run `__init__` on touched classes if present.
		var initName = className + ".__init__";
		if (exactFunctions.exists(initName))
			enqueue(initName);
	}

	function construct(className:String):Void {
		if (instantiated.exists(className))
			return;
		instantiated.set(className, true);
		touchClass(className);

		var originClass = specializationOriginOfClass.get(className);
		if (originClass != null)
			construct(originClass);
		var genericIdx = className.indexOf("$generic:");
		if (genericIdx > 0)
			construct(className.substr(0, genericIdx));

		var instanceInits = instanceInitsByClass.get(className);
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

		for (call in dispatches)
			if (call.isInterface ? implementsInterface(className, call.type) : isSubtype(className, call.type))
				enqueueMethod(className, call.method);
	}

	function hasInstances(className:String):Bool
		return instantiated.exists(className) || isValueClass.exists(className);

	function dispatch(typeName:String, isInterface:Bool, method:String):Void {
		var key = (isInterface ? "I:" : "C:") + typeName + "." + method;
		if (dispatchSeen.exists(key))
			return;
		dispatchSeen.set(key, true);
		dispatches.push({type: typeName, isInterface: isInterface, method: method});
		var candidates = isInterface ? implementors.get(typeName) : subtypes.get(typeName);
		if (candidates != null)
			for (candidate in candidates)
				if (hasInstances(candidate))
					enqueueMethod(candidate, method);
	}

	function dispatchDynamic(method:String):Void {
		if (dynamicMethods.exists(method))
			return;
		dynamicMethods.set(method, true);
		for (className in instantiated.keys())
			enqueueMethod(className, method);
		for (className in isValueClass.keys())
			enqueueMethod(className, method);
	}

	function keepAllToStrings():Void {
		if (stringRoots)
			return;
		stringRoots = true;
		for (className in instantiated.keys())
			enqueueMethod(className, "toString");
		for (className in isValueClass.keys())
			enqueueMethod(className, "toString");
	}

	function enableReflection():Void {
		if (reflectsMethods)
			return;
		reflectsMethods = true;
		for (className in instantiated.keys())
			keepAllMethodsOf(className);
		for (className in isValueClass.keys())
			keepAllMethodsOf(className);
	}

	function keepAllMethodsOf(className:String):Void {
		var current:Null<String> = className, seen:Map<String, Bool> = [];
		while (current != null && !seen.exists(current)) {
			seen.set(current, true);
			var methods = classMethods.get(current);
			if (methods != null)
				for (fnName in methods)
					enqueue(fnName);
			current = classBase.get(current);
		}
	}

	function enqueueMethod(className:String, method:String):Void {
		var resolved = findMethod(className, method);
		if (resolved != null)
			enqueue(resolved);
	}

	function findDirectMethod(className:String, method:String):Null<String> {
		var methods = classMethods.get(className);
		return methods == null ? null : methods.get(method);
	}

	function findMethod(className:String, method:String):Null<String> {
		var current:Null<String> = className, seen:Map<String, Bool> = [];
		while (current != null && !seen.exists(current)) {
			seen.set(current, true);
			var found = findDirectMethod(current, method);
			if (found != null)
				return found;
			current = classBase.get(current);
		}
		return null;
	}

	function isSubtype(candidate:String, ancestor:String):Bool {
		var list = subtypes.get(ancestor);
		return list != null && list.indexOf(candidate) >= 0;
	}

	function implementsInterface(candidate:String, iface:String):Bool {
		var list = implementors.get(iface);
		return list != null && list.indexOf(candidate) >= 0;
	}

	function walkBody(body:TypedBody):Void {
		body.walk(stmtId -> {
			switch body.stmtKindAt(stmtId) {
				case TypedStmtKind.SStaticFieldAssign:
					var owner = body.strings[body.stmtArg0At(stmtId)];
					var field = body.strings[body.stmtArg1At(stmtId)];
					touchClass(owner);
					var setter = owner + ".set_" + field;
					if (exactFunctions.exists(setter))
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
					var made = nativeResults.get(name);
					if (made != null)
						construct(made);
					if (name == "__std_string")
						keepAllToStrings();
					else if (name == "__reflect_field" || name == "__reflect_call_method"
						|| name == "__reflect_get_property")
						enableReflection();
				case TypedExprKind.KCNativeCall:
					var name = body.strings[body.exprArg0At(exprId)];
					var made = nativeResults.get(name);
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
					dispatchForType(body.types[body.exprTypeAt(objId)], shortName(fnName));
				case TypedExprKind.KMethodCall:
					var objId = body.exprArg0At(exprId);
					var fnName = body.strings[body.exprArg1At(exprId)];
					var short = shortName(fnName);
					var objType = unwrapNullable(body.types[body.exprTypeAt(objId)]);
					switch objType {
						case TInstance(NominalKind.Class, id, _):
							var className = id.name;
							dispatch(className, false, short);
							// Specialized generic method calls or methods whose canonical name differs from `className.short`.
							if (fnName.indexOf("$generic:") >= 0 || exactFunctions.exists(fnName)
								&& !classMethods.exists(className))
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
					if (exactFunctions.exists(getter))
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
									dispatch(call.owner, false, shortName(call.baseName));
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

	static function classNameOfType(type:CompilerType):Null<String>
		return switch unwrapNullable(type) {
			case TInstance(NominalKind.Class, id, _): id.name;
			default: null;
		};

	static function shortName(name:String):String {
		var dot = name.lastIndexOf(".");
		return dot < 0 ? name : name.substr(dot + 1);
	}

	static function astTypeName(type:Null<AstType>):Null<String>
		return switch type {
			case null: null;
			case NamedType(name): name;
			case AppliedType(name, _): name;
			default: null;
		};
}
