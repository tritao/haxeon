package compiler.backend.wasm.lower;

import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmTypes.WasmHeapType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import std.memory.Arena;

/**
 * Writes null over a reference local at its last read, where the function made the value itself (a call's result or a
 * new object) and a loop that calls or allocates can still run after it.
 *
 * An engine's baseline compiler (V8's Liftoff) takes every local of a frame for a root, live or not, and a function
 * called once, such as `main` or a driver loop, never leaves that tier. The dead value then survives every collection
 * until the local is written again: a loop that builds a tree and reads it keeps the last one alive while it builds the
 * next, which promotes both into the old generation. An optimizing compiler sees the value is dead and the write
 * costs it nothing.
 *
 * Without such a loop ahead, a dead local holds at most its one value until the function returns, which is not worth
 * the bytes: most functions, straight-line wrappers and dispatch among them, are left as they are.
 *
 * A value read out of a field or an element, or passed in, is left alone: what holds it usually holds it still, and the
 * functions that walk a structure are the hot ones. So is one whose last read stores it into a field, an element or a
 * global, which holds it from then on. Which value a read sees is followed through the body, since locals that share a
 * slot need not have the same origin. A local that is not nullable cannot be cleared.
 */
class WasmDeadReferenceClearing {
	/** Clears in the body of `scratch`, where it leaves the result. */
	public static function run(scratch:WasmBodyScratch, locals:Array<WasmLocal>, parameters:Int):Void {
		var count = locals.length;
		// The liveness sets grow with the locals times the blocks; past coalescing's limit, keep them as they are.
		if (count == 0 || count > WasmLocalCoalescing.MAX_LOCALS)
			return;
		var body = scratch.body, arena = scratch.arena;
		var made = arena.alloc<Int>(count), candidates = 0;
		made.fill(0);
		for (position in 0...body.length)
			switch body[position] {
				case LocalSet(index) | LocalTee(index) if (index >= parameters && made.get(index - parameters) == 0):
					if (nullableReference(locals[index - parameters].type) != null && makesValue(body, position - 1)) {
						made.set(index - parameters, 1);
						candidates++;
					}
				default:
			}
		var flow = scratch.flow;
		if (candidates == 0 || !flow.build(body, arena))
			return;
		var loops = allocatingLoopsAhead(body, flow, arena);
		if (loops == null)
			return;
		var blocks = flow.starts.length,
			words = (count + 31) >> 5,
			fresh = freshReads(body, flow, parameters, words, arena),
			liveOut = WasmLocalCoalescing.liveOutOf(body, flow, parameters, words, arena),
			live = arena.alloc<Int>(words),
			// The local to clear after the instruction at each position, or -1.
			clears = arena.alloc<Int>(body.length),
			cleared = 0;
		clears.fill(-1);
		for (block in 0...blocks) {
			// A loop's head starts a block of its own, so none begins between a read and the end of its block.
			var later = false;
			for (edge in flow.firstEdge[block]...flow.firstEdge[block + 1])
				later = later || loops.get(flow.successors[edge]) != 0;
			if (!later)
				continue;
			for (word in 0...words)
				live.set(word, liveOut.get(block * words + word));
			var position = flow.ends[block];
			while (position >= flow.starts[block]) {
				var instruction = body[position];
				switch instruction {
					case LocalGet(index) if (index >= parameters):
						var local = index - parameters, word = local >> 5, bit = 1 << (local & 31);
						if (made.get(local) != 0 && live.get(word) & bit == 0 && fresh.get(position) != 0
							&& !stored(body, position + 1)) {
							clears.set(position, index);
							cleared++;
						}
						live.set(word, live.get(word) | bit);
					case LocalSet(index) | LocalTee(index) if (index >= parameters):
						var local = index - parameters, word = local >> 5;
						live.set(word, live.get(word) & ~(1 << (local & 31)));
					default:
				}
				position--;
			}
		}
		if (cleared == 0)
			return;
		var result = scratch.clearNext();
		for (position in 0...body.length) {
			result.push(body[position]);
			var index = clears.get(position);
			if (index >= 0) {
				var heap = nullableReference(locals[index - parameters].type);
				if (heap != null)
					result.push(RefNull(heap));
				result.push(scratch.localSet(index));
			}
		}
		scratch.swap();
	}

	static function nullableReference(type:WasmValueType):Null<WasmHeapType>
		return switch type {
			case Ref(reference) if (reference.nullable): reference.heap;
			default: null;
		};

	/** Whether the value the instruction at `position` leaves is one a call returned or a new object. */
	static function makesValue(body:Array<WasmInstruction>, position:Int):Bool {
		while (position >= 0)
			switch body[position] {
				case RefCast(_) | LocalTee(_):
					position--;
				case Call(_) | CallIndirect(_) | StructNew(_) | StructNewDefault(_) | ArrayNew(_) | ArrayNewDefault(_)
					| ArrayNewData(_, _):
					return true;
				default:
					return false;
			}
		return false;
	}

