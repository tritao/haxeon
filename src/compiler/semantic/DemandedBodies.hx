package compiler.semantic;

import compiler.core.StdlibNames;
import compiler.modules.ModuleState;
import compiler.semantic.ScannedDependencies.BodyReferences;
import compiler.semantic.ScannedDependencies.StoredReferences;
import compiler.syntax.Ast;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstType;

/**
 * The bodies a build types (docs/design/DEMAND_TYPING.md): every function of the project's own sources, and the functions of
 * a library (the standard library, a dependency) that something typed reaches. Reached is the type-aware walk's rule, applied
 * to the canonical program before typing:
 *
 * - a call, or a read of a static, reaches the function or field it names;
 * - a type a reached body or signature writes is created, and a created type reaches each of its members, its fields'
 *   initializers and its bases, since dispatch and reflection reach a method by name;
 * - a method called on a value reaches the static extensions of that name its module and the created types bring in;
 * - the functions the compiler names (`StdlibNames.ALL`), when the build lowers or the walk is whole, `@:keep` and
 *   `@:expose` declarations and every static initializer are roots.
 *
 * It over-approximates, never under: a body typed and never called is pruned after lowering, as before.
 *
 * A settled body, one an earlier build typed (`ModuleUnit.typedBody`) that has not changed since, is reached and not
 * scanned: what it reaches was typed with it. A build walks what changed, and a build where nothing did walks nothing. A
 * settled module is one whose last good revision is its current one, and whose static initializers are settled too.
 *
 * A whole walk (`whole`) is asked for when an edit can have stopped the program reaching a library body: it reaches everything
 * the program does, settled or not, as a fresh build's walk would, following a settled body's references as its last scan
 * found them (`ModuleSessionRecord.bodyReferences`) and scanning one that has none. Every scan's references are given back
 * (`DemandedWalk.scanned`) for the modules to keep.
 */
class DemandedBodies {
	final program:AstProgram;
	final functionList:Array<AstFunction>;

	/** The functions SemanticAssembly derives from declarations (implicit constructors, interface accessors), by module once asked. */
	final derived:Array<AstFunction>;

	var derivedByModule:Null<Map<String, Array<AstFunction>>> = null;

	/** What the walk looked up in each module it looked into: a build that walks little indexes little. */
	final lookups:Map<String, ModuleLookup> = [];

	final names:ProgramNames;
	final owners:Map<String, String>;
	final modules:Map<String, ModuleState>;
	final canonicalOf:String->Null<CanonicalModule>;
	final extensions:StaticExtensionTable;

	/** The bodies and modules this build found changed, which are not settled whatever their state says. */
	final invalid:Map<String, Bool>;

	final invalidModules:Map<String, Bool>;

	final reached:Map<String, Bool> = [];

	/** Whether settled bodies, modules and types are walked as well, by their stored references. */
	final whole:Bool;

	/** Whether scanned bodies are compacted into `StoredReferences` for session retention (`keepSession` / `checkReuse`). */
	final retainScanned:Bool;

	/** The references each body this walk scanned has, and those a whole walk follows in place of scans of its own. */
	final scanned:Map<String, StoredReferences>;

	/** Reached settled bodies whose stored references are still to be followed. */
	final replays:Array<String> = [];
	final created:Map<String, Bool> = [];
	final readFields:Map<String, Bool> = [];
	final pending:Array<String> = [];

	/** Every method name a reached body calls on a value, and the holders of the created types' `@:using` extensions. */
	final calledMethods:Map<String, Bool> = [];

	final typeExtensions:Map<String, Bool> = [];

	/**
	 * Scans and mention sets done with, cleared for the next: a scan's references are followed, which can scan again, so one
	 * is taken for each and given back after.
	 */
	final scanners:Array<ScannedDependencies> = [];

	final mentionSets:Array<Map<String, Bool>> = [];

	final lowers:Bool;
	final anyPendingIr:Bool;

