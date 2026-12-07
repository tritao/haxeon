package compiler.backend.wasm;

import compiler.core.InternalError;
import compiler.ir.cfg.IrBodyGraph;
import compiler.ir.model.IrBody;

/**
 * A write of a wasm32 root frame: value `value`, or null when it is `WasmRootFrame.NONE`, into slot `slot`; or, when `slot`
 * is `WasmRootFrame.COUNT`, the frame's count, which then covers every slot.
 */
typedef WasmRootStore = {
	final slot:Int;
	final value:Int;
}

/**
 * Where a wasm32 function writes its GC roots. Each root value has a slot of the frame, shared only by values never live
 * at the same safepoint. The prologue sets the count to 0, so a path that reaches no safepoint writes nothing more; a
 * safepoint writes only the slots it cannot know are right, each live value and a null for each other slot, and the
 * count where it cannot know the count covers every slot. The collector so sees exactly the safepoint's live references.
 * What each slot holds is a forward dataflow over the blocks: a definition makes its value's slot unknown, as do a merge
 * of paths that disagree and a handler's entry, which an exception reaches from anywhere in its try.
 *
 * Values of scalar places (negative ids) change without a definition, so every safepoint they are live at writes them.
 */
class WasmRootFrame {
	/** A store of null, clearing a slot. */
	public static inline final NONE = 0x7ffffff0;

	/** The slot of a store that writes the count. */
	public static inline final COUNT = -1;

	/** A slot whose content this plan does not know, or a count not known to cover every slot. */
	static inline final UNKNOWN = 0x7ffffff1;

	/** The count's entry in a state, after the slots': it covers every slot. */
	static inline final COVERED = 0x7ffffff2;

	public var slotCount(default, null) = 0;

	/** Each root value's slot. */
	public final slotOf:Map<Int, Int> = [];

	final pointStores:Map<Int, Map<Int, Array<WasmRootStore>>> = [];
	final ir:IrBody;
	final graph:IrBodyGraph;
	final live:Map<Int, Map<Int, Array<Int>>>;

	/**
	 * The plan of `ir`, whose reachable blocks `graph` (with handler edges) orders, for the live root values `live` gives per
	 * block id and instruction index; `values` are every root value, in a stable order.
	 */
	public function new(ir:IrBody, graph:IrBodyGraph, live:Map<Int, Map<Int, Array<Int>>>, values:Array<Int>) {
		this.ir = ir;
		this.graph = graph;
		this.live = live;
		assignSlots(values);
		var entry = ir.blockId(0), exits:Map<Int, Array<Int>> = [], changed = true;
		while (changed) {
			changed = false;
			for (id in graph.order) {
				var state = entryState(id, entry, exits);
				transfer(id, state, false);
				var previous = exits.get(id);
				if (previous == null || !same(previous, state)) {
					exits.set(id, state);
					changed = true;
				}
			}
		}
		for (id in graph.order)
			transfer(id, entryState(id, entry, exits), true);
	}

	/** The writes before instruction `instruction` of block `block` (an id), a safepoint, or null. */
	public function storesAt(block:Int, instruction:Int):Null<Array<WasmRootStore>> {
		var stores = pointStores.get(block);
		return stores == null ? null : stores.get(instruction);
	}

	/** Greedy slots in `values` order: the lowest slot no value live with it at one of its safepoints has. */
	function assignSlots(values:Array<Int>):Void {
		var pointsOf:Map<Int, Array<Array<Int>>> = [];
		for (blockLive in live)
			for (references in blockLive)
				for (value in references) {
					var points = pointsOf.get(value);
					if (points == null)
						pointsOf.set(value, points = []);
					points.push(references);
				}
		var taken:Array<Bool> = [];
		for (value in values) {
			for (index in 0...taken.length)
				taken[index] = false;
			var points = pointsOf.get(value);
			if (points != null)
				for (references in points)
					for (other in references) {
						var slot = slotOf.get(other);
						if (slot != null) {
							while (taken.length <= slot)
								taken.push(false);
							taken[slot] = true;
						}
					}
			var slot = 0;
			while (slot < taken.length && taken[slot])
				slot++;
			slotOf.set(value, slot);
			if (slot >= slotCount)
				slotCount = slot + 1;
		}
	}

	/**
	 * What the slots and the count hold where block `id` begins: nothing known at the entry and in a handler, else what its
	 * visited predecessors agree on.
	 */
	function entryState(id:Int, entry:Int, exits:Map<Int, Array<Int>>):Array<Int> {
		if (id == entry || graph.isHandler(id))
			return unknown();
		var state:Null<Array<Int>> = null;
		for (index in 0...graph.predecessorCount(id)) {
			var exit = exits.get(graph.predecessor(id, index));
			if (exit == null)
				continue;
			if (state == null)
				state = exit.copy();
			else
				for (slot in 0...slotCount + 1)
					if (state[slot] != exit[slot])
						state[slot] = UNKNOWN;
		}
		return state == null ? unknown() : state;
	}

	function unknown():Array<Int>
		return [for (_ in 0...slotCount + 1) UNKNOWN];

	/** Block `id` run from `state`, which becomes its exit; with `record`, the writes it needs are kept. */
	function transfer(id:Int, state:Array<Int>, record:Bool):Void {
		var block = graph.indexOf(id),
			blockLive = live.get(id),
			wanted = [for (_ in 0...slotCount) NONE],
			terminator = ir.terminatorRow(block),
			row = ir.firstRow(block),
			index = 0;
		while (row >= 0 && row != terminator) {
			var references = blockLive == null ? null : blockLive.get(index);
			if (references != null) {
				for (slot in 0...slotCount)
					wanted[slot] = NONE;
				for (value in references)
					wanted[slotFor(value)] = value;
				var stores:Array<WasmRootStore> = [];
				for (slot in 0...slotCount) {
					var value = wanted[slot];
					if (value == NONE ? state[slot] != NONE : value < 0 || state[slot] != value) {
						stores.push({slot: slot, value: value});
						state[slot] = value < 0 ? UNKNOWN : value;
					}
				}
				if (state[slotCount] != COVERED) {
					stores.push({slot: COUNT, value: NONE});
					state[slotCount] = COVERED;
				}
				if (record && stores.length > 0)
					storesIn(pointStores, id).set(index, stores);
			}
			var output = ir.output(row);
			if (output.exists()) {
				var value:Int = output, slot = slotOf.get(value);
				if (slot != null && state[slot] == value)
					state[slot] = UNKNOWN;
			}
			row = ir.nextRow(row);
			index++;
		}
	}

	function slotFor(value:Int):Int {
		var slot = slotOf.get(value);
		if (slot == null)
			throw new InternalError('Root value $value has no frame slot');
		return slot;
	}

	static function storesIn<T>(stores:Map<Int, Map<Int, T>>, block:Int):Map<Int, T> {
		var blockStores = stores.get(block);
		if (blockStores == null)
			stores.set(block, blockStores = []);
		return blockStores;
	}

	static function same(left:Array<Int>, right:Array<Int>):Bool {
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}
}
