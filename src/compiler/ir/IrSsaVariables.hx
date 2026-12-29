package compiler.ir;

import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.ir.Ir;
import compiler.ir.IrIteratorReplacement.IrIteratorStore;
import compiler.types.TypedAst.TypedLocal;

/**
 * A lookup through a loop or an open block needs an output before it knows the inputs. Keep these
 * placeholders in creation order in a growable flat pool reset via `count = 0`, with a range of input
 * edges only for joins that need one.
 */
class IrPendingPhis {
	public var count(default, null) = 0;
	public var inputCount(default, null) = 0;
	public var blocks:Array<Int> = [];
	public var variables:Array<Int> = [];
	public var outputs:Array<IrValue> = [];
	public var starts:Array<Int> = [];
	public var ends:Array<Int> = [];
	public var removed:Array<Bool> = [];
	public var inputBlocks:Array<Int> = [];
	public var inputValues:Array<IrValue> = [];

	/** The surviving phi IDs, in creation order until placement. */
	public var active:Array<Int> = [];
	public final byBlock:(Int, Int) -> Int;

	public function new() {
		byBlock = (a, b) -> blocks[a] == blocks[b] ? a - b : blocks[a] - blocks[b];
	}

	public function add(block:Int, variable:Int, output:IrValue):Int {
		var id = count++;
		if (id < blocks.length) {
			blocks[id] = block;
			variables[id] = variable;
			starts[id] = 0;
			ends[id] = 0;
			removed[id] = false;
		} else {
			blocks.push(block);
			variables.push(variable);
			starts.push(0);
			ends.push(0);
			removed.push(false);
		}
		outputs.push(output);
		return id;
	}

	public inline function addInput(block:Int, value:IrValue):Void {
		var index = inputCount++;
		if (index < inputBlocks.length)
			inputBlocks[index] = block;
		else
			inputBlocks.push(block);
		inputValues.push(value);
	}

	public function reset():Void {
		if (count > 0) {
			outputs.truncate(0);
			count = 0;
		}
		if (inputCount > 0) {
			inputValues.truncate(0);
			inputCount = 0;
		}
		if (active.length > 0)
			active.truncate(0);
	}

	public inline function isOversized(phiLimit:Int = 512, inputLimit:Int = 2048):Bool
		return blocks.length > phiLimit || inputBlocks.length > inputLimit || active.length > phiLimit;

	/** Drops backing arrays if an outlier function grew the pool past its steady-state bounds. */
	public function trimIfOversized(phiLimit:Int = 512, inputLimit:Int = 2048):Void {
		reset();
		if (blocks.length > phiLimit) {
			blocks = [];
			variables = [];
			outputs = [];
			starts = [];
			ends = [];
			removed = [];
		}
		if (inputBlocks.length > inputLimit) {
			inputBlocks = [];
			inputValues = [];
		}
		if (active.length > phiLimit)
			active = [];
	}
}

/**
 * Local variables of one function in SSA form, by the algorithm of Braun et al., "Simple and Efficient Construction of
 * Static Single Assignment Form" (CC 2013): a write makes a value the variable's current one in its block; a read finds
 * it in the block or through the block's predecessors, making a phi where they meet. A block is sealed once all its
 * predecessors are known; a read in a block that is not makes an incomplete phi, completed when the block is sealed.
 * Trivial phis (all inputs one value, or the phi itself) are replaced by that value, and every use is rewritten when the
 * function is finished. Lookups are iterative: generated functions can chain thousands of blocks. The tables are kept in
 * `IrBuilderScratch` and reused from function to function.
 */
class IrSsaVariables {
	final scratch:IrBuilderScratch;

	/** The builder whose locals these are, which numbers every value of the function, a phi's too. */
	final builder:IrBuilder;

	var variableCount = 0;
	var blockCount = 0;

	public final phis:IrPendingPhis;

	/** Phis read while their block was unsealed, completed when it is sealed. */
	final incomplete:Array<Int>;

	/** Whether a phi already handed out was replaced, so its uses must be rewritten. */
	var exposedReplaced = false;

	public function new(scratch:IrBuilderScratch, builder:IrBuilder) {
		this.scratch = scratch;
		this.builder = builder;
		this.phis = scratch.phis;
		this.incomplete = scratch.incomplete;
		scratch.reset();
	}

	/** Interned IR type id via this worker's `IrBodyBuilder` cache, avoiding `IrTypeIds.lock` on hits. */
	public inline function typeId(type:IrType):Int
		return scratch.rows.typeId(type);

	/** The variable of `local`, numbered the first time it is seen. */
	public function variable(local:TypedLocal, type:IrType):Int {
		var slots = scratch.slots, known = slots.get(local);
		if (known != null)
			return known;
		var id = variableCount++;
		slots.set(local, id);
		scratch.variableLocals.push(local);
		scratch.variableNames.push(local.text);
		scratch.variableTypes.push(type);
		scratch.undefinedValues.push(null);
		return id;
	}

	public inline function variableName(variable:Int):String
		return scratch.variableNames[variable];

