package compiler.ir.passes.cleanup;

import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;

/**
 * Tail-recursion-to-loop elimination on a single `IrBody`:
 *
 * - **Form A (direct tail recursion):** a block ends in `Call(self, args...) -> r; Return(r)` (or `Return` for `Void`)
 *   with no intervening side-effecting or trapping rows.
 * - **Form B (associative integer accumulator tail recursion):** a block ends in
 *   `Call(self, args...) -> r; <chain of I32/I64 Add or Mul>; Return(out)` where every operand combined with `r` is
 *   independent of `r` and has no external uses. Because two's-complement `I32`/`I64` `Add` and `Mul` are strictly
 *   associative and commutative, all tail calls sharing a single op fold into an accumulator `Phi` initialized to the
 *   op's identity (`0` for `Add`, `1` for `Mul`), and every non-tail `Return(v)` returns `op(acc, v)`.
 *
 * Floating-point `Add`/`Mul` are never transformed (not associative). Functions with exception-handling regions
 * (`BeginTry`/`EndTry`/`Catch`/`Rethrow`), mixed `Add`+`Mul` accumulator sites, or an entry block that has `Phi`
 * nodes or incoming edges are skipped.
 */
class IrTailRecursion {
	static inline final VOID_ID = 0;
	static inline final I32_ID = 1;
	static inline final I64_ID = 2;

	/** Fast O(1) pre-filter on a function's opcode summary. */
	public static inline function mayHaveCandidates(fn:IrFunction):Bool
		return fn.mayContain(IrOpcode.Call) && fn.mayContain(IrOpcode.Return);

	/** Fast O(1) pre-filter on a body's opcode summary. */
	public static inline function mayHaveBodyCandidates(body:IrBody):Bool
		return body.mayContain(IrOpcode.Call) && body.mayContain(IrOpcode.Return);

	/**
	 * Read-only check whether `body` contains at least one self-call in tail or accumulator-tail position.
	 * Allocates nothing, so callers can avoid thawing non-tail-recursive bodies.
	 */
	public static function hasCandidate(body:IrBody, fnName:String):Bool {
		if (!mayHaveBodyCandidates(body) || fnName == "" || body.blockCount() < 1)
			return false;
		if (body.mayContain(IrOpcode.BeginTry) || body.mayContain(IrOpcode.EndTry)
			|| body.mayContain(IrOpcode.Catch) || body.mayContain(IrOpcode.Rethrow)
			|| body.mayContain(IrOpcode.Throw)) {
			return false;
		}
		var selfSym = IrSymbol.known(fnName);
		if (selfSym == null)
			return false;
		var selfId = selfSym.id;
		var paramCount = body.argumentCount();
		var resultTypeId = body.result;
		var firstEntry = body.firstRow(0);
		if (firstEntry >= 0 && body.opcode(firstEntry) == IrOpcode.Phi)
			return false;
		var blocks = body.blockCount();
		for (b in 0...blocks) {
			var term = body.terminatorRow(b);
			if (term < 0)
				continue;
			var termOp = body.opcode(term);
			if (termOp != IrOpcode.Return && termOp != IrOpcode.Jump)
				continue;
			if (hasTailCallBefore(body, body.previousRow(term), selfId, paramCount, resultTypeId))
				return true;
		}
		return false;
	}

