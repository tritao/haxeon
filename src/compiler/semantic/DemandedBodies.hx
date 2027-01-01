package compiler.semantic;

import compiler.core.QualifiedName;
import compiler.core.StdlibNames;
import compiler.modules.ModuleState;
import compiler.semantic.DeclarationFacts;
import compiler.semantic.DeclarationFacts.FactAspect;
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
 * A body that is to be typed again because something it read changed is not settled, and is the body its last scan read: the
 * walk follows what that scan found (`keptScan`) and reads no body an edit left alone.
 *
 * A whole walk (`whole`) is asked for when an edit can have stopped the program reaching a library body: it reaches everything
 * the program does, settled or not, as a fresh build's walk would, following a settled body's references as its last scan
 * found them (`ModuleSessionRecord.bodyReferences`) and scanning one that has none. Every scan's references are given back
 * (`DemandedWalk.scanned`) for the modules to keep.
 *
 * A walk that reaches everything the program does, whole or the first of a session, notes what gave each edge first (`EdgeGivers`),
 * an edge being a name, a type or a method a body names, read where it names it. The session keeps that record while later builds
 * only extend what the program reaches (`holdsAfter`), and a build whose changed bodies still name everything they named first has
 * dropped nothing (`keepsFirsts`): it keeps the result instead of walking whole (docs/design/REACHABILITY_REUSE.md).
 *
 * A declaration gives edges as a body does, and the record names it as their giver: a created type gives what its declaration
 * writes, a static field read gives its type, and a module gives what its declarations root (a kept function or class, a static
 * initializer). A build that changed a module's declarations follows them again as they are (`followAgain`) and keeps the result
 * while each still gives what it gave first.
 */
class DemandedBodies {
	final program:AstProgram;
	final functionList:Array<AstFunction>;

	/** The functions SemanticAssembly derives from declarations (implicit constructors, interface accessors), by module once asked. */
	final derived:Array<AstFunction>;

	var derivedByModule:Null<Map<String, Array<AstFunction>>> = null;

	/** The names of `derived`, once a kept scan is asked for. */
	var derivedNames:Null<Map<String, Bool>> = null;

	/** What the walk looked up in each module it looked into: a build that walks little indexes little. */
	final lookups:Map<String, ModuleLookup> = [];

	final names:ProgramNames;
	final owners:Map<String, String>;
	final modules:Map<String, ModuleState>;
	final canonicalOf:(String) -> Null<CanonicalModule>;
	final extensions:StaticExtensionTable;

	/** The bodies and modules this build found changed, which are not settled whatever their state says. */
	final invalid:Map<String, Bool>;

	final invalidModules:Map<String, Bool>;

	final reached:Map<String, Bool> = [];

	/** Whether settled bodies, modules and types are walked as well, by their stored references. */
	final whole:Bool;

	/** Whether scanned bodies are compacted into `StoredReferences` for session retention (`keepSession` / `checkReuse`). */
	final retainScanned:Bool;

	/**
	 * The references of each body this walk scanned or took the kept scan of, and those a whole walk follows in place of scans
	 * of its own.
	 */
	final scanned:Map<String, StoredReferences>;

	/** How many bodies the walk read. */
	var scans = 0;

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

	/** What gave each edge first, when the walk records it (`EdgeGivers`). */
	final givers:Null<EdgeGivers>;

	/** The session's record, which the walk tells whether it reached beyond (`beyond`). */
	final within:Null<EdgeGivers>;

	/** The declarations' facts, which tell whether a function is the one its kept scan read (`keptScan`); null without a session. */
	final facts:Null<DeclarationFacts>;

	/** Whether a kept scan the walk follows is made again and compared (`--check-reuse`). */
	final checksKept:Bool;

	/** Whether scanning a body whose syntax was skipped throws `BodyRequired` instead of treating it as empty. */
	final requireBodies:Bool;

	/** Whether the walk reached a body `within` did not, settled or not, or followed a declaration it did not. */
	var beyond = false;

	/** New non-package root functions reached during an incremental walk with `within` (e.g. an added private method). */
	var addedRoots:Null<Array<String>> = null;

	/** Non-giver functions previously in `within.reached` that are no longer declared (e.g. a removed private method). */
	var removedReached:Null<Map<String, Bool>> = null;

	/**
	 * Whether something `within` followed is gone, or a changed declaration no longer gives an edge it gave first: the program may
	 * reach less than the record says.
	 */
	var dropped = false;

	/** While a changed declaration is followed again (`followAgain`): its giver, and by context the subjects of the edges it gives. */
	var collecting = "";

	var collected:Null<Map<String, Map<String, Bool>>> = null;

	/**
	 * Whether the walk passed something by as settled, started from changed bodies, or left out what lowering calls: it found other
	 * than a whole walk would.
	 */
	var partial = false;

