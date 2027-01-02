package compiler.ir.passes.cleanup;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrOpcode;

import compiler.ir.IrValueId;

/** Exact post-inline arithmetic rewrites. */
class IrStrengthReduction {
	/**
	 * On a body, in place:
	 * 1. Float division by a constant whose reciprocal is exact (`exactNormalReciprocal`) becomes multiplication
	 *    by that reciprocal.
	 * 2. Exact `IntToFloat(even_i32) * 0.5` (and commutative) becomes `IntToFloat(even_i32 >> 1)`: every even
	 *    32-bit signed integer divides by 2 with zero remainder and `double(p) * 0.5 == double(p >> 1)` bit-for-bit
	 *    (including `0` and `INT32_MIN`).
	 * 3. Exact two's-complement `I32` algebraic identities (`x + 0`, `0 + x`, `x - 0`, `(x + c) - c`, `(x - c) + c`,
	 *    `x * 1`, `1 * x`, `x | 0`, `x ^ 0`, `x << 0`, `x >> 0`, `x >>> 0`) simplify directly to `x`.
	 * 4. Exact `F64` additions of `IntToFloat(I32)`, bounded `Int64ToFloat(I64)`, and exact integer `ConstFloat`
	 *    constants fold to `Int64ToFloat(Add(...))` when the result's magnitude is provably `<= 2^53` (every integer
	 *    in `[-2^53, 2^53]` is represented exactly in IEEE-754 `F64`, and integer conversions never produce `-0.0`).
	 */
	static inline final EXACT_F64_INT_MAX = 9007199254740992.0; // 2^53
	static inline final EXACT_I32_BOUND = 2147483648.0; // 2^31

	public static function mayHaveBodyCandidates(body:IrBody):Bool {
		var hasDiv = body.mayContain(IrOpcode.Div);
		var hasHalfMul = body.mayContain(IrOpcode.Mul) && body.mayContain(IrOpcode.IntToFloat)
			&& body.mayContain(IrOpcode.ConstFloat);
		var hasIntIdentity = body.mayContain(IrOpcode.ConstInt)
			&& (body.mayContain(IrOpcode.Add) || body.mayContain(IrOpcode.Sub) || body.mayContain(IrOpcode.Mul)
			|| body.mayContain(IrOpcode.BitOr) || body.mayContain(IrOpcode.BitXor)
			|| body.mayContain(IrOpcode.ShiftLeft) || body.mayContain(IrOpcode.ShiftRight)
			|| body.mayContain(IrOpcode.UnsignedShiftRight));
		var hasExactIntFloatAdd = body.mayContain(IrOpcode.Add)
			&& (body.mayContain(IrOpcode.IntToFloat) || body.mayContain(IrOpcode.Int64ToFloat));
		return hasDiv || hasHalfMul || hasIntIdentity || hasExactIntFloatAdd;
	}