	/**
	 * Read-only analysis of self tail recursion in `body` (frozen or editable). Returns a rewrite plan only when at
	 * least one sound tail site exists; allocates nothing for non-tail-recursive functions.
	 */
	public static function analyze(body:IrBody, fnName:String):Null<TailRecPlan> {
		if (!mayHaveBodyCandidates(body) || fnName == "")
			return null;
		var blocks = body.blockCount();
		if (blocks < 1)
			return null;
		// Skip any function with exception-handling regions or explicit throws (preserves recursive exception stack traces).
		if (body.mayContain(IrOpcode.BeginTry) || body.mayContain(IrOpcode.EndTry)
			|| body.mayContain(IrOpcode.Catch) || body.mayContain(IrOpcode.Rethrow)
			|| body.mayContain(IrOpcode.Throw)) {
			return null;
		}
		var selfSym = IrSymbol.known(fnName);
		if (selfSym == null)
			return null;
		var selfId = selfSym.id;
		var paramCount = body.argumentCount();
		var resultTypeId = body.result;
		var entryId = body.blockId(0);
		var firstEntry = body.firstRow(0);
		if (firstEntry >= 0 && body.opcode(firstEntry) == IrOpcode.Phi)
			return null;

		var maxBlockId = entryId;
		var sites:Null<Array<TailSite>> = null;
		var accOp:IrOpcode = IrOpcode.Unreachable; // sentinel: none yet
		var hasAccSite = false;

		for (b in 0...blocks) {
			var bid = body.blockId(b);
			if (bid > maxBlockId)
				maxBlockId = bid;
			var term = body.terminatorRow(b);
			if (term < 0)
				continue;
			// Entry block must not have any incoming edges.
			var succs = body.successorCount(term);
			for (s in 0...succs) {
				if (body.successor(term, s) == entryId)
					return null;
			}
			var termOp = body.opcode(term);
			if (termOp != IrOpcode.Return && termOp != IrOpcode.Jump)
				continue;
			var scanStart = body.previousRow(term);
			if (!hasTailCallBefore(body, scanStart, selfId, paramCount, resultTypeId))
				continue;

			var retValOverride = IrValueId.of(-1);
			var viaJumpBlockId = -1;
			var viaJumpPhiRow = -1;
			if (termOp == IrOpcode.Jump) {
				var targetId = body.successor(term, 0);
				if (targetId == bid || targetId == entryId)
					continue;
				var info = matchTrivialReturnBlock(body, targetId, bid, resultTypeId);
				if (info == null)
					continue;
				viaJumpBlockId = targetId;
				viaJumpPhiRow = info.phiRow;
				retValOverride = info.value;
			}

			var site = matchTailSite(body, b, bid, term, scanStart, retValOverride, viaJumpBlockId, viaJumpPhiRow,
				selfId, paramCount, resultTypeId);
			if (site == null)
				continue;
			if (site.isAccumulator) {
				if (hasAccSite && site.accOp != accOp)
					return null; // mixed Add + Mul accumulator sites: bail out
				accOp = site.accOp;
				hasAccSite = true;
			}
			if (sites == null)
				sites = [];
			sites.push(site);
		}

		if (sites == null)
			return null;

		return new TailRecPlan(sites, maxBlockId + 1, entryId, paramCount, resultTypeId, hasAccSite, accOp);
	}

	/** Applies a plan produced by `analyze` to an editable `body`. */
	public static function apply(body:IrBody, plan:TailRecPlan):Void {
		rewrite(body, plan.sites, plan.loopId, plan.entryId, plan.paramCount, plan.resultTypeId, plan.hasAccSite,
			plan.accOp);
	}

	/**
	 * Attempts to rewrite self tail recursion in `body` (for function `fnName`) into a loop header right after the
	 * entry block. Returns `true` if `body` was mutated. Safe to call in parallel from worker threads.
	 */
	public static function runBody(body:IrBody, fnName:String):Bool {
		var plan = analyze(body, fnName);
		if (plan == null)
			return false;
		apply(body, plan);
		return true;
	}

