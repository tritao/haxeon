package compiler.semantic;

/** What of a declaration, or of the program, a fact is (`DeclarationFacts`). */
enum abstract FactAspect(Int) to Int {
	/** A function's signature: its arguments with their defaults, its result, its type parameters, flags and metadata. */
	var Signature = 0;

	/** A function's canonical body, with its lines (and offsets, for a generic one, whose specializations name them). */
	var Body = 1;

	/**
	 * What a reference to a type means: its kind, type parameters and constraints, base and interfaces and metadata; for an
	 * alias, an abstract or an interface, all of it; for an enum, all but its constructors (`Members`, `Case`).
	 */
	var Shape = 2;

	/**
	 * A class: its shape, its fields, and its methods by name and kind (their signatures are `Signature` facts of their own). An
	 * enum: its constructors and methods.
	 */
	var Members = 3;

	/** A field's initializer, with its position: inlined or copied by the units that read it. */
	var Initializer = 4;

	/** Whether a callee is pure, as purity inference answers it. */
	var Purity = 5;

	/** Whether a callee never returns. */
	var NoReturn = 6;

	/** A source file's text: a unit that copied a default argument names that snapshot. */
	var Snapshot = 7;

	/** A typed unit, read for its result: what it read in turn (`UnitReads`). */
	var Unit = 8;

	/** Every declaration of one kind (`DeclarationFacts.KIND_*`), for code that searches them all. */
	var Kind = 9;

	/** One constructor of an enum (`Enum.Case`): its index and its parameters, which code constructing or matching it holds. */
	var Case = 10;

	/** A declaration's layout and annotations as consumed by a wire codec. */
	var WireShape = 11;

	/** The ordered typedef candidates for an anonymous record's set of field names. */
	var WireAliases = 12;
}

/**
 * What one typed unit read, and the revision it was typed at: a `Unit` fact's result in the session's database
 * (`DeclarationFacts.recordUnit`).
 */
@:nullSafety(Strict)
class UnitReads extends compiler.query.RecordedQueryKind.RecordedResult {
	/** The module whose state holds what the unit was typed to (its typed body, for a function). */
	public final module:String;

	/**
	 * Of the reads, the units of the generic specializations the unit asks for, or null for none: what keeps a specialization that
	 * is not typed again, found without reading every fact of every unit. A unit typed for its errors alone asks for none.
	 */
	public final specializations:Null<Array<Int>>;

	/**
	 * Whether typing the unit made nothing besides its function and the helpers it asked for (no lambda, generic owner, enum
	 * representation, key path or structure): a generated helper so made can be kept as it is while what it read holds.
	 */
	public final standalone:Bool;

	public function new(revision:Int, reads:Array<Int>, module:String, ?specializations:Array<Int>,
			standalone:Bool = false) {
		super(revision, reads);
		this.module = module;
		this.specializations = specializations;
		this.standalone = standalone;
	}

	/**
	 * Whether `other` records what this does but its revision: the same reads, module, specializations and kind. Reads and
	 * specializations are sets: a process that numbers the facts otherwise lists them in another order.
	 */
	public function sameReads(other:UnitReads):Bool
		return module == other.module && standalone == other.standalone && sameFacts(other)
			&& sameSet(specializations ?? [], other.specializations ?? []);

	/** Whether `other` read the same facts, whatever module holds it. */
	public function sameFacts(other:UnitReads):Bool
		return sameSet(reads, other.reads);

	static function sameSet(left:Array<Int>, right:Array<Int>):Bool {
		if (left.length != right.length)
			return false;
		var index = 0;
		while (index < left.length && left[index] == right[index])
			index++;
		if (index == left.length)
			return true;
		var sortedLeft = left.slice(index), sortedRight = right.slice(index);
		sortedLeft.sort(compareInts);
		sortedRight.sort(compareInts);
		for (at in 0...sortedLeft.length)
			if (sortedLeft[at] != sortedRight[at])
				return false;
		return true;
	}

	static function compareInts(left:Int, right:Int):Int
		return left < right ? -1 : left > right ? 1 : 0;
}

/**
 * Where the last check of the units against what they read stood (`SemanticAssembly`): a value of the session's database
 * (`compiler.compilation.SessionScope.unitCheck`), written in the transaction of the build that checked, so that it goes with the
 * units' records it vouches for. A build not taken undoes both; a state the session returns to has the check its records had.
 */
@:nullSafety(Strict)
final class UnitCheck {
	/**
	 * The facts' changes the check was brought up to date with (`DeclarationFacts.changeCount`): each unit of `modules` was current
	 * then or typed after, so only a fact changed since can have changed one (`DeclarationFacts.unitsReading`).
	 */
	public final at:Int;

	/** The modules whose units were checked. */
	public final modules:Map<String, Bool>;

	/** The units the check found changed: one a build does not type again (an initializer whose field is gone) stays changed. */
	public final pending:Array<Int>;

	public function new(at:Int, modules:Map<String, Bool>, pending:Array<Int>) {
		this.at = at;
		this.modules = modules;
		this.pending = pending;
	}
}

