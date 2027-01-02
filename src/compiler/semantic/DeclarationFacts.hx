package compiler.semantic;

import compiler.core.ColdIntPool;
import compiler.core.IntColumn;
import compiler.core.NameIndex;
import compiler.core.QualifiedName;
import compiler.query.NarrowColumn;
import compiler.semantic.GenericSpecializationRegistry.GenericSpecializationRequest;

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

	/**
	 * What kind of declaration a type's name is (an interface, a class, an enum, ...), which decides how a type naming it is held: what
	 * a declaration that names the type goes through (`DeclarationFacts.setDependencies`). A typedef's or an abstract's goes through its
	 * `Shape` too, as naming one expands it; another kind's readers read what they use of it themselves.
	 */
	var TypeKind = 13;

	/** One class field, including its access rules and declared type. A missing field is a dependency too. */
	var ClassField = 14;

	/** The members that can decide how a generic class holds its type parameters (`GenericOwnerMembers`). */
	var GenericMembers = 15;

	/** Body inputs to generic representation and call decisions, independent of source positions. */
	var OwnerBody = 16;

	/**
	 * A type declaration's place in its file and its text there: what code placed at the declaration holds of positions (a
	 * generated helper's span and its members' spans), apart from the rest of the file. Under a file's path: where its default
	 * arguments are (`DeclarationPrints.defaultPlaces`).
	 */
	var Location = 17;
}

/**
 * What one typed unit read, and the revision it was typed at: a `Unit` fact's result in the session's database
 * (`DeclarationFacts.recordUnit`).
 */
class UnitReads extends compiler.query.RecordedQueryKind.RecordedResult {
	/** The module whose state holds what the unit was typed to (its typed body, for a function). */
	public final module:String;

	/**
	 * Bit 0: `standalone`. Bits 1..31: `0` when `specializations` is null, else `specializationCount + 1`.
	 * Specializations are stored immediately after `reads` in the same `readsChunk` slice (`[readsStart + readsCount ..]`).
	 */
	var specsMeta:Int;

	/** Replay input for a supported generic specialization, persisted with the reads that validate it. */
	public final request:Null<GenericSpecializationRequest>;

	public function new(revision:Int, reads:Array<Int>, module:String, ?specializations:Array<Int>,
			standalone:Bool = false, ?request:GenericSpecializationRequest, ?pool:ColdIntPool) {
		super(revision, [], null);
		this.module = compiler.core.Symbol.SymbolTable.shared(module);
		this.request = request;
		var specCount = specializations == null ? -1 : specializations.length;
		this.specsMeta = (standalone ? 1 : 0) | ((specCount + 1) << 1);
		var readLen = reads.length, total = readLen + (specCount > 0 ? specCount : 0);
		if (total > 0) {
			if (pool != null) {
				pool.appendPair(reads, specializations);
				initSlice(pool.lastChunk, pool.lastStart, readLen);
			} else {
				var col = new IntColumn();
				col.resize(total);
				for (i in 0...readLen)
					col[i] = reads[i];
				if (specializations != null)
					for (i in 0...specCount)
						col[readLen + i] = specializations[i];
				initSlice(col, 0, readLen);
			}
		}
	}

	/** Creates a `UnitReads` at `revision` sharing `source`'s packed reads and specializations with zero copying. */
	public static function withRevision(revision:Int, source:UnitReads):UnitReads {
		var copy = new UnitReads(revision, [], source.module, null, false, source.request);
		copy.specsMeta = source.specsMeta;
		copy.initSlice(source.readsChunk, source.readsStart, source.readsCount);
		return copy;
	}

	/** Creates a `UnitReads` directly over an already-allocated `ColdIntPool` slice (used by `DeclarationFacts.loadMemos`). */
	public static function fromPoolSlice(revision:Int, chunk:Null<IntColumn>, start:Int, readCount:Int, specCount:Int,
			hasSpecs:Bool, module:String, standalone:Bool, request:Null<GenericSpecializationRequest>):UnitReads {
		var made = new UnitReads(revision, [], module, null, standalone, request);
		made.specsMeta = (standalone ? 1 : 0) | ((hasSpecs ? specCount + 1 : 0) << 1);
		if (chunk != null && (readCount > 0 || specCount > 0))
			made.initSlice(chunk, start, readCount);
		return made;
	}

	/**
	 * Whether typing the unit made nothing besides its function and the helpers it asked for (no lambda, generic owner, enum
	 * representation, key path or structure): a generated helper so made can be kept as it is while what it read holds.
	 */
	public var standalone(get, never):Bool;

	inline function get_standalone():Bool
		return (specsMeta & 1) != 0;

	/** Whether this unit has a non-null specializations list (possibly empty). */
	public var hasSpecializations(get, never):Bool;

	inline function get_hasSpecializations():Bool
		return (specsMeta >>> 1) > 0;

	/** Number of generic specializations this unit asks for (0 when `hasSpecializations` is false). */
	public var specializationCount(get, never):Int;

	inline function get_specializationCount():Int {
		var encoded = specsMeta >>> 1;
		return encoded > 0 ? encoded - 1 : 0;
	}

	/** Specialization fact id at `index` (`0 <= index < specializationCount`). */
	public inline function specializationAt(index:Int):Int
		return (cast readsChunk:IntColumn)[readsStart + readsCount + index];

	/** Writes the specializations slice to `output`. */
	public function writeSpecializations(output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var count = specializationCount, chunk = readsChunk;
		if (chunk != null && count > 0)
			output.column(chunk, readsStart + readsCount, count);
	}

	override function packedLength():Int
		return readsCount + specializationCount;

	/**
	 * Whether `other` records what this does but its revision: the same reads, module, specializations and kind. Reads and
	 * specializations are sets: a process that numbers the facts otherwise lists them in another order.
	 */
	public function sameReads(other:UnitReads):Bool
		return module == other.module && standalone == other.standalone && sameReadsAs(other)
			&& compiler.query.RecordedQueryKind.RecordedResult.sameSliceSet(readsChunk, readsStart + readsCount,
			specializationCount, other.readsChunk, other.readsStart + other.readsCount, other.specializationCount);
}

/** A specialization whose body went with a stored module the build skipped (`DeclarationFacts.invalidateMissingUnits`). */
final class LostUnit {
	public final record:UnitReads;

	/** When the unit itself had last changed before it was lost, which marks it changed for its readers. */
	public final changedAt:Int;

	public function new(record:UnitReads, changedAt:Int) {
		this.record = record;
		this.changedAt = changedAt;
	}
}

/**
 * Where the last check of the units against what they read stood (`SemanticAssembly`): a value of the session's database
 * (`compiler.compilation.SessionScope.unitCheck`), written in the transaction of the build that checked, so that it goes with the
 * units' records it vouches for. A build not taken undoes both; a state the session returns to has the check its records had.
 */