	/** Zero-allocation check whether `scanStart` ends in a direct or accumulator-chain self-call. */
	static function hasTailCallBefore(body:IrBody, scanStart:Int, selfId:Int, paramCount:Int,
			resultTypeId:Int):Bool {
		if (scanStart < 0)
			return false;
		if (resultTypeId == VOID_ID) {
			var cur = scanStart;
			while (cur >= 0 && body.opcode(cur) == IrOpcode.ConstVoid)
				cur = body.previousRow(cur);
			return cur >= 0 && isSelfCall(body, cur, selfId, paramCount, resultTypeId);
		}
		if (isSelfCall(body, scanStart, selfId, paramCount, resultTypeId))
			return true;
		if (resultTypeId != I32_ID && resultTypeId != I64_ID)
			return false;
		var cur = scanStart;
		var hasOp = false;
		while (cur >= 0) {
			var op = body.opcode(cur);
			if (op == IrOpcode.Call)
				return hasOp && isSelfCall(body, cur, selfId, paramCount, resultTypeId);
			if (op == IrOpcode.Add || op == IrOpcode.Mul) {
				hasOp = true;
				cur = body.previousRow(cur);
				continue;
			}
			if (op == IrOpcode.ConstInt || op == IrOpcode.ConstInt64) {
				cur = body.previousRow(cur);
				continue;
			}
			return false;
		}
		return false;
	}

	static function matchTrivialReturnBlock(body:IrBody, targetId:Int, fromBlockId:Int,
			resultTypeId:Int):Null<{
				phiRow:Int,
				value:IrValueId
			}> {
		var idx = body.blockIndex(targetId);
		if (idx <= 0)
			return null;
		var term = body.terminatorRow(idx);
		if (term < 0 || body.opcode(term) != IrOpcode.Return)
			return null;
		var first = body.firstRow(idx);
		if (first == term) {
			if (resultTypeId == VOID_ID)
				return {phiRow: -1, value: IrValueId.of(-1)};
			if (body.operandCount(term) != 1)
				return null;
			return {phiRow: -1, value: body.operand(term, 0)};
		}
		if (body.opcode(first) != IrOpcode.Phi || body.nextRow(first) != term)
			return null;
		if (resultTypeId == VOID_ID || body.operandCount(term) != 1)
			return null;
		var phiOut = body.output(first);
		if (body.operand(term, 0) != phiOut)
			return null;
		var count = body.operandCount(first);
		for (i in 0...count) {
			if (body.auxInt(first, i) == fromBlockId)
				return {phiRow: first, value: body.operand(first, i)};
		}
		return null;
	}

