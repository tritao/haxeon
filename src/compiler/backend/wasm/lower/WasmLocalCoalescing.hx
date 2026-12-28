package compiler.backend.wasm.lower;

import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmModule;
import portable.Arena;

using portable.Arena;

/**
 * Shares one local slot among locals of one type whose values are never live at the same time, as binaryen's
 * coalesce-locals does. Lowering gives every value its own local, so a function has as many locals as values that
 * outlive the operand stack, though few are live at once.
 *
 * Liveness runs over the body's structured control flow: blocks, loops, ifs, branches, and `try`/`catch`, where a call
 * or a throw inside a try body may continue at any of its handlers or at the handlers of a try around it. Two locals
 * interfere when one is written while the other is live, which also covers a local read before any write: it holds
 * its zero from the function's entry, so it is live there and no other local's write may come before its read. A
 * parameter keeps its slot. A body with a `try_table` is left alone; lowering emits the older `try` form.
 *
 * The liveness sets, the interference matrix and the control-flow tables are scratch of one function, allocated in the
 * caller's arena, which the caller resets between functions.
 */
class WasmLocalCoalescing {
	/** A function with more locals than this keeps them: the interference matrix grows with their square. */
	static inline final MAX_LOCALS = 4096;

	public static function run(body:Array<WasmInstruction>, locals:Array<WasmLocal>, parameters:Int, arena:Arena):{
		body:Array<WasmInstruction>,
		locals:Array<WasmLocal>
	} {
		var count = locals.length;
		if (count < 2)
			return {body: body, locals: locals};
		var flow = ControlFlow.of(body, arena);
		if (flow == null)
			return {body: body, locals: locals};
		if (count > MAX_LOCALS) {
			var reduced = coalesceBlockLocals(body, locals, parameters, flow, arena);
			body = reduced.body;
			locals = reduced.locals;
			count = locals.length;
			if (count < 2 || count > MAX_LOCALS)
				return {body: body, locals: locals};
		}
		var words = (count + 31) >> 5, interference = arena.allocInts(count * words);
		interference.fill(0);
		interferenceOf(body, flow, parameters, words, interference, arena);
		var slotOf:Array<Int> = [],
			slotTypes:Array<String> = [],
			slotMembers:Array<Array<Int>> = [],
			merged:Array<WasmLocal> = [];
		for (local in 0...count) {
			var key = WasmModule.valueTypeKey(locals[local].type), chosen = -1;
			for (slot in 0...slotTypes.length) {
				if (slotTypes[slot] != key)
					continue;
				var free = true;
				for (member in slotMembers[slot])
					if (interferes(interference, words, local, member)) {
						free = false;
						break;
					}
				if (free) {
					chosen = slot;
					break;
				}
			}
			if (chosen < 0) {
				chosen = slotTypes.length;
				slotTypes.push(key);
				slotMembers.push([]);
				merged.push(locals[local]);
			}
			slotMembers[chosen].push(local);
			slotOf.push(chosen);
		}
		// Group slots by Wasm value type so `WasmEncoder.writeLocals` emits one run per distinct type,
		// ordering hotter type groups and slots first to keep frequent local indices in 1-byte LEB128.
		var slotRefs = [for (_ in 0...merged.length) 0];
		for (instruction in body)
			switch instruction {
				case LocalGet(local) | LocalSet(local) | LocalTee(local) if (local >= parameters):
					slotRefs[slotOf[local - parameters]]++;
				default:
			}
		var groupIndex:Map<String, Int> = [],
			groups:Array<{key:String, totalRefs:Int, slots:Array<Int>, first:Int}> = [];
		for (slot in 0...merged.length) {
			var key = slotTypes[slot], gi = groupIndex.get(key);
			if (gi == null) {
				gi = groups.length;
				groupIndex.set(key, gi);
				groups.push({key: key, totalRefs: 0, slots: [], first: slot});
			}
			groups[gi].totalRefs += slotRefs[slot];
			groups[gi].slots.push(slot);
		}
		groups.sort((left, right) -> left.totalRefs != right.totalRefs
			? right.totalRefs - left.totalRefs : left.first - right.first);
		var perm = [for (_ in 0...merged.length) 0],
			ordered:Array<WasmLocal> = [];
		for (group in groups) {
			group.slots.sort((left, right) -> slotRefs[left] != slotRefs[right]
				? slotRefs[right] - slotRefs[left] : left - right);
			for (slot in group.slots) {
				perm[slot] = ordered.length;
				ordered.push(merged[slot]);
			}
		}
		var reordered = merged.length != count;
		if (!reordered)
			for (slot in 0...merged.length)
				if (perm[slot] != slot) {
					reordered = true;
					break;
				}
		if (!reordered)
			return {body: body, locals: locals};
		for (local in 0...slotOf.length)
			slotOf[local] = perm[slotOf[local]];
		merged = ordered;
		function translated(index:Int):Int
			return index < parameters ? index : parameters + slotOf[index - parameters];
		var result:Array<WasmInstruction> = [], index = 0;
		while (index < body.length) {
			var instruction = body[index];
			// A copy between two locals that now share a slot copies nothing.
			if (index + 1 < body.length)
				switch [instruction, body[index + 1]] {
					case [LocalGet(source), LocalSet(target)] if (translated(source) == translated(target)):
						index += 2;
						continue;
					case [LocalGet(source), LocalTee(target)] if (translated(source) == translated(target)):
						result.push(LocalGet(translated(source)));
						index += 2;
						continue;
					default:
				}
			result.push(switch instruction {
				case LocalGet(local): LocalGet(translated(local));
				case LocalSet(local): LocalSet(translated(local));
				case LocalTee(local): LocalTee(translated(local));
				default: instruction;
			});
			index++;
		}
		return {body: result, locals: merged};
	}

