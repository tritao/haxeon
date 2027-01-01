package compiler.semantic;

import compiler.semantic.DeclarationFacts.FactAspect;

/**
 * Records the facts the unit being typed reads (`DeclarationFacts`), each in a recording frame of the facts' query database: the
 * typer's lookups call `read` or `record`. Reads made outside any unit (the program's set-up) record only the helpers it asks
 * for (`programUnits`). A unit typed inside another (a shared unit, a declaration typed on demand) records its own reads in a
 * frame of its own, and the unit that needed it reads it as a `Unit` fact.
 */
class DeclarationReads {
	public final facts:DeclarationFacts;

	/** What each unit typed in this session read, by unit. */
	public final units:Map<String, Array<Int>> = [];

	/**
	 * The generated helpers typed in this session whose typing made nothing besides their function and the helpers they asked for
	 * (`TypingSession.keptHelper`).
	 */
	public final standalone:Map<String, Bool> = [];

	/**
	 * The units typed in this session for their errors alone (`TypingSession.typeCheckUnit`, `recordCheckUnit`), whose output the program drops: what
	 * they use is not the program's, so their records ask for no specialization (`DeclarationFacts.UnitReads.specializations`).
	 */
	public final checkOnly:Map<String, Bool> = [];

	/**
	 * The helpers the program itself asked for, outside every unit: one a typed class's field or a native's signature can expose
	 * through reflection (`ProgramTyper`). Each build asks for them again, so they are what the program uses whatever code
	 * is reached (`FrontendCompilation.unreachedBodies`).
	 */
	public final programUnits:Map<String, Bool> = [];

	/**
	 * The file that declares the type of each declaration unit typed in this session (`UnitKind.Declaration`), by unit: its record is
	 * kept with that file's module (`publishUnitReads`).
	 */
	public final declaredIn:Map<String, String> = [];
	/** Declaration units actually typed in this build (not only re-checked by `DeclarationIndex`). */
	public final typedDeclarations:Map<String, Bool> = [];

	/** The units recording, outermost first; their frames are the database's top ones. */
	final recordingUnits:Array<String> = [];

	final database:compiler.query.QueryDatabase;

	/**
	 * Whether only `Unit` reads are recorded: for a compile that keeps no session and checks no reuse, where no later build
	 * invalidates by the facts a unit read, and the build itself needs only which units a unit used (the specializations it
	 * asks for, `publishUnitReads`).
	 */
	public final unitsOnly:Bool;

	/** Whether this recorder belongs to a parallel worker (reads `facts` read-only, records into worker-local buffers). */
	public final isWorker:Bool;

	/** Snapshot of `facts.factCount()` when a worker recorder was created; ids `< parentFactCount` are valid `facts` ids directly. */
	public final parentFactCount:Int;

	/** Qualified names shared across fact aspects within one worker. Never mutate the parent index on a miss. */
	var workerMemberNames:Null<Map<String, Map<String, String>>> = null;

	var workerLocalIds:Null<Array<Null<Map<String, Int>>>> = null;

	/** Worker-local aspects for ids `>= parentFactCount`, read by the main thread on merge. */
	public final workerLocalAspects:Null<Array<Int>>;

	/** Worker-local names for ids `>= parentFactCount`, read by the main thread on merge. */
	public final workerLocalNames:Null<Array<String>>;

	/** Frame stack, 4 Ints per frame: `[readsStart, frameStamp, markCountAtEntry, markStamp]`. */
	final workerFrames:Null<Array<Int>>;
	final workerReads:Null<Array<Int>>;

	/** Compact stamp-tagged open-addressed set of fact ids recorded in the active worker frame. */
	var workerMarkKeys:Null<Array<Int>>;
	var workerMarkStamps:Null<Array<Int>>;
	var workerMarkMask = 0;
	var workerMarkStamp = 0;
	var workerMarkFrameCount = 0;
	var workerLastStamp = 0;
	var workerMarkCount = 0;

	public function new(facts:DeclarationFacts, unitsOnly:Bool, isWorker:Bool = false) {
		this.facts = facts;
		this.unitsOnly = unitsOnly;
		this.isWorker = isWorker;
		this.database = facts.database;
		if (isWorker) {
			this.parentFactCount = facts.factCount();
			this.workerLocalAspects = [];
			this.workerLocalNames = [];
			this.workerFrames = [];
			this.workerReads = [];
			this.workerMarkKeys = null;
			this.workerMarkStamps = null;
		} else {
			this.parentFactCount = 0;
			this.workerLocalAspects = null;
			this.workerLocalNames = null;
			this.workerFrames = null;
			this.workerReads = null;
			this.workerMarkKeys = null;
			this.workerMarkStamps = null;
			if (unitsOnly)
				database.recordsPartialReads();
		}
	}

