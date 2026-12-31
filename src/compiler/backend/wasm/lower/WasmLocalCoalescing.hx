package compiler.backend.wasm.lower;

import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmTypeEquality;
import compiler.backend.wasm.WasmModule;
import std.memory.Arena;

/**
 * Shares one local slot among locals of one type whose values are never live at the same time, as binaryen's
 * coalesce-locals does. Lowering gives every value its own local, so a function has as many locals as values that
 * outlive the operand stack, though few are live at once.
 *
 * Liveness runs over the body's structured control flow: blocks, loops, ifs, branches, and `try`/`catch`, where a call
 * or a throw inside a try body may continue at any of its handlers or at the handlers of a try around it. Two locals
 * interfere when one is written while the other is live, which also covers a local read before any write: it holds
 * its zero from the function's entry, so it is live there and no other local's write may come before its read. A copy
 * from one local to another is no such write for its source, and the two take one slot where they can, which drops the
 * copy. A parameter keeps its slot. A body with a `try_table` is left alone; lowering emits the older `try` form.
 *
 * The liveness sets, the interference matrix, the slots and the control-flow tables are in the caller's scratch.
 */
class WasmLocalCoalescing {
	/** A function with more locals than this keeps them: the interference matrix grows with their square. */
	public static inline final MAX_LOCALS = 8192;

	/** Coalesces `locals`, those after the `parameters`, in the body of `scratch`, where it leaves the result; returns the locals. */
	public static function run(scratch:WasmBodyScratch, locals:Array<WasmLocal>, parameters:Int):Array<WasmLocal> {
		var count = locals.length, arena = scratch.arena, flow = scratch.flow;
		if (count < 2 || !flow.build(scratch.body, arena))
			return locals;
		if (count > MAX_LOCALS) {
			locals = coalesceBlockLocals(scratch, locals, parameters);
			count = locals.length;
			if (count < 2 || count > MAX_LOCALS)
				return locals;
		}
		var body = scratch.body, words = (count + 31) >> 5, interference = arena.alloc<Int>(count * words);
		interference.fill(0);
		interferenceOf(body, flow, parameters, words, interference, arena);
		// A slot is named by the first local put in it. `nextInSlot` links a slot's locals from there, `-1` after the last, which
		// `lastInSlot` has. Slots of one type are tried in the order they were made, `nextOfType` linking them; a type is
		// named by its first slot, and `types` lists those.
		var slotOf = arena.alloc<Int>(count),
			nextInSlot = arena.alloc<Int>(count),
			lastInSlot = arena.alloc<Int>(count),
			typeOf = arena.alloc<Int>(count),
			nextOfType = arena.alloc<Int>(count),
			types = arena.alloc<Int>(count),
			copies = copyPairs(body, count, parameters, arena),
			typeCount = 0,
			slotCount = 0;
		nextInSlot.fill(-1);
		nextOfType.fill(-1);
		for (local in 0...count) {
			var type = -1;
			for (index in 0...typeCount)
				if (WasmTypeEquality.valueTypes(locals[types.get(index)].type, locals[local].type)) {
					type = types.get(index);
					break;
				}
			var slot = type < 0 ? -1 : slotOfCopy(copies, local, type, slotOf, typeOf, nextInSlot, interference, words),
				last = -1;
			if (slot < 0) {
				slot = type;
				while (slot >= 0 && !fits(slot, local, nextInSlot, interference, words)) {
					last = slot;
					slot = nextOfType.get(slot);
				}
			}
			if (slot < 0) {
				slot = local;
				slotCount++;
				if (type < 0) {
					type = local;
					types.set(typeCount++, local);
				} else
					nextOfType.set(last, local);
				typeOf.set(slot, type);
			} else
				nextInSlot.set(lastInSlot.get(slot), local);
			lastInSlot.set(slot, local);
			slotOf.set(local, slot);
		}
		// Group slots by Wasm value type so `WasmEncoder.writeLocals` emits one run per distinct type,
		// ordering hotter type groups and slots first to keep frequent local indices in 1-byte LEB128.
		var slotRefs = arena.alloc<Int>(count), typeRefs = arena.alloc<Int>(count);
		slotRefs.fill(0);
		typeRefs.fill(0);
		for (instruction in body)
			switch instruction {
				case LocalGet(local) | LocalSet(local) | LocalTee(local) if (local >= parameters):
					var slot = slotOf.get(local - parameters), type = typeOf.get(slot);
					slotRefs.set(slot, slotRefs.get(slot) + 1);
					typeRefs.set(type, typeRefs.get(type) + 1);
				default:
			}
		var order = scratch.order;
		order.truncate(0);
		for (local in 0...count)
			if (slotOf.get(local) == local)
				order.push(local);
		order.sort((left, right) -> {
			var leftType = typeOf.get(left), rightType = typeOf.get(right);
			return if (leftType != rightType) {
				var refs = typeRefs.get(rightType) - typeRefs.get(leftType);
				refs != 0 ? refs : leftType - rightType;
			} else {
				var refs = slotRefs.get(right) - slotRefs.get(left);
				refs != 0 ? refs : left - right;
			};
		});
		var reordered = slotCount != count;
		for (index in 0...slotCount)
			reordered = reordered || order[index] != index;
		if (!reordered)
			return locals;
		var merged:Array<WasmLocal> = [], placeOf = arena.alloc<Int>(count);
		for (index in 0...slotCount) {
			placeOf.set(order[index], index);
			merged.push(locals[order[index]]);
		}
		for (local in 0...count)
			slotOf.set(local, placeOf.get(slotOf.get(local)));
		inline function translated(index:Int):Int
			return index < parameters ? index : parameters + slotOf.get(index - parameters);
		var result = scratch.clearNext(), index = 0;
		while (index < body.length) {
			var instruction = body[index];
			// A copy between two locals that now share a slot copies nothing.
			if (index + 1 < body.length)
				switch [instruction, body[index + 1]] {
					case [LocalGet(source), LocalSet(target)] if (translated(source) == translated(target)):
						index += 2;
						continue;
					case [LocalGet(source), LocalTee(target)] if (translated(source) == translated(target)):
						result.push(scratch.localGet(translated(source)));
						index += 2;
						continue;
					default:
				}
			result.push(switch instruction {
				case LocalGet(local): scratch.localGet(translated(local));
				case LocalSet(local): scratch.localSet(translated(local));
				case LocalTee(local): scratch.localTee(translated(local));
				default: instruction;
			});
			index++;
		}
		scratch.swap();
		return merged;
	}

