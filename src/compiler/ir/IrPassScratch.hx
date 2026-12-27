package compiler.ir;

import compiler.ir.Ir;
import compiler.ir.passes.IrBodyCallExpansion;
import compiler.ir.passes.cleanup.IrCopyElision.IrBodyCopyElision;
import compiler.ir.passes.cleanup.IrLoadStoreForwarding.IrBodyLoadStoreScratch;
import compiler.ir.passes.scalars.IrScalarReplacement.IrBodyScalarReplacement;

/**
 * Tables indexed by value id that the analyses of one function at a time reuse, so they allocate nothing per function for
 * them. Value ids are dense within a function, so an array indexed by id replaces a map. Whoever runs the passes owns one
 * (the inliner, a backend's lowering) and passes it to each; a pass uses it for the length of its run, and what it leaves
 * there means nothing to the next one. Not for sharing between threads.
 */
class IrPassScratch {
	@:processWide("per-thread IrPassScratch for parallel IR stages")
	static final threadScratch = new sys.thread.Tls<Null<IrPassScratch>>();

	/** A reusable scratch owned by the calling thread, for parallel IR stages. */
	public static function worker():IrPassScratch {
		var current = threadScratch.value;
		if (current == null) {
			current = new IrPassScratch();
			threadScratch.value = current;
		}
		return current;
	}

	/** Releases the calling thread's cached scratch between builds so a persistent server thread pins no dead `IrBody` or oversized arrays. */
	public static function releaseThreadScratch():Void {
		var current = threadScratch.value;
		if (current != null) {
			current.bodyGraph.releaseBody();
			current.releaseLargeBuffers();
			threadScratch.value = null;
		}
	}

	/** Value ids marked during a pass. */
	public final marked = new IrValueMarks();

	/** The tables of `IrNonNullFacts`. */
	public final nonNull = new IrNonNullScratch();

	static inline final RELEASE_LIMIT = 4096;

	/** A worklist of value ids, for the passes over bodies. */
	public var pendingIds:Array<Int> = [];

	/** Two tables of Ints by value or block id, for the passes over bodies. */
	public var firstInts:Array<Int> = [];

	public var secondInts:Array<Int> = [];

	/** The tables of `IrBodyLoadStoreForwarding`. */
	public final bodyLoadStore = new IrBodyLoadStoreScratch();

	/** A third table of Ints by value or block id, and a list of block ids, for the passes over bodies. */
	public var thirdInts:Array<Int> = [];

	public var blockList:Array<Int> = [];

	/** Two flat lists of tuples of Ints, for the passes over bodies that record a few edits before making them. */
	public var firstTuples:Array<Int> = [];

	public var secondTuples:Array<Int> = [];

	/** The graph the passes over bodies refill (`IrBodyGraph.reset`). */
	public final bodyGraph = new IrBodyGraph();

	/** The tables of `IrScalarReplacement.runBody`. */
	public final scalarReplacement = new IrBodyScalarReplacement();

	/** The tables of `IrCopyElision.runBody`. */
	public final copyElision = new IrBodyCopyElision();

	/** The builder that copies and compactions of bodies reuse (`IrBody.freeze`, `IrBody.thaw`). */
	public final bodyBuilder = new IrBodyBuilder();

	/** The inliner's expansion of a call by a branching callee, its tables reused. */
	public final callExpansion = new IrBodyCallExpansion();

	public function new() {}

	/** Releases oversized reusable buffers after processing an unusually large function so TLS scratch stays bounded. */
	public function releaseLargeBuffers():Void {
		nonNull.releaseLargeBuffers();
		bodyGraph.releaseBody();
		if (pendingIds.length > RELEASE_LIMIT)
			pendingIds = [];
		if (firstInts.length > RELEASE_LIMIT)
			firstInts = [];
		if (secondInts.length > RELEASE_LIMIT)
			secondInts = [];
		if (thirdInts.length > RELEASE_LIMIT)
			thirdInts = [];
		if (blockList.length > RELEASE_LIMIT)
			blockList = [];
		if (firstTuples.length > RELEASE_LIMIT)
			firstTuples = [];
		if (secondTuples.length > RELEASE_LIMIT)
			secondTuples = [];
	}