	static function callsOrAllocates(instruction:WasmInstruction):Bool
		return switch instruction {
			case Call(_) | CallIndirect(_) | StructNew(_) | StructNewDefault(_) | ArrayNew(_) | ArrayNewDefault(_)
				| ArrayNewData(_, _): true;
			default: false;
		};

	/** Whether the value on the stack at `position` goes straight into a field, an element or a global. */
	static function stored(body:Array<WasmInstruction>, position:Int):Bool {
		while (position < body.length)
			switch body[position] {
				case RefCast(_):
					position++;
				case StructSet(_, _) | ArraySet(_) | GlobalSet(_):
					return true;
				default:
					return false;
			}
		return false;
	}

	/**
	 * For each position that reads a local, 1 when the value read may be one the function made: some path to it last wrote
	 * the local with a call's result, a new object, or a copy of such a value.
	 */
	static function freshReads(body:Array<WasmInstruction>, flow:WasmLocalCoalescing.WasmControlFlow, parameters:Int,
			words:Int, arena:Arena):ArenaSlice<Int> {
		var blocks = flow.starts.length,
			// The locals that may hold a made value where each block starts.
			entry = arena.alloc<Int>(blocks * words),
			held = arena.alloc<Int>(words),
			result = arena.alloc<Int>(body.length);
		entry.fill(0);
		result.fill(0);
		var changed = true;
		while (changed) {
			changed = false;
			for (block in 0...blocks) {
				for (word in 0...words)
					held.set(word, entry.get(block * words + word));
				for (position in flow.starts[block]...flow.ends[block] + 1)
					switch body[position] {
						case LocalGet(index) if (index >= parameters):
							var local = index - parameters;
							result.set(position, (held.get(local >> 5) >>> (local & 31)) & 1);
						case LocalSet(index) | LocalTee(index) if (index >= parameters):
							var local = index - parameters,
								word = local >> 5,
								bit = 1 << (local & 31),
								source = position - 1;
							// A cast and a tee pass their operand on.
							while (source >= 0 && body[source].match(RefCast(_) | LocalTee(_)))
								source--;
							var fresh = makesValue(body, source) || (source >= 0 && switch body[source] {
								case LocalGet(_): result.get(source) != 0;
								default: false;
							});
							held.set(word, fresh ? held.get(word) | bit : held.get(word) & ~bit);
						default:
					}
				for (edge in flow.firstEdge[block]...flow.firstEdge[block + 1]) {
					var other = flow.successors[edge] * words;
					for (word in 0...words) {
						var bits = entry.get(other + word) | held.get(word);
						if (bits != entry.get(other + word)) {
							entry.set(other + word, bits);
							changed = true;
						}
					}
				}
			}
		}
		return result;
	}

	/**
	 * For each block, 1 when it can continue at the head of a loop that calls or allocates, or is one; null when the body
	 * has no such loop. A block inside such a loop that only leaves it, as one that returns does, has no loop ahead.
	 */
	static function allocatingLoopsAhead(body:Array<WasmInstruction>, flow:WasmLocalCoalescing.WasmControlFlow,
			arena:Arena):Null<ArenaSlice<Int>> {
		var blocks = flow.starts.length,
			ahead = arena.alloc<Int>(blocks),
			// For each open control instruction: its block if it is a loop, else -1; and the calls and allocations before it.
			openBlocks = arena.alloc<Int>(body.length),
			openCalls = arena.alloc<Int>(body.length),
			depth = 0,
			calls = 0,
			found = false;
		ahead.fill(0);
		for (block in 0...blocks)
			for (position in flow.starts[block]...flow.ends[block] + 1) {
				var instruction = body[position];
				switch instruction {
					case Block(_) | Loop(_) | If(_) | Try(_):
						openBlocks.set(depth, instruction.match(Loop(_)) ? block : -1);
						openCalls.set(depth, calls);
						depth++;
					case End if (depth > 0):
						depth--;
						var head = openBlocks.get(depth);
						if (head >= 0 && calls > openCalls.get(depth)) {
							found = true;
							ahead.set(head, 1);
						}
					default:
						if (callsOrAllocates(instruction))
							calls++;
				}
			}
		if (!found)
			return null;
		var changed = true;
		while (changed) {
			changed = false;
			var block = blocks - 1;
			while (block >= 0) {
				if (ahead.get(block) == 0)
					for (edge in flow.firstEdge[block]...flow.firstEdge[block + 1])
						if (ahead.get(flow.successors[edge]) != 0) {
							ahead.set(block, 1);
							changed = true;
							break;
						}
				block--;
			}
		}
		return ahead;
	}
}