	static function matchTailSite(body:IrBody, blockIndex:Int, blockId:Int, retRow:Int, scanStart:Int,
			retValOverride:IrValueId, viaJumpBlockId:Int, viaJumpPhiRow:Int, selfId:Int, paramCount:Int,
			resultTypeId:Int):Null<TailSite> {
		var isVoid = resultTypeId == VOID_ID;
		var viaJump = viaJumpBlockId >= 0;
		var retOps = viaJump ? (isVoid ? 0 : 1) : body.operandCount(retRow);

		// Walk backwards from retRow looking for the candidate self-call row in the same block.
		var prev = scanStart;
		if (prev < 0)
			return null;

		// Form A: direct Void tail call (optionally with ConstVoid between Call and Return).
		if (isVoid) {
			var between:Array<Int> = [];
			var cur = prev;
			while (cur >= 0 && body.opcode(cur) == IrOpcode.ConstVoid) {
				between.push(cur);
				cur = body.previousRow(cur);
			}
			if (cur < 0 || !isSelfCall(body, cur, selfId, paramCount, resultTypeId))
				return null;
			if (!viaJump && retOps == 1) {
				var retVal = body.operand(retRow, 0);
				if (body.definingRow(retVal) < 0 || body.opcode(body.definingRow(retVal)) != IrOpcode.ConstVoid)
					return null;
			} else if (!viaJump && retOps != 0) {
				return null;
			}
			for (r in between) {
				if (hasExternalUse(body, body.output(r), between, retRow, viaJumpPhiRow))
					return null;
			}
			return makeSite(body, blockIndex, blockId, cur, retRow, between, false, IrOpcode.Unreachable, [],
				viaJumpBlockId, viaJumpPhiRow);
		}

		// Non-void Return must have exactly 1 operand.
		if (retOps != 1)
			return null;
		var retVal = viaJump ? retValOverride : body.operand(retRow, 0);

		// Form A: direct non-void tail call `Call(self, args...) -> r; Return(r)` (or `Jump(retBlock(r))`).
		if (isSelfCall(body, prev, selfId, paramCount, resultTypeId) && body.output(prev) == retVal) {
			return makeSite(body, blockIndex, blockId, prev, retRow, [], false, IrOpcode.Unreachable, [],
				viaJumpBlockId, viaJumpPhiRow);
		}

		// Form B: associative integer accumulator tail call (`I32` or `I64`, `Add` or `Mul`).
		if (resultTypeId != I32_ID && resultTypeId != I64_ID)
			return null;

		var between:Array<Int> = [];
		var candidateOp:IrOpcode = IrOpcode.Unreachable;
		var cur = prev;
		while (cur >= 0) {
			var op = body.opcode(cur);
			if (op == IrOpcode.Call)
				break;
			if (op == IrOpcode.ConstInt || op == IrOpcode.ConstInt64) {
				// Pure integer constant emitted inline in the accumulator expression (e.g. `1 + (l + r)`).
				// Keep it in place so the accumulator op inserted before `retRow` can read it.
				cur = body.previousRow(cur);
				continue;
			}
			if (op != IrOpcode.Add && op != IrOpcode.Mul)
				return null;
			if (candidateOp == IrOpcode.Unreachable)
				candidateOp = op;
			else if (op != candidateOp)
				return null;
			if (body.valueTypeId(body.output(cur)) != resultTypeId)
				return null;
			if (body.operandCount(cur) != 2)
				return null;
			if (body.valueTypeId(body.operand(cur, 0)) != resultTypeId
				|| body.valueTypeId(body.operand(cur, 1)) != resultTypeId) {
				return null;
			}
			between.push(cur);
			cur = body.previousRow(cur);
		}
		if (cur < 0 || between.length == 0 || !isSelfCall(body, cur, selfId, paramCount, resultTypeId))
			return null;

		var callOut = body.output(cur);
		if (!callOut.exists())
			return null;

		// Walk backwards from retVal through `between` to callOut, collecting the independent accumulator terms.
		var used:Array<Bool> = [];
		used.resize(between.length);
		var usedCount = 0;
		var terms:Array<IrValueId> = [];
		var target = retVal;
		while (target != callOut) {
			var found = -1;
			for (i in 0...between.length) {
				if (!used[i] && body.output(between[i]) == target) {
					found = i;
					break;
				}
			}
			if (found < 0)
				return null;
			used[found] = true;
			usedCount++;
			var chainRow = between[found];
			var lhs = body.operand(chainRow, 0);
			var rhs = body.operand(chainRow, 1);
			var lhsChain = lhs == callOut || isChainOutput(body, between, lhs);
			var rhsChain = rhs == callOut || isChainOutput(body, between, rhs);
			if (lhsChain == rhsChain)
				return null; // either both depend on callOut (nonlinear) or neither does
			if (lhsChain) {
				terms.push(rhs);
				target = lhs;
			} else {
				terms.push(lhs);
				target = rhs;
			}
		}
		if (usedCount != between.length)
			return null;

		// Ensure neither callOut nor any chain row output escapes outside `between`, `retRow`, or the target return Phi.
		if (hasExternalUse(body, callOut, between, retRow, viaJumpPhiRow))
			return null;
		for (r in between) {
			if (hasExternalUse(body, body.output(r), between, retRow, viaJumpPhiRow))
				return null;
		}
		return makeSite(body, blockIndex, blockId, cur, retRow, between, true, candidateOp, terms, viaJumpBlockId,
			viaJumpPhiRow);
	}

