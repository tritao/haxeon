package compiler.ir.passes.cleanup;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrPosition;
import compiler.ir.IrValueId;

/**
 * Sparse Conditional Constant Propagation (Wegman–Zadeck) on an `IrBody`.
 *
 * Jointly propagates `I32`, `Bool`, `F64`, `Null`, and non-null lattice values across SSA uses and executable CFG
 * edges, folds constant operations and `Phi`s (ignoring inputs from unexecutable predecessor edges), turns constant
 * `Branch`/`Switch` terminators into `Jump`s, and removes newly unreachable blocks via `IrUnreachableBlocks`.
 *
 * Runs inside `IrPostInlineCleanup` right after `IrEscapeSroa` (which exposes constant field/enum/array values) and
 * before `IrBoundsCheckElimination`, `IrLicm`, and `IrGvn`. Purely intra-procedural and `@:parallel`-safe via
 * thread-local scratch (`IrSccp.worker()`).
 */
class IrSccp {
	static inline final TOP = 0;
	static inline final CONST_I32 = 1;
	static inline final CONST_BOOL = 2;
	static inline final CONST_NULL = 3;
	static inline final CONST_FLOAT = 4;
	static inline final NON_NULL = 5;
	static inline final CONST_STRING = 6;
	static inline final CONST_I64 = 7;
	static inline final BOTTOM = 8;

	static inline final INT32_MIN = -2147483648;

	@:processWide("per-thread scratch for parallel IrSccp")
	static final threadWorker = new std.thread.ThreadLocal<Null<IrSccp>>();

	public static function worker():IrSccp {
		var current = threadWorker.value;
		if (current == null) {
			current = new IrSccp();
			threadWorker.value = current;
		}
		return current;
	}

	/** Releases the calling thread's cached SCCP scratch buffers. */
	public static function releaseThreadScratch():Void
		threadWorker.value = null;

	/** Fast bitset pre-filter: true only when `fn` has at least one constant/non-null source and one foldable consumer. */
	public static inline function mayHaveCandidates(fn:IrFunction):Bool
		return (fn.mayContain(IrOpcode.ConstInt) || fn.mayContain(IrOpcode.ConstInt64)
			|| fn.mayContain(IrOpcode.ConstBool)
			|| fn.mayContain(IrOpcode.ConstNull) || fn.mayContain(IrOpcode.ConstFloat)
			|| fn.mayContain(IrOpcode.NewObject) || fn.mayContain(IrOpcode.MakeEnum)
			|| fn.mayContain(IrOpcode.ConstString))
			&& (fn.mayContain(IrOpcode.Branch) || fn.mayContain(IrOpcode.Switch) || fn.mayContain(IrOpcode.Phi)
			|| fn.mayContain(IrOpcode.Add) || fn.mayContain(IrOpcode.Sub) || fn.mayContain(IrOpcode.Mul)
			|| fn.mayContain(IrOpcode.Div) || fn.mayContain(IrOpcode.Mod) || fn.mayContain(IrOpcode.BitAnd)
			|| fn.mayContain(IrOpcode.BitOr) || fn.mayContain(IrOpcode.BitXor)
			|| fn.mayContain(IrOpcode.ShiftLeft) || fn.mayContain(IrOpcode.ShiftRight)
			|| fn.mayContain(IrOpcode.UnsignedShiftRight) || fn.mayContain(IrOpcode.Equal)
			|| fn.mayContain(IrOpcode.Less) || fn.mayContain(IrOpcode.LessEqual)
			|| fn.mayContain(IrOpcode.UnsignedLess) || fn.mayContain(IrOpcode.UnsignedLessEqual)
			|| fn.mayContain(IrOpcode.IntToFloat) || fn.mayContain(IrOpcode.FloatToInt)
			|| fn.mayContain(IrOpcode.IntToInt64) || fn.mayContain(IrOpcode.Int64ToInt)
			|| fn.mayContain(IrOpcode.FloatToFloat)
			|| fn.mayContain(IrOpcode.FloatUnary)
			|| fn.mayContain(IrOpcode.RefEqual)
			|| fn.mayContain(IrOpcode.BitCast)
			|| fn.mayContain(IrOpcode.Select)
			|| fn.mayContain(IrOpcode.Call));

	public static inline function mayHaveBodyCandidates(body:IrBody):Bool
		return (body.mayContain(IrOpcode.ConstInt) || body.mayContain(IrOpcode.ConstInt64)
			|| body.mayContain(IrOpcode.ConstBool)
			|| body.mayContain(IrOpcode.ConstNull) || body.mayContain(IrOpcode.ConstFloat)
			|| body.mayContain(IrOpcode.NewObject) || body.mayContain(IrOpcode.MakeEnum)
			|| body.mayContain(IrOpcode.ConstString))
			&& (body.mayContain(IrOpcode.Branch) || body.mayContain(IrOpcode.Switch) || body.mayContain(IrOpcode.Phi)
			|| body.mayContain(IrOpcode.Add) || body.mayContain(IrOpcode.Sub) || body.mayContain(IrOpcode.Mul)
			|| body.mayContain(IrOpcode.Div) || body.mayContain(IrOpcode.Mod) || body.mayContain(IrOpcode.BitAnd)
			|| body.mayContain(IrOpcode.BitOr) || body.mayContain(IrOpcode.BitXor)
			|| body.mayContain(IrOpcode.ShiftLeft) || body.mayContain(IrOpcode.ShiftRight)
			|| body.mayContain(IrOpcode.UnsignedShiftRight) || body.mayContain(IrOpcode.Equal)
			|| body.mayContain(IrOpcode.Less) || body.mayContain(IrOpcode.LessEqual)
			|| body.mayContain(IrOpcode.UnsignedLess) || body.mayContain(IrOpcode.UnsignedLessEqual)
			|| body.mayContain(IrOpcode.IntToFloat) || body.mayContain(IrOpcode.FloatToInt)
			|| body.mayContain(IrOpcode.IntToInt64) || body.mayContain(IrOpcode.Int64ToInt)
			|| body.mayContain(IrOpcode.FloatToFloat)
			|| body.mayContain(IrOpcode.FloatUnary)
			|| body.mayContain(IrOpcode.RefEqual)
			|| body.mayContain(IrOpcode.BitCast)
			|| body.mayContain(IrOpcode.Select)
			|| body.mayContain(IrOpcode.Call));