	function new(program:AstProgram, functionList:Array<AstFunction>, derived:Array<AstFunction>,
			owners:Map<String, String>,
			modules:Map<String, ModuleState>, @:escaping canonicalOf:String->Null<CanonicalModule>, names:ProgramNames,
			invalid:Map<String, Bool>, invalidModules:Map<String, Bool>, whole:Bool, lowers:Bool,
			scanned:Map<String, StoredReferences>, retainScanned:Bool) {
		this.whole = whole;
		this.lowers = lowers;
		var pendingIr = false;
		if (lowers)
			for (state in modules)
				if (state.units.anyPending()) {
					pendingIr = true;
					break;
				}
		this.anyPendingIr = pendingIr;
		this.retainScanned = retainScanned;
		this.scanned = scanned;
		this.program = program;
		this.functionList = functionList;
		this.derived = derived;
		this.names = names;
		this.owners = owners;
		this.invalid = invalid;
		this.invalidModules = invalidModules;
		this.modules = modules;
		this.canonicalOf = canonicalOf;
		this.extensions = names.staticExtensions;
	}

	function settled(name:String):Bool {
		var owner = owners.get(name), state = owner == null ? null : modules.get(owner);
		if (state == null || invalid.exists(name))
			return false;
		if (lowers && state.units.irPending(name) && !state.units.hasTyped(name))
			return false;
		return state.units.typedBody(name);
	}

	function settledModule(name:String):Bool {
		if (whole || anyPendingIr)
			return false;
		var state = modules.get(name);
		return state != null && state.lastGoodRevision == state.revision && !invalidModules.exists(name);
	}

	/** The references `name`'s last scan found: this walk's, else its module's; null when no scan was kept. */
	function storedReferences(name:String):Null<StoredReferences> {
		var found = scanned.get(name);
		if (found != null)
			return found;
		var owner = owners.get(name), state = owner == null ? null : modules.get(owner);
		return state == null ? null : state.bodyReferencesOf(name);
	}

	function lookup(module:Null<String>):Null<ModuleLookup> {
		if (module == null)
			return null;
		var found = lookups.get(module);
		if (found != null)
			return found;
		var state = modules.get(module);
		if (state == null)
			return null;
		var byModule = derivedByModule;
		if (byModule == null) {
			byModule = [];
			for (fn in derived) {
				var owner = owners.get(fn.name);
				if (owner == null)
					continue;
				var list = byModule.get(owner);
				if (list == null) {
					list = [];
					byModule.set(owner, list);
				}
				list.push(fn);
			}
			derivedByModule = byModule;
		}
		found = new ModuleLookup(canonicalOf(module) ?? CanonicalModule.EMPTY, byModule.get(module));
		lookups.set(module, found);
		return found;
	}

	function functionNamed(name:String):Null<AstFunction> {
		var found = lookup(owners.get(name));
		return found == null ? null : found.functions.get(name);
	}

	/** The module declaring the type `name`, looked into. */
	function typeLookup(name:String):Null<ModuleLookup>
		return lookup(names.declarationModule(name));

	/**
	 * The names of `functionList` a build types: those of modules that are not package code (`ModuleState.packageCode`) or
	 * that the build is asked to type as roots (`rootModules`: a library `haxeon doc` describes), and those the walk reaches
	 * from them and from the roots. `entryPoint` is a root whatever its module, and so is each function
	 * the build exports (`exported`: a Wasm module's exports) and, unless the walk is whole, each of `changed`, a kept body that
	 * changed. A build that `lowers` also roots what lowering calls; one that does not leaves that to the next build that does,
	 * which finds it not yet typed, unless the walk is whole. A settled body is left out; `invalid` and `invalidModules` are the bodies and modules this build found
	 * changed, which are not settled.
	 */
	public static function of(program:AstProgram, functionList:Array<AstFunction>, derived:Array<AstFunction>,
			owners:Map<String, String>, modules:Map<String, ModuleState>,
			@:escaping canonicalOf:String->Null<CanonicalModule>,
			names:ProgramNames, entryPoint:Null<String>, exported:Array<String>,
			rootModules:Array<String>, lowers:Bool, changed:Array<String>, invalid:Map<String, Bool>,
			invalidModules:Map<String, Bool>, whole:Bool, ?scanned:Map<String, StoredReferences>,
			retainScanned = true, settledWarm = false, ?keptClasses:Array<String>,
			?derivedNamesByModule:Map<String, Array<String>>):DemandedWalk {
		var walk = new DemandedBodies(program, functionList, derived, owners, modules, canonicalOf, names, invalid,
			invalidModules, whole, lowers, scanned ?? [], retainScanned);
		walk.walk(entryPoint, exported, [for (module in rootModules) module => true], lowers, changed, settledWarm,
			keptClasses, derivedNamesByModule);
		return {reached: walk.reached, scanned: walk.scanned};
	}

