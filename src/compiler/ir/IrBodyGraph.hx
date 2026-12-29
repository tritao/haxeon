package compiler.ir;

import compiler.core.InternalError;
import compiler.ir.IrBody;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.analysis.IrLoopForest;

/**
 * Reachable normal and trap-entry edges of one body, with immediate dominators, by block id.
 *
 * Block ids are small within a function (the IR hands them out from one past the largest), so every table here is an array
 * indexed by id: lookups neither hash nor box. The edges of all blocks are in two flat arrays, one of successors and one of
 * predecessors, each block's a run of them (`successorCount`, `successor`). `reset` refills the tables for another body without
 * giving their storage back, so one graph (`IrPassScratch.bodyGraph`) serves every function of a pass.
 */
class IrBodyGraph {
	/** The reachable blocks in reverse postorder, the entry first. */
	public final order:Array<Int> = [];

	/** Per block id, its index in the body, or -1 for an id no block has. */
	final indices:Array<Int> = [];

	final reachable:Array<Bool> = [];
	final successorStart:Array<Int> = [];
	final successorCounts:Array<Int> = [];
	final successorTargets:Array<Int> = [];
	final predecessorStart:Array<Int> = [];
	final predecessorCounts:Array<Int> = [];
	final predecessorSources:Array<Int> = [];
	final edgeFrom:Array<Int> = [];
	final edgeTo:Array<Int> = [];
	final stack:Array<Int> = [];
	final next:Array<Int> = [];

	/** Immediate dominators by id, -1 for an unreachable block; computed the first time one is asked for. */
	final dominators:Array<Int> = [];

	final rank:Array<Int> = [];

	/** Whether a reachable block begins a try region, so a handler can be entered from inside it. */
	public var hasTry(default, null) = false;

	/**
	 * With `handlerEdges` (`reset`): whether each block has one innermost active handler at its entry whatever path
	 * reaches it, and each `EndTry` ends the innermost try, so the handler every row throws to is known statically.
	 */
	public var staticHandlers(default, null) = true;

	/** Per block id, with `handlerEdges`: the innermost handler active at its entry, or -1. */
	final entryHandlers:Array<Int> = [];

	/** Per handler id, with `handlerEdges`: the handler active where its try began, which is active again inside it. */
	final outerHandlers:Array<Int> = [];

	final handlers:Array<Bool> = [];

	/** Per block id, with `handlerEdges`: the innermost handler active at its terminator, or -1. */
	final exitHandlers:Array<Int> = [];

	var handlerEdges = false;
	var hasDominators = false;
	var body:Null<IrBody> = null;

	public function new() {}

	/** The loops of the graph, once asked for (`loopForest`). */
	var loops:Null<IrLoopForest> = null;

	/** Drops the reference to the last analyzed body so TLS-retained graphs do not pin dead IR slabs. */
	public inline function releaseBody():Void {
		body = null;
		loops = null;
	}

	/**
	 * Whether this is the graph of `body` without handler edges, reset and not released since: for passes that run one after the
	 * other over a body whose blocks, terminators and try regions none of them changes, which is for the caller to know.
	 */
	public inline function holds(body:IrBody):Bool
		return this.body == body && !handlerEdges;

	/** The natural loops of the body the graph holds, found the first time they are asked for. */
	public function loopForest():IrLoopForest {
		var known = loops, body = this.body;
		if (known != null)
			return known;
		if (body == null)
			throw new InternalError("The graph has no body");
		return loops = new IrLoopForest(body, this);
	}

	/**
	 * The graph of `body`, replacing the one this held. A handler is a successor of the block that begins its try; with
	 * `handlerEdges` it is also one of every block that runs while it is the innermost active handler, which is where an
	 * exception can enter it from (`staticHandlers`, `handlerAtEntry`).
	 */
	public function reset(body:IrBody, handlerEdges = false):IrBodyGraph {
		this.body = body;
		this.handlerEdges = handlerEdges;
		loops = null;
		var count = body.blockCount();
		if (count == 0)
			throw new InternalError("IR function has no entry block");
		var size = 0;
		for (block in 0...count) {
			var id = body.blockId(block);
			if (id < 0)
				throw new InternalError('Negative IR block id $id');
			if (id >= size)
				size = id + 1;
		}
		IrPassScratch.filledInts(indices, size, -1);
		IrPassScratch.filledBools(reachable, size, false);
		IrPassScratch.filledInts(successorStart, size, 0);
		IrPassScratch.filledInts(successorCounts, size, 0);
		IrPassScratch.filledInts(predecessorStart, size, 0);
		IrPassScratch.filledInts(predecessorCounts, size, 0);
		successorTargets.truncate(0);
		predecessorSources.truncate(0);
		hasDominators = false;
		hasTry = false;
		staticHandlers = true;
		if (handlerEdges) {
			IrPassScratch.filledInts(entryHandlers, size, -2);
			IrPassScratch.filledInts(outerHandlers, size, -2);
			IrPassScratch.filledInts(exitHandlers, size, -1);
			IrPassScratch.filledBools(handlers, size, false);
		}
		for (block in 0...count) {
			var id = body.blockId(block);
			if (indices[id] >= 0)
				throw new InternalError('Duplicate IR block $id');
			indices[id] = block;
		}
		order.truncate(0);
		visit(body.blockId(0));
		order.reverse();
		return this;
	}