	public inline function variableType(variable:Int):IrType
		return scratch.variableTypes[variable];

	/** A new value with no local behind it: a temporary, which has no name. */
	public inline function newValue(type:IrType):IrValue
		return builder.freshValue("", type);

	/** Whether `block` defines `variable` itself (or a lookup through it already recorded the value it ends with). */
	public inline function definesIn(block:Int, variable:Int):Bool
		return scratch.definitions.get(block, variable) != null;

	public function removePhisOf(variable:Int):Void
		for (phi in 0...phis.count)
			if (phis.variables[phi] == variable)
				phis.removed[phi] = true;

	/** Adds block `id`; `sealed` when no predecessor will be added after the first read in it. */
	public function addBlock(id:Int, sealed:Bool):Void {
		if (id != blockCount)
			throw new InternalError('SSA block $id added out of order');
		blockCount++;
		scratch.sealed.push(sealed);
		scratch.collecting.push(0);
		scratch.selected.push(false);
		scratch.lookedThrough.push(false);
		scratch.predecessorCounts.push(0);
		scratch.firstPredecessors.push(-1);
		scratch.predEdgeHead.push(-1);
		scratch.predEdgeTail.push(-1);
	}

	public inline function isSealed(block:Int):Bool
		return scratch.sealed[block];

	/**
	 * Records the edge `from` to `to`. An edge into a sealed block is only sound while no read has looked through that
	 * block's predecessors; after that, the block must have been made open.
	 */
	public function addEdge(from:Int, to:Int):Void {
		if (scratch.sealed[to] && scratch.selected[to] && scratch.lookedThrough[to])
			throw new InternalError('Edge from SSA block $from into block $to, which was sealed and read through');
		var count = scratch.predecessorCounts[to];
		if (count == 0)
			scratch.firstPredecessors[to] = from;
		else {
			var edge = scratch.predEdgeValue.length;
			scratch.predEdgeValue.push(from);
			scratch.predEdgeNext.push(-1);
			var tail = scratch.predEdgeTail[to];
			if (tail < 0)
				scratch.predEdgeHead[to] = edge;
			else
				scratch.predEdgeNext[tail] = edge;
			scratch.predEdgeTail[to] = edge;
		}
		scratch.predecessorCounts[to] = count + 1;
		scratch.edgeFrom.push(from);
		scratch.edgeTo.push(to);
	}

	/** Marks `block` as the one being emitted; a block created sealed is sealed from now on. */
	public inline function select(block:Int):Void
		scratch.selected[block] = true;

	public function write(variable:Int, block:Int, value:IrValue):Void
		scratch.definitions.set(block, variable, value);

	/** The value of `variable` at the current end of `block`. */
	public function read(variable:Int, block:Int):IrValue {
		var known = scratch.definitions.get(block, variable),
			value = known != null ? find(known) : readThroughPredecessors(variable, block);
		if (value.id < 0) {
			scratch.undefinedReads.push(block);
			scratch.undefinedReads.push(variable);
		}
		return value;
	}

	static inline final SINGLE = 1;

	/**
	 * A join: its predecessors' values are found first, and a phi made only when they differ, so trivial phis are never made.
	 * A lookup that comes back to the join while it collects is on a cycle, and gets the join's phi then (Braun et al.).
	 */
	static inline final COLLECT = 2;

	function readThroughPredecessors(variable:Int, start:Int):IrValue {
		var stack = scratch.lookupBlocks,
			states = scratch.lookupStates,
			indices = scratch.lookupIndices,
			frames = scratch.lookupPhis,
			bases = scratch.lookupBases,
			collected = scratch.collected,
			depth = 0,
			result:Null<IrValue> = null;
		push(stack, states, 0, start);
		depth = 1;
		while (depth > 0) {
			var top = depth - 1, block = stack[top];
			if (result == null) {
				// A new frame: the value is in the block, the block is unsealed, or it comes from its predecessors.
				var known = top == 0 ? null : scratch.definitions.get(block, variable);
				if (known != null) {
					result = find(known);
					depth--;
					continue;
				}
				scratch.lookedThrough[block] = true;
				// A lookup that comes back to a join still collecting closes a cycle: the join gets its phi now.
				var collector = scratch.collecting[block];
				if (collector > 0) {
					var phi = newPhi(block, variable);
					frames[collector - 1] = phi;
					write(variable, block, phis.outputs[phi]);
					result = phis.outputs[phi];
					depth--;
					continue;
				}
				if (!scratch.sealed[block]) {
					var phi = newPhi(block, variable);
					incomplete.push(phi);
					write(variable, block, phis.outputs[phi]);
					result = phis.outputs[phi];
					depth--;
					continue;
				}
				var count = scratch.predecessorCounts[block];
				if (count == 0) {
					result = undefined(variable);
					write(variable, block, result);
					depth--;
					continue;
				}
				if (count == 1) {
					states[top] = SINGLE;
				} else {
					states[top] = COLLECT;
					bases[top] = collected.length;
					indices[top] = scratch.predEdgeHead[block];
					frames[top] = -1;
					scratch.collecting[block] = depth;
				}
				push(stack, states, depth, scratch.firstPredecessors[block]);
				depth++;
				continue;
			}
			// A value came back from the frame above.
			if (states[top] == SINGLE) {
				write(variable, block, result);
				depth--;
				continue;
			}
			if (states[top] == COLLECT) {
				collected.push(result);
				var edge = indices[top];
				if (edge >= 0) {
					indices[top] = scratch.predEdgeNext[edge];
					result = null;
					push(stack, states, depth, scratch.predEdgeValue[edge]);
					depth++;
					continue;
				}
				scratch.collecting[block] = 0;
				var cyclic = frames[top];
				if (cyclic < 0)
					result = merged(variable, block, bases[top]);
				else {
					frames[top] = -1;
					var base = bases[top];
					result = finishCollected(cyclic, base);
				}
				write(variable, block, result);
				depth--;
				continue;
			}
			throw new InternalError("SSA lookup in an unknown state");
		}
		if (result == null)
			throw new InternalError("SSA lookup ended without a value");
		return result;
	}