final class UnitCheck {
	/**
	 * The point in the facts' changes the check was brought up to date with (`DeclarationFacts.changePoint`): each unit of
	 * `modules` was current then or typed after, so only a fact changed since can have changed one (`DeclarationFacts.unitsReading`).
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
 * The prints each module's declarations gave their facts are a written kind of the same database (`prints`), set in the build's
 * transaction with the units. The revisions the facts changed at only move forward: a build that fails after moving one leaves it
 * moved, so the units typed before are typed again. The copies of the session state share the table, as they share the IR facts.
 */
class DeclarationFacts extends compiler.query.RecordedQueryKind {
	public static inline final KIND_CLASSES = "classes";
	public static inline final KIND_ENUMS = "enums";
	/** Enum declarations and their constructors, excluding methods. */
	public static inline final KIND_ENUM_SHAPES = "enum-shapes";
	public static inline final KIND_ABSTRACTS = "abstracts";
	public static inline final KIND_ENUM_ABSTRACTS = "enum-abstracts";
	public static inline final KIND_INTERFACES = "interfaces";
	public static inline final KIND_ALIASES = "aliases";

	/** The typedefs with `@:using`, whose extensions every value of the types they name takes (`StaticExtensions`). */
	public static inline final KIND_EXTENDED_ALIASES = "extended-aliases";

	/**
	 * Which fields have accessors, by name over every class (a `get`, `set` or `dynamic` access), and which functions are named
	 * as setters (`set_`): what purity inference asks of a field it reads or writes (`PurityInference`).
	 */
	public static inline final KIND_ACCESSORS = "accessors";

	/**
	 * The kind of what can override a method named `method`: the instance methods of that name of every class with a base, whether
	 * they are written `override` or not (the bases are `KIND_CLASSES`).
	 */
	public static inline function overridesOf(method:String):String
		return "overrides:" + method;

	/** The revision of the build in progress: the database's. */
	public var revision(get, never):Int;

	inline function get_revision():Int
		return database.revision;

	/**
	 * The revision the build in progress started at (`beginBuild`): what changed at it or later changed in this build, as a build
	 * moves the revision on as it goes (`changePoint`).
	 */
	public var buildRevision(get, never):Int;

	inline function get_buildRevision():Int
		return database.buildRevision;

	public static inline final ASPECT_COUNT = (FactAspect.Location:Int) + 1;

	/**
	 * The names facts have, each once and numbered: a declaration's facts of its several aspects share its name. By name, the fact of
	 * it made last; by fact, its name and the fact of the same name made before it (0 for none, else its id plus 1).
	 */
	var nameNumbers = new FactNames();

	var texts(get, never):Array<String>;

	inline function get_texts():Array<String>
		return nameNumbers.texts;

	var newest = new IntColumn();
	var named = new NarrowColumn();
	var older = new NarrowColumn();

	/** Dense row index per `SymbolId` (`-1` if none), and flat `row * ASPECT_COUNT + aspect` fact-id cache (`-1` if unset). */
	var symbolRows:Array<Int> = [];
	var aspectRows:Array<Int> = [];
	var symbolRowCount = 0;

	/** Separate dense row table for owner symbols that look up member facts, avoiding 18 null slots on non-owner symbols. */
	var memberSymbolRows:Array<Int> = [];
	var memberRows:Array<Null<Map<String, Int>>> = [];
	var memberRowCount = 0;

	/** By aspect, owner and member, the ids of the facts of `owner.member`: the lookups that name a member do not build its name. */
	var memberIds:Array<Map<String, Map<String, Int>>> = [for (_ in 0...ASPECT_COUNT) []];

	var aspects = new NarrowColumn();
	var printChangedAt = new NarrowColumn();

	/** By fact, the encoded handle in `throughPool` plus 1 (0 for none/empty), and length plus 1 (0 for null, 1 for empty). */
	var throughAt = new NarrowColumn();

	var throughLen = new NarrowColumn();

	final throughPool = new ColdIntPool();

	/** By fact, the revision its print or dependencies last changed at: what a store's next segment writes. */
	var stateChangedAt = new NarrowColumn();

	/** By module, the prints its declarations last gave their facts (`DeclarationPrints`), a written kind of the same database. */
	public final prints:compiler.semantic.DeclarationPrints.ModulePrintTables;

	/** Registers the table as `database`'s first kind, so that a fact's id is its read, and the modules' prints after it. */
	public function new(database:compiler.query.QueryDatabase) {
		super("fact", database);
		prints = new compiler.semantic.DeclarationPrints.ModulePrintTables(database, this);
		database.register(this, Decides);
		if (index != 0)
			throw new compiler.core.InternalError("the declaration facts must be their database's first kind");
		keyIdentity = new compiler.query.QueryStore.QueryKeyIdentity(writeFact, readFact);
		prints.register();
	}

	/** What the store's last segment lacks of the facts' names (`save`). */
	final storedKeys = new compiler.query.StoredKeys();

	override function supportsLazyLoad():Bool
		return true;

	override function keysFollowEarlierSegments():Bool
		return true;

	/** A fact in a store: its aspect, then its name, which the facts of every aspect of one declaration share. */
	function writeFact(id:Int, output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(aspects[id]);
		output.text(nameOf(id));
	}

	function readFact(input:compiler.query.QueryStore.QueryStoreReader):Int {
		var aspect = input.int(), name = input.text();
		if (aspect < 0 || aspect >= ASPECT_COUNT)
			return -1;
		return rawId(cast aspect, name);
	}

	/**
	 * Forgets every fact, for a compile that keeps no session once its typing is done: only a next build's invalidation reads
	 * them. The revision stays, so a fact named again is new.
	 */
	public function clear():Void {
		cancelPendingLoad();
		storedKeys.forget();
		nameNumbers = new FactNames();
		newest = new IntColumn();
		named = new NarrowColumn();
		older = new NarrowColumn();
		symbolRows = [];
		aspectRows = [];
		symbolRowCount = 0;
		memberSymbolRows = [];
		memberRows = [];
		memberRowCount = 0;
		memberIds = [for (_ in 0...ASPECT_COUNT) []];
		aspects = new NarrowColumn();
		printChangedAt = new NarrowColumn();
		throughAt = new NarrowColumn();
		throughLen = new NarrowColumn();
		throughPool.clear();
		stateChangedAt = new NarrowColumn();
		prints.clear();
		clearKeys();
		// A point taken before is older than every change from here on, none of which is logged against it.
		logFloor = revision;
		changeLog = [];
		changeRevisions = [];
		unitGroups = [];
		unitGroupCount = 0;
		ownerDecisionsVersion++;
	}

	/** A one-shot check follows unit edges for pruning, but never looks up readers of a changed fact. */
	public var tracksIncremental(default, null) = true;