	function walk(entryPoint:Null<String>, exported:Array<String>, rootModules:Map<String, Bool>, lowers:Bool,
			changed:Array<String>, settledWarm:Bool, keptClasses:Null<Array<String>>,
			derivedNamesByModule:Null<Map<String, Array<String>>>):Void {
		// A whole walk reaches what a fresh build's would, which keeps no body: a kept library body the edit changed is the
		// program's only if something still reaches it, as the edit may have removed its last caller (a static's initializer).
		if (!whole)
			for (name in changed)
				reach(name);
		if (settledWarm && !whole) {
			for (module in invalidModules.keys()) {
				var state = modules.get(module);
				if (state == null)
					continue;
				var isRootModule = !state.packageCode || rootModules.exists(module);
				var canonical = canonicalOf(module);
				if (canonical != null)
					for (fn in canonical.functions) {
						var name = fn.name;
						if (settled(name))
							continue;
						if (isRootModule || kept(fn.metadata))
							reach(name);
					}
				var ownedDerived = derivedNamesByModule == null ? null : derivedNamesByModule.get(module);
				if (ownedDerived != null)
					for (name in ownedDerived) {
						if (settled(name))
							continue;
						if (isRootModule)
							reach(name);
						else {
							var fn = functionNamed(name);
							if (fn != null && kept(fn.metadata))
								reach(name);
						}
					}
			}
		} else {
			for (fn in functionList) {
				var name = fn.name, module = owners.get(name), state = module == null ? null : modules.get(module);
				if (!whole && settled(name))
					continue;
				if (state == null || !state.packageCode || (module != null && rootModules.exists(module))
					|| kept(fn.metadata))
					reach(name);
			}
		}
		if (entryPoint != null)
			reach(entryPoint);
		for (name in exported)
			reach(name);
		// What lowering calls without the source naming it: each function the compiler names. A type or a module it names is
		// reached as any is; what typed code then constructs or calls of it that this walk did not foresee, such as the
		// `runtime.DynamicOps` operation typing picks for a Dynamic operand, the typer types (`ProgramTyper.typeReachedBodies`).
		// A whole walk roots them in every build: it decides what may be dropped, and the next build that lowers needs them.
		if (lowers || whole)
			for (name in StdlibNames.ALL)
				reach(name);
		if (settledWarm && !whole && keptClasses != null) {
			for (className in keptClasses)
				create(className);
			for (module in invalidModules.keys()) {
				var state = modules.get(module);
				if (state == null || settledModule(module))
					continue;
				var canonical = canonicalOf(module);
				if (canonical != null)
					for (declaration in canonical.classes)
						for (field in declaration.fields)
							if (field.isStatic && field.initializer != null)
								scanField(field, declaration.typeParameters, declaration.name, false);
			}
		} else {
			for (declaration in program.classes) {
				if (kept(declaration.metadata))
					create(declaration.name);
				// Every static initializer runs at start-up, as the walk's roots have it; a static's type matters once it is read.
				var module = owners.get(declaration.name + ".new");
				if (module != null && settledModule(module))
					continue;
				for (field in declaration.fields)
					if (field.isStatic && field.initializer != null)
						scanField(field, declaration.typeParameters, declaration.name, false);
			}
		}
		var threads = compiler.ir.pipeline.IrFunctionStages.irThreads();
		while (pending.length > 0 || replays.length > 0) {
			if (replays.length > 0) {
				var name = replays.pop();
				if (name == null)
					continue;
				var references = storedReferences(name);
				if (references != null)
					follow(references, owners.get(name), ownerOf(name));
				continue;
			}
			if (threads > 1 && pending.length >= 64) {
				var batchFns:Array<AstFunction> = [];
				while (pending.length > 0) {
					var pendingName = pending.pop();
					if (pendingName == null)
						continue;
					var fn = functionNamed(pendingName);
					if (fn != null)
						batchFns.push(fn);
				}
				if (batchFns.length == 0)
					continue;
				var batchRefs:Array<Null<StoredReferences>> = [];
				batchRefs.resize(batchFns.length);
				compiler.core.Parallel.forEachWith(batchFns.length, threads, () -> new ScannedDependencies(true),
					(index, dependencies) -> batchRefs[index] = scanFunctionInto(batchFns[index], dependencies), 32);
				for (index in 0...batchFns.length) {
					var fn = batchFns[index], stored = batchRefs[index];
					if (stored == null)
						continue;
					if (retainScanned)
						scanned.set(fn.name, stored);
					follow(stored, owners.get(fn.name), ownerOf(fn.name));
				}
				continue;
			}
			var pendingName = pending.pop();
			if (pendingName == null)
				continue;
			var fn = functionNamed(pendingName);
			if (fn != null)
				scanFunction(fn);
		}
	}