	function new(program:AstProgram, functionList:Array<AstFunction>, derived:Array<AstFunction>,
			owners:Map<String, String>,
			modules:Map<String, ModuleState>, @:escaping canonicalOf:(String) -> Null<CanonicalModule>,
			names:ProgramNames,
			invalid:Map<String, Bool>, invalidModules:Map<String, Bool>, whole:Bool, lowers:Bool,
			scanned:Map<String, StoredReferences>, retainScanned:Bool, records:Bool, within:Null<EdgeGivers>,
			facts:Null<DeclarationFacts>, checksKept:Bool, requireBodies:Bool) {
		this.whole = whole;
		this.within = within;
		this.facts = facts;
		this.checksKept = checksKept;
		this.requireBodies = requireBodies;
		givers = records ? new EdgeGivers(reached) : null;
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
		if (within != null && !whole)
			for (ext in within.typeExtensions.keys())
				typeExtensions.set(ext, true);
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
		if (state == null || state.lastGoodRevision != state.revision || invalidModules.exists(name))
			return false;
		partial = true;
		return true;
	}

	/**
	 * The references the last scan of function `fn` found, when `fn` is what that scan read: neither its signature nor its body
	 * changed after it (`StoredReferences.scannedAt`). Null for a function a store gave the references of, and for one no unit
	 * read yet, whose facts tell nothing.
	 */
	function keptScan(fn:AstFunction):Null<StoredReferences> {
		var known = facts;
		if (known == null)
			return null;
		var name = fn.name, own = scanned.get(name);
		if (own != null)
			return own;
		if (!retainScanned)
			return null;
		// A function made from other declarations changes with them (an implicit constructor has its base's arguments), which
		// the facts of its own name do not tell: it is read again.
		var made = derivedNames;
		if (made == null) {
			made = [for (fn in derived) fn.name => true];
			derivedNames = made;
		}
		if (made.exists(name))
			return null;
		var owner = owners.get(name),
			state = owner == null ? null : modules.get(owner),
			references = state == null ? null : state.bodyReferencesOf(name);
		if (references == null || references.scannedAt == 0)
			return null;
		var body = known.existing(Body, name), signature = known.existing(Signature, name);
		if (body < 0 || signature < 0 || known.changedRevision(body) > references.scannedAt
			|| known.changedRevision(signature) > references.scannedAt)
			return null;
		if (checksKept && !fn.body.skipped) {
			var again = scanFunctionInto(fn, new ScannedDependencies(true), 0);
			if (!again.same(references))
				throw new compiler.core.InternalError('--check-reuse: the kept scan of $name is not what its body names now');
		}
		// The scan of the body as it is: what the build does with a body it scanned, it does with this one.
		scanned.set(name, references);
		return references;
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
	 * changed, which are not settled. When it `records`, the walk notes what gave each edge first, and gives that back when it reached
	 * everything a whole walk does; given the session's record `within`, it tells whether it reached a body that one did not.
	 */
	public static function of(program:AstProgram, functionList:Array<AstFunction>, derived:Array<AstFunction>,
			owners:Map<String, String>, modules:Map<String, ModuleState>,
			@:escaping canonicalOf:(String) -> Null<CanonicalModule>,
			names:ProgramNames, entryPoint:Null<String>, exported:Array<String>,
			rootModules:Array<String>, lowers:Bool, changed:Array<String>, invalid:Map<String, Bool>,
			invalidModules:Map<String, Bool>, whole:Bool, ?scanned:Map<String, StoredReferences>,
			retainScanned = true, settledWarm = false, ?keptClasses:Array<String>,
			?derivedNamesByModule:Map<String, Array<String>>, records = false, ?within:EdgeGivers,
			?facts:DeclarationFacts, checksKept = false, ?again:Array<String>, requireBodies = false):DemandedWalk {
		var walk = new DemandedBodies(program, functionList, derived, owners, modules, canonicalOf, names, invalid,
			invalidModules, whole, lowers, scanned ?? [], retainScanned, records, within, facts, checksKept,
			requireBodies);
		walk.walk(entryPoint, exported, [for (module in rootModules) module => true], lowers, changed, settledWarm,
			keptClasses, derivedNamesByModule, again);
		var givers = walk.givers;
		var extendedGivers:Null<EdgeGivers> = null;
		if (within != null && !whole && !walk.beyond && !walk.dropped
			&& (walk.addedRoots != null || walk.removedReached != null))
			extendedGivers = within.withDemandedChanges(walk.addedRoots, walk.removedReached);
		return {
			dropped: walk.dropped,
			reached: walk.reached,
			scanned: walk.scanned,
			scans: walk.scans,
			givers: givers == null || walk.partial ? null : givers.done(),
			extendedGivers: extendedGivers,
			beyond: walk.beyond
		};
	}

	/**
	 * Whether `references`, what body `name` names now, still name everything it named first in the walk that made `record`: if so,
	 * an edit of it that names less takes nothing out of what that walk reached.
	 */
	public static function keepsFirsts(record:EdgeGivers, name:String, references:StoredReferences):Bool {
		if (!record.gaveFirst(name))
			return true;
		var named:Map<String, Bool> = [], types:Map<String, Bool> = [], methods:Map<String, Bool> = [];
		for (index in 0...references.namesCount())
			named.set(references.name(index), true);
		for (index in 0...references.typesCount())
			types.set(references.type(index), true);
		for (index in 0...references.methodsCount())
			methods.set(references.method(index), true);
		// The contexts are the body's own (`follow`), so the kind alone tells where to look.
		return record.keeps(name, (context, subject) -> context.startsWith(TYPES)
			? types.exists(subject) : context.startsWith(METHODS)
			? methods.exists(subject) : named.exists(subject));
	}

	/**
	 * Whether `record` still holds after a build whose walk is `walk` and whose changed bodies are `invalid`, once the build took
	 * nothing out (`keepsFirsts`): the walk, given the record, reached nothing it did not (`beyond`), so the program reaches what the record's walk
	 * reached (`EdgeGivers.reached`), and each changed body the record follows was scanned again, so that the next build compares what
	 * it names. Else what an edit added was reached through edges the record has no giver of.
	 */
	public static function holdsAfter(record:EdgeGivers, walk:DemandedWalk, invalid:Map<String, Bool>):Bool {
		if (walk.beyond)
			return false;
		var next = walk.extendedGivers;
		for (name in invalid.keys())
			if (record.followed(name) && (next == null || next.followed(name)) && !walk.scanned.exists(name))
				return false;
		return true;
	}

	function walk(entryPoint:Null<String>, exported:Array<String>, rootModules:Map<String, Bool>, lowers:Bool,
			changed:Array<String>, settledWarm:Bool, keptClasses:Null<Array<String>>,
			derivedNamesByModule:Null<Map<String, Array<String>>>, again:Null<Array<String>>):Void {
		// A whole walk reaches what a fresh build's would, which keeps no body: a kept library body the edit changed is the
		// program's only if something still reaches it, as the edit may have removed its last caller (a static's initializer).
		if (!whole)
			for (name in changed) {
				partial = true;
				reach(name);
			}
		if (settledWarm && !whole) {
			partial = true;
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
						if (isRootModule || (kept(fn.metadata) && takes(ROOTS, name, giverOf(ROOTS, module))))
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
							if (fn != null && kept(fn.metadata) && takes(ROOTS, name, giverOf(ROOTS, module)))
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
					|| (kept(fn.metadata) && takes(ROOTS, name, giverOf(ROOTS, module ?? ""))))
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
		else
			partial = true;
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
						rootInitializers(declaration, giverOf(ROOTS, module));
			}
		} else {
			for (declaration in program.classes) {
				var giver = givers == null ? "" : ROOTS + (names.declarationModule(declaration.name) ?? "");
				if (kept(declaration.metadata) && takes(TYPES, declaration.name, giver))
					create(declaration.name);
				var module = owners.get(declaration.name + ".new");
				if (module != null && settledModule(module))
					continue;
				rootInitializers(declaration, giver);
			}
		}
		var record = within;
		if (again != null && again.length > 0 && record != null && !whole) {
			partial = true;
			if (anyGone(record, [for (module in again) module => true]))
				dropped = true;
			else
				for (module in again)
					followAgain(module, record, rootModules);
		}
		var threads = compiler.ir.pipeline.IrFunctionStages.irThreads(), stamp = scanStamp();
		while (pending.length > 0 || replays.length > 0) {
			if (replays.length > 0) {
				var name = replays.pop();
				if (name == null)
					continue;
				var references = storedReferences(name);
				if (references != null)
					follow(references, owners.get(name), ownerOf(name), name);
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
					(index, dependencies) -> batchRefs[index] = scanFunctionInto(batchFns[index], dependencies, stamp),
					32);
				for (index in 0...batchFns.length) {
					var fn = batchFns[index], stored = batchRefs[index];
					if (stored == null)
						continue;
					scans++;
					if (retainScanned)
						scanned.set(fn.name, stored);
					follow(stored, owners.get(fn.name), ownerOf(fn.name), fn.name);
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
		var isSettled = settled(name), known = within;
		if (isSettled && !whole) {
			partial = true;
			if (known != null && !known.followed(name))
				beyond = true;
			return;
		}
		var fn = functionNamed(name);
		if (fn == null)
			return;
		if (known != null && !known.followed(name)) {
			var ownerMod = owners.get(name), state = ownerMod == null ? null : modules.get(ownerMod);
			if (!whole && state != null && !state.packageCode) {
				var added = addedRoots;
				if (added == null) {
					added = [];
					addedRoots = added;
				}
				added.push(name);
			} else
				beyond = true;
		}
		reached.set(name, true);
		// A settled body a whole walk reaches is followed by its last scan; one only typed code reached was never scanned. So is
		// one to be typed again that is the body its last scan read.
		if (isSettled ? storedReferences(name) != null : keptScan(fn) != null)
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
		var known = within, record = givers;
		if (known != null && !known.followedType(name))
			beyond = true;
		if (record != null) {
			var declared = found.typeName(name);
			if (declared != null)
				record.types.set(declared, true);
		}
		var giver = giverOf(CREATED, name), list = reachMembers(name, found, giver);
		// A type an earlier build typed every member of, in a module unchanged since, had what it holds walked with them.
		if (list != null && settledType(list))
			return;
		followDeclaration(name, found, giver);
	}

	/** Reaches each member the created type `name` declares and what its static extensions bring in; its members. */
	function reachMembers(name:String, found:ModuleLookup, giver:String):Null<Array<String>> {
		var list = found.members.get(name);
		if (list != null)
			for (member in list)
				reach(member);
		for (owner in extensions.ofType(name)) {
			takes(EXTENSIONS, owner.name, giver);
			if (givers != null)
				givers.typeExtensions.set(owner.name, true);
			if (!typeExtensions.exists(owner.name)) {
				if (within != null && !whole)
					beyond = true;
				typeExtensions.set(owner.name, true);
				var ext = typeLookup(owner.name);
				if (ext != null)
					for (method in calledMethods.keys()) {
						var member = ext.member(owner.name, method);
						if (member != null)
							reach(member);
					}
			}
		}
		return list;
	}

	/** Creates the types the declaration of the created type `name` writes, and follows what its fields' initializers name. */
	function followDeclaration(name:String, found:ModuleLookup, giver:String):Void {
		var classDecl = found.classes.get(name);
		if (classDecl != null) {
			mentionType(classDecl.base, classDecl.typeParameters, giver);
			for (implemented in classDecl.interfaces)
				mentionType(implemented, classDecl.typeParameters, giver);
			if (classDecl.isStruct == true && classDecl.metadata.length > 0)
				scanTypeAnnotations(classDecl.metadata, classDecl.typeParameters, name, giver);
			for (field in classDecl.fields)
				scanField(field, classDecl.typeParameters, name, giver);
			return;
		}
		var enumDecl = found.enums.get(name);
		if (enumDecl != null) {
			for (caseDecl in enumDecl.cases)
				for (parameter in caseDecl.params)
					mentionType(parameter.type, enumDecl.typeParameters, giver);
			var fields = enumDecl.fields;
			if (fields != null)
				for (field in fields)
					scanField(field, enumDecl.typeParameters, name, giver);
			return;
		}
		var abstractDecl = found.abstracts.get(name);
		if (abstractDecl != null) {
			mentionType(abstractDecl.underlying, abstractDecl.typeParameters, giver);
			for (type in abstractDecl.fromTypes)
				mentionType(type, abstractDecl.typeParameters, giver);
			for (type in abstractDecl.toTypes)
				mentionType(type, abstractDecl.typeParameters, giver);
			for (field in abstractDecl.fields)
				scanField(field, abstractDecl.typeParameters, name, giver);
			var units = abstractDecl.units;
			if (units != null && units.length > 0) {
				var dependencies = scanner(), references = required(dependencies);
				for (unit in units)
					DependencyScanner.scanExpression(unit.factor, dependencies, abstractDecl.typeParameters);
				followBodyReferences(references, names.declarationModule(name), name, giver);
				release(dependencies);
				var storage = TypeStatics.storageName(name);
				if (names.declarationModule(storage) != null && takes(TYPES, storage, giver))
					create(storage);
			}
			if (abstractDecl.dimension != null)
				followDimensionExpr(abstractDecl.dimension, giver);
			return;
		}
		var interfaceDecl = found.interfaces.get(name);
		if (interfaceDecl != null) {
			for (base in interfaceDecl.bases)
				mentionType(base, interfaceDecl.typeParameters, giver);
			return;
		}
		var alias = found.aliases.get(name);
		if (alias != null)
			mentionType(alias.type, alias.typeParameters, giver);
	}

	/** Every static initializer of `declaration` runs at start-up, as the walk's roots have it; a static's type matters once it is read. */
	function rootInitializers(declaration:AstClass, giver:String):Void {
		for (field in declaration.fields)
			if (field.isStatic && field.initializer != null)
				scanField(field, declaration.typeParameters, declaration.name, giver, false);
		var init = compiler.ir.pipeline.StaticInitializationOrder.initFunction(declaration.name);
		if (owners.exists(init) && takes(ROOTS, init, giver))
			reach(init);
	}

	/** Whether a function `record` reached that gave an edge first, or a type or static field that gave it an edge first, is no longer declared. */
	function anyGone(record:EdgeGivers, changed:Map<String, Bool>):Bool {
		for (name in record.reached.keys())
			if (!owners.exists(name)) {
				if (record.gaveFirst(name))
					return true;
				var removed = removedReached;
				if (removed == null) {
					removed = [];
					removedReached = removed;
				}
				removed.set(name, true);
			}
		for (name in record.types.keys())
			if (names.declarationModule(name) == null && record.gaveFirst(CREATED + name))
				return true;
		for (name in record.statics.keys()) {
			var owner = QualifiedName.parentOrEmpty(name);
			if (owner.isEmpty())
				continue;
			var module = names.declarationModule(owner);
			if (module != null && !changed.exists(module))
				continue;
			var found = module == null ? null : lookup(module),
				declaration = found == null ? null : found.classes.get(owner),
				field = QualifiedName.last(name),
				declared = false;
			if (declaration != null)
				for (candidate in declaration.fields)
					if (candidate.isStatic && candidate.name == field)
						declared = true;
			if (!declared && record.gaveFirst(STATIC + name))
				return true;
		}
		return false;
	}

	/**
	 * Follows the declarations of `module`, which changed, as they are now, for a walk that keeps `record`: what the module roots,
	 * each of its types the record's walk created, each of its static fields that walk read, and each of its functions that walk
	 * followed, whose unqualified names mean what the module now declares. What they newly reach is this walk's to find
	 * (`beyond`); a declaration that no longer gives an edge it gave first may have been the last to reach something (`dropped`).
	 */
	function followAgain(module:String, record:EdgeGivers, rootModules:Map<String, Bool>):Void {
		var found = lookup(module), state = modules.get(module);
		if (found == null || state == null) {
			dropped = true;
			return;
		}
		var given:Map<String, Map<String, Bool>> = [];
		collected = given;
		function keeps(giver:String):Void {
			if (!record.keeps(giver, (context, subject) -> {
				var subjects = given.get(context);
				return subjects != null && subjects.exists(subject);
			}))
				dropped = true;
			given.clear();
		}
		var roots = ROOTS + module;
		collecting = roots;
		if (state.packageCode && !rootModules.exists(module))
			for (name => fn in found.functions)
				if (kept(fn.metadata) && takes(ROOTS, name, roots))
					reach(name);
		for (declaration in found.classes) {
			if (kept(declaration.metadata) && takes(TYPES, declaration.name, roots))
				create(declaration.name);
			rootInitializers(declaration, roots);
		}
		keeps(roots);
		for (name in found.typeNames())
			if (record.types.exists(name)) {
				var giver = CREATED + name;
				collecting = giver;
				created.set(name, true);
				reachMembers(name, found, giver);
				followDeclaration(name, found, giver);
				keeps(giver);
			}
		for (declaration in found.classes)
			for (field in declaration.fields) {
				var name = declaration.name + "." + field.name;
				if (field.isStatic && record.statics.exists(name)) {
					var giver = STATIC + name;
					collecting = giver;
					readFields.set(name, true);
					followStatic(declaration, field, giver);
					keeps(giver);
				}
			}
		collecting = "";
		collected = null;
		for (name in found.functions.keys())
			if (record.followed(name) && !reached.exists(name)) {
				if (!settled(name))
					reach(name);
				else if (storedReferences(name) != null)
					replays.push(name);
				else
					dropped = true;
			}
	}

	function settledType(members:Array<String>):Bool {
		if (whole || anyPendingIr || members.length == 0)
			return false;
		for (member in members) {
			var module = owners.get(member), state = module == null ? null : modules.get(module);
			if (state == null || !settled(member) || state.lastGoodRevision != state.revision
				|| invalidModules.exists(state.name))
				return false;
		}
		partial = true;
		return true;
	}

	function mentionType(type:Null<AstType>, typeParameters:Array<String>, giver:String):Void {
		if (type == null)
			return;
		var free = mentionSets.pop(), mentioned:Map<String, Bool> = free != null ? free : [];
		DependencyScanner.scanType(type, null, null, typeParameters, mentioned);
		for (name in mentioned.keys())
			if (takes(TYPES, name, giver))
				create(name);
		mentioned.clear();
		mentionSets.push(mentioned);
	}

	/** Scans `field`'s initializer, and its type with `typed`: a field read or held by a created type. */
	function scanField(field:AstField, typeParameters:Array<String>, owner:String, giver:String, typed = true):Void {
		var dependencies = scanner(), references = required(dependencies);
		var type = field.type;
		if (type != null && typed)
			DependencyScanner.scanType(type, null, null, typeParameters, references.types);
		var initializer = field.initializer;
		if (initializer != null)
			DependencyScanner.scanExpression(initializer, dependencies, typeParameters);
		if (typed && !field.isStatic && field.metadata.length > 0)
			scanAnnotationMetadata(field.metadata, dependencies, typeParameters);
		followBodyReferences(references, owners.get(owner + ".new") ?? names.declarationModule(owner), owner, giver);
		release(dependencies);
	}

	/** Scans arguments of user-defined `@:annotation` metadata on a struct declaration. */
	function scanTypeAnnotations(metadata:Array<AstMetadata>, typeParameters:Array<String>, owner:String,
			giver:String):Void {
		var dependencies = scanner(), references = required(dependencies);
		if (scanAnnotationMetadata(metadata, dependencies, typeParameters))
			followBodyReferences(references, names.declarationModule(owner), owner, giver);
		release(dependencies);
	}

	/**
	 * Scans arguments of user-defined `@:annotation` metadata (such as `@:Range(min: 6mm, max: 60mm)`) so referenced
	 * unit abstracts and compile-time constants are demanded, while skipping built-in compiler directives like `@:allow`,
	 * `@:access`, and `@:forward` whose arguments are not value expressions.
	 */
	function scanAnnotationMetadata(metadata:Array<AstMetadata>, dependencies:ScannedDependencies,
			typeParameters:Array<String>):Bool {
		var scannedAny = false;
		for (meta in metadata) {
			if (!isAnnotationType(meta.name))
				continue;
			scannedAny = true;
			var references = dependencies.references;
			if (references != null)
				references.types.set(meta.name, true);
			for (arg in meta.arguments)
				switch arg {
					case NamedArgument(_, value, _):
						DependencyScanner.scanExpression(value, dependencies, typeParameters);
					case AssignmentValue(Assignment(_, value, _), _):
						DependencyScanner.scanExpression(value, dependencies, typeParameters);
					default:
						DependencyScanner.scanExpression(arg, dependencies, typeParameters);
				}
		}
		return scannedAny;
	}

	function isAnnotationType(name:String):Bool {
		var found = typeLookup(name);
		if (found == null)
			return false;
		var classDecl = found.classes.get(name);
		if (classDecl != null)
			return hasAnnotationMarker(classDecl.metadata);
		var abstractDecl = found.abstracts.get(name);
		return abstractDecl != null && hasAnnotationMarker(abstractDecl.metadata);
	}

	static function hasAnnotationMarker(metadata:Null<Array<AstMetadata>>):Bool {
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == "annotation")
					return true;
		return false;
	}