	/** The value of `variable` entering `block` from the predecessors' values collected from `base` on, which it pops. */
	function merged(variable:Int, block:Int, base:Int):IrValue {
		var collected = scratch.collected, first = find(collected[base]), same = true;
		for (index in base + 1...collected.length)
			if (find(collected[index]) != first) {
				same = false;
				break;
			}
		var result = first;
		if (!same) {
			var phi = newPhi(block, variable);
			saveInputs(phi, base);
			result = phis.outputs[phi];
		}
		collected.truncate(base);
		return result;
	}

	/** Commit only after all predecessor reads: a read can itself finish another phi. */
	function saveInputs(phi:Int, base:Int):Void {
		var collected = scratch.collected,
			block = phis.blocks[phi],
			end = collected.length;
		phis.starts[phi] = phis.inputCount;
		if (base < end) {
			phis.addInput(scratch.firstPredecessors[block], collected[base]);
			var edge = scratch.predEdgeHead[block], index = base + 1;
			while (index < end) {
				if (edge < 0)
					throw new InternalError('SSA block $block has no predecessor ${index - base}');
				phis.addInput(scratch.predEdgeValue[edge], collected[index]);
				edge = scratch.predEdgeNext[edge];
				index++;
			}
		}
		phis.ends[phi] = phis.inputCount;
	}

	function push(stack:Array<Int>, states:Array<Int>, depth:Int, block:Int):Void {
		if (depth == stack.length) {
			stack.push(block);
			states.push(0);
			scratch.lookupIndices.push(0);
			scratch.lookupPhis.push(-1);
			scratch.lookupBases.push(0);
		} else {
			stack[depth] = block;
			states[depth] = 0;
		}
	}

	function newPhi(block:Int, variable:Int):Int {
		var name = scratch.variableNames[variable],
			declared = scratch.localTypes.get(scratch.variableLocals[variable]),
			output = builder.freshValue(name, declared == null ? scratch.variableTypes[variable] : declared);
		return phis.add(block, variable, output);
	}

	/** The value standing for `variable` where it has no definition: on a path from a block nothing jumps to. */
	function undefined(variable:Int):IrValue {
		var value = scratch.undefinedValues[variable];
		if (value == null) {
			value = new IrValue(-1 - variable, scratch.variableNames[variable], scratch.variableTypes[variable]);
			scratch.undefinedValues[variable] = value;
		}
		return value;
	}

	/** `value` after the replacements made so far. */
	public function find(value:IrValue):IrValue {
		var replacements = scratch.replacements;
		while (true) {
			var id = value.id;
			if (id < 0 || id >= replacements.length)
				return value;
			var next = replacements[id];
			if (next == null)
				return value;
			value = next;
		}
	}

	/** The output can have uses already. Keep its identity but skip storing edges for a trivial join. */
	function finishCollected(phi:Int, base:Int):IrValue {
		var collected = scratch.collected, output = phis.outputs[phi];
		var result = removeIfTrivial(output, collected, base, collected.length);
		if (result == output)
			saveInputs(phi, base);
		collected.truncate(base);
		return result;
	}

	/** The phi's only other input, which then replaces it; or the phi itself. */
	function removeIfTrivial(output:IrValue, values:Array<IrValue>, start:Int, end:Int):IrValue {
		var same:Null<IrValue> = null;
		for (index in start...end) {
			var value = find(values[index]);
			if (value == output || value == same)
				continue;
			if (same != null)
				return output;
			same = value;
		}
		if (same == null)
			return output; // only itself: in a block no path reaches, removed with it
		replaceUses(output, same);
		return same;
	}

	/** Makes every use of `value` a use of `by`; the uses are rewritten when the function is finished. */
	public function replaceUses(value:IrValue, by:IrValue):Void {
		replace(value, by);
		exposedReplaced = true;
	}

	function replace(value:IrValue, by:IrValue):Void {
		var replacements = scratch.replacements;
		while (replacements.length <= value.id)
			replacements.push(null);
		replacements[value.id] = by;
	}

