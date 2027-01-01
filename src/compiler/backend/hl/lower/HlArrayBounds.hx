package compiler.backend.hl.lower;

import compiler.ir.analysis.IrLoopBounds;
import compiler.ir.analysis.IrLoopBounds.IrLoopBoundsTables;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrBody;
import compiler.ir.IrValueId;

/**
 * What both HashLink backends know of the array bounds in the block being lowered: the array and index pairs a check proved
 * in range since the last row that may shrink an array (`IrLoopBounds.keepsArrays`), and the loops' proofs (`IrLoopBounds`),
 * made when an access first asks. A read and a write alike test again after such a row (ADR 0031). One serves every function
 * lowered: `startFunction` and `startBlock` empty it.
 */
class HlArrayBounds {
	/** What the loops' proofs of one function after another share. */
	final loopTables:IrLoopBoundsTables;

	/** The loops' proofs of the function being lowered, from `startFunction`. */
	var loops:Null<IrLoopBounds> = null;

	/** The block's pairs, numbered in the order first met; chained by array value from `heads`. */
	final pairIndices:Array<Int> = [];

	final pairNext:Array<Int> = [];

	/** The `proofs` stamp at which each pair was proved in range: it holds while the stamp is current. */
	final pairProofs:Array<Int> = [];

	/**
	 * The `proofs` stamp at which each pair was proved an element of a value array: its view resolved to one, and the index is in
	 * range (`proveElement`). `pairPresent` is the same for an element also known to be written.
	 */
	final pairElements:Array<Int> = [];

	final pairPresent:Array<Int> = [];

	/** By array value id, the pair its chain starts at, valid when `headBlocks` has the current `block` stamp. */
	final heads:Array<Int> = [];

	final headBlocks:Array<Int> = [];

	/** The array each pair is of, for `endBlock`. */
	final pairArrays:Array<Int> = [];

	/**
	 * By block id, the value array elements proved where the block ends, three numbers each: the array, the index, and 1 when it is
	 * known to be written. A block entered from that one alone starts with them.
	 */
	final exits:Map<Int, Array<Int>> = [];

	var graph:Null<IrBodyGraph> = null;
	var body:Null<IrBody> = null;

	/** Whether the block began a try: its handler may be entered after anything the try did. */
	public var beganTry(default, null) = false;

	var block = 0;
	var proofs = 0;

	/** Bounds for a program whose calls of `pureCalls` resize no array (`IrLoopBounds.pureNativeCalls`). */
	public function new(pureCalls:Map<Int, Bool>) {
		loopTables = new IrLoopBoundsTables(pureCalls);
	}

	/** Starts the function `body`, whose graph `graph` is: the loops' proofs of the previous one are dropped. */
	public function startFunction(body:IrBody, graph:IrBodyGraph):Void {
		loops = new IrLoopBounds(loopTables, body, graph);
		this.body = body;
		this.graph = graph;
		exits.clear();
	}

	function functionLoops():IrLoopBounds {
		var started = loops;
		if (started == null)
			throw new compiler.core.InternalError("Array bounds are asked of no function: startFunction comes first");
		return started;
	}

	/** Starts block `id`: nothing is proved in it but the elements the one block before it, if it has just one, left proved. */
	public function startBlock(id:Int):Void {
		clearProofs();
		beganTry = false;
		var entered = graph;
		if (entered == null || entered.predecessorCount(id) != 1)
			return;
		var proved = exits.get(entered.predecessor(id, 0));
		if (proved == null)
			return;
		var at = 0;
		while (at < proved.length) {
			proveElement(IrValueId.of(proved[at]), IrValueId.of(proved[at + 1]), proved[at + 2] == 1);
			at += 3;
		}
	}

