package compiler.backend.wasm;

import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.core.InternalError;

/** Small target-level cleanup passes over a lowered function body, safe before an external Wasm optimizer. */
class WasmOptimizer {
	/** How far past a local's write `forward` looks for its one read. */
	static inline final FORWARD_WINDOW = 256;

	/** The most instructions of one computation `sinkToRead` moves. */
	static inline final SINK_LIMIT = 32;

	/**
	 * Lowering gives every value a local, so most locals carry a value from where it is computed to its one use. This
	 * keeps such a value on the operand stack instead, and drops the slots no instruction uses any more:
	 *
	 * - a local written once and read once, when the instructions between the two leave the stack as they found it
	 *   and never reach below it, loses both: the value stays where it was computed, under what they push and pop. It is
	 *   computed at the same point as before, so their side effects keep their order. Only straight-line instructions
	 *   whose operands are known qualify (`stackEffect`); a call's come from `functionType`.
	 * - otherwise, when the value's computation has no side effect and cannot trap, it moves down to the read, as
	 *   LLVM's WebAssembly register stackifier sinks a definition to its use, unless something on the way writes a
	 *   local it reads (`sinkToRead`);
	 * - a write read only by the next instruction becomes a `local.tee`;
	 * - a write never read becomes a `drop`, so a computation that can trap still runs, and a constant or a read
	 *   followed by a `drop` goes away.
	 *
	 * The locals left then share slots where their values are never live at once (`WasmLocalCoalescing`).
	 *
	 * On wasm32 a reference live across a safepoint is also read by its root snapshot, so it is never read once and
	 * stays in its local, where the collector finds it.
	 */
	public static function compactLocals(body:Array<WasmInstruction>, locals:Array<WasmLocal>, parameters:Int,
			functionType:Int->WasmFunctionType):{
				body:Array<WasmInstruction>,
				locals:Array<WasmLocal>
			} {
		var current = body;
		while (true) {
			var next = forward(current, functionType);
			if (next == null)
				break;
			current = next;
		}
		var used:Map<Int, Bool> = [],
			indices:Map<Int, Int> = [],
			retained:Array<WasmLocal> = [];
		for (instruction in current)
			switch instruction {
				case LocalGet(index), LocalSet(index), LocalTee(index):
					used.set(index, true);
				default:
			}
		for (index in 0...locals.length)
			if (used.exists(parameters + index)) {
				indices.set(parameters + index, parameters + retained.length);
				retained.push(locals[index]);
			}
		function translated(index:Int):Int {
			if (index < parameters)
				return index;
			var result = indices.get(index);
			if (result == null)
				throw new InternalError('Missing Wasm local $index during compaction');
			return result;
		}
		var compacted = [for (instruction in current)
			switch instruction {
				case LocalGet(index): LocalGet(translated(index));
				case LocalSet(index): LocalSet(translated(index));
				case LocalTee(index): LocalTee(translated(index));
				default: instruction;
			}];
		return WasmLocalCoalescing.run(compacted, retained, parameters);
	}