	/** Completes the incomplete phis of `block`, now that all its predecessors are known. */
	public function seal(block:Int):Void {
		if (scratch.sealed[block])
			return;
		scratch.sealed[block] = true;
		var index = 0;
		while (index < incomplete.length) {
			var phi = incomplete[index];
			if (phis.blocks[phi] != block) {
				index++;
				continue;
			}
			incomplete[index] = incomplete[incomplete.length - 1];
			incomplete.pop();
			complete(phi);
		}
	}

	/**
	 * The value of `variable` on entry to `block`, from its predecessors, for a block that defines the variable itself and
	 * read it before that. The block's own definition stays the value it ends with.
	 */
	public function readAtEntry(variable:Int, block:Int):IrValue {
		var count = scratch.predecessorCounts[block];
		if (count == 0)
			return undefined(variable);
		if (count == 1)
			return read(variable, scratch.firstPredecessors[block]);
		return complete(newPhi(block, variable));
	}

	function complete(phi:Int):IrValue {
		var block = phis.blocks[phi],
			variable = phis.variables[phi],
			count = scratch.predecessorCounts[block],
			collected = scratch.collected,
			base = collected.length;
		if (count > 0) {
			collected.push(read(variable, scratch.firstPredecessors[block]));
			var edge = scratch.predEdgeHead[block];
			while (edge >= 0) {
				collected.push(read(variable, scratch.predEdgeValue[edge]));
				edge = scratch.predEdgeNext[edge];
			}
		}
		return finishCollected(phi, base);
	}

	/** Seals every block still open: every predecessor is known once the function is built. */
	public function sealAll():Void {
		for (block in 0...blockCount)
			if (!scratch.sealed[block])
				seal(block);
		while (incomplete.length > 0) {
			var phi = incomplete[incomplete.length - 1];
			incomplete.pop();
			complete(phi);
		}
	}

	/**
	 * Seals every block, drops what unreachable blocks contributed, places the remaining phis at the start of their blocks
	 * and rewrites the uses of replaced phis, in `body`, whose blocks are this function's in order. The rows of unreachable
	 * blocks are unlinked. Appends each placed phi to the scratch stores for debug binding.
	 */
	public function finish(body:IrBody):Void {
		sealAll();
		var reachable = reachableBlocks(), active = phis.active;
		// Inputs from blocks no path reaches are dropped; a phi left with one value is then trivial.
		for (phi in 0...phis.count)
			if (!phis.removed[phi] && reachable[phis.blocks[phi]] && find(phis.outputs[phi]) == phis.outputs[phi]) {
				var kept = phis.starts[phi], blocks = phis.inputBlocks, values = phis.inputValues;
				for (i in phis.starts[phi]...phis.ends[phi])
					if (reachable[blocks[i]]) {
						blocks[kept] = blocks[i];
						values[kept] = values[i];
						kept++;
					}
				phis.ends[phi] = kept;
				active.push(phi);
			}
		// A replacement can simplify an earlier join. Only revisit survivors, preserving their order.
		while (active.length > 0) {
			var kept = 0;
			for (phi in active) {
				var output = phis.outputs[phi];
				if (removeIfTrivial(output, phis.inputValues, phis.starts[phi], phis.ends[phi]) == output)
					active[kept++] = phi;
			}
			if (kept == active.length)
				break;
			active.truncate(kept);
		}
		var reads = scratch.undefinedReads, index = 0;
		while (index < reads.length) {
			if (reachable[reads[index]])
				throw new InternalError('Local "${scratch.variableNames[reads[index + 1]]}" used before definition');
			index += 2;
		}
		for (phi in 0...phis.count)
			if (!phis.removed[phi] && reachable[phis.blocks[phi]] && find(phis.outputs[phi]).id < 0)
				throw new InternalError('Local "${scratch.variableNames[phis.variables[phi]]}" used before definition');
		var rewrite = exposedReplaced;
		for (block in 0...body.blockCount())
			if (!reachable[block]) {
				var row = body.firstRow(block);
				while (row >= 0) {
					var next = body.nextRow(row);
					body.removeRow(block, row);
					row = next;
				}
			} else if (rewrite)
				rewriteBlock(body, block);
		placePhis(body);
	}

	/** The id `id` stands for after the replacements made so far (`find`). */
	public function findId(id:Int):Int {
		var replacements = scratch.replacements;
		while (id >= 0 && id < replacements.length) {
			var next = replacements[id];
			if (next == null)
				return id;
			id = next.id;
		}
		return id;
	}

	function rewriteBlock(body:IrBody, block:Int):Void {
		var row = body.firstRow(block);
		while (row >= 0) {
			for (index in 0...body.operandCount(row)) {
				var operand = body.operand(row, index), found = findId(operand);
				if (found != operand)
					body.setOperand(row, index, IrValueId.of(found));
			}
			row = body.nextRow(row);
		}
	}