	/** Creates a lightweight worker-local recorder sharing `facts` read-only with zero shared mutations. */
	public function workerClone():DeclarationReads
		return new DeclarationReads(facts, unitsOnly, true);

	// Unit-only builds need a frame only once a helper, initializer or specialization is requested.
	// Keep the logical nesting (and the name cache's frame identity) even for a unit with no edges.
	final openFrames:Array<Bool> = [];
	final emptyReads:Array<Int> = [];
	var unitStamp = 0;

	function beginFrame():Void {
		if (unitsOnly) {
			openFrames.push(false);
			unitStamp++;
		} else
			openFrame();
	}

	function openFrame():Void {
		if (isWorker)
			workerBeginRecording();
		else
			database.beginRecording();
	}

	function endFrame():Array<Int> {
		if (unitsOnly) {
			unitStamp++;
			if (openFrames.pop() == false)
				return emptyReads;
		}
		return isWorker ? workerEndRecording() : database.endRecording();
	}

	/** The stamp of the database's frame on top (`QueryDatabase.frameStamp`). */
	public var frameStamp(get, never):Int;

	inline function get_frameStamp():Int
		return if (unitsOnly) unitStamp else if (isWorker) {
			var frames = workerFrames;
			frames == null || frames.length < 4 ? 0 : frames[frames.length - 3];
		} else database.frameStamp;

	/** Whether a unit is being typed, so that a read is recorded. */
	public var recording(get, never):Bool;

	inline function get_recording():Bool
		return recordingUnits.length > 0;

	/** Records that the unit being typed read fact `id`. */
	public inline function record(id:Int):Void
		if (recordingUnits.length > 0) {
			if (unitsOnly && !openFrames[openFrames.length - 1]) {
				openFrames[openFrames.length - 1] = true;
				openFrame();
			}
			if (isWorker)
				workerRecord(id);
			else
				database.record(facts, id);
		}

	static inline final WORKER_MARK_INIT = 256;
	static inline final WORKER_MARK_HASH = 0x27D4EB2D;

	function initWorkerMarks(capacity:Int):Void {
		var keys:Array<Int> = [], stamps:Array<Int> = [];
		keys.resize(capacity);
		stamps.resize(capacity);
		workerMarkKeys = keys;
		workerMarkStamps = stamps;
		workerMarkMask = capacity - 1;
	}

	function rebuildWorkerMarks(from:Int, to:Int, markStamp:Int):Void {
		var reads = workerReads;
		if (reads == null)
			return;
		var count = to - from;
		if (count <= 0) {
			workerMarkFrameCount = 0;
			return;
		}
		var stamps = workerMarkStamps, cap = stamps == null ? WORKER_MARK_INIT : stamps.length;
		var target = (count + 1) * 2;
		while (cap < target)
			cap = cap << 1;
		if (stamps == null || cap != stamps.length)
			initWorkerMarks(cap);
		var keys = workerMarkKeys, mask = workerMarkMask;
		stamps = workerMarkStamps;
		if (keys == null || stamps == null)
			return;
		for (index in from...to) {
			var id = reads[index];
			var slot = (id * WORKER_MARK_HASH) & mask;
			while (stamps[slot] == markStamp)
				slot = (slot + 1) & mask;
			keys[slot] = id;
			stamps[slot] = markStamp;
		}
		workerMarkFrameCount = count;
	}