	/**
	 * Linear-time pre-pass for huge functions exceeding `MAX_LOCALS`: coalesces locals whose entire lifetime is
	 * contained within one basic block (first access is a write, all accesses in the same block) into a shared
	 * per-type scratch pool across all blocks. Because such locals are never live across any block boundary,
	 * they cannot interfere across blocks or exception edges, and shrinking them typically brings the function
	 * well below `MAX_LOCALS` for full CFG coalescing.
	 */
	static function coalesceBlockLocals(scratch:WasmBodyScratch, locals:Array<WasmLocal>,
			parameters:Int):Array<WasmLocal> {
		var body = scratch.body,
			flow = scratch.flow,
			arena = scratch.arena,
			count = locals.length,
			ownerBlock = arena.alloc<Int>(count),
			firstPos = arena.alloc<Int>(count),
			lastPos = arena.alloc<Int>(count);
		ownerBlock.fill(-1);
		firstPos.fill(-1);
		lastPos.fill(-1);
		for (block in 0...flow.starts.length) {
			var start = flow.starts[block], end = flow.ends[block];
			for (pos in start...end + 1)
				switch body[pos] {
					case LocalGet(index) if (index >= parameters):
						var l = index - parameters, ob = ownerBlock.get(l);
						if (ob != block)
							ownerBlock.set(l, -2);
						else
							lastPos.set(l, pos);
					case LocalSet(index) | LocalTee(index) if (index >= parameters):
						var l = index - parameters, ob = ownerBlock.get(l);
						if (ob == -1) {
							ownerBlock.set(l, block);
							firstPos.set(l, pos);
							lastPos.set(l, pos);
						} else if (ob == block) {
							lastPos.set(l, pos);
						} else {
							ownerBlock.set(l, -2);
						}
					default:
				}
		}
		var perBlock:Map<Int, Array<Int>> = [],
			slotOf:Array<Int> = [for (_ in 0...count) -1],
			merged:Array<WasmLocal> = [],
			anyBlockLocal = false;
		for (l in 0...count) {
			var ob = ownerBlock.get(l);
			if (ob >= 0) {
				var list = perBlock.get(ob);
				if (list == null) {
					list = [];
					perBlock.set(ob, list);
				}
				list.push(l);
				anyBlockLocal = true;
			} else {
				slotOf[l] = merged.length;
				merged.push(locals[l]);
			}
		}
		if (!anyBlockLocal)
			return locals;
		var poolByType:Map<String, Array<Int>> = [];
		for (block in 0...flow.starts.length) {
			var list = perBlock.get(block);
			if (list == null)
				continue;
			list.sort((a, b) -> {
				var diff = firstPos.get(a) - firstPos.get(b);
				return diff != 0 ? diff : a - b;
			});
			var busyByType:Map<String, Array<Int>> = [];
			for (l in list) {
				var key = WasmModule.valueTypeKey(locals[l].type),
					pool = poolByType.get(key);
				if (pool == null) {
					pool = [];
					poolByType.set(key, pool);
				}
				var busy = busyByType.get(key);
				if (busy == null) {
					busy = [for (_ in 0...pool.length) -1];
					busyByType.set(key, busy);
				}
				var start = firstPos.get(l), end = lastPos.get(l), chosen = -1;
				for (i in 0...pool.length)
					if (busy[i] < start) {
						chosen = pool[i];
						busy[i] = end;
						break;
					}
				if (chosen < 0) {
					chosen = merged.length;
					merged.push(locals[l]);
					pool.push(chosen);
					busy.push(end);
				}
				slotOf[l] = chosen;
			}
		}
		if (merged.length == count)
			return locals;
		// In place: which instructions access a local, and so the blocks of `flow`, stay the same.
		for (position in 0...body.length)
			switch body[position] {
				case LocalGet(local) if (local >= parameters):
					body[position] = scratch.localGet(parameters + slotOf[local - parameters]);
				case LocalSet(local) if (local >= parameters):
					body[position] = scratch.localSet(parameters + slotOf[local - parameters]);
				case LocalTee(local) if (local >= parameters):
					body[position] = scratch.localTee(parameters + slotOf[local - parameters]);
				default:
			}
		return merged;
	}

