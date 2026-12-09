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
	 * The units typed in this session for their errors alone (`TypingSession.beginCheckUnit`), whose output the program drops: what
	 * they use is not the program's, so their records ask for no specialization (`DeclarationFacts.UnitReads.specializations`).
	 */
	public final checkOnly:Map<String, Bool> = [];

	/**
	 * The helpers the program itself asked for, outside every unit: one a typed class's field or a native's signature can expose
	 * through reflection (`ProgramTyper`). Each build asks for them again, so they are what the program uses whatever code
	 * is reached (`FrontendCompilation.unreachedBodies`).
	 */
	public final programUnits:Map<String, Bool> = [];

	/** The units recording, outermost first; their frames are the database's top ones. */
	final recordingUnits:Array<String> = [];

	final database:compiler.query.QueryDatabase;

	/**
	 * Whether only `Unit` reads are recorded: for a compile that keeps no session and checks no reuse, where no later build
	 * invalidates by the facts a unit read, and the build itself needs only which units a unit used (the specializations it
	 * asks for, `publishUnitReads`).
	 */
	public final unitsOnly:Bool;

	public function new(facts:DeclarationFacts, unitsOnly:Bool) {
		this.facts = facts;
		this.unitsOnly = unitsOnly;
		database = facts.database;
		if (unitsOnly)
			database.recordsPartialReads();
	}

	/** The stamp of the database's frame on top (`QueryDatabase.frameStamp`). */
	public var frameStamp(get, never):Int;

	inline function get_frameStamp():Int
		return database.frameStamp;

	/** Whether a unit is being typed, so that a read is recorded. */
	public var recording(get, never):Bool;

	inline function get_recording():Bool
		return recordingUnits.length > 0;

	/** Records that the unit being typed read fact `id`. */
	public inline function record(id:Int):Void
		if (recordingUnits.length > 0)
			database.record(facts, id);

	/**
	 * Records that the unit being typed read `aspect` of `name`; a unit's own result is no read of it. Outside every unit it records
	 * nothing: what the set-up reads there it computes once and keeps, so a later build reads it no more (`askHelper`).
	 */
	public function read(aspect:FactAspect, name:String):Void {
		var depth = recordingUnits.length;
		if (depth > 0 && (aspect != FactAspect.Unit ? !unitsOnly : name != recordingUnits[depth - 1]))
			record(facts.id(aspect, name));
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
		database.beginRecording();
		return true;
	}

	/** Ends `collect`: what the resolution read, recorded for the unit being typed too. */
	public function collected():Array<Int> {
		var reads = database.endRecording();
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
		for (index in at...at + count) {
			var id = reads[index];
			if (facts.aspect(id) != FactAspect.Unit || facts.name(id) != unit)
				database.record(facts, id);
		}
	}

	/** Records that the unit being typed read `aspect` of member `member` of `owner`, a fact of its own: a signature, a body. */
	public function readMember(aspect:FactAspect, owner:String, member:String):Void
		if (!unitsOnly && recordingUnits.length > 0)
			record(facts.memberId(aspect, owner, member));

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
		database.beginRecording();
	}

	/** Ends the unit `begin` started last, keeping what it read with what the same unit read before in this session. */
	public function end():Void {
		var unit = recordingUnits.pop();
		if (unit == null)
			throw new compiler.core.InternalError("No unit is recording its reads");
		var read = database.endRecording(), known = units.get(unit);
		if (known == null)
			units.set(unit, read);
		else {
			// A frame of its own merges the two in order, each fact once, and leaves the outer frame's marks as they were.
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
