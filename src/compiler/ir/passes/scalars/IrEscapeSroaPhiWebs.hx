package compiler.ir.passes.scalars;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrPosition;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrExactValues;
import compiler.ir.passes.scalars.IrEscapeSroa.IrBodyEscapeSroa;

/**
 * Phi-web discovery, verification, and folding helpers for `IrBodyEscapeSroa`:
 * null-check-only and read-only local `NewObject` phis, exact object phi webs (loops included),
 * and immutable `MakeEnum` phi webs.
 */
@:allow(compiler.ir.passes.scalars.IrEscapeSroa)
@:allow(compiler.ir.passes.scalars.IrBodyEscapeSroa)
class IrEscapeSroaPhiWebs {
	/**
	 * Finds `Phi` rows whose inputs are all `ConstNull` or provably non-null candidate allocations (with at least one
	 * candidate allocation) and whose uses are only `Equal(..., ConstNull)` (any kind) or read-only `FieldGet` /
	 * `$receiver:check` on same-class single-block `NewObject`s (with dominating null-guard if `ConstNull` is present).
	 */
	static function findNullCheckPhis(s:IrBodyEscapeSroa):Int {
		var body = s.requireBody();
		s.nullPhiRows.truncate(0);
		s.nullPhiBlocks.truncate(0);
		s.nullPhiValues.truncate(0);
		s.nullPhiValid.truncate(0);
		s.nullPhiHasNull.truncate(0);
		s.nullPhiHasFieldGet.truncate(0);
		s.nullPhiHasCheck.truncate(0);
		s.nullPhiHasEqualNull.truncate(0);
		s.nullPhiObjType.truncate(0);
		if (!body.mayContain(IrOpcode.Phi))
			return 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
				var out = body.output(row), count = body.operandCount(row);
				if (out.exists() && count > 0) {
					var allKnown = true,
						hasCand = false,
						hasNull = false,
						objType:Null<String> = null,
						sameObj = true;
					for (i in 0...count) {
						var inp = body.resolve(body.operand(row, i));
						if (IrBodyEscapeSroa.isNullConst(body, inp)) {
							hasNull = true;
							continue;
						}
						var c = s.lookupCandidate(inp);
						if (c >= 0) {
							hasCand = true;
							if (s.candKinds[c] != IrBodyEscapeSroa.KIND_OBJECT) {
								sameObj = false;
							} else if (objType == null) {
								objType = s.candTypes[c];
							} else if (objType != s.candTypes[c]) {
								sameObj = false;
							}
							continue;
						}
						allKnown = false;
						break;
					}
					if (allKnown && hasCand) {
						s.nullPhiRows.push(row);
						s.nullPhiBlocks.push(block);
						s.nullPhiValues.push(out);
						s.nullPhiValid.push(true);
						s.nullPhiHasNull.push(hasNull);
						s.nullPhiHasFieldGet.push(false);
						s.nullPhiHasCheck.push(false);
						s.nullPhiHasEqualNull.push(false);
						s.nullPhiObjType.push(sameObj && objType != null ? objType : "");
					}
				}
				row = body.nextRow(row);
			}
		}
		if (s.nullPhiRows.length == 0)
			return 0;
		if (s.preserveBindings) {
			for (index in 0...body.bindingCount()) {
				var val = body.resolve(body.bindingValue(index));
				for (p in 0...s.nullPhiValues.length)
					if (s.nullPhiValues[p] == val)
						s.nullPhiValid[p] = false;
			}
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row), count = body.operandCount(row);
				for (opIdx in 0...count) {
					var op = body.resolve(body.operand(row, opIdx));
					for (p in 0...s.nullPhiValues.length) {
						if (!s.nullPhiValid[p] || s.nullPhiValues[p] != op)
							continue;
						if (opcode == IrOpcode.Equal && IrBodyEscapeSroa.isNullComparison(body, row, opIdx)) {
							s.nullPhiHasEqualNull[p] = true;
						} else if (opcode == IrOpcode.FieldGet && opIdx == 0 && !s.nullPhiObjType[p].isEmpty()) {
							s.nullPhiHasFieldGet[p] = true;
						} else if (opcode == IrOpcode.NullCheck && count == 1
							&& opIdx == 0 && !s.nullPhiObjType[p].isEmpty()) {
							s.nullPhiHasCheck[p] = true;
						} else {
							s.nullPhiValid[p] = false;
						}
					}
				}
				row = body.nextRow(row);
			}
		}
		var valid = 0;
		for (p in 0...s.nullPhiValid.length) {
			if (!s.nullPhiValid[p])
				continue;
			if ((s.nullPhiHasFieldGet[p] || s.nullPhiHasCheck[p]) && !verifyObjectPhi(s, p)) {
				s.nullPhiValid[p] = false;
				continue;
			}
			valid++;
		}
		return valid;
	}

	/**
	 * Verifies that a read-only local `NewObject` `Phi` is 100% sound to scalarize: supported fields, unused
	 * `$receiver:check`, single-block-only non-escaping `NewObject` inputs, and dominating non-null guard when
	 * `ConstNull` is one of the inputs.
	 */
	static function verifyObjectPhi(s:IrBodyEscapeSroa, p:Int):Bool {
		var body = s.requireBody(),
			phiRow = s.nullPhiRows[p],
			phiVal = IrValueId.of(s.nullPhiValues[p]);
		if (!s.collectFields(s.nullPhiObjType[p]))
			return false;
		if (s.nullPhiHasCheck[p] && !s.usedValuesReady) {
			s.markUsedValues();
			s.usedValuesReady = true;
		}
		// Verify all non-null inputs are single-block-only outside `phiRow`.
		var count = body.operandCount(phiRow);
		for (i in 0...count) {
			var inp = body.resolve(body.operand(phiRow, i));
			if (IrBodyEscapeSroa.isNullConst(body, inp))
				continue;
			var c = s.lookupCandidate(inp);
			if (c < 0 || s.candKinds[c] != IrBodyEscapeSroa.KIND_OBJECT)
				return false;
			if (!isSingleBlockExceptPhi(s, c, phiRow))
				return false;
		}
		// Find dominating non-null guard block if `ConstNull` is an input.
		var nonNullBlockId = -1;
		if (s.nullPhiHasNull[p]) {
			nonNullBlockId = findDominatingNonNullBlock(s, phiVal);
			if (nonNullBlockId < 0)
				return false;
		}
		var graph:Null<IrBodyGraph> = nonNullBlockId >= 0 ? s.prepareGraph() : null;
		for (block in 0...body.blockCount()) {
			var id = body.blockId(block), row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode == IrOpcode.FieldGet && body.resolve(body.operand(row, 0)) == phiVal) {
					if (s.fieldIndex(body.aux(row)) < 0)
						return false;
					if (nonNullBlockId >= 0
						&& (graph == null || !graph.contains(id) || !graph.isReachable(id)
						|| !s.dominates(nonNullBlockId, id)))
						return false;
				} else if (opcode == IrOpcode.NullCheck && body.operandCount(row) == 1
					&& body.resolve(body.operand(row, 0)) == phiVal) {
					var out = body.output(row);
					if (out.exists() && s.usedValues.has(out))
						return false;
					if (nonNullBlockId >= 0
						&& (graph == null || !graph.contains(id) || !graph.isReachable(id)
						|| !s.dominates(nonNullBlockId, id)))
						return false;
				}
				row = body.nextRow(row);
			}
		}
		return true;
	}

	/**
	 * Returns true iff object candidate `c` (and any of its cast aliases) has all its uses in `candBlocks[c]`
	 * (non-escaping field/check/null-cmp/cast uses after its def) except for `allowedPhiRow` and the phis of the object web
	 * `allowedWeb` (`findObjectPhiWebs`), when not -1.
	 */
	static function isSingleBlockExceptPhi(s:IrBodyEscapeSroa, c:Int, allowedPhiRow:Int, allowedWeb:Int = -1):Bool {
		var body = s.requireBody(), home = s.candBlocks[c];
		if (s.preserveBindings) {
			for (index in 0...body.bindingCount())
				if (s.lookupCandidate(body.resolve(body.bindingValue(index))) == c)
					return false;
		}
		for (block in 0...body.blockCount()) {
			var seenDef = false;
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row), count = body.operandCount(row);
				for (opIdx in 0...count) {
					var op = body.resolve(body.operand(row, opIdx));
					if (s.lookupCandidate(op) != c)
						continue;
					if (row == allowedPhiRow)
						continue;
					if (allowedWeb >= 0 && opcode == IrOpcode.Phi && objWebOf(s, body.output(row)) == allowedWeb)
						continue;
					if (block != home || !seenDef)
						return false;
					switch opcode {
						case IrOpcode.FieldGet if (opIdx == 0 && s.fieldIndex(body.aux(row)) >= 0):
						case IrOpcode.FieldSet if (opIdx == 0 && s.fieldIndex(body.aux(row)) >= 0
							&& !(count >= 2 && s.lookupCandidate(body.resolve(body.operand(row, 1))) == c)):
						case IrOpcode.NullCheck if (count == 1 && opIdx == 0):
							if (!s.usedValuesReady) {
								s.markUsedValues();
								s.usedValuesReady = true;
							}
							var out = body.output(row);
							if (out.exists() && s.usedValues.has(out))
								return false;
						case IrOpcode.Equal if (IrBodyEscapeSroa.isNullComparison(body, row, opIdx)):
						case IrOpcode.Upcast, IrOpcode.ExactCast if (count == 1 && opIdx == 0
							&& body.output(row).exists() && s.lookupCandidate(body.output(row)) == c):
						default:
							return false;
					}
				}
				if (block == home && row == s.candRows[c])
					seenDef = true;
				row = body.nextRow(row);
			}
		}
		return true;
	}

	/**
	 * Finds a single-predecessor block ID where `phiVal` is provably non-null via a `Branch` on `Equal(phiVal, ConstNull)`
	 * (or its negation via `BitXor(..., true)` / `Equal(..., false)`). Returns -1 if none exists.
	 */
	static function findDominatingNonNullBlock(s:IrBodyEscapeSroa, phiVal:IrValueId):Int {
		var body = s.requireBody(), graph = s.prepareGraph();
		for (block in 0...body.blockCount()) {
			var term = body.terminatorRow(block);
			if (term < 0 || body.opcode(term) != IrOpcode.Branch || body.operandCount(term) < 1)
				continue;
			var cond = body.resolve(body.operand(term, 0));
			var cdef = body.definingRow(cond);
			if (cdef < 0)
				continue;
			var target = -1;
			var cop = body.opcode(cdef);
			if (cop == IrOpcode.Equal && body.operandCount(cdef) == 2) {
				var o0 = body.resolve(body.operand(cdef, 0)), o1 = body.resolve(body.operand(cdef, 1));
				if ((o0 == phiVal && IrBodyEscapeSroa.isNullConst(body, o1))
					|| (o1 == phiVal && IrBodyEscapeSroa.isNullConst(body, o0))) {
					// Branch(phi == null, trueTarget, falseTarget): falseTarget is non-null!
					target = body.auxInt(term, 1);
				} else {
					// Check Equal(eqVal, ConstBool(false)) -> trueTarget is non-null.
					var inner = isBoolConst(body, o0, 0) ? o1 : (isBoolConst(body, o1, 0) ? o0 : IrValueId.of(-1));
					if (inner.exists() && isEqualToNullOf(body, inner, phiVal))
						target = body.auxInt(term, 0);
				}
			} else if (cop == IrOpcode.BitXor && body.operandCount(cdef) == 2) {
				var o0 = body.resolve(body.operand(cdef, 0)), o1 = body.resolve(body.operand(cdef, 1));
				var inner = isBoolConst(body, o0, 1) ? o1 : (isBoolConst(body, o1, 1) ? o0 : IrValueId.of(-1));
				if (inner.exists() && isEqualToNullOf(body, inner, phiVal))
					target = body.auxInt(term, 0);
			}
			if (target >= 0 && graph.contains(target) && graph.isReachable(target)
				&& graph.predecessorCount(target) == 1)
				return target;
		}
		return -1;
	}

	static inline function isBoolConst(body:IrBody, value:IrValueId, expected:Int):Bool {
		var def = body.definingRow(value);
		return def >= 0 && body.opcode(def) == IrOpcode.ConstBool && body.aux(def) == expected;
	}

	static inline function isEqualToNullOf(body:IrBody, eqVal:IrValueId, target:IrValueId):Bool {
		var def = body.definingRow(eqVal);
		if (def < 0 || body.opcode(def) != IrOpcode.Equal || body.operandCount(def) != 2)
			return false;
		var o0 = body.resolve(body.operand(def, 0)), o1 = body.resolve(body.operand(def, 1));
		return (o0 == target && IrBodyEscapeSroa.isNullConst(body, o1))
			|| (o1 == target && IrBodyEscapeSroa.isNullConst(body, o0));
	}

	/**
	 * Replaces every qualifying local `Phi` with scalar `Phi`s (`Bool` `isNull` and/or read object fields), freeing
	 * its input allocations for SRoA on the next fixpoint round.
	 */
	static function foldNullCheckPhis(s:IrBodyEscapeSroa):Int {
		if (findNullCheckPhis(s) == 0)
			return 0;
		var body = s.requireBody();
		var trueVal = -1, falseVal = -1, entryAfter = -1;
		var entryRow = body.firstRow(0);
		while (entryRow >= 0 && body.opcode(entryRow) == IrOpcode.Phi) {
			entryAfter = entryRow;
			entryRow = body.nextRow(entryRow);
		}
		var folded = 0;
		for (p in 0...s.nullPhiRows.length) {
			if (!s.nullPhiValid[p])
				continue;
			var phiBlock = s.nullPhiBlocks[p],
				phiRow = s.nullPhiRows[p],
				phiVal = IrValueId.of(s.nullPhiValues[p]),
				count = body.operandCount(phiRow),
				provenance = body.position(phiRow),
				phiName = body.valueName(phiVal);
			if (s.nullPhiHasFieldGet[p]) {
				if (!s.collectFields(s.nullPhiObjType[p]))
					continue;
				var fieldCount = s.fields.length;
				IrPassScratch.filledBools(s.fieldRead, fieldCount, false);
				for (block in 0...body.blockCount()) {
					var row = body.firstRow(block);
					while (row >= 0) {
						if (body.opcode(row) == IrOpcode.FieldGet && body.resolve(body.operand(row, 0)) == phiVal) {
							var f = s.fieldIndex(body.aux(row));
							if (f >= 0)
								s.fieldRead[f] = true;
						}
						row = body.nextRow(row);
					}
				}
				// Compute final field values for each incoming operand of `phiRow`.
				var inputFieldVals:Array<Int> = [];
				inputFieldVals.resize(count * fieldCount);
				for (i in 0...inputFieldVals.length)
					inputFieldVals[i] = -1;
				for (i in 0...count) {
					var inp = body.resolve(body.operand(phiRow, i));
					if (IrBodyEscapeSroa.isNullConst(body, inp))
						continue;
					var c = s.lookupCandidate(inp), home = s.candBlocks[c];
					var row = body.nextRow(s.candRows[c]);
					while (row >= 0) {
						if (body.opcode(row) == IrOpcode.FieldSet
							&& s.isObjectAlias(c, body.resolve(body.operand(row, 0)))) {
							var f = s.requiredField(body.aux(row));
							if (s.fieldRead[f]) {
								var val = s.normalizeStore(home, row, body.resolve(body.operand(row, 1)), s.fields[f]);
								inputFieldVals[i * fieldCount + f] = val;
							}
						}
						row = body.nextRow(row);
					}
				}
				IrPassScratch.filledInts(s.zeros, fieldCount, -1);
				s.zeroBlock = 0;
				s.zeroAnchor = entryAfter;
				var fieldPhiIds:Array<Int> = [];
				fieldPhiIds.resize(fieldCount);
				for (f in 0...fieldCount) {
					fieldPhiIds[f] = -1;
					if (!s.fieldRead[f])
						continue;
					var field = s.fields[f];
					// Ensure default zero constant exists in entry block before building Phi row.
					for (i in 0...count)
						if (inputFieldVals[i * fieldCount + f] < 0)
							inputFieldVals[i * fieldCount + f] = s.zeroFor(f, field, phiName, provenance);
					var fPhi = body.newValue(phiName + "." + field.name,
						body.typeId(IrTypeTools.valueType(field.type)));
					body.beginRow();
					for (i in 0...count)
						body.pushOperand(IrValueId.of(inputFieldVals[i * fieldCount + f]));
					var start = 0;
					for (i in 0...count) {
						var at = body.pushInt(body.auxInt(phiRow, i));
						if (i == 0)
							start = at;
					}
					var fPhiRow = body.endRow(IrOpcode.Phi, fPhi, start, provenance);
					body.linkBefore(phiBlock, phiRow, fPhiRow);
					fieldPhiIds[f] = fPhi;
				}
				entryAfter = s.zeroAnchor;
				for (block in 0...body.blockCount()) {
					var row = body.firstRow(block);
					while (row >= 0) {
						var next = body.nextRow(row);
						if (body.opcode(row) == IrOpcode.FieldGet && body.resolve(body.operand(row, 0)) == phiVal) {
							var f = s.requiredField(body.aux(row));
							body.alias(body.output(row), IrValueId.of(fieldPhiIds[f]));
							body.removeRow(block, row);
						}
						row = next;
					}
				}
			}
			if (s.nullPhiHasCheck[p]) {
				for (block in 0...body.blockCount()) {
					var row = body.firstRow(block);
					while (row >= 0) {
						var next = body.nextRow(row);
						if (body.opcode(row) == IrOpcode.NullCheck
							&& body.operandCount(row) == 1 && body.resolve(body.operand(row, 0)) == phiVal)
							body.removeRow(block, row);
						row = next;
					}
				}
			}
			if (s.nullPhiHasEqualNull[p]) {
				var needsTrue = false, needsFalse = false;
				for (i in 0...count)
					if (IrBodyEscapeSroa.isNullConst(body, body.resolve(body.operand(phiRow, i))))
						needsTrue = true;
					else
						needsFalse = true;
				if (needsTrue && trueVal < 0) {
					trueVal = body.newValue("$sroa.null", body.typeId(Bool));
					body.beginRow();
					var r = body.endRow(IrOpcode.ConstBool, IrValueId.of(trueVal), 1, provenance);
					body.linkAfter(0, entryAfter, r);
					entryAfter = r;
				}
				if (needsFalse && falseVal < 0) {
					falseVal = body.newValue("$sroa.nonnull", body.typeId(Bool));
					body.beginRow();
					var r = body.endRow(IrOpcode.ConstBool, IrValueId.of(falseVal), 0, provenance);
					body.linkAfter(0, entryAfter, r);
					entryAfter = r;
				}
				var boolPhi = body.newValue(phiName + ".isNull", body.typeId(Bool));
				body.beginRow();
				for (i in 0...count) {
					var inp = body.resolve(body.operand(phiRow, i));
					body.pushOperand(IrValueId.of(IrBodyEscapeSroa.isNullConst(body, inp) ? trueVal : falseVal));
				}
				var start = 0;
				for (i in 0...count) {
					var at = body.pushInt(body.auxInt(phiRow, i));
					if (i == 0)
						start = at;
				}
				var newPhiRow = body.endRow(IrOpcode.Phi, boolPhi, start, provenance);
				body.linkBefore(phiBlock, phiRow, newPhiRow);
				for (block in 0...body.blockCount()) {
					var row = body.firstRow(block);
					while (row >= 0) {
						var next = body.nextRow(row);
						if (body.opcode(row) == IrOpcode.Equal && body.operandCount(row) == 2) {
							var o0 = body.resolve(body.operand(row, 0)), o1 = body.resolve(body.operand(row, 1));
							if ((o0 == phiVal && IrBodyEscapeSroa.isNullConst(body, o1))
								|| (o1 == phiVal && IrBodyEscapeSroa.isNullConst(body, o0))) {
								body.alias(body.output(row), boolPhi);
								body.removeRow(block, row);
							}
						}
						row = next;
					}
				}
			}
			body.removeRow(phiBlock, phiRow);
			s.pruneBindingsFor(phiVal, -1);
			folded++;
		}
		return folded;
	}

	/**
	 * Finds object phi webs to fold: exact phis that read each other (`IrExactValues.webRoot`), each a non-null object of
	 * one class C, whose every other input is a `NewObject` of C (or a cast alias of one) used only in its own block (and by
	 * phis of the web), and which are read only for fields of C, by an unused `$receiver:check` or by a compare with null.
	 * Nothing writes a field through the web, so each allocation's fields are final when it leaves its block, and a phi of
	 * each read field (`foldObjectPhiWebs`) gives what the web reads; a loop's phis merging the allocation made before it with
	 * the one made in its body are such a web. How many webs fold.
	 */
	static function findObjectPhiWebs(s:IrBodyEscapeSroa):Int {
		var body = s.requireBody();
		clearObjectPhiWebs(s);
		if (!s.objectFeedsPhi)
			return 0;
		var exact = IrExactValues.worker().reset(body);
		s.objExact = exact;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
				var out = body.output(row);
				// A member reads allocations and members only, so it is an object of their class, not a view of one.
				if (out.exists() && body.valueType(out).match(Obj(_)) && exact.isNonNull(out)) {
					s.objPhiRows.push(row);
					s.objPhiBlocks.push(block);
					s.objPhiValues.push(out);
				}
				row = body.nextRow(row);
			}
		}
		if (s.objPhiRows.length == 0)
			return 0;
		// Every exact phi has been solved, so the webs are whole.
		IrPassScratch.filledInts(s.objMemberOfSlot, exact.slotCount(), -1);
		IrPassScratch.filledInts(s.objWebOfSlot, exact.slotCount(), -1);
		for (member in 0...s.objPhiRows.length) {
			var value = IrValueId.of(s.objPhiValues[member]), root = exact.webRoot(value);
			s.objMemberOfSlot[exact.phiSlot(value)] = member;
			if (s.objWebOfSlot[root] < 0) {
				s.objWebOfSlot[root] = s.objWebTypes.length;
				s.objWebTypes.push(SymbolTable.nameOf(exact.exactClass(value)));
				s.objWebValid.push(true);
			}
			s.objPhiWebs.push(s.objWebOfSlot[root]);
		}
		var valid = 0;
		for (web in 0...s.objWebTypes.length) {
			if (!s.collectFields(s.objWebTypes[web]) || !verifyObjectPhiWeb(s, web))
				s.objWebValid[web] = false;
			else
				valid++;
		}
		return valid;
	}

	static function clearObjectPhiWebs(s:IrBodyEscapeSroa):Void {
		var exact = s.objExact;
		if (exact != null)
			exact.release();
		s.objExact = null;
		s.objPhiRows.truncate(0);
		s.objPhiBlocks.truncate(0);
		s.objPhiValues.truncate(0);
		s.objPhiWebs.truncate(0);
		s.objWebTypes.truncate(0);
		s.objWebValid.truncate(0);
	}

	/** The member index of the phi `value` in a web (`findObjectPhiWebs`), or -1. */
	static function objMemberOf(s:IrBodyEscapeSroa, value:Int):Int {
		var exact = s.objExact;
		if (exact == null)
			return -1;
		var slot = exact.phiSlot(IrValueId.of(value));
		return slot >= 0 && slot < s.objMemberOfSlot.length ? s.objMemberOfSlot[slot] : -1;
	}

	/** The object web the phi `value` is a member of (`findObjectPhiWebs`), or -1. */
	static inline function objWebOf(s:IrBodyEscapeSroa, value:Int):Int {
		var member = objMemberOf(s, value);
		return member >= 0 ? s.objPhiWebs[member] : -1;
	}

	/** Whether web `web` folds (`findObjectPhiWebs`), with `fields` collected for its class. */
	static function verifyObjectPhiWeb(s:IrBodyEscapeSroa, web:Int):Bool {
		var body = s.requireBody(), type = s.objWebTypes[web];
		if (s.preserveBindings)
			for (index in 0...body.bindingCount())
				if (objWebOf(s, body.resolve(body.bindingValue(index))) == web)
					return false;
		for (member in 0...s.objPhiRows.length) {
			if (s.objPhiWebs[member] != web)
				continue;
			var row = s.objPhiRows[member];
			for (index in 0...body.operandCount(row)) {
				var input = body.resolve(body.operand(row, index));
				if (objWebOf(s, input) == web)
					continue;
				var c = s.lookupCandidate(input);
				if (c < 0 || s.candKinds[c] != IrBodyEscapeSroa.KIND_OBJECT || s.candTypes[c] != type
					|| !isSingleBlockExceptPhi(s, c, -1, web))
					return false;
			}
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row), count = body.operandCount(row);
				for (opIdx in 0...count) {
					if (objWebOf(s, body.resolve(body.operand(row, opIdx))) != web)
						continue;
					switch opcode {
						case IrOpcode.Phi if (objWebOf(s, body.output(row)) == web):
						case IrOpcode.FieldGet if (opIdx == 0 && s.fieldIndex(body.aux(row)) >= 0):
						case IrOpcode.NullCheck if (count == 1):
							if (!s.usedValuesReady) {
								s.markUsedValues();
								s.usedValuesReady = true;
							}
							var out = body.output(row);
							if (out.exists() && s.usedValues.has(out))
								return false;
						case IrOpcode.Equal if (IrBodyEscapeSroa.isNullComparison(body, row, opIdx)):
						default:
							return false;
					}
				}
				row = body.nextRow(row);
			}
		}
		return true;
	}

	/**
	 * Replaces every web `findObjectPhiWebs` accepts by a phi per read field next to each of its phis, reading the field phis
	 * of the web's phis and the final fields of its allocations, and drops the web, leaving the allocations to the next round.
	 */
	static function foldObjectPhiWebs(s:IrBodyEscapeSroa):Int {
		if (findObjectPhiWebs(s) == 0)
			return 0;
		var body = s.requireBody(), entryAfter = -1;
		var entryRow = body.firstRow(0);
		while (entryRow >= 0 && body.opcode(entryRow) == IrOpcode.Phi) {
			entryAfter = entryRow;
			entryRow = body.nextRow(entryRow);
		}
		s.zeroBlock = 0;
		s.zeroAnchor = entryAfter;
		s.webFalse = -1;
		var folded = 0;
		for (web in 0...s.objWebTypes.length)
			if (s.objWebValid[web]) {
				foldObjectPhiWeb(s, web);
				folded++;
			}
		clearObjectPhiWebs(s);
		return folded;
	}

	static function foldObjectPhiWeb(s:IrBodyEscapeSroa, web:Int):Void {
		var body = s.requireBody();
		s.collectFields(s.objWebTypes[web]);
		var fieldCount = s.fields.length, slots = 0;
		IrPassScratch.filledBools(s.fieldRead, fieldCount, false);
		IrPassScratch.filledInts(s.zeros, fieldCount, -1);
		IrPassScratch.filledInts(s.objPhiSlots, s.objPhiRows.length, -1);
		for (member in 0...s.objPhiRows.length)
			if (s.objPhiWebs[member] == web)
				s.objPhiSlots[member] = slots++;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.FieldGet && objWebOf(s, body.resolve(body.operand(row, 0))) == web)
					s.fieldRead[s.requiredField(body.aux(row))] = true;
				row = body.nextRow(row);
			}
		}
		// The final fields of every input allocation, and the field phi values, before any phi row is begun.
		IrPassScratch.filledBools(s.objLeafDone, s.candValues.length, false);
		IrPassScratch.filledInts(s.objLeafValues, s.candValues.length * fieldCount, -1);
		IrPassScratch.filledInts(s.objFieldPhis, slots * fieldCount, -1);
		for (member in 0...s.objPhiRows.length) {
			if (s.objPhiWebs[member] != web)
				continue;
			var row = s.objPhiRows[member], name = body.valueName(IrValueId.of(s.objPhiValues[member]));
			for (index in 0...body.operandCount(row)) {
				var input = body.resolve(body.operand(row, index));
				if (objWebOf(s, input) != web)
					finalFields(s, s.lookupCandidate(input), fieldCount);
			}
			for (field in 0...fieldCount)
				if (s.fieldRead[field])
					s.objFieldPhis[s.objPhiSlots[member] * fieldCount + field] =
						body.newValue(name + "." + s.fields[field].name,
						body.typeId(IrTypeTools.valueType(s.fields[field].type)));
		}
		for (member in 0...s.objPhiRows.length) {
			if (s.objPhiWebs[member] != web)
				continue;
			var row = s.objPhiRows[member], count = body.operandCount(row), slot = s.objPhiSlots[member];
			for (field in 0...fieldCount) {
				if (!s.fieldRead[field])
					continue;
				body.beginRow();
				for (index in 0...count) {
					var input = body.resolve(body.operand(row, index)), other = objWebOf(s, input);
					body.pushOperand(IrValueId.of(other == web
						? s.objFieldPhis[s.objPhiSlots[objMemberOf(s, input)] * fieldCount + field]
						: s.objLeafValues[s.lookupCandidate(input) * fieldCount + field]));
				}
				var start = 0;
				for (index in 0...count) {
					var at = body.pushInt(body.auxInt(row, index));
					if (index == 0)
						start = at;
				}
				body.linkBefore(s.objPhiBlocks[member], row,
					body.endRow(IrOpcode.Phi, IrValueId.of(s.objFieldPhis[slot * fieldCount + field]), start,
					body.position(row)));
			}
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row), opcode = body.opcode(row);
				if (opcode == IrOpcode.FieldGet) {
					var object = body.resolve(body.operand(row, 0));
					if (objWebOf(s, object) == web) {
						var field = s.requiredField(body.aux(row));
						body.alias(body.output(row),
							IrValueId.of(s.objFieldPhis[s.objPhiSlots[objMemberOf(s, object)] * fieldCount + field]));
						body.removeRow(block, row);
					}
				} else if (opcode == IrOpcode.NullCheck && body.operandCount(row) == 1
					&& objWebOf(s, body.resolve(body.operand(row, 0))) == web) {
					body.removeRow(block, row);
				} else if (opcode == IrOpcode.Equal && body.operandCount(row) == 2
					&& (objWebOf(s, body.resolve(body.operand(row, 0))) == web
					|| objWebOf(s, body.resolve(body.operand(row, 1))) == web)) {
					// A compare of a non-null web with null (the only compare `verifyObjectPhiWeb` lets through).
					body.alias(body.output(row), webFalseValue(s, body.position(row)));
					body.removeRow(block, row);
				}
				row = next;
			}
		}
		for (member in 0...s.objPhiRows.length)
			if (s.objPhiWebs[member] == web) {
				body.removeRow(s.objPhiBlocks[member], s.objPhiRows[member]);
				s.pruneBindingsFor(IrValueId.of(s.objPhiValues[member]), -1);
			}
	}

	/**
	 * The fields of allocation candidate `c` that its web reads, as they are when it leaves its block: the last store to each
	 * there, else the field's zero (`objLeafValues`).
	 */
	static function finalFields(s:IrBodyEscapeSroa, c:Int, fieldCount:Int):Void {
		if (s.objLeafDone[c])
			return;
		s.objLeafDone[c] = true;
		var body = s.requireBody(), home = s.candBlocks[c], base = c * fieldCount, row = body.nextRow(s.candRows[c]);
		while (row >= 0) {
			if (body.opcode(row) == IrOpcode.FieldSet && s.isObjectAlias(c, body.resolve(body.operand(row, 0)))) {
				var field = s.requiredField(body.aux(row));
				if (s.fieldRead[field])
					s.objLeafValues[base + field] = s.normalizeStore(home, row, body.resolve(body.operand(row, 1)),
						s.fields[field]);
			}
			row = body.nextRow(row);
		}
		var name = body.valueName(IrValueId.of(s.candValues[c])), provenance = body.position(s.candRows[c]);
		for (field in 0...fieldCount)
			if (s.fieldRead[field] && s.objLeafValues[base + field] < 0)
				s.objLeafValues[base + field] = s.zeroFor(field, s.fields[field], name, provenance);
	}

	static inline function webPhiOf(s:IrBodyEscapeSroa, value:IrValueId):Int
		return (value:Int) < s.webValueStamps.length && s.webValueStamps[value] == s.candStamp
			? s.webPhiOfValue[value] : -1;

	static function webRoot(s:IrBodyEscapeSroa, phi:Int):Int {
		var root = phi;
		while (s.webParent[root] != root)
			root = s.webParent[root];
		while (s.webParent[phi] != root) {
			var next = s.webParent[phi];
			s.webParent[phi] = root;
			phi = next;
		}
		return root;
	}

	static inline function webUnion(s:IrBodyEscapeSroa, a:Int, b:Int):Void {
		var rootA = webRoot(s, a), rootB = webRoot(s, b);
		if (rootA != rootB)
			s.webParent[rootB] = rootA;
	}

	static inline function invalidateWeb(s:IrBodyEscapeSroa, phi:Int):Void
		s.webInvalid[webRoot(s, phi)] = true;

	/**
	 * Finds enum phi webs: connected `Phi`s (linked through each other and through shared inputs) whose every input is
	 * a non-escaping `MakeEnum` candidate or another phi of the web, and whose every use reads the enum (`EnumIndex`,
	 * `EnumField`), compares it with `ConstNull`, or is another phi of the web. Enum payloads are immutable, so each phi
	 * splits into one scalar phi per slot read (the tag and every `(constructor, field)` pair), fed by the constructor's
	 * operands. Returns the number of webs that hold at least one allocation.
	 *
	 * Soundness:
	 * - Every input is a fresh `MakeEnum` or a web phi, so no web value is null (`Equal(phi, ConstNull)` is false) and none
	 *   is shared with code outside the web; a `ConstNull` or any other input leaves the whole web as it is, since reading
	 *   the tag of null throws.
	 * - `EnumField(phi, constructor, field)` reads its payload only where the enum has that constructor (generated code
	 *   guards it with the enum's index); a phi input of another constructor supplies that slot's zero value, which no such
	 *   guarded read observes.
	 * - A slot's operands dominate their `MakeEnum`, which dominates the end of the predecessor it flows from, so the
	 *   scalar phi's inputs are available on every edge, exceptional edges included; zero and tag constants go in the
	 *   entry block.
	 * - With `preserveBindings`, a web whose phi a debug binding names is left whole.
	 */
	static function findEnumPhiWebs(s:IrBodyEscapeSroa):Int {
		var body = s.requireBody();
		s.webPhiRows.truncate(0);
		s.webPhiBlocks.truncate(0);
		s.webPhiValues.truncate(0);
		if (!body.mayContain(IrOpcode.Phi))
			return 0;
		var bound = false;
		for (index in 0...s.candValues.length)
			if (s.candPhiBound[index] && s.candStates[index] != IrBodyEscapeSroa.STATE_ESCAPED)
				bound = true;
		if (!bound)
			return 0;
		var valueLimit = body.valueLimit();
		if (s.webValueStamps.length < valueLimit) {
			var from = s.webValueStamps.length;
			s.webValueStamps.resize(valueLimit);
			s.webPhiOfValue.resize(valueLimit);
			for (index in from...valueLimit)
				s.webValueStamps[index] = 0;
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
				var out = body.output(row);
				if (out.exists() && body.operandCount(row) > 0 && isEnumType(body.valueType(out))) {
					s.webValueStamps[out] = s.candStamp;
					s.webPhiOfValue[out] = s.webPhiRows.length;
					s.webPhiRows.push(row);
					s.webPhiBlocks.push(block);
					s.webPhiValues.push(out);
				}
				row = body.nextRow(row);
			}
		}
		var phiCount = s.webPhiRows.length;
		if (phiCount == 0)
			return 0;
		s.webParent.resize(phiCount);
		for (phi in 0...phiCount)
			s.webParent[phi] = phi;
		IrPassScratch.filledBools(s.webInvalid, phiCount, false);
		IrPassScratch.filledBools(s.webHasCand, phiCount, false);
		IrPassScratch.filledBools(s.webNeedsTag, phiCount, false);
		IrPassScratch.filledBools(s.webNeedsFalse, phiCount, false);
		IrPassScratch.filledInts(s.candWebPhi, s.candValues.length, -1);
		var open = IrPassScratch.filledBools(s.webOpen, phiCount, false);
		// Link each phi to the phis and candidates it reads; any other input opens it.
		for (phi in 0...phiCount) {
			var row = s.webPhiRows[phi], typeId = body.valueTypeId(IrValueId.of(s.webPhiValues[phi]));
			for (index in 0...body.operandCount(row)) {
				var input = body.resolve(body.operand(row, index));
				var other = webPhiOf(s, input);
				if (other >= 0) {
					webUnion(s, phi, other);
					continue;
				}
				var cand = s.lookupCandidate(input);
				if (cand >= 0 && s.candKinds[cand] == IrBodyEscapeSroa.KIND_ENUM
					&& s.candStates[cand] != IrBodyEscapeSroa.STATE_ESCAPED
					&& s.candValues[cand] == input && body.valueTypeId(input) == typeId) {
					s.webHasCand[phi] = true;
					if (s.candWebPhi[cand] < 0)
						s.candWebPhi[cand] = phi;
					else
						webUnion(s, phi, s.candWebPhi[cand]);
					continue;
				}
				open[phi] = true;
			}
		}
		for (phi in 0...phiCount) {
			var root = webRoot(s, phi);
			if (open[phi])
				s.webInvalid[root] = true;
			if (s.webHasCand[phi])
				s.webHasCand[root] = true;
		}
		// A phi-bound candidate that no web phi links (it flows into a phi of another type) keeps its allocation.
		for (cand in 0...s.candValues.length)
			if (s.candPhiBound[cand] && s.candWebPhi[cand] < 0)
				s.candStates[cand] = IrBodyEscapeSroa.STATE_ESCAPED;
		if (s.preserveBindings) {
			for (index in 0...body.bindingCount()) {
				var phi = webPhiOf(s, body.resolve(body.bindingValue(index)));
				if (phi >= 0)
					invalidateWeb(s, phi);
			}
		}
		s.slotRoots.truncate(0);
		s.slotTags.truncate(0);
		s.slotFields.truncate(0);
		s.slotTypeIds.truncate(0);
		s.slotTypes.truncate(0);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row), count = body.operandCount(row);
				for (opIdx in 0...count) {
					var phi = webPhiOf(s, body.resolve(body.operand(row, opIdx)));
					if (phi < 0)
						continue;
					var root = webRoot(s, phi);
					if (s.webInvalid[root])
						continue;
					switch opcode {
						case IrOpcode.Phi if (webPhiOf(s, body.output(row)) >= 0):
						// A web phi reading another is linked into its web (`webUnion` above).
						case IrOpcode.EnumIndex if (count == 1):
							s.webNeedsTag[root] = true;
						case IrOpcode.EnumField if (count == 1):
							if (!addPayloadSlot(s, root, body.auxInt(row, 0), body.auxInt(row, 1), body.output(row)))
								s.webInvalid[root] = true;
						case IrOpcode.Equal if (IrBodyEscapeSroa.isNullComparison(body, row, opIdx)):
							s.webNeedsFalse[root] = true;
						default:
							s.webInvalid[root] = true;
					}
				}
				row = body.nextRow(row);
			}
		}
		// Every constructor that feeds a slot must carry the field it is read as.
		for (cand in 0...s.candValues.length) {
			var phi = s.candWebPhi[cand];
			if (phi < 0)
				continue;
			var root = webRoot(s, phi);
			if (s.webInvalid[root])
				continue;
			var allocation = s.candRows[cand], tag = s.candEnumTags[cand];
			for (slot in 0...s.slotRoots.length) {
				if (s.slotRoots[slot] != root || s.slotTags[slot] != tag)
					continue;
				var field = s.slotFields[slot];
				if (field < 0 || field >= body.operandCount(allocation)
					|| body.valueTypeId(body.resolve(body.operand(allocation, field))) != s.slotTypeIds[slot]) {
					s.webInvalid[root] = true;
					break;
				}
			}
		}
		var webs = 0;
		for (phi in 0...phiCount) {
			if (webRoot(s, phi) != phi || !s.webHasCand[phi])
				continue;
			if (s.webInvalid[phi]) {
				for (cand in 0...s.candValues.length)
					if (s.candWebPhi[cand] >= 0 && webRoot(s, s.candWebPhi[cand]) == phi)
						s.candStates[cand] = IrBodyEscapeSroa.STATE_ESCAPED;
				continue;
			}
			webs++;
		}
		return webs;
	}

	static inline function isEnumType(type:IrType):Bool
		return switch type {
			case Enum(_), EnumTag(_): true;
			default: false;
		};

	/**
	 * Records the payload slot `(tag, field)` read through web `root`; false when two reads disagree on its type or the
	 * type has no constant zero value (`supportedFieldType`) for the inputs of other constructors.
	 */
	static function addPayloadSlot(s:IrBodyEscapeSroa, root:Int, tag:Int, field:Int, reading:IrValueId):Bool {
		var body = s.requireBody(), typeId = body.valueTypeId(reading);
		for (slot in 0...s.slotRoots.length)
			if (s.slotRoots[slot] == root && s.slotTags[slot] == tag && s.slotFields[slot] == field)
				return s.slotTypeIds[slot] == typeId;
		var type = body.valueType(reading);
		if (!IrBodyEscapeSroa.supportedFieldType(type, s.requireObjects()))
			return false;
		s.slotRoots.push(root);
		s.slotTags.push(tag);
		s.slotFields.push(field);
		s.slotTypeIds.push(typeId);
		s.slotTypes.push(type);
		return true;
	}

	/**
	 * Replaces every web `findEnumPhiWebs` accepts with scalar phis (tag and payload slots) and rewrites its reads,
	 * leaving its `MakeEnum` inputs to the next fixpoint round.
	 */
	static function foldEnumPhiWebs(s:IrBodyEscapeSroa):Int {
		if (findEnumPhiWebs(s) == 0)
			return 0;
		var body = s.requireBody(), entryAfter = -1;
		var entryRow = body.firstRow(0);
		while (entryRow >= 0 && body.opcode(entryRow) == IrOpcode.Phi) {
			entryAfter = entryRow;
			entryRow = body.nextRow(entryRow);
		}
		s.zeroBlock = 0;
		s.zeroAnchor = entryAfter;
		s.webTagKeys.truncate(0);
		s.webTagValues.truncate(0);
		s.webZeroTypeIds.truncate(0);
		s.webZeroValues.truncate(0);
		s.webFalse = -1;
		IrPassScratch.filledInts(s.webMemberOf, s.webPhiRows.length, -1);
		var folded = 0;
		for (root in 0...s.webPhiRows.length) {
			if (webRoot(s, root) != root || !s.webHasCand[root] || s.webInvalid[root])
				continue;
			foldEnumPhiWeb(s, root);
			folded++;
		}
		return folded;
	}

	static function foldEnumPhiWeb(s:IrBodyEscapeSroa, root:Int):Void {
		var body = s.requireBody();
		s.webMembers.truncate(0);
		for (phi in 0...s.webPhiRows.length)
			if (webRoot(s, phi) == root) {
				s.webMemberOf[phi] = s.webMembers.length;
				s.webMembers.push(phi);
			}
		s.webSlots.truncate(0);
		for (slot in 0...s.slotRoots.length)
			if (s.slotRoots[slot] == root)
				s.webSlots.push(slot);
		var needsTag = s.webNeedsTag[root],
			tagSlots = needsTag ? 1 : 0,
			slotsPerPhi = tagSlots + s.webSlots.length,
			provenance = body.position(s.webPhiRows[root]);
		// Allocate every scalar phi value first: web phis may read each other around loops.
		s.webSlotValues.resize(s.webMembers.length * slotsPerPhi);
		for (member in 0...s.webMembers.length) {
			var phiVal = IrValueId.of(s.webPhiValues[s.webMembers[member]]), name = body.valueName(phiVal);
			if (needsTag)
				s.webSlotValues[member * slotsPerPhi] = body.newValue(name + ".tag", body.typeId(I32));
			for (index in 0...s.webSlots.length) {
				var slot = s.webSlots[index];
				s.webSlotValues[member * slotsPerPhi + tagSlots + index] =
					body.newValue(name + "." + s.slotTags[slot] + "."
					+ s.slotFields[slot], s.slotTypeIds[slot]);
			}
		}
		for (member in 0...s.webMembers.length) {
			var phi = s.webMembers[member], phiRow = s.webPhiRows[phi], count = body.operandCount(phiRow);
			for (slotIndex in 0...slotsPerPhi) {
				// Constants are rows of their own, so the inputs are settled before the phi row is begun.
				s.webInputs.truncate(0);
				for (input in 0...count) {
					var value = body.resolve(body.operand(phiRow, input)), other = webPhiOf(s, value);
					if (other >= 0) {
						s.webInputs.push(s.webSlotValues[s.webMemberOf[other] * slotsPerPhi + slotIndex]);
						continue;
					}
					var cand = s.lookupCandidate(value), tag = s.candEnumTags[cand];
					if (slotIndex < tagSlots) {
						s.webInputs.push(webTag(s, tag, provenance));
						continue;
					}
					var slot = s.webSlots[slotIndex - tagSlots];
					s.webInputs.push(s.slotTags[slot] == tag ? body.resolve(body.operand(s.candRows[cand],
						s.slotFields[slot])) : webZero(s, s.slotTypeIds[slot], s.slotTypes[slot], provenance));
				}
				body.beginRow();
				for (value in s.webInputs)
					body.pushOperand(IrValueId.of(value));
				var start = 0;
				for (input in 0...count) {
					var at = body.pushInt(body.auxInt(phiRow, input));
					if (input == 0)
						start = at;
				}
				var scalar = IrValueId.of(s.webSlotValues[member * slotsPerPhi + slotIndex]);
				body.linkBefore(s.webPhiBlocks[phi], phiRow, body.endRow(IrOpcode.Phi, scalar, start, provenance));
			}
		}
		var falseVal = s.webNeedsFalse[root] ? webFalseValue(s, provenance) : IrValueId.of(-1);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row), opcode = body.opcode(row);
				if (opcode == IrOpcode.EnumIndex || opcode == IrOpcode.EnumField || opcode == IrOpcode.Equal) {
					var replacement = IrValueId.of(-1);
					for (opIdx in 0...body.operandCount(row)) {
						var phi = webPhiOf(s, body.resolve(body.operand(row, opIdx)));
						if (phi < 0 || webRoot(s, phi) != root)
							continue;
						var member = s.webMemberOf[phi];
						replacement = if (opcode == IrOpcode.EnumIndex) {
							IrValueId.of(s.webSlotValues[member * slotsPerPhi]);
						} else if (opcode == IrOpcode.EnumField) {
							IrValueId.of(s.webSlotValues[member * slotsPerPhi + tagSlots
								+ webSlotIndex(s, body.auxInt(row, 0), body.auxInt(row, 1))]);
						} else {
							falseVal;
						}
						break;
					}
					if (replacement.exists()) {
						body.alias(body.output(row), replacement);
						body.removeRow(block, row);
					}
				}
				row = next;
			}
		}
		for (phi in s.webMembers) {
			body.removeRow(s.webPhiBlocks[phi], s.webPhiRows[phi]);
			s.pruneBindingsFor(IrValueId.of(s.webPhiValues[phi]), -1);
		}
	}

	static function webSlotIndex(s:IrBodyEscapeSroa, tag:Int, field:Int):Int {
		for (index in 0...s.webSlots.length) {
			var slot = s.webSlots[index];
			if (s.slotTags[slot] == tag && s.slotFields[slot] == field)
				return index;
		}
		throw new InternalError('Escape SRoA read payload $tag.$field, which its enum web does not carry');
	}

	static function webTag(s:IrBodyEscapeSroa, tag:Int, provenance:IrPosition):IrValueId {
		for (index in 0...s.webTagKeys.length)
			if (s.webTagKeys[index] == tag)
				return IrValueId.of(s.webTagValues[index]);
		var body = s.requireBody(), value = body.newValue("$sroa.tag", body.typeId(I32));
		body.beginRow();
		s.linkEntryConstant(body.endRow(IrOpcode.ConstInt, value, tag, provenance));
		s.webTagKeys.push(tag);
		s.webTagValues.push(value);
		return value;
	}

	static function webZero(s:IrBodyEscapeSroa, typeId:Int, type:IrType, provenance:IrPosition):IrValueId {
		for (index in 0...s.webZeroTypeIds.length)
			if (s.webZeroTypeIds[index] == typeId)
				return IrValueId.of(s.webZeroValues[index]);
		var body = s.requireBody(), value = body.newValue("$sroa.zero", typeId);
		s.linkEntryConstant(IrStoreNormalization.zeroRow(body, value, IrTypeTools.valueType(type), provenance));
		s.webZeroTypeIds.push(typeId);
		s.webZeroValues.push(value);
		return value;
	}

	static function webFalseValue(s:IrBodyEscapeSroa, provenance:IrPosition):IrValueId {
		if (s.webFalse >= 0)
			return IrValueId.of(s.webFalse);
		var body = s.requireBody(), value = body.newValue("$sroa.nonnull", body.typeId(Bool));
		body.beginRow();
		s.linkEntryConstant(body.endRow(IrOpcode.ConstBool, value, 0, provenance));
		s.webFalse = value;
		return value;
	}
}