	static inline function isSelfCall(body:IrBody, row:Int, selfId:Int, paramCount:Int, resultTypeId:Int):Bool {
		if (body.opcode(row) != IrOpcode.Call)
			return false;
		if (body.symbol(row).id != selfId)
			return false;
		if (body.operandCount(row) != paramCount)
			return false;
		if (resultTypeId != VOID_ID) {
			var out = body.output(row);
			if (!out.exists() || body.valueTypeId(out) != resultTypeId)
				return false;
		}
		return true;
	}

	static function isChainOutput(body:IrBody, between:Array<Int>, value:IrValueId):Bool {
		for (r in between) {
			if (body.output(r) == value)
				return true;
		}
		return false;
	}

	static function hasExternalUse(body:IrBody, value:IrValueId, between:Array<Int>, retRow:Int,
			viaJumpPhiRow:Int):Bool {
		if (!value.exists())
			return false;
		var blocks = body.blockCount();
		for (b in 0...blocks) {
			var row = body.firstRow(b);
			while (row >= 0) {
				if (row != retRow && row != viaJumpPhiRow && !containsRow(between, row)) {
					var ops = body.operandCount(row);
					for (i in 0...ops) {
						if (body.operand(row, i) == value)
							return true;
					}
				}
				row = body.nextRow(row);
			}
		}
		return false;
	}

	static function containsRow(rows:Array<Int>, target:Int):Bool {
		for (r in rows) {
			if (r == target)
				return true;
		}
		return false;
	}

	static function makeSite(body:IrBody, origBlockIndex:Int, blockId:Int, callRow:Int, retRow:Int,
			between:Array<Int>, isAcc:Bool, accOp:IrOpcode, terms:Array<IrValueId>, viaJumpBlockId:Int,
			viaJumpPhiRow:Int):TailSite {
		var argc = body.operandCount(callRow);
		var args:Array<IrValueId> = [];
		for (i in 0...argc)
			args.push(body.operand(callRow, i));
		return new TailSite(origBlockIndex, blockId, callRow, retRow, body.position(callRow), between, args, isAcc,
			accOp, terms, viaJumpBlockId, viaJumpPhiRow);
	}

	static function rewrite(body:IrBody, sites:Array<TailSite>, loopId:Int, entryId:Int, paramCount:Int,
			resultTypeId:Int, hasAccSite:Bool, accOp:IrOpcode):Void {
		// Snapshot original parameter value IDs before mutating.
		var paramValues:Array<IrValueId> = [];
		for (p in 0...paramCount)
			paramValues.push(body.argument(p));

		// Map each tail site's original block index to its post-insertion block index.
		// Because block 1 is inserted right after entry (index 0), original block 0 moves into block 1,
		// and every original block b >= 1 shifts to b + 1.
		for (site in sites) {
			if (site.origBlockIndex == 0) {
				site.blockIndex = 1;
				site.blockId = loopId;
			} else {
				site.blockIndex = site.origBlockIndex + 1;
			}
		}

		// 1. Insert the new loop header block at index 1 and move entry's instructions into it.
		body.addBlock(1, loopId);
		var firstEntry = body.firstRow(0);
		if (firstEntry >= 0)
			body.moveTail(0, firstEntry, 1);

		// 2. Redirect existing Phis in blocks 2..end that referenced entryId so they reference loopId.
		var totalBlocks = body.blockCount();
		for (b in 2...totalBlocks) {
			var row = body.firstRow(b);
			while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
				var count = body.operandCount(row);
				for (i in 0...count) {
					if (body.auxInt(row, i) == entryId)
						body.setAuxInt(row, i, loopId);
				}
				row = body.nextRow(row);
			}
		}