	// Per-value lattice state (indexed by value id).
	final state:Array<Int> = [];
	final valInt:Array<Int> = [];
	final valIntHi:Array<Int> = [];
	final valFloat:Array<Float> = [];

	// CSR SSA use lists: for each value v, uses are in [useStart[v] .. useStart[v + 1]).
	final useCount:Array<Int> = [];
	final useStart:Array<Int> = [];
	final useCursor:Array<Int> = [];
	final useRow:Array<Int> = [];
	final useBlock:Array<Int> = [];

	// Per-block CFG state.
	final blockIndexById:Array<Int> = [];
	final blockReached:Array<Int> = [];
	final termMask:Array<Int> = [];
	final switchTakenCase:Array<Int> = [];

	// Worklists.
	final cfgWork:Array<Int> = [];
	final ssaWork:Array<Int> = [];

	// Last-run stats.
	public var lastFoldedValues = 0;
	public var lastFoldedBranches = 0;
	public var lastRemovedBlocks = 0;

	var hasTry = false;
	var blockIdLimit = 0;
	var valueLimit = 0;

	public function new() {}

	/** After `analyze`, the `I32` that `value` always holds, or null. */
	public function intConstant(value:Int):Null<Int>
		return value >= 0 && value < valueLimit && state[value] == CONST_I32 ? valInt[value] : null;

	/** After `analyze`, the `Bool` that `value` always holds, or null. */
	public function boolConstant(value:Int):Null<Bool>
		return value >= 0 && value < valueLimit && state[value] == CONST_BOOL ? valInt[value] != 0 : null;

	/** After `analyze`, the `F64` that `value` always holds, or null. */
	public function floatConstant(value:Int):Null<Float>
		return value >= 0 && value < valueLimit && state[value] == CONST_FLOAT ? valFloat[value] : null;

	/**
	 * Read-only SCCP analysis on `body`. Returns the number of foldable constants + branches/switches found
	 * (0 means `body` needs no thaw or edit).
	 */
	public function analyze(body:IrBody):Int {
		lastFoldedValues = 0;
		lastFoldedBranches = 0;
		lastRemovedBlocks = 0;

		var blocks = body.blockCount();
		if (blocks == 0)
			return 0;
		var values = body.valueLimit();
		if (values == 0)
			return 0;
		valueLimit = values;
		hasTry = body.mayContain(IrOpcode.BeginTry) || body.mayContain(IrOpcode.EndTry);

		// Map block IDs to block indices.
		var maxId = 0;
		for (b in 0...blocks) {
			var id = body.blockId(b);
			if (id >= maxId)
				maxId = id + 1;
		}
		blockIdLimit = maxId;
		ensureInts(blockIndexById, maxId, -1);
		for (b in 0...blocks)
			blockIndexById[body.blockId(b)] = b;
		ensureInts(blockReached, blocks, 0);
		ensureInts(termMask, blocks, 0);
		ensureInts(switchTakenCase, blocks, -1);

		// Initialize lattice state and CSR use counts.
		ensureInts(state, values, TOP);
		ensureInts(valInt, values, 0);
		ensureInts(valIntHi, values, 0);
		ensureFloats(valFloat, values);
		ensureInts(useCount, values, 0);

		for (i in 0...body.argumentCount()) {
			var argId:Int = body.argument(i);
			if (argId >= 0 && argId < values)
				state[argId] = BOTTOM;
		}

		// Pass 1: count SSA operand uses across all rows.
		var totalUses = 0;
		for (b in 0...blocks) {
			var row = body.firstRow(b);
			while (row >= 0) {
				var ops = body.operandCount(row);
				for (i in 0...ops) {
					var v:Int = body.operand(row, i);
					if (v >= 0 && v < values) {
						useCount[v]++;
						totalUses++;
					}
				}
				row = body.nextRow(row);
			}
		}

		// Prefix sum into useStart / useCursor.
		ensureInts(useStart, values + 1, 0);
		ensureInts(useCursor, values, 0);
		var offset = 0;
		for (v in 0...values) {
			useStart[v] = offset;
			useCursor[v] = offset;
			offset += useCount[v];
		}
		useStart[values] = offset;
		ensureInts(useRow, totalUses, -1);
		ensureInts(useBlock, totalUses, -1);

		// Pass 2: populate CSR use lists.
		for (b in 0...blocks) {
			var row = body.firstRow(b);
			while (row >= 0) {
				var ops = body.operandCount(row);
				for (i in 0...ops) {
					var v:Int = body.operand(row, i);
					if (v >= 0 && v < values) {
						var pos = useCursor[v]++;
						useRow[pos] = row;
						useBlock[pos] = b;
					}
				}
				row = body.nextRow(row);
			}
		}

		// Seed entry block 0.
		cfgWork.truncate(0);
		ssaWork.truncate(0);
		blockReached[0] = 1;
		cfgWork.push(0);

		// Wegman–Zadeck dual-worklist fixpoint.
		while (cfgWork.length > 0 || ssaWork.length > 0) {
			while (cfgWork.length > 0) {
				var b = cfgWork[cfgWork.length - 1];
				cfgWork.resize(cfgWork.length - 1);
				visitBlock(body, b);
			}
			while (ssaWork.length > 0) {
				var v = ssaWork[ssaWork.length - 1];
				ssaWork.resize(ssaWork.length - 1);
				var start = useStart[v];
				var end = useStart[v + 1];
				for (idx in start...end) {
					var b = useBlock[idx];
					if (blockReached[b] == 0)
						continue;
					var row = useRow[idx];
					var op = body.opcode(row);
					if (op.isTerminator())
						visitTerminator(body, b, row);
					else
						evalRow(body, b, row);
				}
			}
		}

		// Count actionable folds without mutating `body`.
		var foldableValues = 0;
		var foldableBranches = 0;
		var unreachableBlocks = 0;
		for (b in 0...blocks) {
			if (blockReached[b] == 0) {
				unreachableBlocks++;
				continue;
			}
			var row = body.firstRow(b);
			while (row >= 0) {
				var op = body.opcode(row);
				if (op == IrOpcode.Branch) {
					var cond:Int = body.operand(row, 0);
					if (cond >= 0 && cond < values && state[cond] == CONST_BOOL)
						foldableBranches++;
				} else if (op == IrOpcode.Switch) {
					var scrut:Int = body.operand(row, 0);
					if (scrut >= 0 && scrut < values && state[scrut] == CONST_I32)
						foldableBranches++;
				} else if (!isAlreadyConstant(op)) {
					var out = body.output(row);
					if (out.exists()) {
						var outId:Int = out;
						var s = state[outId];
						if (isMaterializableConst(s) && isPureFoldableRow(body, row, op))
							foldableValues++;
					}
				}
				row = body.nextRow(row);
			}
		}
		return foldableValues + foldableBranches + unreachableBlocks;
	}