	public static function kept(metadata:Null<Array<AstMetadata>>):Bool {
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == "keep" || entry.name == ":keep" || entry.name == "expose" || entry.name == ":expose")
					return true;
		return false;
	}

	function reach(name:String):Void {
		if (reached.exists(name) || !owners.exists(name))
			return;
		var isSettled = settled(name);
		if (isSettled && !whole || functionNamed(name) == null)
			return;
		reached.set(name, true);
		// A settled body a whole walk reaches is followed by its last scan; one only typed code reached was never scanned.
		if (isSettled && storedReferences(name) != null)
			replays.push(name);
		else
			pending.push(name);
	}

	/** Makes the type `name` created: each member it declares is reached, and the types its declaration writes are created. */
	function create(name:String):Void {
		if (created.exists(name))
			return;
		created.set(name, true);
		var found = typeLookup(name);
		if (found == null)
			return;
		var list = found.members.get(name);
		if (list != null)
			for (member in list)
				reach(member);
		for (owner in extensions.ofType(name))
			if (!typeExtensions.exists(owner.name)) {
				typeExtensions.set(owner.name, true);
				var ext = typeLookup(owner.name);
				if (ext != null)
					for (method in calledMethods.keys()) {
						var member = ext.member(owner.name, method);
						if (member != null)
							reach(member);
					}
			}
		// A type an earlier build typed every member of, in a module unchanged since, had what it holds walked with them.
		if (list != null && settledType(list))
			return;
		var classDecl = found.classes.get(name);
		if (classDecl != null) {
			mentionType(classDecl.base, classDecl.typeParameters);
			for (implemented in classDecl.interfaces)
				mentionType(implemented, classDecl.typeParameters);
			for (field in classDecl.fields)
				scanField(field, classDecl.typeParameters, name);
			return;
		}
		var enumDecl = found.enums.get(name);
		if (enumDecl != null) {
			for (caseDecl in enumDecl.cases)
				for (parameter in caseDecl.params)
					mentionType(parameter.type, enumDecl.typeParameters);
			var fields = enumDecl.fields;
			if (fields != null)
				for (field in fields)
					scanField(field, enumDecl.typeParameters, name);
			return;
		}
		var abstractDecl = found.abstracts.get(name);
		if (abstractDecl != null) {
			mentionType(abstractDecl.underlying, abstractDecl.typeParameters);
			for (type in abstractDecl.fromTypes)
				mentionType(type, abstractDecl.typeParameters);
			for (type in abstractDecl.toTypes)
				mentionType(type, abstractDecl.typeParameters);
			for (field in abstractDecl.fields)
				scanField(field, abstractDecl.typeParameters, name);
			return;
		}
		var interfaceDecl = found.interfaces.get(name);
		if (interfaceDecl != null) {
			for (base in interfaceDecl.bases)
				mentionType(base, interfaceDecl.typeParameters);
			return;
		}
		var alias = found.aliases.get(name);
		if (alias != null)
			mentionType(alias.type, alias.typeParameters);
	}

	function settledType(members:Array<String>):Bool {
		for (member in members) {
			var module = owners.get(member);
			if (module == null || !settled(member) || !settledModule(module))
				return false;
		}
		return members.length > 0;
	}

	function mentionType(type:Null<AstType>, typeParameters:Array<String>):Void {
		if (type == null)
			return;
		var free = mentionSets.pop(), mentioned:Map<String, Bool> = free != null ? free : [];
		DependencyScanner.scanType(type, null, null, typeParameters, mentioned);
		for (name in mentioned.keys())
			create(name);
		mentioned.clear();
		mentionSets.push(mentioned);
	}

	/** Scans `field`'s initializer, and its type with `typed`: a field read or held by a created type. */
	function scanField(field:AstField, typeParameters:Array<String>, owner:String, typed = true):Void {
		var dependencies = scanner(), references = required(dependencies);
		var type = field.type;
		if (type != null && typed)
			DependencyScanner.scanType(type, null, null, typeParameters, references.types);
		var initializer = field.initializer;
		if (initializer != null)
			DependencyScanner.scanExpression(initializer, dependencies, typeParameters);
		followBodyReferences(references, owners.get(owner + ".new"), owner);
		release(dependencies);
	}

	function scanner():ScannedDependencies {
		var free = scanners.pop();
		return free != null ? free : new ScannedDependencies(true);
	}

	function release(dependencies:ScannedDependencies):Void {
		dependencies.clear();
		scanners.push(dependencies);
	}

	static function scanFunctionInto(fn:AstFunction, dependencies:ScannedDependencies):StoredReferences {
		var references = required(dependencies),
			typeParameters = fn.typeParameters;
		for (argument in fn.arguments) {
			var type = argument.type;
			if (type != null)
				DependencyScanner.scanType(type, null, null, typeParameters, references.types);
			var value = argument.defaultValue;
			if (value != null)
				DependencyScanner.scanExpression(value, dependencies, typeParameters);
		}
		var result = fn.result;
		if (result != null)
			DependencyScanner.scanType(result, null, null, typeParameters, references.types);
		if (fn.isAsync == true)
			DependencyScanner.scanAsyncDependencies(dependencies);
		DependencyScanner.scanBody(fn.body, dependencies, typeParameters);
		var stored = StoredReferences.of(references);
		dependencies.clear();
		return stored;
	}

	function scanFunction(fn:AstFunction):Void {
		var dependencies = scanner(),
			references = required(dependencies),
			typeParameters = fn.typeParameters;
		for (argument in fn.arguments) {
			var type = argument.type;
			if (type != null)
				DependencyScanner.scanType(type, null, null, typeParameters, references.types);
			var value = argument.defaultValue;
			if (value != null)
				DependencyScanner.scanExpression(value, dependencies, typeParameters);
		}
		var result = fn.result;
		if (result != null)
			DependencyScanner.scanType(result, null, null, typeParameters, references.types);
		if (fn.isAsync == true)
			DependencyScanner.scanAsyncDependencies(dependencies);
		DependencyScanner.scanBody(fn.body, dependencies, typeParameters);
		if (retainScanned) {
			var stored = StoredReferences.of(references);
			release(dependencies);
			scanned.set(fn.name, stored);
			follow(stored, owners.get(fn.name), ownerOf(fn.name));
		} else {
			followBodyReferences(references, owners.get(fn.name), ownerOf(fn.name));
			release(dependencies);
		}
	}

	/** The type or module `name` is a member of, whose own statics and functions its body names without qualifying them. */
	static function ownerOf(name:String):Null<String> {
		var dot = name.lastIndexOf(".");
		return dot > 0 ? name.substr(0, dot) : null;
	}

	static function required(dependencies:ScannedDependencies):BodyReferences {
		var references = dependencies.references;
		if (references == null)
			throw new compiler.core.InternalError("A scan for references was made without them");
		return references;
	}

	/** Reaches what `references` names, written in `module`. */
	function follow(references:StoredReferences, module:Null<String>, scope:Null<String>):Void {
		var own = scope == null ? null : lookup(module),
			ownClass = own == null || scope == null ? null : own.classes.get(scope);
		for (index in 0...references.namesCount())
			followName(references.name(index), own, ownClass, scope);
		for (index in 0...references.typesCount())
			create(references.type(index));
		if (references.methodsCount() == 0)
			return;
		var state = module == null ? null : modules.get(module),
			usings = state == null ? null : extensions.ofModule(state.source.path);
		for (index in 0...references.methodsCount())
			followMethod(references.method(index), usings);
	}

	/** Reaches what a live scan's `references` name without materializing a `StoredReferences` copy. */
	function followBodyReferences(references:BodyReferences, module:Null<String>, scope:Null<String>):Void {
		var own = scope == null ? null : lookup(module),
			ownClass = own == null || scope == null ? null : own.classes.get(scope);
		for (name in references.names.keys())
			followName(name, own, ownClass, scope);
		for (type in references.types.keys())
			create(type);
		if (compiler.core.Maps.isEmpty(references.methods))
			return;
		var state = module == null ? null : modules.get(module),
			usings = state == null ? null : extensions.ofModule(state.source.path);
		for (method in references.methods.keys())
			followMethod(method, usings);
	}

	function followName(name:String, own:Null<ModuleLookup>, ownClass:Null<AstClass>, scope:Null<String>):Void {
		reach(name);
		if (name.indexOf(".") < 0) {
			// An unqualified name is a local, or a function or static of the type or module the body is in.
			if (own != null && scope != null) {
				var member = own.member(scope, name);
				if (member != null)
					reach(member);
			}
			if (ownClass != null)
				readStaticField(ownClass, name);
		} else if (!owners.exists(name))
			readStatic(name);
		// A type used as a value (`Sys`, a class passed as `Class<T>`) can be reached into by reflection.
		if (!created.exists(name)) {
			var found = typeLookup(name);
			if (found != null
				&& (found.classes.exists(name) || found.enums.exists(name) || found.abstracts.exists(name)))
				create(name);
		}
	}

	function followMethod(method:String, usings:Null<Array<StaticExtensionTable.StaticExtensionOwner>>):Void {
		if (usings != null)
			for (owner in usings) {
				var ext = typeLookup(owner.name);
				if (ext != null) {
					var member = ext.member(owner.name, method);
					if (member != null)
						reach(member);
				}
			}
		if (!calledMethods.exists(method)) {
			calledMethods.set(method, true);
			for (owner in typeExtensions.keys()) {
				var ext = typeLookup(owner);
				if (ext != null) {
					var member = ext.member(owner, method);
					if (member != null)
						reach(member);
				}
			}
		}
	}

	/** A static field's initializer and accessors, when `name` names one. */
	function readStatic(name:String):Void {
		var dot = name.lastIndexOf(".");
		if (dot <= 0 || readFields.exists(name))
			return;
		var className = name.substr(0, dot),
			found = typeLookup(className),
			owner = found == null ? null : found.classes.get(className);
		if (owner != null)
			readStaticField(owner, name.substr(dot + 1));
		readFields.set(name, true);
	}

	function readStaticField(owner:AstClass, field:String):Void {
		var declared:Null<AstField> = null;
		for (candidate in owner.fields)
			if (candidate.isStatic && candidate.name == field)
				declared = candidate;
		if (declared == null)
			return;
		var name = owner.name + "." + field;
		if (readFields.exists(name))
			return;
		readFields.set(name, true);
		var type = declared.type;
		if (type != null)
			mentionType(type, owner.typeParameters);
		reach(owner.name + ".get_" + field);
		reach(owner.name + ".set_" + field);
	}
}

