package compiler.ir.model;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.ir.model.Ir;
import compiler.ir.model.IrIteratorReplacement.IrIteratorStore;
import compiler.types.TypedAst.TypedLocal;

/** A phi made while a function is built; placed at the start of its block when the function is finished. */
@:nullSafety(Strict)
class IrPendingPhi {
	public var block:Int;
	public var variable:Int;
	public var output:IrValue;
	/** Half-open range in the builder's paired phi input arrays. Empty until the block is sealed. */
	public var inputStart = 0;
	public var inputEnd = 0;

	/** Set when the variable is replaced (`IrIteratorReplacement`): the phi is not placed. */
	public var removed = false;

	public function new(block:Int, variable:Int, output:IrValue) {
		this.block = block;
		this.variable = variable;
		this.output = output;
	}

	public inline function reset(block:Int, variable:Int, output:IrValue):Void {
		this.block = block;
		this.variable = variable;
		this.output = output;
		this.removed = false;
		inputStart = inputEnd = 0;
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
@:nullSafety(Strict)
class IrSsaVariables {
	final scratch:IrBuilderScratch;

	/** The builder whose locals these are, which numbers every value of the function, a phi's too. */
	final builder:IrBuilder;

	var variableCount = 0;
	var blockCount = 0;

	final phis:Array<IrPendingPhi>;

	/** Phis read while their block was unsealed, completed when it is sealed. */
	final incomplete:Array<IrPendingPhi>;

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

	public inline function pendingPhis():Array<IrPendingPhi>
		return phis;

	/** The input at an index in a pending phi's range, before replacements. */
	public inline function phiInput(index:Int):IrValue
		return scratch.phiValues[index];

	public inline function isRemoved(phi:IrPendingPhi):Bool
		return phi.removed;

	public function removePhisOf(variable:Int):Void
		for (phi in phis)
			if (phi.variable == variable)
				phi.removed = true;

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
		// A block's list of further predecessors is kept for the same block id of the next function (`addEdge` empties it).
		if (id == scratch.morePredecessors.length)
			scratch.morePredecessors.push(null);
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
			var more = scratch.morePredecessors[to];
			if (more == null) {
				more = [];
				scratch.morePredecessors[to] = more;
			} else if (count == 1)
				more.truncate(0);
			more.push(from);
		}
		scratch.predecessorCounts[to] = count + 1;
		scratch.edgeFrom.push(from);
		scratch.edgeTo.push(to);
	}

	/** Marks `block` as the one being emitted; a block created sealed is sealed from now on. */
	public inline function select(block:Int):Void
		scratch.selected[block] = true;

