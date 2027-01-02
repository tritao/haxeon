package compiler.ir.passes;

import compiler.core.RuntimeNativeFlags;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrPosition;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrEffectQueries;
import compiler.ir.analysis.IrLoopForest;
import compiler.ir.analysis.IrLoopMemorySafety;
import compiler.ir.passes.arrays.IrBoundsCheckElimination;
import compiler.ir.passes.cleanup.IrLoadStoreForwarding;

/**
 * Sound intra-procedural loop scalar promotion (register promotion / store sinking).
 *
 * Promotes non-aliasing scalar object fields and closure-captured scalar cells (`$cell:...`) that are written inside a natural
 * loop into loop-carried SSA `Phi` values, removing the in-loop `FieldGet` and `FieldSet` instructions and writing the final
 * value back once on loop exits.
 *
 * Soundness invariants:
 * 1. Functions with exception handlers (`graph.hasTry`) are skipped completely.
 * 2. Loops without a strict single `Jump` preheader are skipped.
 * 3. Every instruction remaining inside the loop must be provably non-trapping and incapable of reading or writing arbitrary
 *    object fields: no calls other than non-throwing pure/bytes-held runtime intrinsics, no `MemoryStore`, no `Structure*`,
 *    no checked array accesses, no potentially-trapping divisions, no allocations, and every other field/array access in the loop
 *    must be on a provably non-null receiver. (`MemoryLoad` through `__bytes_held` is safe by the `BytesView` / `ArenaSlice`
 *    invariant, matching `IrProvenTraps.throughHeld`.)
 * 4. Alias safety: for a promoted `(obj, field)`, `obj` is loop-invariant, non-value `Obj(_)`, provably non-null at preheader,
 *    of a scalar type (`I32 | I64 | F64 | Bool`) requiring no store normalization, and NO `FieldGet` or `FieldSet` of `field`
 *    on any other object (`other != obj`) may appear in the loop.
 * 5. Exception and exit safety: blocks ending in `Throw` / `Unreachable` (such as bounds checks) lie outside the natural loop,
 *    so any branch to them is a loop exit edge and receives the write-back store before throwing.
 * 6. Zero-trip / data-race safety: no store is ever invented when a loop executes zero writes.
 *    - Fast path: when the loop has a single guard exit computable in the preheader, no SSA value defined in the loop escapes,
 *      the exit block has no phis, and every iteration is guaranteed to write `(obj, field)`, a preheader zero-trip guard jumps
 *      directly to the exit block and the store-back runs unconditionally on loop exit with zero extra instructions or registers
 *      inside the loop.
 *    - General path: a boolean `dirty` SSA value tracks whether any `FieldSet` ran, and each exit edge only writes back when
 *      `dirty` is true (unconditionally if `dirty` is statically true on that edge, skipped if statically false).
 */
class IrLoopScalarPromotion {
	static inline final FIELDS_PER_LOOP = 4;
	static inline final MAX_PROMOTIONS_PER_FUNCTION = 32;
	static inline final MAX_GUARD_PATH = 16;

	public static function mayHaveCandidates(body:IrBody):Bool
		return body.blockCount() > 1 && body.mayContain(IrOpcode.Jump) && body.mayContain(IrOpcode.FieldSet);

	/**
	 * Promotes eligible loop-written scalar fields in `body`. Returns the edited body if any store was sunk, or `null` when
	 * nothing changed. When non-null is returned, `graph` is released because CFG blocks may have been added.
	 */
	public static function run(body:IrBody, graph:IrBodyGraph, objects:Null<IrObjectTable>,
			editable:() -> IrBody):Null<IrBody> {
		if (!mayHaveCandidates(body))
			return null;
		if (!graph.holds(body))
			graph.reset(body);
		if (graph.hasTry)
			return null;
		var loops = graph.loopForest();
		if (loops.count() == 0)
			return null;

		var isReceiver = IrLoopMemorySafety.hasMethodReceiver(body, objects);

		var edited:Null<IrBody> = null;
		var promotions = 0;
		var changed = true;
		while (changed && promotions < MAX_PROMOTIONS_PER_FUNCTION) {
			changed = false;
			var current = edited ?? body;
			if (!graph.holds(current))
				graph.reset(current);
			loops = graph.loopForest();
			if (loops.count() == 0)
				break;

			// Innermost to outermost so a promoted inner loop can cascade into an enclosing outer loop.
			var loop = loops.count() - 1;
			while (loop >= 0) {
				var promoted = tryPromoteLoop(current, graph, loops, loop, objects, isReceiver, () -> {
					var target = edited;
					if (target == null) {
						target = editable();
						edited = target;
					}
					return target;
				});
				if (promoted > 0) {
					promotions += promoted;
					changed = true;
					graph.releaseBody();
					break;
				}
				loop--;
			}
		}
		if (edited != null)
			graph.releaseBody();
		return edited;
	}

