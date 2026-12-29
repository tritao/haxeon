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
	 * 2. Exact two's-complement `I32` algebraic identities (`x + 0`, `0 + x`, `x - 0`, `(x + c) - c`, `(x - c) + c`,
	 *    `x * 1`, `1 * x`, `x | 0`, `x ^ 0`, `x << 0`, `x >> 0`, `x >>> 0`) simplify directly to `x`.
	 */
	public static function runBody(body:IrBody):Bool {
		var hasDiv = body.mayContain(IrOpcode.Div);
		var hasIntIdentity = body.mayContain(IrOpcode.ConstInt)
			&& (body.mayContain(IrOpcode.Add) || body.mayContain(IrOpcode.Sub) || body.mayContain(IrOpcode.Mul)
			|| body.mayContain(IrOpcode.BitOr) || body.mayContain(IrOpcode.BitXor)
			|| body.mayContain(IrOpcode.ShiftLeft) || body.mayContain(IrOpcode.ShiftRight)
			|| body.mayContain(IrOpcode.UnsignedShiftRight));
		if (!hasDiv && !hasIntIdentity)
			return false;
		var f64 = body.typeId(F64), i32 = body.typeId(I32), changed = false, aliased = false;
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
						changed = true;
					}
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

	/** A normal binary power of two whose reciprocal is also normal. */
	public static function exactNormalReciprocal(value:Float):Bool {
		var bits = std.bytes.Bytes.alloc(8);
		bits.setDouble(0, value);
		var low = bits.getInt32(0), high = bits.getInt32(4);
		var exponent = (high >>> 20) & 0x7ff;
		return exponent > 0 && exponent <= 2045 && (high & 0xfffff) == 0 && low == 0;
	}
}
