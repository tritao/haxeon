package compiler.ir.passes.cleanup;

import compiler.ir.Ir.IrType;
import compiler.ir.IrBody;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrValueId;

/**
 * Folds empty full-diamond and half-diamond CFGs into branchless `IrOpcode.Select` instructions.
 *
 * Conservative by design: ONLY folds when both incoming values are already defined before the
 * branch (arms contain only a single `Jump`), so no instruction is ever speculated or hoisted.
 * Handles 1-2 `Phi`s of scalar or single-slot reference types in the join block.
 */
class IrSelectFolding {
	static inline function isSelectableType(type:IrType):Bool
		return switch type {
			case I32, I64, F32, F64, Bool, EnumTag(_), Obj(_), Nullable(_), Array(_), Virtual(_), Enum(_), Dyn,
				Bytes, ManagedBytes, RawPtr, SharedRef, Function(_, _):
				true;
			default:
				false;
		};

	static inline function isEmptyJumpBlock(body:IrBody, blockIdx:Int, targetId:Int):Bool {
		var first = body.firstRow(blockIdx);
		return first >= 0 && body.nextRow(first) < 0 && body.opcode(first) == IrOpcode.Jump
			&& body.aux(first) == targetId;
	}

	/** Computes predecessor counts and blockId -> blockIdx map. */
	static function computeCfg(body:IrBody):{predCount:Array<Int>, idToIdx:Array<Int>} {
		var maxId = 0;
		for (b in 0...body.blockCount()) {
			var id = body.blockId(b);
			if (id > maxId)
				maxId = id;
		}
		var idToIdx = [for (_ in 0...maxId + 1) -1];
		var predCount = [for (_ in 0...maxId + 1) 0];
		for (b in 0...body.blockCount())
			idToIdx[body.blockId(b)] = b;
		for (b in 0...body.blockCount()) {
			var term = body.terminatorRow(b);
			if (term < 0)
				continue;
			switch body.opcode(term) {
				case IrOpcode.Jump:
					var t = body.aux(term);
					if (t >= 0 && t <= maxId)
						predCount[t]++;
				case IrOpcode.Branch:
					var t0 = body.auxInt(term, 0), t1 = body.auxInt(term, 1);
					if (t0 >= 0 && t0 <= maxId)
						predCount[t0]++;
					if (t1 >= 0 && t1 <= maxId)
						predCount[t1]++;
				case IrOpcode.Switch:
					var def = body.auxInt(term, 0);
					if (def >= 0 && def <= maxId)
						predCount[def]++;
					var n = body.auxInt(term, 1);
					for (i in 0...n) {
						var t = body.auxInt(term, 2 + i);
						if (t >= 0 && t <= maxId)
							predCount[t]++;
					}
				case IrOpcode.BeginTry:
					var t0 = body.auxInt(term, 0), t1 = body.auxInt(term, 1);
					if (t0 >= 0 && t0 <= maxId)
						predCount[t0]++;
					if (t1 >= 0 && t1 <= maxId)
						predCount[t1]++;
				case IrOpcode.EndTry:
					var t = body.auxInt(term, 0);
					if (t >= 0 && t <= maxId)
						predCount[t]++;
				default:
			}
		}
		return {predCount: predCount, idToIdx: idToIdx};
	}

