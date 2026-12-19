package compiler.ir.analysis;

import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrPassScratch;

/**
 * Reusable dominance frontiers and dominator-tree children over an `IrBodyGraph`, indexed by block id.
 *
 * Mirrors `IrBodyGraph`'s flat-array scratch design so SSA-rewriting passes (`IrScalarReplacement`, `IrEscapeSroa`)
 * reuse one instance per worker without per-function allocations.
 */
class IrDominanceTree {
	/** Per block id, its dominance frontier in discovery order as a linked run in `frontierTargets`/`frontierNext`. */
	final frontierHead:Array<Int> = [];

	final frontierTail:Array<Int> = [];
	final frontierNext:Array<Int> = [];
	final frontierTargets:Array<Int> = [];

	/** Per block id, its children in the dominator tree as a slice of `childList`. */
	final childStart:Array<Int> = [];

	final childCount:Array<Int> = [];
	final childList:Array<Int> = [];

	public function new() {}

	/** Resets `graph` for `body`, builds dominance frontiers and dominator-tree children, and returns `maxBlockId + 1`. */
	public function reset(body:IrBody, graph:IrBodyGraph):Int {
		graph.reset(body);
		var size = 0;
		for (block in 0...body.blockCount())
			if (body.blockId(block) >= size)
				size = body.blockId(block) + 1;
		IrPassScratch.filledInts(frontierHead, size, -1);
		IrPassScratch.filledInts(frontierTail, size, -1);
		frontierNext.truncate(0);
		frontierTargets.truncate(0);
		var order = graph.order;
		for (id in order) {
			if (graph.predecessorCount(id) < 2)
				continue;
			for (index in 0...graph.predecessorCount(id)) {
				var runner = graph.predecessor(id, index), guard = 0;
				while (graph.isReachable(runner) && runner != graph.immediateDominator(id) && guard <= order.length) {
					addFrontier(runner, id);
					var parent = graph.immediateDominator(runner);
					if (parent < 0 || parent == runner)
						break;
					runner = parent;
					guard++;
				}
			}
		}
		IrPassScratch.filledInts(childStart, size, 0);
		IrPassScratch.filledInts(childCount, size, 0);
		for (id in order) {
			var parent = graph.immediateDominator(id);
			if (parent >= 0 && parent != id)
				childCount[parent]++;
		}
		var offset = 0;
		for (id in 0...size) {
			childStart[id] = offset;
			offset += childCount[id];
			childCount[id] = 0;
		}
		childList.resize(offset);
		for (id in order) {
			var parent = graph.immediateDominator(id);
			if (parent >= 0 && parent != id)
				childList[childStart[parent] + childCount[parent]++] = id;
		}
		return size;
	}

	public inline function frontierFirst(block:Int):Int
		return frontierHead[block];

	public inline function frontierTarget(entry:Int):Int
		return frontierTargets[entry];

	public inline function frontierStep(entry:Int):Int
		return frontierNext[entry];

	public inline function childrenCount(block:Int):Int
		return childCount[block];

	public inline function childAt(block:Int, index:Int):Int
		return childList[childStart[block] + index];

	/** Whether `ancestor` dominates `block` in `graph` (reflexive, bounded by `graph.order.length`). */
	public static function dominates(graph:IrBodyGraph, ancestor:Int, block:Int):Bool {
		var current = block, guard = 0, limit = graph.order.length;
		while (guard <= limit) {
			if (current == ancestor)
				return true;
			var parent = graph.immediateDominator(current);
			if (parent < 0 || parent == current)
				return false;
			current = parent;
			guard++;
		}
		return false;
	}

	function addFrontier(block:Int, target:Int):Void {
		var entry = frontierHead[block];
		while (entry >= 0) {
			if (frontierTargets[entry] == target)
				return;
			entry = frontierNext[entry];
		}
		var added = frontierTargets.length;
		frontierTargets.push(target);
		frontierNext.push(-1);
		if (frontierTail[block] >= 0)
			frontierNext[frontierTail[block]] = added;
		else
			frontierHead[block] = added;
		frontierTail[block] = added;
	}
}