	/** `values` with `count` entries, each `value`; its storage is kept between uses. */
	public static function filledInts(values:Array<Int>, count:Int, value:Int):Array<Int> {
		values.resize(count);
		for (index in 0...count)
			values[index] = value;
		return values;
	}

	public static function filledBools(values:Array<Bool>, count:Int, value:Bool):Array<Bool> {
		values.resize(count);
		for (index in 0...count)
			values[index] = value;
		return values;
	}
}

/** A set of small non-negative ids that is emptied in constant time: an id is in it when its stamp is the current one. */
class IrValueMarks {
	final stamps:Array<Int> = [];
	var stamp = 1;

	public function new() {}

	/** Empties the set. */
	public function clear():Void {
		stamp++;
		if (stamp == 0x3FFFFFFF) {
			for (index in 0...stamps.length)
				stamps[index] = 0;
			stamp = 1;
		}
	}

	public inline function has(id:Int):Bool
		return id < stamps.length && stamps[id] == stamp;

	/** Adds `id`; whether it was not in the set already. */
	public function add(id:Int):Bool {
		while (stamps.length <= id)
			stamps.push(0);
		if (stamps[id] == stamp)
			return false;
		stamps[id] = stamp;
		return true;
	}
}

/** The per-value and per-block rows of `IrNonNullFacts`, kept between functions. */
class IrNonNullScratch {
	static inline final RELEASE_LIMIT = 1024;

	public var positions:Array<Int> = [];
	public var nulls:Array<Bool> = [];
	public var testValue:Array<Int> = [];
	public var testOnTrue:Array<Bool> = [];
	public var before:Array<Int> = [];
	public var after:Array<Int> = [];
	public var incoming:Array<Int> = [];
	public var outgoing:Array<Int> = [];
	public var fresh:Array<Int> = [];
	public var fromFields:Array<Bool> = [];
	public var pending:Array<Bool> = [];
	public var rank:Array<Int> = [];

	/** Per block id, the run of `blockProven` its last walk proved. */
	public var blockProvenStart:Array<Int> = [];

	public var blockProvenCount:Array<Int> = [];
	public var blockProven:Array<Int> = [];

	/** The facts of the last analysis (`IrNonNullFacts.has`). */
	public var provenStart:Array<Int> = [];

	public var provenLength:Array<Int> = [];
	public var provenWords:Array<Int> = [];

	/** The rows of a body whose receiver the last analysis of a body proved non-null (`IrNonNullFacts.analyzeBody`). */
	public final provenRows = new IrValueMarks();

	/** Field-set rows proven non-null by flow during `IrNonNullFields.read`. */
	public final flowFreshRows = new IrValueMarks();

	public function new() {}

	/** Releases oversized backing arrays after analyzing an unusually large function so TLS scratch stays bounded. */
	public function releaseLargeBuffers():Void {
		if (positions.length > RELEASE_LIMIT)
			positions = [];
		if (nulls.length > RELEASE_LIMIT)
			nulls = [];
		if (testValue.length > RELEASE_LIMIT)
			testValue = [];
		if (testOnTrue.length > RELEASE_LIMIT)
			testOnTrue = [];
		if (before.length > RELEASE_LIMIT)
			before = [];
		if (after.length > RELEASE_LIMIT)
			after = [];
		if (incoming.length > RELEASE_LIMIT)
			incoming = [];
		if (outgoing.length > RELEASE_LIMIT)
			outgoing = [];
		if (fresh.length > RELEASE_LIMIT)
			fresh = [];
		if (fromFields.length > RELEASE_LIMIT)
			fromFields = [];
		if (pending.length > RELEASE_LIMIT)
			pending = [];
		if (rank.length > RELEASE_LIMIT)
			rank = [];
		if (blockProvenStart.length > RELEASE_LIMIT)
			blockProvenStart = [];
		if (blockProvenCount.length > RELEASE_LIMIT)
			blockProvenCount = [];
		if (blockProven.length > RELEASE_LIMIT)
			blockProven = [];
		if (provenStart.length > RELEASE_LIMIT)
			provenStart = [];
		if (provenLength.length > RELEASE_LIMIT)
			provenLength = [];
		if (provenWords.length > RELEASE_LIMIT)
			provenWords = [];
	}
}
