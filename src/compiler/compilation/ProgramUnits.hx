package compiler.compilation;

import compiler.core.InternalError;
import compiler.modules.ModuleState;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.types.TypedAst.FunctionOriginKind;
import compiler.types.TypedAst.TypedFunction;

/**
 * The program's units as a build's prune found them (`ProgramUnits.of`), with what the next build checks to extend them instead of
 * marking afresh. A value of the state the build made, replaced by each build that prunes, so a build that is not taken leaves the
 * one before it; never written once made. It holds the units that are `Unit` facts, as a set of their ids: a unit without one (a
 * lambda) is part of its function's, and only its marking needs it.
 */
@:nullSafety(Strict)
class ProgramUnitsMark {
	final facts:compiler.semantic.DeclarationFacts;
	final words:Array<Int>;

	/** The build's modules before modules holding its shared helpers joined it, sorted, and those that joined. */
	public final built:Array<String>;

	public final builtSet:Map<String, Bool>;
	public final joined:Array<String>;
	public final specializedOwners:Array<String>;
	public final specializedOwnerSet:Map<String, Bool>;

	/** What the program's set-up asked for (`DeclarationReads.programUnits`). */
	public final setUp:Array<String>;

	public function new(facts:compiler.semantic.DeclarationFacts, words:Array<Int>, built:Array<String>,
			builtSet:Map<String, Bool>, joined:Array<String>, specializedOwners:Array<String>,
			specializedOwnerSet:Map<String, Bool>, setUp:Array<String>) {
		this.facts = facts;
		this.words = words;
		this.built = built;
		this.builtSet = builtSet;
		this.joined = joined;
		this.specializedOwners = specializedOwners;
		this.specializedOwnerSet = specializedOwnerSet;
		this.setUp = setUp;
	}

	/** Whether `names` holds the exact same module list as `built` (valid when `joined.length == 0`). */
	public function sameBuilt(names:Array<String>):Bool {
		if (joined.length != 0 || built.length != names.length)
			return false;
		for (index in 0...names.length)
			if (built[index] != names[index])
				return false;
		return true;
	}

	/** Whether unit `name` is the program's. */
	public function has(name:String):Bool {
		var id = facts.existing(FactAspect.Unit, name);
		return id >= 0 && hasId(id);
	}

	public inline function hasId(id:Int):Bool {
		var word = id >> 5;
		return word < words.length && words[word] & (1 << (id & 31)) != 0;
	}

	/** The ids of the units both marks do not hold alike. */
	public function differences(other:ProgramUnitsMark):Array<Int> {
		var result:Array<Int> = [], length = words.length > other.words.length ? words.length : other.words.length;
		for (word in 0...length) {
			var mine = word < words.length ? words[word] : 0,
				theirs = word < other.words.length ? other.words[word] : 0;
			if (mine != theirs)
				for (bit in 0...32)
					if ((mine ^ theirs) & (1 << bit) != 0)
						result.push(word * 32 + bit);
		}
		return result;
	}

	/** The words of a set of `ids`, over `base`'s when given: `base`'s own when `ids` adds none, as a mark's are never written. */
	public static function wordsOf(base:Null<ProgramUnitsMark>, ids:Array<Int>):Array<Int> {
		if (base != null && ids.length == 0)
			return base.words;
		var words = base == null ? [] : base.words.copy();
		for (id in ids) {
			var word = id >> 5;
			while (words.length <= word)
				words.push(0);
			words[word] = words[word] | (1 << (id & 31));
		}
		return words;
	}
}

/** What a build gives the mark. */
typedef ProgramUnitsBuild = {
	final session:SessionState;
	final sessionScope:Null<SessionScope>;

	/** The build's modules, sorted: a module outside them holding a shared helper of the program joins them. */
	final names:Array<String>;

	final owners:Map<String, String>;
	final invalidated:Map<String, Bool>;
	final typedByName:Map<String, TypedFunction>;
	final currentSpecializedOwners:Map<String, Bool>;
	final setUp:Null<Map<String, Bool>>;

	/** Whether the build's edit can have stopped the program reaching a library body (`SemanticAssemblyResult.wholeReach`). */
	final reachMayDrop:Bool;

	final checkReuse:Bool;
}

