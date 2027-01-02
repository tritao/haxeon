import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.passes.cleanup.IrStrengthReduction;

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
		var aa = runtime.FloatBits.toInt64(a), bb = runtime.FloatBits.toInt64(b);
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
		verifyIntIdentities();
		verifyEvenHalf();
	}

	static function verifyEvenHalf():Void {
		// ((i + j) * (i + j + 1)) / 2.0 -> ShiftRight(1) + IntToFloat.
		var builder = new IrBuilder(),
			i = builder.argument("i", I32),
			j = builder.argument("j", I32),
			sum = builder.add(i, j),
			prod = builder.mul(sum, builder.add(sum, builder.constInt(1)));
		builder.returnValue(builder.div(builder.intToFloat(prod), builder.constFloat(2.0)));
		var fn = builder.finish("even_triangle", F64, Ordinary),
			reduced = reduce(fn);
		expect(IrRows.count(reduced, IrOpcode.Div) == 0, "even triangle / 2.0 drops Div");
		expect(IrRows.count(reduced, IrOpcode.ShiftRight) == 1, "even triangle / 2.0 uses ShiftRight by 1");
		expect(IrRows.count(reduced, IrOpcode.Mul) == 1, "only integer Mul remains");

		// (x << 1) * 0.5 -> ShiftRight(1) + IntToFloat.
		var b2 = new IrBuilder(),
			x = b2.argument("x", I32),
			evenShift = b2.shiftLeft(x, b2.constInt(1));
		b2.returnValue(b2.mul(b2.intToFloat(evenShift), b2.constFloat(0.5)));
		var r2 = reduce(b2.finish("even_shift", F64, Ordinary));
		expect(IrRows.count(r2, IrOpcode.ShiftRight) == 1 && IrRows.count(r2, IrOpcode.Mul) == 0,
			"even shift * 0.5 uses ShiftRight by 1");

		// Arbitrary i32 * 0.5 must NOT be rewritten.
		var b3 = new IrBuilder(), y = b3.argument("y", I32);
		b3.returnValue(b3.mul(b3.intToFloat(y), b3.constFloat(0.5)));
		var f3 = b3.finish("odd_maybe", F64, Ordinary);
		expect(reduce(f3) == f3, "unproven i32 * 0.5 must stay Mul");
	}

	static function verifyIntIdentities():Void {
		// (x + 1) - 1 -> x, 0 + x -> x, x - 0 -> x, x * 1 -> x, x | 0 -> x, x ^ 0 -> x, x << 0 -> x.
		var builder = new IrBuilder(),
			x = builder.argument("x", I32),
			v0 = builder.add(builder.constInt(0), x),
			v1 = builder.sub(builder.add(v0, builder.constInt(1)), builder.constInt(1)),
			v2 = builder.add(builder.sub(v1, builder.constInt(7)), builder.constInt(7)),
			v3 = builder.mul(v2, builder.constInt(1)),
			v4 = builder.bitOr(v3, builder.constInt(0)),
			v5 = builder.bitXor(v4, builder.constInt(0)),
			v6 = builder.shiftLeft(v5, builder.constInt(0)),
			v7 = builder.sub(v6, builder.constInt(0));
		builder.returnValue(v7);
		var source = builder.finish("identities", I32, Ordinary),
			result = reduce(source);
		expect(IrRows.count(result, IrOpcode.Add) == 1 && IrRows.count(result, IrOpcode.Sub) == 1,
			"outer inverse Add/Sub simplify directly to x while inner rows become dead pure values");
		expect(IrRows.count(result, IrOpcode.Mul) == 0 && IrRows.count(result, IrOpcode.BitOr) == 0
			&& IrRows.count(result, IrOpcode.BitXor) == 0 && IrRows.count(result, IrOpcode.ShiftLeft) == 0,
			"neutral Mul/BitOr/BitXor/ShiftLeft identities are eliminated");
		var ret = result.body.terminatorRow(0);
		expect(result.body.operand(ret, 0) == result.body.argument(0),
			"identity chain simplifies directly to argument x");
		// Non-matching constants must not cancel: (x + 1) - 2 stays.
		var keep = new IrBuilder(),
			y = keep.argument("y", I32);
		keep.returnValue(keep.sub(keep.add(y, keep.constInt(1)), keep.constInt(2)));
		var keepFn = keep.finish("keep", I32, Ordinary);
		expect(reduce(keepFn) == keepFn, "non-matching (y + 1) - 2 must not be eliminated");
	}
}