	/** Starts a build, which checks its reuse or not: facts changed from here on change at the new revision. */
	public function beginBuild(checkReuse:Bool, keepSession:Bool = true):Int {
		tracksIncremental = keepSession || checkReuse;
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
		declarationsChangedAt = revision;

	/**
	 * Moves whenever what a generic owner is decided from may have changed (`TypeRepresentation.genericOwner`): a type's shape,
	 * kind, generic members, field/enum declaration, or a generic class's instance method signature or body (`ownerBodyChanged`).
	 * Non-generic class method/member edits leave it unchanged. The owners a type resolved to at one value are the owners it
	 * resolves to while the value stays (`ProgramTypeUses.register`).
	 */
	public var ownerDecisionsVersion(default, null) = 0;

	/** A body or generic-owner member an owner decision reads changed (`DeclarationPrints.OWNER_BODY`): owners may differ now. */
	public function ownerBodyChanged():Void
		ownerDecisionsVersion++;

	function declarationChanged(aspect:FactAspect, name:String):Void {
		declarationsChangedAt = revision;
		if (affectsOwnerDecisions(aspect, name))
			ownerDecisionsVersion++;
	}

	static function affectsOwnerDecisions(aspect:FactAspect, name:String):Bool
		return switch aspect {
			case Shape | TypeKind | GenericMembers | Case: true;
			case Kind: name != DeclarationPrints.KIND_FUNCTIONS && name != KIND_ACCESSORS
				&& !name.startsWith("overrides:");
			case Body | OwnerBody | Snapshot | Location | Purity | NoReturn | Unit | WireShape | WireAliases
				| Signature | Members | ClassField | Initializer: false;
		};

	static function declares(aspect:FactAspect):Bool
		return switch aspect {
			case Body | OwnerBody | Snapshot | Location | Purity | NoReturn | Unit: false;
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
				for (i in 0...ASPECT_COUNT)
					aspectRows[start + i] = -1;
			}
			aspectRows[row * ASPECT_COUNT + (aspect:Int)] = factId;
		}
		return factId;
	}

	function rawId(aspect:FactAspect, name:String):Int {
		var number = nameNumbers.find(name), made = aspects.length;
		if (number < 0) {
			name = compiler.core.Symbol.SymbolTable.shared(name);
			number = texts.length;
			texts.push(name);
			nameNumbers.add(name, number);
			newest.push(-1);
		} else {
			var known = factOf(aspect, number);
			if (known >= 0)
				return known;
		}
		aspects.push(aspect);
		named.push(number);
		older.push(newest[number] + 1);
		newest[number] = made;
		printChangedAt.push(0);
		throughAt.push(0);
		throughLen.push(0);
		stateChangedAt.push(0);
		return made;
	}

	/** The fact `aspect` of the name numbered `number`, or -1. */
	function factOf(aspect:FactAspect, number:Int):Int {
		var id = newest[number];
		while (id >= 0 && aspects[id] != (aspect:Int))
			id = older[id] - 1;
		return id;
	}

	/** The fact `aspect` of `name`, or -1, without loading what the store holds. */
	function known(aspect:FactAspect, name:String):Int {
		var number = nameNumbers.find(name);
		return number < 0 ? -1 : factOf(aspect, number);
	}

	inline function nameOf(id:Int):String
		return texts[named[id]];

	inline function hasThrough(id:Int):Bool
		return throughLen[id] > 0;

	inline function throughCount(id:Int):Int {
		var len = throughLen[id];
		return len > 0 ? len - 1 : 0;
	}

	function throughToArray(id:Int):Null<Array<Int>> {
		var encoded = throughLen[id];
		if (encoded == 0)
			return null;
		var count = encoded - 1;
		if (count == 0)
			return [];
		var handle = throughAt[id] - 1, out:Array<Int> = [];
		out.resize(count);
		var chunk = throughPool.chunkOf(handle), offset = ColdIntPool.offsetOf(handle);
		for (i in 0...count)
			out[i] = chunk[offset + i];
		return out;
	}

	function sameThrough(id:Int, through:Null<Array<Int>>):Bool {
		var encoded = throughLen[id];
		if (through == null)
			return encoded == 0;
		if (encoded == 0 || encoded - 1 != through.length)
			return false;
		var count = through.length;
		if (count == 0)
			return true;
		var handle = throughAt[id] - 1, chunk = throughPool.chunkOf(handle), offset = ColdIntPool.offsetOf(handle);
		for (i in 0...count)
			if (chunk[offset + i] != through[i])
				return false;
		return true;
	}

	function goThrough(id:Int, through:Null<Array<Int>>):Void {
		if (through == null) {
			throughAt[id] = 0;
			throughLen[id] = 0;
			return;
		}
		throughLen[id] = through.length + 1;
		if (through.length == 0) {
			throughAt[id] = 0;
			return;
		}
		throughPool.appendArray(through);
		throughAt[id] = throughPool.lastHandle + 1;
	}

	/**
	 * Drops the tables that only spare a lookup by name (`idBySymbol`, `memberId`), which the next builds fill again as they ask:
	 * for a server that waits (`CompilerSession.saveAndEvictDeferred`). The facts and their numbers stay.
	 */
	public function releaseLookups():Void {
		symbolRows = [];
		aspectRows = [];
		symbolRowCount = 0;
		memberSymbolRows = [];
		memberRows = [];
		memberRowCount = 0;
		memberIds = [for (_ in 0...ASPECT_COUNT) []];
	}

	override function releaseScratch():Void {
		super.releaseScratch();
		for (column in [named, older, aspects, throughAt, throughLen, printChangedAt, stateChangedAt])
			column.narrow();
		newest.keepCold();
		throughPool.keepCold();
		nameNumbers.keepCold();
		prints.keepCold();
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
		if (symInt >= 0 && symInt < memberSymbolRows.length) {
			var row = memberSymbolRows[symInt];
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
			if (symInt >= memberSymbolRows.length) {
				var oldLen = memberSymbolRows.length;
				memberSymbolRows.resize(symInt + 1);
				for (i in oldLen...memberSymbolRows.length)
					memberSymbolRows[i] = -1;
			}
			var row = memberSymbolRows[symInt];
			if (row < 0) {
				row = memberRowCount++;
				memberSymbolRows[symInt] = row;
				memberRows.resize(memberRows.length + ASPECT_COUNT);
			}
			memberRows[row * ASPECT_COUNT + (aspect:Int)] = memberIds[aspect].get(ownerName);
		}
		return factId;
	}

	/** Read-only `SymbolId`-indexed lookup matching `indexedMember(aspect, owner.name(), member)` for parallel workers. */
	public function indexedMemberBySymbol(aspect:FactAspect, owner:compiler.core.Symbol.SymbolId, member:String):Int {
		var symInt = owner.toInt();
		if (symInt >= 0 && symInt < memberSymbolRows.length) {
			var row = memberSymbolRows[symInt];
			if (row >= 0) {
				var members = memberRows[row * ASPECT_COUNT + (aspect:Int)];
				if (members != null) {
					var known = members.get(member);
					if (known != null)
						return known;
				}
			}
		}
		return indexedMember(aspect, owner.name(), member);
	}

	/** How many facts have been interned so far (strictly read-only after `ensureLoaded`). */
	public inline function factCount():Int
		return aspects.length;