	/**
	 * The copies from one local to another, in order: from `count` on, each entry pair is the other local of a copy and the next pair
	 * of the same local, and the first `count` entries are each local's first pair, -1 for none.
	 */
	static function copyPairs(body:Array<WasmInstruction>, count:Int, parameters:Int, arena:Arena):ArenaSlice<Int> {
		var pairs = 0;
		for (index in 1...body.length)
			if (copiedLocal(body, index, parameters) >= 0)
				pairs += 2;
		var result = arena.alloc<Int>(count + pairs * 2), last = arena.alloc<Int>(count), free = count;
		for (local in 0...count) {
			result.set(local, -1);
			last.set(local, local);
		}
		inline function add(local:Int, other:Int):Void {
			result.set(last.get(local), free);
			result.set(free, other);
			result.set(free + 1, -1);
			last.set(local, free + 1);
			free += 2;
		}
		for (index in 1...body.length) {
			var source = copiedLocal(body, index, parameters);
			if (source >= 0)
				switch body[index] {
					case LocalSet(target) | LocalTee(target):
						add(source, target - parameters);
						add(target - parameters, source);
					default:
				}
		}
		return result;
	}

	/** The local, less the parameters, whose value the write at `index` copies to another such local, or -1. */
	static function copiedLocal(body:Array<WasmInstruction>, index:Int, parameters:Int):Int
		return switch [body[index - 1], body[index]] {
			case [LocalGet(source),
				LocalSet(target) | LocalTee(target)] if (source >= parameters && target >= parameters
				&& source != target):
				source - parameters;
			default: -1;
		};