	function scanner():ScannedDependencies {
		var free = scanners.pop();
		return free != null ? free : new ScannedDependencies(true);
	}

	function release(dependencies:ScannedDependencies):Void {
		dependencies.clear();
		scanners.push(dependencies);
	}

	/** The revision this walk's scans are made at (`StoredReferences.scannedAt`), 0 without the facts that tell a later change. */
	inline function scanStamp():Int {
		var known = facts;
		return known == null ? 0 : known.revision;
	}

	static function scanFunctionInto(fn:AstFunction, dependencies:ScannedDependencies, scannedAt:Int):StoredReferences {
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
		var stored = StoredReferences.of(references, fn.body.skipped ? StoredReferences.PLACEHOLDER : scannedAt);
		dependencies.clear();
		return stored;
	}

	function scanFunction(fn:AstFunction):Void {
		if (requireBodies && fn.body.skipped)
			throw new compiler.syntax.AstBody.BodyRequired(fn.name, fn.span.file.path);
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
		scans++;
		if (retainScanned) {
			var stored = StoredReferences.of(references, fn.body.skipped ? StoredReferences.PLACEHOLDER : scanStamp());
			release(dependencies);
			scanned.set(fn.name, stored);
			follow(stored, owners.get(fn.name), ownerOf(fn.name), fn.name);
		} else {
			followBodyReferences(references, owners.get(fn.name), ownerOf(fn.name), fn.name);
			release(dependencies);
		}
	}