	/**
	 * Probe only the split member index. Facts interned by full name or loaded from the store
	 * may be absent here. Workers resolve a miss by full name through their own recorder.
	 */
	public function indexedMember(aspect:FactAspect, owner:String, member:String):Int {
		var members = memberIds[aspect].get(owner);
		return members == null ? -1 : (members.get(member) ?? -1);
	}

	/** The fact `aspect` of `name`, or -1 when nothing named it yet: nothing read it, so nothing needs to see it change. */
	public function existing(aspect:FactAspect, name:String):Int {
		ensureLoaded();
		return known(aspect, name);
	}

	public inline function aspect(id:Int):FactAspect {
		ensureLoaded();
		return cast aspects[id];
	}

	public inline function name(id:Int):String {
		ensureLoaded();
		return nameOf(id);
	}

	public inline function changedRevision(id:Int):Int {
		ensureLoaded();
		return printChangedAt[id];
	}

	/** Records that fact `id`'s print changed in this build. */
	public function changed(id:Int):Void {
		placed(id);
		var aspect:FactAspect = cast aspects[id];
		if (declares(aspect))
			declarationChanged(aspect, nameOf(id));
	}

	/** Whether fact `id`'s print changed after revision `since`. */
	public function changedAfter(id:Int, since:Int):Bool {
		ensureLoaded();
		return id >= 0 && id < printChangedAt.length && printChangedAt[id] > since;
	}

	/**
	 * Records that what fact `id` stands for is at other lines in this build and is otherwise the same: what reads it is made again,
	 * as its code names those lines, but no declaration changed.
	 */
	public function placed(id:Int):Void {
		ensureLoaded();
		logChange(id);
		printChangedAt[id] = revision;
		stateChangedAt[id] = revision;
		lastChange = revision;
	}

	// Each change of a fact's print or kind, in order, with the revision it was made at: what changed after a point
	// (`changePoint`), found without walking every fact. The oldest are dropped; a point before `logFloor` may have lost some.
	var changeLog:Array<Int> = [];
	var changeRevisions:Array<Int> = [];
	var logFloor = 0;

	/** The revision of the last point taken (`changePoint`): a change logged in it starts a revision first. */
	var pointAt = 0;

	static inline final LOG_LIMIT = 4096;

	function logChange(id:Int):Void {
		movedInBuild++;
		// After the point, as the readers of the log take it (`changePoint`): a build that changes nothing after one moves no revision.
		if (revision == pointAt)
			database.advance();
		if (changeLog.length >= LOG_LIMIT) {
			var dropped = LOG_LIMIT >> 1;
			if (changeRevisions[dropped - 1] > logFloor)
				logFloor = changeRevisions[dropped - 1];
			for (index in dropped...changeLog.length) {
				changeLog[index - dropped] = changeLog[index];
				changeRevisions[index - dropped] = changeRevisions[index];
			}
			changeLog.resize(changeLog.length - dropped);
			changeRevisions.resize(changeLog.length);
		}
		changeLog.push(id);
		changeRevisions.push(revision);
	}

	/**
	 * A point in the facts' changes, which `changesSince` takes: the revision under way, at or before which every change logged so
	 * far was made. A change logged after it in the same revision starts a revision of the database's first
	 * (`QueryDatabase.advance`, `logChange`), so the changes the same build makes after the point are after it.
	 */
	public function changePoint():Int {
		pointAt = revision;
		return pointAt;
	}

	/**
	 * The facts that changed after point `since` (`changePoint`), each once, with every fact that goes through one of them
	 * (`setDependencies`); null when the changes that far back are no longer known. A type's kind counts as going through its shape
	 * here whatever the type is, so a declaration naming a type whose shape changed is among them: what reads these lists (the purity
	 * inference's held classes) takes a declaration naming a type as reading the type.
	 */
	public function changesSince(since:Int):Null<Array<Int>> {
		ensureLoaded();
		if (since < logFloor)
			return null;
		var first = changeLog.length;
		while (first > 0 && changeRevisions[first - 1] > since)
			first--;
		var seen:Map<Int, Bool> = [], found:Array<Int> = [], through = false;
		for (index in first...changeLog.length) {
			var id = changeLog[index];
			if (seen.exists(id))
				continue;
			seen.set(id, true);
			found.push(id);
			var aspect:FactAspect = cast aspects[id];
			if (aspect == Shape || aspect == Signature || aspect == Members || aspect == TypeKind)
				through = true;
		}
		for (index in 0...found.length) {
			var id = found[index];
			if (aspects[id] != (FactAspect.Shape:Int))
				continue;
			var kind = factOf(FactAspect.TypeKind, named[id]);
			if (kind >= 0 && !seen.exists(kind)) {
				seen.set(kind, true);
				found.push(kind);
			}
		}
		if (!through)
			return found;
		// Propagate through shapes, signatures, members and kinds via a reverse-dependency BFS instead of repeated full scans.
		var reverse:Array<Null<Array<Int>>> = [];
		reverse.resize(throughAt.length);
		for (id in 0...throughAt.length) {
			if (aspects[id] == (FactAspect.Unit:Int))
				continue;
			var count = throughCount(id);
			if (count == 0)
				continue;
			var handle = throughAt[id] - 1, chunk = throughPool.chunkOf(handle), offset = ColdIntPool.offsetOf(handle);
			for (i in 0...count) {
				var target = chunk[offset + i];
				if (target < 0 || target >= reverse.length)
					continue;
				var readers = reverse[target];
				if (readers == null) {
					readers = [];
					reverse[target] = readers;
				}
				readers.push(id);
			}
		}
		var head = 0;
		while (head < found.length) {
			var current = found[head++];
			if (current < 0 || current >= reverse.length)
				continue;
			var readers = reverse[current];
			if (readers == null)
				continue;
			for (reader in readers) {
				if (seen.exists(reader))
					continue;
				seen.set(reader, true);
				found.push(reader);
			}
		}
		return found;
	}

	var lastChange = 0;

	/** Whether any fact changed in this build. */
	public inline function changedInBuild():Bool
		return lastChange >= buildRevision;

	/**
	 * The facts that fact `id`'s meaning goes through (the kinds of the types a signature names, `FactAspect.TypeKind`, which go
	 * through the shapes of the typedefs and abstracts among them); null for none.
	 */
	public function setDependencies(id:Int, through:Null<Array<Int>>):Void {
		ensureLoaded();
		if (!sameThrough(id, through))
			stateChangedAt[id] = revision;
		goThrough(id, through);
	}

	/** The facts fact `id` goes through, as `setDependencies` gave them; null for none. */
	public inline function dependenciesOf(id:Int):Null<Array<Int>> {
		ensureLoaded();
		return throughToArray(id);
	}