	/** One round of `compactLocals`' rewrites, or null when none applies. */
	static function forward(body:Array<WasmInstruction>,
			functionType:Int->WasmFunctionType):Null<Array<WasmInstruction>> {
		var readCounts:Map<Int, Int> = [], writes:Map<Int, Int> = [];
		for (instruction in body)
			switch instruction {
				case LocalGet(index):
					readCounts.set(index, (readCounts.get(index) ?? 0) + 1);
				case LocalSet(index), LocalTee(index):
					writes.set(index, (writes.get(index) ?? 0) + 1);
				default:
			}
		var result = body.copy(),
			removed = [for (_ in 0...body.length) false],
			changed = false,
			moved:Map<Int, Array<WasmInstruction>> = [];
		// A rewrite leaves the instructions up to here alone for the rest of this round, so no later one moves a value
		// across a range an earlier one counted on.
		var settled = -1;
		for (index in 0...body.length) {
			if (index <= settled)
				continue;
			switch body[index] {
				case LocalSet(local):
					var readCount = readCounts.get(local) ?? 0;
					if (readCount == 0) {
						result[index] = Drop;
						changed = true;
					} else if (readCount == 1 && writes.get(local) == 1) {
						var read = onlyRead(body, index, local, functionType);
						if (read >= 0) {
							removed[index] = removed[read] = true;
							settled = read;
							changed = true;
						} else {
							var sunk = sinkToRead(body, index, local, settled, functionType);
							if (sunk != null) {
								for (position in sunk.start...index + 1)
									removed[position] = true;
								moved.set(sunk.read, body.slice(sunk.start, index));
								settled = sunk.read;
								changed = true;
							}
						}
					} else if (index + 1 < body.length && reads(body[index + 1], local)) {
						result[index] = LocalTee(local);
						removed[index + 1] = true;
						settled = index + 1;
						changed = true;
					}
				case LocalTee(local) if (!readCounts.exists(local)):
					removed[index] = true;
					changed = true;
				default:
			}
		}
		var next:Array<WasmInstruction> = [];
		for (index in 0...result.length) {
			var tree = moved.get(index);
			if (tree != null) {
				for (instruction in tree)
					next.push(instruction);
				continue;
			}
			if (!removed[index]) {
				var instruction = result[index];
				if (instruction.match(Drop) && next.length > 0 && pureProducer(next[next.length - 1])) {
					next.pop();
					changed = true;
					continue;
				}
				next.push(instruction);
			}
		}
		return changed ? next : null;
	}

	/**
	 * The position of the read of `local` that follows its write at `write`, when everything between leaves the stack
	 * as it found it without reaching below it, or -1.
	 */
	static function onlyRead(body:Array<WasmInstruction>, write:Int, local:Int,
			functionType:Int->WasmFunctionType):Int {
		var height = 0, end = Std.int(Math.min(body.length, write + 1 + FORWARD_WINDOW));
		for (index in write + 1...end) {
			var instruction = body[index];
			if (reads(instruction, local))
				return height == 0 ? index : -1;
			var effect = stackEffect(instruction, functionType);
			if (effect < 0)
				return -1;
			height -= effect >> 8;
			if (height < 0)
				return -1;
			height += effect & 0xff;
		}
		return -1;
	}

	/**
	 * Where the value a write at `write` stores is computed, from `start`, and where its one read is, when that
	 * computation can move down to the read instead: it has no side effect and cannot trap, it starts after `settled`,
	 * and nothing on the way writes a local it reads. Null otherwise.
	 */
	static function sinkToRead(body:Array<WasmInstruction>, write:Int, local:Int, settled:Int,
			functionType:Int->WasmFunctionType):Null<{
				start:Int,
				read:Int
			}> {
		var needed = 1, start = write, inputs:Map<Int, Bool> = [];
		while (needed > 0) {
			start--;
			if (start <= settled || write - start > SINK_LIMIT)
				return null;
			var instruction = body[start];
			if (!movable(instruction))
				return null;
			switch instruction {
				case LocalGet(index):
					inputs.set(index, true);
				default:
			}
			var effect = stackEffect(instruction, functionType), pushes = effect & 0xff;
			if (pushes > needed)
				return null;
			needed += (effect >> 8) - pushes;
		}
		var end = Std.int(Math.min(body.length, write + 1 + FORWARD_WINDOW));
		for (index in write + 1...end) {
			var instruction = body[index];
			if (reads(instruction, local))
				return {start: start, read: index};
			if (stackEffect(instruction, functionType) < 0)
				return null;
			switch instruction {
				case LocalSet(written) | LocalTee(written) if (inputs.exists(written)):
					return null;
				default:
			}
		}
		return null;
	}

	/** An instruction that reads only locals and its operands, and cannot trap. */
	static function movable(instruction:WasmInstruction):Bool
		return switch instruction {
			case LocalGet(_) | I32Const(_) | I64Const(_) | F32Const(_) | F64Const(_) | RefNull(_) | I32Add | I32Sub
				| I32Mul | I32And | I32Xor | I32Or | I32Shl | I32ShrS | I32ShrU | I32Eqz | I32Eq | I32LtS | I32LeS
				| I32LtU | I32LeU | I64Add | I64Sub | I64Mul | I64And | I64Xor | I64Or | I64Shl | I64ShrS | I64ShrU
				| I64Eqz | I64Eq | I64LtS | I64LtU | I64LeS | I64LeU | F32Add | F32Sub | F32Mul | F32Div | F64Add
				| F64Sub | F64Mul | F64Div | F64Ceil | F64Floor | F64Sqrt | F64Abs | F64Min | F64Max | F32Eq | F32Lt
				| F32Le | F64Eq | F64Lt | F64Le | F64ConvertI32S | F64ConvertI64S | F64ConvertI32U | F64ConvertI64U
				| I64ExtendI32S | I64ExtendI32U | F64PromoteF32 | F32DemoteF64 | I32WrapI64 | I32ReinterpretF32
				| F32ReinterpretI32 | I64ReinterpretF64 | F64ReinterpretI64 | RefIsNull | RefEq:
				true;
			default: false;
		};

