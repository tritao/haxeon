package compiler.backend.hl.lower;

import compiler.backend.hl.HlBody;
import compiler.backend.hl.HlBody.HlBodyBuilder;
import compiler.backend.hl.HlOp;

/**
 * Register allocation for a lowered HashLink function. The lowering gives every value a register of its own; here values of the same
 * type whose live ranges do not overlap share one, so a function has about as many registers as values it holds at once.
 *
 * HashLink writes each register's type in the module and a register number above 127 in two bytes, and the JIT gives each register a
 * stack slot: fewer registers make the module smaller and its frames smaller. Release builds only: a debugger shows a variable as
 * the register its assignment wrote, which a later value may then reuse.
 *
 * Live ranges are hulls in instruction order over a block-level liveness analysis, so they cover every point a register is live at;
 * registers are given slots by a linear scan per type. A trap's handler can be entered from any instruction while the trap is
 * active, so every register live into a handler is live throughout each block it protects. Arguments keep their registers, and a
 * register whose address is taken (`Ref`) keeps a slot of its own.
 */
@:nullSafety(Strict)
class HlRegisterAllocation {
	// Scratch kept from one function to the next: lowering a program allocates each array once, at the size of its largest function.
	final pinned:Array<Bool> = [];
	/** The instruction of each label id, or -1. */
	final labels:Array<Int> = [];
	final starts:Array<Bool> = [];
	final blockStarts:Array<Int> = [];
	final blockOf:Array<Int> = [];

	/** The successors of block `b` are `successors[successorStart[b] ... successorStart[b + 1] - 1]`. */
	final successorStart:Array<Int> = [];

	final successors:Array<Int> = [];
	final used:Array<Int> = [];
	final defined:Array<Int> = [];
	final liveIn:Array<Int> = [];
	final liveOut:Array<Int> = [];
	final thrown:Array<Int> = [];
	final first:Array<Int> = [];
	final last:Array<Int> = [];
	final mapping:Array<Int> = [];
	final order:Array<Int> = [];

	/** Per instruction, how many registers start there, then where the first of them goes in `order`. */
	final firstCounts:Array<Int> = [];

	final freeAt:Array<Int> = [];
	final slotsByType:Map<Int, Array<Int>> = [];

	/** The types whose slots the last function used, emptied for the next; and the types of its slots. */
	final typesWithSlots:Array<Int> = [];

	final types:Array<Int> = [];

	/** Bound callbacks for `HlRegisters.each`, avoiding per-function closure allocations. */
	var noteRegister:(Int, Bool) -> Void = (_, _) -> {};

	var coverRegisterAt:(Int, Bool) -> Void = (_, _) -> {};
	var livenessRow = 0;
	var coverPosition = 0;

	public function new() {
		noteRegister = (register, written) -> {
			var word = livenessRow + (register >> 5), bit = 1 << (register & 31);
			if (written)
				defined[word] |= bit;
			else if (defined[word] & bit == 0)
				used[word] |= bit;
		};
		coverRegisterAt = (register, _) -> cover(register, coverPosition);
	}

	inline function blockEnd(block:Int, blocks:Int, length:Int):Int
		return block + 1 < blocks ? blockStarts[block + 1] : length;

	inline function cover(register:Int, position:Int):Void {
		if (first[register] < 0 || position < first[register])
			first[register] = position;
		if (position > last[register])
			last[register] = position;
	}