	/** A slot of `type` that a local `local` is copied from or to already has and that `local` can share, so the copy goes; or -1. */
	static function slotOfCopy(copies:ArenaSlice<Int>, local:Int, type:Int, slotOf:ArenaSlice<Int>,
			typeOf:ArenaSlice<Int>, nextInSlot:ArenaSlice<Int>, matrix:ArenaSlice<Int>, words:Int):Int {
		var pair = copies.get(local);
		while (pair >= 0) {
			var other = copies.get(pair);
			if (other < local) {
				var slot = slotOf.get(other);
				if (typeOf.get(slot) == type && fits(slot, local, nextInSlot, matrix, words))
					return slot;
			}
			pair = copies.get(pair + 1);
		}
		return -1;
	}

	/** Whether `local` interferes with no local of `slot`. */
	static function fits(slot:Int, local:Int, nextInSlot:ArenaSlice<Int>, matrix:ArenaSlice<Int>, words:Int):Bool {
		var member = slot;
		while (member >= 0) {
			if (interferes(matrix, words, local, member))
				return false;
			member = nextInSlot.get(member);
		}
		return true;
	}

	static inline function interferes(matrix:ArenaSlice<Int>, words:Int, left:Int, right:Int):Bool
		return matrix.get(left * words + (right >> 5)) & (1 << (right & 31)) != 0;

	/** Sets the bits of `mask` in the word at `index` of `bits`. */
	static inline function setBits(bits:ArenaSlice<Int>, index:Int, mask:Int):Void
		bits.set(index, bits.get(index) | mask);

	/** Clears the bits of `mask` in the word at `index` of `bits`. */
	static inline function clearBits(bits:ArenaSlice<Int>, index:Int, mask:Int):Void
		bits.set(index, bits.get(index) & ~mask);

	/**
	 * The locals live where each block ends, one row of `words` words of bits per block, a bit per local after the
	 * `parameters`; in `arena`.
	 */
	public static function liveOutOf(body:Array<WasmInstruction>, flow:WasmControlFlow, parameters:Int, words:Int,
			arena:Arena):ArenaSlice<Int> {
		var blocks = flow.starts.length,
			liveIn = arena.alloc<Int>(blocks * words),
			liveOut = arena.alloc<Int>(blocks * words),
			uses = arena.alloc<Int>(blocks * words),
			defs = arena.alloc<Int>(blocks * words);
		liveIn.fill(0);
		liveOut.fill(0);
		uses.fill(0);
		defs.fill(0);
		inline function local(index:Int):Int
			return index - parameters;
		for (block in 0...blocks) {
			var position = flow.ends[block];
			while (position >= flow.starts[block]) {
				switch body[position] {
					case LocalGet(index) if (index >= parameters):
						var bit = local(index);
						setBits(uses, block * words + (bit >> 5), 1 << (bit & 31));
					case LocalSet(index) | LocalTee(index) if (index >= parameters):
						var bit = local(index), word = block * words + (bit >> 5);
						setBits(defs, word, 1 << (bit & 31));
						clearBits(uses, word, 1 << (bit & 31));
					default:
				}
				position--;
			}
		}
		var changed = true;
		while (changed) {
			changed = false;
			var block = blocks - 1;
			while (block >= 0) {
				var base = block * words;
				for (edge in flow.firstEdge[block]...flow.firstEdge[block + 1]) {
					var other = flow.successors[edge] * words;
					for (word in 0...words)
						setBits(liveOut, base + word, liveIn.get(other + word));
				}
				for (word in 0...words) {
					var bits = uses.get(base + word) | (liveOut.get(base + word) & ~defs.get(base + word));
					if (bits != liveIn.get(base + word)) {
						liveIn.set(base + word, bits);
						changed = true;
					}
				}
				block--;
			}
		}
		return liveOut;
	}