	function workerRecord(id:Int):Void {
		var frames = workerFrames, reads = workerReads;
		if (frames == null || reads == null || frames.length < 4)
			return;
		var top = frames.length - 4, markStamp = frames[top + 3];
		var keys = workerMarkKeys, stamps = workerMarkStamps, mask = workerMarkMask;
		if (keys == null || stamps == null) {
			initWorkerMarks(WORKER_MARK_INIT);
			keys = workerMarkKeys;
			stamps = workerMarkStamps;
			mask = workerMarkMask;
			if (keys == null || stamps == null)
				return;
		}
		var slot = (id * WORKER_MARK_HASH) & mask;
		while (stamps[slot] == markStamp) {
			if (keys[slot] == id)
				return;
			slot = (slot + 1) & mask;
		}
		if ((workerMarkFrameCount + 1) * 2 > stamps.length) {
			rebuildWorkerMarks(frames[top], reads.length, markStamp);
			keys = workerMarkKeys;
			stamps = workerMarkStamps;
			mask = workerMarkMask;
			if (keys == null || stamps == null)
				return;
			slot = (id * WORKER_MARK_HASH) & mask;
			while (stamps[slot] == markStamp)
				slot = (slot + 1) & mask;
		}
		keys[slot] = id;
		stamps[slot] = markStamp;
		workerMarkFrameCount++;
		workerMarkCount++;
		reads.push(id);
	}

	function workerMemberId(aspect:FactAspect, owner:String, member:String):Int {
		var owners = workerMemberNames;
		if (owners == null)
			workerMemberNames = owners = [];
		var members = owners.get(owner);
		if (members == null) {
			members = [];
			owners.set(owner, members);
		}
		var name = members.get(member);
		if (name == null) {
			name = owner + "." + member;
			members.set(member, name);
		}
		return workerFactId(aspect, name);
	}

	function workerFactId(aspect:FactAspect, name:String):Int {
		var known = facts.existing(aspect, name);
		if (known >= 0)
			return known;
		var tables = workerLocalIds;
		if (tables == null) {
			var madeTables:Array<Null<Map<String, Int>>> = [];
			madeTables.resize(DeclarationFacts.ASPECT_COUNT);
			workerLocalIds = tables = madeTables;
		}
		var table = tables[aspect];
		if (table == null) {
			table = [];
			tables[aspect] = table;
		}
		var local = table.get(name);
		if (local != null)
			return local;
		var aspects = workerLocalAspects, names = workerLocalNames;
		if (aspects == null || names == null)
			throw new compiler.core.InternalError("Missing worker fact tables");
		var made = parentFactCount + names.length;
		table.set(name, made);
		aspects.push(aspect);
		names.push(name);
		return made;
	}

	function workerBeginRecording():Void {
		var frames = workerFrames, reads = workerReads;
		if (frames == null || reads == null)
			return;
		frames.push(reads.length);
		frames.push(++workerLastStamp);
		frames.push(workerMarkCount);
		frames.push(++workerMarkStamp);
		workerMarkFrameCount = 0;
	}

	function workerEndRecording():Array<Int> {
		var frames = workerFrames, reads = workerReads;
		if (frames == null || reads == null)
			throw new compiler.core.InternalError("Missing worker recording state");
		var top = frames.length - 4;
		if (top < 0)
			throw new compiler.core.InternalError("No worker frame is recording");
		var start = frames[top], recordedInside = frames[top + 2] != workerMarkCount;
		frames.resize(top);
		var count = reads.length - start, out:Array<Int>;
		if (count == 0)
			out = [];
		else {
			out = [];
			out.resize(count);
			for (i in 0...count)
				out[i] = reads[start + i];
			reads.resize(start);
		}
		if (top >= 4) {
			var belowStart = frames[top - 4];
			if (recordedInside) {
				var belowMarkStamp = ++workerMarkStamp;
				frames[top - 1] = belowMarkStamp;
				rebuildWorkerMarks(belowStart, start, belowMarkStamp);
			} else {
				workerMarkFrameCount = start - belowStart;
			}
		} else {
			workerMarkFrameCount = 0;
		}
		return out;
	}

	/**
	 * Records that the unit being typed read `aspect` of `name`; a unit's own result is no read of it. Outside every unit it records
	 * nothing: what the set-up reads there it computes once and keeps, so a later build reads it no more (`askHelper`).
	 */
	public function read(aspect:FactAspect, name:String):Void {
		var depth = recordingUnits.length;
		if (depth > 0 && (aspect != FactAspect.Unit ? !unitsOnly : name != recordingUnits[depth - 1]))
			record(isWorker ? workerFactId(aspect, name) : facts.id(aspect, name));
	}

	/** `read` keyed by a pre-interned `SymbolId`: avoids string hashing on main-thread hits via `DeclarationFacts.idBySymbol`. */
	public function readBySymbol(aspect:FactAspect, sym:compiler.core.Symbol.SymbolId):Void {
		var depth = recordingUnits.length;
		if (depth > 0 && (aspect != FactAspect.Unit ? !unitsOnly : sym.name() != recordingUnits[depth - 1]))
			record(isWorker ? workerFactId(aspect, sym.name()) : facts.idBySymbol(aspect, sym));
	}

