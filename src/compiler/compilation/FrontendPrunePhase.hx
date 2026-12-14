package compiler.compilation;

import compiler.compilation.FrontendCompilation.FrontendBuild;
import compiler.core.AllocationMeter;
import compiler.core.CancellationToken;
import compiler.core.InternalError;
import compiler.modules.ModuleState;
import compiler.semantic.LambdaName;

/** The last settled prune of a module, kept in `SessionState.modulePrunes` by module id. */
typedef ModulePruneRecord = {
	var prunedIn:Int;
	final parseVersion:Int;
	final unitsVersion:Int;
	final kept:Null<Array<String>>;
}

/** What the prune of one module finds (`FrontendCompilation.pruneModule`). */
typedef ModulePrune = {
	/** The cached functions it drops. */
	final removed:Array<String>;

	/** The generated functions it keeps and gives the module as owner, in the order it found them, a function more than once. */
	final kept:Array<String>;
}

/** `--check-reuse`: what pruning every module afresh finds (`FrontendCompilation.freshPrune`). */
typedef FreshPrune = {
	/** By module, the functions it keeps. */
	final kept:Map<String, Array<String>>;

	/** The owners after it. */
	final owners:Map<String, String>;
}

/**
 * Function pruning phase of the frontend: sweeping unreached library bodies, pruning cached
 * module functions, incremental prune reuse, and `--check-reuse` prune verification.
 */
@:nullSafety(Strict)
class FrontendPrunePhase {
	/**
	 * After an edit that can have stopped the program reaching a library body (`SemanticAssemblyResult.wholeReach`), drops each
	 * library body it no longer reaches, which a fresh build would not type (docs/design/DEMAND_TYPING.md, "Incremental builds").
	 * A body stays while the walk reaches it, or while typed code of a function that stays reaches it, by the rule typing's closure
	 * follows (`ReachedBodies.reachesOf`): the mark starts from what the walk reached and follows typed code, and a function
	 * marked keeps its origin and the lambdas and helpers made for it. A function made for a body dropped goes with it. A body
	 * dropped is forgotten as typed too (`ModuleUnit.typedBody`), so the program reaching it again types it again.
	 */
	public static function sweepUnreachedBodies(build:FrontendBuild):Void {
		var whole = build.semanticAssembly.wholeReach, checked = build.semanticAssembly.checkedReach;
		if (whole != null) {
			for (module => list in unreachedBodies(build, whole)) {
				var state = build.context.state.writableState(module, build.rollbackModules);
				removeCachedFunctions(build.context.state, state, list);
				for (name in list)
					state.units.setTypedBody(name, false);
				build.touchedModules.set(module, true);
			}
		} else if (checked != null) {
			// The edit was taken to leave every body reached: `--check-reuse` holds the build to it.
			var unreached = [for (list in unreachedBodies(build, checked)) for (name in list) name];
			if (unreached.length > 0) {
				unreached.sort(Reflect.compare);
				throw new InternalError('--check-reuse: the build kept bodies the program no longer reaches, though nothing in the edit was taken to drop one: ${unreached.join(", ")}');
			}
		}
	}