	/** Renames the registers of `body` in place and returns the types of the registers that remain. */
	public function run(body:HlBodyBuilder, registerTypes:Array<Int>, argumentCount:Int):Array<Int> {
		var count = registerTypes.length;
		if (count <= argumentCount + 1)
			return registerTypes;
		fillFalse(pinned, count);
		for (index in 0...argumentCount)
			pinned[index] = true;
		var length = body.length;
		for (index in 0...length)
			if (body.opcodes[index] == HlOp.Ref)
				pinned[body.b[index]] = true;
		// Blocks: a block starts at the first instruction, at a label and after any jump or exit.
		labels.truncate(0);
		for (index in 0...length)
			if (body.opcodes[index] == HlOp.Label) {
				var id = body.a[index];
				while (labels.length <= id)
					labels.push(-1);
				labels[id] = index;
			}
		fillFalse(starts, length + 1);
		starts[0] = true;
		for (index in 0...length) {
			var op:HlOp = body.opcodes[index];
			if (op == HlOp.Label)
				starts[index] = true;
			if (HlBody.jumpsOp(op) || exits(op))
				starts[index + 1] = true;
		}
		blockStarts.truncate(0);
		blockOf.truncate(0);
		for (index in 0...length) {
			if (starts[index])
				blockStarts.push(index);
			blockOf.push(blockStarts.length - 1);
		}
		var blocks = blockStarts.length;
		successorStart.truncate(0);
		successors.truncate(0);
		for (block in 0...blocks) {
			var end = blockEnd(block, blocks, length) - 1, op:HlOp = body.opcodes[end];
			successorStart.push(successors.length);
			if (op == HlOp.Switch) {
				var start = body.c[end], targetCount = body.d[end];
				for (i in 0...targetCount)
					addSuccessor(block, blockOf[labels[body.pool[start + i]]]);
			} else {
				var target = HlBody.jumpTargetOf(op, body.a[end], body.b[end], body.c[end]);
				if (target >= 0)
					addSuccessor(block, blockOf[labels[target]]);
			}
			var falls = op != HlOp.Jump && !exits(op);
			if (falls && block + 1 < blocks)
				successors.push(block + 1);
		}
		successorStart.push(successors.length);
		// Most functions have no trap; only those need the handlers each block is protected by.
		var handlers:Null<Array<Array<Int>>> = null;
		for (index in 0...length)
			if (body.opcodes[index] == HlOp.Trap) {
				handlers = activeHandlers(body, blocks, length);
				if (handlers == null)
					return registerTypes;
				break;
			}
		// Uses before definitions per block, then the live sets to a fixed point. Each set is a row of `words` words in one
		// array per kind, block after block.
		var words = (count + 31) >> 5;
		fill(used, blocks * words, 0);
		fill(defined, blocks * words, 0);
		fill(liveIn, blocks * words, 0);
		fill(liveOut, blocks * words, 0);
		fill(thrown, words, 0);
		for (block in 0...blocks) {
			livenessRow = block * words;
			for (index in blockStarts[block]...blockEnd(block, blocks, length))
				HlRegisters.each(body, index, noteRegister);
		}
		var changed = true;
		while (changed) {
			changed = false;
			var block = blocks;
			while (block-- > 0) {
				var base = block * words;
				for (edge in successorStart[block]...successorStart[block + 1]) {
					var from = successors[edge] * words;
					for (word in 0...words)
						liveOut[base + word] |= liveIn[from + word];
				}
				for (word in 0...words)
					thrown[word] = 0;
				// What a handler protecting this block reads is live from its first instruction to its last.
				if (handlers != null)
					for (handler in handlers[block]) {
						var from = handler * words;
						for (word in 0...words) {
							liveOut[base + word] |= liveIn[from + word];
							thrown[word] |= liveIn[from + word];
						}
					}
				for (word in 0...words) {
					var at = base + word, next = used[at] | (liveOut[at] & ~defined[at]) | thrown[word];
					if (next != liveIn[at]) {
						liveIn[at] = next;
						changed = true;
					}
				}
			}
		}
		// The hull of each register's live points in instruction order.
		fill(first, count, -1);
		fill(last, count, -1);
		for (block in 0...blocks) {
			var start = blockStarts[block], end = blockEnd(block, blocks, length) - 1;
			for (word in 0...words) {
				var input = liveIn[block * words + word], output = liveOut[block * words + word];
				if (input == 0 && output == 0)
					continue;
				for (bit in 0...32) {
					var register = (word << 5) + bit;
					if (register >= count)
						break;
					if (input & (1 << bit) != 0)
						cover(register, start);
					if (output & (1 << bit) != 0)
						cover(register, end);
				}
			}
			for (index in start...end + 1) {
				coverPosition = index;
				HlRegisters.each(body, index, coverRegisterAt);
			}
		}
		// Linear scan per type: a slot is free again after the last instruction of the register that held it. The registers are
		// scanned by their first instruction, then by number: counted per instruction, then placed in number order.
		fill(firstCounts, length, 0);
		var scanned = 0;
		for (register in 0...count)
			if (!pinned[register] && first[register] >= 0) {
				firstCounts[first[register]]++;
				scanned++;
			}
		var placed = 0;
		for (index in 0...length) {
			var registers = firstCounts[index];
			firstCounts[index] = placed;
			placed += registers;
		}
		fill(order, scanned, 0);
		for (register in 0...count)
			if (!pinned[register] && first[register] >= 0)
				order[firstCounts[first[register]]++] = register;
		fill(mapping, count, -1);
		var types = this.types;
		types.truncate(0);
		for (register in 0...argumentCount) {
			mapping[register] = types.length;
			types.push(registerTypes[register]);
		}
		for (register in argumentCount...count)
			if (pinned[register]) {
				mapping[register] = types.length;
				types.push(registerTypes[register]);
			}
		// `freeAt` runs beside `types`; the argument and pinned registers' slots are never shared, so nothing reads theirs.
		freeAt.truncate(0);
		freeAt.resize(types.length);
		for (type in typesWithSlots) {
			var slots = slotsByType.get(type);
			if (slots != null)
				slots.truncate(0);
		}
		typesWithSlots.truncate(0);
		for (register in order) {
			var type = registerTypes[register], slots = slotsByType.get(type), chosen = -1;
			if (slots == null) {
				slots = [];
				slotsByType.set(type, slots);
			}
			if (slots.length == 0)
				typesWithSlots.push(type);
			for (slot in slots)
				if (freeAt[slot] < first[register]) {
					chosen = slot;
					break;
				}
			if (chosen < 0) {
				chosen = types.length;
				types.push(type);
				freeAt.push(-1);
				slots.push(chosen);
			}
			freeAt[chosen] = last[register];
			mapping[register] = chosen;
		}
		if (types.length == count)
			return registerTypes;
		// A register no instruction names keeps no slot; nothing refers to it.
		for (index in 0...length)
			HlRegisters.renameInPlace(body, index, mapping);
		return types.copy();
	}

