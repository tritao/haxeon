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
@:nullSafety(Strict)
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

	/** By array value id, the pair its chain starts at, valid when `headBlocks` has the current `block` stamp. */
	final heads:Array<Int> = [];

	final headBlocks:Array<Int> = [];
	var block = 0;
	var proofs = 0;

	/** Bounds for a program whose calls of `pureCalls` resize no array (`IrLoopBounds.pureNativeCalls`). */
	public function new(pureCalls:Map<Int, Bool>) {
		loopTables = new IrLoopBoundsTables(pureCalls);
	}

	/** Starts the function `body`, whose graph `graph` is: the loops' proofs of the previous one are dropped. */
	public function startFunction(body:IrBody, graph:IrBodyGraph):Void
		loops = new IrLoopBounds(loopTables, body, graph);

	function functionLoops():IrLoopBounds {
		var started = loops;
		if (started == null)
			throw new compiler.core.InternalError("Array bounds are asked of no function: startFunction comes first");
		return started;
	}

	/** Starts a block: nothing is proved in it yet. */
	public function startBlock():Void {
		block++;
		if (block == 0x3FFFFFFF) {
			for (index in 0...headBlocks.length)
				headBlocks[index] = 0;
			block = 1;
		}
		proofs++;
		pairIndices.truncate(0);
		pairNext.truncate(0);
		pairProofs.truncate(0);
	}

	/** Steps past row `row`: one that may run code or shrink an array forgets every proof (`IrLoopBounds.keepsArrays`). */
	public function step(row:Int):Void
		if (!functionLoops().keepsArrays(row))
			proofs++;

	/** Whether a check since the last row that may shrink `array` proved `index` in range of it. */
	public function isProven(array:IrValueId, index:IrValueId):Bool {
		var found = find(array, index);
		return found >= 0 && pairProofs[found] == proofs;
	}

	public function prove(array:IrValueId, index:IrValueId):Void
		pairProofs[pair(array, index)] = proofs;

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
		pairNext.push(headBlocks[id] == block ? heads[id] : -1);
		pairProofs.push(proofs - 1);
		heads[id] = found;
		headBlocks[id] = block;
		return found;
	}

	/** Whether the loops around block `blockId` prove `index` in range of `array`. */
	public function provenByLoop(array:IrValueId, index:IrValueId, blockId:Int):Bool
		return functionLoops().proven(array, index, blockId);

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