	static function tryPromoteLoop(body:IrBody, graph:IrBodyGraph, loops:IrLoopForest, loop:Int,
			objects:Null<IrObjectTable>, isReceiver:Bool, getEditable:() -> IrBody):Int {
		var preheader = IrLoopMemorySafety.preheaderOf(body, graph, loops, loop);
		if (preheader < 0)
			return 0;

		var scratch = IrPassScratch.worker(), loopBlocks = scratch.blockList;
		loopBlocks.truncate(0);
		for (id in graph.order)
			if (loops.contains(loop, id))
				loopBlocks.push(id);
		if (loopBlocks.length == 0)
			return 0;

		// Collect exit edges and check loop safety across all in-loop blocks.
		var exits:Array<ExitEdge> = [];
		var fieldSets:Array<FieldSetInfo> = [];
		var fieldReads:Map<Int, Array<FieldReadInfo>> = [];
		var madeInLoop = scratch.marked;
		madeInLoop.clear();

		for (id in loopBlocks) {
			var blockIdx = graph.indexOf(id);
			var term = body.terminatorRow(blockIdx);
			if (term < 0)
				return 0;
			// Collect exit edges from this block.
			var termOp = body.opcode(term);
			if (termOp == IrOpcode.Jump) {
				var to = body.successor(term, 0);
				if (!loops.contains(loop, to))
					exits.push({from: id, to: to, arm: -1});
			} else if (termOp == IrOpcode.Branch) {
				var yes = body.successor(term, 0), no = body.successor(term, 1);
				var yesOut = !loops.contains(loop, yes), noOut = !loops.contains(loop, no);
				if (yesOut && noOut && yes == no)
					return 0;
				if (yesOut)
					exits.push({from: id, to: yes, arm: 0});
				if (noOut)
					exits.push({from: id, to: no, arm: 1});
			} else if (termOp == IrOpcode.Switch) {
				for (s in 0...body.successorCount(term))
					if (!loops.contains(loop, body.successor(term, s)))
						return 0;
			} else {
				return 0;
			}

			var row = body.firstRow(blockIdx);
			while (row >= 0) {
				var out:Int = body.output(row);
				if (out >= 0)
					madeInLoop.add(out);
				if (!isSafeLoopRow(body, graph, id, row, objects, isReceiver))
					return 0;
				var op = body.opcode(row);
				if (op == IrOpcode.FieldSet) {
					var obj = body.resolve(body.operand(row, 0)),
						val = body.resolve(body.operand(row, 1)),
						field = body.aux(row);
					fieldSets.push({
						block: id,
						row: row,
						object: obj,
						field: field,
						typeId: body.valueTypeId(val),
						position: body.position(row)
					});
				} else if (op == IrOpcode.FieldGet) {
					var obj = body.resolve(body.operand(row, 0)), field = body.aux(row), outVal = body.output(row);
					var list = fieldReads.get(field);
					if (list == null) {
						list = [];
						fieldReads.set(field, list);
					}
					list.push({object: obj, typeId: outVal.exists() ? body.valueTypeId(outVal) : -1});
				}
				row = body.nextRow(row);
			}
		}

		if (exits.length == 0 || fieldSets.length == 0)
			return 0;

		// Build unique alias-free candidates.
		var candidates:Array<PromotionCandidate> = [];
		for (fs in fieldSets) {
			if (candidates.length >= FIELDS_PER_LOOP)
				break;
			var already = false;
			for (c in candidates)
				if (c.object == fs.object && c.field == fs.field)
					already = true;
			if (already)
				continue;
			if (madeInLoop.has((fs.object:Int)))
				continue;
			var objDef = body.definingRow(fs.object);
			if (objDef >= 0) {
				var objBlock = blockOfRow(body, objDef);
				if (objBlock < 0 || !graph.dominates(objBlock, preheader))
					continue;
			}
			if (!body.valueType(fs.object).match(Obj(_)) || IrLoopMemorySafety.isValueObject(body, fs.object, objects))
				continue;
			if (!IrLoopMemorySafety.carriedType(body.valueType(body.resolve(body.operand(fs.row, 1)))))
				continue;
			if (IrLoadStoreForwarding.storeNeedsNormalization(body, fs.object, IrSymbol.at(fs.field).name,
				body.resolve(body.operand(fs.row, 1)), objects))
				continue;
			if (!IrLoopMemorySafety.isProvenNonNullAt(body, graph, fs.object, preheader, isReceiver))
				continue;
			if (!isExclusiveField(fieldSets, fieldReads, fs))
				continue;
			candidates.push({
				object: fs.object,
				field: fs.field,
				typeId: fs.typeId,
				position: fs.position
			});
		}

		if (candidates.length == 0)
			return 0;

		// Fast path: peel a computable 0-trip header guard when there is a single exit, no escaping SSA values,
		// and all candidates are unconditionally written on every loop iteration.
		var fastGuard = findFastGuard(body, graph, loops, loop, preheader, exits, madeInLoop);
		if (fastGuard != null) {
			var fastCandidates = [for (c in candidates)
				if (mustWriteEveryIteration(body, graph, loops, loop, fastGuard.bodyEntry, c)) c];
			if (fastCandidates.length > 0) {
				var target = getEditable();
				promoteFastPath(target, graph, loops, loop, preheader, loopBlocks, fastGuard, fastCandidates, objects);
				return fastCandidates.length;
			}
		}

		// General path: promote the first eligible candidate with exact `dirty` tracking on all exits.
		var target = getEditable();
		promoteGeneral(target, graph, loops, loop, preheader, loopBlocks, exits, candidates[0], objects);
		return 1;
	}

	/**
	 * Whether every `FieldSet` and `FieldGet` of `fs.field` inside the loop targets `fs.object` with matching type.
	 * Rejects any read or write of `fs.field` on another object so sunken stores cannot leave stale values for aliases.
	 */
	static function isExclusiveField(fieldSets:Array<FieldSetInfo>,
			fieldReads:Map<Int, Array<FieldReadInfo>>, fs:FieldSetInfo):Bool {
		for (other in fieldSets)
			if (other.field == fs.field && (other.object != fs.object || other.typeId != fs.typeId))
				return false;
		var reads = fieldReads.get(fs.field);
		if (reads != null)
			for (read in reads)
				if (read.object != fs.object || read.typeId != fs.typeId)
					return false;
		return true;
	}