	function placePhis(body:IrBody):Void {
		var placed = phis.active;
		if (placed.length == 0)
			return;
		// Group by block, keeping creation order even on targets with an unstable integer sort.
		placed.sort(phis.byBlock);
		var index = 0;
		while (index < placed.length) {
			var block = phis.blocks[placed[index]], end = index, first = body.firstRow(block);
			while (end < placed.length && phis.blocks[placed[end]] == block)
				end++;
			// Anchored where the block's first row is, its terminator when it has nothing else.
			var position = first >= 0 ? body.position(first).asGeneratedSymbol(scratch.ssaPhiReasonSymbol)
				: scratch.ssaPhiPosition;
			for (at in index...end) {
				var phi = placed[at], output = phis.outputs[phi];
				body.declareValue(IrValueId.of(output.id), output.name, scratch.rows.typeId(output.type));
				body.beginRow();
				var aux = -1, blocks = phis.inputBlocks, values = phis.inputValues;
				for (i in phis.starts[phi]...phis.ends[phi]) {
					var value = find(values[i]);
					if (value.id < 0)
						throw new InternalError('Local "${scratch.variableNames[phis.variables[phi]]}" used before definition');
					body.pushOperand(IrValueId.of(value.id));
					var at = body.pushInt(blocks[i]);
					if (aux < 0)
						aux = at;
				}
				body.linkBefore(block, first,
					body.endRow(IrOpcode.Phi, IrValueId.of(output.id), aux < 0 ? 0 : aux, position));
				scratch.storedVariables.push(phis.variables[phi]);
				scratch.storedValues.push(output);
			}
			index = end;
		}
		placed.truncate(0);
	}

	/** The blocks a path from the entry reaches, over the recorded edges (jumps and handler entries). */
	function reachableBlocks():Array<Bool> {
		var reachable = scratch.reachable,
			starts = scratch.edgeStarts,
			targets = scratch.edgeTargets,
			from = scratch.edgeFrom,
			to = scratch.edgeTo,
			work = scratch.reachWork;
		reachable.resize(blockCount);
		starts.resize(blockCount + 1);
		for (index in 0...blockCount + 1)
			starts[index] = 0;
		for (index in 0...blockCount)
			reachable[index] = false;
		for (edge in 0...from.length)
			starts[from[edge] + 1]++;
		for (index in 0...blockCount)
			starts[index + 1] += starts[index];
		targets.resize(from.length);
		var fill = scratch.reachFill;
		fill.resize(blockCount);
		for (index in 0...blockCount)
			fill[index] = starts[index];
		for (edge in 0...from.length)
			targets[fill[from[edge]]++] = to[edge];
		work.truncate(0);
		if (blockCount > 0) {
			reachable[0] = true;
			work.push(0);
		}
		while (true) {
			var block = work.pop() ?? break;
			for (edge in starts[block]...starts[block + 1]) {
				var target = targets[edge];
				if (!reachable[target]) {
					reachable[target] = true;
					work.push(target);
				}
			}
		}
		return reachable;
	}

	/** Whether `value` stands for a variable with no definition on some path. */
	public static inline function isUndefined(value:IrValue):Bool
		return value.id < 0;
}

/** A map from a (block, variable) pair to a value: open addressing over parallel arrays, cleared at once by a stamp. */
class IrBlockVariableTable {
	var blocks:Array<Int> = [];
	var variables:Array<Int> = [];
	var values:Array<Null<IrValue>> = [];
	var stamps:Array<Int> = [];
	var generation = 1;
	var count = 0;
	var capacity = 0;

	public function new() {}

	public function clear():Void {
		generation++;
		count = 0;
	}

	public inline function isOversized(limit:Int = 4096):Bool
		return capacity > limit;

	/** Drops backing arrays if an outlier function grew the table, else clears stale value references. */
	public function trimIfOversized(limit:Int = 4096):Void {
		if (capacity > limit) {
			blocks = [];
			variables = [];
			values = [];
			stamps = [];
			capacity = 0;
			count = 0;
			generation = 1;
			return;
		}
		clear();
		for (index in 0...capacity)
			values[index] = null;
	}

	static inline function slot(block:Int, variable:Int, mask:Int):Int {
		var hash = block * 0x01000193 ^ variable * 0x5bd1e995;
		return (hash ^ (hash >>> 15)) & mask;
	}

	public function get(block:Int, variable:Int):Null<IrValue> {
		if (capacity == 0)
			return null;
		var mask = capacity - 1, index = slot(block, variable, mask);
		while (stamps[index] == generation) {
			if (blocks[index] == block && variables[index] == variable)
				return values[index];
			index = (index + 1) & mask;
		}
		return null;
	}

	public function set(block:Int, variable:Int, value:IrValue):Void {
		if ((count + 1) * 2 > capacity)
			grow();
		var mask = capacity - 1, index = slot(block, variable, mask);
		while (stamps[index] == generation) {
			if (blocks[index] == block && variables[index] == variable) {
				values[index] = value;
				return;
			}
			index = (index + 1) & mask;
		}
		stamps[index] = generation;
		blocks[index] = block;
		variables[index] = variable;
		values[index] = value;
		count++;
	}

