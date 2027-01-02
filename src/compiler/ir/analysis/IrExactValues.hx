package compiler.ir.analysis;

import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeIds;
import compiler.ir.IrValueId;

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
 * field, a phi of a type no object has) is not exact.
 *
 * Facts are solved on demand and kept until `reset`: a value defined by a chain of views over an origin is read off the chain;
 * a phi is solved with every phi its inputs reach through views, optimistically (a loop's phis start unknown and only move
 * down the lattice, each solved again from a worklist when an input changes), so a loop whose phis merge only objects of one
 * class is exact. Phis left unknown read nothing but each other and are taken as not exact. Exact phis that read each other
 * form a web (`webRoot`), the unit a pass that rewrites phis acts on.
 *
 * The record of an exact value (`record`) is the value of type `Obj(C)` that holds the same object: the origin under its
 * views, or a phi already of that type. A web of phis of another type (a structure or interface view merged at a join) has
 * none until `materializeRecord` writes a phi of the records next to each phi of the web.
 *
 * Every phi met gets a dense slot (`phiSlot`), which the per-phi tables and a client's own tables are indexed by; only the
 * fact and the slot are kept per value id, cleared through the list of entries set. One analysis per thread (`worker`), whose
 * tables grow to the largest body it met, so a body after another allocates nothing. Facts describe the body as `reset` saw
 * it: a pass that changes what a value is defined by resets.
 */
class IrExactValues {
	/** Not solved yet. */
	static inline final UNSET = -4;

	/** Not yet known: only while a web is solved. */
	static inline final UNKNOWN = -3;

	/** Only ever null. */
	static inline final ONLY_NULL = -2;

	static inline final NOT_EXACT = -1;

	/** Tables over value ids longer than this are dropped by `release`, so one huge body does not hold them for the thread. */
	static inline final RELEASE_LIMIT = 1 << 16;

	@:processWide("per-thread exact-value tables, refilled for each body")
	static final threads = new std.thread.ThreadLocal<Null<IrExactValues>>();

	/** The calling thread's analysis. */
	public static function worker():IrExactValues {
		var current = threads.value;
		if (current == null) {
			current = new IrExactValues();
			threads.value = current;
		}
		return current;
	}

	/** Releases the calling thread's cached exact-value tables. */
	public static function releaseThreadScratch():Void
		threads.value = null;

	var body:Null<IrBody> = null;

	/** Whether the body may define an exact value at all; when not, nothing is solved. */
	var hasOrigins = false;

	/** Per value id: 0, or the fact plus 4 (`UNSET` + 4 is 0). */
	var facts:Array<Int> = [];

	/** Per value id: 0, or one more than the slot of the phi defining it. */
	var slotOf:Array<Int> = [];

	/** The value ids whose `facts` or `slotOf` entry is set, cleared by `reset`. */
	var touched:Array<Int> = [];

	/** Per slot: the phi value, its parent in the union of webs, its record phi (or -1), and its block (or -1). */
	var slotValues:Array<Int> = [];

	var parents:Array<Int> = [];
	var records:Array<Int> = [];
	var blocks:Array<Int> = [];
	var slots = 0;

	/** The slots of the web being solved, or given records. */
	var web:Array<Int> = [];

	/** The phis of the web that read each one (`readerHeads[slot]`, then `readerNext[edge]`), as slots. */
	var readerHeads:Array<Int> = [];

	var readerNext:Array<Int> = [];
	var readerSlots:Array<Int> = [];

	/** The slots of the web left to solve again, and per slot whether it is queued. */
	var queue:Array<Int> = [];

	var queued:Array<Bool> = [];

	public function new() {}

	/** Makes these the facts of `body`, none solved yet. */
	public function reset(body:IrBody):IrExactValues {
		for (value in touched) {
			facts[value] = 0;
			slotOf[value] = 0;
		}
		touched.truncate(0);
		slots = 0;
		this.body = body;
		hasOrigins = body.mayContain(IrOpcode.NewObject) || body.mayContain(IrOpcode.ValueInit)
			|| body.mayContain(IrOpcode.ExactCast);
		if (hasOrigins)
			ensure(body.valueLimit() - 1);
		return this;
	}

