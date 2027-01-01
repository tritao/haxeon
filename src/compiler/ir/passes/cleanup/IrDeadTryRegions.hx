package compiler.ir.passes.cleanup;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.analysis.IrNonNullFacts;
import compiler.ir.analysis.IrNonNullFacts.IrNonNullFlowQuery;

/**
 * Removes a `try` region whose protected rows cannot throw (ADR 0028, decision 2): its `BeginTry` and `EndTry` rows go, so its
 * handler is unreachable and goes with it, and what followed the region's `EndTry` runs once, on the normal path. It is what
 * is left of the `defer` of a function inlined with a lambda that cannot throw.
 *
 * A row cannot throw when it is on a list: constants, integer and float arithmetic that traps on no target (no division),
 * comparisons, statics, and a field read or write or a receiver check of a value proven non-null (`IrNonNullFacts`). A call,
 * an allocation, a cast, an array access or a nested `try` keeps the region; so does a receiver that may be null, which throws
 * where the handler has work to do.
 */
class IrDeadTryRegions {
	/** On a body, in place; whether it removed a region. `objects` says which first arguments are method receivers. */
	public static function runBody(body:IrBody, objects:IrObjectTable, scratch:IrPassScratch):Bool {
		if (!body.mayContain(IrOpcode.BeginTry))
			return false;
		// A guard inlined with constant arguments keeps its `throw` behind a branch no run takes, which would keep the region
		// around it: fold those first.
		var sccp = IrSccp.worker(), changed = false;
		if (IrSccp.mayHaveBodyCandidates(body) && sccp.analyze(body) > 0)
			changed = sccp.apply(body, scratch);
		var removed = false;
		// A region around another is kept until the inner one is gone, so look again after each round.
		while (removeRound(body, objects, scratch))
			removed = true;
		if (removed)
			IrUnreachableBlocks.removeBody(body, scratch);
		return changed || removed;
	}

	static function removeRound(body:IrBody, objects:IrObjectTable, scratch:IrPassScratch):Bool {
		// By block id, its index; and the handlers of the regions there are.
		var indices:Map<Int, Int> = [], regions:Array<{block:Int, row:Int}> = [];
		for (block in 0...body.blockCount()) {
			indices.set(body.blockId(block), block);
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.BeginTry)
					regions.push({block: block, row: row});
				row = body.nextRow(row);
			}
		}
		if (regions.length == 0)
			return false;
		var throwing:Map<Int, Bool> = [],
			receiverClass = IrNonNullFacts.receiverClass(body),
			receiver = receiverClass != null && IrNonNullFacts.isMethodReceiver(body, objects.get(receiverClass));
		IrNonNullFacts.walkFlow(body, scratch.bodyGraph.reset(body), scratch.nonNull, receiver, (block, row, facts) -> {
			if (mayThrow(body, row, facts))
				throwing.set(row, true);
		});
		scratch.nonNull.releaseLargeBuffers();
		var dead:Array<Int> = [];
		for (region in regions) {
			var handler = body.auxInt(region.row, 0);
			if (!protectedMayThrow(body, indices, region.block, region.row, handler, throwing))
				dead.push(handler);
		}
		if (dead.length == 0)
			return false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row), opcode = body.opcode(row);
				if ((opcode == IrOpcode.BeginTry || opcode == IrOpcode.EndTry)
					&& dead.indexOf(body.auxInt(row, 0)) >= 0)
					body.removeRow(block, row);
				row = next;
			}
		}
		return true;
	}

	/**
	 * Whether some row between the `BeginTry` at `begin` of block `home` (an index) and the `EndTry` rows of its handler may
	 * throw, following the block's jumps from there.
	 */
	static function protectedMayThrow(body:IrBody, indices:Map<Int, Int>, home:Int, begin:Int, handler:Int,
			throwing:Map<Int, Bool>):Bool {
		var seen:Map<Int, Bool> = [], blocks:Array<Int> = [home], starts:Array<Int> = [body.nextRow(begin)];
		while (blocks.length > 0) {
			var block = blocks[blocks.length - 1], row = starts[starts.length - 1];
			blocks.resize(blocks.length - 1);
			starts.resize(starts.length - 1);
			var ended = false;
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode == IrOpcode.EndTry && body.auxInt(row, 0) == handler) {
					ended = true;
					break;
				}
				if (opcode.isTerminator()) {
					// A region is left by its `EndTry`: a return, a throw or the like inside it is not one to reason about.
					if (opcode != IrOpcode.Jump && opcode != IrOpcode.Branch && opcode != IrOpcode.Switch)
						return true;
				} else if (throwing.exists(row))
					return true;
				row = body.nextRow(row);
			}
			if (ended)
				continue;
			var terminator = body.terminatorRow(block);
			if (terminator < 0)
				return true;
			for (index in 0...body.successorCount(terminator)) {
				var id = body.successor(terminator, index), next = indices.get(id);
				if (next == null)
					return true;
				if (!seen.exists(id)) {
					seen.set(id, true);
					blocks.push(next);
					starts.push(body.firstRow(next));
				}
			}
		}
		return false;
	}

	static function mayThrow(body:IrBody, row:Int, facts:IrNonNullFlowQuery):Bool
		return switch body.opcode(row) {
			case IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstBool, IrOpcode.ConstInt, IrOpcode.ConstInt64,
				IrOpcode.ConstFloat, IrOpcode.ConstString, IrOpcode.ConstNull, IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul,
				IrOpcode.BitAnd, IrOpcode.BitXor, IrOpcode.BitOr, IrOpcode.ShiftLeft, IrOpcode.ShiftRight,
				IrOpcode.UnsignedShiftRight, IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.Equal, IrOpcode.UnsignedLess,
				IrOpcode.UnsignedLessEqual, IrOpcode.IntToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt,
				IrOpcode.Int64ToFloat, IrOpcode.FloatToInt, IrOpcode.FloatToFloat, IrOpcode.UnsignedToFloat,
				IrOpcode.Upcast, IrOpcode.GlobalGet, IrOpcode.GlobalSet: false;
			// A structure's field is read by name, which may convert it.
			case IrOpcode.FieldGet, IrOpcode.FieldSet:
				var object = body.operand(row, 0);
				switch body.valueType(object) {
					case Obj(_): !facts.isNonNull(object);
					default: true;
				}
			case IrOpcode.NullCheck:
				!facts.isNonNull(body.operand(row, 0));
			default: true;
		};
}