	function grow():Void {
		var oldBlocks = blocks,
			oldVariables = variables,
			oldValues = values,
			oldStamps = stamps,
			oldCapacity = capacity;
		capacity = capacity == 0 ? 256 : capacity * 2;
		blocks = [for (_ in 0...capacity) 0];
		variables = [for (_ in 0...capacity) 0];
		values = [for (_ in 0...capacity) null];
		stamps = [for (_ in 0...capacity) 0];
		count = 0;
		for (index in 0...oldCapacity) {
			var value = oldValues[index];
			if (oldStamps[index] == generation && value != null)
				set(oldBlocks[index], oldVariables[index], value);
		}
	}
}

/** The declared IR type of each local of a function being generated, by the local. */
typedef IrLocalTypes = runtime.ObjectMap<TypedLocal, IrType>;

/**
 * Flat reusable SoA storage for source-level debug locals of one function, avoiding per-function `StringMap` buckets,
 * `IrDebugLocal` records, and `SourceSpan` allocations. Linear-scans small functions (`<= 16` locals) and switches lazily
 * to a stamp-cleared open-addressing index for larger functions.
 */
class IrDebugLocalTable {
	static inline final LINEAR_LIMIT = 16;

	public var count(default, null) = 0;
	public var identities:Array<String> = [];
	public var names:Array<String> = [];
	public var files:Array<SourceFile> = [];
	public var starts:Array<Int> = [];
	public var scopeEnds:Array<Int> = [];

	var tableSlots:Array<Int> = [];
	var tableStamps:Array<Int> = [];
	var generation = 1;
	var capacity = 0;
	var indexed = false;

	public function new() {}

	static function hash(text:String):Int {
		var h = 0x01000193;
		var bytes = text.utf8Bytes();
		for (i in 0...bytes.length)
			h = (h ^ bytes.get(i)) * 0x5bd1e995;
		return h ^ (h >>> 15);
	}

	public function find(identity:String):Int {
		var n = count;
		if (n == 0)
			return -1;
		if (!indexed) {
			for (i in 0...n)
				if (identities[i] == identity)
					return i;
			return -1;
		}
		var mask = capacity - 1, pos = hash(identity) & mask;
		while (tableStamps[pos] == generation) {
			var slot = tableSlots[pos];
			if (identities[slot] == identity)
				return slot;
			pos = (pos + 1) & mask;
		}
		return -1;
	}

	/** Records `identity` the first time it is seen in the function; later calls for the same identity are ignored. */
	public function record(identity:String, name:String, file:SourceFile, start:Int, scopeEnd:Int):Void {
		if (find(identity) >= 0)
			return;
		var slot = count++;
		identities.push(identity);
		names.push(name);
		files.push(file);
		if (slot < starts.length) {
			starts[slot] = start;
			scopeEnds[slot] = scopeEnd;
		} else {
			starts.push(start);
			scopeEnds.push(scopeEnd);
		}
		if (indexed) {
			if (count * 2 > capacity)
				growIndex();
			else
				insertIndex(identity, slot);
		} else if (count > LINEAR_LIMIT) {
			buildIndex();
		}
	}

	function insertIndex(identity:String, slot:Int):Void {
		var mask = capacity - 1, pos = hash(identity) & mask;
		while (tableStamps[pos] == generation)
			pos = (pos + 1) & mask;
		tableStamps[pos] = generation;
		tableSlots[pos] = slot;
	}

	function buildIndex():Void {
		indexed = true;
		if (count * 2 > capacity) {
			growIndex();
			return;
		}
		for (slot in 0...count)
			insertIndex(identities[slot], slot);
	}

	function growIndex():Void {
		var nextCapacity = capacity == 0 ? 64 : capacity * 2;
		while (nextCapacity < count * 2)
			nextCapacity *= 2;
		capacity = nextCapacity;
		tableSlots = [for (_ in 0...capacity) 0];
		tableStamps = [for (_ in 0...capacity) 0];
		generation = 1;
		for (slot in 0...count)
			insertIndex(identities[slot], slot);
	}

	public function reset():Void {
		if (count > 0) {
			identities.truncate(0);
			names.truncate(0);
			files.truncate(0);
			count = 0;
		}
		if (indexed) {
			generation++;
			indexed = false;
		}
	}

	public inline function isOversized(limit:Int = 256):Bool
		return starts.length > limit || capacity > limit * 2;

	public function trimIfOversized(limit:Int = 256):Void {
		reset();
		if (starts.length > limit) {
			identities = [];
			names = [];
			files = [];
			starts = [];
			scopeEnds = [];
		}
		if (capacity > limit * 2) {
			tableSlots = [];
			tableStamps = [];
			capacity = 0;
			generation = 1;
		}
	}
}

/**
 * The working storage of building one function with locals, the builder's (`IrBuilder`) and its `IrSsaVariables`', kept from
 * one function to the next so building a function allocates its output and little else. One function is built at a time per
 * scratch: making a builder with it empties it.
 */