	/** The type or module `name` is a member of, whose own statics and functions its body names without qualifying them. */
	static function ownerOf(name:String):Null<String> {
		var owner = QualifiedName.parentOrEmpty(name);
		return owner.isEmpty() ? null : owner;
	}

	static function required(dependencies:ScannedDependencies):BodyReferences {
		var references = dependencies.references;
		if (references == null)
			throw new compiler.core.InternalError("A scan for references was made without them");
		return references;
	}

	/**
	 * The contexts of the edges `EdgeGivers` records, by kind: a qualified name means the same anywhere, an unqualified name what it
	 * means in its body's module and type, a method what the static extensions of its body's module make it.
	 */
	static inline final NAMES = "";

	static inline final UNQUALIFIED = "\u0001";
	static inline final TYPES = "\u0002";
	static inline final METHODS = "\u0003";

	/** The edge of a function or class its module roots (`@:keep`), and of a static extension a created type brings in. */
	static inline final ROOTS = "\u0004";

	static inline final EXTENSIONS = "\u0005";

	/** What starts the names of the givers that are no functions: a created type, a static field read, a module as what roots. */
	static inline final CREATED = "\u0002";

	static inline final STATIC = "\u0006";

	/** Whether edges are told apart by where they are read: the walk records them, or checks what a declaration gives. */
	inline function contexts():Bool
		return givers != null || collected != null;