	public static function runBody(body:IrBody):Bool {
		var hasDiv = body.mayContain(IrOpcode.Div);
		var hasHalfMul = body.mayContain(IrOpcode.Mul) && body.mayContain(IrOpcode.IntToFloat)
			&& body.mayContain(IrOpcode.ConstFloat);
		var hasIntIdentity = body.mayContain(IrOpcode.ConstInt)
			&& (body.mayContain(IrOpcode.Add) || body.mayContain(IrOpcode.Sub) || body.mayContain(IrOpcode.Mul)
			|| body.mayContain(IrOpcode.BitOr) || body.mayContain(IrOpcode.BitXor)
			|| body.mayContain(IrOpcode.ShiftLeft) || body.mayContain(IrOpcode.ShiftRight)
			|| body.mayContain(IrOpcode.UnsignedShiftRight));
		var hasExactIntFloatAdd = body.mayContain(IrOpcode.Add)
			&& (body.mayContain(IrOpcode.IntToFloat) || body.mayContain(IrOpcode.Int64ToFloat));
		if (!hasDiv && !hasHalfMul && !hasIntIdentity && !hasExactIntFloatAdd)
			return false;
		var f64 = body.typeId(F64), i32 = body.typeId(I32), i64 = body.typeId(I64), changed = false, aliased = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				var op = body.opcode(row);
				if (hasDiv && op == IrOpcode.Div && body.valueTypeId(body.output(row)) == f64
					&& body.valueTypeId(body.operand(row, 1)) == f64) {
					var divisor = body.definingRow(body.resolve(body.operand(row, 1)));
					if (divisor >= 0 && body.opcode(divisor) == IrOpcode.ConstFloat
						&& exactNormalReciprocal(body.float(divisor))) {
						var where = body.position(row),
							reciprocal = body.newValue("strength.reciprocal", f64);
						body.beginRow();
						var constant = body.endRow(IrOpcode.ConstFloat, reciprocal,
							body.addFloat(1.0 / body.float(divisor)),
							where);
						body.linkBefore(block, row, constant);
						body.beginRow();
						body.pushOperand(body.resolve(body.operand(row, 0)));
						body.pushOperand(reciprocal);
						var product = body.endRow(IrOpcode.Mul, body.output(row), 0, where);
						body.removeRow(block, row);
						body.linkBefore(block, next, product);
						if (body.float(divisor) == 2.0)
							hasHalfMul = true;
						row = product;
						changed = true;
						continue;
					}
				} else if (hasHalfMul && op == IrOpcode.Mul && body.operandCount(row) == 2
					&& body.valueTypeId(body.output(row)) == f64) {
					var even = matchEvenHalfProduct(body, row, f64, i32);
					if (even.exists()) {
						var where = body.position(row),
							one = body.newValue("strength.one", i32),
							shifted = body.newValue("strength.half", i32);
						body.beginRow();
						var oneRow = body.endRow(IrOpcode.ConstInt, one, 1, where);
						body.linkBefore(block, row, oneRow);
						body.beginRow();
						body.pushOperand(even);
						body.pushOperand(one);
						var shiftRow = body.endRow(IrOpcode.ShiftRight, shifted, 0, where);
						body.linkBefore(block, row, shiftRow);
						body.beginRow();
						body.pushOperand(shifted);
						var castRow = body.endRow(IrOpcode.IntToFloat, body.output(row), 0, where);
						body.removeRow(block, row);
						body.linkBefore(block, next, castRow);
						changed = true;
					}
				} else if (hasExactIntFloatAdd && op == IrOpcode.Add && body.operandCount(row) == 2
					&& body.output(row).exists() && body.valueTypeId(body.output(row)) == f64) {
					if (tryFoldExactIntFloatAdd(body, block, row, next, f64, i32, i64))
						changed = true;
				} else if (hasIntIdentity && body.operandCount(row) == 2 && body.output(row).exists()
					&& body.valueTypeId(body.output(row)) == i32) {
					var replacement = simplifyI32(body, row, op, i32);
					if (replacement.exists()) {
						body.alias(body.output(row), replacement);
						body.removeRow(block, row);
						changed = true;
						aliased = true;
					}
				}
				row = next;
			}
		}
		if (aliased)
			body.sweepAliases();
		return changed;
	}

	/** Matches `IntToFloat(p) * 0.5` or `0.5 * IntToFloat(p)` where `p` is a provably even `I32`. */
	static function matchEvenHalfProduct(body:IrBody, row:Int, f64:Int, i32:Int):IrValueId {
		var left = body.resolve(body.operand(row, 0)),
			right = body.resolve(body.operand(row, 1));
		if (body.valueTypeId(left) != f64 || body.valueTypeId(right) != f64)
			return IrValueId.of(-1);
		var leftDef = body.definingRow(left), rightDef = body.definingRow(right);
		var convDef = -1;
		if (rightDef >= 0 && body.opcode(rightDef) == IrOpcode.ConstFloat && body.float(rightDef) == 0.5
			&& leftDef >= 0 && body.opcode(leftDef) == IrOpcode.IntToFloat)
			convDef = leftDef;
		else if (leftDef >= 0 && body.opcode(leftDef) == IrOpcode.ConstFloat && body.float(leftDef) == 0.5
			&& rightDef >= 0 && body.opcode(rightDef) == IrOpcode.IntToFloat)
			convDef = rightDef;
		if (convDef < 0 || body.operandCount(convDef) != 1)
			return IrValueId.of(-1);
		var src = body.resolve(body.operand(convDef, 0));
		if (body.valueTypeId(src) != i32)
			return IrValueId.of(-1);
		return knownEvenI32(body, src, i32, 4) ? src : IrValueId.of(-1);
	}

	/**
	 * Whether `value` is a wrapping two's-complement `I32` whose least-significant bit is provably 0
	 * (so `value >> 1` is exact with no remainder).
	 */
	static function knownEvenI32(body:IrBody, value:IrValueId, i32:Int, depth:Int):Bool {
		if (depth <= 0 || body.valueTypeId(value) != i32)
			return false;
		var def = body.definingRow(value);
		if (def < 0)
			return false;
		return switch body.opcode(def) {
			case IrOpcode.ConstInt:
				(body.aux(def) & 1) == 0;
			case IrOpcode.ShiftLeft:
				if (body.operandCount(def) != 2) false;
				else {
					var amount = body.definingRow(body.resolve(body.operand(def, 1)));
					amount >= 0 && body.opcode(amount) == IrOpcode.ConstInt && (body.aux(amount) & 31) >= 1;
				}
			case IrOpcode.BitAnd:
				body.operandCount(def) == 2
					&& (knownEvenI32(body, body.resolve(body.operand(def, 0)), i32, depth - 1)
					|| knownEvenI32(body, body.resolve(body.operand(def, 1)), i32, depth - 1));
			case IrOpcode.Add, IrOpcode.Sub:
				body.operandCount(def) == 2
					&& knownEvenI32(body, body.resolve(body.operand(def, 0)), i32, depth - 1)
					&& knownEvenI32(body, body.resolve(body.operand(def, 1)), i32, depth - 1);
			case IrOpcode.Mul:
				if (body.operandCount(def) != 2) false;
				else {
					var a = body.resolve(body.operand(def, 0)),
						b = body.resolve(body.operand(def, 1));
					knownEvenI32(body, a, i32, depth - 1)
						|| knownEvenI32(body, b, i32, depth - 1)
						|| isConsecutiveI32(body, a, b, i32)
						|| isConsecutiveI32(body, b, a, i32);
				}
			default:
				false;
		};
	}

	/** Whether `hi` is `lo + 1` or `lo` is `hi - 1` (in wrapping `I32`, one of `lo` and `hi` is always even). */
	static function isConsecutiveI32(body:IrBody, lo:IrValueId, hi:IrValueId, i32:Int):Bool {
		if (body.valueTypeId(lo) != i32 || body.valueTypeId(hi) != i32)
			return false;
		var hiDef = body.definingRow(hi);
		if (hiDef >= 0 && body.opcode(hiDef) == IrOpcode.Add && body.operandCount(hiDef) == 2) {
			var a = body.resolve(body.operand(hiDef, 0)), b = body.resolve(body.operand(hiDef, 1));
			var aDef = body.definingRow(a), bDef = body.definingRow(b);
			if (a == lo && bDef >= 0 && body.opcode(bDef) == IrOpcode.ConstInt && body.aux(bDef) == 1)
				return true;
			if (b == lo && aDef >= 0 && body.opcode(aDef) == IrOpcode.ConstInt && body.aux(aDef) == 1)
				return true;
		}
		var loDef = body.definingRow(lo);
		if (loDef >= 0 && body.opcode(loDef) == IrOpcode.Sub && body.operandCount(loDef) == 2) {
			var a = body.resolve(body.operand(loDef, 0)), b = body.resolve(body.operand(loDef, 1));
			var bDef = body.definingRow(b);
			if (a == hi && bDef >= 0 && body.opcode(bDef) == IrOpcode.ConstInt && body.aux(bDef) == 1)
				return true;
		}
		return false;
	}

	static function simplifyI32(body:IrBody, row:Int, op:IrOpcode, i32:Int):IrValueId {
		var left = body.resolve(body.operand(row, 0)),
			right = body.resolve(body.operand(row, 1));
		if (body.valueTypeId(left) != i32 || body.valueTypeId(right) != i32)
			return IrValueId.of(-1);
		var leftDef = body.definingRow(left),
			rightDef = body.definingRow(right),
			leftConst = leftDef >= 0 && body.opcode(leftDef) == IrOpcode.ConstInt,
			rightConst = rightDef >= 0 && body.opcode(rightDef) == IrOpcode.ConstInt;
		return switch op {
			case IrOpcode.Add:
				if (rightConst && body.aux(rightDef) == 0) left;
				else if (leftConst && body.aux(leftDef) == 0) right;
				else if (rightConst && leftDef >= 0 && body.opcode(leftDef) == IrOpcode.Sub)
					cancelInverse(body, leftDef, body.aux(rightDef), i32, false);
				else if (leftConst && rightDef >= 0 && body.opcode(rightDef) == IrOpcode.Sub)
					cancelInverse(body, rightDef, body.aux(leftDef), i32, false);
				else IrValueId.of(-1);
			case IrOpcode.Sub:
				if (rightConst && body.aux(rightDef) == 0) left;
				else if (rightConst && leftDef >= 0 && body.opcode(leftDef) == IrOpcode.Add)
					cancelInverse(body, leftDef, body.aux(rightDef), i32, true);
				else IrValueId.of(-1);
			case IrOpcode.Mul:
				if (rightConst && body.aux(rightDef) == 1) left;
				else if (leftConst && body.aux(leftDef) == 1) right;
				else IrValueId.of(-1);
			case IrOpcode.BitOr, IrOpcode.BitXor:
				if (rightConst && body.aux(rightDef) == 0) left;
				else if (leftConst && body.aux(leftDef) == 0) right;
				else IrValueId.of(-1);
			case IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight:
				rightConst && body.aux(rightDef) == 0 ? left : IrValueId.of(-1);
			default:
				IrValueId.of(-1);
		};
	}

	/** Matches `(x + c) - c -> x` (`commutative = true`) and `(x - c) + c -> x` (`commutative = false`). */
	static function cancelInverse(body:IrBody, innerRow:Int, outerConst:Int, i32:Int, commutative:Bool):IrValueId {
		if (body.operandCount(innerRow) != 2)
			return IrValueId.of(-1);
		var a = body.resolve(body.operand(innerRow, 0)), b = body.resolve(body.operand(innerRow, 1));
		if (body.valueTypeId(a) != i32 || body.valueTypeId(b) != i32)
			return IrValueId.of(-1);
		var bDef = body.definingRow(b);
		if (bDef >= 0 && body.opcode(bDef) == IrOpcode.ConstInt && body.aux(bDef) == outerConst)
			return a;
		if (commutative) {
			var aDef = body.definingRow(a);
			if (aDef >= 0 && body.opcode(aDef) == IrOpcode.ConstInt && body.aux(aDef) == outerConst)
				return b;
		}
		return IrValueId.of(-1);
	}

	/**
	 * Folds `Add(x, y)` on `F64` into `Int64ToFloat(Add(ix, iy))` when both operands are exact integers whose sum
	 * magnitude is provably `<= 2^53` (and at least one is a runtime `IntToFloat`/`Int64ToFloat`).
	 */
	static function tryFoldExactIntFloatAdd(body:IrBody, block:Int, row:Int, next:Int, f64:Int, i32:Int,
			i64:Int):Bool {
		var left = body.resolve(body.operand(row, 0)),
			right = body.resolve(body.operand(row, 1));
		if (body.valueTypeId(left) != f64 || body.valueTypeId(right) != f64)
			return false;
		var leftBound = exactFloatIntBound(body, left, i32, i64);
		if (leftBound < 0)
			return false;
		var rightBound = exactFloatIntBound(body, right, i32, i64);
		if (rightBound < 0 || leftBound + rightBound > EXACT_F64_INT_MAX)
			return false;
		if (isConstFloatInt(body, left) && isConstFloatInt(body, right))
			return false;
		var where = body.position(row);
		var leftI64 = materializeExactInt64(body, block, row, left, i32, i64, where);
		var rightI64 = materializeExactInt64(body, block, row, right, i32, i64, where);
		if (!leftI64.exists() || !rightI64.exists())
			return false;
		var sum = body.newValue("strength.i64sum", i64);
		body.beginRow();
		body.pushOperand(leftI64);
		body.pushOperand(rightI64);
		var addRow = body.endRow(IrOpcode.Add, sum, 0, where);
		body.linkBefore(block, row, addRow);
		body.beginRow();
		body.pushOperand(sum);
		var castRow = body.endRow(IrOpcode.Int64ToFloat, body.output(row), 0, where);
		body.removeRow(block, row);
		body.linkBefore(block, next, castRow);
		return true;
	}

	static function isConstFloatInt(body:IrBody, value:IrValueId):Bool {
		var def = body.definingRow(value);
		return def >= 0 && body.opcode(def) == IrOpcode.ConstFloat;
	}

	static function exactFloatIntBound(body:IrBody, value:IrValueId, i32:Int, i64:Int):Float {
		var def = body.definingRow(value);
		if (def < 0)
			return -1.0;
		return switch body.opcode(def) {
			case IrOpcode.IntToFloat if (body.operandCount(def) == 1
				&& body.valueTypeId(body.resolve(body.operand(def, 0))) == i32):
				EXACT_I32_BOUND;
			case IrOpcode.Int64ToFloat if (body.operandCount(def) == 1
				&& body.valueTypeId(body.resolve(body.operand(def, 0))) == i64):
				exactInt64Bound(body, body.resolve(body.operand(def, 0)), i32, i64, 4);
			case IrOpcode.ConstFloat:
				var v = body.float(def);
				if (v == 0.0 || !Math.isFinite(v)) -1.0;
				else {
					var a = v < 0 ? -v : v;
					a <= 2147483647.0 && (Math.trunc(v):Float) == v ? a : -1.0;
				}
			default:
				-1.0;
		};
	}

	static function exactInt64Bound(body:IrBody, value:IrValueId, i32:Int, i64:Int, depth:Int):Float {
		if (depth <= 0 || body.valueTypeId(value) != i64)
			return -1.0;
		var def = body.definingRow(value);
		if (def < 0)
			return -1.0;
		return switch body.opcode(def) {
			case IrOpcode.IntToInt64 if (body.operandCount(def) == 1
				&& body.valueTypeId(body.resolve(body.operand(def, 0))) == i32):
				EXACT_I32_BOUND;
			case IrOpcode.ConstInt64:
				var hi = body.auxInt(def, 0), lo = body.auxInt(def, 1);
				if (hi == 0 && lo >= 0) lo;
				else if (hi == -1 && lo < 0) -(lo:Float);
				else -1.0;
			case IrOpcode.Add if (body.operandCount(def) == 2):
				var a = exactInt64Bound(body, body.resolve(body.operand(def, 0)), i32, i64, depth - 1);
				if (a < 0) -1.0;
				else {
					var b = exactInt64Bound(body, body.resolve(body.operand(def, 1)), i32, i64, depth - 1);
					b < 0 || a + b > EXACT_F64_INT_MAX ? -1.0 : a + b;
				}
			default:
				-1.0;
		};
	}

	static function materializeExactInt64(body:IrBody, block:Int, beforeRow:Int, value:IrValueId, i32:Int,
			i64:Int, where:IrPosition):IrValueId {
		var def = body.definingRow(value);
		if (def < 0)
			return IrValueId.of(-1);
		return switch body.opcode(def) {
			case IrOpcode.Int64ToFloat:
				body.resolve(body.operand(def, 0));
			case IrOpcode.IntToFloat:
				var out = body.newValue("strength.i64", i64);
				body.beginRow();
				body.pushOperand(body.resolve(body.operand(def, 0)));
				var conv = body.endRow(IrOpcode.IntToInt64, out, 0, where);
				body.linkBefore(block, beforeRow, conv);
				out;
			case IrOpcode.ConstFloat:
				var iv = Math.trunc(body.float(def));
				if ((iv:Float) != body.float(def))
					return IrValueId.of(-1);
				var hi = iv < 0 ? -1 : 0;
				var out = body.newValue("strength.i64const", i64);
				var start = body.pushInt(hi);
				body.pushInt(iv);
				var cRow = body.endRow(IrOpcode.ConstInt64, out, start, where);
				body.linkBefore(block, beforeRow, cRow);
				out;
			default:
				IrValueId.of(-1);
		};
	}

	/** A normal binary power of two whose reciprocal is also normal. */
	public static function exactNormalReciprocal(value:Float):Bool {
		var bits = std.bytes.Bytes.alloc(8);
		bits.setDouble(0, value);
		var low = bits.getInt32(0), high = bits.getInt32(4);
		var exponent = (high >>> 20) & 0x7ff;
		return exponent > 0 && exponent <= 2045 && (high & 0xfffff) == 0 && low == 0;
	}
}