/**
 * The facts typed units read, for a session (`WARM_REBUILD_REUSE.md`, "Typing: recorded reads"), as a kind of the session's query
 * database (`RecordedQueryKind`). A fact is an aspect of a declaration or of the program, by name, interned to a dense id, which is
 * its key and, the kind being the database's first, its read. It keeps the revision its print last changed at and the facts its
 * meaning goes through; a unit is a `Unit` fact whose result is what it read, with the revision it was typed at (`UnitReads`),
 * and is current while none of those facts, or of what they go through, changed after that. A build writes the units it typed in
 * its transaction, which the build that is taken commits (`RecordedQueryKind.write`).
 *
 * Prints only move forward: a build that fails after moving one leaves it moved, so the units typed before are typed again.
 * The copies of the session state share the table, as they share the IR facts.
 */
@:nullSafety(Strict)
class DeclarationFacts extends compiler.query.RecordedQueryKind {
	public static inline final KIND_CLASSES = "classes";
	public static inline final KIND_ENUMS = "enums";
	/** Enum declarations and their constructors, excluding methods. */
	public static inline final KIND_ENUM_SHAPES = "enum-shapes";
	public static inline final KIND_ABSTRACTS = "abstracts";
	public static inline final KIND_ENUM_ABSTRACTS = "enum-abstracts";
	public static inline final KIND_INTERFACES = "interfaces";
	public static inline final KIND_ALIASES = "aliases";

	/**
	 * Which fields have accessors, by name over every class (a `get`, `set` or `dynamic` access), and which functions are named
	 * as setters (`set_`): what purity inference asks of a field it reads or writes (`PurityInference`).
	 */
	public static inline final KIND_ACCESSORS = "accessors";

	/** Which classes override which methods: the override methods of every class (their bases are `KIND_CLASSES`). */
	public static inline final KIND_OVERRIDES = "overrides";

	/** The revision of the build in progress: the database's. */
	public var revision(get, never):Int;

	inline function get_revision():Int
		return database.revision;

	static inline final ASPECT_COUNT = (FactAspect.WireAliases:Int) + 1;

	var ids:Array<Map<String, Int>> = [for (_ in 0...ASPECT_COUNT)[]];

	/** Dense row index per `SymbolId` (`-1` if none), and flat `row * ASPECT_COUNT + aspect` fact-id cache (`-1` if unset). */
	var symbolRows:Array<Int> = [];
	var aspectRows:Array<Int> = [];
	var memberRows:Array<Null<Map<String, Int>>> = [];
	var symbolRowCount = 0;

	/** By aspect, owner and member, the ids `ids` gives `owner.member`: the lookups that name a member do not build its name. */
	var memberIds:Array<Map<String, Map<String, Int>>> = [for (_ in 0...ASPECT_COUNT)[]];

	var aspects:Array<Int> = [];
	var names:Array<String> = [];
	var printChangedAt:Array<Int> = [];

	/**
	 * By a type's `Shape` fact, the revision at which the name last became or stopped being a declaration of some kind. A
	 * declaration that names the type without expanding it still goes through its kind, which decides how the type is held (an
	 * interface as a virtual, a class as an object).
	 */
	var kindChangedAt:Array<Int> = [];

	var dependencies:Array<Null<Array<Int>>> = [];

	/** By fact, the revision its print, kind, dependencies or expansion last changed at: what a store's next segment writes. */
	var stateChangedAt:Array<Int> = [];

	/** By module, the prints its declarations last gave their facts (`DeclarationPrints`), which move with the facts. */
	final prints:Map<String, compiler.semantic.DeclarationPrints.ModulePrints> = [];

	final printsChangedAt:Map<String, Int> = [];

	/** The modules whose prints were dropped since the last segment, which the next writes as dropped. */
	final printsRemoved:Map<String, Bool> = [];

	/** The prints module `module`'s declarations last gave their facts, or null when it has none: its declarations are new. */
	public inline function printsOf(module:String):Null<compiler.semantic.DeclarationPrints.ModulePrints> {
		ensureLoaded();
		return prints.get(module);
	}

	public function setPrints(module:String, modulePrints:compiler.semantic.DeclarationPrints.ModulePrints):Void {
		ensureLoaded();
		var before = prints.get(module);
		prints.set(module, modulePrints);
		// Prints made again to what they were leave the store's as they are.
		if (before == null || !before.same(modulePrints))
			printsChangedAt.set(module, revision);
		printsRemoved.remove(module);
	}

	/** Drops the prints of a module that left the program: when it comes back, its declarations are new. */
	public function removePrints(module:String):Void {
		ensureLoaded();
		if (prints.remove(module)) {
			printsChangedAt.remove(module);
			printsRemoved.set(module, true);
		}
	}

	/** Registers the table as `database`'s first kind, so that a fact's id is its read. */
	public function new(database:compiler.query.QueryDatabase) {
		super("fact", database);
		database.register(this);
		if (index != 0)
			throw new compiler.core.InternalError("the declaration facts must be their database's first kind");
		keyIdentity = new compiler.query.QueryStore.QueryKeyIdentity(writeFact, readFact);
	}