	/** The giver named `name` of the kind `prefix` starts, when a giver's name is read. */
	inline function giverOf(prefix:String, name:String):String
		return contexts() ? prefix + name : "";

	/**
	 * Whether the walk follows the edge of `subject` in `context`, which `giver` gives (`""` for a root of every build): once when the walk
	 * notes what gave each edge first, as following it again finds nothing more, else every time.
	 */
	function takes(context:String, subject:String, giver:String):Bool {
		var given = collected;
		if (given != null && giver == collecting) {
			var subjects = given.get(context);
			if (subjects == null) {
				subjects = [];
				given.set(context, subjects);
			}
			subjects.set(subject, true);
		}
		var record = givers;
		return record == null || record.take(context, subject, giver);
	}

	/** Reaches what `references` names, written in `module` by `giver`. */
	function follow(references:StoredReferences, module:Null<String>, scope:Null<String>, giver:String):Void {
		var own = scope == null ? null : lookup(module),
			ownClass = own == null || scope == null ? null : own.classes.get(scope),
			local = contexts() ? UNQUALIFIED + (module ?? "") + UNQUALIFIED + (scope ?? "") : NAMES;
		for (index in 0...references.namesCount()) {
			var name = references.name(index);
			if (takes(!name.contains(".") ? local : NAMES, name, nameGiver(name, own, ownClass, scope, giver)))
				followName(name, own, ownClass, scope);
		}
		for (index in 0...references.typesCount()) {
			var type = references.type(index);
			if (takes(TYPES, type, giver))
				create(type);
		}
		if (references.methodsCount() == 0)
			return;
		var state = module == null ? null : modules.get(module),
			usings = state == null ? null : extensions.ofModule(state.source.path),
			filePath = state == null ? null : state.source.path,
			methods = contexts() ? METHODS + (module ?? "") : METHODS;
		for (index in 0...references.methodsCount()) {
			var method = references.method(index);
			if (takes(methods, method, giver))
				followMethod(method, usings, filePath);
		}
	}