	/** The index in the body of block `id`, which must be one of its blocks. */
	public function indexOf(id:Int):Int {
		var found = id >= 0 && id < indices.length ? indices[id] : -1;
		if (found < 0)
			throw new InternalError('Unknown IR block $id');
		return found;
	}

	public inline function contains(id:Int):Bool
		return id >= 0 && id < indices.length && indices[id] >= 0;

	public inline function isReachable(id:Int):Bool
		return id >= 0 && id < reachable.length && reachable[id];

	/** With `handlerEdges`: the innermost handler active at the entry of block `id`, or -1. */
	public function handlerAtEntry(id:Int):Int {
		requireHandlerEdges();
		return entryHandlers[id];
	}

	/** With `handlerEdges`: the handler active again inside handler `handler`, the one its try began under, or -1. */
	public function outerHandler(handler:Int):Int {
		requireHandlerEdges();
		return outerHandlers[handler];
	}

	function requireHandlerEdges():Void
		if (!handlerEdges)
			throw new InternalError("Handler facts need a graph reset with handler edges");

	/**
	 * The source of an edge that makes the graph irreducible, or -1 when it is reducible: in reverse postorder an edge whose
	 * target is not later than its source closes a cycle, and the graph is reducible exactly when every such edge's target
	 * dominates its source, which makes the target the cycle's header. `irreducibleTarget` names that edge's target.
	 */
	public function irreducibleSource():Int {
		var rank = IrPassScratch.filledInts(ranks, reachable.length, -1);
		for (index in 0...order.length)
			rank[order[index]] = index;
		for (index in 0...order.length) {
			var from = order[index];
			for (edge in 0...successorCount(from)) {
				var to = successor(from, edge);
				if (rank[to] <= index && !dominates(to, from)) {
					irreducibleTarget = to;
					return from;
				}
			}
		}
		irreducibleTarget = -1;
		return -1;
	}

	/**
	 * With `handlerEdges`: a handler block that does not begin with its `Catch`, or -1. A handler is entered only by an
	 * exception, so it takes the exception first and has no phis, which no edge an exception takes could assign.
	 */
	public function handlerWithoutCatch():Int {
		requireHandlerEdges();
		var body = this.body;
		if (body == null)
			throw new InternalError("The graph has no body");
		for (id in order)
			if (handlers[id] && body.opcode(body.firstRow(indexOf(id))) != IrOpcode.Catch)
				return id;
		return -1;
	}

	/** The target of the edge the last `irreducibleSource` found, or -1. */
	public var irreducibleTarget(default, null) = -1;

	final ranks:Array<Int> = [];

	/** With `handlerEdges`: whether block `id` is the handler of a try. */
	public function isHandler(id:Int):Bool
		return handlerEdges && id >= 0 && id < handlers.length && handlers[id];

	public function successorCount(id:Int):Int {
		if (!isReachable(id))
			throw new InternalError('IR block $id is not reachable');
		return successorCounts[id];
	}

	public inline function successor(id:Int, index:Int):Int
		return successorTargets[successorStart[id] + index];

	public inline function predecessorCount(id:Int):Int
		return id >= 0 && id < predecessorCounts.length ? predecessorCounts[id] : 0;

	public inline function predecessor(id:Int, index:Int):Int
		return predecessorSources[predecessorStart[id] + index];

	/** The immediate dominator of `id`, the entry for itself, or -1 when `id` is not reachable. */
	public function immediateDominator(id:Int):Int {
		if (!hasDominators) {
			computeDominators();
			hasDominators = true;
		}
		return id >= 0 && id < dominators.length ? dominators[id] : -1;
	}

	public function dominates(definition:Int, use:Int):Bool {
		if (!isReachable(use))
			return false;
		while (use != definition) {
			var parent = immediateDominator(use);
			if (parent == use)
				return false;
			use = parent;
		}
		return true;
	}

	/** Immediate dominators by the iterative algorithm of Cooper, Harvey and Kennedy, over reverse postorder ranks. */
	function computeDominators():Void {
		var size = indices.length,
			table = IrPassScratch.filledInts(dominators, size, -1),
			rank = IrPassScratch.filledInts(this.rank, size, -1);
		for (index in 0...order.length)
			rank[order[index]] = index;
		table[order[0]] = order[0];
		var changed = true;
		while (changed) {
			changed = false;
			for (index in 1...order.length) {
				var id = order[index], parent = -1;
				for (index in 0...predecessorCount(id)) {
					var pred = predecessor(id, index);
					if (table[pred] >= 0)
						parent = parent < 0 ? pred : intersect(table, rank, parent, pred);
				}
				if (parent >= 0 && table[id] != parent) {
					table[id] = parent;
					changed = true;
				}
			}
		}
	}