/**
 * The program's units, which the prune keeps (docs/design/PROGRAM_UNITS.md): those its roots reach along the edges units record.
 *
 * The roots are the units the build typed; the units of the build's modules that are no generated function (a function the program
 * declares, a field's initializer, a struct's constructor); the specialized owners the program has and their members; and what the
 * program's set-up asks for. A unit of the program makes part of it what its record read of `Unit` facts (the specializations and
 * helpers its typing asked for, which include every shared helper its code calls), what was made for it (its lambdas, its dispatch
 * entry; a shared helper is made for its subject, `HelperRequests.subjectOrigin`, so only its uses keep it), and the specialized owner it is a member of. A unit invalidated and not typed again is
 * stale and not the program's, nor is what a unit typed again made in an earlier typing and did not make again.
 *
 * Adding units and edges cannot take a unit out, so a build that can lose none extends the last build's mark from what it typed and
 * recorded; one that can (`lost`) marks afresh. `--check-reuse` marks afresh in every build and compares.
 */
@:nullSafety(Strict)
class ProgramUnits {
	final build:ProgramUnitsBuild;
	final modules:Map<String, ModuleState>;
	final facts:compiler.semantic.DeclarationFacts;
	final baseBuiltSet:Map<String, Bool>;
	final inBuildExtra:Map<String, Bool> = [];

	inline function hasModule(name:String):Bool
		return baseBuiltSet.exists(name) || inBuildExtra.exists(name);

	/** The last build's mark this one extends, or null when it marks afresh. */
	final last:Null<ProgramUnitsMark>;

	/** The units this marking reached besides the last mark's, by name, and the ids of those that are `Unit` facts. */
	final visited:Map<String, Bool> = [];

	final added:Array<Int> = [];
	final queue:Array<String> = [];
	final joined:Array<String>;

	/** The module holding a unit reached through what was made for another, which may have no record of its own (a lambda). */
	final holderHints:Map<String, ModuleState> = [];

	/** What was made for each function of a module, by origin: a specialization is not, as it stays only while asked for. */
	final madeIn:Map<String, Map<String, Array<String>>> = [];

	function new(build:ProgramUnitsBuild, last:Null<ProgramUnitsMark>, builtMap:Map<String, Bool>) {
		this.build = build;
		modules = build.session.modules;
		facts = build.session.declarationFacts;
		baseBuiltSet = builtMap;
		this.last = last;
		joined = last == null ? [] : last.joined.copy();
		for (module in joined)
			if (!baseBuiltSet.exists(module))
				inBuildExtra.set(module, true);
	}

	/** The program's units; joins `build.names` the modules holding its shared helpers, and keeps the mark with the session. */
	public static function of(build:ProgramUnitsBuild):ProgramUnitsMark {
		var scope = build.sessionScope, last = scope == null ? null : scope.programUnits;
		var builtMap:Map<String, Bool> = last != null && last.sameBuilt(build.names)
			? last.builtSet : [for (name in build.names) name => true];
		var kept = last == null ? null : lost(build, last, builtMap) ? null : extended(build, last, builtMap);
		var mark = kept;
		if (mark == null || build.checkReuse) {
			var fresh = afresh(build, builtMap);
			if (kept != null)
				compare(build, kept, fresh);
			mark = fresh;
		}
		if (mark.joined.length > 0) {
			for (module in mark.joined)
				if (build.names.indexOf(module) < 0)
					build.names.push(module);
			build.names.sort(Reflect.compare);
		}
		if (scope != null)
			scope.programUnits = mark;
		return mark;
	}

	static function afresh(build:ProgramUnitsBuild, builtMap:Map<String, Bool>):ProgramUnitsMark {
		var marker = new ProgramUnits(build, null, builtMap);
		marker.markRoots();
		var facts = marker.facts, modules = marker.modules;
		for (id in 0...facts.resultLimit) {
			var record = facts.unitRecord(id);
			if (record != null && marker.hasModule(record.module))
				marker.markIfRoot(facts.name(id), modules.get(record.module));
		}
		marker.run();
		return marker.made();
	}

