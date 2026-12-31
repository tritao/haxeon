package compiler.backend.wasm.lower;

import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmTypes.WasmHeapType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import std.memory.Arena;

/**
 * Writes null over a reference local at its last read, where the function made the value itself (a call's result or a
 * new object) and may still call or allocate before it returns.
 *
 * An engine's baseline compiler (V8's Liftoff) takes every local of a frame for a root, live or not, and a function
 * called once, such as `main` or a driver loop, never leaves that tier. The dead value then survives every collection
 * until the local is written again: a loop that builds a tree and reads it keeps the last one alive while it builds the
 * next, which promotes both into the old generation. An optimizing compiler sees the value is dead and the write
 * costs it nothing.
 *
 * A value read out of a field or an element, or passed in, is left alone: what holds it usually holds it still, and the
 * functions that walk a structure are the hot ones. A local that is not nullable cannot be cleared.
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
		var blocks = flow.starts.length,
			words = (count + 31) >> 5,
			liveOut = WasmLocalCoalescing.liveOutOf(body, flow, parameters, words, arena),
			runs = runsFrom(body, flow, arena),
			live = arena.alloc<Int>(words),
			// The local to clear after the instruction at each position, or -1.
			clears = arena.alloc<Int>(body.length),
			cleared = 0;
		clears.fill(-1);
		for (block in 0...blocks) {
			for (word in 0...words)
				live.set(word, liveOut.get(block * words + word));
			var later = false;
			for (edge in flow.firstEdge[block]...flow.firstEdge[block + 1])
				later = later || runs.get(flow.successors[edge]) != 0;
			var position = flow.ends[block];
			while (position >= flow.starts[block]) {
				var instruction = body[position];
				switch instruction {
					case LocalGet(index) if (index >= parameters):
						var local = index - parameters, word = local >> 5, bit = 1 << (local & 31);
						if (later && made.get(local) != 0 && live.get(word) & bit == 0) {
							clears.set(position, index);
							cleared++;
						}
						live.set(word, live.get(word) | bit);
					case LocalSet(index) | LocalTee(index) if (index >= parameters):
						var local = index - parameters, word = local >> 5;
						live.set(word, live.get(word) & ~(1 << (local & 31)));
					default:
						later = later || callsOrAllocates(instruction);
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

	/** For each block, 1 when it or a block it can continue at calls or allocates. */
	static function runsFrom(body:Array<WasmInstruction>, flow:WasmLocalCoalescing.WasmControlFlow,
			arena:Arena):ArenaSlice<Int> {
		var blocks = flow.starts.length, runs = arena.alloc<Int>(blocks);
		runs.fill(0);
		for (block in 0...blocks)
			for (position in flow.starts[block]...flow.ends[block] + 1)
				if (callsOrAllocates(body[position])) {
					runs.set(block, 1);
					break;
				}
		var changed = true;
		while (changed) {
			changed = false;
			var block = blocks - 1;
			while (block >= 0) {
				if (runs.get(block) == 0)
					for (edge in flow.firstEdge[block]...flow.firstEdge[block + 1])
						if (runs.get(flow.successors[edge]) != 0) {
							runs.set(block, 1);
							changed = true;
							break;
						}
				block--;
			}
		}
		return runs;
	}
}