	/** Forgets the body, and the tables a huge one grew. */
	public function release():Void {
		body = null;
		if (facts.length > RELEASE_LIMIT) {
			facts = [];
			slotOf = [];
			touched = [];
		}
		if (slotValues.length > RELEASE_LIMIT) {
			slotValues = [];
			parents = [];
			records = [];
			blocks = [];
			readerHeads = [];
			queued = [];
		}
		if (readerSlots.length > RELEASE_LIMIT || web.length > RELEASE_LIMIT || queue.length > RELEASE_LIMIT) {
			web = [];
			readerNext = [];
			readerSlots = [];
			queue = [];
		}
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

	/** The slot of the phi `value` (resolved), once a fact of it has been asked for; else -1. */
	public function phiSlot(value:IrValueId):Int {
		var index:Int = requireBody().resolve(value);
		return index >= 0 && index < slotOf.length ? slotOf[index] - 1 : -1;
	}

	/** How many slots the phis met so far have: a client's per-slot table needs this many entries. */
	public inline function slotCount():Int
		return slots;

	/**
	 * The slot standing for the web of exact phi `value`: every exact phi linked to it by reading or being read, once each has
	 * been asked about (`exactType` and the like). -1 when `value` is no phi met.
	 */
	public function webRoot(value:IrValueId):Int {
		var slot = phiSlot(value);
		if (slot < 0)
			return -1;
		while (parents[slot] != slot) {
			var grand = parents[parents[slot]];
			parents[slot] = grand;
			slot = grand;
		}
		return slot;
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
					var slot = phiSlot(current);
					return IrValueId.of(slot >= 0 ? records[slot] : -1);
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
			var phi = body.definingRow(IrValueId.of(slotValues[web[at++]]));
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
		locateBlocks(body);
		for (slot in web) {
			var phi = body.definingRow(IrValueId.of(slotValues[slot])), count = body.operandCount(phi);
			body.beginRow();
			for (index in 0...count)
				body.pushOperand(recordAt(body, body.resolve(body.operand(phi, index)), type));
			var start = 0;
			for (index in 0...count) {
				var aux = body.pushInt(body.auxInt(phi, index));
				if (index == 0)
					start = aux;
			}
			body.linkBefore(blocks[slot], phi,
				body.endRow(IrOpcode.Phi, IrValueId.of(records[slot]), start, body.position(phi)));
		}
		web.truncate(0);
		return recordAt(body, current, type);
	}

	/** Gives exact phi `phi` (a value, solved, so with a slot) a record value of type `type`, and queues it for its row. */
	function addRecordPhi(body:IrBody, phi:Int, type:Int):Void {
		var slot = slotOf[phi] - 1;
		if (records[slot] >= 0)
			return;
		records[slot] = body.newValue(body.valueName(IrValueId.of(phi)) + ".record", type);
		web.push(slot);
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

	/** Finds the block of each phi of `web` with none yet (phis lead their block). */
	function locateBlocks(body:IrBody):Void {
		var missing = false;
		for (slot in web)
			if (blocks[slot] < 0)
				missing = true;
		if (!missing)
			return;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
				var out:Int = body.output(row);
				if (out >= 0 && out < slotOf.length && slotOf[out] > 0)
					blocks[slotOf[out] - 1] = block;
				row = body.nextRow(row);
			}
		}
	}

	/** The fact of resolved `value`, solving it when not yet known. */
	function factOf(value:IrValueId):Int {
		var index:Int = value;
		if (!hasOrigins || index < 0)
			return NOT_EXACT;
		var body = requireBody();
		var fact = evaluate(body, value);
		if (fact == UNKNOWN) {
			solveWeb(body, viewedOrigin(body, value));
			fact = evaluate(body, value);
		}
		return fact;
	}

	/** The fact stored for `value`, or `UNSET`. */
	inline function stored(value:Int):Int
		return value < facts.length ? facts[value] - 4 : UNSET;

	function store(value:Int, fact:Int):Void {
		ensure(value);
		if (facts[value] == 0 && slotOf[value] == 0)
			touched.push(value);
		facts[value] = fact + 4;
	}

	/** Grows the tables over value ids to hold `value`, to the body's value count at least. */
	function ensure(value:Int):Void {
		if (value < facts.length)
			return;
		var from = facts.length, limit = value + 1, wanted = requireBody().valueLimit();
		if (limit < wanted)
			limit = wanted;
		if (limit < from * 2)
			limit = from * 2;
		facts.resize(limit);
		slotOf.resize(limit);
		for (index in from...limit) {
			facts[index] = 0;
			slotOf[index] = 0;
		}
	}