class IrBuilderScratch {
	static inline final TRIM_BLOCKS = 1024;
	static inline final TRIM_EDGES = 2048;
	static inline final TRIM_VARS = 512;
	static inline final TRIM_VALUES = 2048;

	@:processWide("per-thread IrBuilderScratch for IR generation")
	static final threadScratch = new std.thread.ThreadLocal<Null<IrBuilderScratch>>();

	var inUse = false;

	/** Acquires the calling thread's reusable scratch (or a fresh one on nested re-entry). */
	public static function acquire():IrBuilderScratch {
		var current = threadScratch.value;
		if (current == null) {
			current = new IrBuilderScratch();
			threadScratch.value = current;
			current.inUse = true;
			return current;
		}
		if (current.inUse)
			return new IrBuilderScratch();
		current.inUse = true;
		return current;
	}

	/** Returns `scratch` acquired via `acquire()` without trimming mid-build; trimming runs at request/build end. */
	public static inline function release(scratch:IrBuilderScratch):Void {
		if (threadScratch.value == scratch)
			scratch.inUse = false;
	}

	/** Trims any oversized arrays and clears references on the calling thread's scratch (`ProcessMemory.betweenRequests`). */
	public static function trimThreadScratch():Void {
		var current = threadScratch.value;
		if (current != null && !current.inUse)
			current.trimIfOversized();
	}

	/** Releases the calling thread's cached scratch between server builds (`CompilerSession.betweenBuilds`). */
	public static function releaseThreadScratch():Void {
		var current = threadScratch.value;
		if (current != null && !current.inUse) {
			current.trimIfOversized();
			threadScratch.value = null;
		}
	}

	/** The declared type of each local, which a phi of it takes; a local not in it has the type it was first used with. */
	public var localTypes:IrLocalTypes = new IrLocalTypes();

	/** The open traps, innermost last: each one's handler block and whether it keeps the exception stack. */
	public var trapBlocks:Array<Int> = [];

	public var trapPreserves:Array<Bool> = [];

	/** The locals the debugger shows, stored in flat parallel arrays. */
	public final debugLocals = new IrDebugLocalTable();

	/** Per variable, cached index into `debugLocals` (-2 unlooked-up, -1 absent, >= 0 slot). */
	public var variableDebugSlots:Array<Int> = [];

	/** Values stored to locals the debugger may show, by variable, bound when the function is finished. */
	public var storedVariables:Array<Int> = [];

	public var storedValues:Array<IrValue> = [];

	/** Per variable: 0 not asked yet, 1 a name the debugger may show, 2 one it never shows. */
	public var shown:Array<Int> = [];

	/** Stores of iterators, for `IrIteratorReplacement`. */
	public var iteratorStores:Array<IrIteratorStore> = [];

	/** Per variable, whether it is an argument. */
	public var argumentVariables:Array<Bool> = [];

	public var slots = new runtime.ObjectMap<TypedLocal, Int>();
	public var variableLocals:Array<TypedLocal> = [];
	public var variableNames:Array<String> = [];
	public var variableTypes:Array<IrType> = [];
	public var undefinedValues:Array<Null<IrValue>> = [];
	public final definitions = new IrBlockVariableTable();
	public var sealed:Array<Bool> = [];
	public var lookedThrough:Array<Bool> = [];
	public var selected:Array<Bool> = [];
	public var predecessorCounts:Array<Int> = [];
	public var firstPredecessors:Array<Int> = [];

	/** Flat linked edge pool for extra predecessors beyond `firstPredecessors`, preserving insertion order. */
	public var predEdgeHead:Array<Int> = [];

	public var predEdgeTail:Array<Int> = [];
	public var predEdgeValue:Array<Int> = [];
	public var predEdgeNext:Array<Int> = [];

	public var edgeFrom:Array<Int> = [];
	public var edgeTo:Array<Int> = [];
	public var edgeStarts:Array<Int> = [];
	public var edgeTargets:Array<Int> = [];
	public var reachable:Array<Bool> = [];
	public var reachWork:Array<Int> = [];
	public var reachFill:Array<Int> = [];
	public var replacements:Array<Null<IrValue>> = [];
	public var lookupBlocks:Array<Int> = [];
	public var lookupStates:Array<Int> = [];
	public var lookupIndices:Array<Int> = [];
	public var lookupPhis:Array<Int> = [];

	/** Per lookup frame on a join that cannot be on a cycle, where its predecessors' values start in `collected`. */
	public var lookupBases:Array<Int> = [];

	public var collected:Array<IrValue> = [];

	/** Per block, one past the depth of the frame collecting its predecessors' values, or 0 when none is. */
	public var collecting:Array<Int> = [];

	public final phis = new IrPendingPhis();
	public var incomplete:Array<Int> = [];

	/** Where the builder writes a function's rows, and where finishing it lays them out. */
	public var rows = new IrBodyBuilder();

	public var layout = new IrBodyBuilder();

	/** Cached default and phi positions so each function does not acquire global interning locks for fixed reasons. */
	public final defaultPosition:IrPosition = IrPosition.generated("cfg-builder");