	/** Reaches what a live scan's `references` name without materializing a `StoredReferences` copy. */
	function followBodyReferences(references:BodyReferences, module:Null<String>, scope:Null<String>,
			giver:String):Void {
		var own = scope == null ? null : lookup(module),
			ownClass = own == null || scope == null ? null : own.classes.get(scope),
			local = contexts() ? UNQUALIFIED + (module ?? "") + UNQUALIFIED + (scope ?? "") : NAMES;
		for (name in references.names.keys())
			if (takes(!name.contains(".") ? local : NAMES, name, nameGiver(name, own, ownClass, scope, giver)))
				followName(name, own, ownClass, scope);
		for (type in references.types.keys())
			if (takes(TYPES, type, giver))
				create(type);
		if (compiler.core.Maps.isEmpty(references.methods))
			return;
		var state = module == null ? null : modules.get(module),
			usings = state == null ? null : extensions.ofModule(state.source.path),
			filePath = state == null ? null : state.source.path,
			methods = contexts() ? METHODS + (module ?? "") : METHODS;
		for (method in references.methods.keys())
			if (takes(methods, method, giver))
				followMethod(method, usings, filePath);
	}

	/**
	 * The giver to record for the edge of `name`: none (`""`) when the name leads nowhere, as a local or a field read through
	 * one does (`box.width`). Nothing is reached through such an edge, so a body that stops naming it takes nothing out. A name that
	 * comes to lead somewhere does so by a declaration, which the body naming it is typed again for, and its walk reaches what
	 * the record did not.
	 */
	function nameGiver(name:String, own:Null<ModuleLookup>, ownClass:Null<AstClass>, scope:Null<String>,
			giver:String):String {
		if (givers == null || owners.exists(name) || names.declarationModule(name) != null)
			return giver;
		if (name.contains("."))
			return names.declarationModule(QualifiedName.parentOrEmpty(name)) != null ? giver : "";
		if (own != null && scope != null && own.member(scope, name) != null)
			return giver;
		if (ownClass != null)
			for (field in ownClass.fields)
				if (field.isStatic && field.name == name)
					return giver;
		return "";
	}