	/**
	 * The last mark with what this build adds, once `lost` found the build cannot have taken a unit out of it. The new roots are
	 * what the build typed and recorded, and the specialized owners and set-up units the last build did not have.
	 */
	static function extended(build:ProgramUnitsBuild, last:ProgramUnitsMark,
			builtMap:Map<String, Bool>):ProgramUnitsMark {
		var marker = new ProgramUnits(build, last, builtMap);
		marker.markRoots();
		var facts = marker.facts;
		// A record written in this build that gained a `Unit` read is followed though the last mark has its unit.
		facts.forEachOpenWrite((id, before) -> {
			var record = facts.unitRecord(id);
			if (record == null || !marker.hasModule(record.module))
				return;
			if (!last.hasId(id))
				marker.markIfRoot(facts.name(id), marker.modules.get(record.module));
			else if (gainedUnitRead(facts, cast before, record))
				marker.live(facts.name(id), marker.modules.get(record.module), true);
		});
		var owners = build.currentSpecializedOwners, hasNewOwner = false;
		for (owner in owners.keys())
			if (!last.specializedOwnerSet.exists(owner)) {
				hasNewOwner = true;
				break;
			}
		if (hasNewOwner)
			for (module in build.names) {
				var state = marker.modules.get(module);
				if (state != null)
					for (name => unit in state.units.all) {
						var fn = unit.typed;
						if (fn == null)
							continue;
						if (fn.physicalOwner != null && owners.exists(fn.physicalOwner))
							marker.live(name, state);
					}
			}
		marker.run();
		return marker.made();
	}