	/** The library bodies `whole` (what the walk reaches) and typed code no longer reach, and the functions made for them, by module. */
	static function unreachedBodies(build:FrontendBuild, whole:Map<String, Bool>):Map<String, Array<String>> {
		var context = build.context, modules = context.state.modules, owners = build.semanticAssembly.owners;
		var hasLibraryBodies = false;
		for (module in build.names) {
			var state = modules.get(module);
			if (state != null && state.packageCode)
				for (unit in state.units.all)
					if (unit.typed != null) {
						hasLibraryBodies = true;
						break;
					}
			if (hasLibraryBodies)
				break;
		}
		if (!hasLibraryBodies)
			return [];
		var holders:Map<String, ModuleState> = [], madeFor:Map<String, Array<String>> = [];
		for (module in build.names) {
			var state = modules.get(module);
			if (state != null) {
				for (name => unit in state.units.all) {
					var fn = unit.typed;
					if (fn == null)
						continue;
					holders.set(name, state);
					var origin = fn.origin;
					// What was made for a function lives with it, as the prune keeps it: its parts (lambdas, its dispatch entry)
					// and the adapters made for it. A specialization, or a shared helper (made for its subject), lives only while
					// something asks for it.
					if (origin != null && fn.originKind != compiler.types.TypedAst.FunctionOriginKind.Specialization) {
						var made = madeFor.get(origin);
						if (made == null) {
							made = [];
							madeFor.set(origin, made);
						}
						made.push(name);
					}
				}
			}
		}
		var classes:Map<String, compiler.syntax.Ast.AstClass> = [
			for (declaration in build.semanticAssembly.canonicalProgram.classes) declaration.name => declaration
		];
		// The mark is over units: a function, a field's initializer, a struct's constructor, a specialized owner. A live unit
		// makes live what its record says typing it asked for (the specializations and helpers it used), what its typed code
		// reaches, the shared helpers it uses (as the prune keeps them, `ProgramUnits`), and what was
		// made for it.
		var facts = context.state.declarationFacts,
			irFacts = context.session == null ? null : context.session.unitIrFacts;
		var marked:Map<String, Bool> = [], queue:Array<String> = [];
		function live(name:String):Void
			if (!marked.exists(name)) {
				marked.set(name, true);
				queue.push(name);
			}
		// Field initializers are typed with their class, not as functions: a static one runs at start-up, as a fresh build's walk
		// has every static initializer a root, and an instance one runs in the constructor of the class it is created with.
		var typedClasses:Map<String, compiler.types.TypedAst.TypedClass> = [
			for (declaration in build.typed().classes) declaration.name => declaration
		];
		var created:Map<String, Bool> = [];
		function create(name:String):Void {
			var current:Null<String> = name;
			while (current != null && !created.exists(current)) {
				created.set(current, true);
				var typedClass = typedClasses.get(current);
				if (typedClass != null)
					for (field in typedClass.fields) {
						var initializer = field.initializer;
						if (!field.isStatic && initializer != null) {
							live(compiler.semantic.InitializerUnit.of(current, field.name));
							compiler.types.typing.ProgramTyper.ReachedBodies.reachesOfInitializer(initializer, live,
								create);
						}
					}
				var declaration = classes.get(current);
				if (declaration == null)
					return;
				// An implicit constructor is derived (`SemanticAssemblyResult.derived`), not among the declared methods.
				live(current + ".new");
				for (method in declaration.methods)
					live(current + "." + method.name);
				current = switch declaration.base {
					case NamedType(base), AppliedType(base, _): base;
					default: null;
				};
			}
		}
		// A member of a specialized owner the program has is kept with it, as the prune keeps it (`keepsPrune`).
		var currentSpecializedOwners = build.currentSpecializedOwners;
		for (name => holder in holders) {
			var fn = holder.units.typed(name);
			if (fn == null)
				continue;
			var physicalOwner = fn.physicalOwner;
			if (whole.exists(name) || !holder.packageCode && fn.origin == null
				|| physicalOwner != null && currentSpecializedOwners.exists(physicalOwner))
				live(name);
		}
		var reads = build.reads;
		if (reads != null)
			for (name in reads.programUnits.keys())
				live(name);
		for (typedClass in typedClasses)
			for (field in typedClass.fields) {
				var initializer = field.initializer;
				if (field.isStatic && initializer != null) {
					live(compiler.semantic.InitializerUnit.of(typedClass.name, field.name));
					compiler.types.typing.ProgramTyper.ReachedBodies.reachesOfInitializer(initializer, live, create);
				}
			}
		while (queue.length > 0) {
			var name = queue.pop() ?? "";
			var record = facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, name));
			if (record != null)
				for (fact in record.reads)
					if (facts.aspect(fact) == compiler.semantic.DeclarationFacts.FactAspect.Unit)
						live(facts.name(fact));
			var made = madeFor.get(name);
			if (made != null)
				for (child in made)
					live(child);
			var holder = holders.get(name);
			if (holder == null)
				continue;
			var fn = holder.units.typed(name);
			if (fn == null)
				continue;
			var edge = ModuleFunctionEdges.helperEdge(holder, name, facts, irFacts),
				helpers = edge == null ? null : edge.uses;
			if (helpers != null)
				for (helper in helpers)
					live(helper);
			var physicalOwner = fn.physicalOwner;
			if (physicalOwner != null)
				live(physicalOwner);
			var released = fn.releasedReaches;
			if (released != null)
				released.follow(live, create);
			else
				compiler.types.typing.ProgramTyper.ReachedBodies.reachesOfFunction(fn, live, create);
		}
		// What the sweep can drop: a library body nothing reaches, and a function made for one that nothing live asks for. A body the program no longer declares is not one: the prune drops it as it is no
		// module's.
		var declared:Null<Map<String, Bool>> = null;
		function declares(name:String):Bool {
			var map = declared;
			if (map == null) {
				map = [for (decl in build.semanticAssembly.functions) decl.name => true];
				declared = map;
			}
			return map.exists(name);
		}
		function dropped(name:String):Bool {
			if (marked.exists(name))
				return false;
			var current:Null<String> = name, seen = 0, specialized = false;
			while (current != null && seen++ < 64) {
				var holder = holders.get(current), fn = holder == null ? null : holder.units.typed(current);
				if (holder == null || fn == null) {
					// A generic function has no body of its own, only its specializations: one belongs to a library when its
					// generic function is a library's.
					var module = specialized ? owners.get(current) : null,
						state = module == null ? null : modules.get(module);
					return state != null && state.packageCode && declares(current);
				}
				var origin = fn.origin;
				if (origin == null)
					return holder.packageCode && owners.get(current) == holder.name && declares(current);
				specialized = fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization;
				current = origin;
			}
			return false;
		}
		var byModule:Map<String, Array<String>> = [];
		for (name => holder in holders)
			if (dropped(name)) {
				var module = holder.name, list = byModule.get(module);
				if (list == null) {
					list = [];
					byModule.set(module, list);
				}
				list.push(name);
			}
		for (list in byModule)
			list.sort(Reflect.compare);
		return byModule;
	}

	/**
	 * Bumps the type version of the modules typing touched, and drops each module's cached functions that no longer belong to it. A
	 * module whose prune can find only what its last one found takes that one as it is (`keepsPrune`), so a build prunes the modules
	 * its edit reached; `--check-reuse` prunes every module afresh beside it and compares (`checkPrune`).
	 */
	public static function pruneCachedFunctions(build:FrontendBuild):Void {
		if (compiler.semantic.SemanticAssembly.isSettledLazy(build.semanticAssembly)) {
			build.allocationBeforeModulePrune = AllocationMeter.sample();
			build.allocationAfterModulePrune = build.allocationBeforeModulePrune;
			build.retyped = [];
			build.allocationAfterPrune = build.allocationBeforeModulePrune;
			return;
		}
		var context = build.context,
			modules = context.state.modules,
			names = build.names,
			owners = build.semanticAssembly.owners;
		sweepUnreachedBodies(build);
		for (module in build.touchedModules.keys()) {
			var state = modules.get(module);
			if (state != null)
				state.typeVersion++;
		}
		build.allocationBeforeModulePrune = AllocationMeter.sample();
		// Which shared helpers and specializations stay: those of the program's units.
		var reached = programUnits(build);
		var count = ++context.state.prunes;
		var fresh = context.options.checkReuse ? freshPrune(build, reached) : null;
		var changed = modulesChangedForPrune(build),
			derived:Null<Map<String, Array<String>>> = null;
		for (name in names) {
			checkCancelled(build.token);
			var state = modules.get(name), settled = !changed.exists(name);
			if (state == null || settled && keepsPrune(build, state, count, reached))
				continue;
			if (derived == null)
				derived = derivedByModule(build);
			var verdict = pruneModule(build, name, state, owners, ownedFunctions(build, state, derived), reached);
			applyPrune(build, name, state, verdict, reached, settled ? count : -1);
		}
		if (fresh != null)
			checkPrune(build, fresh);
		pruneUnusedKeyPathHelpers(context, names, build.rollbackModules);
		build.allocationAfterModulePrune = AllocationMeter.sample();
		build.retyped = FrontendCompilation.uniqueSorted(build.retyped);
		build.allocationAfterPrune = AllocationMeter.sample();
	}

	/** The program's units, which the prune keeps (`ProgramUnits`). */
	public static function programUnits(build:FrontendBuild):ProgramUnits.ProgramUnitsMark {
		var reads = build.reads;
		return ProgramUnits.of({
			session: build.context.state,
			sessionScope: build.context.session,
			names: build.names,
			owners: build.semanticAssembly.owners,
			invalidated: build.semanticAssembly.invalidated,
			typedByName: build.typedByName,
			currentSpecializedOwners: build.currentSpecializedOwners,
			setUp: reads == null ? null : reads.programUnits,
			reachMayDrop: build.semanticAssembly.wholeReach != null,
			checkReuse: build.context.options.checkReuse
		});
	}

	/**
	 * The modules whose prune may find what their last one did not, besides what `keepsPrune` checks: those typing wrote to, those
	 * holding a declaration the build invalidated, and those holding a unit whose record the build wrote or removed (a function made
	 * from another declaration, such as an interface variable's accessor, goes with that declaration, in a module no edit touched).
	 */
	static function modulesChangedForPrune(build:FrontendBuild):Map<String, Bool> {
		var owners = build.semanticAssembly.owners,
			facts = build.context.state.declarationFacts,
			changed:Map<String, Bool> = [for (module in build.touchedModules.keys()) module => true];
		for (name in build.semanticAssembly.invalidated.keys()) {
			var module = owners.get(name) ?? FrontendCompilation.initializerModule(name, owners);
			if (module == null) {
				var record = facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, name));
				if (record != null)
					module = record.module;
			}
			if (module != null)
				changed.set(module, true);
		}
		facts.modulesWrittenInBuild(changed);
		return changed;
	}

	/**
	 * Reuse the last prune only while the generated functions, their origins and their specialized owners remain valid.
	 * Specializations without a physical owner and shared helpers must still be program units. A helper retained only
	 * for its origin requires a full prune. Each build needs the owners of the kept functions restored.
	 */
	static function keepsPrune(build:FrontendBuild, state:ModuleState, count:Int,
			reached:ProgramUnits.ProgramUnitsMark):Bool {
		var moduleId = build.context.state.inputs.moduleId(state.name),
			record = build.context.state.modulePrunes.kept(moduleId);
		if (record == null || record.prunedIn != count - 1 || record.parseVersion != state.parseVersion
			|| record.unitsVersion != state.units.version || state.units.anyPending())
			return false;
		var kept = record.kept;
		if (kept != null) {
			var typedByName = build.typedByName,
				invalidated = build.semanticAssembly.invalidated,
				currentSpecializedOwners = build.currentSpecializedOwners;
			for (name in kept) {
				var fn = state.units.typed(name);
				if (fn == null)
					return false;
				var origin = fn.origin;
				if (origin == null || invalidated.exists(name) || invalidated.exists(origin))
					return false;
				// Publication can replay the very same generated function. As in pruneModule, a function in
				// this typing survives its origin being typed again, but never a move to another module.
				var published = typedByName.get(name);
				if (published == null) {
					if (typedByName.exists(origin))
						return false;
				} else if (published != fn || build.semanticAssembly.owners.get(name) != state.name
					|| !originDeclared(build, origin, build.semanticAssembly.owners))
					return false;
				var physicalOwner = fn.physicalOwner;
				if (physicalOwner != null) {
					if (!currentSpecializedOwners.exists(physicalOwner))
						return false;
				} else if (fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization
					&& !reached.has(name))
					return false;
				if (ModuleFunctionEdges.shared(fn) && !reached.has(name))
					return false;
			}
			var owners = build.semanticAssembly.owners;
			for (name in kept)
				owners.set(name, state.name);
		}
		record.prunedIn = count;
		build.context.state.modulePrunes.put(build.context.state.queries, moduleId, record);
		return true;
	}

	/** The functions the build made from other declarations (`SemanticAssemblyResult.derived`), by the module that owns each. */
	public static function derivedByModule(build:FrontendBuild):Map<String, Array<String>> {
		var owners = build.semanticAssembly.owners,
			result:Map<String, Array<String>> = [];
		for (name in build.semanticAssembly.derived) {
			var owner = owners.get(name);
			if (owner == null)
				continue;
			var owned = result.get(owner);
			if (owned == null) {
				owned = [];
				result.set(owner, owned);
			}
			owned.push(name);
		}
		return result;
	}

	/** The program's functions module `state` owns: its own declarations' and those made from other declarations. */
	public static function ownedFunctions(build:FrontendBuild, state:ModuleState,
			derived:Map<String, Array<String>>):Array<String> {
		var owners = build.semanticAssembly.owners,
			name = state.name;
		if (state.canonicalRevision != state.revision)
			return [
				for (unitName => unit in state.units.all)
					if (unit.typed != null && owners.get(unitName) == name) unitName
			];
		var owned = [for (fn in state.canonicalAllFunctions) if (owners.get(fn.name) == name) fn.name];
		var made = derived.get(name);
		if (made != null)
			for (functionName in made)
				owned.push(functionName);
		return owned;
	}

	/**
	 * Drops what `verdict` found the module no longer holds, with the record of a specialized owner the program no longer has, and
	 * records the prune with the module for the next build (`keepsPrune`) when `count` is the prune's: not for a module the build
	 * changed, whose verdict read what the build typed and invalidated in it, which the next build's does not.
	 */
	static function applyPrune(build:FrontendBuild, name:String, state:ModuleState, verdict:ModulePrune,
			reached:ProgramUnits.ProgramUnitsMark, count:Int):Void {
		var facts = build.context.state.declarationFacts,
			currentSpecializedOwners = build.currentSpecializedOwners,
			typedByName = build.typedByName,
			removed = verdict.removed;
		for (cached in removed) {
			var fn = state.units.typed(cached);
			if (fn == null)
				continue;
			// A specialization the program no longer has keeps no record.
			var owner = fn.physicalOwner;
			if (owner != null && !currentSpecializedOwners.exists(owner)) {
				var unit = facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, owner),
					record = facts.unitRecord(unit);
				if (record != null && record.module == name)
					facts.removeUnit(unit);
			}
			// A specialization dropped because nothing in the program asks for it changes for the units outside the program that
			// still do: one that comes back unchanged is typed again, and asks for it again.
			if (fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization && fn.physicalOwner == null
				&& !typedByName.exists(cached) && !reached.has(cached)) {
				var unit = facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, cached);
				if (unit >= 0)
					facts.changed(unit);
			}
		}
		if (removed.length > 0) {
			state = build.context.state.writableState(name, build.rollbackModules);
			removeCachedFunctions(build.context.state, state, removed);
		}
		if (count < 0)
			return;
		var kept:Array<String> = [];
		for (functionName => unit in state.units.all) {
			var fn = unit.typed;
			if (fn != null && fn.origin != null)
				kept.push(functionName);
		}
		// What `keepsPrune` takes as it is: a prune of a module the build did not change keeps every generated function it holds and
		// gives it the module as owner, and a member of a specialized owner is one.
		if (build.context.options.checkReuse) {
			var given:Map<String, Bool> = [for (functionName in verdict.kept) functionName => true];
			for (functionName => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null)
					continue;
				if ((fn.origin != null) != given.exists(functionName))
					throw new InternalError('--check-reuse: the prune of module "$name" '
						+ (given.exists(functionName) ? "gave" : "did not give") + ' "$functionName" an owner, which '
						+ (fn.origin == null ? "has no origin" : 'is made for "${fn.origin}"'));
				if (fn.physicalOwner != null && fn.origin == null)
					throw new InternalError('--check-reuse: "$functionName" of module "$name" is a member of '
						+ '"${fn.physicalOwner}" without an origin');
			}
		}
		var moduleId = build.context.state.inputs.moduleId(state.name);
		build.context.state.modulePrunes.put(build.context.state.queries, moduleId, {
			prunedIn: count,
			parseVersion: state.parseVersion,
			unitsVersion: state.units.version,
			kept: kept.length == 0 ? null : kept
		});
	}

	/**
	 * `--check-reuse`: what pruning every module of the build afresh finds, over a copy of the owners and the functions each module
	 * owns as the build's functions list them: each module's functions it keeps, and the owners after.
	 */
	public static function freshPrune(build:FrontendBuild, reached:ProgramUnits.ProgramUnitsMark):FreshPrune {
		var owners = build.semanticAssembly.owners.copy(),
			modules = build.context.state.modules,
			functionNamesByModule:Map<String, Array<String>> = [];
		for (fn in build.semanticAssembly.functions) {
			var owner = owners.get(fn.name);
			if (owner == null)
				continue;
			var owned = functionNamesByModule.get(owner);
			if (owned == null) {
				owned = [];
				functionNamesByModule.set(owner, owned);
			}
			owned.push(fn.name);
		}
		var kept:Map<String, Array<String>> = [];
		for (name in build.names) {
			var state = modules.get(name);
			if (state == null)
				continue;
			var verdict = pruneModule(build, name, state, owners, functionNamesByModule.get(name), reached),
				removed:Map<String, Bool> = [for (cached in verdict.removed) cached => true];
			kept.set(name, [for (cached in state.units.typedNames()) if (!removed.exists(cached)) cached]);
		}
		return {kept: kept, owners: owners};
	}

	/** `--check-reuse`: the prune kept in every module the functions a fresh one keeps (`freshPrune`), and gave the same owners. */
	public static function checkPrune(build:FrontendBuild, fresh:FreshPrune):Void {
		var modules = build.context.state.modules;
		for (name => expected in fresh.kept) {
			var state = modules.get(name);
			if (state == null)
				throw new InternalError('--check-reuse: the prune lost module "$name"');
			var held = state.units,
				wanted:Map<String, Bool> = [for (cached in expected) cached => true];
			for (cached in expected)
				if (!held.hasTyped(cached))
					throw new InternalError('--check-reuse: the prune dropped "$cached" from module "$name", which a fresh prune keeps');
			for (cached in held.typedNames())
				if (!wanted.exists(cached))
					throw new InternalError('--check-reuse: the prune kept "$cached" in module "$name", which a fresh prune drops');
		}
		var owners = build.semanticAssembly.owners;
		for (functionName => owner in fresh.owners)
			if (owners.get(functionName) != owner)
				throw new InternalError('--check-reuse: the prune gave "$functionName" owner ${owners.get(functionName)}, '
					+ 'where a fresh prune gives $owner');
		for (functionName in owners.keys())
			if (!fresh.owners.exists(functionName))
				throw new InternalError('--check-reuse: the prune gave "$functionName" an owner, where a fresh prune gives none');
	}

	/**
	 * Whether the program still declares `origin`, the unit a kept helper or lambda was made in: a function, or a field initializer
	 * (`Class.__init.x`), which is a unit of its own, typed and invalidated apart from its class's constructor.
	 */
	static function originDeclared(build:FrontendBuild, origin:String, owners:Map<String, String>):Bool {
		var initialized = compiler.semantic.InitializerUnit.ownerClass(origin);
		if (initialized == null)
			return owners.exists(origin);
		var module = owners.get(initialized + ".new"),
			holder = module == null ? null : build.context.state.modules.get(module);
		return holder != null && ModuleStructures.declared(holder, origin, owners);
	}

	/**
	 * What the prune of one module finds, given `owners` (which it gives the generated functions it keeps) and the functions of the
	 * program's declarations it owns: the cached functions that neither this typing nor a retained owner still accounts for, and the
	 * generated functions it keeps.
	 */
	public static function pruneModule(build:FrontendBuild, name:String, state:ModuleState, owners:Map<String, String>,
			ownedFunctions:Null<Array<String>>, readSpecializations:ProgramUnits.ProgramUnitsMark):ModulePrune {
		var generatedByModule = build.semanticAssembly.generatedByModule,
			invalidated = build.semanticAssembly.invalidated,
			typedByName = build.typedByName,
			currentSpecializedOwners = build.currentSpecializedOwners;
		var valid:Map<String, Bool> = [],
			kept:Array<String> = [];
		var selected = build.semanticAssembly.selected;
		// A declaration typed again that gave no function of its own name keeps none from an earlier build: one made generic is
		// typed per call, as specializations named after their type arguments, so a fresh build has no function of its name.
		if (ownedFunctions != null)
			for (functionName in ownedFunctions)
				if (!selected.exists(functionName) || typedByName.exists(functionName))
					valid.set(functionName, true);
		// A helper typed again this build is the copy of its subject's module now: a copy another module held before is stale.
		if (state.units.anySharedHelpers())
			for (cached => unit in state.units.all) {
				var fn = unit.typed;
				if (fn != null && ModuleFunctionEdges.shared(fn) && readSpecializations.has(cached)
					&& !(typedByName.exists(cached) && owners.get(cached) != name)) {
					valid.set(cached, true);
					owners.set(cached, name);
					kept.push(cached);
				}
			}
		var lambdaNames = generatedByModule.get(name);
		if (lambdaNames != null) {
			for (lambdaName in lambdaNames.keys())
				// Syntax names do not include capture hashes. If the owner was retyped, only the closures actually
				// produced by that typing can survive; a formerly capture-free closure may now have another name.
				if (!LambdaName.is(lambdaName)
					|| !typedByName.exists(LambdaName.outermost(lambdaName))
					|| typedByName.exists(lambdaName))
					valid.set(lambdaName, true);
		}
		// An unchanged caller can retain a call to a generated specialization.
		// Such bodies are absent from this request's typedNew, but must survive
		// pruning as long as their source origin still exists and is unchanged.
		// "Unchanged" means not semantically invalidated: an origin that is only re-selected because
		// another function in its module changed is retyped, but the callers that were not retyped
		// never request its specializations again, so the cached bodies must stay.
		var retainedSpecializations:Map<String, Bool> = [];
		var hasRetainedSpecializations = false;
		for (cached => unit in state.units.all) {
			var fn = unit.typed;
			if (fn == null)
				continue;
			var origin = fn.origin;
			// A lambda or adapter made inside a specialization names that specialization as its origin. When the
			// specialization was typed again in this request, its old lambdas that were not made again belong to the
			// earlier typing (an edit moved them, so they are named by another offset) and must not outlive it.
			var retyped = typedByName.exists(cached),
				supersededByRetyping = !retyped && origin != null && typedByName.exists(origin);
			// A function typed again this build may now be another module's. Keep only the fresh owner's copy,
			// otherwise assembling cached bodies can resurrect the previous owner's stale IR.
			var supersededOwner = retyped && owners.get(cached) != name;
			// Even when the generic origin is unchanged, a specialization can depend on a changed type's
			// representation. Its cached body and optional-value helpers are no longer valid in that case. A specialization is a
			// unit of its own, invalidated by what it read, whatever retyped its generic function. A generic function's specialization
			// also needs a caller that stays.
			var specialization = fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization;
			if (origin != null && originDeclared(build, origin, owners)
				&& (specialization || !invalidated.exists(origin))
				&& (!specialization || fn.physicalOwner != null || readSpecializations.has(cached))
				&& !supersededOwner
				&& !invalidated.exists(cached) && !supersededByRetyping) {
				valid.set(cached, true);
				owners.set(cached, name);
				kept.push(cached);
				retainedSpecializations.set(cached, true);
				hasRetainedSpecializations = true;
			}
		}
		if (hasRetainedSpecializations) {
			// Retained generated functions own further closures and adapters. Follow
			// that ownership transitively, but never revive children of a retyped body.
			var pending = [for (functionName in retainedSpecializations.keys()) functionName];
			// The functions a function owns, by owner, found once: an origin, or the function a lambda is written in
			// (`LambdaName.enclosing`). Looking for them among all the module's functions for each owner was quadratic.
			var ownedBy:Map<String, Array<String>> = [];
			function ownedFor(owner:String):Array<String> {
				var list = ownedBy.get(owner);
				if (list == null) {
					list = [];
					ownedBy.set(owner, list);
				}
				return list;
			}
			for (nested => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null)
					continue;
				if (fn.origin != null)
					ownedFor(fn.origin).push(nested);
				var enclosing = LambdaName.is(nested) ? LambdaName.enclosing(nested) : null;
				if (enclosing != null && enclosing != fn.origin)
					ownedFor(enclosing).push(nested);
			}
			while (pending.length > 0) {
				var parent = pending.pop();
				if (parent == null || typedByName.exists(parent))
					continue;
				var owned = ownedBy.get(parent);
				if (owned != null)
					for (nested in owned) {
						if (valid.exists(nested) || invalidated.exists(nested))
							continue;
						valid.set(nested, true);
						owners.set(nested, name);
						kept.push(nested);
						pending.push(nested);
					}
			}
		}
		if (build.lowerToIr)
			for (pending in state.units.pendingNames())
				valid.set(pending, true);
		// Kept by the assembly's owners, as the module's other functions are: a module that joins the program only for the helpers
		// it holds (`ProgramUnits`) was not assembled, and keeps none of its constructors.
		for (constructor in state.canonicalConstructors)
			if (owners.get(constructor) == name)
				valid.set(constructor, true);
		// A specialization cannot survive the removal of its physical owner. Its nested generated
		// functions belong to that same retired body, even when its generic source method is unchanged.
		var retired:Map<String, Bool> = [], foundRetired = false;
		for (cached => unit in state.units.all) {
			var fn = unit.typed;
			if (fn == null)
				continue;
			if (fn.physicalOwner != null && !currentSpecializedOwners.exists(fn.physicalOwner)) {
				retired.set(cached, true);
				foundRetired = true;
			}
		}
		while (foundRetired) {
			foundRetired = false;
			for (cached => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null)
					continue;
				if (!retired.exists(cached) && fn.origin != null && retired.exists(fn.origin)) {
					retired.set(cached, true);
					foundRetired = true;
				}
			}
		}
		for (cached in retired.keys())
			valid.remove(cached);
		return {
			removed: [for (cached => unit in state.units.all) if (unit.typed != null && !valid.exists(cached)) cached],
			kept: kept
		};
	}

	/**
	 * Drops functions of module `state` with what they were typed and lowered to, the structures they met, the objects they made, and
	 * the records of what they read.
	 */
	static function removeCachedFunctions(session:SessionState, state:ModuleState, names:Array<String>):Void
		for (cached in names) {
			state.units.removeFunction(cached);
			state.removeUnindexedBody(cached);
			var record = state.sessionRecord;
			if (record != null)
				record.bodyReferences.remove(cached);
			var facts = session.declarationFacts,
				unit = facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, cached),
				record = facts.unitRecord(unit);
			if (record != null && record.module == state.name)
				facts.removeUnit(unit);
			ModuleStructures.set(null, state, cached, null);
		}

	/**
	 * A key path literal helper, and the read and write accessors made with it, stay only while a function that stays in the
	 * program uses the literal. The helper is shared and recorded under one origin (the root's constructor), so the origin alone
	 * would keep it after its last user is edited away or removed.
	 */
	static function pruneUnusedKeyPathHelpers(context:CompilationContext, names:Array<String>,
			rollbackModules:Map<String, ModuleState>):Void {
		var anyHelpers = false;
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state != null && state.units.anyKeyPathHelpers()) {
				anyHelpers = true;
				break;
			}
		}
		if (!anyHelpers)
			return;
		var used:Map<String, Bool> = [];
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state != null && state.units.anyKeyPathUses())
				for (_ => unit in state.units.all) {
					var literals = unit.keyPathUses;
					if (literals != null)
						for (literal in literals.keys())
							used.set(literal, true);
				}
		}
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state == null || !state.units.anyKeyPathHelpers())
				continue;
			var unused = [
				for (cached => unit in state.units.all)
					if (unit.typed != null
					&& StringTools.startsWith(cached, compiler.types.typing.keypaths.KeyPathTyping.LITERAL_PREFIX)
					&& !used.exists(keyPathLiteralOf(cached))) cached
			];
			if (unused.length > 0)
				removeCachedFunctions(context.state, context.state.writableState(name, rollbackModules), unused);
		}
	}

	/** The literal a helper belongs to: a literal's own name ends in its access kind, an accessor adds one more (`:read` or `:write`). */
	static function keyPathLiteralOf(helper:String):String {
		var accessor = StringTools.endsWith(helper, ":read") || StringTools.endsWith(helper, ":write");
		if (!accessor)
			return helper;
		var base = helper.substr(0, helper.lastIndexOf(":"));
		return StringTools.endsWith(base, ":read") || StringTools.endsWith(base, ":write") ? base : helper;
	}

	static inline function checkCancelled(token:Null<CancellationToken>):Void
		if (token != null)
			token.check();
}
