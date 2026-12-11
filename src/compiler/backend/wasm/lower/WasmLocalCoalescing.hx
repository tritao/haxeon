package compiler.backend.wasm.lower;

import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmModule;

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
 */
class WasmLocalCoalescing {
	/** A function with more locals than this keeps them: the interference matrix grows with their square. */
	static inline final MAX_LOCALS = 4096;

	public static function run(body:Array<WasmInstruction>, locals:Array<WasmLocal>, parameters:Int):{
		body:Array<WasmInstruction>,
		locals:Array<WasmLocal>
	} {
		var count = locals.length;
		if (count < 2 || count > MAX_LOCALS)
			return {body: body, locals: locals};
		var flow = ControlFlow.of(body);
		if (flow == null)
			return {body: body, locals: locals};
		var words = (count + 31) >> 5,
			interference = interferenceOf(body, flow, parameters, count, words),
			slotOf:Array<Int> = [],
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

	static inline function interferes(matrix:Array<Int>, words:Int, left:Int, right:Int):Bool
		return matrix[left * words + (right >> 5)] & (1 << (right & 31)) != 0;

	/** Per local, a row of bits: the locals written while it is live, or live while it is written. */
	static function interferenceOf(body:Array<WasmInstruction>, flow:ControlFlow, parameters:Int, count:Int,
			words:Int):Array<Int> {
		var blocks = flow.starts.length,
			liveIn = [for (_ in 0...blocks * words) 0],
			liveOut = [for (_ in 0...blocks * words) 0],
			uses = [for (_ in 0...blocks * words) 0],
			defs = [for (_ in 0...blocks * words) 0];
		inline function local(index:Int):Int
			return index - parameters;
		for (block in 0...blocks) {
			var position = flow.ends[block];
			while (position >= flow.starts[block]) {
				switch body[position] {
					case LocalGet(index) if (index >= parameters):
						var bit = local(index), word = block * words + (bit >> 5);
						uses[word] |= 1 << (bit & 31);
					case LocalSet(index) | LocalTee(index) if (index >= parameters):
						var bit = local(index), word = block * words + (bit >> 5);
						defs[word] |= 1 << (bit & 31);
						uses[word] &= ~(1 << (bit & 31));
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
						liveOut[base + word] |= liveIn[other + word];
				}
				for (word in 0...words) {
					var live = uses[base + word] | (liveOut[base + word] & ~defs[base + word]);
					if (live != liveIn[base + word]) {
						liveIn[base + word] = live;
						changed = true;
					}
				}
				block--;
			}
		}
		var matrix = [for (_ in 0...count * words) 0], live = [for (_ in 0...words) 0];
		for (block in 0...blocks) {
			for (word in 0...words)
				live[word] = liveOut[block * words + word];
			var position = flow.ends[block];
			while (position >= flow.starts[block]) {
				switch body[position] {
					case LocalGet(index) if (index >= parameters):
						var bit = local(index);
						live[bit >> 5] |= 1 << (bit & 31);
					case LocalSet(index) | LocalTee(index) if (index >= parameters):
						var written = local(index);
						live[written >> 5] &= ~(1 << (written & 31));
						for (word in 0...words) {
							var bits = live[word];
							while (bits != 0) {
								var low = bits & -bits, other = (word << 5) + trailingZeros(low);
								matrix[written * words + word] |= low;
								matrix[other * words + (written >> 5)] |= 1 << (written & 31);
								bits &= bits - 1;
							}
						}
					default:
				}
				position--;
			}
		}
		return matrix;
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

	/** The body's blocks, or null when it holds a `try_table`, which coalescing leaves alone. */
	public static function of(body:Array<WasmInstruction>):Null<ControlFlow> {
		var length = body.length,
			endOf = [for (_ in 0...length) -1],
			elseOf = [for (_ in 0...length) -1],
			catchesOf:Map<Int, Array<Int>> = [],
			openers:Array<Int> = [];
		for (position in 0...length)
			switch body[position] {
				case TryTable(_, _):
					return null;
				case Block(_) | Loop(_) | If(_) | Try(_):
					openers.push(position);
				case Else:
					elseOf[openers[openers.length - 1]] = position;
				case Catch(_):
					var opener = openers[openers.length - 1], catches = catchesOf.get(opener);
					if (catches == null)
						catchesOf.set(opener, catches = []);
					catches.push(position);
				case End:
					var opener = openers.pop();
					if (opener != null)
						endOf[opener] = position;
				default:
			}
		var flow = new ControlFlow(), blockAt = [for (_ in 0...length) -1];
		// Pass one marks where blocks end; pass two links them, once every position has its block.
		var frames:Array<Frame> = [], ending = [for (_ in 0...length) false];
		for (position in 0...length) {
			var instruction = body[position];
			if (isControl(instruction)) {
				ending[position] = true;
				if (position > 0)
					ending[position - 1] = true;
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
					ending[position] = true;
				default:
			}
		}
		var start = 0;
		for (position in 0...length) {
			blockAt[position] = flow.starts.length;
			if (ending[position] || position == length - 1) {
				flow.starts.push(start);
				flow.ends.push(position);
				start = position + 1;
			}
		}
		frames = [];
		for (block in 0...flow.starts.length) {
			var last = flow.ends[block], instruction = body[last], next:Array<Int> = [];
			inline function to(position:Int)
				if (position >= 0 && position < length && next.indexOf(blockAt[position]) < 0)
					next.push(blockAt[position]);
			function label(depth:Int):Int {
				if (depth >= frames.length)
					return -1;
				var opener = frames[frames.length - 1 - depth].opener;
				return body[opener].match(Loop(_)) ? opener : endOf[opener];
			}
			function handlers():Void {
				var frame = frames.length - 1;
				while (frame >= 0) {
					var entry = frames[frame];
					if (body[entry.opener].match(Try(_)) && !entry.inHandler) {
						var catches = catchesOf.get(entry.opener);
						if (catches != null)
							for (position in catches)
								to(position + 1);
					}
					frame--;
				}
			}
			// Every control instruction ends its block, so `frames` holds what is open at `last` when blocks go in order.
			switch instruction {
				case Block(_) | Loop(_) | If(_) | Try(_):
					frames.push({opener: last, inHandler: false});
					to(last + 1);
					if (instruction.match(If(_)))
						to(elseOf[last] >= 0 ? elseOf[last] + 1 : endOf[last]);
				case Else:
					to(endOf[frames[frames.length - 1].opener]);
				case Catch(_):
					var frame = frames[frames.length - 1];
					frame.inHandler = true;
					to(endOf[frame.opener]);
				case End:
					frames.pop();
					to(last + 1);
				case Br(depth):
					to(label(depth));
				case BrIf(depth):
					to(last + 1);
					to(label(depth));
				case BrTable(targets, defaultDepth):
					for (depth in targets)
						to(label(depth));
					to(label(defaultDepth));
				case Return | Unreachable:
				case Throw(_):
					handlers();
				case Call(_) | CallIndirect(_):
					to(last + 1);
					handlers();
				default:
					to(last + 1);
			}
			flow.successors.push(next);
		}
		return flow;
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
