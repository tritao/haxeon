package compiler.compilation;

import compiler.compilation.FrontendCompilation.FrontendBuild;
import compiler.compilation.PruneLedger.PruneEntry;
import compiler.core.AllocationMeter;
import compiler.core.CancellationToken;
import compiler.core.InternalError;
import compiler.modules.ModuleState;
import compiler.semantic.LambdaName;
import compiler.semantic.UnitKind;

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
 * Function pruning phase of the frontend: pruning cached module functions (helpers,
 * specializations, and unreached library bodies via `ProgramUnits`), incremental prune reuse,
 * and `--check-reuse` prune verification.
 */
class FrontendPrunePhase {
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
		for (module in build.touchedModules.keys()) {
			var state = modules.get(module);
			if (state != null)
				state.typeVersion++;
		}
		build.allocationBeforeModulePrune = AllocationMeter.sample();
		// Which shared helpers, specializations, and library bodies stay: those of the program's units.
		var scope = context.session,
			before = scope == null ? null : scope.programUnits,
			delta = build.delta;
		var reached = programUnits(build);
		dropUnaskedMembers(build, reached);
		var fresh = context.options.checkReuse ? freshPrune(build, reached) : null;
		var ledger = context.state.pruneLedger.placedFor(names),
			unitsHeld = delta.unitsUnchanged && ledger.units == before;
		var written = writtenNames(build);
		var changed = modulesChangedForPrune(build),
			derived:Null<Map<String, Array<String>>> = null,
			entries:Map<Int, Null<PruneEntry>> = [];
		for (place in 0...names.length) {
			if (place & 63 == 0)
				checkCancelled(build.token);
			var name = names[place],
				state = modules.get(name),
				settled = !changed.exists(name),
				entry = ledger.entry(place);
			if (state == null) {
				if (entry != null)
					entries.set(place, null);
				continue;
			}
			if (settled && entry != null) {
				var affected = holdsAny(state, written),
					taken = keepsPrune(build, state, entry, reached, unitsHeld && !affected, affected);
				if (taken != null) {
					if (taken != entry)
						entries.set(place, taken);
					continue;
				}
			}
			if (derived == null)
				derived = derivedByModule(build);
			var verdict = pruneModule(build, name, state, owners, ownedFunctions(build, state, derived), reached);
			var left = applyPrune(build, name, state, verdict, reached, settled);
			if (left != null || entry != null)
				entries.set(place, left);
		}
		context.state.pruneLedger = ledger.with(entries, reached);
		if (!context.options.checkReuse)
			build.keptPruneLedger = context.state.pruneLedger;
		dropUnreachedStructures(build, reached);
		if (fresh != null) {
			checkPrune(build, fresh);
			checkOriginCalls(build);
		}
		build.allocationAfterModulePrune = AllocationMeter.sample();
		build.retyped = FrontendCompilation.uniqueSorted(build.retyped);
		build.allocationAfterPrune = AllocationMeter.sample();
	}

	/** Past this many names typed or invalidated, looking each up in every module costs more than checking the modules. */
	static inline final MAX_WRITTEN_NAMES = 32;

	/** The functions the build typed or invalidated; null when they are too many to look up. */
	static function writtenNames(build:FrontendBuild):Null<Array<String>> {
		var names:Array<String> = [];
		for (name in build.semanticAssembly.invalidated.keys()) {
			if (names.length == MAX_WRITTEN_NAMES)
				return null;
			names.push(name);
		}
		for (name in build.typedByName.keys()) {
			if (names.length == MAX_WRITTEN_NAMES)
				return null;
			names.push(name);
		}
		return names;
	}

	/** Whether module `state` holds a function of one of `written` (`writtenNames`), or may: too many to tell. */
	static function holdsAny(state:ModuleState, written:Null<Array<String>>):Bool {
		if (written == null)
			return true;
		for (name in written)
			if (state.units.hasTyped(name))
				return true;
		return false;
	}

	/**
	 * Drops the structures library functions that hold no typed body met, once the program stops reaching them: a generic one is typed
	 * for its errors alone, so it is not among the functions `pruneModule` removes, and a compilation unit brings those that another
	 * program reached.
	 */
	static function dropUnreachedStructures(build:FrontendBuild, reached:ProgramUnits.ProgramUnitsMark):Void {
		var reach = build.semanticAssembly.wholeReach, state = build.context.state;
		if (reach == null)
			return;
		for (name in build.names) {
			var module = state.modules.get(name), structures = module == null ? null : module.structures();
			if (module == null || structures == null || !module.packageCode)
				continue;
			for (unit in structures.unitNames())
				if (!module.units.hasTyped(unit) && UnitKind.initializedClass(unit) == null
					&& !reach.exists(unit) && !reached.has(unit))
					ModuleStructures.set(build.context.session, state.writableState(name, build.rollbackModules), unit,
						null);
		}
	}

	/** The program's units, which the prune keeps (`ProgramUnits`). */
	public static function programUnits(build:FrontendBuild):ProgramUnits.ProgramUnitsMark {
		var reads = build.reads,
			semantic = build.context.state.semanticProgram,
			cachedDecls:Null<compiler.types.typing.SpecializationMembers.DemandDeclarations> = null;
		if (!build.context.livePatching && semantic != null) {
			cachedDecls = semantic.demandDeclarations;
			if (cachedDecls == null) {
				cachedDecls = new compiler.types
					.typing.SpecializationMembers.DemandDeclarations(build.semanticAssembly.canonicalProgram.classes);
				semantic.demandDeclarations = cachedDecls;
			}
		}
		var demands = new compiler.types
			.typing.SpecializationMembers.MemberDemands(build.semanticAssembly.canonicalProgram.classes,
			build.typed().classes, build.currentSpecializedOwners, build.context.livePatching,
			build.context.options.checkReuse, cachedDecls);
		build.memberDemands = demands;
		return ProgramUnits.of({
			session: build.context.state,
			sessionScope: build.context.session,
			names: build.names,
			owners: build.semanticAssembly.owners,
			invalidated: build.semanticAssembly.invalidated,
			typedByName: build.typedByName,
			currentSpecializedOwners: build.currentSpecializedOwners,
			setUp: reads == null ? null : reads.programUnits,
			wholeReach: build.semanticAssembly.wholeReach,
			knownReach: build.semanticAssembly.knownReach,
			namedLess: build.semanticAssembly.namedLess,
			declarationsFollowedAgain: build.semanticAssembly.declarationsFollowedAgain,
			checkedReach: build.semanticAssembly.checkedReach,
			classes: build.semanticAssembly.canonicalProgram.classes,
			typedClasses: build.typed().classes,
			memberDemands: demands,
			checkReuse: build.context.options.checkReuse,
			delta: build.delta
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
			var module = UnitKind.module(name, owners);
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
	 * `entry`, the last prune of module `state`, which the build changed nothing of, when this build's prune would find the same:
	 * the entry to keep for the next build; null when the module must be pruned again. Gives the module the owners of the kept
	 * functions, which each build needs restored.
	 *
	 * Once an entry is certified (`PruneEntry.certify`), a build that typed and invalidated no function of the module
	 * (`affected`) has them as the last build checked them, but for the `special` ones. With the very units of the last build
	 * (`held`) those stay too.
	 */
	static function keepsPrune(build:FrontendBuild, state:ModuleState, entry:PruneEntry,
			reached:ProgramUnits.ProgramUnitsMark, held:Bool, affected:Bool):Null<PruneEntry> {
		// Only a build that lowers keeps a function for its pending IR (`pruneModule`); an analysis leaves it pending.
		if (entry.parseVersion != state.parseVersion || entry.units != state.units.versionStamp()
			|| (build.lowerToIr && state.units.anyPending()))
			return null;
		var certified = entry.certified,
			kept = entry.kept;
		if (held && certified) {
			if (build.context.options.checkReuse && !verdictHolds(build, state, kept, reached))
				throw new InternalError('--check-reuse: the prune of module "${state.name}" was taken with the program\'s '
					+ "units unchanged, which checking it does not allow");
		} else {
			if (certified && !affected) {
				if (!verdictHolds(build, state, entry.special, reached))
					return null;
				if (build.context.options.checkReuse && !verdictHolds(build, state, kept, reached))
					throw new InternalError('--check-reuse: the certified prune of module "${state.name}" kept a function '
						+ "which checking it drops");
			} else if (!verdictHolds(build, state, kept, reached))
				return null;
			if (!certified)
				entry = entry.certify(state.units);
		}
		if (kept != null && build.context.options.checkReuse) {
			var owners = build.semanticAssembly.owners;
			for (name in kept)
				if (owners.get(name) != state.name)
					build.recordExtraOwner(name, state.name);
		}
		return entry;
	}

	/** Whether module `state` needs no function of its own it does not have, and keeps each generated one of `kept`. */
	static function verdictHolds(build:FrontendBuild, state:ModuleState, kept:Null<Array<String>>,
			reached:ProgramUnits.ProgramUnitsMark):Bool {
		// A module that joined the program only for the shared helpers it holds (`ProgramUnits`) was not assembled: none of its
		// declarations' functions are the program's, and a prune made while it was assembled kept them.
		if (!reached.builtSet.exists(state.name))
			for (unit in state.units.all) {
				var fn = unit.typed;
				if (fn != null && fn.origin == null && !ModuleFunctionEdges.shared(fn))
					return false;
			}
		if (state.packageCode && build.semanticAssembly.wholeReach != null)
			for (name => unit in state.units.all) {
				var fn = unit.typed;
				if (fn != null && fn.origin == null && !reached.has(name))
					return false;
			}
		if (kept != null)
			for (name in kept)
				if (!keptHolds(build, state, name, reached))
					return false;
		return true;
	}

	/** Whether the generated function `name` the last prune of module `state` kept stays as it was kept (`keepsPrune`). */
	static function keptHolds(build:FrontendBuild, state:ModuleState, name:String,
			reached:ProgramUnits.ProgramUnitsMark):Bool {
		var fn = state.units.typed(name);
		if (fn == null)
			return false;
		var origin = fn.origin, invalidated = build.semanticAssembly.invalidated;
		if (origin == null || invalidated.exists(name) || invalidated.exists(origin))
			return false;
		// Publication can replay the very same generated function. As in pruneModule, a function in
		// this typing survives its origin being typed again, but never a move to another module.
		var typedByName = build.typedByName, published = typedByName.get(name);
		if (published == null) {
			if (typedByName.exists(origin))
				return false;
		} else if (published != fn || build.ownerOf(name) != state.name
			|| !originDeclared(build, origin, build.semanticAssembly.owners))
			return false;
		var physicalOwner = fn.physicalOwner;
		if (physicalOwner != null) {
			if (!build.currentSpecializedOwners.exists(physicalOwner) || !stays(build, fn))
				return false;
		} else if (fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization && !reached.has(name))
			return false;
		return !ModuleFunctionEdges.shared(fn) || reached.has(name);
	}

	/**
	 * Takes the members the program's units do not ask for out of their specializations (`MemberDemands.dropUnasked`): those the
	 * typer kept for code this prune leaves out. The typed program, its objects and the specialization the session keeps for the
	 * next build (`SessionScope.ownerSpecializations`) lose them, and the prune their functions.
	 */
	static function dropUnaskedMembers(build:FrontendBuild, reached:ProgramUnits.ProgramUnitsMark):Void {
		var demands = build.memberDemands;
		if (demands == null)
			return;
		var currentDemanded = demands.demandedClasses(),
			verified = build.context.options.checkReuse ? null : reached.dropUnaskedVerified;
		if (verified != null && verified.length == currentDemanded.length) {
			var same = true;
			for (i in 0...verified.length)
				if (verified[i] != currentDemanded[i]) {
					same = false;
					break;
				}
			if (same)
				return;
		}
		var classes = build.typed().classes,
			scope = build.context.session,
			changes = demands.dropUnasked(reached.unitNotes);
		for (change in changes) {
			var before = classes[change.index], trimmed = change.typed;
			classes[change.index] = trimmed;
			FrontendIrAssemblyPhase.replaceClassObject(build, trimmed);
			if (scope == null)
				continue;
			var kept = scope.ownerSpecializations.kept(compiler.ir.IrSymbol.of(before.name).id);
			if (kept == null || kept.typed != before)
				continue;
			var names:Map<String, Bool> = [for (fn in trimmed.methods) fn.name => true], outputs = kept.methodOutputs;
			scope.ownerSpecializations.put(build.context.state.queries, compiler.ir.IrSymbol.of(before.name).id, {
				typed: trimmed,
				output: kept.output,
				methodOutputs: outputs == null ? null : [for (entry in outputs) if (names.exists(entry.name)) entry]
			});
		}
		if (!build.context.options.checkReuse)
			reached.dropUnaskedVerified = changes.length == 0 ? currentDemanded : demands.demandedClasses();
	}

	/** Whether `fn`, a member of an owner specialization, is one its specialization has (`MemberDemands.stays`). */
	static function stays(build:FrontendBuild, fn:compiler.types.TypedAst.TypedFunction):Bool {
		var demands = build.memberDemands;
		return demands == null || demands.stays(fn.name, fn);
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
		var canonical = build.context.state.canonicalOf(name);
		if (canonical == null || canonical.moduleRevision != state.revision)
			return [
				for (unitName => unit in state.units.all)
					if (unit.typed != null && owners.get(unitName) == name) unitName
			];
		var owned = [for (fn in canonical.functions) if (owners.get(fn.name) == name) fn.name];
		var made = derived.get(name);
		if (made != null)
			for (functionName in made)
				owned.push(functionName);
		return owned;
	}

	/**
	 * Drops what `verdict` found the module no longer holds, with the record of a specialized owner the program no longer has, and
	 * gives the entry the next build may take the prune by (`keepsPrune`): none for a module the build changed (`settled` false),
	 * whose verdict read what the build typed and invalidated in it, which the next build's does not.
	 */
	static function applyPrune(build:FrontendBuild, name:String, state:ModuleState, verdict:ModulePrune,
			reached:ProgramUnits.ProgramUnitsMark, settled:Bool):Null<PruneEntry> {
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
			// A specialization or shared helper dropped because nothing in the program asks for it changes for the units outside
			// the program that still do: one that comes back unchanged is typed again, and asks for it again. An analysis that
			// leaves a body untyped does not see what that body reaches, so a kept library function can still call one.
			if ((fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization && fn.physicalOwner == null
				|| ModuleFunctionEdges.shared(fn))
				&& !typedByName.exists(cached) && !reached.has(cached)) {
				var unit = facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, cached);
				if (unit >= 0)
					facts.changed(unit);
			}
		}
		if (removed.length > 0) {
			build.demandPrunedAny = true;
			state = build.context.state.writableState(name, build.rollbackModules);
			removeCachedFunctions(build.context.state, state, removed);
			if (state.packageCode) {
				var selected = build.semanticAssembly.selected;
				for (cached in removed)
					if (!selected.exists(cached) || typedByName.exists(cached))
						state.units.setTypedBody(cached, false);
				if (!build.touchedModules.exists(name)) {
					build.touchedModules.set(name, true);
					state.typeVersion++;
				}
			}
		}
		if (!settled)
			return null;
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
		return new PruneEntry(state.parseVersion, state.units.versionStamp(), kept.length == 0 ? null : kept);
	}

	/**
	 * `--check-reuse`: what pruning every module of the build afresh finds, over a copy of the owners and the functions each module
	 * owns as the build's functions list them: each module's functions it keeps, and the owners after.
	 */
	public static function freshPrune(build:FrontendBuild, reached:ProgramUnits.ProgramUnitsMark):FreshPrune {
		var owners = build.semanticAssembly.owners.copy(),
			extra = build.extraOwners;
		if (extra != null)
			for (key => value in extra)
				owners.set(key, value);
		var modules = build.context.state.modules,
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
			var verdict = pruneModule(build, name, state, owners, functionNamesByModule.get(name), reached,
				(cached, owner) -> owners.set(cached, owner)),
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
			if (build.ownerOf(functionName) != owner)
				throw new InternalError('--check-reuse: the prune gave "$functionName" owner ${build.ownerOf(functionName)}, '
					+ 'where a fresh prune gives $owner');
		for (functionName in owners.keys())
			if (!fresh.owners.exists(functionName))
				throw new InternalError('--check-reuse: the prune gave "$functionName" an owner, where a fresh prune gives none');
		var extra = build.extraOwners;
		if (extra != null)
			for (functionName in extra.keys())
				if (!fresh.owners.exists(functionName))
					throw new InternalError('--check-reuse: the prune gave "$functionName" an owner, where a fresh prune gives none');
	}

	/**
	 * `--check-reuse`: a generated function that is not shared stays and goes with its origin (`pruneModule`), so only code made
	 * with that origin calls it: the origin, what was made for it, and the lambdas written in either. A call from any other function
	 * means the helper is used by name across units, and an edit that types its origin again drops it under unchanged callers: it
	 * must be a shared helper, which stays while a unit that stays reads it (`ModuleFunctionEdges.shared`). The fresh prune
	 * `checkPrune` compares with applies the same rules, so it cannot see this.
	 */
	static function checkOriginCalls(build:FrontendBuild):Void {
		var modules = build.context.state.modules,
			functions:Map<String, compiler.types.TypedAst.TypedFunction> = [];
		for (name in build.names) {
			var state = modules.get(name);
			if (state != null)
				for (unitName => unit in state.units.all) {
					var fn = unit.typed;
					if (fn != null)
						functions.set(unitName, fn);
				}
		}
		// Whether `caller` is `origin` or was made with it: its origin chain and its enclosing functions, followed both ways. A
		// constructor is made with its class's field initializers, whose code its body takes in.
		function madeWith(caller:String, origin:String):Bool {
			var initialized = UnitKind.initializedClass(origin),
				constructor = initialized == null ? null : initialized + ".new";
			var pending = [caller], seen:Map<String, Bool> = [];
			while (pending.length > 0) {
				var current = pending.pop() ?? "";
				if (current == origin || current == constructor)
					return true;
				if (seen.exists(current))
					continue;
				seen.set(current, true);
				var fn = functions.get(current), enclosing = LambdaName.enclosing(current);
				if (fn != null && fn.origin != null)
					pending.push(fn.origin);
				if (enclosing != null)
					pending.push(enclosing);
			}
			return false;
		}
		for (name in build.names) {
			var state = modules.get(name);
			if (state != null)
				for (caller => unit in state.units.all) {
					var ir = unit.ir;
					if (ir == null || unit.typed == null || unit.irPending)
						continue;
					for (callee in FrontendCompilation.callsIn(ir)) {
						// A dispatch entry is made with its function and goes with it: what may call the function may call it.
						var fn = functions.get(compiler.types.typing.calls.DefaultArguments.dispatchTarget(callee)
							?? callee);
						if (fn == null || ModuleFunctionEdges.shared(fn)
							|| fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization)
							continue;
						final origin = fn.origin;
						if (origin == null || madeWith(caller, origin))
							continue;
						throw new InternalError('--check-reuse: "$caller" calls "$callee", which is made for "$origin" and goes '
							+ 'when it is typed again: a function used by name across units must be a shared helper');
					}
				}
		}
	}

	/**
	 * Whether the program still declares `origin`, the unit a kept helper or lambda was made in: a function, or a field initializer
	 * (`Class.__init.x`), which is a unit of its own, typed and invalidated apart from its class's constructor.
	 */
	static function originDeclared(build:FrontendBuild, origin:String, owners:Map<String, String>):Bool {
		var initialized = UnitKind.initializedClass(origin);
		if (initialized == null)
			return owners.exists(origin) || build.ownerOf(origin) != null;
		var module = owners.get(initialized + ".new"),
			holder = module == null ? null : build.context.state.modules.get(module);
		return holder != null
			&& ModuleStructures.declared(holder, origin, owners, build.context.state.canonicalClassesOf(holder.name));
	}

	/** Whether `origin` (or its enclosing dispatch target, lambda, or non-specialization/non-shared origin chain) is reached by `ProgramUnits`. */
	static function originReached(state:ModuleState, origin:String, reached:ProgramUnits.ProgramUnitsMark):Bool {
		var current:Null<String> = origin, depth = 0;
		while (current != null && depth++ < 16) {
			if (reached.has(current))
				return true;
			var target = compiler.types.typing.calls.DefaultArguments.dispatchTarget(current);
			if (target != null && target != current) {
				current = target;
				continue;
			}
			if (LambdaName.is(current)) {
				var outer = LambdaName.outermost(current);
				if (outer != current) {
					current = outer;
					continue;
				}
			}
			var fn = state.units.typed(current);
			if (fn == null || fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization
				|| ModuleFunctionEdges.shared(fn))
				break;
			var parent = fn.origin;
			if (parent == null || parent == current)
				break;
			current = parent;
		}
		return false;
	}

	/**
	 * What the prune of one module finds, given `owners` (which it gives the generated functions it keeps) and the functions of the
	 * program's declarations it owns: the cached functions that neither this typing nor a retained owner still accounts for, and the
	 * generated functions it keeps.
	 */
	public static function pruneModule(build:FrontendBuild, name:String, state:ModuleState, owners:Map<String, String>,
			ownedFunctions:Null<Array<String>>, readSpecializations:ProgramUnits.ProgramUnitsMark,
			?recordOwner:(String, String) -> Void):ModulePrune {
		var generatedByModule = build.semanticAssembly.generatedByModule,
			invalidated = build.semanticAssembly.invalidated,
			typedByName = build.typedByName,
			currentSpecializedOwners = build.currentSpecializedOwners;
		var valid:Map<String, Bool> = [],
			kept:Array<String> = [];
		var selected = build.semanticAssembly.selected;
		// A declaration typed again that gave no function of its own name keeps none from an earlier build: one made generic is
		// typed per call, as specializations named after their type arguments, so a fresh build has no function of its name.
		// In library code (`state.packageCode`), a body stays only while `ProgramUnits` reaches it.
		if (ownedFunctions != null)
			for (functionName in ownedFunctions)
				if ((!selected.exists(functionName) || typedByName.exists(functionName))
					&& (!state.packageCode || readSpecializations.has(functionName)))
					valid.set(functionName, true);
		// A helper typed again this build is the copy of its subject's module now: a copy another module held before is stale.
		if (state.units.anySharedHelpers())
			for (cached => unit in state.units.all) {
				var fn = unit.typed;
				if (fn != null && ModuleFunctionEdges.shared(fn) && readSpecializations.has(cached)
					&& !(typedByName.exists(cached) && build.ownerOf(cached) != name)) {
					valid.set(cached, true);
					if (recordOwner != null)
						recordOwner(cached, name);
					else if (owners.get(cached) != name)
						build.recordExtraOwner(cached, name);
					kept.push(cached);
				}
			}
		var lambdaNames = generatedByModule.get(name);
		if (lambdaNames != null) {
			for (lambdaName in lambdaNames.keys())
				// Syntax names do not include capture hashes. If the owner was retyped, only the closures actually
				// produced by that typing can survive; a formerly capture-free closure may now have another name.
				if ((!LambdaName.is(lambdaName)
					|| !typedByName.exists(LambdaName.outermost(lambdaName))
					|| typedByName.exists(lambdaName))
					&& (!state.packageCode || originReached(state, lambdaName, readSpecializations)))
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
			// earlier typing (an edit moved them, so they are named by another offset) and must not outlive it. A specialization
			// names its generic function as its origin and is no part of it: typing that function, as a call from code typed
			// again does, supersedes none of its specializations.
			var specialization = fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization;
			var retyped = typedByName.exists(cached),
				supersededByRetyping = !retyped && !specialization && origin != null && typedByName.exists(origin);
			// A function typed again this build may now be another module's. Keep only the fresh owner's copy,
			// otherwise assembling cached bodies can resurrect the previous owner's stale IR.
			var supersededOwner = retyped && build.ownerOf(cached) != name;
			// Even when the generic origin is unchanged, a specialization can depend on a changed type's
			// representation. Its cached body and optional-value helpers are no longer valid in that case. A specialization is a
			// unit of its own, invalidated by what it read, whatever retyped its generic function. A generic function's specialization
			// also needs a caller that stays.
			if (origin != null && !ModuleFunctionEdges.shared(fn) && originDeclared(build, origin, owners)
				&& (specialization || !invalidated.exists(origin))
				&& (!specialization || fn.physicalOwner != null || readSpecializations.has(cached))
				&& (!state.packageCode || specialization || readSpecializations.has(cached)
				|| originReached(state, origin, readSpecializations))
				&& !supersededOwner
				&& !invalidated.exists(cached) && !supersededByRetyping) {
				valid.set(cached, true);
				if (recordOwner != null)
					recordOwner(cached, name);
				else if (owners.get(cached) != name)
					build.recordExtraOwner(cached, name);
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
						if (recordOwner != null)
							recordOwner(nested, name);
						else if (owners.get(nested) != name)
							build.recordExtraOwner(nested, name);
						kept.push(nested);
						pending.push(nested);
					}
			}
		}
		// A function whose IR an analysis left to make stays as the module's typed ones do: all of an assembled module of the
		// program's own code, else while the program reaches it (a module that joined only for the helpers it holds).
		if (build.lowerToIr)
			for (pending in state.units.pendingNames())
				if ((!state.packageCode && readSpecializations.builtSet.exists(name))
					|| originReached(state, pending, readSpecializations))
					valid.set(pending, true);
		// Kept by the assembly's owners, as the module's other functions are: a module that joins the program only for the helpers
		// it holds (`ProgramUnits`) was not assembled, and keeps none of its constructors.
		var canonical = build.context.state.canonicalOf(name);
		if (canonical != null)
			for (constructor in canonical.constructors)
				if (owners.get(constructor) == name && (!state.packageCode || readSpecializations.has(constructor)))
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
		// A member its specialization does not have, which code no longer reaches, goes whichever rule above kept it.
		var demands = build.memberDemands,
			gone = demands == null ? [] : [for (cached in valid.keys()) if (!demands.stays(cached)) cached];
		for (cached in gone)
			valid.remove(cached);
		return {
			removed: [for (cached => unit in state.units.all) if (unit.typed != null && !valid.exists(cached)) cached],
			kept: gone.length == 0 ? kept : [for (cached in kept) if (valid.exists(cached)) cached]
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

	static inline function checkCancelled(token:Null<CancellationToken>):Void
		if (token != null)
			token.check();
}