	/** Whether `row` in loop block `blockId` cannot trap/throw and cannot observe or mutate arbitrary object fields. */
	static function isSafeLoopRow(body:IrBody, graph:IrBodyGraph, blockId:Int, row:Int,
			objects:Null<IrObjectTable>, isReceiver:Bool):Bool {
		var op = body.opcode(row);
		return switch op {
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
				IrOpcode.ConstString, IrOpcode.ConstBool, IrOpcode.ConstNull, IrOpcode.TypeValue,
				IrOpcode.TypeDescriptor, IrOpcode.StaticDataAddress, IrOpcode.StaticClosure, IrOpcode.PointerOffset,
				IrOpcode.IntToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat,
				IrOpcode.UnsignedToFloat, IrOpcode.FloatToFloat, IrOpcode.Upcast, IrOpcode.ExactTypeTest,
				IrOpcode.Select, IrOpcode.FloatUnary, IrOpcode.RefEqual, IrOpcode.BitCast, IrOpcode.StringLength,
				IrOpcode.StringByteAt,
				IrOpcode.GlobalGet, IrOpcode.GlobalSet, IrOpcode.Jump, IrOpcode.Branch, IrOpcode.Switch:
				true;
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.BitAnd, IrOpcode.BitXor, IrOpcode.BitOr,
				IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less,
				IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual:
				IrEffectQueries.isScalar(body.valueType(body.operand(row, 0)))
					&& IrEffectQueries.isScalar(body.valueType(body.operand(row, 1)));
			case IrOpcode.Div, IrOpcode.Mod, IrOpcode.UnsignedDiv, IrOpcode.UnsignedMod:
				isSafeNonTrappingDivMod(body, row, op);
			case IrOpcode.Equal:
				IrEffectQueries.isPureEqual(body, row);
			case IrOpcode.MemoryLoad:
				throughHeld(body, body.operand(row, 0));
			case IrOpcode.ArraySize:
				var arr = body.resolve(body.operand(row, 0));
				plainArray(body.valueType(arr))
					&& IrLoopMemorySafety.isProvenNonNullAt(body, graph, arr, blockId, isReceiver);
			case IrOpcode.ArrayGet:
				var arr = body.resolve(body.operand(row, 0));
				IrBoundsCheckElimination.unchecked(body.aux(row))
					&& plainArray(body.valueType(arr))
					&& IrLoopMemorySafety.isProvenNonNullAt(body, graph, arr, blockId, isReceiver);
			case IrOpcode.ArraySet:
				var arr = body.resolve(body.operand(row, 0));
				IrBoundsCheckElimination.unchecked(body.aux(row))
					&& plainArray(body.valueType(arr))
					&& !IrLoopMemorySafety.isValueObject(body, body.operand(row, 2), objects)
					&& IrLoopMemorySafety.isProvenNonNullAt(body, graph, arr, blockId, isReceiver);
			case IrOpcode.FieldGet:
				var obj = body.resolve(body.operand(row, 0)), out = body.output(row);
				body.valueType(obj).match(Obj(_))
					&& !IrLoopMemorySafety.isValueObject(body, obj, objects)
					&& (!out.exists() || !IrLoopMemorySafety.isValueObject(body, out, objects))
					&& IrLoopMemorySafety.isProvenNonNullAt(body, graph, obj, blockId, isReceiver);
			case IrOpcode.FieldSet:
				var obj = body.resolve(body.operand(row, 0)), val = body.resolve(body.operand(row, 1));
				body.valueType(obj).match(Obj(_))
					&& !IrLoopMemorySafety.isValueObject(body, obj, objects)
					&& !IrLoopMemorySafety.isValueObject(body, val, objects)
					&& IrLoopMemorySafety.isProvenNonNullAt(body, graph, obj, blockId, isReceiver);
			case IrOpcode.Call:
				var sym = body.symbol(row);
				IrEffectQueries.isBytesHeld(body, row)
					|| IrEffectQueries.isPureScalarMathSymbol(body, row, sym)
					|| sym.hasFlag(IrSymbol.FLAG_STRING_EQUAL)
					|| isSafeBytesAccessCall(body, graph, blockId, row, sym, isReceiver);
			default:
				false;
		};
	}

	/**
	 * Whether `Call` at `row` is a non-allocating, field-preserving `Bytes` runtime operation (`__bytes_get*`,
	 * `__bytes_try_set*`, `__bytes_try_blit`, `__bytes_length`, `__bytes_compare`) that cannot read or write any
	 * Haxe object field.
	 */
	static function isSafeBytesAccessCall(body:IrBody, graph:IrBodyGraph, blockId:Int, row:Int, sym:IrSymbol,
			isReceiver:Bool):Bool {
		if (!sym.hasNativeFlag(RuntimeNativeFlags.BYTES_ACCESS) || !sym.hasNativeFlag(RuntimeNativeFlags.NO_GC_OP))
			return false;
		// When the enclosing function has no `try` handler (checked in `run`), a null `Bytes` trap would propagate to
		// the caller, so require every `Bytes` operand to be provably non-null unless we know no field write escapes.
		for (i in 0...body.operandCount(row)) {
			var operand = body.resolve(body.operand(row, i));
			if (body.valueType(operand).match(ManagedBytes | Nullable(ManagedBytes))
				&& !IrLoopMemorySafety.isProvenNonNullAt(body, graph, operand, blockId, isReceiver))
				return false;
		}
		return true;
	}

	static function throughHeld(body:IrBody, pointer:IrValueId):Bool {
		var row = body.definingRow(pointer);
		for (_ in 0...8) {
			if (row < 0 || body.opcode(row) != IrOpcode.PointerOffset)
				break;
			row = body.definingRow(body.operand(row, 0));
		}
		return row >= 0 && IrEffectQueries.isBytesHeld(body, row);
	}

	static inline function plainArray(type:IrType):Bool
		return switch type {
			case Array(_), Nullable(Array(_)): true;
			default: false;
		};