	/**
	 * Linear-time pre-pass for huge functions exceeding `MAX_LOCALS`: coalesces locals whose entire lifetime is
	 * contained within one basic block (first access is a write, all accesses in the same block) into a shared
	 * per-type scratch pool across all blocks. Because such locals are never live across any block boundary,
	 * they cannot interfere across blocks or exception edges, and shrinking them typically brings the function
	 * well below `MAX_LOCALS` for full CFG coalescing.
	 */
	static function coalesceBlockLocals(body:Array<WasmInstruction>, locals:Array<WasmLocal>, parameters:Int,
			flow:ControlFlow, arena:Arena):{
				body:Array<WasmInstruction>,
				locals:Array<WasmLocal>
			} {
		var count = locals.length,
			ownerBlock = arena.allocInts(count),
			firstPos = arena.allocInts(count),
			lastPos = arena.allocInts(count);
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
			return {body: body, locals: locals};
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
			return {body: body, locals: locals};
		var rewritten = [for (instruction in body)
			switch instruction {
				case LocalGet(local) if (local >= parameters): LocalGet(parameters + slotOf[local - parameters]);
				case LocalSet(local) if (local >= parameters): LocalSet(parameters + slotOf[local - parameters]);
				case LocalTee(local) if (local >= parameters): LocalTee(parameters + slotOf[local - parameters]);
				default: instruction;
			}];
		return {body: rewritten, locals: merged};
	}

	static inline function interferes(matrix:ArenaInts, words:Int, left:Int, right:Int):Bool
		return matrix.get(left * words + (right >> 5)) & (1 << (right & 31)) != 0;

	/** Sets the bits of `mask` in the word at `index` of `bits`. */
	static inline function setBits(bits:ArenaInts, index:Int, mask:Int):Void
		bits.set(index, bits.get(index) | mask);

	/** Clears the bits of `mask` in the word at `index` of `bits`. */
	static inline function clearBits(bits:ArenaInts, index:Int, mask:Int):Void
		bits.set(index, bits.get(index) & ~mask);

