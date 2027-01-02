package compiler.backend.wasm.lower;

import compiler.backend.wasm.WasmFunctionMemo;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrValueId;

/**
 * What the Wasm targets rewrite in the final IR before the backend reads it (`CodegenBackendSession.lowerIr`): each signed
 * `I32` remainder by a constant `2^k` or `-2^k`, `k >= 1`, becomes shifts and masks, the dividend less the multiple of the
 * divisor nearest it towards zero, which adding `2^k - 1` to a negative dividend finds. An optimizing tier does this itself;
 * a baseline tier divides, and V8 keeps a running loop in its baseline tier.
 *
 * The given program and its functions are never edited, as caches and other builds hold them: a function with such a remainder
 * is replaced, in a copy of the program, by one made from a copy of its body. `memo` keeps what a function was made into, so
 * that an unchanged function stays the same object from one build to the next.
 */
class WasmIrLowering {
	/** `program` itself when it has no such remainder. */
	public static function run(program:IrProgram, ?memo:WasmFunctionMemo):IrProgram {
		var functions = program.functions, result:Null<IrProgram> = null;
		for (index in 0...functions.length) {
			var fn = functions[index];
			if (!fn.mayContain(IrOpcode.Mod))
				continue;
			var lowered = memo == null ? null : memo.find(fn);
			if (lowered == null) {
				lowered = lower(fn);
				if (memo != null)
					lowered = memo.keep(fn, lowered);
			}
			if (lowered == fn)
				continue;
			if (result == null)
				result = program.copy();
			result.functions[index] = lowered;
		}
		return result ?? program;
	}

	/** `fn` itself when it has no such remainder. */
	static function lower(fn:IrFunction):IrFunction {
		var source = fn.encodedBody();
		if (!hasRemainder(source))
			return fn;
		// A copy may number the rows anew, so it is walked again.
		var edit = IrBodyEdit.openCopy(source), body = edit.acquire();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var exponent = remainderExponent(body, row);
				if (exponent != 0)
					reduce(body, block, row, exponent);
				row = body.nextRow(row);
			}
		}
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofBody(edit.publish(false), fn);
	}

	static function hasRemainder(body:IrBody):Bool {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (remainderExponent(body, row) != 0)
					return true;
				row = body.nextRow(row);
			}
		}
		return false;
	}

	/** `k` when `row` is a signed `I32` remainder by a constant `2^k` or `-2^k` with `k >= 1`, else 0. */
	static function remainderExponent(body:IrBody, row:Int):Int {
		if (body.opcode(row) != IrOpcode.Mod || !body.valueType(body.output(row)).match(I32))
			return 0;
		var definition = body.definingRow(body.operand(row, 1));
		if (definition < 0 || body.opcode(definition) != IrOpcode.ConstInt)
			return 0;
		var divisor = body.aux(definition);
		// The most negative `Int` is its own negation, and its bits are already those of `2^31`.
		var magnitude = divisor < 0 ? -divisor : divisor;
		if (magnitude & (magnitude - 1) != 0)
			return 0;
		for (exponent in 1...32)
			if (magnitude == (1 << exponent))
				return exponent;
		return 0;
	}

	/** Makes the remainder at `row`, of `block`, a subtraction of values computed ahead of it. */
	static function reduce(body:IrBody, block:Int, row:Int, exponent:Int):Void {
		var type = body.typeId(I32), position = body.position(row), dividend = body.operand(row, 0);
		function emit(opcode:IrOpcode, aux:Int, left:Null<IrValueId>, right:Null<IrValueId>):IrValueId {
			var output = body.newValue("", type);
			body.beginRow();
			if (left != null && right != null) {
				body.pushOperand(left);
				body.pushOperand(right);
			}
			body.linkBefore(block, row, body.endRow(opcode, output, aux, position));
			return output;
		}
		function constant(value:Int):IrValueId
			return emit(IrOpcode.ConstInt, value, null, null);
		var sign = emit(IrOpcode.ShiftRight, 0, dividend, constant(31)),
			bias = emit(IrOpcode.UnsignedShiftRight, 0, sign, constant(32 - exponent)),
			sum = emit(IrOpcode.Add, 0, dividend, bias),
			multiple = emit(IrOpcode.BitAnd, 0, sum, constant(-1 << exponent));
		body.setOperation(row, IrOpcode.Sub, 0);
		body.setOperand(row, 1, multiple);
	}
}
