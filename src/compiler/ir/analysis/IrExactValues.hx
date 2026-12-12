package compiler.ir.analysis;

import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrTypeIds;
import compiler.ir.model.IrValueId;

/**
 * Which values of a body are an object of exactly one class on every path, and whether they are never null: the facts the
 * devirtualizer (`IrDevirtualization`), the structure fold (`IrStructureAccess.foldExactAccesses`) and SRoA (`IrEscapeSroa`)
 * share, so a call, an access or an allocation that one of them exposes through a join is seen the same way by the others.
 *
 * A value's fact is a point of a small lattice: not yet known (only while a web of phis is solved), only null, an object of
 * exactly the class `Obj(C)` (null or not), or not exact. `NewObject` and `ValueInit` make a non-null object of their class;
 * `ExactCast` one of its class, null unless its operand is a non-null object of that class; `ConstNull` only null. `Upcast`
 * and `ToVirtual` are views: the object stays the same, so their fact is their operand's. A `Phi` is the meet of its inputs:
 * of one class when every input is that class or null, non-null when every input is. Anything else (an argument, a call, a
 * field) is not exact.
 *
 * Facts are solved on demand and kept until `reset`: a value defined by a chain of views over an origin is read off the chain;
 * a phi is solved with every phi its inputs reach through views, optimistically (a loop's phis start unknown and only move
 * down the lattice), so a loop whose phis merge only objects of one class is exact. Phis left unknown read nothing but each
 * other and are taken as not exact. Exact phis that read each other form a web (`webRoot`), the unit a pass that rewrites
 * phis acts on.
 *
 * The record of an exact value (`record`) is the value of type `Obj(C)` that holds the same object: the origin under its
 * views, or a phi already of that type. A web of phis of another type (a structure or interface view merged at a join) has
 * none until `materializeRecord` writes a phi of the records next to each phi of the web.
 *
 * The tables are indexed by value id and stamped, so a body after another allocates nothing once they have grown; one per
 * thread (`worker`). Facts describe the body as `reset` saw it: a pass that changes what a value is defined by resets.
 */
@:nullSafety(Strict)
class IrExactValues {
	/** Not yet known: only while a web is solved. */
	static inline final UNKNOWN = -3;

	/** Only ever null. */
	static inline final ONLY_NULL = -2;

	static inline final NOT_EXACT = -1;

	static inline final RELEASE_LIMIT = 4096;

	@:processWide("per-thread exact-value tables, refilled for each body")
	static final threads = new sys.thread.Tls<IrExactValues>();

	/** The calling thread's analysis. */
	public static function worker():IrExactValues {
		var current = threads.value;
		if (current == null) {
			current = new IrExactValues();
			threads.value = current;
		}
		return current;
	}

	var body:Null<IrBody> = null;

	/** The stamp of the current body: a table entry is set when its stamp is this one. */
	var stamp = 1;

	/** Per value: the fact (`typeId << 1 | nonNull`, or one of the constants), set when `factStamps` holds `stamp`. */
	var factStamps:Array<Int> = [];

	var facts:Array<Int> = [];

	/** Per exact phi: its parent in the union of webs (`webRoot`), set when `parentStamps` holds `stamp`. */
	var parentStamps:Array<Int> = [];

	var parents:Array<Int> = [];

	/** Per phi of a web given records: the record phi made for it (`materializeRecord`). */
	var recordStamps:Array<Int> = [];

	var records:Array<Int> = [];

	/** Per phi: the block that holds it, filled the first time a record phi is made (`blockOfPhi`). */
	var blockStamps:Array<Int> = [];

	var blocks:Array<Int> = [];
	var blocksIndexed = false;

	/** The phis of the web being solved, or given records. */
	var web:Array<Int> = [];

	/** Per phi of the web being solved: its index in `web`, set when `slotStamps` holds `stamp`. */
	var slotStamps:Array<Int> = [];

	var slots:Array<Int> = [];

