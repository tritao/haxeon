package compiler.backend.c;

import compiler.backend.c.CTypes.HlcUsage;
import compiler.backend.hl.HlType;
import compiler.backend.hl.lower.HlArrayBounds;
import compiler.backend.hl.lower.HlLoweringDecisions.ValueArrayAccessSymbols;
import compiler.backend.hl.lower.HlScalarValueLocals;
import compiler.core.Symbol.SymbolMap;
import compiler.ir.Ir.IrType;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch.IrValueMarks;
import compiler.ir.IrValueId;
import compiler.ir.passes.arrays.IrBoundsCheckElimination;

/** Pre-lowering analyses for `CFunctionLower` that depend only on the IR body and type tables, not C emitter state. */
class CFunctionAnalysis {
	/** Visits every row in reachable blocks of `body` in block order. */
	public static inline function eachReachableRow(body:IrBody, reachable:Array<Bool>,
			visit:(block:Int, row:Int) -> Void):Void {
		for (block in 0...body.blockCount()) {
			if (!reachable[block])
				continue;
			var row = body.firstRow(block);
			while (row >= 0) {
				visit(block, row);
				row = body.nextRow(row);
			}
		}
	}

	/**
	 * Marks the blocks control reaches from the entry, through branches and traps: as for `HlLower`, the others are not written.
	 */
	public static function markReachable(body:IrBody, reachable:Array<Bool>):Void {
		reachable.truncate(0);
		for (_ in 0...body.blockCount())
			reachable.push(false);
		var pending = [0];
		while (true) {
			var block = pending.pop() ?? break;
			if (reachable[block])
				continue;
			reachable[block] = true;
			var terminator = body.terminatorRow(block), row = body.firstRow(block);
			while (row >= 0 && row != terminator) {
				if (body.opcode(row) == IrOpcode.BeginTry)
					pending.push(body.blockIndex(body.auxInt(row, 0)));
				row = body.nextRow(row);
			}
			if (terminator >= 0)
				for (index in 0...body.successorCount(terminator))
					pending.push(body.blockIndex(body.successor(terminator, index)));
		}
	}