/** What `DemandedBodies` looks up in one module: its functions by name, its types' members, its declarations. */
private class ModuleLookup {
	public final functions:Map<String, AstFunction> = [];

	/** Each type's members by its qualified name: `T.member` for every function so named. */
	public final members:Map<String, Array<String>> = [];

	public final classes:Map<String, AstClass> = [];
	public final enums:Map<String, AstEnum> = [];
	public final abstracts:Map<String, AstAbstract> = [];
	public final interfaces:Map<String, AstInterface> = [];
	public final aliases:Map<String, AstTypeAlias> = [];

	/** Each type's members by their own names, made for a type the first time one of its bodies names something unqualified. */
	final byShortName:Map<String, Map<String, String>> = [];

	/** The qualified name of `owner`'s member `name`, if it has one. */
	public function member(owner:String, name:String):Null<String> {
		var named = byShortName.get(owner);
		if (named == null) {
			named = [];
			var list = members.get(owner);
			if (list != null)
				for (full in list)
					named.set(full.substr(owner.length + 1), full);
			byShortName.set(owner, named);
		}
		return named.get(name);
	}

	public function new(canonical:CanonicalModule, derived:Null<Array<AstFunction>>) {
		for (fn in canonical.functions)
			add(fn);
		if (derived != null)
			for (fn in derived)
				add(fn);
		for (declaration in canonical.classes)
			classes.set(declaration.name, declaration);
		for (declaration in canonical.enums)
			enums.set(declaration.name, declaration);
		for (declaration in canonical.abstracts)
			abstracts.set(declaration.name, declaration);
		for (declaration in canonical.interfaces)
			interfaces.set(declaration.name, declaration);
		for (declaration in canonical.aliases)
			aliases.set(declaration.name, declaration);
	}

	function add(fn:AstFunction):Void {
		functions.set(fn.name, fn);
		var dot = fn.name.lastIndexOf(".");
		if (dot > 0) {
			var owner = fn.name.substr(0, dot), list = members.get(owner);
			if (list == null) {
				list = [];
				members.set(owner, list);
			}
			list.push(fn.name);
		}
	}
}

/** A demand walk's answer: the bodies it reached, and the references of each body it scanned. */
typedef DemandedWalk = {
	final reached:Map<String, Bool>;
	final scanned:Map<String, StoredReferences>;
}