	/** A whole member list already covers each field lookup, including misses. A restarted
	 * specialization may perform extra lookups as it restores method demands. Keep the same
	 * dependency set regardless of which of those lookups hit the cache. */
	public function withoutCoveredFields(reads:Array<Int>):Array<Int> {
		var members = false, fields = false;
		for (id in reads) {
			if (aspects[id] == (FactAspect.Members:Int))
				members = true;
			if (aspects[id] == (FactAspect.ClassField:Int))
				fields = true;
			if (members && fields)
				break;
		}
		if (!members || !fields)
			return reads;
		var kept:Null<Array<Int>> = null;
		for (index in 0...reads.length) {
			var id = reads[index];
			if (aspects[id] == (FactAspect.ClassField:Int)) {
				var name = nameOf(id), owner = QualifiedName.parentOrEmpty(name);
				var all = known(FactAspect.Members, owner);
				if (all >= 0 && reads.contains(all)) {
					if (kept == null)
						kept = reads.slice(0, index);
					continue;
				}
			}
			if (kept != null)
				kept.push(id);
		}
		return kept ?? reads;
	}

	/** Constructs a `UnitReads` directly into this table's cold-movable integer pool (avoiding a temporary `IntColumn`). */
	public function makeUnitReads(revision:Int, reads:Array<Int>, module:String, ?specializations:Array<Int>,
			standalone:Bool = false, ?request:GenericSpecializationRequest):UnitReads
		return new UnitReads(revision, reads, module, specializations, standalone, request, readPool);

	/** Records what unit fact `id` read when this build typed it, in the build's transaction. */
	public function recordUnit(id:Int, reads:UnitReads):Void {
		var before = unitRecord(id);
		write(id, reads);
		// A unit typed again can now read a fact that changed before this build's unit check (for instance a new enum in the same
		// module scanned during unqualified lookup), raising `latestChange(id)` without moving `printChangedAt[id]`. Logging `id`
		// lets the next `unitsReading` visit units that read `id`. A unit with no prior record (`before == null`) cannot have been
		// read by an earlier build's units, so skip logging it (which on a cold build would overflow `changeLog`).
		if (before != null && !before.sameReadsAs(reads))
			logChange(id);
	}

	/** A recheck can advance the validated revision without changing the read set. Keep the
	 * older revision only while it still covers the inputs. Otherwise a restart can invalidate
	 * a producer while its more recently checked caller stays current. */
	override function sameStored(before:compiler.query.RecordedQueryKind.RecordedResult,
			after:compiler.query.RecordedQueryKind.RecordedResult):Bool {
		var was:UnitReads = cast before, now:UnitReads = cast after;
		return was.sameReads(now) && GenericSpecializationRegistry.sameRequest(was.request, now.request)
			&& (was.revision == now.revision || firstChanged(was) < 0);
	}