	override function supportsLazyLoad():Bool
		return true;

	/** A fact in a store: its aspect, then its name, which the facts of every aspect of one declaration share. */
	function writeFact(id:Int, output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(aspects[id]);
		output.text(names[id]);
	}

	function readFact(input:compiler.query.QueryStore.QueryStoreReader):Int {
		var aspect = input.int(), name = input.text();
		if (aspect < 0 || aspect > (FactAspect.WireAliases:Int))
			return -1;
		return rawId(cast aspect, name);
	}

	/**
	 * Forgets every fact, for a compile that keeps no session once its typing is done: only a next build's invalidation reads
	 * them. The revision stays, so a fact named again is new.
	 */
	public function clear():Void {
		cancelPendingLoad();
		ids = [for (_ in 0...ASPECT_COUNT)[]];
		symbolRows = [];
		aspectRows = [];
		memberRows = [];
		symbolRowCount = 0;
		memberIds = [for (_ in 0...ASPECT_COUNT)[]];
		aspects = [];
		names = [];
		printChangedAt = [];
		kindChangedAt = [];
		dependencies = [];
		expanded = [];
		stateChangedAt = [];
		prints.clear();
		printsChangedAt.clear();
		printsRemoved.clear();
		clearKeys();
		logStart += changeLog.length + 1;
		changeLog = [];
		unitReaders.clear();
		unitDepReaders.clear();
		unitGroups = [];
		unitGroupCount = 0;
		ownerDecisionsVersion++;
	}

	/** Starts a build, which checks its reuse or not: facts changed from here on change at the new revision. */
	public function beginBuild(checkReuse:Bool):Int {
		movedInBuild = 0;
		return database.newRevision(checkReuse);
	}

	/**
	 * The revision a declaration last changed at: a fact other than a body, a file's text or what inference and typing answer, or
	 * a body a signature is left to.
	 * What was made from the declarations at a later revision is made from these (`SessionState.semanticProgramAt`).
	 */
	public var declarationsChangedAt(default, null) = 0;

	/** A body a signature is left to changed (`DeclarationPrints.SIGNATURE_SOURCE`): that signature may be another now. */
	public function signatureSourceChanged():Void
		declarationChanged();

	/**
	 * Moves whenever what a generic owner is decided from may have changed (`TypeRepresentation.genericOwner`): a declaration, as
	 * `declarationsChangedAt` does, or the body of a generic class's instance method, which the decision walks for the generic
	 * enums the class holds (`ownerBodyChanged`). The owners a type resolved to at one value are the owners it resolves to while
	 * the value stays (`ProgramTypeUses.register`).
	 */
	public var ownerDecisionsVersion(default, null) = 0;

	/** A body an owner decision reads changed (`DeclarationPrints.OWNER_BODY`): the owners a type resolves to may be others now. */
	public function ownerBodyChanged():Void
		ownerDecisionsVersion++;

	function declarationChanged():Void {
		declarationsChangedAt = revision;
		ownerDecisionsVersion++;
	}

	static function declares(aspect:FactAspect):Bool
		return switch aspect {
			case Body | Snapshot | Purity | NoReturn | Unit: false;
			case _: true;
		};

	/** How many changes of facts' prints or kinds the build in progress made: none, for a no-op, live or restarted. */
	public var movedInBuild(default, null) = 0;

	/** The fact `aspect` of `name`, made the first time it is named. */
	public function id(aspect:FactAspect, name:String):Int {
		ensureLoaded();
		return rawId(aspect, name);
	}

	/** Dense `SymbolId`-indexed lookup matching `id(aspect, sym.name())` without hashing or comparing `String`s on hits. */
	public function idBySymbol(aspect:FactAspect, sym:compiler.core.Symbol.SymbolId):Int {
		var symInt = sym.toInt();
		if (symInt >= 0 && symInt < symbolRows.length) {
			var row = symbolRows[symInt];
			if (row >= 0) {
				var cached = aspectRows[row * ASPECT_COUNT + (aspect:Int)];
				if (cached >= 0)
					return cached;
			}
		}
		ensureLoaded();
		var factId = rawId(aspect, sym.name());
		if (symInt >= 0) {
			if (symInt >= symbolRows.length) {
				var oldLen = symbolRows.length;
				symbolRows.resize(symInt + 1);
				for (i in oldLen...symbolRows.length)
					symbolRows[i] = -1;
			}
			var row = symbolRows[symInt];
			if (row < 0) {
				row = symbolRowCount++;
				symbolRows[symInt] = row;
				var start = aspectRows.length;
				aspectRows.resize(start + ASPECT_COUNT);
				memberRows.resize(start + ASPECT_COUNT);
				for (i in 0...ASPECT_COUNT)
					aspectRows[start + i] = -1;
			}
			aspectRows[row * ASPECT_COUNT + (aspect:Int)] = factId;
		}
		return factId;
	}