	/**
	 * The fact of `value` from its definition, reading phis from the table: a phi with no fact yet is `UNKNOWN` outside a web
	 * being solved, and its current fact inside one.
	 */
	function evaluate(body:IrBody, value:IrValueId):Int {
		var current = value;
		while (true) {
			var known = stored(current);
			if (known != UNSET)
				return known;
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
					return mayHoldObject(body.valueTypeId(current)) ? UNKNOWN : NOT_EXACT;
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
		readerNext.truncate(0);
		readerSlots.truncate(0);
		queue.truncate(0);
		addToWeb(head);
		var at = 0;
		while (at < web.length) {
			var slot = web[at++], phi = body.definingRow(IrValueId.of(slotValues[slot]));
			for (index in 0...body.operandCount(phi)) {
				var origin:Int = viewedOrigin(body, body.resolve(body.operand(phi, index)));
				var def = body.definingRow(IrValueId.of(origin));
				if (def < 0 || body.opcode(def) != IrOpcode.Phi)
					continue;
				var known = stored(origin);
				if (known == UNSET) {
					if (!mayHoldObject(body.valueTypeId(IrValueId.of(origin))))
						continue;
					addToWeb(origin);
				} else if (known != UNKNOWN) {
					continue;
				}
				// `phi` reads `origin`, a phi of this web: solve `phi` again when `origin` changes.
				var from = slotOf[origin] - 1;
				readerNext.push(readerHeads[from]);
				readerSlots.push(slot);
				readerHeads[from] = readerSlots.length - 1;
			}
		}
		var next = 0;
		while (next < queue.length) {
			var slot = queue[next++], value = slotValues[slot];
			queued[slot] = false;
			var phi = body.definingRow(IrValueId.of(value)), fact = UNKNOWN;
			for (index in 0...body.operandCount(phi)) {
				fact = meet(fact, evaluate(body, body.resolve(body.operand(phi, index))));
				if (fact == NOT_EXACT)
					break;
			}
			if (fact == stored(value))
				continue;
			facts[value] = fact + 4;
			var edge = readerHeads[slot];
			while (edge >= 0) {
				var reader = readerSlots[edge];
				if (!queued[reader]) {
					queued[reader] = true;
					queue.push(reader);
				}
				edge = readerNext[edge];
			}
		}
		for (slot in web)
			if (stored(slotValues[slot]) == UNKNOWN)
				facts[slotValues[slot]] = NOT_EXACT + 4;
		// Exact phis reading each other are one web, whichever was solved first.
		for (slot in web) {
			var value = slotValues[slot];
			if (stored(value) < 0)
				continue;
			var phi = body.definingRow(IrValueId.of(value));
			for (index in 0...body.operandCount(phi)) {
				var input:Int = body.resolve(body.operand(phi, index));
				if (stored(input) >= 0 && input < slotOf.length && slotOf[input] > 0)
					union(slot, slotOf[input] - 1);
			}
		}
		web.truncate(0);
	}

	/** Puts phi `value` in the web being solved: unknown, with a slot, no readers yet, and queued. */
	function addToWeb(value:Int):Void {
		store(value, UNKNOWN);
		var slot = slotOf[value] - 1;
		if (slot < 0) {
			slot = slots++;
			slotOf[value] = slot + 1;
			setAt(slotValues, slot, value);
			setAt(parents, slot, slot);
			setAt(records, slot, -1);
			setAt(blocks, slot, -1);
			setAt(readerHeads, slot, -1);
			if (queued.length <= slot)
				queued.push(false);
		}
		readerHeads[slot] = -1;
		web.push(slot);
		queue.push(slot);
		queued[slot] = true;
	}

	static inline function setAt(values:Array<Int>, index:Int, value:Int):Void {
		if (index < values.length)
			values[index] = value;
		else
			values.push(value);
	}

	/** Joins the webs of slots `a` and `b`; the lower root stands for both. */
	function union(a:Int, b:Int):Void {
		var left = rootOf(a), right = rootOf(b);
		if (left != right)
			parents[left > right ? left : right] = left < right ? left : right;
	}

	function rootOf(slot:Int):Int {
		var current = slot;
		while (parents[current] != current)
			current = parents[current];
		return current;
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

	/** Whether a value of type `type` can be an object or a view of one: a phi of any other type is not exact. */
	static inline function mayHoldObject(type:Int):Bool
		return switch IrTypeIds.type(type) {
			case Obj(_), Virtual(_), Structure(_): true;
			default: false;
		};
}