	static function intersect(table:Array<Int>, rank:Array<Int>, left:Int, right:Int):Int {
		while (left != right) {
			while (rank[left] > rank[right])
				left = table[left];
			while (rank[right] > rank[left])
				right = table[right];
		}
		return left;
	}

	function visit(entry:Int):Void {
		edgeFrom.truncate(0);
		edgeTo.truncate(0);
		stack.truncate(0);
		next.truncate(0);
		if (handlerEdges)
			entryHandlers[entry] = -1;
		prepareVisit(entry);
		stack.push(entry);
		next.push(0);
		while (stack.length > 0) {
			var top = stack.length - 1, id = stack[top];
			if (next[top] < successorCounts[id]) {
				var target = successor(id, next[top]);
				next[top]++;
				edgeFrom.push(id);
				edgeTo.push(target);
				predecessorCounts[target]++;
				if (handlerEdges)
					enter(target, handlers[target] ? outerHandlers[target] : exitHandlers[id]);
				if (!reachable[target]) {
					prepareVisit(target);
					stack.push(target);
					next.push(0);
				}
			} else {
				order.push(id);
				stack.pop();
				next.pop();
			}
		}
		var offset = 0;
		for (id in 0...predecessorCounts.length) {
			predecessorStart[id] = offset;
			offset += predecessorCounts[id];
			predecessorCounts[id] = 0;
		}
		predecessorSources.resize(offset);
		for (edge in 0...edgeFrom.length) {
			var target = edgeTo[edge];
			predecessorSources[predecessorStart[target] + predecessorCounts[target]] = edgeFrom[edge];
			predecessorCounts[target]++;
		}
	}

	/**
	 * Marks the block reachable and appends its successors, each once, as its run: the terminator's distinct targets, then
	 * the handler of each try region begun in the block and, with `handlerEdges`, each handler active while it runs.
	 */
	function prepareVisit(id:Int):Void {
		var body = this.body, block = indexOf(id);
		if (body == null)
			throw new InternalError("The graph visited a block before it was given a body");
		reachable[id] = true;
		var terminator = body.terminatorRow(block);
		if (terminator < 0)
			throw new InternalError('Reachable IR block $id has no terminator');
		var start = successorTargets.length;
		successorStart[id] = start;
		switch body.opcode(terminator) {
			case IrOpcode.Jump:
				successorTargets.push(body.aux(terminator));
			case IrOpcode.Branch:
				var yes = body.auxInt(terminator, 0), no = body.auxInt(terminator, 1);
				successorTargets.push(yes);
				if (yes != no)
					successorTargets.push(no);
			case IrOpcode.Switch:
				// IrSwitch.successors: the targets in order, each once, then the otherwise unless it is one of them.
				var count = body.auxInt(terminator, 1);
				for (index in 0...count)
					pushOnce(body.auxInt(terminator, 2 + index), start);
				pushOnce(body.auxInt(terminator, 0), start);
			default:
		}
		var row = body.firstRow(block), active = handlerEdges ? entryHandlers[id] : -1;
		while (row != terminator) {
			if (active >= 0)
				pushOnce(active, start);
			if (body.opcode(row) == IrOpcode.BeginTry) {
				hasTry = true;
				var handler = body.auxInt(row, 0), after = body.auxInt(row, 1);
				if (!contains(after))
					throw new InternalError('Unknown IR block $after');
				pushOnce(handler, start);
				if (handlerEdges) {
					beginTry(handler, active);
					active = handler;
				}
			} else if (handlerEdges && body.opcode(row) == IrOpcode.EndTry) {
				var handler = body.auxInt(row, 0);
				// An EndTry ends the innermost try, whose handler gives way to the one it began under.
				if (handler != active || outerHandlers[handler] < -1)
					staticHandlers = false;
				else
					active = outerHandlers[handler];
			}
			row = body.nextRow(row);
		}
		if (active >= 0)
			pushOnce(active, start);
		if (handlerEdges)
			exitHandlers[id] = active;
		for (index in start...successorTargets.length)
			if (!contains(successorTargets[index]))
				throw new InternalError('Unknown IR block ${successorTargets[index]}');
		successorCounts[id] = successorTargets.length - start;
	}

	/** Records that a try with `handler` begins where `outer` is the innermost handler. */
	function beginTry(handler:Int, outer:Int):Void {
		if (outerHandlers[handler] >= -1 && outerHandlers[handler] != outer)
			staticHandlers = false;
		outerHandlers[handler] = outer;
		handlers[handler] = true;
		// Reached before its try was seen, as an ordinary block: its entry must be the outer handler too.
		if (entryHandlers[handler] >= -1 && entryHandlers[handler] != outer)
			staticHandlers = false;
	}

	/** Gives block `id` the innermost handler `handler` at its entry, the first time; another one makes them dynamic. */
	function enter(id:Int, handler:Int):Void {
		if (entryHandlers[id] < -1)
			entryHandlers[id] = handler;
		else if (entryHandlers[id] != handler)
			staticHandlers = false;
	}

	function pushOnce(target:Int, start:Int):Void {
		for (index in start...successorTargets.length)
			if (successorTargets[index] == target)
				return;
		successorTargets.push(target);
	}
}