	/** The phis of the web that read each one (`readerHeads[slot]`, then `readerNext[edge]`), as slots. */
	var readerHeads:Array<Int> = [];

	var readerNext:Array<Int> = [];
	var readerPhis:Array<Int> = [];

	/** The slots of the web left to solve again, and whether each is queued. */
	var queue:Array<Int> = [];

	var queued:Array<Bool> = [];

	public function new() {}

	/** Makes these the facts of `body`, none solved yet. */
	public function reset(body:IrBody):IrExactValues {
		this.body = body;
		blocksIndexed = false;
		stamp++;
		if (stamp == 0x3FFFFFFF) {
			clearStamps(factStamps);
			clearStamps(parentStamps);
			clearStamps(recordStamps);
			clearStamps(blockStamps);
			clearStamps(slotStamps);
			stamp = 1;
		}
		return this;
	}

	/** Forgets the body, and the tables if a large one grew them. */
	public function release():Void {
		body = null;
		if (factStamps.length > RELEASE_LIMIT) {
			factStamps = [];
			facts = [];
			parentStamps = [];
			parents = [];
			recordStamps = [];
			records = [];
			blockStamps = [];
			blocks = [];
			slotStamps = [];
			slots = [];
		}
		if (readerPhis.length > RELEASE_LIMIT || queued.length > RELEASE_LIMIT) {
			web = [];
			readerHeads = [];
			readerNext = [];
			readerPhis = [];
			queue = [];
			queued = [];
		}
	}

	static function clearStamps(stamps:Array<Int>):Void {
		for (index in 0...stamps.length)
			stamps[index] = 0;
	}

	inline function requireBody():IrBody {
		var current = body;
		if (current == null)
			throw new compiler.core.InternalError("IrExactValues has no body");
		return current;
	}

	/** The type id of `Obj(C)` when `value` is an object of exactly the class C wherever it is not null, else -1. */
	public function exactType(value:IrValueId):Int {
		var fact = factOf(requireBody().resolve(value));
		return fact >= 0 ? fact >> 1 : -1;
	}

	/** The class `value` is exactly (`exactType`), or `SymbolId.NONE`. */
	public function exactClass(value:IrValueId):SymbolId {
		var type = exactType(value);
		return type >= 0 ? IrTypeIds.symbolId(type) : compiler.core.Symbol.SymbolId.NONE;
	}

	/** Whether `value` is an object of exactly some class and never null. */
	public function isNonNull(value:IrValueId):Bool {
		var fact = factOf(requireBody().resolve(value));
		return fact >= 0 && fact & 1 != 0;
	}

	/** Whether `value` is a non-null object of exactly the class named `name`. */
	public function isExactly(value:IrValueId, name:String):Bool {
		var fact = factOf(requireBody().resolve(value));
		return fact >= 0 && fact & 1 != 0 && SymbolTable.nameOf(IrTypeIds.symbolId(fact >> 1)) == name;
	}

	/**
	 * The value of type `Obj(C)` that holds the object exact `value` is (`exactType`): its origin under its views, or a phi of
	 * that type; or a value that does not exist, when it is not exact or is a phi of another type with no record made yet.
	 */
	public function record(value:IrValueId):IrValueId {
		var body = requireBody(), current = body.resolve(value), type = exactType(current);
		if (type < 0)
			return IrValueId.of(-1);
		return recordAt(body, current, type);
	}

	/** `record` of exact `value` whose exact type is `type`, made records included. */
	function recordAt(body:IrBody, value:IrValueId, type:Int):IrValueId {
		var current = value;
		while (true) {
			var def = body.definingRow(current);
			if (def < 0)
				return IrValueId.of(-1);
			switch body.opcode(def) {
				case IrOpcode.Upcast, IrOpcode.ToVirtual:
					current = body.resolve(body.operand(def, 0));
				case IrOpcode.NewObject, IrOpcode.ValueInit, IrOpcode.ExactCast:
					return body.valueTypeId(current) == type ? current : IrValueId.of(-1);
				case IrOpcode.Phi:
					if (body.valueTypeId(current) == type)
						return current;
					var index:Int = current;
					return index < recordStamps.length
						&& recordStamps[index] == stamp ? IrValueId.of(records[index]) : IrValueId.of(-1);
				default:
					return IrValueId.of(-1);
			}
		}
	}

