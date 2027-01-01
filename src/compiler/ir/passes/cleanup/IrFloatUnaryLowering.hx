package compiler.ir.passes.cleanup;

import compiler.ir.IrBody;
import compiler.ir.IrOpcode;
import compiler.ir.IrOpcode.IrFloatUnaryOp;

/**
 * Lowers exact IEEE-754 unary math runtime calls (`__math_sqrt`, `__math_abs`, `__math_ffloor`,
 * `__math_fceil`, `__math_ftrunc`) to `IrOpcode.FloatUnary`. Runs before SCCP/GVN/LICM so those
 * passes fold, CSE, and hoist float unary ops uniformly across all targets.
 *
 * `Math.fround` is intentionally NOT lowered to `IrFloatUnaryOp.Nearest` because Haxe `fround`
 * rounds half toward +Infinity rather than IEEE ties-to-even. `Math.floor`/`Math.ceil` return `Int`
 * and are left as-is.
 */
class IrFloatUnaryLowering {
	public static inline function mayHaveCandidates(body:IrBody):Bool
		return body.mayContain(IrOpcode.Call);

	/** Returns the `IrFloatUnaryOp` for call `row`, or -1 if not an exact IEEE float unary call. */
	public static function matchOp(body:IrBody, row:Int):Int {
		if (body.opcode(row) != IrOpcode.Call || body.operandCount(row) != 1)
			return -1;
		var out = body.output(row);
		if (!out.exists())
			return -1;
		var outType = body.valueType(out);
		var argType = body.valueType(body.operand(row, 0));
		if ((!outType.match(F64) && !outType.match(F32)) || !argType.equals(outType))
			return -1;
		return switch body.symbol(row).name {
			case "__math_sqrt": IrFloatUnaryOp.Sqrt;
			case "__math_abs": IrFloatUnaryOp.Abs;
			case "__math_ffloor": IrFloatUnaryOp.Floor;
			case "__math_fceil": IrFloatUnaryOp.Ceil;
			case "__math_ftrunc": IrFloatUnaryOp.Trunc;
			default: -1;
		};
	}

	/** Read-only pre-check to avoid thawing bodies with no matching math calls. */
	public static function hasCandidate(body:IrBody):Bool {
		if (!mayHaveCandidates(body))
			return false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (matchOp(body, row) >= 0)
					return true;
				row = body.nextRow(row);
			}
		}
		return false;
	}

	/** Rewrites matching math calls in `body` to `IrOpcode.FloatUnary`. Returns the count lowered. */
	public static function runBody(body:IrBody):Int {
		var count = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				var op = matchOp(body, row);
				if (op >= 0) {
					var out = body.output(row);
					var arg = body.operand(row, 0);
					var pos = body.position(row);
					body.beginRow();
					body.pushOperand(arg);
					var replacement = body.endRow(IrOpcode.FloatUnary, out, op, pos);
					body.linkAfter(block, row, replacement);
					body.removeRow(block, row);
					count++;
				}
				row = next;
			}
		}
		return count;
	}
}