	/**
	 * Fills `matrix`, zero, with one row of bits per local: the locals written while it is live, or live while it is
	 * written.
	 */
	static function interferenceOf(body:Array<WasmInstruction>, flow:ControlFlow, parameters:Int, words:Int,
			matrix:ArenaInts, arena:Arena):Void {
		var blocks = flow.starts.length,
			liveIn = arena.allocInts(blocks * words),
			liveOut = arena.allocInts(blocks * words),
			uses = arena.allocInts(blocks * words),
			defs = arena.allocInts(blocks * words),
			live = arena.allocInts(words);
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
				for (successor in flow.successors[block]) {
					var other = successor * words;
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
						for (word in 0...words) {
							var bits = live.get(word);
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
 * block, which also continues at the handlers.
 */
private class ControlFlow {
	public final starts:Array<Int> = [];
	public final ends:Array<Int> = [];
	public final successors:Array<Array<Int>> = [];

	function new() {}

	/**
	 * The body's blocks, or null when it holds a `try_table`, which coalescing leaves alone. Its per-position tables are
	 * scratch in `arena`.
	 */
	public static function of(body:Array<WasmInstruction>, arena:Arena):Null<ControlFlow> {
		var length = body.length,
			endOf = arena.allocInts(length),
			elseOf = arena.allocInts(length),
			catchesOf:Map<Int, Array<Int>> = [],
			openers:Array<Int> = [];
		endOf.fill(-1);
		elseOf.fill(-1);
		for (position in 0...length)
			switch body[position] {
				case TryTable(_, _):
					return null;
				case Block(_) | Loop(_) | If(_) | Try(_):
					openers.push(position);
				case Else:
					elseOf.set(openers[openers.length - 1], position);
				case Catch(_):
					var opener = openers[openers.length - 1], catches = catchesOf.get(opener);
					if (catches == null)
						catchesOf.set(opener, catches = []);
					catches.push(position);
				case End:
					var opener = openers.pop();
					if (opener != null)
						endOf.set(opener, position);
				default:
			}
		var flow = new ControlFlow(), blockAt = arena.allocInts(length);
		// Pass one marks where blocks end; pass two links them, once every position has its block.
		var frames:Array<Frame> = [], ending = arena.allocInts(length);
		ending.fill(0);
		for (position in 0...length) {
			var instruction = body[position];
			if (isControl(instruction)) {
				ending.set(position, 1);
				if (position > 0)
					ending.set(position - 1, 1);
			}
			switch instruction {
				case Block(_) | Loop(_) | If(_):
					frames.push({opener: position, inHandler: false});
				case Try(_):
					frames.push({opener: position, inHandler: false});
				case Catch(_):
					frames[frames.length - 1].inHandler = true;
				case End:
					frames.pop();
				case Call(_) | CallIndirect(_) if (insideTryBody(body, frames)):
					ending.set(position, 1);
				default:
			}
		}
		var start = 0;
		for (position in 0...length) {
			blockAt.set(position, flow.starts.length);
			if (ending.get(position) != 0 || position == length - 1) {
				flow.starts.push(start);
				flow.ends.push(position);
				start = position + 1;
			}
		}
		frames = [];
		for (block in 0...flow.starts.length) {
			var last = flow.ends[block], instruction = body[last], next:Array<Int> = [];
			// Every control instruction ends its block, so `frames` holds what is open at `last` when blocks go in order.
			switch instruction {
				case Block(_) | Loop(_) | If(_) | Try(_):
					frames.push({opener: last, inHandler: false});
					to(next, blockAt, last + 1);
					if (instruction.match(If(_)))
						to(next, blockAt, elseOf.get(last) >= 0 ? elseOf.get(last) + 1 : endOf.get(last));
				case Else:
					to(next, blockAt, endOf.get(frames[frames.length - 1].opener));
				case Catch(_):
					var frame = frames[frames.length - 1];
					frame.inHandler = true;
					to(next, blockAt, endOf.get(frame.opener));
				case End:
					frames.pop();
					to(next, blockAt, last + 1);
				case Br(depth):
					to(next, blockAt, label(body, frames, endOf, depth));
				case BrIf(depth):
					to(next, blockAt, last + 1);
					to(next, blockAt, label(body, frames, endOf, depth));
				case BrTable(targets, defaultDepth):
					for (depth in targets)
						to(next, blockAt, label(body, frames, endOf, depth));
					to(next, blockAt, label(body, frames, endOf, defaultDepth));
				case Return | Unreachable:
				case Throw(_):
					handlers(body, frames, catchesOf, next, blockAt);
				case Call(_) | CallIndirect(_):
					to(next, blockAt, last + 1);
					handlers(body, frames, catchesOf, next, blockAt);
				default:
					to(next, blockAt, last + 1);
			}
			flow.successors.push(next);
		}
		return flow;
	}

	/** Adds the block at `position` to `next`, unless it is past the body or already there. */
	static function to(next:Array<Int>, blockAt:ArenaInts, position:Int):Void
		if (position >= 0 && position < blockAt.length && next.indexOf(blockAt.get(position)) < 0)
			next.push(blockAt.get(position));

	/** Where a branch `depth` labels out from the innermost open frame continues: a loop's head or a block's end. */
	static function label(body:Array<WasmInstruction>, frames:Array<Frame>, endOf:ArenaInts, depth:Int):Int {
		if (depth >= frames.length)
			return -1;
		var opener = frames[frames.length - 1 - depth].opener;
		return body[opener].match(Loop(_)) ? opener : endOf.get(opener);
	}

	/** Adds the handlers of every try whose body is open, innermost first, to `next`. */
	static function handlers(body:Array<WasmInstruction>, frames:Array<Frame>, catchesOf:Map<Int, Array<Int>>,
			next:Array<Int>, blockAt:ArenaInts):Void {
		var frame = frames.length - 1;
		while (frame >= 0) {
			var entry = frames[frame];
			if (body[entry.opener].match(Try(_)) && !entry.inHandler) {
				var catches = catchesOf.get(entry.opener);
				if (catches != null)
					for (position in catches)
						to(next, blockAt, position + 1);
			}
			frame--;
		}
	}

	static function insideTryBody(body:Array<WasmInstruction>, frames:Array<Frame>):Bool {
		for (frame in frames)
			if (body[frame.opener].match(Try(_)) && !frame.inHandler)
				return true;
		return false;
	}

	static function isControl(instruction:WasmInstruction):Bool
		return switch instruction {
			case Block(_) | Loop(_) | If(_) | Else | End | Try(_) | Catch(_) | Br(_) | BrIf(_) | BrTable(_, _) | Return
				| Unreachable | Throw(_):
				true;
			default: false;
		};
}

private typedef Frame = {
	final opener:Int;
	var inHandler:Bool;
}