	/**
	 * Fills `matrix`, zero, with one row of bits per local: the locals written while it is live, or live while it is
	 * written.
	 */
	static function interferenceOf(body:Array<WasmInstruction>, flow:WasmControlFlow, parameters:Int, words:Int,
			matrix:ArenaSlice<Int>, arena:Arena):Void {
		var blocks = flow.starts.length,
			liveOut = liveOutOf(body, flow, parameters, words, arena),
			live = arena.alloc<Int>(words);
		inline function local(index:Int):Int
			return index - parameters;
		for (block in 0...blocks) {
			for (word in 0...words)
				live.set(word, liveOut.get(block * words + word));
			var position = flow.ends[block];
			while (position >= flow.starts[block]) {
				switch body[position] {
					case LocalGet(index) if (index >= parameters):
						var bit = local(index);
						setBits(live, bit >> 5, 1 << (bit & 31));
					case LocalSet(index) | LocalTee(index) if (index >= parameters):
						var written = local(index);
						clearBits(live, written >> 5, 1 << (written & 31));
						// A copy leaves both locals with one value, so it alone does not keep them apart.
						var source = position > 0 ? copiedLocal(body, position, parameters) : -1;
						for (word in 0...words) {
							var bits = live.get(word);
							if (source >= 0 && source >> 5 == word)
								bits &= ~(1 << (source & 31));
							while (bits != 0) {
								var low = bits & -bits, other = (word << 5) + trailingZeros(low);
								setBits(matrix, written * words + word, low);
								setBits(matrix, other * words + (written >> 5), 1 << (written & 31));
								bits &= bits - 1;
							}
						}
					default:
				}
				position--;
			}
		}
	}

	static function trailingZeros(bit:Int):Int {
		var count = 0;
		while (bit & 1 == 0) {
			bit = bit >>> 1;
			count++;
		}
		return count;
	}
}

/**
 * The basic blocks of a structured body and the edges between them. A control instruction is a block of its own, so a
 * branch target, a block's end or a loop's head is always a block's first instruction; a call inside a try body ends its
 * block, which also continues at the handlers. `build` fills it again for each body.
 */
class WasmControlFlow {
	/** Where each block starts, and its last position. */
	public final starts:Array<Int> = [];

	public final ends:Array<Int> = [];

	/** The blocks each block continues at: those of block `b` are from `firstEdge[b]` to before `firstEdge[b + 1]`. */
	public final successors:Array<Int> = [];

	public final firstEdge:Array<Int> = [];

	/** The open control instructions of a walk: twice the position of each, plus one inside a handler of it. */
	final frames:Array<Int> = [];

	/** For each open control instruction of the first walk, itself or its last `Catch` so far. */
	final lastCatches:Array<Int> = [];

	public function new() {}