	/** A straight-line instruction's operands popped (high byte) and results pushed (low byte), or -1 when unknown. */
	static function stackEffect(instruction:WasmInstruction, functionType:Int->WasmFunctionType):Int {
		inline function effect(pops:Int, pushes:Int):Int
			return (pops << 8) | pushes;
		return switch instruction {
			case Nop: effect(0, 0);
			case LocalGet(_) | GlobalGet(_) | I32Const(_) | I64Const(_) | F32Const(_) | F64Const(_) | RefNull(_)
				| MemorySize | StructNewDefault(_):
				effect(0, 1);
			case LocalSet(_) | GlobalSet(_) | Drop: effect(1, 0);
			case LocalTee(_) | MemoryGrow | I32Load(_) | I32Load8S(_) | I32Load8U(_) | I32Load16S(_) | I32Load16U(_)
				| I64Load(_) | F32Load(_) | F64Load(_) | I32Eqz | I64Eqz | F64Ceil | F64Floor | F64Sqrt | F64Abs
				| F64ConvertI32S | F64ConvertI64S | F64ConvertI32U | F64ConvertI64U | I64ExtendI32S | I64ExtendI32U
				| F64PromoteF32 | F32DemoteF64 | I32WrapI64 | I32FromF64 | I64FromF64 | I32ReinterpretF32
				| F32ReinterpretI32 | I64ReinterpretF64 | F64ReinterpretI64 | RefIsNull | RefTest(_) | RefCast(_)
				| StructGet(_, _) | StructGetSigned(_, _) | StructGetUnsigned(_, _) | ArrayNewDefault(_) | ArrayLen:
				effect(1, 1);
			case I32Store(_) | I32Store8(_) | I32Store16(_) | I64Store(_) | F32Store(_) | F64Store(_)
				| StructSet(_, _):
				effect(2, 0);
			case I32Add | I32Sub | I32Mul | I32DivS | I32RemS | I32DivU | I32RemU | I32And | I32Xor | I32Or | I32Shl
				| I32ShrS | I32ShrU | I32Eq | I32LtS | I32LeS | I32LtU | I32LeU | I64Add | I64Sub | I64Mul | I64DivS
				| I64RemS | I64DivU | I64RemU | I64And | I64Xor | I64Or | I64Shl | I64ShrS | I64ShrU | I64Eq | I64LtS
				| I64LtU | I64LeS | I64LeU | F32Add | F32Sub | F32Mul | F32Div | F64Add | F64Sub | F64Mul | F64Div
				| F64Min | F64Max | F32Eq | F32Lt | F32Le | F64Eq | F64Lt | F64Le | RefEq | ArrayNew(_)
				| ArrayNewData(_, _) | ArrayGet(_) | ArrayGetSigned(_) | ArrayGetUnsigned(_):
				effect(2, 1);
			case MemoryCopy | MemoryFill | ArraySet(_): effect(3, 0);
			case Call(index):
				var type = functionType(index);
				type.parameters.length < 256 && type.results.length < 256 ? effect(type.parameters.length,
					type.results.length) : -1;
			default: -1;
		};
	}

	static function reads(instruction:WasmInstruction, local:Int):Bool
		return switch instruction {
			case LocalGet(index): index == local;
			default: false;
		};

	static function pureProducer(instruction:WasmInstruction):Bool
		return switch instruction {
			case I32Const(_) | I64Const(_) | F32Const(_) | F64Const(_) | RefNull(_) | LocalGet(_) | GlobalGet(_): true;
			default: false;
		};