	function rawId(aspect:FactAspect, name:String):Int {
		var table = ids[aspect], known = table.get(name);
		if (known != null)
			return known;
		var made = names.length;
		table.set(name, made);
		aspects.push(aspect);
		names.push(name);
		printChangedAt.push(0);
		kindChangedAt.push(0);
		dependencies.push(null);
		stateChangedAt.push(0);
		return made;
	}

	/** The fact `aspect` of `owner.member`, as `id` gives it, with the name built only the first time the member is named. */
	public function memberId(aspect:FactAspect, owner:String, member:String):Int {
		ensureLoaded();
		var owners = memberIds[aspect], members = owners.get(owner);
		if (members == null) {
			members = [];
			owners.set(owner, members);
		}
		var known = members.get(member);
		if (known != null)
			return known;
		var made = rawId(aspect, owner + "." + member);
		members.set(member, made);
		return made;
	}

	/** Dense `SymbolId`-indexed lookup matching `memberId(aspect, owner.name(), member)` without hashing `owner` on hits. */
	public function memberIdBySymbol(aspect:FactAspect, owner:compiler.core.Symbol.SymbolId, member:String):Int {
		var symInt = owner.toInt();
		if (symInt >= 0 && symInt < symbolRows.length) {
			var row = symbolRows[symInt];
			if (row >= 0) {
				var members = memberRows[row * ASPECT_COUNT + (aspect:Int)];
				if (members != null) {
					var known = members.get(member);
					if (known != null)
						return known;
					var made = rawId(aspect, owner.name() + "." + member);
					members.set(member, made);
					return made;
				}
			}
		}
		var ownerName = owner.name(), factId = memberId(aspect, ownerName, member);
		if (symInt >= 0) {
			if (symInt >= symbolRows.length) {
				var oldLen = symbolRows.length;
				symbolRows.resize(symInt + 1);
				for (i in oldLen...symbolRows.length)
					symbolRows[i] = -1;
			}
			var row = symbolRows[symInt];
			if (row < 0) {
				row = symbolRowCount++;
				symbolRows[symInt] = row;
				var start = aspectRows.length;
				aspectRows.resize(start + ASPECT_COUNT);
				memberRows.resize(start + ASPECT_COUNT);
				for (i in 0...ASPECT_COUNT)
					aspectRows[start + i] = -1;
			}
			memberRows[row * ASPECT_COUNT + (aspect:Int)] = memberIds[aspect].get(ownerName);
		}
		return factId;
	}

	/** Read-only `SymbolId`-indexed lookup matching `existingMember(aspect, owner.name(), member)` for parallel workers. */
	public function existingMemberBySymbol(aspect:FactAspect, owner:compiler.core.Symbol.SymbolId, member:String):Int {
		var symInt = owner.toInt();
		if (symInt >= 0 && symInt < symbolRows.length) {
			var row = symbolRows[symInt];
			if (row >= 0) {
				var members = memberRows[row * ASPECT_COUNT + (aspect:Int)];
				if (members != null) {
					var known = members.get(member);
					if (known != null)
						return known;
				}
			}
		}
		return existingMember(aspect, owner.name(), member);
	}

	/** How many facts have been interned so far (strictly read-only after `ensureLoaded`). */
	public inline function factCount():Int
		return names.length;

	/** The fact `aspect` of `owner.member`, or -1 when nothing named it yet (strictly read-only after `ensureLoaded`). */
	public function existingMember(aspect:FactAspect, owner:String, member:String):Int {
		var members = memberIds[aspect].get(owner);
		if (members != null) {
			var known = members.get(member);
			if (known != null)
				return known;
		}
		var known = ids[aspect].get(owner + "." + member);
		return known == null ? -1 : known;
	}

	/** The fact `aspect` of `name`, or -1 when nothing named it yet: nothing read it, so nothing needs to see it change. */
	public function existing(aspect:FactAspect, name:String):Int {
		ensureLoaded();
		var known = ids[aspect].get(name);
		return known == null ? -1 : known;
	}

	public inline function aspect(id:Int):FactAspect {
		ensureLoaded();
		return cast aspects[id];
	}

	public inline function name(id:Int):String {
		ensureLoaded();
		return names[id];
	}

	public inline function changedRevision(id:Int):Int {
		ensureLoaded();
		return printChangedAt[id];
	}

	/** Records that fact `id`'s print changed in this build. */
	public function changed(id:Int):Void {
		ensureLoaded();
		logChange(id);
		if (declares(cast aspects[id]))
			declarationChanged();
		printChangedAt[id] = revision;
		stateChangedAt[id] = revision;
		lastChange = revision;
	}

	/** Records that the type whose `Shape` fact is `id` may be of another kind from this build on (`kindChangedAt`). */
	public function kindChanged(id:Int):Void {
		ensureLoaded();
		logChange(id);
		declarationChanged();
		kindChangedAt[id] = revision;
		stateChangedAt[id] = revision;
		lastChange = revision;
	}