	/**
	 * Finds the body's blocks; false when it holds a `try_table`, which coalescing leaves alone. Its per-position tables are
	 * scratch in `arena`.
	 */
	public function build(body:Array<WasmInstruction>, arena:Arena):Bool {
		starts.truncate(0);
		ends.truncate(0);
		successors.truncate(0);
		firstEdge.truncate(0);
		frames.truncate(0);
		lastCatches.truncate(0);
		// `nextCatch` links a try to its first `Catch`, and each to the one after it.
		var length = body.length,
			endOf = arena.alloc<Int>(length),
			elseOf = arena.alloc<Int>(length),
			nextCatch = arena.alloc<Int>(length);
		endOf.fill(-1);
		elseOf.fill(-1);
		nextCatch.fill(-1);
		for (position in 0...length)
			switch body[position] {
				case TryTable(_, _):
					return false;
				case Block(_) | Loop(_) | If(_) | Try(_):
					frames.push(position);
					lastCatches.push(position);
				case Else:
					elseOf.set(frames[frames.length - 1], position);
				case Catch(_):
					nextCatch.set(lastCatches[lastCatches.length - 1], position);
					lastCatches[lastCatches.length - 1] = position;
				case End:
					var opener = frames.pop();
					lastCatches.pop();
					if (opener != null)
						endOf.set(opener, position);
				default:
			}
		// Pass one marks where blocks end; pass two links them, once every position has its block.
		var blockAt = arena.alloc<Int>(length), ending = arena.alloc<Int>(length);
		ending.fill(0);
		frames.truncate(0);
		for (position in 0...length) {
			var instruction = body[position];
			if (isControl(instruction)) {
				ending.set(position, 1);
				if (position > 0)
					ending.set(position - 1, 1);
			}
			switch instruction {
				case Block(_) | Loop(_) | If(_) | Try(_):
					frames.push(position << 1);
				case Catch(_):
					frames[frames.length - 1] |= 1;
				case End:
					frames.pop();
				case Call(_) | CallIndirect(_) if (insideTryBody(body)):
					ending.set(position, 1);
				default:
			}
		}
		var start = 0;
		for (position in 0...length) {
			blockAt.set(position, starts.length);
			if (ending.get(position) != 0 || position == length - 1) {
				starts.push(start);
				ends.push(position);
				start = position + 1;
			}
		}
		frames.truncate(0);
		for (block in 0...starts.length) {
			var last = ends[block], instruction = body[last];
			firstEdge.push(successors.length);
			// Every control instruction ends its block, so `frames` holds what is open at `last` when blocks go in order.
			switch instruction {
				case Block(_) | Loop(_) | If(_) | Try(_):
					frames.push(last << 1);
					to(blockAt, last + 1);
					if (instruction.match(If(_)))
						to(blockAt, elseOf.get(last) >= 0 ? elseOf.get(last) + 1 : endOf.get(last));
				case Else:
					to(blockAt, endOf.get(frames[frames.length - 1] >> 1));
				case Catch(_):
					frames[frames.length - 1] |= 1;
					to(blockAt, endOf.get(frames[frames.length - 1] >> 1));
				case End:
					frames.pop();
					to(blockAt, last + 1);
				case Br(depth):
					to(blockAt, label(body, endOf, depth));
				case BrIf(depth):
					to(blockAt, last + 1);
					to(blockAt, label(body, endOf, depth));
				case BrTable(targets, defaultDepth):
					for (depth in targets)
						to(blockAt, label(body, endOf, depth));
					to(blockAt, label(body, endOf, defaultDepth));
				case Return | Unreachable:
				case Throw(_):
					handlers(body, nextCatch, blockAt);
				case Call(_) | CallIndirect(_):
					to(blockAt, last + 1);
					handlers(body, nextCatch, blockAt);
				default:
					to(blockAt, last + 1);
			}
		}
		firstEdge.push(successors.length);
		return true;
	}

	/** Adds an edge from the last block of `firstEdge` to the one at `position`, unless it is past the body or already there. */
	function to(blockAt:ArenaSlice<Int>, position:Int):Void {
		if (position < 0 || position >= blockAt.length)
			return;
		var target = blockAt.get(position);
		for (edge in firstEdge[firstEdge.length - 1]...successors.length)
			if (successors[edge] == target)
				return;
		successors.push(target);
	}

	/** Where a branch `depth` labels out from the innermost open frame continues: a loop's head or a block's end. */
	function label(body:Array<WasmInstruction>, endOf:ArenaSlice<Int>, depth:Int):Int {
		if (depth >= frames.length)
			return -1;
		var opener = frames[frames.length - 1 - depth] >> 1;
		return body[opener].match(Loop(_)) ? opener : endOf.get(opener);
	}

	/** Adds edges to the handlers of every try whose body is open, innermost first. */
	function handlers(body:Array<WasmInstruction>, nextCatch:ArenaSlice<Int>, blockAt:ArenaSlice<Int>):Void {
		var frame = frames.length - 1;
		while (frame >= 0) {
			if (isTryBody(body, frames[frame])) {
				var position = nextCatch.get(frames[frame] >> 1);
				while (position >= 0) {
					to(blockAt, position + 1);
					position = nextCatch.get(position);
				}
			}
			frame--;
		}
	}

	function insideTryBody(body:Array<WasmInstruction>):Bool {
		for (frame in frames)
			if (isTryBody(body, frame))
				return true;
		return false;
	}

	static inline function isTryBody(body:Array<WasmInstruction>, frame:Int):Bool
		return frame & 1 == 0 && body[frame >> 1].match(Try(_));

	static function isControl(instruction:WasmInstruction):Bool
		return switch instruction {
			case Block(_) | Loop(_) | If(_) | Else | End | Try(_) | Catch(_) | Br(_) | BrIf(_) | BrTable(_, _) | Return
				| Unreachable | Throw(_):
				true;
			default: false;
		};
}