	function followName(name:String, own:Null<ModuleLookup>, ownClass:Null<AstClass>, scope:Null<String>):Void {
		reach(name);
		if (!name.contains(".")) {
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

	function followDimensionExpr(expr:compiler.syntax.Ast.AstDimensionExpr, giver:String):Void
		switch expr {
			case DimOne(_):
			case DimRef(refName, _):
				if (!created.exists(refName)) {
					var found = typeLookup(refName);
					if (found != null && found.abstracts.exists(refName) && takes(TYPES, refName, giver))
						create(refName);
				}
			case DimMul(left, right, _) | DimDiv(left, right, _):
				followDimensionExpr(left, giver);
				followDimensionExpr(right, giver);
			case DimPow(base, _, _):
				followDimensionExpr(base, giver);
		}

	function followMethod(method:String, usings:Null<Array<StaticExtensionTable.StaticExtensionOwner>>,
			?filePath:String):Void {
		if (method.startsWith("$unit:")) {
			if (filePath != null)
				for (typeName in names.unitScopes.candidatesFor(filePath, method.removePrefix("$unit:")))
					create(typeName);
			return;
		}
		if (filePath != null) {
			var dimTypes = names.unitScopes.dimensionalTypesInFile(filePath);
			for (typeName in dimTypes) {
				if (created.exists(typeName))
					continue;
				var found = typeLookup(typeName);
				if (found != null && found.member(typeName, method) != null)
					create(typeName);
			}
		}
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
		if (readFields.exists(name))
			return;
		var className = QualifiedName.parentOrEmpty(name);
		if (className.isEmpty())
			return;
		var found = typeLookup(className),
			owner = found == null ? null : found.classes.get(className);
		if (owner != null)
			readStaticField(owner, QualifiedName.last(name));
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
		var known = within, record = givers;
		if (known != null && !known.followedStatic(name))
			beyond = true;
		if (record != null)
			record.statics.set(name, true);
		followStatic(owner, declared, giverOf(STATIC, name));
	}

	/** Creates the type of `owner`'s static `field`, which is read, and reaches its accessors. */
	function followStatic(owner:AstClass, field:AstField, giver:String):Void {
		mentionType(field.type, owner.typeParameters, giver);
		reach(owner.name + ".get_" + field.name);
		reach(owner.name + ".set_" + field.name);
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

	/** The name of the type `name` as its declaration in the module holds it, or null when the module declares none. */
	public function typeName(name:String):Null<String> {
		var classDecl = classes.get(name);
		if (classDecl != null)
			return classDecl.name;
		var enumDecl = enums.get(name);
		if (enumDecl != null)
			return enumDecl.name;
		var abstractDecl = abstracts.get(name);
		if (abstractDecl != null)
			return abstractDecl.name;
		var interfaceDecl = interfaces.get(name);
		if (interfaceDecl != null)
			return interfaceDecl.name;
		var alias = aliases.get(name);
		return alias == null ? null : alias.name;
	}

	/** The names of the types the module declares. */
	public function typeNames():Array<String> {
		var all:Array<String> = [];
		for (declared in [classes.keys(), enums.keys(), abstracts.keys(), interfaces.keys(), aliases.keys()])
			for (name in declared)
				all.push(name);
		return all;
	}

	/** The qualified name of `owner`'s member `name`, if it has one. */
	public function member(owner:String, name:String):Null<String> {
		var named = byShortName.get(owner);
		if (named == null) {
			named = [];
			var list = members.get(owner);
			if (list != null)
				for (full in list)
					named.set(full.utf8Bytes().drop(owner.byteLength() + 1), full);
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
		var owner = QualifiedName.parentOrEmpty(fn.name);
		if (!owner.isEmpty()) {
			var list = members.get(owner);
			if (list == null) {
				list = [];
				members.set(owner, list);
			}
			list.push(fn.name);
		}
	}
}

/**
 * A demand walk's answer: the bodies it reached, the references of each body it scanned, and what gave each edge first when it was
 * asked to note that and reached everything the program does.
 */
typedef DemandedWalk = {
	final reached:Map<String, Bool>;

	/** What each body the walk had to know the references of names: read from the body, or its kept scan (`keptScan`). */
	final scanned:Map<String, StoredReferences>;

	/** How many of them the walk read the body for. */
	final scans:Int;
	final givers:Null<EdgeGivers>;

	/** Extended/pruned `EdgeGivers` over `within` when an incremental walk only added project roots or removed non-giver functions. */
	final extendedGivers:Null<EdgeGivers>;

	/** Whether it reached a body the session's record did not (`DemandedBodies.of`, `within`). */
	final beyond:Bool;

	/** Whether the program may reach less than the session's record says: a changed declaration takes away what it gave first. */
	final dropped:Bool;
}