	/**
	 * `record` of `value`, making it when `value` is a non-null exact web of phis of another type: a phi of the records next to
	 * each phi the web reaches, reading the records of its inputs. A value that does not exist when `value` is not non-null and
	 * exact. Writes rows into the body; the facts of the values already there stay true.
	 */
	public function materializeRecord(value:IrValueId):IrValueId {
		var body = requireBody(), current = body.resolve(value);
		if (!isNonNull(current))
			return IrValueId.of(-1);
		var type = exactType(current), known = recordAt(body, current, type);
		if (known.exists())
			return known;
		var head = viewedPhi(body, current);
		if (head < 0)
			return IrValueId.of(-1);
		// Every phi the head reaches that has no record gets its record value first, so that one reading another names it.
		web.truncate(0);
		addRecordPhi(body, head, type);
		var at = 0;
		while (at < web.length) {
			var phi = body.definingRow(IrValueId.of(web[at++]));
			for (index in 0...body.operandCount(phi)) {
				var input = body.resolve(body.operand(phi, index));
				if (!recordAt(body, input, type).exists()) {
					var reached = viewedPhi(body, input);
					if (reached < 0)
						throw new compiler.core.InternalError("An exact phi reads a value with no record");
					addRecordPhi(body, reached, type);
				}
			}
		}
		indexPhiBlocks(body);
		for (made in web) {
			var phi = body.definingRow(IrValueId.of(made)), count = body.operandCount(phi);
			body.beginRow();
			for (index in 0...count)
				body.pushOperand(recordAt(body, body.resolve(body.operand(phi, index)), type));
			var start = 0;
			for (index in 0...count) {
				var slot = body.pushInt(body.auxInt(phi, index));
				if (index == 0)
					start = slot;
			}
			body.linkBefore(blocks[made], phi,
				body.endRow(IrOpcode.Phi, IrValueId.of(records[made]), start, body.position(phi)));
		}
		web.truncate(0);
		return recordAt(body, current, type);
	}

	/** Gives `phi` (a value) a record value of type `type`, and queues it for its row. */
	function addRecordPhi(body:IrBody, phi:Int, type:Int):Void {
		grow(recordStamps, records, phi);
		if (recordStamps[phi] == stamp)
			return;
		recordStamps[phi] = stamp;
		records[phi] = body.newValue(body.valueName(IrValueId.of(phi)) + ".record", type);
		web.push(phi);
	}

	/** The phi under the views of `value` (a value id), or -1. */
	static function viewedPhi(body:IrBody, value:IrValueId):Int {
		var current = value;
		while (true) {
			var def = body.definingRow(current);
			if (def < 0)
				return -1;
			switch body.opcode(def) {
				case IrOpcode.Upcast, IrOpcode.ToVirtual:
					current = body.resolve(body.operand(def, 0));
				case IrOpcode.Phi:
					return current;
				default:
					return -1;
			}
		}
	}