	/** Counts how many operands of `body` read each value. */
	public static function countUses(body:IrBody, uses:Array<Int>):Void {
		uses.truncate(0);
		for (_ in 0...body.valueLimit())
			uses.push(0);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				for (operand in 0...body.operandCount(row))
					uses[body.operand(row, operand)]++;
				row = body.nextRow(row);
			}
		}
	}

	/**
	 * Scans reachable rows to record inline value-array views, `ConstNull` values, and `Phi` outputs, returning whether the
	 * body contains any `BeginTry`.
	 */
	public static function scanBodyFacts(body:IrBody, reachable:Array<Bool>,
			valueArrayAccesses:ValueArrayAccessSymbols, viewedArrays:Map<Int, Bool>, nullValues:Array<Bool>,
			phis:IrValueMarks):Bool {
		var hasTry = false;
		viewedArrays.clear();
		phis.clear();
		eachReachableRow(body, reachable, (_, row) -> {
			if (body.opcode(row) == IrOpcode.Call && valueArrayAccesses.isInline(body, row))
				viewedArrays.set(body.operand(row, 0), true);
			switch body.opcode(row) {
				case IrOpcode.ConstNull:
					nullValues[body.output(row)] = true;
				case IrOpcode.BeginTry:
					hasTry = true;
				case IrOpcode.Phi:
					phis.add(body.output(row));
				default:
			}
		});
		return hasTry;
	}

	/**
	 * Marks in `catchUsed` and `catchScalarLocals` the SSA values and scalar locals read in any block reachable from a `BeginTry`
	 * catch handler. Only those values can be observed after a `longjmp`, so locals outside catch-reachable blocks need not be
	 * `volatile`.
	 */
	public static function markCatchUsed(body:IrBody, reachable:Array<Bool>, catchUsed:IrValueMarks,
			catchScalarLocals:IrValueMarks, scalarLocals:HlScalarValueLocals,
			scalarSlot:(value:IrValueId, name:String) -> Int):Void {
		var catchReachable = [for (_ in 0...body.blockCount()) false];
		var pending:Array<Int> = [];
		eachReachableRow(body, reachable, (_, row) -> {
			if (body.opcode(row) == IrOpcode.BeginTry)
				pending.push(body.blockIndex(body.auxInt(row, 0)));
		});
		while (true) {
			var block = pending.pop() ?? break;
			if (!reachable[block] || catchReachable[block])
				continue;
			catchReachable[block] = true;
			var terminator = body.terminatorRow(block), row = body.firstRow(block);
			while (row >= 0 && row != terminator) {
				if (body.opcode(row) == IrOpcode.BeginTry)
					pending.push(body.blockIndex(body.auxInt(row, 0)));
				row = body.nextRow(row);
			}
			if (terminator >= 0)
				for (index in 0...body.successorCount(terminator))
					pending.push(body.blockIndex(body.successor(terminator, index)));
		}
		for (block in 0...body.blockCount()) {
			if (!catchReachable[block])
				continue;
			var row = body.firstRow(block);
			while (row >= 0) {
				for (operand in 0...body.operandCount(row)) {
					var value = body.operand(row, operand);
					catchUsed.add(value);
				}
				if (body.opcode(row) == IrOpcode.FieldGet) {
					var place = body.operand(row, 0);
					if (scalarLocals.get(place) != null)
						catchScalarLocals.add(scalarSlot(place, body.symbol(row).name));
				}
				row = body.nextRow(row);
			}
		}
	}

	/**
	 * Computes the interprocedural set of functions proven to return a fresh, non-escaping `varray` on every
	 * reachable return path.
	 *
	 * A function `F` qualifies iff:
	 * 1. `F.result` is `IrType.Array(_)`.
	 * 2. `F` has at least one `Return(v)` in a reachable block, and every reachable `Return(v)` returns a value
	 *    defined by `IrOpcode.NewArray` or by a direct call to another proven
	 *    fresh-array-returning function.
	 * 3. Every returned value `v` does not escape inside `F`: every use of `v` in a reachable block is strictly
	 *    `Return(v)`, operand 0 of `ArrayGet`/`ArraySet`/`ArraySize`, operand 0 of a non-escaping in-place array
	 *    call (`__array_push_*`, `__array_pop_*`, `__array_resize_*`, `__array_reverse_*`), or operand 0 of an
	 *    `NullCheck` row. In particular, `v` is never stored into a
	 *    field, another array element, a global, a closure, cast/boxed, merged through a `Phi`, or passed to any
	 *    other call.
	 *
	 * Iterates up to 4 passes to propagate through shallow helper wrappers without risking cycles.
	 */
	public static function computeFreshArrayReturns(functions:Array<IrFunction>,
			?bodies:Array<IrBody>):SymbolMap<Bool> {
		var result:SymbolMap<Bool> = new SymbolMap();
		var reachable:Array<Bool> = [];
		var candidateIndices:Array<Int> = [];
		for (index in 0...functions.length)
			if (functions[index].result.match(Array(_)))
				candidateIndices.push(index);
		if (candidateIndices.length == 0)
			return result;
		var candidateBodies:Array<IrBody> = [
			for (index in candidateIndices) bodies != null ? bodies[index] : functions[index].encodedBody()
		];
		for (_ in 0...4) {
			var changed = false;
			for (pos in 0...candidateIndices.length) {
				var fn = functions[candidateIndices[pos]];
				var id = fn.symbol.symbolId();
				if (result.exists(id))
					continue;
				if (returnsFreshArray(candidateBodies[pos], result, reachable)) {
					result.set(id, true);
					changed = true;
				}
			}
			if (!changed)
				break;
		}
		return result;
	}

	static function returnsFreshArray(body:IrBody, knownFresh:SymbolMap<Bool>, reachable:Array<Bool>):Bool {
		markReachable(body, reachable);
		var freshValues:Map<Int, Bool> = [];
		eachReachableRow(body, reachable, (_, row) -> {
			var op = body.opcode(row);
			if (op == IrOpcode.NewArray) {
				var outVal = body.output(row);
				if (outVal.exists())
					freshValues.set(outVal, true);
				return;
			}
			if (op != IrOpcode.Call)
				return;
			var sym = body.symbol(row);
			var outVal = body.output(row);
			if (!outVal.exists())
				return;
			if (knownFresh.exists(sym.symbolId()))
				freshValues.set(outVal, true);
		});
		var hasReturn = false;
		var allReturnsFresh = true;
		var escaped:Map<Int, Bool> = [];
		var returned:Array<Int> = [];
		eachReachableRow(body, reachable, (_, row) -> {
			var op = body.opcode(row);
			var count = body.operandCount(row);
			if (op == IrOpcode.Return) {
				hasReturn = true;
				if (count != 1) {
					allReturnsFresh = false;
					return;
				}
				var retVal = body.operand(row, 0);
				if (!freshValues.exists(retVal))
					allReturnsFresh = false;
				else
					returned.push(retVal);
				return;
			}
			for (i in 0...count) {
				var operand = body.operand(row, i);
				if (!freshValues.exists(operand))
					continue;
				if (i == 0 && isNonEscapingArrayUse(body, row))
					continue;
				escaped.set(operand, true);
			}
		});
		if (!hasReturn || !allReturnsFresh)
			return false;
		for (retVal in returned)
			if (escaped.exists(retVal))
				return false;
		return true;
	}

	static function isNonEscapingArrayUse(body:IrBody, row:Int):Bool {
		var op = body.opcode(row);
		if (op == IrOpcode.ArrayGet || op == IrOpcode.ArraySet || op == IrOpcode.ArraySize
			|| op == IrOpcode.NullCheck)
			return true;
		if (op == IrOpcode.Call) {
			var name = body.symbol(row).name;
			if (name.startsWith("__array_push_") || name.startsWith("__array_pop_")
				|| name.startsWith("__array_resize_") || name.startsWith("__array_reverse_"))
				return true;
		}
		return false;
	}

	/**
	 * Finds `varray` values whose `data` pointer and `size` cannot change after definition.
	 * Skips functions with `BeginTry` to avoid `volatile`/`setjmp` interactions.
	 *
	 * Uses `IrEffectQueries.keepsArrayLengths` (plus checked `ArraySet`, which throws on OOB and never resizes)
	 * so `CNativeCall`, `CallClosure`, `MethodCall`, `Iterator*`, `MemoryStore`, and unknown calls all invalidate
	 * `pureCallsOnly`. For non-escaping `freshAlloc` arrays, holding `ad<id> = hl_aptr(a, T)` across a GC cycle is
	 * sound on HashLink because the collector unconditionally enables `GC_INTERIOR_POINTERS` (`gc.c`, `gc_concurrent.c`)
	 * and pins stack-referenced blocks (`gc_move.c`); zero-capacity `varray->data` points to the static shared type word.
	 */
	public static function computeCachedArrays(body:IrBody, reachable:Array<Bool>, hasTry:Bool,
			arguments:Array<IrValueId>, types:CTypes, module:CModule, usage:HlcUsage, valueTypes:Array<Int>,
			arrayBounds:HlArrayBounds, currentBlock:Int,
			cachedArrays:Map<Int, {elemType:String, needData:Bool, needSize:Bool}>,
			?freshArrayReturns:SymbolMap<Bool>):Void {
		cachedArrays.clear();
		if (hasTry)
			return;
		var hasArrayOp = false;
		eachReachableRow(body, reachable, (_, row) -> {
			var op = body.opcode(row);
			if (op == IrOpcode.ArrayGet || op == IrOpcode.ArraySet || op == IrOpcode.ArraySize)
				hasArrayOp = true;
		});
		if (!hasArrayOp)
			return;
		var pureCallsOnly = true;
		var candidates:Map<Int, {elemType:String, needData:Bool, needSize:Bool, valid:Bool}> = [];
		var escaped:Map<Int, Bool> = [];
		var freshAlloc:Map<Int, Bool> = [];
		for (argument in arguments) {
			if (types.kind(valueType(module, body, valueTypes, argument)) == HlType.Array)
				candidates.set(argument, {elemType: "", needData: false, needSize: false, valid: true});
		}
		eachReachableRow(body, reachable, (_, row) -> {
			var op = body.opcode(row);
			if (pureCallsOnly && op != IrOpcode.ArraySet
				&& !compiler.ir.analysis.IrEffectQueries.keepsArrayLengths(body, row, false, false))
				pureCallsOnly = false;
			if (op == IrOpcode.NewArray) {
				var outVal = body.output(row);
				if (outVal.exists() && types.kind(valueType(module, body, valueTypes, outVal)) == HlType.Array) {
					freshAlloc.set(outVal, true);
					candidates.set(outVal, {elemType: "", needData: false, needSize: false, valid: true});
				}
			} else if (op == IrOpcode.Call) {
				var outVal = body.output(row);
				if (outVal.exists() && types.kind(valueType(module, body, valueTypes, outVal)) == HlType.Array) {
					var sym = body.symbol(row);
					if (freshArrayReturns != null && freshArrayReturns.exists(sym.symbolId())) {
						freshAlloc.set(outVal, true);
						candidates.set(outVal, {elemType: "", needData: false, needSize: false, valid: true});
					}
				}
			}
			var outVal = body.output(row);
			if (outVal.exists() && op != IrOpcode.Phi && op != IrOpcode.Catch
				&& types.kind(valueType(module, body, valueTypes, outVal)) == HlType.Array
				&& !candidates.exists(outVal))
				candidates.set(outVal, {elemType: "", needData: false, needSize: false, valid: true});
			// Track whether any array value escapes its role as operand 0 of ArrayGet/ArraySet/ArraySize.
			var count = body.operandCount(row);
			for (i in 0...count) {
				if (i == 0 && (op == IrOpcode.ArrayGet || op == IrOpcode.ArraySet || op == IrOpcode.ArraySize))
					continue;
				escaped.set(body.operand(row, i), true);
			}
		});
		eachReachableRow(body, reachable, (_, row) -> {
			var op = body.opcode(row);
			switch op {
				case IrOpcode.ArrayGet:
					var arr = body.operand(row, 0);
					var info = candidates.get(arr);
					if (info != null && info.valid) {
						var storage = integerStorageCType(body.valueType(arr));
						var t = storage != null ? storage : types.cType(valueType(module, body, valueTypes,
							body.output(row)), usage);
						if (info.elemType == "" || info.elemType == t) {
							info.elemType = t;
							info.needData = true;
							if (!IrBoundsCheckElimination.unchecked(body.aux(row))
								&& !inRange(arrayBounds, arr, body.operand(row, 1), currentBlock))
								info.needSize = true;
						} else
							info.valid = false;
					}
				case IrOpcode.ArraySet:
					var arr = body.operand(row, 0);
					var info = candidates.get(arr);
					if (info != null && info.valid) {
						var storage = integerStorageCType(body.valueType(arr));
						var t = storage != null ? storage : types.cType(valueType(module, body, valueTypes,
							body.operand(row, 2)), usage);
						if (info.elemType == "" || info.elemType == t) {
							info.elemType = t;
							info.needData = true;
							if (!IrBoundsCheckElimination.unchecked(body.aux(row))
								&& !inRange(arrayBounds, arr, body.operand(row, 1), currentBlock))
								info.needSize = true;
						} else
							info.valid = false;
					}
				case IrOpcode.ArraySize:
					var arr = body.operand(row, 0);
					var info = candidates.get(arr);
					if (info != null && info.valid)
						info.needSize = true;
				default:
			}
		});
		for (arr => info in candidates) {
			if (!info.valid || (!info.needData && !info.needSize))
				continue;
			// A layout-immutable array is either in a function with no resizing calls, or a fresh allocation that never escapes.
			if (!pureCallsOnly && !(freshAlloc.exists(arr) && !escaped.exists(arr)))
				continue;
			cachedArrays.set(arr, {elemType: info.elemType, needData: info.needData, needSize: info.needSize});
		}
	}

	/** Whether the prologue fetches the thread info for inline allocations: with two or more, or one inside a loop. */
	public static function hoistsThread(body:IrBody, reachable:Array<Bool>, graph:IrBodyGraph,
			inlineAllocation:Bool, scalarLocals:HlScalarValueLocals, types:CTypes, module:CModule,
			valueTypes:Array<Int>):Bool {
		var count = 0, block = -1;
		eachReachableRow(body, reachable, (at, row) -> {
			if (allocatesInline(body, row, inlineAllocation, scalarLocals, types, module, valueTypes)) {
				count++;
				block = at;
			}
		});
		return count > 1 || (count == 1 && graph.loopForest().loopOf(body.blockId(block)) >= 0);
	}

	/** Whether row `row` allocates inline (`inlineNew`). */
	public static inline function allocatesInline(body:IrBody, row:Int, inlineAllocation:Bool,
			scalarLocals:HlScalarValueLocals, types:CTypes, module:CModule, valueTypes:Array<Int>):Bool {
		var opcode = body.opcode(row);
		if (!inlineAllocation || (opcode != IrOpcode.NewObject && opcode != IrOpcode.ValueInit))
			return false;
		var output = body.output(row);
		return scalarLocals.get(output) == null
			&& types.kind(valueType(module, body, valueTypes, output)) == HlType.Obj;
	}

	/** The C type an array of a sized integer keeps its element as, or null for any other array. */
	public static function integerStorageCType(array:IrType):Null<String>
		return switch array {
			case Array(I8): "int8_t";
			case Array(U8): "uint8_t";
			case Array(I16): "int16_t";
			case Array(U16): "uint16_t";
			case Array(U32): "uint32_t";
			case Array(U64): "uint64_t";
			default: null;
		};

	/**
	 * Finds `std.bytes.Bytes` SSA values whose immutable header fields (`data`, `length`) are read by inline
	 * bytes operations (`__bytes_get`, `__bytes_try_set`, `__bytes_length`, `__bytes_get_data`, etc.).
	 *
	 * Because `Bytes` headers are never mutated after allocation (`native/runtime/bytes.c`), caching
	 * `bd<id> = b->data; bl<id> = b->length;` in local scalars at definition time is sound across arbitrary
	 * field stores, byte writes, calls, and GC cycles (HashLink unconditionally enables `GC_INTERIOR_POINTERS`
	 * and the owning `Bytes` pointer remains live). Initializing `bl<id> = 0` preserves exact null handling
	 * because `(unsigned)index < (unsigned)0` is always false.
	 */
	public static function computeCachedBytes(body:IrBody, reachable:Array<Bool>, hasTry:Bool,
			arguments:Array<IrValueId>, module:CModule, cachedBytes:Map<Int, Bool>):Void {
		cachedBytes.clear();
		if (hasTry || (!body.mayContain(IrOpcode.Call) && !body.mayContain(IrOpcode.CNativeCall)))
			return;
		var used:Map<Int, Bool> = [];
		eachReachableRow(body, reachable, (_, row) -> {
			var op = body.opcode(row);
			if (op != IrOpcode.Call && op != IrOpcode.CNativeCall)
				return;
			var sym = body.symbol(row);
			if (sym == null)
				return;
			var name = module.runtimeNativeName(sym.name);
			if (name == null)
				return;
			switch name {
				case "__bytes_get", "__bytes_try_set", "__bytes_length", "__bytes_get_data",
					"__bytes_get_i32", "__bytes_get_float", "__bytes_get_double",
					"__bytes_try_set_i32", "__bytes_try_set_float", "__bytes_try_set_double":
					if (body.operandCount(row) >= 1)
						used.set(body.resolve(body.operand(row, 0)), true);
				case "__bytes_try_blit":
					if (body.operandCount(row) >= 3) {
						used.set(body.resolve(body.operand(row, 0)), true);
						used.set(body.resolve(body.operand(row, 2)), true);
					}
				default:
			}
		});
		if (!used.iterator().hasNext())
			return;
		var eligible:Map<Int, Bool> = [];
		for (argument in arguments)
			if (used.exists(argument))
				eligible.set(argument, true);
		eachReachableRow(body, reachable, (_, row) -> {
			var outVal = body.output(row);
			var op = body.opcode(row);
			if (outVal.exists() && op != IrOpcode.Phi && op != IrOpcode.Catch && used.exists(outVal))
				eligible.set(outVal, true);
		});
		for (id => _ in eligible)
			cachedBytes.set(id, true);
	}

	static inline function valueType(module:CModule, body:IrBody, valueTypes:Array<Int>, value:IrValueId):Int {
		var known = valueTypes[value];
		if (known < 0) {
			known = module.typeIndexById(body.valueTypeId(value));
			valueTypes[value] = known;
		}
		return known;
	}

	static inline function inRange(arrayBounds:HlArrayBounds, array:IrValueId, index:IrValueId,
			currentBlock:Int):Bool
		return arrayBounds.isProven(array, index) || arrayBounds.provenByLoop(array, index, currentBlock);
}