	public static function optimize(input:Array<WasmInstruction>):Array<WasmInstruction> {
		var current = input.copy(), changed = true;
		while (changed) {
			changed = false;
			var next:Array<WasmInstruction> = [];
			var index = 0;
			while (index < current.length) {
				if (index + 1 < current.length) {
					var pair = rewritePair(current[index], current[index + 1]);
					if (pair != null)
						switch pair {
							case RemovePair:
								index += 2;
								changed = true;
								continue;
							case ReplacePair(instruction):
								next.push(instruction);
								index += 2;
								changed = true;
								continue;
						}
				}
				if (index + 2 < current.length) {
					var folded:Null<WasmInstruction> = fold(current[index], current[index + 1], current[index + 2]);
					if (folded != null) {
						next.push(folded);
						index += 3;
						changed = true;
						continue;
					}
				}
				next.push(current[index++]);
			}
			current = next;
		}
		return current;
	}

	static function rewritePair(left:WasmInstruction, right:WasmInstruction):Null<PairRewrite> {
		return switch left {
			case Nop: ReplacePair(right);
			case LocalGet(leftValue):
				switch right {
					case LocalSet(rightValue) if (leftValue == rightValue): RemovePair;
					default: null;
				}
			default: null;
		};
	}

	static function fold(left:WasmInstruction, right:WasmInstruction, operation:WasmInstruction):Null<WasmInstruction> {
		return switch operation {
			case I32Add: foldI32(left, right, I32Add);
			case I32Sub: foldI32(left, right, I32Sub);
			case I32Mul: foldI32(left, right, I32Mul);
			case I32And: foldI32(left, right, I32And);
			case I32Xor: foldI32(left, right, I32Xor);
			case I32Or: foldI32(left, right, I32Or);
			case I32Shl: foldI32(left, right, I32Shl);
			case I32ShrS: foldI32(left, right, I32ShrS);
			case I32ShrU: foldI32(left, right, I32ShrU);
			case I32Eq: foldI32(left, right, I32Eq);
			case I32LtS: foldI32(left, right, I32LtS);
			case I32LeS: foldI32(left, right, I32LeS);
			case F64Add: foldF64(left, right, F64Add);
			case F64Sub: foldF64(left, right, F64Sub);
			case F64Mul: foldF64(left, right, F64Mul);
			case F64Div: foldF64(left, right, F64Div);
			case F64Eq: foldF64(left, right, F64Eq);
			case F64Lt: foldF64(left, right, F64Lt);
			case F64Le: foldF64(left, right, F64Le);
			default: null;
		};
	}

	static function foldI32(left:WasmInstruction, right:WasmInstruction,
			operation:WasmInstruction):Null<WasmInstruction> {
		return switch left {
			case I32Const(a):
				switch right {
					case I32Const(b):
						switch operation {
							case I32Add: I32Const(a + b);
							case I32Sub: I32Const(a - b);
							case I32Mul: I32Const(a * b);
							case I32And: I32Const(a & b);
							case I32Xor: I32Const(a ^ b);
							case I32Or: I32Const(a | b);
							case I32Shl: I32Const(a << (b & 31));
							case I32ShrS: I32Const(a >> (b & 31));
							case I32ShrU: I32Const(a >>> (b & 31));
							case I32Eq: I32Const(a == b ? 1 : 0);
							case I32LtS: I32Const(a < b ? 1 : 0);
							case I32LeS: I32Const(a <= b ? 1 : 0);
							default: null;
						};
					default: null;
				}
			default: null;
		};
	}

	static function foldF64(left:WasmInstruction, right:WasmInstruction,
			operation:WasmInstruction):Null<WasmInstruction> {
		return switch left {
			case F64Const(a):
				switch right {
					case F64Const(b):
						switch operation {
							case F64Add: F64Const(a + b);
							case F64Sub: F64Const(a - b);
							case F64Mul: F64Const(a * b);
							case F64Div if (b != 0): F64Const(a / b);
							case F64Eq: I32Const(a == b ? 1 : 0);
							case F64Lt: I32Const(a < b ? 1 : 0);
							case F64Le: I32Const(a <= b ? 1 : 0);
							default: null;
						};
					default: null;
				}
			default: null;
		};
	}
}

private enum PairRewrite {
	RemovePair;
	ReplacePair(instruction:WasmInstruction);
}