	// Each change of a fact's print or kind, in order: what changed after a point (`changeCount`), found without walking every
	// fact. The oldest are dropped; `logStart` counts the changes before the first one kept.
	var changeLog:Array<Int> = [];
	var logStart = 0;

	static inline final LOG_LIMIT = 4096;

	function logChange(id:Int):Void {
		movedInBuild++;
		if (changeLog.length >= LOG_LIMIT) {
			var dropped = LOG_LIMIT >> 1;
			for (index in dropped...changeLog.length)
				changeLog[index - dropped] = changeLog[index];
			changeLog.resize(changeLog.length - dropped);
			logStart += dropped;
		}
		changeLog.push(id);
	}

	/** How many changes there were: the point `changesSince` takes, from which later changes are found. */
	public var changeCount(get, never):Int;

	inline function get_changeCount():Int
		return logStart + changeLog.length;

	/**
	 * The facts that changed after point `since` (`changeCount`), each once, with every fact that goes through one of them
	 * (`setDependencies`); null when the changes that far back are no longer known.
	 */
	public function changesSince(since:Int):Null<Array<Int>> {
		ensureLoaded();
		if (since < logStart)
			return null;
		var seen:Map<Int, Bool> = [], found:Array<Int> = [], through = false;
		for (index in since - logStart...changeLog.length) {
			var id = changeLog[index];
			if (seen.exists(id))
				continue;
			seen.set(id, true);
			found.push(id);
			var aspect:FactAspect = cast aspects[id];
			if (aspect == Shape || aspect == Signature || aspect == Members)
				through = true;
		}
		if (!through)
			return found;
		// Only shapes, signatures and members are gone through (a type's shape, an implicit constructor's base signature, an
		// accessor's class): their readers are found by a fixed-point scan over `dependencies` without allocating a reverse map.
		var grew = true;
		while (grew) {
			grew = false;
			for (id in 0...dependencies.length) {
				if (seen.exists(id) || aspects[id] == (FactAspect.Unit:Int))
					continue;
				var targets = dependencies[id];
				if (targets == null)
					continue;
				for (target in targets)
					if (seen.exists(target)) {
						seen.set(id, true);
						found.push(id);
						grew = true;
						break;
					}
			}
		}
		return found;
	}

	var lastChange = 0;

	/** Whether any fact changed in this build. */
	public inline function changedInBuild():Bool
		return lastChange == revision;

	/**
	 * The facts that fact `id`'s meaning goes through (the shapes of the types a signature names); null for none. Of those, only
	 * the shapes of typedefs and abstracts count (`markExpanded`): a type of another kind is named, not expanded, by what names it,
	 * and its readers read what they use of it themselves.
	 */
	public function setDependencies(id:Int, through:Null<Array<Int>>):Void {
		ensureLoaded();
		if (!sameIds(dependencies[id], through))
			stateChangedAt[id] = revision;
		dependencies[id] = through;
	}