	/** Records that the code being typed asked for helper `unit`: a read of it in a unit, else one of the `programUnits`. */
	public function askHelper(unit:String):Void
		if (recordingUnits.length > 0)
			read(FactAspect.Unit, unit);
		else
			programUnits.set(unit, true);

	/**
	 * Starts collecting what a resolution a cache keeps reads (`collected`), so that each later use records it again (`replay`):
	 * what a unit reads does not depend on whether another unit made the resolution first. False while no unit records.
	 */
	public function collect():Bool {
		if (recordingUnits.length == 0)
			return false;
		beginFrame();
		return true;
	}

	/** Ends `collect`: what the resolution read, recorded for the unit being typed too. */
	public function collected():Array<Int> {
		var reads = endFrame();
		replay(reads, 0, reads.length);
		return reads;
	}

	/**
	 * Records again what a kept resolution read (`collected`), the `count` facts of `reads` from `at`, for the unit being typed; a
	 * unit's own result is no read of it.
	 */
	public function replay(reads:Array<Int>, at:Int, count:Int):Void {
		var depth = recordingUnits.length;
		if (depth == 0)
			return;
		var unit = recordingUnits[depth - 1];
		if (isWorker) {
			var localAspects = workerLocalAspects, localNames = workerLocalNames;
			for (index in at...at + count) {
				var id = reads[index];
				var isSelf = if (id < parentFactCount)
					facts.aspect(id) == FactAspect.Unit && facts.name(id) == unit;
				else
					localAspects != null && localNames != null
						&& localAspects[id - parentFactCount] == (FactAspect.Unit:Int)
						&& localNames[id - parentFactCount] == unit;
				if (!isSelf)
					record(id);
			}
			return;
		}
		for (index in at...at + count) {
			var id = reads[index];
			if (facts.aspect(id) != FactAspect.Unit || facts.name(id) != unit)
				record(id);
		}
	}

	/** Records that the unit being typed read `aspect` of member `member` of `owner`, a fact of its own: a signature, a body. */
	public function readMember(aspect:FactAspect, owner:String, member:String):Void
		if (!unitsOnly && recordingUnits.length > 0) {
			if (isWorker) {
				var known = facts.indexedMember(aspect, owner, member);
				workerRecord(known >= 0 ? known : workerMemberId(aspect, owner, member));
			} else
				record(facts.memberId(aspect, owner, member));
		}

	/** `readMember` keyed by pre-interned owner `SymbolId` to avoid hashing the owner name on hits. */
	public function readMemberBySymbol(aspect:FactAspect, owner:compiler.core.Symbol.SymbolId, member:String):Void
		if (!unitsOnly && recordingUnits.length > 0) {
			if (isWorker) {
				var known = facts.indexedMemberBySymbol(aspect, owner, member);
				workerRecord(known >= 0 ? known : workerMemberId(aspect, owner.name(), member));
			} else
				record(facts.memberIdBySymbol(aspect, owner, member));
		}

	/**
	 * Starts recording the reads of `unit`, typed from here until the matching `end`; `checkOnly` when it is typed for its errors
	 * alone.
	 */
	public function begin(unit:String, checkOnly:Bool):Void {
		// A unit typed for its code anywhere in the session asks for what it uses.
		if (!checkOnly)
			this.checkOnly.remove(unit);
		else if (!units.exists(unit))
			this.checkOnly.set(unit, true);
		recordingUnits.push(unit);
		beginFrame();
	}

	/**
	 * Starts recording, as its declaration unit (`UnitKind.Declaration`), what the declaration of the class, enum or interface `name`
	 * reads, which the file `path` declares: its shape and members and the signatures of `methods`, which it is made from, then
	 * what its checks and its typing look up until the matching `end`. A recorder that keeps no reads starts none.
	 */
	public function beginDeclaration(name:String, path:String, methods:Array<compiler.syntax.Ast.AstFunction>,
			typed:Bool = false):Bool {
		if (unitsOnly)
			return false;
		var unit = UnitKind.declaration(name);
		declaredIn.set(unit, path);
		if (typed)
			typedDeclarations.set(unit, true);
		begin(unit, false);
		read(FactAspect.Shape, name);
		read(FactAspect.Members, name);
		for (method in methods)
			readMember(FactAspect.Signature, name, method.name);
		return true;
	}