	public final ssaPhiReasonSymbol:Int = IrSymbol.of("ssa-phi").id;

	public final ssaPhiPosition:IrPosition = IrPosition.generated("ssa-phi");

	var maxBlocks = 0;
	var maxVariables = 0;
	var maxEdges = 0;
	var maxValues = 0;

	public function new() {}

	/** Empties the tables of the last function, keeping their storage: its variables and blocks are pushed again by id. */
	public function reset():Void {
		if (sealed.length > maxBlocks)
			maxBlocks = sealed.length;
		if (variableLocals.length > maxVariables)
			maxVariables = variableLocals.length;
		if (edgeFrom.length > maxEdges)
			maxEdges = edgeFrom.length;
		if (predEdgeValue.length > maxEdges)
			maxEdges = predEdgeValue.length;
		if (replacements.length > maxValues)
			maxValues = replacements.length;
		if (storedVariables.length > maxValues)
			maxValues = storedVariables.length;
		localTypes.clear();
		if (trapBlocks.length > 0) {
			trapBlocks.truncate(0);
			trapPreserves.truncate(0);
		}
		debugLocals.reset();
		if (variableDebugSlots.length > 0)
			variableDebugSlots.truncate(0);
		if (storedVariables.length > 0) {
			storedVariables.truncate(0);
			storedValues.truncate(0);
		}
		if (shown.length > 0)
			shown.truncate(0);
		if (iteratorStores.length > 0)
			iteratorStores.truncate(0);
		if (argumentVariables.length > 0)
			argumentVariables.truncate(0);
		slots.clear();
		definitions.clear();
		if (variableLocals.length > 0) {
			variableLocals.truncate(0);
			variableNames.truncate(0);
			variableTypes.truncate(0);
			undefinedValues.truncate(0);
		}
		if (sealed.length > 0) {
			sealed.truncate(0);
			collecting.truncate(0);
			selected.truncate(0);
			lookedThrough.truncate(0);
			predecessorCounts.truncate(0);
			firstPredecessors.truncate(0);
			predEdgeHead.truncate(0);
			predEdgeTail.truncate(0);
		}
		if (predEdgeValue.length > 0) {
			predEdgeValue.truncate(0);
			predEdgeNext.truncate(0);
		}
		if (edgeFrom.length > 0) {
			edgeFrom.truncate(0);
			edgeTo.truncate(0);
		}
		if (replacements.length > 0)
			replacements.truncate(0);
		if (undefinedReads.length > 0)
			undefinedReads.truncate(0);
		if (collected.length > 0)
			collected.truncate(0);
		phis.reset();
		if (incomplete.length > 0)
			incomplete.truncate(0);
	}

	public function isOversized():Bool
		return maxBlocks > TRIM_BLOCKS || maxEdges > TRIM_EDGES || maxVariables > TRIM_VARS
			|| maxValues > TRIM_VALUES || lookupBlocks.length > TRIM_BLOCKS
			|| phis.isOversized() || debugLocals.isOversized() || definitions.isOversized();

	/** Releases oversized reusable buffers so an outlier function does not pin large scratch arrays forever. */
	public function trimIfOversized():Void {
		reset();
		phis.trimIfOversized();
		debugLocals.trimIfOversized();
		definitions.trimIfOversized();
		if (maxBlocks > TRIM_BLOCKS || lookupBlocks.length > TRIM_BLOCKS) {
			sealed = [];
			lookedThrough = [];
			selected = [];
			predecessorCounts = [];
			firstPredecessors = [];
			predEdgeHead = [];
			predEdgeTail = [];
			collecting = [];
			reachable = [];
			edgeStarts = [];
			reachWork = [];
			reachFill = [];
			lookupBlocks = [];
			lookupStates = [];
			lookupIndices = [];
			lookupPhis = [];
			lookupBases = [];
			maxBlocks = 0;
		}
		if (maxEdges > TRIM_EDGES) {
			predEdgeValue = [];
			predEdgeNext = [];
			edgeFrom = [];
			edgeTo = [];
			edgeTargets = [];
			maxEdges = 0;
		}
		if (maxVariables > TRIM_VARS) {
			localTypes = new IrLocalTypes();
			slots = new runtime.ObjectMap<TypedLocal, Int>();
			variableLocals = [];
			variableNames = [];
			variableTypes = [];
			undefinedValues = [];
			variableDebugSlots = [];
			shown = [];
			argumentVariables = [];
			iteratorStores = [];
			undefinedReads = [];
			collected = [];
			incomplete = [];
			trapBlocks = [];
			trapPreserves = [];
			maxVariables = 0;
		}
		if (maxValues > TRIM_VALUES) {
			storedVariables = [];
			storedValues = [];
			replacements = [];
			rows = new IrBodyBuilder();
			layout = new IrBodyBuilder();
			maxValues = 0;
		} else {
			rows.reset();
			layout.reset();
		}
	}

	public var undefinedReads:Array<Int> = [];
}