	/** Ends block `id`: the value array elements still proved are so where a block it alone leads to starts. */
	public function endBlock(id:Int):Void {
		if (beganTry)
			return;
		// Made for the first element: few blocks prove any, and every block of every function comes here.
		var proved:Null<Array<Int>> = null;
		for (found in 0...pairIndices.length)
			if (pairElements[found] == proofs) {
				if (proved == null)
					proved = [];
				proved.push(pairArrays[found]);
				proved.push(pairIndices[found]);
				proved.push(pairPresent[found] == proofs ? 1 : 0);
			}
		if (proved != null)
			exits.set(id, proved);
	}

	function clearProofs():Void {
		block++;
		if (block == 0x3FFFFFFF) {
			for (index in 0...headBlocks.length)
				headBlocks[index] = 0;
			block = 1;
		}
		proofs++;
		pairIndices.truncate(0);
		pairArrays.truncate(0);
		pairNext.truncate(0);
		pairProofs.truncate(0);
		pairElements.truncate(0);
		pairPresent.truncate(0);
	}

	/** Steps past row `row`: one that may run code or shrink an array forgets every proof (`IrLoopBounds.keepsArrays`). */
	public function step(row:Int):Void {
		if (!functionLoops().keepsArrays(row))
			proofs++;
		var stepped = body;
		if (stepped != null && stepped.opcode(row) == compiler.ir.IrOpcode.BeginTry)
			beganTry = true;
	}

	/** Whether a check since the last row that may shrink `array` proved `index` in range of it. */
	public function isProven(array:IrValueId, index:IrValueId):Bool {
		var found = find(array, index);
		return found >= 0 && pairProofs[found] == proofs;
	}

	public function prove(array:IrValueId, index:IrValueId):Void
		pairProofs[pair(array, index)] = proofs;

	/** Whether a value array access since the last row that may shrink an array proved the element there, and written if `present`. */
	public function isElement(array:IrValueId, index:IrValueId, present:Bool):Bool {
		var found = find(array, index);
		return found >= 0 && (present ? pairPresent : pairElements)[found] == proofs;
	}

	/** Records that the element is in range of the value array `array` leads to, and, if `present`, that it was written. */
	public function proveElement(array:IrValueId, index:IrValueId, present:Bool):Void {
		var found = pair(array, index);
		pairProofs[found] = proofs;
		pairElements[found] = proofs;
		if (present)
			pairPresent[found] = proofs;
	}

	/**
	 * The number of the pair `array` and `index` in the block, the same for every access to it: a backend keys what it keeps
	 * per pair by it.
	 */
	public function pair(array:IrValueId, index:IrValueId):Int {
		var found = find(array, index);
		if (found >= 0)
			return found;
		var id:Int = array;
		while (heads.length <= id) {
			heads.push(-1);
			headBlocks.push(0);
		}
		found = pairIndices.length;
		pairIndices.push((index:Int));
		pairArrays.push(id);
		pairNext.push(headBlocks[id] == block ? heads[id] : -1);
		pairProofs.push(proofs - 1);
		pairElements.push(proofs - 1);
		pairPresent.push(proofs - 1);
		heads[id] = found;
		headBlocks[id] = block;
		return found;
	}

	/** The array and the index of pair number `pair` (`pair`), by value id. */
	public inline function pairArray(pair:Int):Int
		return pairArrays[pair];

	public inline function pairIndex(pair:Int):Int
		return pairIndices[pair];

	/** Whether the loops around block `blockId` prove `index` in range of `array`. */
	public function provenByLoop(array:IrValueId, index:IrValueId, blockId:Int):Bool
		return functionLoops().proven(array, index, blockId);

	/** Whether block `blockId` lies inside a loop in the current function's CFG. */
	public function inLoop(blockId:Int):Bool {
		var current = graph;
		return current != null && current.loopForest().loopOf(blockId) >= 0;
	}

	function find(array:IrValueId, index:IrValueId):Int {
		var id:Int = array;
		if (id >= heads.length || headBlocks[id] != block)
			return -1;
		var at = heads[id];
		while (at >= 0) {
			if (pairIndices[at] == (index:Int))
				return at;
			at = pairNext[at];
		}
		return -1;
	}
}