	/** What a body typed once for several units records under while it is typed (`beginShared`): no unit's name. */
	static inline final SHARED_BODY = "";

	/**
	 * Starts recording what a body typed once for several units reads (a generic body, `GenericBody`), wherever it is typed, as
	 * no unit of its own: each unit made from it records it again (`replay`). `endShared` ends it, or `endTo` where typing stops.
	 */
	public function beginShared():Void {
		recordingUnits.push(SHARED_BODY);
		beginFrame();
	}

	/** Ends `beginShared`: what the body read, in order, each read once. */
	public function endShared():Array<Int> {
		if (recordingUnits.pop() != SHARED_BODY)
			throw new compiler.core.InternalError("No shared body is recording its reads");
		return endFrame();
	}

	/** Ends the unit `begin` started last, keeping what it read with what the same unit read before in this session. */
	public function end():Void {
		if (recordingUnits.length > 0 && recordingUnits[recordingUnits.length - 1] == SHARED_BODY) {
			endShared();
			return;
		}
		var unit = recordingUnits.pop();
		if (unit == null)
			throw new compiler.core.InternalError("No unit is recording its reads");
		var read = endFrame(), known = units.get(unit);
		if (known == null || known.length == 0)
			units.set(unit, read);
		else if (read.length == 0)
			return;
		else if (isWorker) {
			workerBeginRecording();
			for (fact in known)
				workerRecord(fact);
			for (fact in read)
				workerRecord(fact);
			units.set(unit, workerEndRecording());
		} else {
			// A frame of its own merges the two in order, each fact once, and leaves the outer frame's marks as they were.
			database.beginRecording();
			for (fact in known)
				database.record(facts, fact);
			for (fact in read)
				database.record(facts, fact);
			units.set(unit, database.endRecording());
		}
	}

	/** Merges `read` fact ids recorded for `unit` by a parallel worker, translating only worker-local ids (`>= parentFactCount`). */
	public function mergeFromWorker(unit:String, read:Array<Int>, checkOnly:Bool, parentFactCount:Int,
			localAspects:Null<Array<Int>>, localNames:Null<Array<String>>, localMap:Null<Array<Int>>):Void {
		var hasLocal = false;
		for (id in read)
			if (id >= parentFactCount) {
				hasLocal = true;
				break;
			}
		var mapped = read;
		if (hasLocal && localAspects != null && localNames != null) {
			mapped = [for (id in read) {
				if (id < parentFactCount) id else {
					var localIdx = id - parentFactCount;
					var mainId = localMap != null && localIdx < localMap.length ? localMap[localIdx] : -1;
					if (mainId < 0) {
						mainId = facts.id(cast localAspects[localIdx], localNames[localIdx]);
						if (localMap != null) {
							while (localMap.length <= localIdx)
								localMap.push(-1);
							localMap[localIdx] = mainId;
						}
					}
					mainId;
				}
			}];
		}
		mergeUnit(unit, mapped, checkOnly);
	}

	/** Merges `read` fact ids recorded for `unit` by a parallel worker, deduplicating in order as `end` does. */
	public function mergeUnit(unit:String, read:Array<Int>, checkOnly:Bool):Void {
		if (!checkOnly)
			this.checkOnly.remove(unit);
		else if (!units.exists(unit))
			this.checkOnly.set(unit, true);
		var known = units.get(unit);
		if (known == null || known.length == 0)
			units.set(unit, read);
		else if (read.length == 0)
			return;
		else {
			database.beginRecording();
			for (fact in known)
				database.record(facts, fact);
			for (fact in read)
				database.record(facts, fact);
			units.set(unit, database.endRecording());
		}
	}

	/** How many units are recording: the one being typed and those it is typed inside. */
	public var depth(get, never):Int;

	inline function get_depth():Int
		return recordingUnits.length;

	/** Ends the units recording beyond the first `depth`, as typing returns to where it stood then. */
	public function endTo(depth:Int):Void
		while (this.depth > depth)
			end();

	/** The unit being typed, or null outside every unit. */
	public var unit(get, never):Null<String>;

	function get_unit():Null<String>
		return recordingUnits.length == 0 ? null : recordingUnits[recordingUnits.length - 1];
}