		// 3. Populate the entry preheader block 0: optional accumulator identity + Jump(loopId).
		var pos = IrPosition.generated("tail-recursion");
		var accInit = IrValueId.of(-1);
		if (hasAccSite) {
			var identity = accOp == IrOpcode.Add ? 0 : 1;
			accInit = body.newValue("trmc_init", resultTypeId);
			body.beginRow();
			var initRow = body.endRow(IrOpcode.ConstInt, accInit, identity, pos);
			body.linkAfter(0, -1, initRow);
		}
		body.beginRow();
		var entryJump = body.endRow(IrOpcode.Jump, IrValueId.of(-1), loopId, pos);
		body.linkAfter(0, body.lastRow(0), entryJump);

		// 4. Create parameter Phi value IDs (before rewriting uses, so self-referential tail args map cleanly).
		var paramPhis:Array<IrValueId> = [];
		for (p in 0...paramCount) {
			var orig = paramValues[p];
			paramPhis.push(body.newValue(body.valueName(orig), body.valueTypeId(orig)));
		}

		// 5. Rewrite all uses of original parameter values in blocks 1..end to their loop-header Phi.
		if (paramCount > 0) {
			for (b in 1...totalBlocks) {
				var row = body.firstRow(b);
				while (row >= 0) {
					var ops = body.operandCount(row);
					for (i in 0...ops) {
						var v = body.operand(row, i);
						var mapped = mapParam(v, paramValues, paramPhis);
						if (mapped != v)
							body.setOperand(row, i, mapped);
					}
					row = body.nextRow(row);
				}
			}
		}

		// 6. Link parameter Phis at the very start of loopHeader (block 1).
		var lastPhiRow = -1;
		for (p in 0...paramCount) {
			body.beginRow();
			body.pushOperand(paramValues[p]);
			var aux = body.pushInt(entryId);
			for (site in sites) {
				body.pushOperand(mapParam(site.args[p], paramValues, paramPhis));
				body.pushInt(site.blockId);
			}
			var phiRow = body.endRow(IrOpcode.Phi, paramPhis[p], aux, pos);
			body.linkAfter(1, lastPhiRow, phiRow);
			lastPhiRow = phiRow;
		}

		// 7. Handle accumulator Phi and non-tail Returns for Form B.
		if (hasAccSite) {
			var accPhiVal = body.newValue("trmc_acc", resultTypeId);
			var tailNextAcc:Array<IrValueId> = [];
			for (site in sites) {
				var curAcc = accPhiVal;
				if (site.isAccumulator) {
					for (term in site.accTerms) {
						var mappedTerm = mapParam(term, paramValues, paramPhis);
						var nextAcc = body.newValue("trmc_acc", resultTypeId);
						body.beginRow();
						body.pushOperand(curAcc);
						body.pushOperand(mappedTerm);
						var opRow = body.endRow(accOp, nextAcc, 0, site.position);
						body.linkBefore(site.blockIndex, site.retRow, opRow);
						curAcc = nextAcc;
					}
				}
				tailNextAcc.push(curAcc);
			}

			body.beginRow();
			body.pushOperand(accInit);
			var accAux = body.pushInt(entryId);
			for (i in 0...sites.length) {
				body.pushOperand(tailNextAcc[i]);
				body.pushInt(sites[i].blockId);
			}
			var accPhiRow = body.endRow(IrOpcode.Phi, accPhiVal, accAux, pos);
			body.linkAfter(1, lastPhiRow, accPhiRow);

			// Rewrite every non-tail Return(v) to Return(op(accPhi, v)).
			for (b in 1...totalBlocks) {
				var term = body.terminatorRow(b);
				if (term < 0 || body.opcode(term) != IrOpcode.Return || isTailRetRow(sites, term))
					continue;
				var origRet = body.operand(term, 0);
				var combined = body.newValue("trmc_ret", resultTypeId);
				body.beginRow();
				body.pushOperand(accPhiVal);
				body.pushOperand(origRet);
				var combineRow = body.endRow(accOp, combined, 0, body.position(term));
				body.linkBefore(b, term, combineRow);
				body.setOperand(term, 0, combined);
			}
		}