	/** Sets `values` to `count` copies of `value`, keeping its storage. */
	static function fill(values:Array<Int>, count:Int, value:Int):Void {
		values.resize(count);
		for (index in 0...count)
			values[index] = value;
	}

	static function fillFalse(values:Array<Bool>, count:Int):Void {
		values.resize(count);
		for (index in 0...count)
			values[index] = false;
	}

	/** Adds an edge from `block`, whose edges are the last ones added, unless it has it already. */
	function addSuccessor(block:Int, target:Int):Void {
		for (edge in successorStart[block]...successors.length)
			if (successors[edge] == target)
				return;
		successors.push(target);
	}

	/**
	 * Per block, the handler blocks of the traps active at any of its instructions: a trap is active from its `Trap` to the
	 * `EndTrap` that closes it, along every path, and its handler is entered with the traps that were active before it. Null when
	 * two paths reach a block with different traps active, which the lowering does not produce; the function is then left as it is.
	 */
	function activeHandlers(body:HlBodyBuilder, blocks:Int, length:Int):Null<Array<Array<Int>>> {
		var handlers:Array<Array<Int>> = [for (_ in 0...blocks)[]],
			entry:Array<Null<Array<Int>>> = [for (_ in 0...blocks) null],
			work = [0],
			consistent = true;
		entry[0] = [];
		function reach(block:Int, stack:Array<Int>):Void {
			var known = entry[block];
			if (known == null) {
				entry[block] = stack.copy();
				work.push(block);
			} else if (known.length != stack.length) {
				consistent = false;
			} else
				for (index in 0...stack.length)
					if (known[index] != stack[index])
						consistent = false;
		}
		while (consistent) {
			var next = work.pop();
			if (next == null)
				break;
			// A block is queued once its entry stack is known (`reach`).
			var block:Int = next,
				known = entry[block],
				stack = known == null ? [] : known.copy(),
				active = handlers[block],
				handlerEdge = -1;
			for (index in blockStarts[block]...blockEnd(block, blocks, length)) {
				for (handler in stack)
					if (active.indexOf(handler) < 0)
						active.push(handler);
				var op:HlOp = body.opcodes[index];
				if (op == HlOp.Trap) {
					handlerEdge = blockOf[labels[body.b[index]]];
					reach(handlerEdge, stack);
					stack.push(handlerEdge);
				} else if (op == HlOp.EndTrap) {
					if (stack.length == 0)
						return null;
					stack.pop();
				}
			}
			for (edge in successorStart[block]...successorStart[block + 1])
				if (successors[edge] != handlerEdge)
					reach(successors[edge], stack);
		}
		return consistent ? handlers : null;
	}

	static function exits(op:HlOp):Bool
		return op == HlOp.Return || op == HlOp.Throw || op == HlOp.Rethrow;
}