	inline function predecessor(block:Int, index:Int):Int {
		if (index == 0)
			return scratch.firstPredecessors[block];
		var more = scratch.morePredecessors[block];
		if (more == null)
			throw new InternalError('SSA block $block has no predecessor $index');
		return more[index - 1];
	}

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
					write(variable, block, phi.output);
					result = phi.output;
					depth--;
					continue;
				}
				if (!scratch.sealed[block]) {
					var phi = newPhi(block, variable);
					incomplete.push(phi);
					write(variable, block, phi.output);
					result = phi.output;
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
					indices[top] = 0;
					frames[top] = null;
					scratch.collecting[block] = depth;
				}
				push(stack, states, depth, predecessor(block, 0));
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
				var next = indices[top] + 1;
				if (next < scratch.predecessorCounts[block]) {
					indices[top] = next;
					result = null;
					push(stack, states, depth, predecessor(block, next));
					depth++;
					continue;
				}
				scratch.collecting[block] = 0;
				var cyclic = frames[top];
				if (cyclic == null)
					result = merged(variable, block, bases[top]);
				else {
					frames[top] = null;
					var base = bases[top];
					saveInputs(cyclic, base);
					collected.truncate(base);
					result = removeIfTrivial(cyclic, true);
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
			result = phi.output;
		}
		collected.truncate(base);
		return result;
	}

	/** Commit only after all predecessor reads: a read can itself finish another phi. */
	function saveInputs(phi:IrPendingPhi, base:Int):Void {
		var values = scratch.phiValues, blocks = scratch.phiBlocks, collected = scratch.collected;
		phi.inputStart = values.length;
		for (index in base...collected.length) {
			blocks.push(predecessor(phi.block, index - base));
			values.push(collected[index]);
		}
		phi.inputEnd = values.length;
	}

	function push(stack:Array<Int>, states:Array<Int>, depth:Int, block:Int):Void {
		if (depth == stack.length) {
			stack.push(block);
			states.push(0);
			scratch.lookupIndices.push(0);
			scratch.lookupPhis.push(null);
			scratch.lookupBases.push(0);
		} else {
			stack[depth] = block;
			states[depth] = 0;
		}
	}

	function newPhi(block:Int, variable:Int):IrPendingPhi {
		var name = scratch.variableNames[variable],
			declared = scratch.localTypes.get(scratch.variableLocals[variable]),
			output = builder.freshValue(name, declared == null ? scratch.variableTypes[variable] : declared),
			phi = scratch.acquirePhi(block, variable, output);
		phis.push(phi);
		return phi;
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

	/** The phi's only other input, which then replaces it; or the phi itself. */
	function removeIfTrivial(phi:IrPendingPhi, exposed:Bool):IrValue {
		var same:Null<IrValue> = null, output = phi.output, values = scratch.phiValues;
		for (index in phi.inputStart...phi.inputEnd) {
			var value = find(values[index]);
			if (value == output || value == same)
				continue;
			if (same != null)
				return output;
			same = value;
		}
		if (same == null)
			return output; // only itself: in a block no path reaches, removed with it
		replace(output, same);
		if (exposed)
			exposedReplaced = true;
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
			if (phi.block != block) {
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
			return read(variable, predecessor(block, 0));
		return complete(newPhi(block, variable));
	}

	function complete(phi:IrPendingPhi):IrValue {
		var count = scratch.predecessorCounts[phi.block], collected = scratch.collected, base = collected.length;
		for (index in 0...count)
			collected.push(read(phi.variable, predecessor(phi.block, index)));
		saveInputs(phi, base);
		collected.truncate(base);
		return removeIfTrivial(phi, true);
	}

	/** Seals every block still open: every predecessor is known once the function is built. */
	public function sealAll():Void {
		for (block in 0...blockCount)
			if (!scratch.sealed[block])
				seal(block);
		var phi = incomplete.pop();
		while (phi != null) {
			complete(phi);
			phi = incomplete.pop();
		}
	}

	/**
	 * Seals every block, drops what unreachable blocks contributed, places the remaining phis at the start of their blocks
	 * and rewrites the uses of replaced phis, in `body`, whose blocks are this function's in order. The rows of unreachable
	 * blocks are unlinked. Appends each placed phi to the scratch stores for debug binding.
	 */
	public function finish(body:IrBody):Void {
		sealAll();
		var reachable = reachableBlocks();
		// Inputs from blocks no path reaches are dropped; a phi left with one value is then trivial.
		for (phi in phis)
			if (!phi.removed && reachable[phi.block] && find(phi.output) == phi.output) {
				var kept = phi.inputStart, blocks = scratch.phiBlocks, values = scratch.phiValues;
				for (i in phi.inputStart...phi.inputEnd)
					if (reachable[blocks[i]]) {
						blocks[kept] = blocks[i];
						values[kept] = values[i];
						kept++;
					}
				phi.inputEnd = kept;
			}
		// Replacing a phi can make another trivial: repeat until none is.
		var replacedNow = true;
		while (replacedNow) {
			replacedNow = false;
			for (phi in phis)
				if (!phi.removed && reachable[phi.block] && find(phi.output) == phi.output
					&& removeIfTrivial(phi, true) != phi.output)
					replacedNow = true;
		}
		var reads = scratch.undefinedReads, index = 0;
		while (index < reads.length) {
			if (reachable[reads[index]])
				throw new InternalError('Local "${scratch.variableNames[reads[index + 1]]}" used before definition');
			index += 2;
		}
		for (phi in phis)
			if (!phi.removed && reachable[phi.block] && find(phi.output).id < 0)
				throw new InternalError('Local "${scratch.variableNames[phi.variable]}" used before definition');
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
		placePhis(body, reachable);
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

	function placePhis(body:IrBody, reachable:Array<Bool>):Void {
		var placed = scratch.placed;
		placed.truncate(0);
		for (phi in phis)
			if (!phi.removed && reachable[phi.block] && find(phi.output) == phi.output)
				placed.push(phi);
		if (placed.length == 0)
			return;
		// Phis go to their blocks in the order they were made, so a block's phis are contiguous after a stable sort.
		placed.sort((a, b) -> a.block - b.block);
		var index = 0;
		while (index < placed.length) {
			var block = placed[index].block, end = index, first = body.firstRow(block);
			while (end < placed.length && placed[end].block == block)
				end++;
			// Anchored where the block's first row is, its terminator when it has nothing else.
			var position = first >= 0 ? body.position(first).asGeneratedSymbol(scratch.ssaPhiReasonSymbol)
				: scratch.ssaPhiPosition;
			for (at in index...end) {
				var phi = placed[at], output = phi.output;
				body.declareValue(IrValueId.of(output.id), output.name, scratch.rows.typeId(output.type));
				body.beginRow();
				var aux = -1, blocks = scratch.phiBlocks, values = scratch.phiValues;
				for (i in phi.inputStart...phi.inputEnd) {
					var value = find(values[i]);
					if (value.id < 0)
						throw new InternalError('Local "${scratch.variableNames[phi.variable]}" used before definition');
					body.pushOperand(IrValueId.of(value.id));
					var at = body.pushInt(blocks[i]);
					if (aux < 0)
						aux = at;
				}
				body.linkBefore(block, first,
					body.endRow(IrOpcode.Phi, IrValueId.of(output.id), aux < 0 ? 0 : aux, position));
				scratch.storedVariables.push(phi.variable);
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
@:nullSafety(Strict)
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
typedef IrLocalTypes = haxe.ds.ObjectMap<TypedLocal, IrType>;

/** Source-level identity and lexical range of a local the debugger shows. */
typedef IrDebugLocal = {
	final identity:String;
	final name:String;
	final span:SourceSpan;
	final scopeEnd:Int;
}

/**
 * The working storage of building one function with locals, the builder's (`IrBuilder`) and its `IrSsaVariables`', kept from
 * one function to the next so building a function allocates its output and little else. One function is built at a time per
 * scratch: making a builder with it empties it.
 */
@:nullSafety(Strict)
class IrBuilderScratch {
	/** The declared type of each local, which a phi of it takes; a local not in it has the type it was first used with. */
	public final localTypes:IrLocalTypes = new IrLocalTypes();

	/** The open traps, innermost last: each one's handler block and whether it keeps the exception stack. */
	public final trapBlocks:Array<Int> = [];

	public final trapPreserves:Array<Bool> = [];

	/** The locals the debugger shows, by identity. */
	public final debugLocals:Map<String, IrDebugLocal> = [];

	/** Values stored to locals the debugger may show, by variable, bound when the function is finished. */
	public final storedVariables:Array<Int> = [];

	public final storedValues:Array<IrValue> = [];

	/** Per variable: 0 not asked yet, 1 a name the debugger may show, 2 one it never shows. */
	public final shown:Array<Int> = [];

	/** Stores of iterators, for `IrIteratorReplacement`. */
	public final iteratorStores:Array<IrIteratorStore> = [];

	/** Per variable, whether it is an argument. */
	public final argumentVariables:Array<Bool> = [];

	public final slots = new haxe.ds.ObjectMap<TypedLocal, Int>();
	public final variableLocals:Array<TypedLocal> = [];
	public final variableNames:Array<String> = [];
	public final variableTypes:Array<IrType> = [];
	public final undefinedValues:Array<Null<IrValue>> = [];
	public final definitions = new IrBlockVariableTable();
	public final sealed:Array<Bool> = [];
	public final lookedThrough:Array<Bool> = [];
	public final selected:Array<Bool> = [];
	public final predecessorCounts:Array<Int> = [];
	public final firstPredecessors:Array<Int> = [];
	public final morePredecessors:Array<Null<Array<Int>>> = [];
	public final edgeFrom:Array<Int> = [];
	public final edgeTo:Array<Int> = [];
	public final edgeStarts:Array<Int> = [];
	public final edgeTargets:Array<Int> = [];
	public final reachable:Array<Bool> = [];
	public final reachWork:Array<Int> = [];
	public final reachFill:Array<Int> = [];
	public final replacements:Array<Null<IrValue>> = [];
	public final lookupBlocks:Array<Int> = [];
	public final lookupStates:Array<Int> = [];
	public final lookupIndices:Array<Int> = [];
	public final lookupPhis:Array<Null<IrPendingPhi>> = [];

	/** Per lookup frame on a join that cannot be on a cycle, where its predecessors' values start in `collected`. */
	public final lookupBases:Array<Int> = [];

	public final collected:Array<IrValue> = [];

	/** Per block, one past the depth of the frame collecting its predecessors' values, or 0 when none is. */
	public final collecting:Array<Int> = [];

	/** Each completed phi owns one contiguous range, including phis beyond the bounded object pool. */
	public final phiBlocks:Array<Int> = [];
	public final phiValues:Array<IrValue> = [];

	public final placed:Array<IrPendingPhi> = [];
	public final phis:Array<IrPendingPhi> = [];
	public final incomplete:Array<IrPendingPhi> = [];
	final phiPool:Array<IrPendingPhi> = [];
	var phiPoolUsed = 0;

	/** Where the builder writes a function's rows, and where finishing it lays them out. */
	public final rows = new IrBodyBuilder();

	public final layout = new IrBodyBuilder();

	/** Cached default and phi positions so each function does not acquire global interning locks for fixed reasons. */
	public final defaultPosition:IrPosition = IrPosition.generated("cfg-builder");

	public final ssaPhiReasonSymbol:Int = IrSymbol.of("ssa-phi").id;

	public final ssaPhiPosition:IrPosition = IrPosition.generated("ssa-phi");

	public function new() {}

	static inline final MAX_PHI_POOL = 128;

	public function acquirePhi(block:Int, variable:Int, output:IrValue):IrPendingPhi {
		if (phiPoolUsed < phiPool.length) {
			var phi = phiPool[phiPoolUsed++];
			phi.reset(block, variable, output);
			return phi;
		}
		var phi = new IrPendingPhi(block, variable, output);
		if (phiPool.length < MAX_PHI_POOL) {
			phiPool.push(phi);
			phiPoolUsed++;
		}
		return phi;
	}

	/** Empties the tables of the last function, keeping their storage: its variables and blocks are pushed again by id. */
	public function reset():Void {
		localTypes.clear();
		trapBlocks.truncate(0);
		trapPreserves.truncate(0);
		debugLocals.clear();
		storedVariables.truncate(0);
		storedValues.truncate(0);
		shown.truncate(0);
		iteratorStores.truncate(0);
		argumentVariables.truncate(0);
		slots.clear();
		definitions.clear();
		variableLocals.truncate(0);
		variableNames.truncate(0);
		variableTypes.truncate(0);
		undefinedValues.truncate(0);
		sealed.truncate(0);
		collecting.truncate(0);
		selected.truncate(0);
		lookedThrough.truncate(0);
		predecessorCounts.truncate(0);
		firstPredecessors.truncate(0);
		edgeFrom.truncate(0);
		edgeTo.truncate(0);
		replacements.truncate(0);
		undefinedReads.truncate(0);
		collected.truncate(0);
		phis.truncate(0);
		incomplete.truncate(0);
		phiBlocks.truncate(0);
		phiValues.truncate(0);
		phiPoolUsed = 0;
	}

	public final undefinedReads:Array<Int> = [];
}