	static function sameIds(left:Null<Array<Int>>, right:Null<Array<Int>>):Bool {
		if (left == null || right == null)
			return left == right;
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	/** The facts fact `id` goes through, as `setDependencies` gave them; null for none. */
	public inline function dependenciesOf(id:Int):Null<Array<Int>> {
		ensureLoaded();
		return dependencies[id];
	}

	/** Records that shape fact `id` is a typedef's or an abstract's, which the types naming it expand. */
	public function markExpanded(id:Int):Void {
		ensureLoaded();
		rawMarkExpanded(id);
	}

	function rawMarkExpanded(id:Int):Void {
		while (expanded.length <= id)
			expanded.push(false);
		if (!expanded[id])
			stateChangedAt[id] = revision;
		expanded[id] = true;
	}

	var expanded:Array<Bool> = [];

	inline function isExpanded(id:Int):Bool
		return id < expanded.length && expanded[id];

	/** Records what unit fact `id` read when this build typed it, in the build's transaction. */
	public function recordUnit(id:Int, reads:UnitReads):Void {
		var before = unitRecord(id),
			sameGroup = before != null && before.module == reads.module,
			sameFacts = before != null && before.sameFacts(reads);
		// A retype with the same dependencies contributes no new reads to the module's filter.
		if (!sameGroup || !sameFacts)
			unitReaders.add(unitGroup(reads.module), id, reads.reads, sameGroup);
		write(id, reads);
		// A unit typed again can now read a fact that changed before this build's unit check (for instance a new enum in the same
		// module scanned during unqualified lookup), raising `latestChange(id)` without moving `printChangedAt[id]`. Logging `id`
		// lets the next `unitsReading` visit units that read `id`. A unit with no prior record (`before == null`) cannot have been
		// read by an earlier build's units, so skip logging it (which on a cold build would overflow `changeLog`).
		if (!sameFacts) {
			indexUnitReads(id, reads.reads);
			if (before != null)
				logChange(id);
		}
	}

	/**
	 * A unit typed again to the record it had leaves the store's as it is (`RecordedQueryKind.write`): an older revision holds while
	 * a newer one would.
	 */
	override function sameStored(before:compiler.query.RecordedQueryKind.RecordedResult,
			after:compiler.query.RecordedQueryKind.RecordedResult):Bool {
		var was:UnitReads = cast before, now:UnitReads = cast after;
		return was.sameReads(now);
	}

	/** Which units may have read a fact, by the module whose state holds them (`unitGroups`). */
	final unitReaders = new compiler.query.ReadFilter();

	/** Reverse edges for `FactAspect.Unit` reads (target unit -> reader units), so unit-to-unit propagation avoids bloom scans. */
	final unitDepReaders:Map<Int, Array<Int>> = [];

	/**
	 * Skipping a stored module can drop a generated body without changing a declaration.
	 * Mark the missing units so their recorded readers request them again.
	 */
	public function invalidateMissingUnits(skipped:Map<String, Bool>, generated:String->Bool):Void {
		ensureLoaded();
		for (id in unitDepReaders.keys()) {
			var record = unitRecord(id);
			if (record != null && skipped.exists(record.module) && generated(names[id]))
				changed(id);
		}
	}

	function indexUnitReads(reader:Int, reads:Array<Int>):Void
		for (read in reads)
			if (aspects[read] == (FactAspect.Unit:Int)) {
				var list = unitDepReaders.get(read);
				if (list == null)
					unitDepReaders.set(read, [reader]);
				else if (list.indexOf(reader) < 0)
					list.push(reader);
			}

	var unitGroups:Map<String, Int> = [];
	var unitGroupCount = 0;

	function unitGroup(module:String):Int {
		var known = unitGroups.get(module);
		if (known == null) {
			known = unitGroupCount++;
			unitGroups.set(module, known);
		}
		return known;
	}

	/** Builds the filters of what units read again once they took many more reads than they were built for (`ReadFilter.full`). */
	function refreshReaders():Void
		if (unitReaders.full)
			unitReaders.rebuild(names.length, visit -> forEachResult((key, result) -> {
				var reads:UnitReads = cast result;
				visit(unitGroup(reads.module), key, reads.reads);
			}));

	/**
	 * The units that may have read a fact that changed after point `since` (`changeCount`), themselves or through what they read (a
	 * unit reading another), in fact order: among them is every unit `firstChanged` finds changed, if each was current at `since`
	 * or typed after. Null when the changes that far back are no longer known.
	 */
	public function unitsReading(since:Int):Null<Array<Int>> {
		var changes = changesSince(since);
		if (changes == null)
			return null;
		var changed:Map<Int, Bool> = [for (id in changes) id => true],
			found:Map<Int, Bool> = [],
			nonUnitChanges:Array<Int> = [],
			unitQueue:Array<Int> = [];
		for (id in changes)
			if (aspects[id] == (FactAspect.Unit:Int))
				unitQueue.push(id);
			else
				nonUnitChanges.push(id);
		// Unit-only changes use the exact reverse edges below and never consult the filters.
		if (nonUnitChanges.length > 0) {
			refreshReaders();
			for (group in 0...unitReaders.groups) {
				var hit = false;
				for (id in nonUnitChanges)
					if (unitReaders.mayRead(group, id)) {
						hit = true;
						break;
					}
				if (hit)
					for (unit in unitReaders.membersOf(group)) {
						var record = unitRecord(unit);
						if (found.exists(unit) || record == null)
							continue;
						if (!readsAny(record.reads, changed))
							continue;
						found.set(unit, true);
						if (!changed.exists(unit)) {
							changed.set(unit, true);
							unitQueue.push(unit);
						}
					}
			}
		}
		// A unit that read a change changed itself, for the units that read it: walk exact unit-to-unit edges.
		var unitIndex = 0;
		while (unitIndex < unitQueue.length) {
			var list = unitDepReaders.get(unitQueue[unitIndex++]);
			if (list == null)
				continue;
			for (unit in list) {
				var record = unitRecord(unit);
				if (found.exists(unit) || record == null)
					continue;
				if (!readsAny(record.reads, changed))
					continue;
				found.set(unit, true);
				if (!changed.exists(unit)) {
					changed.set(unit, true);
					unitQueue.push(unit);
				}
			}
		}
		var units = [for (unit in found.keys()) unit];
		units.sort((left, right) -> left - right);
		return units;
	}

	static function readsAny(reads:Array<Int>, keys:Map<Int, Bool>):Bool {
		for (read in reads)
			if (keys.exists(read))
				return true;
		return false;
	}

	/**
	 * The modules whose state holds a unit whose record the build in progress wrote or removed, before or after: where a unit came,
	 * went or was typed again.
	 */
	public function modulesWrittenInBuild(into:Map<String, Bool>):Void
		forEachOpenWrite((id, before) -> {
			var was:Null<UnitReads> = cast before, now = unitRecord(id);
			if (was != null)
				into.set(was.module, true);
			if (now != null)
				into.set(now.module, true);
		});

	/** Drops the record of unit fact `id`, whose unit is gone, in the build's transaction. */
	public function removeUnit(id:Int):Void
		write(id, null);

	/** What unit fact `id` read when it was last typed, or null when no unit with a record has that fact. */
	public inline function unitRecord(id:Int):Null<UnitReads>
		return id < 0 ? null : cast result(id);

	override function ownChange(key:Int):Int
		return printChangedAt[key];

	/**
	 * A unit's reads are its record's; a unit without one (a generic body typed for its errors alone) gives its readers nothing: a
	 * reader of a unit always reads the declaration it is typed from too, whose own facts change when it is edited or removed.
	 */
	override function readsOf(key:Int):Null<Array<Int>>
		return aspects[key] != (FactAspect.Unit:Int) ? dependencies[key] : super.readsOf(key);

	/** What a declaration names goes through only the types it expands, and the kinds of the others; what a unit read counts whatever it is. */
	override function partialChange(source:Int, target:Int):Int
		return aspects[source] != (FactAspect.Unit:Int) && aspects[target] == (FactAspect.Shape:Int)
			&& !isExpanded(target) ? kindChangedAt[target] : -1;

	/**
	 * A fact of `record` that changed after it was typed, for the invalidation report: one that changed itself when there is one,
	 * else one that goes through a change; -1 when the unit is current. The facts that go through each other (an inferred
	 * declaration that reads another that reads it) get the latest change of all of them.
	 */
	public function firstChanged(record:UnitReads):Int {
		ensureLoaded();
		var through = -1;
		for (fact in record.reads)
			if (printChangedAt[fact] > record.revision)
				return fact;
			else if (through < 0 && latestChange(fact) > record.revision)
				through = fact;
		return through;
	}

	override function changedSince(since:Int):Bool {
		if (pendingDatabase != null)
			return false;
		for (id in 0...stateChangedAt.length)
			if (stateChangedAt[id] > since)
				return true;
		for (at in printsChangedAt)
			if (at > since)
				return true;
		return writtenSince(since) || printsRemoved.iterator().hasNext();
	}

	/**
	 * Writes every fact's name, then each fact whose print, kind, dependencies or expansion changed after revision `since`, then
	 * the prints of the modules whose declarations changed after it, and the modules whose prints were dropped, then the units'
	 * records set, dropped or undone after it (all of them for a whole store, `RecordedQueryKind.storedSince`): a restarted session
	 * keeps a unit a store restores (`compiler.modules.StoredModules`) until what its record read changes, as the session it
	 * restarts from would have.
	 */
	override function save(output:compiler.query.QueryStore.QueryStoreWriter, since:Int):Void {
		var identity = keyIdentity;
		if (identity == null)
			return;
		output.int(names.length);
		for (id in 0...names.length)
			identity.write(id, output);
		var written = [for (id in 0...names.length) if (stateChangedAt[id] > since) id];
		output.int(written.length);
		for (id in written) {
			output.int(id);
			output.int(printChangedAt[id]);
			output.int(kindChangedAt[id]);
			output.int(stateChangedAt[id]);
			output.int(isExpanded(id) ? 1 : 0);
			var through = dependencies[id];
			output.int(through == null ? -1 : through.length);
			if (through != null)
				output.ints(through, 0, through.length);
		}
		var modules = [for (module => at in printsChangedAt) if (at > since) module];
		modules.sort(Reflect.compare);
		output.int(modules.length);
		for (module in modules) {
			var modulePrints = prints.get(module);
			if (modulePrints == null)
				throw new compiler.core.InternalError("prints changed for a module without prints: " + module);
			output.text(module);
			output.int(printsChangedAt.get(module) ?? 0);
			output.int(modulePrints.keys.length);
			output.ints(modulePrints.keys, 0, modulePrints.keys.length);
			output.ints(modulePrints.tags, 0, modulePrints.tags.length);
			output.ints(modulePrints.lanes, 0, modulePrints.lanes.length);
		}
		var removed = [for (module in printsRemoved.keys()) module];
		removed.sort(Reflect.compare);
		output.int(removed.length);
		for (module in removed)
			output.text(module);
		printsRemoved.clear();
		var records = storedSince(since);
		output.count(records.length);
		for (id in records) {
			output.int(id);
			var record = unitRecord(id);
			output.flag(record != null);
			if (record == null)
				continue;
			output.int(record.revision);
			output.text(record.module);
			output.count(record.reads.length);
			output.ints(record.reads, 0, record.reads.length);
			var specializations = record.specializations;
			output.flag(specializations != null);
			if (specializations != null) {
				output.count(specializations.length);
				output.ints(specializations, 0, specializations.length);
			}
			output.flag(record.standalone);
		}
	}

	/** By the fact the segment being loaded held, its id in this process. */
	var loadedIds:Array<Int> = [];

	override function loadKeys(input:compiler.query.QueryStore.QueryStoreReader):Void {
		var identity = keyIdentity;
		if (identity == null)
			throw new compiler.core.InternalError("the declaration facts are not persisted");
		var count = input.int();
		if (count < 0 || count > compiler.query.QueryKind.QueryRead.KEY_MASK + 1)
			throw new compiler.core.InternalError("invalid fact count in query store");
		// The first segment establishes the fact IDs. Later segments reuse most of them.
		if (names.length == 0) {
			aspects.reserve(count);
			names.reserve(count);
			printChangedAt.reserve(count);
			kindChangedAt.reserve(count);
			dependencies.reserve(count);
			stateChangedAt.reserve(count);
		}
		var result:Array<Int> = [];
		result.resize(count);
		for (i in 0...count)
			result[i] = readFact(input);
		loadedIds = result;
		loadedMemosAt = input.tell();
	}

	override function captureKeyState():compiler.query.QueryKind.QueryKeyState
		return new compiler.query.QueryKind.QueryKeyState(loadedIds, loadedMemosAt, [], 0);

	override function restoreKeyState(state:compiler.query.QueryKind.QueryKeyState):Void {
		loadedIds = state.keys;
		loadedMemosAt = state.memosAt;
	}

	override function loadedRead(saved:Int):Int
		return saved >= 0 && saved < loadedIds.length ? loadedIds[saved] : -1;

	override function loadMemos(input:compiler.query.QueryStore.QueryStoreReader,
			load:compiler.query.QueryStore.QueryStoreLoad):Void {
		input.seek(loadedMemosAt);
		for (_ in 0...input.int()) {
			var id = loadedFact(input.int());
			printChangedAt[id] = input.int();
			kindChangedAt[id] = input.int();
			var at = input.int();
			if (input.int() != 0)
				rawMarkExpanded(id);
			stateChangedAt[id] = at;
			var count = input.int();
			dependencies[id] = count < 0 ? null : [for (_ in 0...count) loadedFact(input.int())];
		}
		for (_ in 0...input.int()) {
			var module = input.text(), at = input.int(), count = input.int();
			var translated:Array<Int> = [];
			translated.resize(count);
			var sorted = true, prevKey = -1;
			for (i in 0...count) {
				var rawKey = input.int();
				var t = loadedFact(rawKey >> 2) * 4 + (rawKey & 3);
				if (t < prevKey)
					sorted = false;
				prevKey = t;
				translated[i] = t;
			}
			var tags:Array<Int> = [];
			tags.resize(count);
			for (i in 0...count)
				tags[i] = input.int();
			var laneCount = count * 4;
			var lanes:Array<Int> = [];
			lanes.resize(laneCount);
			for (i in 0...laneCount)
				lanes[i] = input.int();
			var modulePrints = if (sorted) {
				new compiler.semantic.DeclarationPrints.ModulePrints(translated, tags, lanes);
			} else {
				// The facts have other ids in this process: the keys are translated and sorted again.
				var order = [for (entry in 0...count) entry];
				order.sort((left, right) -> translated[left] - translated[right]);
				new compiler.semantic.DeclarationPrints.ModulePrints([for (entry in order) translated[entry]],
					[for (entry in order) tags[entry]],
					[for (entry in order) for (lane in 0...4) lanes[entry * 4 + lane]]);
			};
			prints.set(module, modulePrints);
			printsChangedAt.set(module, at);
		}
		for (_ in 0...input.int()) {
			var module = input.text();
			prints.remove(module);
			printsChangedAt.remove(module);
		}
		// A record one of whose reads this process does not have cannot say when the unit changes: the unit is typed again.
		for (_ in 0...input.count()) {
			var id = loadedFact(input.int());
			if (!input.flag()) {
				dropLoadedRecord(id);
				continue;
			}
			var revision = input.int(), module = input.text(), known = true;
			var readCount = input.count();
			var reads:Array<Int> = [];
			reads.resize(readCount);
			for (r in 0...readCount) {
				var read = load.read(input.int());
				if (read < 0)
					known = false;
				reads[r] = read;
			}
			var specializations:Null<Array<Int>> = null;
			if (input.flag()) {
				var specCount = input.count();
				var specs:Array<Int> = [];
				specs.resize(specCount);
				for (s in 0...specCount)
					specs[s] = loadedFact(input.int());
				specializations = specs;
			}
			var standalone = input.flag();
			if (!known) {
				dropLoadedRecord(id);
				continue;
			}
			var record = new UnitReads(revision, reads, module, specializations, standalone);
			unitReaders.add(unitGroup(module), id, reads, false);
			indexUnitReads(id, reads);
			restoreResult(id, record);
		}
	}

	function dropLoadedRecord(id:Int):Void
		if (unitRecord(id) != null)
			restoreResult(id, null);

	function loadedFact(saved:Int):Int {
		var id = loadedRead(saved);
		if (id < 0)
			throw new compiler.core.InternalError("a fact the query store names is not loaded");
		return id;
	}

	override function endSegment():Void
		loadedIds = [];

	/** Calls `each` with every fact of `aspect` named so far. */
	public function forEach(aspect:FactAspect, each:(id:Int, name:String) -> Void):Void {
		ensureLoaded();
		for (name => id in ids[aspect])
			each(id, name);
	}

	/** How many facts the table holds. */
	public function size():Int {
		ensureLoaded();
		return names.length;
	}
}