	static function isSafeNonTrappingDivMod(body:IrBody, row:Int, op:IrOpcode):Bool {
		if (body.operandCount(row) != 2)
			return false;
		var leftType = body.valueType(body.operand(row, 0));
		var rightType = body.valueType(body.operand(row, 1));
		switch [leftType, rightType] {
			case [F64 | F32, F64 | F32]:
				return true;
			case [I32, I32] | [I64, I64]:
				var divDef = body.definingRow(body.operand(row, 1));
				if (divDef < 0)
					return false;
				var divOp = body.opcode(divDef);
				var unsigned = op == IrOpcode.UnsignedDiv || op == IrOpcode.UnsignedMod;
				if (divOp == IrOpcode.ConstInt) {
					var v = body.aux(divDef);
					return v != 0 && (unsigned || v != -1);
				}
				if (divOp == IrOpcode.ConstInt64) {
					var hi = body.auxInt(divDef, 0), lo = body.auxInt(divDef, 1);
					var isZero = hi == 0 && lo == 0, isNegOne = hi == -1 && lo == -1;
					return !isZero && (unsigned || !isNegOne);
				}
				return false;
			default:
				return false;
		}
	}

	/**
	 * Checks whether the loop's single exit is a header guard whose first-iteration condition can be evaluated in `preheader`
	 * so a 0-trip loop bypasses the loop completely without inventing a load or store.
	 */
	static function findFastGuard(body:IrBody, graph:IrBodyGraph, loops:IrLoopForest, loop:Int, preheader:Int,
			exits:Array<ExitEdge>, madeInLoop:compiler.ir.IrPassScratch.IrValueMarks):Null<FastGuard> {
		if (exits.length != 1)
			return null;
		var exit = exits[0];
		if (exit.arm < 0)
			return null;
		// Require the exit block to have no Phis so adding a direct 0-trip edge from `preheader` needs no exit Phis.
		var exitIdx = graph.indexOf(exit.to);
		var firstExitRow = body.firstRow(exitIdx);
		if (firstExitRow >= 0 && body.opcode(firstExitRow) == IrOpcode.Phi)
			return null;

		// Require no SSA value defined inside the loop to be used outside the loop.
		for (block in 0...body.blockCount()) {
			var id = body.blockId(block);
			if (loops.contains(loop, id))
				continue;
			var row = body.firstRow(block);
			while (row >= 0) {
				for (i in 0...body.operandCount(row))
					if (madeInLoop.has((body.resolve(body.operand(row, i)):Int)))
						return null;
				row = body.nextRow(row);
			}
		}

		// Walk straight-line pure blocks from `header` to `exit.from`.
		var header = loops.header(loop);
		var block = header;
		for (_ in 0...MAX_GUARD_PATH) {
			var idx = graph.indexOf(block);
			var term = body.terminatorRow(idx);
			var row = body.firstRow(idx);
			while (row >= 0 && row != term) {
				var op = body.opcode(row);
				if (op == IrOpcode.FieldSet || op == IrOpcode.ArraySet || op == IrOpcode.GlobalSet)
					return null;
				row = body.nextRow(row);
			}
			if (block == exit.from) {
				if (term < 0 || body.opcode(term) != IrOpcode.Branch)
					return null;
				var cond = body.operand(term, 0);
				if (!computableInPreheader(body, graph, loops, loop, header, cond, 0))
					return null;
				var enterArm = 1 - exit.arm;
				var bodyEntry = body.successor(term, enterArm);
				if (!loops.contains(loop, bodyEntry))
					return null;
				return {
					guardBlock: block,
					exitBlock: exit.to,
					exitArm: exit.arm,
					enterArm: enterArm,
					bodyEntry: bodyEntry,
					cond: cond,
					position: body.position(term)
				};
			}
			if (term < 0 || body.opcode(term) != IrOpcode.Jump)
				return null;
			var next = body.successor(term, 0);
			if (!loops.contains(loop, next) || next == header)
				return null;
			block = next;
		}
		return null;
	}