	/**
	 * Whether the build can have taken out a unit of the last mark: the program reaches less, a module left the build, a specialized
	 * owner is gone, a set-up unit that is no root by itself is no longer asked for, a unit of the mark is stale or lost its record, a record lost a `Unit` read, or a function
	 * typed again no longer made something of the mark it made before. A unit without a fact counts when something was made for it.
	 */
	static function lost(build:ProgramUnitsBuild, last:ProgramUnitsMark, built:Map<String, Bool>):Bool {
		if (build.reachMayDrop)
			return true;
		if (built != last.builtSet)
			for (module in last.built)
				if (!built.exists(module))
					return true;
		for (owner in last.specializedOwners)
			if (!build.currentSpecializedOwners.exists(owner))
				return true;
		var facts = build.session.declarationFacts,
			modules = build.session.modules,
			typedByName = build.typedByName;
		// The set-up asks for what it computes again: a build that keeps a field's inferred type asks for its initializer no more,
		// which is a root all the same.
		var setUp = build.setUp;
		for (name in last.setUp)
			if (setUp == null || !setUp.exists(name)) {
				var record = facts.unitRecord(facts.existing(FactAspect.Unit, name));
				if (record == null || !built.exists(record.module) && last.joined.indexOf(record.module) < 0
					|| !root(build, name, modules.get(record.module)))
					return true;
			}
		function counts(name:String, state:Null<ModuleState>):Bool {
			var id = facts.existing(FactAspect.Unit, name);
			if (id >= 0)
				return last.hasId(id);
			if (state == null)
				return true;
			for (_ => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null)
					continue;
				if (fn.origin == name)
					return true;
			}
			return false;
		}
		function holder(name:String):Null<ModuleState> {
			var module = build.owners.get(name);
			return module == null ? null : modules.get(module);
		}
		for (name in build.invalidated.keys())
			if (!typedByName.exists(name) && counts(name, holder(name)))
				return true;
		var lostRead = false;
		facts.forEachOpenWrite((id, before) -> {
			var was:Null<compiler.semantic.DeclarationFacts.UnitReads> = cast before;
			if (lostRead || was == null || !last.hasId(id))
				return;
			var now = facts.unitRecord(id);
			if (now == null) {
				lostRead = true;
				return;
			}
			var reads:Map<Int, Bool> = [for (fact in now.reads) fact => true];
			for (fact in was.reads)
				if (!reads.exists(fact) && facts.aspect(fact) == FactAspect.Unit) {
					lostRead = true;
					return;
				}
		});
		if (lostRead)
			return true;
		var read:Map<String, Bool> = [];
		for (name in typedByName.keys()) {
			var state = holder(name);
			if (state == null || read.exists(state.name))
				continue;
			read.set(state.name, true);
			for (child => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null)
					continue;
				var origin = fn.origin;
				if (origin != null && typedByName.exists(origin) && !typedByName.exists(child)
					&& fn.originKind != FunctionOriginKind.Specialization && counts(child, state))
					return true;
			}
		}
		return false;
	}

	/** Whether record `now` reads a `Unit` fact record `was` did not; any, when there was none. */
	static function gainedUnitRead(facts:compiler.semantic.DeclarationFacts,
			was:Null<compiler.semantic.DeclarationFacts.UnitReads>,
			now:compiler.semantic.DeclarationFacts.UnitReads):Bool {
		if (was == null)
			return true;
		var before = was.reads, after = now.reads;
		if (before == after)
			return false;
		if (before.length == after.length) {
			var same = true;
			for (index in 0...after.length)
				if (before[index] != after[index]) {
					same = false;
					break;
				}
			if (same)
				return false;
		}
		var known:Map<Int, Bool> = [for (fact in before) fact => true];
		for (fact in after)
			if (!known.exists(fact) && facts.aspect(fact) == FactAspect.Unit)
				return true;
		return false;
	}

	/** `--check-reuse`: the extended mark is the one marking afresh finds. */
	static function compare(build:ProgramUnitsBuild, kept:ProgramUnitsMark, fresh:ProgramUnitsMark):Void {
		var differences = kept.differences(fresh);
		if (differences.length == 0)
			return;
		var facts = build.session.declarationFacts, id = differences[0], name = facts.name(id);
		throw new InternalError('--check-reuse: the program\'s units, extended from the last build\'s, '
			+ (kept.hasId(id)
			? 'hold "$name", which marking afresh does not find' : 'leave out "$name", which marking afresh finds')
			+ (differences.length > 1 ? ' (and ${differences.length - 1} more)' : ''));
	}

	static function sameOwnerSet(left:Map<String, Bool>, right:Map<String, Bool>):Bool {
		var count = 0;
		for (k in left.keys()) {
			if (!right.exists(k))
				return false;
			count++;
		}
		for (_ in right.keys())
			count--;
		return count == 0;
	}

	static function sameSetUp(left:Array<String>, right:Null<Map<String, Bool>>):Bool {
		if (right == null)
			return left.length == 0;
		var count = 0;
		for (_ in right.keys())
			count++;
		if (count != left.length)
			return false;
		for (k in left)
			if (!right.exists(k))
				return false;
		return true;
	}

	function made():ProgramUnitsMark {
		var prev = last;
		if (prev != null && added.length == 0 && joined.length == prev.joined.length && baseBuiltSet == prev.builtSet
			&& sameOwnerSet(prev.specializedOwnerSet, build.currentSpecializedOwners)
			&& sameSetUp(prev.setUp, build.setUp))
			return prev;
		joined.sort(Reflect.compare);
		var setUp = build.setUp;
		var nextBuilt = joined.length == 0
			? build.names.copy() : [for (name in build.names) if (joined.indexOf(name) < 0) name];
		var nextBuiltSet = joined.length == 0 ? baseBuiltSet : [for (name in nextBuilt) name => true];
		var ownerList = [for (owner in build.currentSpecializedOwners.keys()) owner];
		var ownerSet = [for (owner in ownerList) owner => true];
		return new ProgramUnitsMark(facts, ProgramUnitsMark.wordsOf(last, added), nextBuilt, nextBuiltSet, joined,
			ownerList, ownerSet, setUp == null ? [] : [for (name in setUp.keys()) name]);
	}
	/**
	 * The roots every build has: what it typed, what the set-up asks for, and the specialized owners the program has. A unit typed
	 * again whose record changed is a write of the build, which `extended` follows again.
	 */
	function markRoots():Void {
		for (name in build.typedByName.keys())
			live(name, null);
		var setUp = build.setUp;
		if (setUp != null)
			for (name in setUp.keys())
				live(name, null);
		for (owner in build.currentSpecializedOwners.keys())
			live(owner, null);
	}

	/** Marks unit `name`, whose record `state` holds, when it is a root (`root`). */
	function markIfRoot(name:String, state:Null<ModuleState>):Void
		if (root(build, name, state))
			live(name, state);

	/**
	 * Whether unit `name`, whose record `state` holds in a module of the build, is a root whatever asks for it: a field's
	 * initializer, a current specialized owner, a function the module holds that is no generated one, or a member of a current
	 * owner. A function the module does not hold is not the program's (a body typed only for its errors, or not reached), though
	 * its record stays.
	 */
	static function root(build:ProgramUnitsBuild, name:String, state:Null<ModuleState>):Bool {
		var fn = state == null ? null : state.units.typed(name);
		if (fn == null)
			return compiler.semantic.GeneratedNames.isOwnerSpecialization(name) ? build.currentSpecializedOwners
				.exists(name) : compiler.semantic.InitializerUnit.ownerClass(name) != null;
		return fn.origin == null && !ModuleFunctionEdges.shared(fn) && build.owners.exists(name)
			|| fn.physicalOwner != null && build.currentSpecializedOwners.exists(fn.physicalOwner);
	}

	/**
	 * Marks unit `name`, held by `holder` when known, and follows its edges, unless this marking has it or it is stale. A unit the last
	 * mark has is followed only `again`, when its record may have changed.
	 */
	function live(name:String, holder:Null<ModuleState>, again = false):Void {
		if (visited.exists(name))
			return;
		var id = facts.existing(FactAspect.Unit, name);
		if (build.invalidated.exists(name) && !build.typedByName.exists(name)) {
			var record = facts.unitRecord(id);
			if (record == null || record.revision != facts.revision)
				return;
		}
		if (!again && id >= 0 && last != null && last.hasId(id))
			return;
		visited.set(name, true);
		if (id >= 0 && (last == null || !last.hasId(id)))
			added.push(id);
		if (holder != null)
			holderHints.set(name, holder);
		queue.push(name);
	}

	function run():Void
		while (queue.length > 0) {
			var name = queue.pop() ?? "";
			var record = facts.unitRecord(facts.existing(FactAspect.Unit, name));
			if (record != null)
				for (fact in record.reads)
					if (facts.aspect(fact) == FactAspect.Unit)
						live(facts.name(fact), null);
			var holder = holderOf(name, record);
			if (holder == null)
				continue;
			var fn = holder.units.typed(name);
			if (fn == null)
				continue;
			if (!hasModule(holder.name) && ModuleFunctionEdges.shared(fn)) {
				inBuildExtra.set(holder.name, true);
				joined.push(holder.name);
			}
			var made = madeFor(holder).get(name), typedAgain = build.typedByName.exists(name);
			if (made != null)
				for (child in made)
					if (!typedAgain || build.typedByName.exists(child))
						live(child, holder);
			var physicalOwner = fn.physicalOwner;
			if (physicalOwner != null)
				live(physicalOwner, null);
		}

	/** The module holding function `name`: its record's, its owner's, or the one it was reached in. */
	function holderOf(name:String, record:Null<compiler.semantic.DeclarationFacts.UnitReads>):Null<ModuleState> {
		if (record != null) {
			var state = modules.get(record.module);
			if (state != null && state.units.hasTyped(name))
				return state;
		}
		var owner = build.owners.get(name), state = owner == null ? null : modules.get(owner);
		if (state != null && state.units.hasTyped(name))
			return state;
		return holderHints.get(name);
	}

	function madeFor(state:ModuleState):Map<String, Array<String>> {
		var index = madeIn.get(state.name);
		if (index == null) {
			var result:Map<String, Array<String>> = [];
			for (name => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null)
					continue;
				var origin = fn.origin;
				if (origin != null && fn.originKind != FunctionOriginKind.Specialization) {
					var made = result.get(origin);
					if (made == null) {
						made = [];
						result.set(origin, made);
					}
					made.push(name);
				}
			}
			madeIn.set(state.name, result);
			index = result;
		}
		return index;
	}
}