		// 8. Remove each tail site's Call, intermediate chain rows, and Return/Jump, replacing with Jump(loopId).
		// Also detach removed edges from any trivial return-block Phi that a tail site previously jumped to.
		for (site in sites) {
			var b = site.blockIndex;
			if (site.viaJumpPhiRow >= 0) {
				var count = body.operandCount(site.viaJumpPhiRow);
				for (i in 0...count) {
					if (body.auxInt(site.viaJumpPhiRow, i) == site.blockId) {
						body.removePhiInput(site.viaJumpPhiRow, i);
						break;
					}
				}
			}
			body.removeRow(b, site.callRow);
			for (r in site.between)
				body.removeRow(b, r);
			body.removeRow(b, site.retRow);
			body.beginRow();
			var backJump = body.endRow(IrOpcode.Jump, IrValueId.of(-1), loopId, site.position);
			body.linkAfter(b, body.lastRow(b), backJump);
		}
		// Remove any trivial return block whose Phi became empty (all predecessors turned into back-edges).
		for (site in sites) {
			if (site.viaJumpBlockId >= 0 && site.viaJumpPhiRow >= 0
				&& body.operandCount(site.viaJumpPhiRow) == 0) {
				var idx = body.blockIndex(site.viaJumpBlockId);
				if (idx >= 2)
					body.removeBlock(idx);
			}
		}
	}

	static inline function mapParam(value:IrValueId, paramValues:Array<IrValueId>,
			paramPhis:Array<IrValueId>):IrValueId {
		for (i in 0...paramValues.length) {
			if (paramValues[i] == value)
				return paramPhis[i];
		}
		return value;
	}

	static function isTailRetRow(sites:Array<TailSite>, row:Int):Bool {
		for (s in sites) {
			if (s.retRow == row)
				return true;
		}
		return false;
	}
}

final class TailRecPlan {
	public final sites:Array<TailSite>;
	public final loopId:Int;
	public final entryId:Int;
	public final paramCount:Int;
	public final resultTypeId:Int;
	public final hasAccSite:Bool;
	public final accOp:IrOpcode;

	public function new(sites:Array<TailSite>, loopId:Int, entryId:Int, paramCount:Int, resultTypeId:Int,
			hasAccSite:Bool, accOp:IrOpcode) {
		this.sites = sites;
		this.loopId = loopId;
		this.entryId = entryId;
		this.paramCount = paramCount;
		this.resultTypeId = resultTypeId;
		this.hasAccSite = hasAccSite;
		this.accOp = accOp;
	}
}

private final class TailSite {
	public final origBlockIndex:Int;
	public var blockIndex:Int;
	public var blockId:Int;
	public final callRow:Int;
	public final retRow:Int;
	public final position:IrPosition;
	public final between:Array<Int>;
	public final args:Array<IrValueId>;
	public final isAccumulator:Bool;
	public final accOp:IrOpcode;
	public final accTerms:Array<IrValueId>;
	public final viaJumpBlockId:Int;
	public final viaJumpPhiRow:Int;

	public function new(origBlockIndex:Int, blockId:Int, callRow:Int, retRow:Int, position:IrPosition,
			between:Array<Int>, args:Array<IrValueId>, isAccumulator:Bool, accOp:IrOpcode,
			accTerms:Array<IrValueId>, viaJumpBlockId:Int, viaJumpPhiRow:Int) {
		this.origBlockIndex = origBlockIndex;
		this.blockIndex = origBlockIndex;
		this.blockId = blockId;
		this.callRow = callRow;
		this.retRow = retRow;
		this.position = position;
		this.between = between;
		this.args = args;
		this.isAccumulator = isAccumulator;
		this.accOp = accOp;
		this.accTerms = accTerms;
		this.viaJumpBlockId = viaJumpBlockId;
		this.viaJumpPhiRow = viaJumpPhiRow;
	}
}