	/** Whether every path from `bodyEntry` back to `header` executes a `FieldSet` of `candidate`. */
	static function mustWriteEveryIteration(body:IrBody, graph:IrBodyGraph, loops:IrLoopForest, loop:Int,
			bodyEntry:Int, candidate:PromotionCandidate):Bool {
		var header = loops.header(loop);
		var visited:Map<Int, Bool> = [];
		var queue:Array<Int> = [bodyEntry];
		visited.set(bodyEntry, true);
		var head = 0;
		while (head < queue.length) {
			var id = queue[head++];
			var idx = graph.indexOf(id);
			var writesHere = false;
			var row = body.firstRow(idx);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.FieldSet && body.aux(row) == candidate.field
					&& body.resolve(body.operand(row, 0)) == candidate.object) {
					writesHere = true;
					break;
				}
				row = body.nextRow(row);
			}
			if (writesHere)
				continue;
			var term = body.terminatorRow(idx);
			if (term < 0)
				return false;
			for (s in 0...body.successorCount(term)) {
				var succ = body.successor(term, s);
				if (succ == header || !loops.contains(loop, succ))
					return false;
				if (!visited.exists(succ)) {
					visited.set(succ, true);
					queue.push(succ);
				}
			}
		}
		return true;
	}

	static function computableInPreheader(body:IrBody, graph:IrBodyGraph, loops:IrLoopForest, loop:Int, header:Int,
			value:IrValueId, depth:Int):Bool {
		var row = body.definingRow(value);
		if (row < 0)
			return true;
		var home = blockOfRow(body, row);
		if (home >= 0 && !loops.contains(loop, home))
			return true;
		return switch body.opcode(row) {
			case IrOpcode.ConstInt: true;
			case IrOpcode.Phi: home == header;
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.UnsignedLess,
				IrOpcode.UnsignedLessEqual:
				depth < 4 && isInt32(body, body.operand(row, 0)) && isInt32(body, body.operand(row, 1))
					&& computableInPreheader(body, graph, loops, loop, header, body.operand(row, 0), depth + 1)
					&& computableInPreheader(body, graph, loops, loop, header, body.operand(row, 1), depth + 1);
			default: false;
		};
	}

	static function emitComputedInPreheader(body:IrBody, graph:IrBodyGraph, blockIdx:Int, header:Int, preheader:Int,
			value:IrValueId):IrValueId {
		var row = body.definingRow(value);
		if (row < 0)
			return value;
		var home = blockOfRow(body, row);
		if (home >= 0 && graph.dominates(home, preheader))
			return value;
		var op = body.opcode(row), where = body.position(row);
		if (op == IrOpcode.Phi) {
			for (i in 0...body.operandCount(row))
				if (body.auxInt(row, i) == preheader)
					return body.operand(row, i);
			throw new compiler.core.InternalError("Loop header phi missing preheader input");
		}
		if (op == IrOpcode.ConstInt) {
			var out = body.newValue("", body.valueTypeId(value));
			body.beginRow();
			body.linkBefore(blockIdx, -1, body.endRow(op, out, body.aux(row), where));
			return out;
		}
		var a = emitComputedInPreheader(body, graph, blockIdx, header, preheader, body.operand(row, 0));
		var b = emitComputedInPreheader(body, graph, blockIdx, header, preheader, body.operand(row, 1));
		var out = body.newValue("", body.valueTypeId(value));
		body.beginRow();
		body.pushOperand(a);
		body.pushOperand(b);
		body.linkBefore(blockIdx, -1, body.endRow(op, out, body.aux(row), where));
		return out;
	}

	static inline function isInt32(body:IrBody, value:IrValueId):Bool
		return switch body.valueType(value) {
			case I32: true;
			default: false;
		};

	/**
	 * Checks whether `candidate` was already loaded into an SSA value that dominates `preheader` with no intervening write to
	 * `candidate.field` along any short path into `preheader` (e.g. a load emitted by `IrLoopFieldCarry` before `IrProvenTraps`).
	 */
	static function findExistingPreheaderLoad(body:IrBody, graph:IrBodyGraph, preheader:Int,
			candidate:PromotionCandidate, objects:Null<IrObjectTable>):IrValueId {
		var found = IrValueId.of(-1);
		var foundBlock = -1;
		// Walk immediate dominators up to 3 levels looking for a FieldGet(obj, field).
		var id = preheader;
		for (_ in 0...4) {
			var idx = body.blockIndex(id);
			var row = body.terminatorRow(idx);
			if (row >= 0)
				row = prevRowOf(body, idx, row);
			while (row >= 0) {
				var op = body.opcode(row);
				if (op == IrOpcode.FieldGet && body.aux(row) == candidate.field
					&& body.resolve(body.operand(row, 0)) == candidate.object
					&& body.valueTypeId(body.output(row)) == candidate.typeId) {
					found = body.output(row);
					foundBlock = id;
					break;
				}
				if ((op == IrOpcode.FieldSet && body.aux(row) == candidate.field)
					|| IrLoadStoreForwarding.forgetsFields(body, row, objects))
					return IrValueId.of(-1);
				row = prevRowOf(body, idx, row);
			}
			if (found.exists())
				break;
			var parent = graph.immediateDominator(id);
			if (parent < 0 || parent == id)
				break;
			id = parent;
		}
		if (!found.exists())
			return IrValueId.of(-1);
		if (foundBlock == preheader)
			return found;
		// Verify no block reachable backward from `preheader` up to `foundBlock` writes `candidate.field`.
		var seen:Map<Int, Bool> = [foundBlock => true, preheader => true];
		var queue:Array<Int> = [preheader];
		var head = 0;
		while (head < queue.length) {
			if (queue.length > 8)
				return IrValueId.of(-1);
			var cur = queue[head++];
			for (p in 0...graph.predecessorCount(cur)) {
				var pred = graph.predecessor(cur, p);
				if (!graph.isReachable(pred) || seen.exists(pred))
					continue;
				if (!graph.dominates(foundBlock, pred))
					return IrValueId.of(-1);
				var predIdx = body.blockIndex(pred);
				var row = body.firstRow(predIdx);
				while (row >= 0) {
					var op = body.opcode(row);
					if ((op == IrOpcode.FieldSet && body.aux(row) == candidate.field)
						|| IrLoadStoreForwarding.forgetsFields(body, row, objects))
						return IrValueId.of(-1);
					row = body.nextRow(row);
				}
				seen.set(pred, true);
				queue.push(pred);
			}
		}
		return found;
	}

	static function prevRowOf(body:IrBody, blockIdx:Int, target:Int):Int {
		var prev = -1;
		var row = body.firstRow(blockIdx);
		while (row >= 0 && row != target) {
			prev = row;
			row = body.nextRow(row);
		}
		return prev;
	}

	/**
	 * Fast-path promotion: inserts a 0-trip guard in `preheader`, loads candidates in `enter` (or reuses an existing dominating
	 * load), carries them as loop SSA `Phi`s with zero in-loop stores, and writes them back once in `storeExit`.
	 */
	static function promoteFastPath(body:IrBody, graph:IrBodyGraph, loops:IrLoopForest, loop:Int, preheader:Int,
			loopBlocks:Array<Int>, fastGuard:FastGuard, candidates:Array<PromotionCandidate>,
			objects:Null<IrObjectTable>):Void {
		var header = loops.header(loop);
		var nextId = nextBlockId(body);
		var enterId = nextId++;
		var storeExitId = nextId++;

		// Look up any existing dominating preheader loads before mutating CFG blocks.
		var existingStarts:Array<IrValueId> = [for (c in candidates)
			findExistingPreheaderLoad(body, graph, preheader, c, objects)];

		// 1. Replace `preheader`'s Jump(header) with the 0-trip Branch(cond_0, enterId, exitBlock).
		var preIdx = body.blockIndex(preheader);
		var oldJump = body.terminatorRow(preIdx);
		var jumpPos = body.position(oldJump);
		body.removeRow(preIdx, oldJump);
		var cond0 = emitComputedInPreheader(body, graph, preIdx, header, preheader, fastGuard.cond);
		var yesTarget = fastGuard.enterArm == 0 ? enterId : fastGuard.exitBlock;
		var noTarget = fastGuard.enterArm == 0 ? fastGuard.exitBlock : enterId;
		emitBranch(body, preIdx, cond0, yesTarget, noTarget, fastGuard.position);

		// 2. Create `enter` block right after `preheader` and redirect `header`'s preheader Phi inputs to `enterId`.
		body.addBlock(preIdx + 1, enterId);
		var enterIdx = body.blockIndex(enterId);
		var starts:Array<IrValueId> = [];
		for (k in 0...candidates.length) {
			var existing = existingStarts[k];
			if (existing.exists()) {
				starts.push(existing);
			} else {
				var loadRow = makeLoad(body, candidates[k]);
				body.linkBefore(enterIdx, -1, loadRow);
				starts.push(body.output(loadRow));
			}
		}
		emitJump(body, enterIdx, header, jumpPos);
		redirectPhisInBlock(body, header, preheader, enterId);

		// 3. Rewrite each candidate inside `loopBlocks`, removing FieldGet and FieldSet and computing final values.
		var exitValues:Array<IrValueId> = [];
		for (k in 0...candidates.length) {
			var leaving = rewriteLoopForCandidate(body, graph, loopBlocks, header, preheader, enterId, candidates[k],
				starts[k]);
			var finalVal = leaving.get(fastGuard.guardBlock) ?? starts[k];
			exitValues.push(body.resolve(finalVal));
		}

		// 4. Create `storeExit` between `guardBlock` and `exitBlock` and emit unconditional write-backs.
		var guardIdx = body.blockIndex(fastGuard.guardBlock);
		body.addBlock(guardIdx + 1, storeExitId);
		var storeExitIdx = body.blockIndex(storeExitId);
		for (k in 0...candidates.length)
			emitStore(body, storeExitIdx, candidates[k], body.resolve(exitValues[k]));
		emitJump(body, storeExitIdx, fastGuard.exitBlock, fastGuard.position);

		// Redirect `guardBlock`'s exit arm from `exitBlock` to `storeExitId`.
		guardIdx = body.blockIndex(fastGuard.guardBlock);
		var guardTerm = body.terminatorRow(guardIdx);
		body.setAuxInt(guardTerm, fastGuard.exitArm, storeExitId);

		body.sweepAliases();
	}

	/**
	 * General-path promotion: tracks `(value, dirty)` as SSA values through the loop, removes all in-loop `FieldGet`/`FieldSet`
	 * of `candidate`, and emits guarded (or unconditional when statically dirty) write-backs on every loop exit edge.
	 */
	static function promoteGeneral(body:IrBody, graph:IrBodyGraph, loops:IrLoopForest, loop:Int, preheader:Int,
			loopBlocks:Array<Int>, exits:Array<ExitEdge>, candidate:PromotionCandidate,
			objects:Null<IrObjectTable>):Void {
		var header = loops.header(loop);
		var preIdx = body.blockIndex(preheader);
		var preTerm = body.terminatorRow(preIdx);
		var boolTypeId = IrTypeIds.id(IrType.Bool);

		// Ensure initial value and `constFalse` exist in `preheader`.
		var start = findExistingPreheaderLoad(body, graph, preheader, candidate, objects);
		if (!start.exists()) {
			var loadRow = makeLoad(body, candidate);
			body.linkBefore(preIdx, preTerm, loadRow);
			start = body.output(loadRow);
		}
		var constFalse = body.newValue("", boolTypeId);
		body.beginRow();
		body.linkBefore(preIdx, preTerm, body.endRow(IrOpcode.ConstBool, constFalse, 0, candidate.position));

		// Pre-allocate value and dirty Phis for header and multi-predecessor loop blocks.
		var valPhis:Map<Int, IrValueId> = [];
		var dirtyPhis:Map<Int, IrValueId> = [];
		for (id in loopBlocks) {
			if (id == header || graph.predecessorCount(id) > 1) {
				valPhis.set(id, body.newValue("", candidate.typeId));
				dirtyPhis.set(id, body.newValue("", boolTypeId));
			}
		}

		var leavingVal:Map<Int, IrValueId> = [preheader => start];
		var leavingDirty:Map<Int, IrValueId> = [preheader => constFalse];
		var constTrue = IrValueId.of(-1);

		for (id in loopBlocks) {
			var idx = body.blockIndex(id);
			var curVal:IrValueId = valPhis.get(id) ?? leavingVal.get(graph.predecessor(id, 0)) ?? start;
			var curDirty:IrValueId = dirtyPhis.get(id) ?? leavingDirty.get(graph.predecessor(id, 0)) ?? constFalse;
			var row = body.firstRow(idx);
			while (row >= 0) {
				var next = body.nextRow(row);
				var op = body.opcode(row);
				if (op == IrOpcode.FieldGet && body.aux(row) == candidate.field
					&& body.resolve(body.operand(row, 0)) == candidate.object) {
					body.alias(body.output(row), curVal);
					body.removeRow(idx, row);
				} else if (op == IrOpcode.FieldSet && body.aux(row) == candidate.field
					&& body.resolve(body.operand(row, 0)) == candidate.object) {
					curVal = body.resolve(body.operand(row, 1));
					if (!constTrue.exists()) {
						constTrue = body.newValue("", boolTypeId);
						body.beginRow();
						body.linkBefore(preIdx, preTerm,
							body.endRow(IrOpcode.ConstBool, constTrue, 1, candidate.position));
					}
					curDirty = constTrue;
					body.removeRow(idx, row);
				}
				row = next;
			}
			leavingVal.set(id, curVal);
			leavingDirty.set(id, curDirty);
		}

		finishPhis(body, graph, loopBlocks, preheader, preheader, valPhis, leavingVal, start, candidate.typeId,
			candidate.position);
		finishPhis(body, graph, loopBlocks, preheader, preheader, dirtyPhis, leavingDirty, constFalse, boolTypeId,
			candidate.position);

		// Emit exit write-backs for each exit edge where `dirty` is not statically `constFalse`.
		var nextId = nextBlockId(body);
		for (exit in exits) {
			var dirtyVal = body.resolve(leavingDirty.get(exit.from) ?? constFalse);
			if (dirtyVal == constFalse)
				continue;
			var storeVal = body.resolve(leavingVal.get(exit.from) ?? start);
			var fromIdx = body.blockIndex(exit.from);
			var fromTerm = body.terminatorRow(fromIdx);
			var termPos = body.position(fromTerm);

			if (dirtyVal == constTrue) {
				var doStoreId = nextId++;
				body.addBlock(fromIdx + 1, doStoreId);
				var doStoreIdx = body.blockIndex(doStoreId);
				emitStore(body, doStoreIdx, candidate, storeVal);
				emitJump(body, doStoreIdx, exit.to, termPos);
				redirectExit(body, exit.from, exit.arm, exit.to, doStoreId);
				redirectPhisInBlock(body, exit.to, exit.from, doStoreId);
			} else {
				var checkId = nextId++;
				var doStoreId = nextId++;
				var joinId = nextId++;
				body.addBlock(fromIdx + 1, checkId);
				body.addBlock(fromIdx + 2, doStoreId);
				body.addBlock(fromIdx + 3, joinId);

				var checkIdx = body.blockIndex(checkId);
				emitBranch(body, checkIdx, dirtyVal, doStoreId, joinId, termPos);

				var doStoreIdx = body.blockIndex(doStoreId);
				emitStore(body, doStoreIdx, candidate, storeVal);
				emitJump(body, doStoreIdx, joinId, termPos);

				var joinIdx = body.blockIndex(joinId);
				emitJump(body, joinIdx, exit.to, termPos);

				redirectExit(body, exit.from, exit.arm, exit.to, checkId);
				redirectPhisInBlock(body, exit.to, exit.from, joinId);
			}
		}

		body.sweepAliases();
	}

	/**
	 * Replaces in-loop `FieldGet` and removes in-loop `FieldSet` for `candidate`, inserting SSA `Phi`s (reusing any
	 * identical existing `Phi`) and returning the map of SSA value leaving each loop block.
	 */
	static function rewriteLoopForCandidate(body:IrBody, graph:IrBodyGraph, loopBlocks:Array<Int>, header:Int,
			oldPreheader:Int, newPreheader:Int, candidate:PromotionCandidate, start:IrValueId):Map<Int, IrValueId> {
		var phis:Map<Int, IrValueId> = [];
		for (id in loopBlocks)
			if (id == header || graph.predecessorCount(id) > 1)
				phis.set(id, body.newValue("", candidate.typeId));
		var leaving:Map<Int, IrValueId> = [oldPreheader => start];
		for (id in loopBlocks) {
			var idx = body.blockIndex(id);
			var current:IrValueId = phis.get(id) ?? leaving.get(graph.predecessor(id, 0)) ?? start;
			var row = body.firstRow(idx);
			while (row >= 0) {
				var next = body.nextRow(row);
				var op = body.opcode(row);
				if (op == IrOpcode.FieldGet && body.aux(row) == candidate.field
					&& body.resolve(body.operand(row, 0)) == candidate.object) {
					body.alias(body.output(row), current);
					body.removeRow(idx, row);
				} else if (op == IrOpcode.FieldSet && body.aux(row) == candidate.field
					&& body.resolve(body.operand(row, 0)) == candidate.object) {
					current = body.resolve(body.operand(row, 1));
					body.removeRow(idx, row);
				}
				row = next;
			}
			leaving.set(id, current);
		}
		finishPhis(body, graph, loopBlocks, oldPreheader, newPreheader, phis, leaving, start, candidate.typeId,
			candidate.position);
		return leaving;
	}

	/** Simplifies trivial Phis, deduplicates against existing Phis in the same block, and inserts remaining Phis. */
	static function finishPhis(body:IrBody, graph:IrBodyGraph, loopBlocks:Array<Int>, oldPreheader:Int,
			newPreheader:Int, phis:Map<Int, IrValueId>, leaving:Map<Int, IrValueId>, start:IrValueId, typeId:Int,
			position:IrPosition):Void {
		var joins = [for (id in loopBlocks) if (phis.exists(id)) id];
		var inputs:Map<Int, Array<{block:Int, value:IrValueId}>> = [];
		for (id in joins) {
			var list:Array<{block:Int, value:IrValueId}> = [];
			for (i in 0...graph.predecessorCount(id)) {
				var pred = graph.predecessor(id, i);
				if (graph.isReachable(pred))
					list.push({
						block: pred == oldPreheader ? newPreheader : pred,
						value: leaving.get(pred) ?? start
					});
			}
			inputs.set(id, list);
		}
		var changed = true;
		while (changed) {
			changed = false;
			for (id in joins) {
				var out = phis.get(id);
				if (out == null || body.resolve(out) != out)
					continue;
				var only:Null<IrValueId> = null, several = false;
				for (input in inputs.get(id) ?? []) {
					var val = body.resolve(input.value);
					if (val == out)
						continue;
					if (only != null && only != val)
						several = true;
					only = val;
				}
				if (!several && only != null) {
					body.alias(out, only);
					changed = true;
				}
			}
		}
		for (id in joins) {
			var out = phis.get(id), list = inputs.get(id);
			if (out == null || list == null || body.resolve(out) != out)
				continue;
			var idx = body.blockIndex(id);
			// Reuse an identical existing Phi in this block (e.g. one already created by IrLoopFieldCarry).
			var existing = findMatchingPhi(body, idx, typeId, list);
			if (existing.exists()) {
				body.alias(out, existing);
				continue;
			}
			body.beginRow();
			for (input in list)
				body.pushOperand(body.resolve(input.value));
			var aux = -1;
			for (input in list) {
				var at = body.pushInt(input.block);
				if (aux < 0)
					aux = at;
			}
			var last = -1, row = body.firstRow(idx);
			while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
				last = row;
				row = body.nextRow(row);
			}
			body.linkAfter(idx, last, body.endRow(IrOpcode.Phi, out, aux, position));
		}
	}

	static function findMatchingPhi(body:IrBody, blockIdx:Int, typeId:Int,
			list:Array<{block:Int, value:IrValueId}>):IrValueId {
		var row = body.firstRow(blockIdx);
		while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
			var out = body.output(row);
			if (out.exists() && body.valueTypeId(out) == typeId && body.operandCount(row) == list.length) {
				var allMatch = true;
				for (input in list) {
					var matched = false;
					for (j in 0...body.operandCount(row))
						if (body.auxInt(row, j) == input.block
							&& body.resolve(body.operand(row, j)) == body.resolve(input.value)) {
							matched = true;
							break;
						}
					if (!matched) {
						allMatch = false;
						break;
					}
				}
				if (allMatch)
					return out;
			}
			row = body.nextRow(row);
		}
		return IrValueId.of(-1);
	}

	static function makeLoad(body:IrBody, candidate:PromotionCandidate):Int {
		var out = body.newValue("", candidate.typeId);
		body.beginRow();
		body.pushOperand(candidate.object);
		return body.endRow(IrOpcode.FieldGet, out, candidate.field, candidate.position);
	}

	static function emitStore(body:IrBody, blockIdx:Int, candidate:PromotionCandidate, value:IrValueId):Void {
		body.beginRow();
		body.pushOperand(candidate.object);
		body.pushOperand(value);
		body.linkBefore(blockIdx, -1, body.endRow(IrOpcode.FieldSet, IrValueId.of(-1), candidate.field,
			candidate.position));
	}

	static function emitJump(body:IrBody, blockIdx:Int, targetId:Int, position:IrPosition):Void {
		body.beginRow();
		body.linkBefore(blockIdx, -1, body.endRow(IrOpcode.Jump, IrValueId.of(-1), targetId, position));
	}

	static function emitBranch(body:IrBody, blockIdx:Int, cond:IrValueId, yesId:Int, noId:Int,
			position:IrPosition):Void {
		body.beginRow();
		body.pushOperand(cond);
		var arms = body.pushInt(yesId);
		body.pushInt(noId);
		body.linkBefore(blockIdx, -1, body.endRow(IrOpcode.Branch, IrValueId.of(-1), arms, position));
	}

	static function redirectExit(body:IrBody, fromId:Int, arm:Int, oldToId:Int, newToId:Int):Void {
		var fromIdx = body.blockIndex(fromId);
		var term = body.terminatorRow(fromIdx);
		if (arm < 0) {
			if (body.opcode(term) == IrOpcode.Jump && body.aux(term) == oldToId)
				body.setAux(term, newToId);
		} else {
			body.setAuxInt(term, arm, newToId);
		}
	}

	static function redirectPhisInBlock(body:IrBody, blockId:Int, oldPredId:Int, newPredId:Int):Void {
		var idx = body.blockIndex(blockId);
		var row = body.firstRow(idx);
		while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
			for (i in 0...body.operandCount(row))
				if (body.auxInt(row, i) == oldPredId) {
					body.redirectPhiInput(row, i, newPredId);
					break;
				}
			row = body.nextRow(row);
		}
	}

	static function nextBlockId(body:IrBody):Int {
		var id = 0;
		for (b in 0...body.blockCount())
			if (body.blockId(b) >= id)
				id = body.blockId(b) + 1;
		return id;
	}

	static function blockOfRow(body:IrBody, targetRow:Int):Int {
		for (b in 0...body.blockCount()) {
			var row = body.firstRow(b);
			while (row >= 0) {
				if (row == targetRow)
					return body.blockId(b);
				row = body.nextRow(row);
			}
		}
		return -1;
	}
}

private typedef PromotionCandidate = {
	final object:IrValueId;
	final field:Int;
	final typeId:Int;
	final position:IrPosition;
}

private typedef FieldSetInfo = {
	final block:Int;
	final row:Int;
	final object:IrValueId;
	final field:Int;
	final typeId:Int;
	final position:IrPosition;
}

private typedef FieldReadInfo = {
	final object:IrValueId;
	final typeId:Int;
}

private typedef ExitEdge = {
	final from:Int;
	final to:Int;
	final arm:Int;
}

private typedef FastGuard = {
	final guardBlock:Int;
	final exitBlock:Int;
	final exitArm:Int;
	final enterArm:Int;
	final bodyEntry:Int;
	final cond:IrValueId;
	final position:IrPosition;
}
