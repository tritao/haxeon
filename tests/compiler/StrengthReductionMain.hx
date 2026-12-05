import compiler.ir.codec.IrBodyCodec;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.passes.cleanup.IrStrengthReduction;
import haxe.io.FPHelper;

class StrengthReductionMain {
	/** The pass on a copy of `fn`'s body: `fn` itself when it changes nothing, else the function the edited copy is. */
	static function reduce(fn:IrFunction):IrFunction {
		var body = fn.body.thaw();
		return IrStrengthReduction.runBody(body) ? IrFunction.ofBody(body.freeze(true)) : fn;
	}

	static function expect(ok:Bool, message:String):Void {
		if (!ok)
			throw message;
	}

	static function build(divisor:Float, leftConstant:Bool = false):IrFunction {
		var builder = new IrBuilder(),
			x = builder.argument("x", F64),
			constant = builder.constFloat(divisor);
		var result = leftConstant ? builder.div(constant, x) : builder.div(x, constant);
		builder.returnValue(result);
		return builder.finish("test", F64, Ordinary);
	}

	static function operations(fn:IrFunction):{divides:Int, multiplies:Int, reciprocal:Null<Float>} {
		var body = fn.body, reciprocal:Null<Float> = null, multiplies = IrRows.of(fn, IrOpcode.Mul);
		for (row in multiplies) {
			var constant = body.definingRow(body.operand(row, 1));
			if (constant >= 0 && body.opcode(constant) == IrOpcode.ConstFloat)
				reciprocal = body.float(constant);
		}
		return {divides: IrRows.count(fn, IrOpcode.Div), multiplies: multiplies.length, reciprocal: reciprocal};
	}

	static function sameBits(a:Float, b:Float):Bool {
		var aa = FPHelper.doubleToI64(a), bb = FPHelper.doubleToI64(b);
		return aa.high == bb.high && aa.low == bb.low;
	}

	static function main():Void {
		for (divisor in [2.0, 0.5, 1024.0, -4.0, Math.pow(2, -1022), Math.pow(2, 1022)]) {
			var source = build(divisor),
				encoded = IrBodyCodec.encode(source),
				result = reduce(source),
				ops = operations(result);
			expect(ops.divides == 0 && ops.multiplies == 1, "power of two must become multiply: " + divisor);
			expect(ops.reciprocal != null && sameBits(ops.reciprocal, 1.0 / divisor), "reciprocal bits: " + divisor);
			expect(encoded.compare(IrBodyCodec.encode(source)) == 0, "input mutation: " + divisor);
			expect(reduce(result) == result, "identity after rewrite: " + divisor);
		}
		for (divisor in [
			0.0,
			-0.0,
			3.0,
			10.0,
			Math.NaN,
			Math.POSITIVE_INFINITY,
			Math.pow(2, -1023),
			Math.pow(2, 1023)
		]) {
			var source = build(divisor),
				result = reduce(source),
				ops = operations(result);
			expect(result == source && ops.divides == 1 && ops.multiplies == 0, "must retain divide: " + divisor);
		}
		var left = build(2.0, true);
		expect(reduce(left) == left, "constant numerator");
	}
}