	/** Applies the analyzed constant folds and branch/switch simplifications to `body` in place. */
	public function apply(body:IrBody, scratch:IrPassScratch):Bool {
		var blocks = body.blockCount();
		var foldedValues = 0;
		var foldedBranches = 0;
		var anyUnreachable = false;

		for (b in 0...blocks) {
			if (blockReached[b] == 0) {
				anyUnreachable = true;
				continue;
			}
			// Find first non-Phi row so constant Phis can be materialized after all remaining Phis.
			var firstNonPhi = body.firstRow(b);
			while (firstNonPhi >= 0 && body.opcode(firstNonPhi) == IrOpcode.Phi)
				firstNonPhi = body.nextRow(firstNonPhi);

			// 1. Fold constant Phis. Stop as soon as `row` leaves the Phi prefix (including newly inserted constants).
			var row = body.firstRow(b);
			while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
				var next = body.nextRow(row);
				var out = body.output(row);
				if (out.exists()) {
					var outId:Int = out;
					var s = state[outId];
					if (isMaterializableConst(s)) {
						var where = body.position(row);
						var newRow = emitConst(body, out, s, valInt[outId], valIntHi[outId], valFloat[outId], where);
						body.removeRow(b, row);
						body.linkBefore(b, firstNonPhi, newRow);
						foldedValues++;
					}
				}
				row = next;
			}

			// 2. Fold constant non-Phi rows and constant Branch/Switch terminators.
			row = firstNonPhi;
			while (row >= 0) {
				var next = body.nextRow(row);
				var op = body.opcode(row);
				if (op == IrOpcode.Branch) {
					var cond:Int = body.operand(row, 0);
					if (cond >= 0 && cond < valueLimit && state[cond] == CONST_BOOL) {
						var target = body.successor(row, valInt[cond] != 0 ? 0 : 1);
						var where = body.position(row);
						body.beginRow();
						var jump = body.endRow(IrOpcode.Jump, IrValueId.of(-1), target, where);
						body.linkAfter(b, row, jump);
						body.removeRow(b, row);
						foldedBranches++;
					}
				} else if (op == IrOpcode.Switch) {
					var scrut:Int = body.operand(row, 0);
					if (scrut >= 0 && scrut < valueLimit && state[scrut] == CONST_I32) {
						var c = valInt[scrut];
						var cases = body.successorCount(row) - 1;
						var target = body.successor(row, c >= 0 && c < cases ? c : cases);
						var where = body.position(row);
						body.beginRow();
						var jump = body.endRow(IrOpcode.Jump, IrValueId.of(-1), target, where);
						body.linkAfter(b, row, jump);
						body.removeRow(b, row);
						foldedBranches++;
					}
				} else if (!isAlreadyConstant(op) && isPureFoldableRow(body, row, op)) {
					var out = body.output(row);
					if (out.exists()) {
						var outId:Int = out;
						var s = state[outId];
						if (isMaterializableConst(s)) {
							var where = body.position(row);
							var newRow = emitConst(body, out, s, valInt[outId], valIntHi[outId], valFloat[outId],
								where);
							body.removeRow(b, row);
							body.linkBefore(b, next, newRow);
							foldedValues++;
						}
					}
				}
				row = next;
			}
		}

		var beforeBlocks = body.blockCount();
		if (foldedBranches > 0 || anyUnreachable)
			dropUnreached(body, scratch);
		var removedBlocks = beforeBlocks - body.blockCount();