	/** Checks whether `entryIdx` heads a foldable diamond and returns its join info, or null. */
	static function matchDiamond(body:IrBody, entryIdx:Int, predCount:Array<Int>,
			idToIdx:Array<Int>):Null<{
				joinId:Int,
				joinIdx:Int,
				truePredId:Int,
				falsePredId:Int,
				phis:Array<Int>
			}> {
		var entryId = body.blockId(entryIdx);
		var term = body.terminatorRow(entryIdx);
		if (term < 0 || body.opcode(term) != IrOpcode.Branch)
			return null;
		var thenId = body.auxInt(term, 0);
		var elseId = body.auxInt(term, 1);
		if (thenId == elseId || thenId < 0 || elseId < 0 || thenId >= idToIdx.length || elseId >= idToIdx.length)
			return null;
		var thenIdx = idToIdx[thenId];
		var elseIdx = idToIdx[elseId];
		if (thenIdx < 0 || elseIdx < 0)
			return null;

		var joinId = -1;
		var joinIdx = -1;
		var truePredId = -1;
		var falsePredId = -1;

		// Case 1: Full diamond (entry -> then -> join, entry -> else -> join).
		var thenFirst = body.firstRow(thenIdx);
		var elseFirst = body.firstRow(elseIdx);
		if (thenFirst >= 0 && body.nextRow(thenFirst) < 0 && body.opcode(thenFirst) == IrOpcode.Jump
			&& elseFirst >= 0 && body.nextRow(elseFirst) < 0 && body.opcode(elseFirst) == IrOpcode.Jump) {
			var j0 = body.aux(thenFirst);
			var j1 = body.aux(elseFirst);
			if (j0 == j1 && j0 >= 0 && j0 < idToIdx.length && idToIdx[j0] >= 0
				&& j0 != entryId && j0 != thenId && j0 != elseId
				&& predCount[thenId] == 1 && predCount[elseId] == 1 && predCount[j0] == 2) {
				joinId = j0;
				joinIdx = idToIdx[j0];
				truePredId = thenId;
				falsePredId = elseId;
			}
		}

		// Case 2: Half diamond (entry -> then -> join, entry -> join).
		if (joinIdx < 0 && predCount[thenId] == 1 && thenId != entryId && elseId != entryId
			&& predCount[elseId] == 2 && isEmptyJumpBlock(body, thenIdx, elseId)) {
			joinId = elseId;
			joinIdx = elseIdx;
			truePredId = thenId;
			falsePredId = entryId;
		}

		// Case 3: Half diamond (entry -> join, entry -> else -> join).
		if (joinIdx < 0 && predCount[elseId] == 1 && elseId != entryId && thenId != entryId
			&& predCount[thenId] == 2 && isEmptyJumpBlock(body, elseIdx, thenId)) {
			joinId = thenId;
			joinIdx = thenIdx;
			truePredId = entryId;
			falsePredId = elseId;
		}

		if (joinIdx < 0)
			return null;

		var phis:Array<Int> = [];
		var row = body.firstRow(joinIdx);
		while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
			if (phis.length >= 2)
				return null;
			var out = body.output(row);
			if (!out.exists() || !isSelectableType(body.valueType(out)))
				return null;
			if (body.operandCount(row) != 2)
				return null;
			var p0 = body.auxInt(row, 0);
			var p1 = body.auxInt(row, 1);
			if (!((p0 == truePredId && p1 == falsePredId) || (p0 == falsePredId && p1 == truePredId)))
				return null;
			phis.push(row);
			row = body.nextRow(row);
		}
		if (phis.length == 0)
			return null;
		return {
			joinId: joinId,
			joinIdx: joinIdx,
			truePredId: truePredId,
			falsePredId: falsePredId,
			phis: phis
		};
	}

	/** Read-only pre-check to avoid thawing bodies with no foldable diamonds. */
	public static function hasCandidate(body:IrBody):Bool {
		if (body.blockCount() < 3 || !body.mayContain(IrOpcode.Branch) || !body.mayContain(IrOpcode.Phi))
			return false;
		var cfg = computeCfg(body);
		for (b in 0...body.blockCount()) {
			if (matchDiamond(body, b, cfg.predCount, cfg.idToIdx) != null)
				return true;
		}
		return false;
	}

	/** Folds eligible diamonds in `body` into `IrOpcode.Select`. Returns the count folded. */
	public static function runBody(body:IrBody, scratch:IrPassScratch):Int {
		if (body.blockCount() < 3 || !body.mayContain(IrOpcode.Branch) || !body.mayContain(IrOpcode.Phi))
			return 0;
		var folded = 0;
		var cfg = computeCfg(body);
		for (b in 0...body.blockCount()) {
			var match = matchDiamond(body, b, cfg.predCount, cfg.idToIdx);
			if (match == null)
				continue;
			var term = body.terminatorRow(b);
			var cond = body.operand(term, 0);
			var pos = body.position(term);
			var prev = body.previousRow(term);

			for (phiRow in match.phis) {
				var out = body.output(phiRow);
				var p0 = body.auxInt(phiRow, 0);
				var v0 = body.operand(phiRow, 0);
				var v1 = body.operand(phiRow, 1);
				var trueVal = p0 == match.truePredId ? v0 : v1;
				var falseVal = p0 == match.truePredId ? v1 : v0;

				// Reuse the phi's output value id when defining the Select in `entry`, then remove the phi.
				body.beginRow();
				body.pushOperand(cond);
				body.pushOperand(trueVal);
				body.pushOperand(falseVal);
				var selectRow = body.endRow(IrOpcode.Select, out, 0, pos);
				body.removeRow(match.joinIdx, phiRow);
				body.linkAfter(b, prev, selectRow);
				prev = selectRow;
			}

			body.beginRow();
			var jumpRow = body.endRow(IrOpcode.Jump, IrValueId.of(-1), match.joinId, pos);
			body.linkAfter(b, term, jumpRow);
			body.removeRow(b, term);
			folded++;
			// Update predCount conservatively so subsequent matches don't double-claim removed arms.
			cfg.predCount[match.joinId] = 0;
		}
		if (folded > 0)
			IrUnreachableBlocks.removeBody(body, scratch);
		return folded;
	}
}