	/**
	 * Skipping a stored module can drop a generated body without changing a declaration.
	 * Mark the units `gone` answers for, by module and name, so their recorded readers request them again.
	 */
	public function invalidateMissingUnits(gone:(module:String, unit:String) -> Bool,
			missing:Map<Int, LostUnit>):Void {
		ensureLoaded();
		for (id in resultReaders.keys()) {
			var record = unitRecord(id);
			if (record != null && gone(record.module, nameOf(id))) {
				// The module's old code cannot be restored. Keep only the producer inputs and reads
				// for this check, even if the missing unit is removed before we visit its readers.
				if (record.request != null && printChangedAt[id] <= record.revision)
					missing.set(id, new LostUnit(record, printChangedAt[id]));
				changed(id);
			}
		}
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

	/** Units are indexed by the module whose state holds them (`unitGroups`). */
	override function readerGroup(result:compiler.query.RecordedQueryKind.RecordedResult):Int {
		if (!tracksIncremental)
			return -1;
		var unit:UnitReads = cast result;
		return unitGroup(unit.module);
	}

	/** Candidates may occur twice or have moved. Check the current record's module before using it. */
	public function unitCandidates(module:String):Array<Int> {
		ensureLoaded();
		var group = unitGroups.get(module);
		return group == null ? [] : readers.membersOf(group);
	}

	public function unitRecordsVersion(module:String):Int {
		ensureLoaded();
		var group = unitGroups.get(module);
		return group == null ? 0 : groupVersion(group);
	}

	/** A unit's readers are kept exactly: a unit that read a change changed itself, for the units that read it. */
	override function readsResult(key:Int):Bool
		return aspects[key] == (FactAspect.Unit:Int);

	override function keyLimit():Int
		return aspects.length;

	/**
	 * The units that may have read a fact that changed after point `since` (`changePoint`), themselves or through what they read (a
	 * unit reading another), in fact order: among them is every unit `firstChanged` finds changed, if each was current at `since`
	 * or typed after. Null when the changes that far back are no longer known.
	 */
	public function unitsReading(since:Int):Null<Array<Int>> {
		var changes = changesSince(since);
		return changes == null ? null : readersOf(changes);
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

	/**
	 * Drops what is kept of module `module`, whose file left the program, and of the types it declared, `types`, in the build's
	 * transaction: the records of the units its state held, and the lookups of the types' members (`memberId`), which find the
	 * facts again by their names. The facts stay: their numbers are the database's reads.
	 */
	public function forgetModule(module:String, types:Array<String>):Void {
		for (id in unitCandidates(module)) {
			var record = unitRecord(id);
			if (record != null && record.module == module)
				removeUnit(id);
		}
		for (name in types) {
			for (owners in memberIds)
				owners.remove(name);
			var symbol = compiler.core.Symbol.SymbolTable.intern(name).toInt(),
				row = symbol < memberSymbolRows.length ? memberSymbolRows[symbol] : -1;
			if (row >= 0)
				for (aspect in 0...ASPECT_COUNT)
					memberRows[row * ASPECT_COUNT + aspect] = null;
		}
	}

	/** What unit fact `id` read when it was last typed, or null when no unit with a record has that fact. */
	public inline function unitRecord(id:Int):Null<UnitReads>
		return id < 0 ? null : cast result(id);

	override function ownChange(key:Int):Int
		return printChangedAt[key];

	/**
	 * A unit's reads are its record's; a unit without one (a generic body typed for its errors alone) gives its readers nothing: a
	 * reader of a unit always reads the declaration it is typed from too, whose own facts change when it is edited or removed.
	 */
	override function pushReadsOf(key:Int, into:Array<Int>):Bool {
		if (aspects[key] != (FactAspect.Unit:Int)) {
			if (!hasThrough(key))
				return false;
			var count = throughCount(key);
			if (count > 0) {
				var handle = throughAt[key] - 1,
					chunk = throughPool.chunkOf(handle),
					offset = ColdIntPool.offsetOf(handle);
				for (i in 0...count)
					into.push(chunk[offset + i]);
			}
			return true;
		}
		return super.pushReadsOf(key, into);
	}

	/**
	 * A fact of `record` that changed after it was typed, for the invalidation report: one that changed itself when there is one,
	 * else one that goes through a change; -1 when the unit is current. The facts that go through each other (an inferred
	 * declaration that reads another that reads it) get the latest change of all of them. When supplied,
	 * `changes` collects every changed read so validating a caller needs no second scan.
	 */
	public function firstChanged(record:UnitReads, ?changes:Array<Int>):Int {
		ensureLoaded();
		var direct = -1, through = -1;
		for (i in 0...record.readCount) {
			var fact = record.readAt(i);
			if (printChangedAt[fact] > record.revision) {
				if (changes == null)
					return fact;
				if (direct < 0)
					direct = fact;
				changes.push(fact);
			} else if ((through < 0 || changes != null) && latestChange(fact) > record.revision) {
				if (through < 0)
					through = fact;
				if (changes != null)
					changes.push(fact);
			}
		}
		return direct < 0 ? through : direct;
	}

	/**
	 * Whether unit `id` is what it was at `since` although a fact it goes through changed: only the implementations of generic
	 * specializations did, its own or those of units it reads, whose requests are added to `pending`. A unit is judged from the
	 * asking caller's revision, not its own: one typed again since is not what that caller read. `seen` holds the units already
	 * asked about; units that read each other hold together, and one that does not hold fails the whole question.
	 */
	function holdsThroughRebuilds(id:Int, since:Int, missing:Map<Int, LostUnit>, seen:Map<Int, Bool>,
			pending:Array<GenericSpecializationRequest>):Bool {
		if (aspects[id] != (FactAspect.Unit:Int))
			return false;
		if (seen.exists(id))
			return true;
		seen.set(id, true);
		var name = nameOf(id), lost = missing.get(id), record = lost?.record ?? unitRecord(id);
		if (record == null || (lost?.changedAt ?? printChangedAt[id]) > since)
			return false;
		var implementation = -1;
		if (GeneratedNames.isSpecialization(name)) {
			// Only a closed request can be typed again without its caller, and only the original signature and body reads, even
			// after a restart, tell that nothing but the implementation changed.
			var request = record.request;
			if (request == null || GeneratedNames.inOwnerSpecialization(name))
				return false;
			var contract = existing(FactAspect.OwnerBody, request.origin);
			if (contract < 0 || printChangedAt[contract] == 0 || printChangedAt[contract] > since)
				return false;
			var signature = existing(FactAspect.Signature, request.origin);
			implementation = existing(FactAspect.Body, request.origin);
			if (implementation < 0 || signature < 0 || !record.containsRead(implementation)
				|| !record.containsRead(signature))
				return false;
			pending.push(request);
		} else if (lost != null || UnitKind.declaredClass(name) != null)
			// A declaration is typed again with its module's; a lost unit that is no specialization has nothing to make it again.
			return false;
		for (i in 0...record.readCount) {
			var read = record.readAt(i);
			if (read != implementation && latestChange(read) > since
				&& !holdsThroughRebuilds(read, since, missing, seen, pending))
				return false;
		}
		return true;
	}

	/** Return the complete demand of a retained caller or null if any changed read requires typing.
	 * In particular, a direct body read alongside a specialization read still invalidates the caller. */
	public function rebuildRequests(record:UnitReads, changes:Array<Int>,
			missing:Map<Int, LostUnit>):Null<Array<GenericSpecializationRequest>> {
		var pending:Array<GenericSpecializationRequest> = [], seen:Map<Int, Bool> = [];
		for (read in changes)
			if (!holdsThroughRebuilds(read, record.revision, missing, seen, pending))
				return null;
		return pending;
	}

	/** The caller still observes the same inputs after validating each changed specialization. */
	public function confirmUnit(id:Int, record:UnitReads):Void
		write(id, UnitReads.withRevision(revision, record));

	override function changedSince(since:Int):Bool {
		if (pendingDatabase != null)
			return false;
		for (id in 0...stateChangedAt.length)
			if (stateChangedAt[id] > since)
				return true;
		return writtenSince(since);
	}

	/** Keep the unit records of the selected modules, but for the units `leftOut` names, and the records their reads reach,
	 * including shared specializations. Preserve the key numbers referenced by owned prints and dependency edges, and by the purity nodes
	 * of the modules (`StoredPurity.snapshotModules`). */
	public function snapshotModules(@:escaping include:(String) -> Bool, leftOut:Map<String, Bool>,
			purity:StoredPurity):compiler.query.QueryDatabase.QuerySnapshotSection
		return {kind: this, write: output -> writeSelected(output, include, leftOut, purity)};

	function writeSelected(output:compiler.query.QueryStore.QueryStoreWriter, include:(String) -> Bool,
			leftOut:Map<String, Bool>, purity:StoredPurity):Void {
		var records = storedSince(0), seen = std.bytes.Bytes.alloc(aspects.length), pending:Array<Int> = [];
		var declared:Map<String, Bool> = [];
		function visit(id:Int):Void {
			if (seen.get(id) == 0) {
				seen.set(id, 1);
				pending.push(id);
			}
		}
		for (id in records) {
			var record = unitRecord(id);
			if (record != null && include(record.module) && !leftOut.exists(nameOf(id))) {
				visit(id);
				var name = nameOf(id), owner = QualifiedName.parentOrEmpty(name);
				if (!owner.isEmpty())
					declared.set(owner, true);
			}
		}
		var next = 0, scratch:Array<Int> = [];
		while (next < pending.length) {
			scratch.truncate(0);
			if (pushReadsOf(pending[next++], scratch))
				for (read in scratch)
					if (compiler.query.QueryKind.QueryRead.kind(read) == index)
						visit(compiler.query.QueryKind.QueryRead.key(read));
		}
		var kept = [for (id in records) if (seen.get(id) != 0) id];
		// 1 is a reachable read with its historical stamp. 2 needs only its identity.
		function retain(id:Int):Void
			if (seen.get(id) == 0)
				seen.set(id, 2);
		prints.visitKeys(include, retain);
		purity.visitReads(include, retain);
		for (id in kept) {
			var record = unitRecord(id);
			if (record != null && record.hasSpecializations)
				for (s in 0...record.specializationCount)
					retain(record.specializationAt(s));
		}
		// Of the facts every module's declarations go through, those of the modules' own declarations and all they lead to: what
		// another module's go through is in that module's unit, or found again with its prints. An implicit constructor has no print:
		// the class does, or a unit of it is saved.
		var ahead:Array<Int> = [];
		prints.visitKeys(include, id -> if (aspects[id] == (FactAspect.Shape:Int)) declared.set(nameOf(id), true));
		for (id in 0...throughAt.length)
			if (hasThrough(id)) {
				var name = nameOf(id), owner = QualifiedName.parentOrEmpty(name);
				if (seen.get(id) != 0 || declared.exists(name) || (!owner.isEmpty() && declared.exists(owner))) {
					retain(id);
					ahead.push(id);
				}
			}
		var led = 0;
		while (led < ahead.length) {
			var cur = ahead[led++], count = throughCount(cur);
			if (count > 0) {
				var handle = throughAt[cur] - 1,
					chunk = throughPool.chunkOf(handle),
					offset = ColdIntPool.offsetOf(handle);
				for (i in 0...count) {
					var target = chunk[offset + i];
					if (seen.get(target) == 0) {
						retain(target);
						ahead.push(target);
					}
				}
			}
		}
		writeListed(output, seen);
		writeMemos(output, 0, kept, seen);
	}

	/** Writes the names of the facts `seen` marks. Each key packs the original 24-bit query slot and the eight-bit aspect. */
	function writeListed(output:compiler.query.QueryStore.QueryStoreWriter, seen:std.bytes.Bytes):Void {
		var listed = [for (id in 0...aspects.length) if (seen.get(id) != 0) id];
		output.int(compiler.query.QueryStoreFormat.QueryStoreFormat.KEYS_LISTED);
		output.int(listed.length);
		for (id in listed) {
			output.int((id << 8) | aspects[id]);
			output.text(nameOf(id));
		}
	}

	/**
	 * The facts something kept still names, by id 1, else 0: those the units, the purity nodes and any memo of the database read, the
	 * units with a record and the specializations they ask for, the facts the modules' prints are of, and all of these go through. A
	 * fact in none of them says nothing to a later build: named again, it is as new.
	 */
	function reached():std.bytes.Bytes {
		var seen = std.bytes.Bytes.alloc(aspects.length), pending:Array<Int> = [];
		function visit(id:Int):Void
			if (seen.get(id) == 0) {
				seen.set(id, 1);
				pending.push(id);
			}
		database.eachReadOf(this, visit);
		forEachResult((id, held) -> {
			visit(id);
			var unit:UnitReads = cast held;
			if (unit.hasSpecializations)
				for (s in 0...unit.specializationCount)
					visit(unit.specializationAt(s));
		});
		prints.visitAllKeys(visit);
		while (pending.length > 0) {
			var id = pending[pending.length - 1];
			pending.truncate(pending.length - 1);
			var count = throughCount(id);
			if (count > 0) {
				var handle = throughAt[id] - 1,
					chunk = throughPool.chunkOf(handle),
					offset = ColdIntPool.offsetOf(handle);
				for (i in 0...count)
					visit(chunk[offset + i]);
			}
		}
		return seen;
	}

	/** How many facts nothing names any more (`reached`): those of the declarations that left the program, but for the last few. */
	public function countUnread():Int {
		// What a memo the store still holds reads is read too.
		database.flushLazyLoads();
		var seen = reached(), unread = 0;
		for (id in 0...aspects.length)
			if (seen.get(id) == 0)
				unread++;
		return unread;
	}

	/** What the next segment, a whole one, holds of the facts (`forgetUnread`); null for all of them. */
	var writtenOnly:Null<std.bytes.Bytes> = null;

	/** The facts keep their numbers, which are the database's reads: only the store written next leaves out those nothing names. */
	override function forgetUnread(_:compiler.query.QueryDatabase):Void
		writtenOnly = reached();

	/** Whether the store written next leaves out the fact `aspect` of `name` (`forgetUnread`). */
	public function leavesOut(aspect:FactAspect, name:String):Bool {
		var only = writtenOnly, id = only == null ? -1 : known(aspect, name);
		return only != null && (id < 0 || id >= only.length || only.get(id) == 0);
	}

	/**
	 * Writes the facts' names (`StoredKeys`), then each fact whose print or dependencies changed after revision `since`, then the units' records
	 * set, dropped or undone after it (all of them for a whole store, `RecordedQueryKind.storedSince`): a restarted session keeps a
	 * unit a store restores (`compiler.modules.StoredModules`) until what its record read changes, as the session it restarts from
	 * would have. The modules' prints are a kind of their own (`prints`).
	 */
	override function save(output:compiler.query.QueryStore.QueryStoreWriter, since:Int):Void {
		var identity = keyIdentity;
		if (identity == null)
			return;
		final resolvedIdentity = identity;
		var only = writtenOnly;
		writtenOnly = null;
		if (only != null && since == 0 && only.length == aspects.length) {
			writeListed(output, only);
			// A segment after this one would extend a table of every fact.
			storedKeys.forget();
			writeMemos(output, 0, storedSince(0), only);
			return;
		}
		if (since == 0 || !storedKeys.writeChanges(output, aspects.length, id -> {
			output.flag(true);
			resolvedIdentity.write(id, output);
		})) {
			output.int(compiler.query.QueryStoreFormat.QueryStoreFormat.KEYS_DENSE);
			output.int(aspects.length);
			for (id in 0...aspects.length)
				resolvedIdentity.write(id, output);
			storedKeys.wrote(aspects.length);
		}
		writeMemos(output, since, storedSince(since), null);
	}

	function writeMemos(output:compiler.query.QueryStore.QueryStoreWriter, since:Int, records:Array<Int>,
			selected:Null<std.bytes.Bytes>):Void {
		// Only retained readers can observe historical change stamps. Keep the dependency edges of every selected fact
		// alongside the restored prints, even for declarations first read after the restart.
		var written = [
			for (id in 0...aspects.length)
				if (stateChangedAt[id] > since
				&& (selected == null || selected.get(id) == 1 || (selected.get(id) != 0 && hasThrough(id))))
				id
		];
		output.int(written.length);
		for (id in written) {
			output.int(id);
			output.int(printChangedAt[id]);
			output.int(stateChangedAt[id]);
			var encoded = throughLen[id];
			output.int(encoded == 0 ? -1 : encoded - 1);
			if (encoded > 1) {
				var handle = throughAt[id] - 1;
				output.column(throughPool.chunkOf(handle), ColdIntPool.offsetOf(handle), encoded - 1);
			}
		}
		var types = new compiler.types.CompilerTypeCodec.CompilerTypeWriter(output);
		output.count(records.length);
		for (id in records) {
			output.int(id);
			var record = unitRecord(id);
			output.flag(record != null);
			if (record == null)
				continue;
			output.int(record.revision);
			output.text(record.module);
			output.count(record.readCount);
			record.writeReads(output);
			var hasSpecs = record.hasSpecializations;
			output.flag(hasSpecs);
			if (hasSpecs) {
				output.count(record.specializationCount);
				record.writeSpecializations(output);
			}
			var request = record.request;
			output.scalar((record.standalone ? STANDALONE : 0) | (request != null ? HAS_REQUEST : 0));
			if (request != null)
				SpecializationRequestCodec.write(output, types, request);
		}
	}

	static inline final STANDALONE = 1;
	static inline final HAS_REQUEST = 2;

	/** By the fact the segment being loaded held, its id in this process. */
	var loadedIds:Array<Int> = [];

	/**
	 * The facts `loadedIds` holds, as a segment that lists few of them does (`QueryStoreFormat.KEYS_LISTED`): the number it saved each
	 * under, then its id in this process. Null when `loadedIds` is the segment's own.
	 */
	var loadedListed:Null<Array<Int>> = null;

	/** `loadedIds` of a segment that lists its facts: one table for all, as each lists few of the numbers up to its greatest. */
	var listedIds:Array<Int> = [];

	/** Makes `listedIds` the table of the segment that listed `listed`. */
	function useListed(listed:Array<Int>):Void {
		var before = loadedListed;
		if (before != null)
			for (at in 0...before.length >> 1)
				listedIds[before[at << 1]] = -1;
		for (at in 0...listed.length >> 1) {
			var saved = listed[at << 1];
			while (listedIds.length <= saved)
				listedIds.push(-1);
			listedIds[saved] = listed[(at << 1) + 1];
		}
		loadedListed = listed;
		loadedIds = listedIds;
	}

	/** Makes `ids` the segment's own table of its facts. */
	function useDense(ids:Array<Int>):Void {
		if (loadedListed != null)
			useListed([]);
		loadedListed = null;
		loadedIds = ids;
	}

	override function loadKeys(input:compiler.query.QueryStore.QueryStoreReader):Void {
		var identity = keyIdentity;
		if (identity == null)
			throw new compiler.core.InternalError("the declaration facts are not persisted");
		var form = input.int(), count = input.count();
		if (count > compiler.query.QueryKind.QueryRead.KEY_MASK + 1)
			throw new compiler.core.InternalError("invalid fact count in query store");
		if (form == compiler.query.QueryStoreFormat.QueryStoreFormat.KEYS_CHANGED) {
			useDense(compiler.query.StoredKeys.readChanges(input, loadedIds, count, () -> readFact(input)));
			loadedMemosAt = input.tell();
			return;
		}
		// The first segment establishes the fact IDs. Later segments reuse most of them.
		if (aspects.length == 0) {
			aspects.reserve(count);
			named.reserve(count);
			older.reserve(count);
			printChangedAt.reserve(count);
			throughAt.reserve(count);
			throughLen.reserve(count);
			stateChangedAt.reserve(count);
		}
		var result:Array<Int> = [];
		if (form == compiler.query.QueryStoreFormat.QueryStoreFormat.KEYS_LISTED) {
			result.reserve(count << 1);
			var last = -1;
			for (_ in 0...count) {
				var packed = input.int(), slot = packed >>> 8, aspect = packed & 255;
				if (slot <= last || aspect >= ASPECT_COUNT)
					throw new compiler.core.InternalError("invalid sparse fact key");
				last = slot;
				result.push(slot);
				result.push(rawId(cast aspect, input.text()));
			}
			useListed(result);
		} else {
			result.resize(count);
			for (i in 0...count)
				result[i] = readFact(input);
			useDense(result);
		}
		loadedMemosAt = input.tell();
	}

	override function captureKeyState():compiler.query.QueryKind.QueryKeyState
		return new compiler.query.QueryKind.QueryKeyState(loadedListed ?? loadedIds, loadedMemosAt, [],
			loadedListed == null ? 0 : 1);

	override function restoreKeyState(state:compiler.query.QueryKind.QueryKeyState):Void {
		if (state.whole == 1)
			useListed(state.keys);
		else
			useDense(state.keys);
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
			stateChangedAt[id] = input.int();
			var count = input.int();
			if (count < 0) {
				throughAt[id] = 0;
				throughLen[id] = 0;
			} else if (count == 0) {
				throughAt[id] = 0;
				throughLen[id] = 1;
			} else {
				var chunk = throughPool.allocate(count), start = throughPool.lastStart;
				for (i in 0...count)
					chunk[start + i] = loadedFact(input.int());
				throughLen[id] = count + 1;
				throughAt[id] = throughPool.lastHandle + 1;
			}
		}
		var types = new compiler.types.CompilerTypeCodec.CompilerTypeReader(input);
		var scratchReads:Array<Int> = [], scratchSpecs:Array<Int> = [];
		// A record one of whose reads this process does not have cannot say when the unit changes: the unit is typed again.
		for (_ in 0...input.count()) {
			var id = loadedFact(input.int());
			if (!input.flag()) {
				dropLoadedRecord(id);
				continue;
			}
			var revision = input.int(), module = input.text(), known = true;
			var readCount = input.count();
			if (scratchReads.length < readCount)
				scratchReads.resize(readCount);
			for (r in 0...readCount) {
				var read = load.read(input.int());
				if (read < 0)
					known = false;
				scratchReads[r] = read;
			}
			var hasSpecs = input.flag(), specCount = 0;
			if (hasSpecs) {
				specCount = input.count();
				if (scratchSpecs.length < specCount)
					scratchSpecs.resize(specCount);
				for (s in 0...specCount)
					scratchSpecs[s] = loadedFact(input.int());
			}
			var flags = input.scalar(), standalone = (flags & STANDALONE) != 0;
			if ((flags & ~(STANDALONE | HAS_REQUEST)) != 0)
				throw new compiler.core.InternalError("invalid unit flags in query store");
			var request = (flags & HAS_REQUEST) == 0 ? null : SpecializationRequestCodec.read(input, types, nameOf(id));
			if (!known) {
				dropLoadedRecord(id);
				continue;
			}
			var total = readCount + specCount;
			var chunk:Null<IntColumn> = null, start = 0;
			if (total > 0) {
				chunk = readPool.allocate(total);
				start = readPool.lastStart;
				for (r in 0...readCount)
					chunk[start + r] = scratchReads[r];
				for (s in 0...specCount)
					chunk[start + readCount + s] = scratchSpecs[s];
			}
			restoreResult(id,
				UnitReads.fromPoolSlice(revision, chunk, start, readCount, specCount, hasSpecs, module, standalone,
				request));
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

	override function finishLoad():Void {
		super.finishLoad();
		storedKeys.follow(loadedIds, aspects.length, id -> aspects[id] >= 0);
	}

	override function endSegment():Void {
		loadedIds = [];
		loadedListed = null;
		listedIds = [];
	}

	/** The names of the facts of `aspect` that the units of the modules `include` takes read. */
	public function namesRead(aspect:FactAspect, include:(String) -> Bool):Map<String, Bool> {
		var read:Map<String, Bool> = [];
		for (id in 0...resultLimit) {
			var record = unitRecord(id);
			if (record != null && include(record.module))
				for (i in 0...record.readCount) {
					var fact = record.readAt(i);
					if (compiler.query.QueryKind.QueryRead.kind(fact) == index) {
						var key = compiler.query.QueryKind.QueryRead.key(fact);
						if (aspects[key] == (aspect:Int))
							read.set(nameOf(key), true);
					}
				}
		}
		return read;
	}

	/** Calls `each` with every fact of `aspect` named so far. */
	public function forEach(aspect:FactAspect, each:(id:Int, name:String) -> Void):Void {
		ensureLoaded();
		for (id in 0...aspects.length)
			if (aspects[id] == (aspect:Int))
				each(id, nameOf(id));
	}

	/** How many facts the table holds. */
	public function size():Int {
		ensureLoaded();
		return aspects.length;
	}
}

/** The names facts have, by number, and the numbers by name. */
private class FactNames extends NameIndex {
	public final texts:Array<String> = [];

	public function new()
		super();

	function text(number:Int):String
		return texts[number];

	/** Moves the slots and the names' characters out of the heap (`ColdArena`), when a waiting server does so. */
	override function keepCold():Void {
		super.keepCold();
		if (compiler.core.ColdArena.active() != null)
			for (name in texts)
				compiler.core.ColdArena.keepText(name);
	}
}