		lastFoldedValues = foldedValues;
		lastFoldedBranches = foldedBranches;
		lastRemovedBlocks = removedBlocks;
		return foldedValues > 0 || foldedBranches > 0 || removedBlocks > 0;
	}

	/** Removes the blocks nothing reaches any more, and the phis left with one input, which are that input. */
	public static function dropUnreached(body:IrBody, scratch:IrPassScratch):Void {
		IrUnreachableBlocks.removeBody(body, scratch);
		var aliased = false;
		for (b in 0...body.blockCount()) {
			var row = body.firstRow(b);
			while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
				var next = body.nextRow(row);
				if (body.operandCount(row) == 1) {
					var out = body.output(row), input = body.resolve(body.operand(row, 0));
					if (out.exists() && input != out) {
						body.alias(out, input);
						body.removeRow(b, row);
						aliased = true;
					}
				}
				row = next;
			}
		}
		if (aliased)
			body.sweepAliases();
	}

	public function releaseLargeBuffers():Void {
		if (state.length > 4096) {
			state.truncate(0);
			valInt.truncate(0);
			valIntHi.truncate(0);
			valFloat.truncate(0);
			useCount.truncate(0);
			useStart.truncate(0);
			useCursor.truncate(0);
		}
		if (useRow.length > 8192) {
			useRow.truncate(0);
			useBlock.truncate(0);
		}
		if (blockIndexById.length > 2048) {
			blockIndexById.truncate(0);
			blockReached.truncate(0);
			termMask.truncate(0);
			switchTakenCase.truncate(0);
		}
		cfgWork.truncate(0);
		ssaWork.truncate(0);
	}

	function visitBlock(body:IrBody, b:Int):Void {
		var row = body.firstRow(b);
		while (row >= 0) {
			var op = body.opcode(row);
			if (op == IrOpcode.BeginTry) {
				activateTarget(body, body.auxInt(row, 0));
				activateTarget(body, body.auxInt(row, 1));
			} else if (op == IrOpcode.EndTry) {
				activateTarget(body, body.auxInt(row, 0));
			} else if (op.isTerminator()) {
				visitTerminator(body, b, row);
			} else {
				evalRow(body, b, row);
			}
			row = body.nextRow(row);
		}
	}

	function visitTerminator(body:IrBody, b:Int, row:Int):Void {
		switch body.opcode(row) {
			case IrOpcode.Jump:
				if ((termMask[b] & 1) == 0) {
					termMask[b] |= 1;
					activateTarget(body, body.aux(row));
				}
			case IrOpcode.Branch:
				var cond:Int = body.operand(row, 0);
				var s = cond >= 0 && cond < valueLimit ? state[cond] : BOTTOM;
				if (s == TOP)
					return;
				if (s == CONST_BOOL) {
					var bit = valInt[cond] != 0 ? 1 : 2;
					if ((termMask[b] & bit) == 0) {
						termMask[b] |= bit;
						activateTarget(body, body.successor(row, valInt[cond] != 0 ? 0 : 1));
					}
				} else {
					if ((termMask[b] & 1) == 0) {
						termMask[b] |= 1;
						activateTarget(body, body.successor(row, 0));
					}
					if ((termMask[b] & 2) == 0) {
						termMask[b] |= 2;
						activateTarget(body, body.successor(row, 1));
					}
				}
			case IrOpcode.Switch:
				var scrut:Int = body.operand(row, 0);
				var s = scrut >= 0 && scrut < valueLimit ? state[scrut] : BOTTOM;
				if (s == TOP)
					return;
				var cases = body.successorCount(row) - 1;
				if (s == CONST_I32) {
					var c = valInt[scrut];
					var idx = c >= 0 && c < cases ? c : cases;
					if ((termMask[b] & 2) == 0 && ((termMask[b] & 1) == 0 || switchTakenCase[b] != idx)) {
						termMask[b] |= 1;
						switchTakenCase[b] = idx;
						activateTarget(body, body.successor(row, idx));
					}
				} else if ((termMask[b] & 2) == 0) {
					termMask[b] |= 2;
					var succCount = cases + 1;
					for (i in 0...succCount)
						activateTarget(body, body.successor(row, i));
				}
			default:
		}
	}

	inline function activateTarget(body:IrBody, targetId:Int):Void {
		if (targetId < 0 || targetId >= blockIdLimit)
			return;
		var targetBlock = blockIndexById[targetId];
		if (targetBlock < 0)
			return;
		if (blockReached[targetBlock] == 0) {
			blockReached[targetBlock] = 1;
			cfgWork.push(targetBlock);
		} else {
			// Re-evaluate Phis in the already-reached successor because a new incoming edge is now executable.
			var row = body.firstRow(targetBlock);
			while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
				evalPhi(body, targetBlock, row);
				row = body.nextRow(row);
			}
		}
	}

	function isEdgeExecutable(body:IrBody, predId:Int, targetId:Int):Bool {
		if (predId < 0 || predId >= blockIdLimit)
			return false;
		var predBlock = blockIndexById[predId];
		if (predBlock < 0 || blockReached[predBlock] == 0)
			return false;
		var term = body.terminatorRow(predBlock);
		if (term >= 0) {
			switch body.opcode(term) {
				case IrOpcode.Jump:
					if (body.aux(term) == targetId)
						return true;
				case IrOpcode.Branch:
					var cond:Int = body.operand(term, 0);
					var s = cond >= 0 && cond < valueLimit ? state[cond] : BOTTOM;
					if (s == CONST_BOOL) {
						if (body.successor(term, valInt[cond] != 0 ? 0 : 1) == targetId)
							return true;
					} else if (s != TOP) {
						if (body.successor(term, 0) == targetId || body.successor(term, 1) == targetId)
							return true;
					}
				case IrOpcode.Switch:
					var scrut:Int = body.operand(term, 0);
					var s = scrut >= 0 && scrut < valueLimit ? state[scrut] : BOTTOM;
					var cases = body.successorCount(term) - 1;
					if (s == CONST_I32) {
						var c = valInt[scrut];
						var idx = c >= 0 && c < cases ? c : cases;
						if (body.successor(term, idx) == targetId)
							return true;
					} else if (s != TOP) {
						var succCount = cases + 1;
						for (i in 0...succCount)
							if (body.successor(term, i) == targetId)
								return true;
					}
				default:
			}
		}
		if (hasTry) {
			var row = body.firstRow(predBlock);
			while (row >= 0) {
				var op = body.opcode(row);
				if (op == IrOpcode.BeginTry) {
					if (body.auxInt(row, 0) == targetId || body.auxInt(row, 1) == targetId)
						return true;
				} else if (op == IrOpcode.EndTry) {
					if (body.auxInt(row, 0) == targetId)
						return true;
				}
				row = body.nextRow(row);
			}
		}
		return false;
	}

	function evalPhi(body:IrBody, b:Int, row:Int):Void {
		var out = body.output(row);
		if (!out.exists())
			return;
		var outId:Int = out;
		if (state[outId] == BOTTOM)
			return;
		var targetId = body.blockId(b);
		var accState = TOP;
		var accInt = 0;
		var accIntHi = 0;
		var accFloat = 0.0;
		var count = body.operandCount(row);
		for (i in 0...count) {
			var predId = body.auxInt(row, i);
			if (!isEdgeExecutable(body, predId, targetId))
				continue;
			var opId:Int = body.operand(row, i);
			var s = opId >= 0 && opId < valueLimit ? state[opId] : BOTTOM;
			if (s == TOP)
				continue;
			if (s == BOTTOM) {
				setLattice(outId, BOTTOM, 0, 0.0);
				return;
			}
			if (accState == TOP) {
				accState = s;
				accInt = valInt[opId];
				accIntHi = valIntHi[opId];
				accFloat = valFloat[opId];
			} else if (accState != s) {
				if (isNonNullState(accState) && isNonNullState(s)) {
					accState = NON_NULL;
				} else {
					setLattice(outId, BOTTOM, 0, 0.0);
					return;
				}
			} else if (s == CONST_I32 || s == CONST_BOOL) {
				if (accInt != valInt[opId]) {
					setLattice(outId, BOTTOM, 0, 0.0);
					return;
				}
			} else if (s == CONST_I64) {
				if (accInt != valInt[opId] || accIntHi != valIntHi[opId]) {
					setLattice(outId, BOTTOM, 0, 0.0);
					return;
				}
			} else if (s == CONST_STRING) {
				if (accInt != valInt[opId])
					accState = NON_NULL;
			} else if (s == CONST_FLOAT) {
				var fb = valFloat[opId];
				if (accFloat != fb || (accFloat == 0.0 && (1.0 / accFloat) != (1.0 / fb))) {
					setLattice(outId, BOTTOM, 0, 0.0);
					return;
				}
			}
		}
		if (accState == CONST_I64)
			setLattice64(outId, accIntHi, accInt);
		else if (accState != TOP)
			setLattice(outId, accState, accInt, accFloat);
	}

	function evalRow(body:IrBody, b:Int, row:Int):Void {
		var op = body.opcode(row);
		if (op == IrOpcode.Phi) {
			evalPhi(body, b, row);
			return;
		}
		var out = body.output(row);
		if (!out.exists())
			return;
		var outId:Int = out;
		if (state[outId] == BOTTOM)
			return;

		switch op {
			case IrOpcode.ConstInt:
				if (body.valueType(out) == I32)
					setLattice(outId, CONST_I32, body.aux(row), 0.0);
				else
					setLattice(outId, BOTTOM, 0, 0.0);
			case IrOpcode.ConstInt64:
				if (body.valueType(out) == I64)
					setLattice64(outId, body.auxInt(row, 0), body.auxInt(row, 1));
				else
					setLattice(outId, BOTTOM, 0, 0.0);
			case IrOpcode.ConstBool:
				setLattice(outId, CONST_BOOL, body.aux(row) != 0 ? 1 : 0, 0.0);
			case IrOpcode.ConstNull:
				setLattice(outId, CONST_NULL, 0, 0.0);
			case IrOpcode.ConstFloat:
				if (body.valueType(out) == F64) {
					var f = body.float(row);
					if (!Math.isNaN(f))
						setLattice(outId, CONST_FLOAT, 0, f);
					else
						setLattice(outId, BOTTOM, 0, 0.0);
				} else {
					setLattice(outId, BOTTOM, 0, 0.0);
				}
			case IrOpcode.ConstString:
				setLattice(outId, CONST_STRING, compiler.ir.IrSymbol.of(body.string(row)).id, 0.0);
			case IrOpcode.NewObject, IrOpcode.MakeEnum, IrOpcode.StaticClosure,
				IrOpcode.InstanceClosure, IrOpcode.TypeValue, IrOpcode.TypeDescriptor:
				setLattice(outId, NON_NULL, 0, 0.0);
			case IrOpcode.EnumIndex:
				var src = body.resolve(body.operand(row, 0));
				var def = body.definingRow(src);
				if (def >= 0 && body.opcode(def) == IrOpcode.MakeEnum)
					setLattice(outId, CONST_I32, body.auxInt(def, 1), 0.0);
				else
					setLattice(outId, BOTTOM, 0, 0.0);
			case IrOpcode.Upcast, IrOpcode.ToVirtual, IrOpcode.ExactCast:
				var a:Int = body.operand(row, 0);
				var sa = a >= 0 && a < valueLimit ? state[a] : BOTTOM;
				if (sa == CONST_NULL || sa == NON_NULL || sa == CONST_STRING)
					setLattice(outId, sa == CONST_STRING ? NON_NULL : sa, 0, 0.0);
				else if (sa != TOP)
					setLattice(outId, BOTTOM, 0, 0.0);
			case IrOpcode.ToDyn:
				var a:Int = body.operand(row, 0);
				var sa = a >= 0 && a < valueLimit ? state[a] : BOTTOM;
				if (sa == CONST_NULL)
					setLattice(outId, CONST_NULL, 0, 0.0);
				else if (sa == NON_NULL || sa == CONST_STRING || sa == CONST_I32 || sa == CONST_I64
					|| sa == CONST_BOOL || sa == CONST_FLOAT)
					setLattice(outId, NON_NULL, 0, 0.0);
				else if (sa != TOP)
					setLattice(outId, BOTTOM, 0, 0.0);
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitOr,
				IrOpcode.BitXor, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight:
				evalBinaryArith(body, row, op, out, outId);
			case IrOpcode.Equal:
				evalEqual(body, row, outId);
			case IrOpcode.RefEqual:
				var a:Int = body.operand(row, 0);
				var b:Int = body.operand(row, 1);
				if (a == b) {
					setLattice(outId, CONST_BOOL, 1, 0.0);
				} else {
					var sa = a >= 0 && a < valueLimit ? state[a] : BOTTOM;
					var sb = b >= 0 && b < valueLimit ? state[b] : BOTTOM;
					if (sa == CONST_NULL && sb == CONST_NULL)
						setLattice(outId, CONST_BOOL, 1, 0.0);
					else if ((sa == CONST_NULL && isNonNullState(sb)) || (sb == CONST_NULL && isNonNullState(sa)))
						setLattice(outId, CONST_BOOL, 0, 0.0);
					else if (sa != TOP && sb != TOP)
						setLattice(outId, BOTTOM, 0, 0.0);
				}
			case IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual:
				evalOrder(body, row, op, outId);
			case IrOpcode.IntToFloat:
				var a:Int = body.operand(row, 0);
				var sa = a >= 0 && a < valueLimit ? state[a] : BOTTOM;
				if (sa == CONST_I32 && body.valueType(out) == F64)
					setLattice(outId, CONST_FLOAT, 0, valInt[a] * 1.0);
				else if (sa != TOP)
					setLattice(outId, BOTTOM, 0, 0.0);
			case IrOpcode.IntToInt64:
				var a:Int = body.operand(row, 0);
				var sa = a >= 0 && a < valueLimit ? state[a] : BOTTOM;
				if (sa == CONST_I32 && body.valueType(out) == I64) {
					var lo = valInt[a] | 0;
					setLattice64(outId, lo < 0 ? -1 : 0, lo);
				} else if (sa != TOP) {
					setLattice(outId, BOTTOM, 0, 0.0);
				}
			case IrOpcode.Int64ToInt:
				var a:Int = body.operand(row, 0);
				var sa = a >= 0 && a < valueLimit ? state[a] : BOTTOM;
				if (sa == CONST_I64 && body.valueType(out) == I32)
					setLattice(outId, CONST_I32, valInt[a], 0.0);
				else if (sa != TOP)
					setLattice(outId, BOTTOM, 0, 0.0);
			case IrOpcode.FloatToFloat:
				var a:Int = body.operand(row, 0);
				var sa = a >= 0 && a < valueLimit ? state[a] : BOTTOM;
				if (sa == CONST_FLOAT && body.valueType(out) == F64)
					setLattice(outId, CONST_FLOAT, 0, valFloat[a]);
				else if (sa != TOP)
					setLattice(outId, BOTTOM, 0, 0.0);
			case IrOpcode.FloatUnary:
				var a:Int = body.operand(row, 0);
				var sa = a >= 0 && a < valueLimit ? state[a] : BOTTOM;
				if (sa == CONST_FLOAT && body.valueType(out) == F64) {
					var f = valFloat[a];
					var op:IrOpcode.IrFloatUnaryOp = body.aux(row);
					var r:Float = switch op {
						case Sqrt: Math.sqrt(f);
						case Abs: Math.abs(f);
						case Floor: Math.ffloor(f);
						case Ceil: Math.fceil(f);
						case Trunc:
							if (Math.isNaN(f) || !Math.isFinite(f) || f == 0.0) f
							else if (f > 0.0) Math.ffloor(f) else Math.fceil(f);
						case Nearest:
							if (Math.isNaN(f) || !Math.isFinite(f) || f == 0.0) f
							else {
								var lower = Math.ffloor(f);
								var diff = f - lower;
								if (diff < 0.5) lower
								else if (diff > 0.5) lower + 1.0
								else (lower % 2.0 == 0.0) ? lower : lower + 1.0;
							}
						default: Math.NaN;
					};
					setLattice(outId, CONST_FLOAT, 0, r);
				} else if (sa != TOP) {
					setLattice(outId, BOTTOM, 0, 0.0);
				}
			case IrOpcode.Select:
				var c:Int = body.operand(row, 0);
				var sc = c >= 0 && c < valueLimit ? state[c] : BOTTOM;
				if (sc == CONST_BOOL) {
					var chosen:Int = body.operand(row, valInt[c] != 0 ? 1 : 2);
					var sv = chosen >= 0 && chosen < valueLimit ? state[chosen] : BOTTOM;
					if (sv == CONST_I32 || sv == CONST_BOOL || sv == CONST_FLOAT || sv == CONST_NULL
						|| sv == CONST_STRING)
						setLattice(outId, sv, valInt[chosen], valFloat[chosen]);
					else if (sv == CONST_I64)
						setLattice64(outId, valIntHi[chosen], valInt[chosen]);
					else if (sv != TOP)
						setLattice(outId, BOTTOM, 0, 0.0);
				} else if (sc != TOP) {
					setLattice(outId, BOTTOM, 0, 0.0);
				}
			case IrOpcode.FloatToInt:
				var a:Int = body.operand(row, 0);
				var sa = a >= 0 && a < valueLimit ? state[a] : BOTTOM;
				if (sa == CONST_FLOAT && body.valueType(out) == I32) {
					var f = valFloat[a];
					if (Math.isFinite(f) && f >= -2147483648.0 && f <= 2147483647.0)
						setLattice(outId, CONST_I32, Math.trunc(f), 0.0);
					else
						setLattice(outId, BOTTOM, 0, 0.0);
				} else if (sa != TOP) {
					setLattice(outId, BOTTOM, 0, 0.0);
				}
			case IrOpcode.Call:
				if (body.symbol(row).name == "__string_equal" && body.operandCount(row) == 2)
					evalStringEqual(body, row, outId);
				else
					setLattice(outId, BOTTOM, 0, 0.0);
			default:
				setLattice(outId, BOTTOM, 0, 0.0);
		}
	}

	function evalBinaryArith(body:IrBody, row:Int, op:IrOpcode, out:IrValueId, outId:Int):Void {
		var a:Int = body.operand(row, 0);
		var b:Int = body.operand(row, 1);
		var sa = a >= 0 && a < valueLimit ? state[a] : BOTTOM;
		var sb = b >= 0 && b < valueLimit ? state[b] : BOTTOM;
		if (sa == BOTTOM || sb == BOTTOM) {
			setLattice(outId, BOTTOM, 0, 0.0);
			return;
		}
		if (sa == TOP || sb == TOP)
			return;
		var outType = body.valueType(out);
		if (outType == I32 && sa == CONST_I32 && sb == CONST_I32) {
			var va = valInt[a];
			var vb = valInt[b];
			var res = switch op {
				case IrOpcode.Add: (va + vb) | 0;
				case IrOpcode.Sub: (va - vb) | 0;
				case IrOpcode.Mul: (va * vb) | 0;
				case IrOpcode.Div:
					if (vb == 0 || (va == INT32_MIN && vb == -1)) {
						setLattice(outId, BOTTOM, 0, 0.0);
						return;
					}
					Math.trunc(va / vb);
				case IrOpcode.Mod:
					if (vb == 0 || (va == INT32_MIN && vb == -1)) {
						setLattice(outId, BOTTOM, 0, 0.0);
						return;
					}
					va % vb;
				case IrOpcode.BitAnd: va & vb;
				case IrOpcode.BitOr: va | vb;
				case IrOpcode.BitXor: va ^ vb;
				case IrOpcode.ShiftLeft: va << (vb & 31);
				case IrOpcode.ShiftRight: va >> (vb & 31);
				case IrOpcode.UnsignedShiftRight: va >>> (vb & 31);
				default:
					setLattice(outId, BOTTOM, 0, 0.0);
					return;
			};
			setLattice(outId, CONST_I32, res, 0.0);
			return;
		}
		if (outType == F64 && sa == CONST_FLOAT && sb == CONST_FLOAT) {
			var fa = valFloat[a];
			var fb = valFloat[b];
			var res = switch op {
				case IrOpcode.Add: fa + fb;
				case IrOpcode.Sub: fa - fb;
				case IrOpcode.Mul: fa * fb;
				case IrOpcode.Div:
					if (fb == 0.0) {
						setLattice(outId, BOTTOM, 0, 0.0);
						return;
					}
					fa / fb;
				default:
					setLattice(outId, BOTTOM, 0, 0.0);
					return;
			};
			if (!Math.isNaN(res))
				setLattice(outId, CONST_FLOAT, 0, res);
			else
				setLattice(outId, BOTTOM, 0, 0.0);
			return;
		}
		setLattice(outId, BOTTOM, 0, 0.0);
	}

	function evalEqual(body:IrBody, row:Int, outId:Int):Void {
		var a:Int = body.operand(row, 0);
		var b:Int = body.operand(row, 1);
		var sa = a >= 0 && a < valueLimit ? state[a] : BOTTOM;
		var sb = b >= 0 && b < valueLimit ? state[b] : BOTTOM;
		if (sa == BOTTOM || sb == BOTTOM) {
			setLattice(outId, BOTTOM, 0, 0.0);
			return;
		}
		if (sa == TOP || sb == TOP)
			return;
		if (sa == CONST_I32 && sb == CONST_I32) {
			setLattice(outId, CONST_BOOL, valInt[a] == valInt[b] ? 1 : 0, 0.0);
		} else if (sa == CONST_BOOL && sb == CONST_BOOL) {
			setLattice(outId, CONST_BOOL, valInt[a] == valInt[b] ? 1 : 0, 0.0);
		} else if (sa == CONST_FLOAT && sb == CONST_FLOAT) {
			setLattice(outId, CONST_BOOL, valFloat[a] == valFloat[b] ? 1 : 0, 0.0);
		} else if (sa == CONST_NULL && sb == CONST_NULL) {
			setLattice(outId, CONST_BOOL, 1, 0.0);
		} else if ((sa == CONST_NULL && isNonNullState(sb)) || (isNonNullState(sa) && sb == CONST_NULL)) {
			setLattice(outId, CONST_BOOL, 0, 0.0);
		} else {
			setLattice(outId, BOTTOM, 0, 0.0);
		}
	}

	function evalStringEqual(body:IrBody, row:Int, outId:Int):Void {
		var a:Int = body.operand(row, 0);
		var b:Int = body.operand(row, 1);
		var sa = a >= 0 && a < valueLimit ? state[a] : BOTTOM;
		var sb = b >= 0 && b < valueLimit ? state[b] : BOTTOM;
		if (sa == BOTTOM || sb == BOTTOM) {
			setLattice(outId, BOTTOM, 0, 0.0);
			return;
		}
		if (sa == TOP || sb == TOP)
			return;
		if (sa == CONST_STRING && sb == CONST_STRING) {
			setLattice(outId, CONST_BOOL, valInt[a] == valInt[b] ? 1 : 0, 0.0);
		} else if (sa == CONST_NULL && sb == CONST_NULL) {
			setLattice(outId, CONST_BOOL, 1, 0.0);
		} else if ((sa == CONST_NULL && isNonNullState(sb)) || (isNonNullState(sa) && sb == CONST_NULL)) {
			setLattice(outId, CONST_BOOL, 0, 0.0);
		} else {
			setLattice(outId, BOTTOM, 0, 0.0);
		}
	}

	function evalOrder(body:IrBody, row:Int, op:IrOpcode, outId:Int):Void {
		var a:Int = body.operand(row, 0);
		var b:Int = body.operand(row, 1);
		var sa = a >= 0 && a < valueLimit ? state[a] : BOTTOM;
		var sb = b >= 0 && b < valueLimit ? state[b] : BOTTOM;
		if (sa == BOTTOM || sb == BOTTOM) {
			setLattice(outId, BOTTOM, 0, 0.0);
			return;
		}
		if (sa == TOP || sb == TOP)
			return;
		if (sa == CONST_I32 && sb == CONST_I32) {
			var va = valInt[a];
			var vb = valInt[b];
			var res = switch op {
				case IrOpcode.Less: va < vb;
				case IrOpcode.LessEqual: va <= vb;
				case IrOpcode.UnsignedLess: (va ^ INT32_MIN) < (vb ^ INT32_MIN);
				case IrOpcode.UnsignedLessEqual: (va ^ INT32_MIN) <= (vb ^ INT32_MIN);
				default: false;
			};
			setLattice(outId, CONST_BOOL, res ? 1 : 0, 0.0);
			return;
		}
		if (sa == CONST_FLOAT && sb == CONST_FLOAT) {
			var fa = valFloat[a];
			var fb = valFloat[b];
			var res = switch op {
				case IrOpcode.Less: fa < fb;
				case IrOpcode.LessEqual: fa <= fb;
				default:
					setLattice(outId, BOTTOM, 0, 0.0);
					return;
			};
			setLattice(outId, CONST_BOOL, res ? 1 : 0, 0.0);
			return;
		}
		setLattice(outId, BOTTOM, 0, 0.0);
	}

	function setLattice(id:Int, newState:Int, iVal:Int, fVal:Float):Void {
		var prev = state[id];
		if (prev == BOTTOM)
			return;
		if (prev == newState) {
			if (newState == CONST_I32 || newState == CONST_BOOL) {
				if (valInt[id] == iVal)
					return;
				state[id] = BOTTOM;
				ssaWork.push(id);
			} else if (newState == CONST_STRING) {
				if (valInt[id] == iVal)
					return;
				state[id] = NON_NULL;
				ssaWork.push(id);
			} else if (newState == CONST_FLOAT) {
				var pf = valFloat[id];
				if (pf == fVal && (pf != 0.0 || (1.0 / pf) == (1.0 / fVal)))
					return;
				state[id] = BOTTOM;
				ssaWork.push(id);
			}
			return;
		}
		if (prev == TOP) {
			state[id] = newState;
			valInt[id] = iVal;
			valFloat[id] = fVal;
			ssaWork.push(id);
		} else if (isNonNullState(prev) && isNonNullState(newState)) {
			if (prev != NON_NULL) {
				state[id] = NON_NULL;
				ssaWork.push(id);
			}
		} else {
			state[id] = BOTTOM;
			ssaWork.push(id);
		}
	}

	function setLattice64(id:Int, hi:Int, lo:Int):Void {
		var prev = state[id];
		if (prev == BOTTOM)
			return;
		if (prev == CONST_I64) {
			if (valIntHi[id] == hi && valInt[id] == lo)
				return;
			state[id] = BOTTOM;
			ssaWork.push(id);
			return;
		}
		if (prev == TOP) {
			state[id] = CONST_I64;
			valIntHi[id] = hi;
			valInt[id] = lo;
			ssaWork.push(id);
		} else {
			state[id] = BOTTOM;
			ssaWork.push(id);
		}
	}

	static inline function isMaterializableConst(s:Int):Bool
		return s == CONST_I32 || s == CONST_I64 || s == CONST_BOOL || s == CONST_NULL || s == CONST_FLOAT;

	static inline function isAlreadyConstant(op:IrOpcode):Bool
		return op == IrOpcode.ConstInt || op == IrOpcode.ConstInt64 || op == IrOpcode.ConstBool
			|| op == IrOpcode.ConstNull || op == IrOpcode.ConstFloat;

	static inline function isNonNullState(s:Int):Bool
		return s == NON_NULL || s == CONST_STRING;

	static inline function isPureFoldableRow(body:IrBody, row:Int, op:IrOpcode):Bool
		return op == IrOpcode.Call ? body.symbol(row).name == "__string_equal" : isPureFoldable(op);

	static inline function isPureFoldable(op:IrOpcode):Bool
		return switch op {
			case IrOpcode.Phi, IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd,
				IrOpcode.BitOr, IrOpcode.BitXor, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight,
				IrOpcode.Equal, IrOpcode.RefEqual, IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.UnsignedLess,
				IrOpcode.UnsignedLessEqual,
				IrOpcode.IntToFloat, IrOpcode.FloatToInt, IrOpcode.IntToInt64, IrOpcode.Int64ToInt,
				IrOpcode.FloatToFloat, IrOpcode.Upcast, IrOpcode.ToVirtual, IrOpcode.ExactCast, IrOpcode.ToDyn: true;
			default: false;
		};

	/**
	 * Make the replacement before unlinking the old definition so a shared body detaches with room to append.
	 * The new row only becomes the definition when linked, after the old row is removed.
	 */
	static inline function emitConst(body:IrBody, out:IrValueId, s:Int, iVal:Int, iValHi:Int, fVal:Float,
			where:IrPosition):Int {
		body.beginRow();
		return switch s {
			case CONST_I32: body.endRow(IrOpcode.ConstInt, out, iVal, where);
			case CONST_I64:
				var start = body.pushInt(iValHi);
				body.pushInt(iVal);
				body.endRow(IrOpcode.ConstInt64, out, start, where);
			case CONST_BOOL: body.endRow(IrOpcode.ConstBool, out, iVal != 0 ? 1 : 0, where);
			case CONST_FLOAT: body.endRow(IrOpcode.ConstFloat, out, body.addFloat(fVal), where);
			default: body.endRow(IrOpcode.ConstNull, out, 0, where);
		};
	}

	static function ensureInts(arr:Array<Int>, count:Int, fill:Int):Void {
		if (arr.length < count)
			arr.resize(count);
		for (i in 0...count)
			arr[i] = fill;
	}

	static function ensureFloats(arr:Array<Float>, count:Int):Void {
		if (arr.length < count)
			arr.resize(count);
		for (i in 0...count)
			arr[i] = 0.0;
	}
}