	/** Records the block of every phi, once per body (phis lead their block). */
	function indexPhiBlocks(body:IrBody):Void {
		if (blocksIndexed)
			return;
		blocksIndexed = true;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
				var out:Int = body.output(row);
				if (out >= 0) {
					grow(blockStamps, blocks, out);
					blockStamps[out] = stamp;
					blocks[out] = block;
				}
				row = body.nextRow(row);
			}
		}
	}

	/**
	 * The web exact phi `value` belongs to: a phi that stands for every exact phi linked to it by reading or being read, once
	 * each has been asked about (`exactType` and the like). `value` itself when it is no exact phi.
	 */
	public function webRoot(value:IrValueId):Int {
		var current:Int = requireBody().resolve(value);
		while (current < parentStamps.length && parentStamps[current] == stamp && parents[current] != current) {
			var parent = parents[current], grand = parents[parent];
			parents[current] = grand;
			current = grand;
		}
		return current;
	}

	/** Joins the webs of exact phis `a` and `b`; the lower value id stands for both. */
	function union(a:Int, b:Int):Void {
		var left = webRoot(IrValueId.of(a)), right = webRoot(IrValueId.of(b));
		if (left == right)
			return;
		var low = left < right ? left : right, high = left < right ? right : left;
		grow(parentStamps, parents, high);
		if (parentStamps[low] != stamp) {
			parentStamps[low] = stamp;
			parents[low] = low;
		}
		parentStamps[high] = stamp;
		parents[high] = low;
	}

	/** The fact of resolved `value`, solving it when not yet known. */
	function factOf(value:IrValueId):Int {
		var index:Int = value;
		if (index < 0)
			return NOT_EXACT;
		if (index < factStamps.length && factStamps[index] == stamp)
			return facts[index];
		var fact = evaluate(requireBody(), value);
		if (fact == UNKNOWN) {
			solveWeb(requireBody(), viewedOrigin(requireBody(), value));
			fact = evaluate(requireBody(), value);
		}
		return fact;
	}

	/**
	 * The fact of `value` from its definition, reading phis from the table: a phi with no fact yet is `UNKNOWN` outside a web
	 * being solved, and its current fact inside one.
	 */
	function evaluate(body:IrBody, value:IrValueId):Int {
		var current = value;
		while (true) {
			var index:Int = current;
			if (index < factStamps.length && factStamps[index] == stamp)
				return facts[index];
			var def = body.definingRow(current);
			if (def < 0)
				return NOT_EXACT;
			switch body.opcode(def) {
				case IrOpcode.NewObject, IrOpcode.ValueInit:
					var type = body.valueTypeId(current);
					return isObjectType(type) ? type << 1 | 1 : NOT_EXACT;
				case IrOpcode.ExactCast:
					var type = body.valueTypeId(current);
					if (!isObjectType(type))
						return NOT_EXACT;
					var inner = evaluate(body, body.resolve(body.operand(def, 0)));
					if (inner == UNKNOWN)
						return UNKNOWN;
					return inner >= 0 && inner >> 1 == type ? inner : type << 1;
				case IrOpcode.ConstNull:
					return ONLY_NULL;
				case IrOpcode.Upcast, IrOpcode.ToVirtual:
					current = body.resolve(body.operand(def, 0));
				case IrOpcode.Phi:
					return UNKNOWN;
				default:
					return NOT_EXACT;
			}
		}
	}

	/** The value under the views and exact casts of `value`: a phi when its fact waits on a web. */
	static function viewedOrigin(body:IrBody, value:IrValueId):IrValueId {
		var current = value;
		while (true) {
			var def = body.definingRow(current);
			if (def < 0)
				return current;
			switch body.opcode(def) {
				case IrOpcode.Upcast, IrOpcode.ToVirtual, IrOpcode.ExactCast:
					current = body.resolve(body.operand(def, 0));
				default:
					return current;
			}
		}
	}

	/**
	 * Solves phi `head` and every phi with no fact yet that its inputs reach through views and exact casts: each starts
	 * unknown and is the meet of its inputs, solved again from a worklist whenever an input it reads changes, which a fact
	 * does at most three times. Unknown phis left read only each other: not exact.
	 */
	function solveWeb(body:IrBody, head:IrValueId):Void {
		web.truncate(0);
		readerHeads.truncate(0);
		readerNext.truncate(0);
		readerPhis.truncate(0);
		addToWeb(head);
		var at = 0;
		while (at < web.length) {
			var slot = at, phi = body.definingRow(IrValueId.of(web[at++]));
			for (index in 0...body.operandCount(phi)) {
				var origin:Int = viewedOrigin(body, body.resolve(body.operand(phi, index)));
				var def = body.definingRow(IrValueId.of(origin));
				if (def < 0 || body.opcode(def) != IrOpcode.Phi)
					continue;
				if (!(origin < factStamps.length && factStamps[origin] == stamp))
					addToWeb(origin);
				else if (facts[origin] != UNKNOWN || slotStamps[origin] != stamp)
					continue;
				// `phi` reads `origin`, a phi of this web: solve `phi` again when `origin` changes.
				var from = slots[origin];
				readerNext.push(readerHeads[from]);
				readerPhis.push(slot);
				readerHeads[from] = readerPhis.length - 1;
			}
		}
		// Every phi starts queued; one is queued again when a phi it reads changes.
		queue.truncate(0);
		for (slot in 0...web.length) {
			queue.push(slot);
			queued[slot] = true;
		}
		var next = 0;
		while (next < queue.length) {
			var slot = queue[next++], value = web[slot];
			queued[slot] = false;
			var phi = body.definingRow(IrValueId.of(value)), fact = UNKNOWN;
			for (index in 0...body.operandCount(phi)) {
				fact = meet(fact, evaluate(body, body.resolve(body.operand(phi, index))));
				if (fact == NOT_EXACT)
					break;
			}
			if (fact == facts[value])
				continue;
			facts[value] = fact;
			var edge = readerHeads[slot];
			while (edge >= 0) {
				var reader = readerPhis[edge];
				if (!queued[reader]) {
					queued[reader] = true;
					queue.push(reader);
				}
				edge = readerNext[edge];
			}
		}
		for (value in web)
			if (facts[value] == UNKNOWN)
				facts[value] = NOT_EXACT;
		// Exact phis reading each other are one web, whichever was solved first.
		for (value in web) {
			if (facts[value] < 0)
				continue;
			var phi = body.definingRow(IrValueId.of(value));
			for (index in 0...body.operandCount(phi)) {
				var input = body.resolve(body.operand(phi, index)), def = body.definingRow(input);
				if (def >= 0 && body.opcode(def) == IrOpcode.Phi && evaluate(body, input) >= 0)
					union(value, input);
			}
		}
		web.truncate(0);
	}

	/** Puts phi `value` in the web being solved, unknown, with no readers yet. */
	function addToWeb(value:Int):Void {
		grow(factStamps, facts, value);
		factStamps[value] = stamp;
		facts[value] = UNKNOWN;
		grow(slotStamps, slots, value);
		slotStamps[value] = stamp;
		slots[value] = web.length;
		web.push(value);
		readerHeads.push(-1);
		if (queued.length < web.length)
			queued.push(false);
	}

	/** The meet of two facts: unknown is the top, not exact the bottom, and null joins any one class as a null of it. */
	static function meet(left:Int, right:Int):Int {
		if (left == UNKNOWN)
			return right;
		if (right == UNKNOWN)
			return left;
		if (left == NOT_EXACT || right == NOT_EXACT)
			return NOT_EXACT;
		if (left == ONLY_NULL)
			return right == ONLY_NULL ? ONLY_NULL : right & ~1;
		if (right == ONLY_NULL)
			return left & ~1;
		return left >> 1 == right >> 1 ? left & right : NOT_EXACT;
	}

	static inline function isObjectType(type:Int):Bool
		return switch IrTypeIds.type(type) {
			case Obj(_): true;
			default: false;
		};

	/** Grows the stamped table pair to hold `index`. */
	static inline function grow(stamps:Array<Int>, values:Array<Int>, index:Int):Void {
		if (index >= stamps.length) {
			var from = stamps.length;
			stamps.resize(index + 1);
			values.resize(index + 1);
			for (at in from...index + 1)
				stamps[at] = 0;
		}
	}
}
