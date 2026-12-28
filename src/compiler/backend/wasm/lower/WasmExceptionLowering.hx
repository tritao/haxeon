package compiler.backend.wasm.lower;

import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmCatchClause;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.core.InternalError;

/**
 * Rewrites the legacy `try`/`catch` form, which lowering emits, to the standardized `try_table` encoding. A catch whose
 * body only branches on with the caught value becomes a catch clause naming that branch's target; any other catch body
 * runs after a `block` the clause targets.
 */
class WasmExceptionLowering {
	static inline final PARALLEL_MIN_FUNCTIONS = 32;

	public static function lower(module:WasmModule):Void {
		var tagType = module.exceptionTagType;
		if (tagType == null)
			return;
		var tagParameters = module.functionTypeAt(tagType).parameters;
		if (tagParameters.length != 1)
			throw new InternalError("Wasm try_table lowering currently requires one exception payload value");
		var payloadType = tagParameters[0];
		var count = module.functions.length;
		var threads = count >= PARALLEL_MIN_FUNCTIONS ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
		if (threads <= 1) {
			for (index in 0...count) {
				var functionIndex = module.imports.length + index,
					fn = module.functions[index];
				if (fn.encodedBody != null || !handles(fn.body))
					continue;
				module.setFunction(functionIndex,
					new WasmFunction(fn.name, fn.type, fn.locals, lowerSequence(fn.body, payloadType)));
			}
			return;
		}
		var functions = module.functions;
		var results:Array<Null<WasmFunction>> = [for (_ in 0...count) null];
		compiler.core.Parallel.forEachWith(count, threads, () -> 0, (index, _) -> {
			var fn = functions[index];
			if (fn.encodedBody != null || !handles(fn.body))
				return;
			results[index] = new WasmFunction(fn.name, fn.type, fn.locals, lowerSequence(fn.body, payloadType));
		}, 16);
		for (index in 0...count) {
			var updated = results[index];
			if (updated != null)
				module.setFunction(module.imports.length + index, updated);
		}
	}

	/** Whether `lowerSequence` has anything to do in `body`: most functions handle no exception. */
	static function handles(body:Array<WasmInstruction>):Bool {
		for (instruction in body)
			if (instruction.match(Try(_) | Catch(_)))
				return true;
		return false;
	}

	static function lowerSequence(instructions:Array<WasmInstruction>,
			payloadType:WasmValueType):Array<WasmInstruction> {
		var result:Array<WasmInstruction> = [], index = 0;
		while (index < instructions.length) {
			switch instructions[index] {
				case Try(tryResult):
					var catchIndex = -1, endIndex = -1, nestedControls = 0;
					for (candidate in index + 1...instructions.length) {
						switch instructions[candidate] {
							case Block(_) | Loop(_) | If(_) | Try(_) | TryTable(_, _):
								nestedControls++;
							case Catch(_) if (nestedControls == 0):
								if (catchIndex >= 0)
									throw new InternalError("Wasm exception lowering does not support multiple catch clauses in one try");
								catchIndex = candidate;
							case End:
								if (nestedControls == 0) {
									endIndex = candidate;
									break;
								}
								nestedControls--;
							default:
						}
						if (endIndex >= 0)
							break;
					}
					if (catchIndex < 0 || endIndex < 0)
						throw new InternalError("Wasm exception lowering found a try without a matching catch and end");
					var tag = switch instructions[catchIndex] {
						case Catch(value): value;
						default: throw new InternalError("Wasm exception lowering lost a catch tag");
					};
					// Inside the legacy catch, label 0 is the try itself; a clause's labels start outside the try_table.
					var forwardsTo = (endIndex == catchIndex + 2
						&& tryResult == null) ? switch instructions[catchIndex + 1] {
							case Br(depth) if (depth > 0): depth - 1;
							default: -1;
						} : -1;
					if (forwardsTo >= 0) {
						result.push(TryTable(null, [Tag(tag, forwardsTo)]));
						for (instruction in lowerSequence(instructions.slice(index + 1, catchIndex), payloadType))
							result.push(instruction);
						result.push(End);
						index = endIndex + 1;
						continue;
					}
					var protectedBody = lowerSequence(instructions.slice(index + 1, catchIndex),
						payloadType),
						catchBody = lowerSequence(instructions.slice(catchIndex + 1, endIndex), payloadType);
					shiftExternalBranches(protectedBody, 2);
					result.push(Block(null));
					result.push(Block(payloadType));
					result.push(TryTable(payloadType, [Tag(tag, 0)]));
					for (instruction in protectedBody)
						result.push(instruction);
					if (tryResult != null)
						result.push(Drop);
					result.push(Br(2));
					result.push(End);
					result.push(End);
					for (instruction in catchBody)
						result.push(instruction);
					result.push(End);
					index = endIndex + 1;
				case Catch(_):
					throw new InternalError("Wasm exception lowering found a catch without a matching try");
				case TryTable(resultType, catches):
					result.push(TryTable(resultType, catches.copy()));
					index++;
				case instruction:
					result.push(instruction);
					index++;
			}
		}
		return result;
	}

	static function shiftExternalBranches(instructions:Array<WasmInstruction>, amount:Int):Void {
		// The new handler and continuation blocks add two labels around the old try body.
		var nestedControls = 0;
		for (index in 0...instructions.length) {
			var threshold = nestedControls;
			instructions[index] = switch instructions[index] {
				case Br(depth) if (depth >= threshold): Br(depth + amount);
				case BrIf(depth) if (depth >= threshold): BrIf(depth + amount);
				case BrTable(targets, defaultDepth):
					BrTable([for (depth in targets) depth >= threshold ? depth + amount : depth],
						defaultDepth >= threshold ? defaultDepth + amount : defaultDepth);
				case TryTable(result, catches):
					TryTable(result, [for (clause in catches) switch clause {
						case Tag(tag, label) if (label >= threshold): Tag(tag, label + amount);
						case CatchAll(label) if (label >= threshold): CatchAll(label + amount);
						case other: other;
					}]);
				case instruction: instruction;
			};
			switch instructions[index] {
				case Block(_) | Loop(_) | If(_) | Try(_) | TryTable(_, _):
					nestedControls++;
				case End:
					nestedControls--;
				default:
			}
		}
	}
}
