package compiler.compilation;

import compiler.semantic.UnitKind;
import compiler.core.InternalError;
import compiler.modules.ModuleState;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.EdgeGivers;
import compiler.types.TypedAst.FunctionOriginKind;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.typing.SpecializationMembers;

/**
 * The program's units as a build's prune found them (`ProgramUnits.of`), with what the next build checks to extend them instead of
 * marking afresh. A value of the state the build made, replaced by each build that prunes, so a build that is not taken leaves the
 * one before it; never written once made. It holds the units that are `Unit` facts, as a set of their ids: a unit without one (a
 * lambda) is part of its function's, and only its marking needs it.
 */
typedef MemberNoteSummary = {
	final counts:compiler.core.Symbol.SymbolMap<Int>;
	final lambdasByOuter:Map<String, Array<String>>;
	final waitingUnits:Array<String>;
}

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

	/**
	 * What each unit of the program reaches of the members of owner specializations, sorted (`SpecializationMembers.notesOfFunction`),
	 * and an empty list for each member that waits for code to reach it: the next build's typer starts from them, and the prune
	 * finds from them which members the program asks for (`MemberDemands.dropUnasked`).
	 */
	public final unitNotes:Map<String, Array<String>>;

	/**
	 * What gave each edge first in the marking afresh this mark comes from, and in the extensions since that added units; null when
	 * one added a unit that only its own build has a reason for (`ProgramUnits.extended`).
	 */
	public final givers:Null<EdgeGivers>;

	/** Lazily cached subset of `unitNotes` keys that are members of owner specializations (typically ~100 vs 27k). */
	var cachedWaitingUnits:Null<Array<String>> = null;

	/** Lazily cached ref-counted notes across non-owner-member `unitNotes`, for O(selected) `seedMemberNotes`. */
	var cachedNoteSummary:Null<MemberNoteSummary> = null;

	/** Demanded specialized `TypedClass` instances already verified clean by `dropUnasked` against this mark. */
	public var dropUnaskedVerified:Null<Array<compiler.types.TypedAst.TypedClass>> = null;

	/** The units in `unitNotes` that are members of owner specializations (`GeneratedNames.inOwnerSpecialization`). */
	public function waitingUnitNames():Array<String> {
		var known = cachedWaitingUnits;
		if (known != null)
			return known;
		var list:Array<String> = [];
		for (name in unitNotes.keys())
			if (compiler.semantic.GeneratedNames.inOwnerSpecialization(name))
				list.push(name);
		cachedWaitingUnits = list;
		return list;
	}

	/** Ref-counted interned notes across all non-owner-member entries of `unitNotes`, plus lambda-to-outer index. */
	public function memberNoteSummary():MemberNoteSummary {
		var known = cachedNoteSummary;
		if (known != null)
			return known;
		var counts = new compiler.core.Symbol.SymbolMap<Int>();
		var lambdasByOuter:Map<String, Array<String>> = [];
		for (unit => notes in unitNotes) {
			if (notes.length == 0)
				continue;
			if (unit.contains(">.") && compiler.semantic.GeneratedNames.inOwnerSpecialization(unit))
				continue;
			for (note in notes) {
				var sym = compiler.core.Symbol.SymbolTable.intern(note);
				counts.set(sym, (counts.get(sym) ?? 0) + 1);
			}
			if (compiler.semantic.LambdaName.is(unit)) {
				var outer = compiler.semantic.LambdaName.outermost(unit);
				var list = lambdasByOuter.get(outer);
				if (list == null) {
					list = [];
					lambdasByOuter.set(outer, list);
				}
				list.push(unit);
			}
		}
		var summary:MemberNoteSummary = {
			counts: counts,
			lambdasByOuter: lambdasByOuter,
			waitingUnits: waitingUnitNames()
		};
		cachedNoteSummary = summary;
		return summary;
	}

	public function new(facts:compiler.semantic.DeclarationFacts, words:Array<Int>, built:Array<String>,
			builtSet:Map<String, Bool>, joined:Array<String>, specializedOwners:Array<String>,
			specializedOwnerSet:Map<String, Bool>, setUp:Array<String>, unitNotes:Map<String, Array<String>>,
			givers:Null<EdgeGivers>) {
		this.facts = facts;
		this.words = words;
		this.built = built;
		this.builtSet = builtSet;
		this.joined = joined;
		this.specializedOwners = specializedOwners;
		this.specializedOwnerSet = specializedOwnerSet;
		this.setUp = setUp;
		this.unitNotes = unitNotes;
		this.givers = givers;
	}

	/** This mark, holding `givers` as what gave each of its edges first. */
	public function recordedBy(givers:Null<EdgeGivers>):ProgramUnitsMark
		return givers == this.givers ? this : new ProgramUnitsMark(facts, words, built, builtSet, joined,
			specializedOwners,
			specializedOwnerSet, setUp, unitNotes, givers);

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

	/** The words of a set of `ids` (minus optional `removed`), over `base`'s when given: `base`'s own when neither changes it. */
	public static function wordsOf(base:Null<ProgramUnitsMark>, ids:Array<Int>,
			?removed:Array<Int>):Array<Int> {
		var hasRemoved = removed != null && removed.length > 0;
		if (base != null && ids.length == 0 && !hasRemoved)
			return base.words;
		var words = base == null ? [] : base.words.copy();
		if (removed != null)
			for (id in removed) {
				var word = id >> 5;
				if (word < words.length)
					words[word] = words[word] & ~(1 << (id & 31));
			}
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
	final typedByName:std.collections.HashMap<String, TypedFunction>;
	final currentSpecializedOwners:Map<String, Bool>;
	final setUp:Null<Map<String, Bool>>;

	/**
	 * What the demand walk reached when the build's edit can have stopped the program reaching a library body
	 * (`SemanticAssemblyResult.wholeReach`); null otherwise.
	 */
	final wholeReach:Null<Map<String, Bool>>;

	/**
	 * When `wholeReach` is null: what the program reaches as a whole walk finds it, when the session's record of the demand walk tells
	 * it (`SemanticAssemblyResult.knownReach`), which a marking afresh reads as it does `wholeReach`.
	 */
	final knownReach:Null<Map<String, Bool>>;

	/** Whether a changed body names less though the demand walk was kept (`SemanticAssemblyResult.namedLess`). */
	final namedLess:Bool;

	/** The modules a declaration changed in though the demand walk was kept (`SemanticAssemblyResult.declarationsFollowedAgain`). */
	final declarationsFollowedAgain:Array<String>;

	/**
	 * With `--check-reuse`, when `wholeReach` is null: what a whole-program demand walk reaches
	 * (`SemanticAssemblyResult.checkedReach`), against which marking afresh checks that no kept body stopped being reached.
	 */
	final checkedReach:Null<Map<String, Bool>>;

	/** Declared classes of the program (for `create` walking methods and base classes). */
	final classes:Array<compiler.syntax.Ast.AstClass>;

	/** Typed classes of the program (for static and instance field initializers). */
	final typedClasses:Array<compiler.types.TypedAst.TypedClass>;

	/** The members of the current owners that are the program's only while their specializations have them. */
	final memberDemands:MemberDemands;

	final checkReuse:Bool;

	final delta:CompilationDelta;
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
 * recorded; one that can (`lost`) marks afresh. A marking afresh notes what gave each edge first (`EdgeGivers`, an edge being a unit
 * or a created class), and while the mark holds that record, a unit followed again that still gives each edge it gave first takes
 * nothing out, whatever else it stopped giving (docs/design/REACHABILITY_REUSE.md). A created class's declaration gives edges too
 * (`declare`), so a class of a module whose declarations changed is followed again the same way. `--check-reuse` marks afresh in every build and
 * compares.
 */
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

	/** What the demand walk reached when marking afresh with library-body reachability; null otherwise. */
	final reach:Null<Map<String, Bool>>;

	/** The units this marking reached besides the last mark's, by name, and the ids of those that are `Unit` facts. */
	final visited:Map<String, Bool> = [];

	final added:Array<Int> = [];
	final removedIds:Array<Int>;
	final removedSet:Null<Map<String, Bool>>;
	final queue:Array<String> = [];
	final joined:Array<String>;

	/** The module holding a unit reached through what was made for another, which may have no record of its own (a lambda). */
	final holderHints:Map<String, ModuleState> = [];

	/** What was made for each function of a module, by origin: a specialization is not, as it stays only while asked for. */
	final madeIn:Map<String, Map<String, Array<String>>> = [];

	/** `last`'s `unitNotes` with what this marking found, copied before its first change. */
	var unitNotes:Map<String, Array<String>>;

	var unitNotesOwned:Bool;
	var unitNotesChanged = false;

	/** What the unit being followed reaches of members, when it can ask for them, and whether its reads by name count. */
	var noting:Null<Map<String, Bool>> = null;

	var notesMembers = false;
	var readsForCallers = false;

	var classesByName:Null<Map<String, compiler.syntax.Ast.AstClass>> = null;

	/** How many classes `classOf` looks for one by one before it maps them all. */
	static inline final CLASS_SCANS = 8;

	var classScans = 0;
	var typedClassScans = 0;
	var typedClassesByName:Null<Map<String, compiler.types.TypedAst.TypedClass>> = null;
	final created:Map<String, Bool> = [];

	/**
	 * What gave each edge first, which a marking afresh notes, and an extension of a mark that holds it, of the edges it adds; null
	 * for one that does not.
	 */
	final recording:Null<EdgeGivers>;

	/** The unit whose edges are being followed, or the created class (`DECLARED`); `""` for a root. */
	var giving = "";

	/**
	 * How many units of the mark this marking visited (`live`), so that it tells whether the roots of a build alone found more: a unit
	 * without a fact (a lambda) is part of its function's.
	 */
	var visits = 0;

	/** While an extension follows a unit that gave an edge first in `last.givers`, the units and classes it gives now. */
	var givesUnits:Null<Map<String, Bool>> = null;

	var givesClasses:Null<Map<String, Bool>> = null;

	/** Whether each unit an extension followed again still gives the edges it gave first. */
	var keptFirsts = true;

	/** The contexts of the edges `EdgeGivers` records: a unit marked, and a class created. */
	static inline final UNITS = "";

	static inline final CLASSES = "class";

	/** Before a created class's name in the giver its declaration is: no unit's name holds a space. */
	static inline final DECLARED = "class ";

	function new(build:ProgramUnitsBuild, last:Null<ProgramUnitsMark>, builtMap:Map<String, Bool>,
			reach:Null<Map<String, Bool>>, records:Bool, ?removedIds:Array<Int>,
			?removedSet:Map<String, Bool>) {
		this.build = build;
		this.removedIds = removedIds ?? [];
		this.removedSet = removedSet;
		recording = records ? new EdgeGivers(visited, last == null ? null : last.givers, removedSet) : null;
		modules = build.session.modules;
		facts = build.session.declarationFacts;
		baseBuiltSet = builtMap;
		this.last = last;
		this.reach = reach;
		joined = last == null ? [] : last.joined.copy();
		unitNotes = last == null ? [] : last.unitNotes;
		unitNotesOwned = last == null;
		for (module in joined)
			if (!baseBuiltSet.exists(module))
				inBuildExtra.set(module, true);
	}

	/** The program's units; joins `build.names` the modules holding its shared helpers, and keeps the mark with the session. */
	public static function of(build:ProgramUnitsBuild):ProgramUnitsMark {
		var scope = build.sessionScope, last = scope == null ? null : scope.programUnits;
		var builtMap:Map<String, Bool> = last != null && last.sameBuilt(build.names)
			? last.builtSet : [for (name in build.names) name => true];
		var removed = last == null ? null : lostOrRemoved(build, last, builtMap);
		var kept = last == null || removed == null ? null : extended(build, last, builtMap, removed.ids,
			removed.set);
		var mark = kept;
		build.delta.unitsUnchanged = kept != null && kept == last;
		if (mark == null || build.checkReuse) {
			// What the program reaches, walked whole or known, makes the library bodies typed code no longer reaches leave; a marking
			// with it notes what gave each edge first, for the next builds to extend, as a library body is then a root only while the
			// program reaches it.
			var reach = build.wholeReach ?? build.knownReach,
				checking = reach == null && build.checkReuse ? build.checkedReach : null,
				fresh = afresh(build, builtMap, reach ?? checking, scope != null && kept == null && reach != null);
			if (kept != null) {
				compare(build, kept, fresh, "extended from the last build's");
				fresh = fresh.recordedBy(kept.givers);
			} else if (checking != null) {
				var unchecked = afresh(build, builtMap, null, false);
				compare(build, unchecked, fresh, "marked as a build that keeps unreached library bodies marks them");
			}
			mark = fresh;
		}
		if (mark.joined.length > 0) {
			for (module in mark.joined)
				if (build.names.indexOf(module) < 0)
					build.names.push(module);
			std.Comparison.sort(build.names);
		}
		if (scope != null)
			scope.programUnits = mark;
		return mark;
	}

	/**
	 * The program's units marked afresh, with `records` noting what gave each edge first. The roots every build of these sources has
	 * are followed before the units this build typed, which are roots of this build alone: the record is kept only when they find
	 * nothing more, so that each unit it holds has a reason the next builds have too.
	 */
	static function afresh(build:ProgramUnitsBuild, builtMap:Map<String, Bool>, reach:Null<Map<String, Bool>>,
			records:Bool):ProgramUnitsMark {
		var marker = new ProgramUnits(build, null, builtMap, reach, records);
		marker.markLastingRoots();
		for (typedClass in build.typedClasses)
			for (field in typedClass.fields)
				if (field.isStatic && field.initializer != null)
					marker.live(UnitKind.initializer(typedClass.name, field.name), null);
		var facts = marker.facts, modules = marker.modules;
		for (id in 0...facts.resultLimit) {
			var record = facts.unitRecord(id);
			if (record != null && marker.hasModule(record.module))
				marker.markIfRoot(facts.name(id), modules.get(record.module));
		}
		marker.run();
		var visits = marker.visits;
		marker.markTyped();
		marker.run();
		return marker.made(marker.visits == visits);
	}

	/**
	 * The last mark with what this build adds, once `lost` found the build cannot have taken a unit out of it. The new roots are
	 * what the build typed and recorded, and the specialized owners and set-up units the last build did not have. As in a marking
	 * afresh, what only this build has as a root (`lastingRoot`) is followed last, and the record goes when that finds more.
	 */
	static function extended(build:ProgramUnitsBuild, last:ProgramUnitsMark,
			builtMap:Map<String, Bool>, removedIds:Array<Int>,
			removedSet:Null<Map<String, Bool>>):Null<ProgramUnitsMark> {
		var marker = new ProgramUnits(build, last, builtMap, null, last.givers != null, removedIds, removedSet);
		var facts = marker.facts, passing:Array<{name:String, state:Null<ModuleState>}> = [];
		function added(name:String, state:Null<ModuleState>):Void
			if (marker.lastingRoot(name, state))
				marker.live(name, state);
			else
				passing.push({name: name, state: state});
		for (name in build.typedByName.keys())
			if (last.has(name))
				marker.live(name, null, true);
			else
				added(name, marker.holderOf(name, null));
		marker.markLastingRoots();
		if (!marker.markReturned(last))
			return null;
		// A record written in this build that gained a `Unit` read (or an edited field initializer) is followed though
		// the last mark has its unit.
		facts.forEachOpenWrite((id, before) -> {
			var record = facts.unitRecord(id);
			if (record == null || !marker.hasModule(record.module))
				return;
			var name = facts.name(id);
			if (!last.hasId(id)) {
				var state = marker.modules.get(record.module);
				if (root(build, name, state, null, marker.typedClassOf))
					added(name, state);
				else
					marker.liveOfCreated(last, name, state);
			}
			// With what gave each edge first, a record that lost a read is followed again too, to check it gave none of them first.
			else if ((!sameReads(cast before, record)
				&& (last.givers != null || gainedUnitRead(facts, cast before, record)))
				|| UnitKind.initializedClass(name) != null)
				marker.live(name, marker.modules.get(record.module), true);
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
						if (fn.physicalOwner != null && owners.exists(fn.physicalOwner)
							&& build.memberDemands.stays(name, fn))
							marker.live(name, state);
					}
			}
		marker.declareAgain();
		marker.run();
		var visits = marker.visits;
		for (unit in passing)
			marker.live(unit.name, unit.state);
		marker.run();
		return marker.keptFirsts ? marker.made(marker.visits == visits) : null;
	}

	/**
	 * Whether unit `name`, which an extension adds, is a root of the next builds too, as `root` tells it: a library body is one only
	 * while the program reaches it, which an extension that does not know what it reaches cannot tell.
	 */
	function lastingRoot(name:String, state:Null<ModuleState>):Bool {
		var known = build.knownReach;
		return root(build, name, state, known, typedClassOf)
			&& (known != null || state == null || !state.packageCode
			|| switch UnitKind.of(name) {
				case Specialization, OwnerSpecialization, OwnerMember, Initializer: true;
				case Function, Constructor, InlineConstant, Declaration, SharedHelper, Made: false;
			});
	}

	/**
	 * Checks whether the build can extend/prune the last mark or must mark afresh (`null`). When only non-giver declared
	 * functions, constructors, field initializers, or owner members were removed (none of which gave any edge first in
	 * `last.givers`, held member demand notes, or left surviving children), returns those units to prune incrementally.
	 */
	static function lostOrRemoved(build:ProgramUnitsBuild, last:ProgramUnitsMark,
			built:Map<String, Bool>):Null<{
				ids:Array<Int>,
				set:Null<Map<String, Bool>>
			}> {
		var declarationsChanged = build.declarationsFollowedAgain.length > 0;
		if (build.wholeReach != null || ((declarationsChanged || build.namedLess) && last.givers == null))
			return null;
		if (built != last.builtSet)
			for (module in last.built)
				if (!built.exists(module))
					return null;
		for (owner in last.specializedOwners)
			if (!build.currentSpecializedOwners.exists(owner))
				return null;
		var facts = build.session.declarationFacts,
			modules = build.session.modules,
			typedByName = build.typedByName,
			heldGivers = last.givers,
			removedIds:Array<Int> = [],
			removedSet:Null<Map<String, Bool>> = null;
		function tryRemove(id:Int, name:String):Bool {
			var givers = heldGivers;
			if (givers == null || id < 0 || !last.hasId(id))
				return false;
			var existingRemoved = removedSet;
			if (existingRemoved != null && existingRemoved.exists(name))
				return true;
			if (!givers.followed(name) || givers.gaveFirst(name))
				return false;
			if (typedByName.exists(name) || (build.setUp != null && build.setUp.exists(name)))
				return false;
			var notes = last.unitNotes.get(name);
			if (notes != null && notes.length > 0)
				return false;
			var removable = switch UnitKind.of(name) {
				case Function, Constructor, Initializer, OwnerMember: true;
				case InlineConstant, Declaration, Specialization, OwnerSpecialization, SharedHelper, Made: false;
			};
			if (!removable)
				return false;
			if (existingRemoved == null) {
				existingRemoved = [];
				removedSet = existingRemoved;
			}
			existingRemoved.set(name, true);
			removedIds.push(id);
			return true;
		}
		if (declarationsChanged && !collectLostRoots(build, last, tryRemove))
			return null;
		// The set-up asks for what it computes again: a build that keeps a field's inferred type asks for its initializer no more,
		// which is a root all the same.
		var setUp = build.setUp;
		for (name in last.setUp)
			if (setUp == null || !setUp.exists(name)) {
				var id = facts.existing(FactAspect.Unit, name),
					record = facts.unitRecord(id);
				if (record == null || (!built.exists(record.module) && last.joined.indexOf(record.module) < 0)
					|| !root(build, name, modules.get(record.module), null, null)) {
					if (!tryRemove(id, name))
						return null;
				}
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
			if (module == null) {
				var record = facts.unitRecord(facts.existing(FactAspect.Unit, name));
				if (record != null)
					module = record.module;
			}
			return module == null ? null : modules.get(module);
		}
		// What the build typed again: functions, and the units that hold no typed function, which have a record of this build. A generic
		// function that is typed for its errors alone is one of these: what calls it keeps it, as `live` tells it, so it is no removed
		// function.
		var retyped:Map<String, Null<ModuleState>> = [for (name in typedByName.keys()) name => holder(name)];
		for (name in build.invalidated.keys())
			if (!typedByName.exists(name)) {
				var record = switch UnitKind.of(name) {
					case Initializer, InlineConstant, OwnerSpecialization, Declaration: recordedAgain(facts, name);
					case Function, Constructor:
						var again = recordedAgain(facts, name);
						// An edit of its declaration can have made it generic, and a root of the last build is none now.
						if (again != null && last.hasId(facts.existing(FactAspect.Unit, name))
							&& build.declarationsFollowedAgain.contains(again.module))
							return null;
						again;
					case Specialization, OwnerMember, SharedHelper, Made: null;
				};
				if (record != null)
					retyped.set(name, modules.get(record.module));
				else if (counts(name, holder(name))) {
					var id = facts.existing(FactAspect.Unit, name);
					if (!tryRemove(id, name))
						return null;
				}
			}
		// A member its specialization no longer has leaves the program, and what it reached with it.
		for (name in last.waitingUnitNames())
			if (!build.memberDemands.stays(name)) {
				var id = facts.existing(FactAspect.Unit, name);
				if (!tryRemove(id, name))
					return null;
			}
		var lostRead = false;
		facts.forEachOpenWrite((id, before) -> {
			var was:Null<compiler.semantic.DeclarationFacts.UnitReads> = cast before;
			if (lostRead || was == null || !last.hasId(id))
				return;
			var now = facts.unitRecord(id);
			if (now == null) {
				if (!tryRemove(id, facts.name(id)))
					lostRead = true;
				return;
			}
			// What gave each edge first tells whether a read it lost took anything out (`extended`).
			if (last.givers != null)
				return;
			var reads:Map<Int, Bool> = [for (fact in now.reads) fact => true];
			for (fact in was.reads)
				if (!reads.exists(fact) && facts.aspect(fact) == FactAspect.Unit) {
					lostRead = true;
					return;
				}
		});
		if (lostRead)
			return null;
		// Verify no removed unit left behind non-specialization generated children (lambdas, dispatch entries) in its module.
		var finalRemoved = removedSet;
		if (finalRemoved != null) {
			var checkedMods:Map<String, Bool> = [];
			for (name in finalRemoved.keys()) {
				var state = holder(name);
				if (state == null || checkedMods.exists(state.name))
					continue;
				checkedMods.set(state.name, true);
				for (child => unit in state.units.all) {
					var fn = unit.typed;
					if (fn == null || fn.origin == null || fn.originKind == FunctionOriginKind.Specialization)
						continue;
					if (finalRemoved.exists(fn.origin) && !finalRemoved.exists(child) && counts(child, state))
						return null;
				}
			}
		}
		var read:Map<String, Bool> = [];
		for (state in retyped) {
			if (state == null || read.exists(state.name))
				continue;
			read.set(state.name, true);
			for (child => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null)
					continue;
				var origin = fn.origin;
				if (origin != null && retyped.exists(origin) && !typedByName.exists(child)
					&& fn.originKind != FunctionOriginKind.Specialization && counts(child, state))
					return null;
			}
		}
		return {ids: removedIds, set: removedSet};
	}

	/**
	 * Checks whether every unit of a module whose declarations changed that is no longer a root can be pruned via `tryRemove`.
	 * Returns false if any lost root cannot be removed incrementally.
	 */
	static function collectLostRoots(build:ProgramUnitsBuild, last:ProgramUnitsMark,
			tryRemove:(Int, String) -> Bool):Bool {
		var changed = [for (module in build.declarationsFollowedAgain) module => true],
			facts = build.session.declarationFacts;
		for (id in 0...facts.resultLimit) {
			if (!last.hasId(id))
				continue;
			var record = facts.unitRecord(id), name = facts.name(id);
			if (record == null) {
				// The record went with the declaration, before this build (a generic function's, which has no typed body).
				var undeclared = switch UnitKind.of(name) {
					case Function, Constructor: !build.owners.exists(name) && !build.typedByName.exists(name);
					case Initializer, InlineConstant, Declaration, Specialization, OwnerSpecialization, OwnerMember,
						SharedHelper, Made: false;
				};
				if (undeclared && !tryRemove(id, name))
					return false;
				continue;
			}
			if (!changed.exists(record.module))
				continue;
			var gone = switch UnitKind.of(name) {
				case Function, Constructor: !build.owners.exists(name);
				case Initializer: !root(build, name, build.session.modules.get(record.module), null, null);
				case InlineConstant, Declaration, Specialization, OwnerSpecialization, OwnerMember, SharedHelper,
					Made: false;
			};
			if (gone && !tryRemove(id, name))
				return false;
		}
		return true;
	}

	/** Unit `name`'s record when the build in progress made it, or null: a unit with one is not stale though it was invalidated. */
	static function recordedAgain(facts:compiler.semantic.DeclarationFacts,
			name:String):Null<compiler.semantic.DeclarationFacts.UnitReads> {
		var record = facts.unitRecord(facts.existing(FactAspect.Unit, name));
		return record != null && record.revision >= facts.buildRevision ? record : null;
	}

	/** Whether record `now` reads what record `was` read, in its order. */
	static function sameReads(was:Null<compiler.semantic.DeclarationFacts.UnitReads>,
			now:compiler.semantic.DeclarationFacts.UnitReads):Bool {
		if (was == null)
			return false;
		var before = was.reads, after = now.reads;
		if (before == after)
			return true;
		if (before.length != after.length)
			return false;
		for (index in 0...after.length)
			if (before[index] != after[index])
				return false;
		return true;
	}

	/** Whether record `now`, which reads otherwise than record `was`, reads a `Unit` fact `was` did not; any, when there was none. */
	static function gainedUnitRead(facts:compiler.semantic.DeclarationFacts,
			was:Null<compiler.semantic.DeclarationFacts.UnitReads>,
			now:compiler.semantic.DeclarationFacts.UnitReads):Bool {
		if (was == null)
			return true;
		var known:Map<Int, Bool> = [for (fact in was.reads) fact => true];
		for (fact in now.reads)
			if (!known.exists(fact) && facts.aspect(fact) == FactAspect.Unit)
				return true;
		return false;
	}

	/**
	 * `--check-reuse`: mark `kept`, made as `how` says, is the one `fresh` found marking afresh with the reach `--check-reuse`
	 * gives.
	 */
	static function compare(build:ProgramUnitsBuild, kept:ProgramUnitsMark, fresh:ProgramUnitsMark, how:String):Void {
		var differences = kept.differences(fresh);
		if (differences.length == 0)
			return;
		var facts = build.session.declarationFacts,
			id = differences[0],
			name = facts.name(id),
			record = facts.unitRecord(id),
			state = record == null ? null : build.session.modules.get(record.module),
			fn = state == null ? null : state.units.typed(name),
			where = (record == null ? "" : ' of module ${record.module}')
				+ (fn == null || fn.origin == null ? "" : ', made for "${fn.origin}"');
		throw new InternalError('--check-reuse: the program\'s units, $how, '
			+ (kept.hasId(id)
			? 'hold "$name"$where, which marking afresh does not find'
			: 'leave out "$name"$where, which marking afresh finds')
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

	/**
	 * The mark this marking found, with what gave each edge first: the last mark's record when this one extends it with no unit it did
	 * not have, else the one this marking made when `recorded` holds.
	 */
	function made(recorded:Bool):ProgramUnitsMark {
		var prev = last;
		if (removedSet != null)
			for (name in removedSet.keys())
				if (unitNotes.exists(name)) {
					if (!unitNotesOwned) {
						unitNotes = unitNotes.copy();
						unitNotesOwned = true;
					}
					unitNotes.remove(name);
					unitNotesChanged = true;
				}
		if (prev != null && added.length == 0 && removedIds.length == 0 && !unitNotesChanged
			&& joined.length == prev.joined.length
			&& baseBuiltSet == prev.builtSet
			&& sameOwnerSet(prev.specializedOwnerSet, build.currentSpecializedOwners)
			&& sameSetUp(prev.setUp, build.setUp))
			return prev;
		var record = recording;
		var givers = prev != null && added.length == 0 && removedIds.length == 0 ? prev.givers : (recorded
			&& record != null) ? record.done() : null;
		std.Comparison.sort(joined);
		var setUp = build.setUp;
		var nextBuilt = joined.length == 0
			? build.names.copy() : [for (name in build.names) if (joined.indexOf(name) < 0) name];
		var nextBuiltSet = joined.length == 0 ? baseBuiltSet : [for (name in nextBuilt) name => true];
		var ownerList = [for (owner in build.currentSpecializedOwners.keys()) owner];
		var ownerSet = [for (owner in ownerList) owner => true];
		return new ProgramUnitsMark(facts, ProgramUnitsMark.wordsOf(last, added, removedIds), nextBuilt, nextBuiltSet,
			joined, ownerList, ownerSet, setUp == null ? [] : [for (name in setUp.keys()) name], unitNotes, givers);
	}
	function classOf(name:String):Null<compiler.syntax.Ast.AstClass> {
		var map = classesByName;
		if (map == null) {
			// A build that extends the last one's units looks up a few classes: scanning for those costs less than a map of them.
			if (classScans++ < CLASS_SCANS) {
				for (declaration in build.classes)
					if (declaration.name == name)
						return declaration;
				return null;
			}
			classesByName = map = [for (declaration in build.classes) declaration.name => declaration];
		}
		return map.get(name);
	}

	function typedClassOf(name:String):Null<compiler.types.TypedAst.TypedClass> {
		var map = typedClassesByName;
		if (map == null) {
			// As `classOf`: a few are cheaper to scan for than to map every class for.
			if (typedClassScans++ < CLASS_SCANS) {
				for (declaration in build.typedClasses)
					if (declaration.name == name)
						return declaration;
				return null;
			}
			map = [for (declaration in build.typedClasses) declaration.name => declaration];
			typedClassesByName = map;
		}
		return map.get(name);
	}

	/**
	 * The roots of what the build typed (filtered by `reach` when checking/dropping reachability). A unit typed again whose record
	 * changed is a write of the build, which `extended` follows again.
	 */
	function markTyped():Void {
		if (reach == null) {
			for (name in build.typedByName.keys())
				live(name, null);
		} else {
			for (name in build.typedByName.keys())
				markIfRoot(name, holderOf(name, null));
		}
	}

	/**
	 * The roots every build has while `lost` finds none gone: what the set-up asks for, and the specialized owners the program has.
	 */
	function markLastingRoots():Void {
		var setUp = build.setUp;
		if (setUp != null)
			for (name in setUp.keys())
				live(name, null);
		for (owner in build.currentSpecializedOwners.keys())
			live(owner, null);
	}

	/**
	 * The lasting roots of the modules `last` was built without. A module that left the program and returns kept what the session made
	 * of it, so nothing types or records its units again, and a function of it that nothing calls is found only here.
	 *
	 * False when one is a root only if the program reaches it (a library function, in a build that does not know what it reaches):
	 * the extension cannot tell, so the units are marked afresh. A call the typer compiles to a primitive (`Std.int` of a floor)
	 * records no use, so following what its caller reaches does not find it either.
	 */
	function markReturned(last:ProgramUnitsMark):Bool {
		if (baseBuiltSet == last.builtSet)
			return true;
		var returned:Map<String, Bool> = [], any = false;
		for (module in baseBuiltSet.keys())
			if (!last.builtSet.exists(module)) {
				returned.set(module, true);
				any = true;
			}
		if (!any)
			return true;
		for (id in 0...facts.resultLimit) {
			var record = last.hasId(id) ? null : facts.unitRecord(id);
			if (record == null || !returned.exists(record.module))
				continue;
			var name = facts.name(id), state = modules.get(record.module);
			if (lastingRoot(name, state))
				live(name, state);
			else if (root(build, name, state, build.knownReach, typedClassOf))
				return false;
		}
		return true;
	}

	/** Marks unit `name`, whose record `state` holds, when it is a root (`root`). */
	function markIfRoot(name:String, state:Null<ModuleState>):Void
		if (root(build, name, state, reach, typedClassOf))
			live(name, state);

	/**
	 * Whether unit `name`, whose record `state` holds in a module of the build, is a root whatever asks for it: a field's
	 * initializer (static only for library classes; instance initializers of library classes are reached when their class is
	 * created or its constructor runs), a current specialized owner, a function the module holds that is no generated one
	 * (gated by `reach` for library code when reachability may drop), or a member of a current owner. A function the module
	 * does not hold is not the program's (a body typed only for its errors, or not reached), though its record stays.
	 */
	static function root(build:ProgramUnitsBuild, name:String, state:Null<ModuleState>,
			reach:Null<Map<String, Bool>>,
			lookupTypedClass:Null<(String) -> Null<compiler.types.TypedAst.TypedClass>>):Bool {
		var fn = state == null ? null : state.units.typed(name);
		if (fn == null)
			return switch UnitKind.of(name) {
				case OwnerSpecialization: build.currentSpecializedOwners.exists(name);
				case Initializer: initializerRoot(build, name, state, lookupTypedClass);
				case Function, Constructor, InlineConstant, Declaration, Specialization, OwnerMember, SharedHelper,
					Made: false;
			};
		if (fn.physicalOwner != null && build.currentSpecializedOwners.exists(fn.physicalOwner))
			return build.memberDemands.stays(name, fn);
		if (fn.origin != null || ModuleFunctionEdges.shared(fn) || !build.owners.exists(name))
			return false;
		if (state != null && state.packageCode && reach != null)
			return reach.exists(name);
		return true;
	}

	/** Whether the field whose initializer `name` is has one, and it runs whatever asks for it (`root`). */
	static function initializerRoot(build:ProgramUnitsBuild, name:String, state:Null<ModuleState>,
			lookupTypedClass:Null<(String) -> Null<compiler.types.TypedAst.TypedClass>>):Bool {
		var initOwner = UnitKind.initializedClass(name);
		if (initOwner == null)
			return false;
		var typedClass = lookupTypedClass != null ? lookupTypedClass(initOwner) : findTypedClass(build, initOwner);
		if (typedClass == null)
			return false;
		var packageCode = state != null && state.packageCode;
		for (field in typedClass.fields)
			if ((field.isStatic || !packageCode)
				&& compiler.types.TypedAst.TypedAstTools.hasInitializer(field)
				&& UnitKind.initializer(initOwner, field.name) == name)
				return true;
		return false;
	}

	static function findTypedClass(build:ProgramUnitsBuild, name:String):Null<compiler.types.TypedAst.TypedClass> {
		for (typedClass in build.typedClasses)
			if (typedClass.name == name)
				return typedClass;
		return null;
	}

	/**
	 * Marks what the unit being followed reaches, and keeps with the unit what of it concerns the owners' members
	 * (`ProgramUnitsMark.unitNotes`), which the next build's typer starts from (`SpecializationMembers`).
	 */
	function noteReach(name:String):Void {
		if (!SpecializationMembers.isDemandNote(name))
			live(name, null);
		if (!notesMembers || !build.memberDemands.declarations.concerns(name)
			|| (readsForCallers && name == SpecializationMembers.REFLECTION))
			return;
		var notes = noting;
		if (notes == null)
			noting = notes = [];
		notes.set(name, true);
	}

	static function sameNotes(left:Array<String>, right:Array<String>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	/** Begins following a unit, function `fn` when it is one, for what it reaches of members (`noteReach`). */
	function beginNotes(fn:Null<TypedFunction>):Void {
		noting = null;
		notesMembers = fn == null || !SpecializationMembers.generalBody(fn, build.memberDemands.declarations);
		readsForCallers = fn != null && SpecializationMembers.readsForCallers(fn.name);
	}

	/** Keeps what unit `name` reached of members with it, when that changed. */
	function endNotes(name:String, ?fn:TypedFunction):Void {
		var notes = noting;
		noting = null;
		var now = notes == null ? null : [for (note in notes.keys()) note];
		if (now != null)
			std.Comparison.sort(now);
		// A member that waits is kept even when it reaches nothing of others, for `lost` to find when its specialization drops it.
		else if (build.memberDemands.waits(name, fn))
			now = [];
		var before = unitNotes.get(name);
		if (now == null ? before == null : before != null && sameNotes(before, now))
			return;
		if (!unitNotesOwned) {
			unitNotes = unitNotes.copy();
			unitNotesOwned = true;
		}
		if (now == null)
			unitNotes.remove(name);
		else
			unitNotes.set(name, now);
		unitNotesChanged = true;
	}

	/** Marks a created class and its base chain, each by what its declaration gives (`declare`), not the unit that creates it. */
	function create(name:String):Void {
		var units = givesUnits, classes = givesClasses, giver = giving;
		if (classes != null)
			classes.set(name, true);
		givesUnits = null;
		givesClasses = null;
		var current:Null<String> = name, seen = 0;
		while (current != null) {
			if (recording != null && !recorded(CLASSES, current))
				recording.take(CLASSES, current, giving);
			if (created.exists(current) || seen++ >= 64)
				break;
			created.set(current, true);
			// An extension of a mark that created it has all its declaration gives, while that is unchanged.
			if (build.delta.declarationsUnchanged && recorded(CLASSES, current)
				&& !compiler.semantic.GeneratedNames.isOwnerSpecialization(current))
				break;
			if (recording != null && !recorded(CLASSES, current))
				recording.types.set(current, true);
			giving = DECLARED + current;
			current = declare(current);
		}
		giving = giver;
		givesUnits = units;
		givesClasses = classes;
	}

	/** Marks what the declaration of the created class `name` gives: its instance field initializers, constructor and methods. Its base. */
	function declare(name:String):Null<String> {
		var typedClass = typedClassOf(name);
		if (typedClass != null)
			for (field in typedClass.fields)
				if (!field.isStatic && field.initializer != null)
					live(UnitKind.initializer(name, field.name), null);
		var declaration = classOf(name);
		if (declaration == null)
			return null;
		// An implicit constructor is derived (`SemanticAssemblyResult.derived`), not among the declared methods.
		live(name + ".new", null);
		for (method in declaration.methods)
			live(name + "." + method.name, null);
		return switch declaration.base {
			case NamedType(base), AppliedType(base, _): base;
			default: null;
		};
	}

	/**
	 * Follows again the classes the last mark's record created whose declaration may have changed: those of the modules a declaration
	 * changed in, and every specialized owner, whose fields are its generic class's.
	 */
	function declareAgain():Void {
		var held = last == null ? null : last.givers;
		if (held == null || build.declarationsFollowedAgain.length == 0)
			return;
		var changed:Map<String, Bool> = [];
		for (module in build.declarationsFollowedAgain) {
			var canonical = build.session.canonicalOf(module);
			if (canonical == null) {
				keptFirsts = false;
				return;
			}
			for (declaration in canonical.classes)
				changed.set(declaration.name, true);
		}
		for (name in held.typeNames())
			if (changed.exists(name) || compiler.semantic.GeneratedNames.isOwnerSpecialization(name)) {
				givesUnits = [];
				givesClasses = [];
				giving = DECLARED + name;
				created.set(name, true);
				var base = declare(name);
				if (base != null)
					create(base);
				checkFirsts(held, DECLARED + name);
			}
	}

	/**
	 * Marks the method `name` this build recorded and `last` does not have, when it is one of a class the program creates (`declare`).
	 * A typed method needs no reason, but a generic one no code asks for is only recorded, for its errors, and its class is not
	 * followed again for a method alone (`ProgramUnitsBuild.declarationsFollowedAgain`).
	 */
	function liveOfCreated(last:ProgramUnitsMark, name:String, state:Null<ModuleState>):Void {
		switch UnitKind.of(name) {
			case Function:
				var held = last.givers, owner = compiler.core.QualifiedName.parent(name);
				if (owner == null || owner.isEmpty())
					return;
				var declaration = classOf(owner);
				if (declaration == null || !declaration.methods.any(method -> owner + "." + method.name == name))
					return;
				if (held == null)
					// Nothing tells whether the program creates the class.
					keptFirsts = false;
				else if (held.followedType(owner)) {
					giving = DECLARED + owner;
					live(name, state);
					giving = "";
				}
			case Constructor, Initializer, InlineConstant, Declaration, Specialization, OwnerSpecialization,
				OwnerMember,
				SharedHelper, Made:
		}
	}

	/** Whether the last mark's record has the edge of `subject`, which something gave first then. */
	function recorded(context:String, subject:String):Bool {
		var held = last == null ? null : last.givers;
		return held != null && (context == CLASSES ? held.followedType(subject) : held.followed(subject));
	}

	/** Ends following `giver` again: whether it still gives each edge it gave first in `held` joins `keptFirsts`. */
	function checkFirsts(held:EdgeGivers, giver:String):Void {
		var units = givesUnits, classes = givesClasses, removed = removedSet;
		giving = "";
		givesUnits = null;
		givesClasses = null;
		if (units != null && classes != null
			&& !held.keeps(giver,
			(context, subject) -> context == CLASSES ? classes.exists(subject)
			: (units.exists(subject) || removed?.exists(subject) == true)))
			keptFirsts = false;
	}

	/**
	 * Marks unit `name`, held by `holder` when known, and follows its edges, unless this marking has it or it is stale. A unit the last
	 * mark has is followed only `again`, when its record or body may have changed.
	 */
	function live(name:String, holder:Null<ModuleState>, again = false):Void {
		if (removedSet != null && removedSet.exists(name)) {
			keptFirsts = false;
			return;
		}
		var givers = recording, units = givesUnits;
		if (givers != null && !recorded(UNITS, name))
			givers.take(UNITS, name, giving);
		if (units != null)
			units.set(name, true);
		if (visited.exists(name))
			return;
		var id = facts.existing(FactAspect.Unit, name);
		var record = id >= 0 ? facts.unitRecord(id) : null;
		if (build.invalidated.exists(name) && !build.typedByName.exists(name) && recordedAgain(facts, name) == null)
			return;
		if (!again && id >= 0 && last != null && last.hasId(id))
			return;
		visited.set(name, true);
		if (id >= 0)
			visits++;
		if (id >= 0 && (record != null || build.typedByName.exists(name)
			|| build.currentSpecializedOwners.exists(name)
			|| (build.setUp != null && build.setUp.exists(name))) && (last == null || !last.hasId(id)))
			added.push(id);
		if (holder != null)
			holderHints.set(name, holder);
		queue.push(name);
	}

	function run():Void {
		while (queue.length > 0) {
			var name = queue.pop() ?? "";
			follow(name);
			var held = last == null ? null : last.givers;
			if (held != null)
				checkFirsts(held, name);
			giving = "";
		}
	}

	/**
	 * Follows the edges of unit `name`, noting what it gives first when the marking records that, and what it gives when an extension
	 * follows again a unit the last mark's record followed. A unit of the last mark that record did not follow has no reason it knows.
	 */
	function follow(name:String):Void {
		var id = facts.existing(FactAspect.Unit, name), held = last == null ? null : last.givers;
		giving = name;
		if (held != null) {
			if (held.gaveFirst(name)) {
				givesUnits = [];
				givesClasses = [];
			} else if (!held.followed(name) && id >= 0 && last != null && last.hasId(id))
				keptFirsts = false;
		}
		var record = facts.unitRecord(id);
		if (record != null)
			for (fact in record.reads)
				if (facts.aspect(fact) == FactAspect.Unit)
					live(facts.name(fact), null);
		var initOwner = UnitKind.initializedClass(name);
		if (initOwner != null) {
			var typedClass = typedClassOf(initOwner);
			if (typedClass != null)
				for (field in typedClass.fields) {
					var initializer = field.initializer;
					if (initializer != null
						&& UnitKind.initializer(initOwner, field.name) == name) {
						beginNotes(null);
						initializer.reaches(noteReach, create);
						endNotes(name);
						break;
					}
				}
			if (record != null) {
				var initHolder = modules.get(record.module);
				if (initHolder != null) {
					var made = madeFor(initHolder).get(name);
					if (made != null)
						for (child in made)
							live(child, initHolder);
				}
			}
			return;
		}
		var holder = holderOf(name, record);
		if (holder == null)
			return;
		var fn = holder.units.typed(name);
		if (fn == null)
			return;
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
		var ownerClass = UnitKind.constructedClass(name);
		if (ownerClass != null) {
			var typedClass = typedClassOf(ownerClass);
			if (typedClass != null)
				for (field in typedClass.fields)
					if (!field.isStatic && field.initializer != null)
						live(UnitKind.initializer(ownerClass, field.name), null);
		}
		var released = fn.releasedReaches;
		beginNotes(fn);
		if (released != null)
			released.follow(noteReach, create);
		else
			compiler.types.typing.ProgramTyper.ReachedBodies.reachesOfFunction(fn, noteReach, create);
		endNotes(name, fn);
	}

	/**
	 * The module holding function `name`: its record's, its owner's, or the one it was reached in. A shared helper has one holder
	 * however many entries a session builds, its subject's module (`FrontendBuild.subjectModule`), so its record names it.
	 */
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

/**
 * What the code a build restored from compilation units reaches (`SemanticAssemblyResult.unitsReach`). The demand walk reads what a
 * body's text names, and a body can use what only typing it told: an operation on a `Dynamic` value, a class a generated codec
 * constructs. Typing finds that of the bodies it types (`ReachedBodies.missing`); this finds it of the others, from what their units
 * recorded and their bodies reached. It starts from what a whole demand walk found, and typing follows on from each restored body
 * that only code it typed reaches.
 */
class RestoredReach {
	/** The program's own functions reached so far; typing adds to it. */
	public final reached:Map<String, Bool>;

	final facts:compiler.semantic.DeclarationFacts;
	final owners:Map<String, String>;
	final classes:Map<String, compiler.syntax.Ast.AstClass>;

	/** The restored bodies that are typed again, or left out until code reaches them: typing tells what these reach. */
	final stale:Map<String, Bool>;

	/** Every unit followed, generated ones too, in the order the walk met them: a reader takes on from where it left off. */
	public final walked:Array<String> = [];

	final seen:Map<String, Bool>;
	final queue:Array<String> = [];
	final created:Map<String, Bool> = [];

	/** By what each was made for or is a member of, the generated functions the modules hold. */
	final made:Map<String, Array<String>> = [];

	final holders:Map<String, ModuleState> = [];

	public function new(state:SessionState, owners:Map<String, String>,
			classes:Array<compiler.syntax.Ast.AstClass>, stale:Map<String, Bool>, reach:Map<String, Bool>) {
		reached = reach.copy();
		facts = state.declarationFacts;
		this.owners = owners;
		this.classes = [for (declaration in classes) declaration.name => declaration];
		this.stale = stale;
		seen = [for (name in reach.keys()) name => true];
		for (name in reach.keys())
			queue.push(name);
		for (module in state.modules)
			for (name => unit in module.units.all) {
				var fn = unit.typed;
				if (fn == null)
					continue;
				holders.set(name, module);
				if (!module.packageCode && fn.origin == null)
					live(name);
				for (giver in [
					(fn.originKind == FunctionOriginKind.Specialization
						|| ModuleFunctionEdges.shared(fn)) ? null : fn.origin,
					fn.physicalOwner
				])
					if (giver != null) {
						var given = made.get(giver);
						if (given == null)
							made.set(giver, [name]);
						else
							given.push(name);
					}
			}
		for (id in 0...facts.resultLimit)
			if (facts.unitRecord(id) != null && UnitKind.initializedClass(facts.name(id)) != null)
				live(facts.name(id));
		walk(_ -> {});
	}

	/** Follows what `name` reaches, unless it was followed before, and gives `found` each function reached now, `name` among them. */
	public function follow(name:String, found:(String) -> Void):Void {
		live(name);
		walk(found);
	}

	/** Follows what `fn`, typed by this build and not among the units the modules hold yet, reaches. */
	public function followTyped(fn:TypedFunction):Void {
		live(fn.name);
		compiler.types.typing.ProgramTyper.ReachedBodies.reachesOfFunction(fn, live, create);
		walk(_ -> {});
	}

	function live(name:String):Void
		if (!seen.exists(name)) {
			seen.set(name, true);
			queue.push(name);
		}

	function create(name:String):Void {
		var current:Null<String> = name;
		while (current != null && !created.exists(current)) {
			created.set(current, true);
			var declaration = classes.get(current);
			if (declaration == null)
				break;
			live(current + ".new");
			for (method in declaration.methods)
				live(current + "." + method.name);
			for (field in declaration.fields)
				if (!field.isStatic && field.initializer != null)
					live(UnitKind.initializer(current, field.name));
			current = switch declaration.base {
				case NamedType(base), AppliedType(base, _): base;
				default: null;
			};
		}
	}

	function walk(found:(String) -> Void):Void {
		var name = queue.pop();
		while (name != null) {
			if (owners.exists(name))
				reached.set(name, true);
			walked.push(name);
			found(name);
			if (!stale.exists(name))
				followBody(name);
			name = queue.pop();
		}
	}

	function followBody(name:String):Void {
		var record = facts.unitRecord(facts.existing(FactAspect.Unit, name));
		if (record != null)
			for (fact in record.reads)
				if (facts.aspect(fact) == FactAspect.Unit)
					live(facts.name(fact));
		for (child in made.get(name) ?? [])
			live(child);
		var fn = holders.get(name)?.units?.typed(name);
		if (fn == null)
			return;
		if (fn.physicalOwner != null)
			live(fn.physicalOwner);
		var released = fn.releasedReaches;
		if (released != null)
			released.follow(live, create);
		else
			compiler.types.typing.ProgramTyper.ReachedBodies.reachesOfFunction(fn, live, create);
	}
}
