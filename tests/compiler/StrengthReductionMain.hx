import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.passes.cleanup.IrIntFieldRanges;
import compiler.ir.passes.cleanup.IrStrengthReduction;

class StrengthReductionMain {
	/** The pass on a copy of `fn`'s body: `fn` itself when it changes nothing, else the function the edited copy is. */
	static function reduce(fn:IrFunction):IrFunction {
		var edit = IrBodyEdit.openCopy(fn.body), body = edit.acquire();
		if (IrStrengthReduction.runBody(body))
			return IrFunction.ofBody(edit.publish(true));
		edit.discard();
		return fn;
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
		verifyExactIntFloatAdd();
		verifyIntFieldRanges();
	}

	static function makeProgram(objects:Array<IrObject>, functions:Array<IrFunction>):IrProgram {
		var program = new IrProgram("");
		program.objects = objects;
		program.functions = functions;
		return program;
	}

	static function lcgProgram(mult:Int, inc:Int, modulus:Int, initVal:Int, reflectWrite:Bool = false,
			useDiv:Bool = false):IrProgram {
		var obj:IrObject = {
			name: "Rng",
			isValue: false,
			base: null,
			interfaces: [],
			fields: [{name: "rnd", type: I32}],
			methods: []
		};
		var bInit = new IrBuilder(), selfInit = bInit.argument("self", Obj(SymbolTable.intern("Rng")));
		bInit.fieldSet(selfInit, "rnd", bInit.constInt(initVal));
		bInit.returnVoid();
		var fInit = bInit.finish("Rng.new", Void, Ordinary);

		var bGen = new IrBuilder(), selfGen = bGen.argument("self", Obj(SymbolTable.intern("Rng")));
		var cur = bGen.fieldGet(selfGen, "rnd", I32);
		var expr = bGen.add(bGen.mul(cur, bGen.constInt(mult)), bGen.constInt(inc));
		var next = useDiv ? bGen.div(expr, bGen.constInt(modulus)) : bGen.mod(expr, bGen.constInt(modulus));
		bGen.fieldSet(selfGen, "rnd", next);
		bGen.returnValue(next);
		var fGen = bGen.finish("Rng.gen", I32, Ordinary);

		var fns = [fInit, fGen];
		if (reflectWrite) {
			var bRef = new IrBuilder(), d = bRef.argument("d", Dyn);
			bRef.call("__reflect_set_field", [d, bRef.constString("rnd"), bRef.constInt(-5)], Void);
			bRef.returnVoid();
			fns.push(bRef.finish("mutate", Void, Ordinary));
		}
		return makeProgram([obj], fns);
	}

	static function verifyIntFieldRanges():Void {
		// Positive: fasta LCG (rnd = 42; rnd = (rnd * 3877 + 29573) % 139968).
		var lcg = lcgProgram(3877, 29573, 139968, 42);
		expect(IrIntFieldRanges.run(lcg) == 1, "fasta LCG mod must rewrite to UnsignedMod");
		expect(IrRows.count(lcg.functions[1], IrOpcode.UnsignedMod) == 1
			&& IrRows.count(lcg.functions[1], IrOpcode.Mod) == 0,
			"LCG gen has UnsignedMod and no signed Mod");
		expect(IrIntFieldRanges.run(lcg) == 0, "IrIntFieldRanges must be idempotent");

		// Positive: BitAnd(x, 0xff) % 17.
		var bMask = new IrBuilder(), x = bMask.argument("x", I32);
		bMask.returnValue(bMask.mod(bMask.bitAnd(x, bMask.constInt(0xff)), bMask.constInt(17)));
		var pMask = makeProgram([], [bMask.finish("mask_mod", I32, Ordinary)]);
		expect(IrIntFieldRanges.run(pMask) == 1, "masked non-negative mod rewrites to UnsignedMod");

		// Positive: loop-carried phi `i = (i + 1) % 10`.
		var bLoop = new IrBuilder();
		var entry = bLoop.currentBlock();
		var header = bLoop.createBlock(), body = bLoop.createBlock(), exit = bLoop.createBlock();
		var zero = bLoop.constInt(0);
		var cond = bLoop.argument("cond", Bool);
		bLoop.jump(header);
		bLoop.select(header);
		var phi = bLoop.phi(I32, []);
		var step = bLoop.mod(bLoop.add(phi, bLoop.constInt(1)), bLoop.constInt(10));
		bLoop.branch(cond, body, exit);
		bLoop.select(body);
		bLoop.jump(header);
		bLoop.select(exit);
		bLoop.returnValue(step);
		// Populate phi inputs directly.
		var bodyEd = bLoop.finish("phi_mod", I32, Ordinary);
		var edit = IrBodyEdit.openCopy(bodyEd.body), thawed = edit.acquire();
		var phiRow = thawed.firstRow(header.id);
		thawed.addPhiInput(phiRow, entry.id, IrValueId.of(zero.id));
		thawed.addPhiInput(phiRow, body.id, IrValueId.of(step.id));
		var pLoop = makeProgram([], [IrFunction.ofOwnedBody(edit.publish(true), bodyEd)]);
		expect(IrIntFieldRanges.run(pLoop) == 1, "loop-carried bounded phi mod rewrites to UnsignedMod");

		// Negative: field initialized with negative value large enough to make operand negative (-10 * 3877 + 29573 = -9197 < 0).
		var neg = lcgProgram(3877, 29573, 139968, -10);
		expect(IrIntFieldRanges.run(neg) == 0, "negative-initialized field must keep signed Mod");

		// Negative: field arithmetic overflows int32_t (139967 * 100000 > INT32_MAX).
		var ovf = lcgProgram(100000, 1, 139968, 42);
		expect(IrIntFieldRanges.run(ovf) == 0, "overflowing LCG must keep signed Mod");

		// Negative: reflective write escapes field.
		var refl = lcgProgram(3877, 29573, 139968, 42, true);
		expect(IrIntFieldRanges.run(refl) == 0, "reflectively written field must keep signed Mod");

		// Negative: divisor <= 0.
		var negDiv = lcgProgram(3877, 29573, -139968, 42);
		expect(IrIntFieldRanges.run(negDiv) == 0, "negative divisor must keep signed Mod");
		var zeroDiv = lcgProgram(3877, 29573, 0, 42);
		expect(IrIntFieldRanges.run(zeroDiv) == 0, "zero divisor must keep signed Mod");

		// Regression: static field slot index larger than the writer function's value count must index valMax[val], not valMax[gSlot].
		var statics:Array<IrStaticField> = [];
		for (i in 0...32)
			statics.push({name: "S.f" + i, type: I32});
		var bSet = new IrBuilder();
		bSet.globalSet("S.f31", bSet.constInt(42));
		bSet.returnVoid();
		var bRead = new IrBuilder();
		var gv = bRead.globalGet("S.f31", I32);
		bRead.returnValue(bRead.mod(gv, bRead.constInt(17)));
		var pStatic = makeProgram([], [bSet.finish("S.set", Void, Ordinary), bRead.finish("S.read", I32, Ordinary)]);
		pStatic.staticFields = statics;
		expect(IrIntFieldRanges.run(pStatic) == 1,
			"high-slot static field write must join valMax[val] and rewrite Mod");
		expect(IrRows.count(pStatic.functions[1], IrOpcode.UnsignedMod) == 1
			&& IrRows.count(pStatic.functions[1], IrOpcode.Mod) == 0,
			"high-slot static field mod becomes UnsignedMod");

		// --- UnsignedDiv rewrites ---
		// Positive: BitAnd(x, 0xff) / 10 -> UnsignedDiv.
		var bMaskDiv = new IrBuilder(), xd = bMaskDiv.argument("x", I32);
		bMaskDiv.returnValue(bMaskDiv.div(bMaskDiv.bitAnd(xd, bMaskDiv.constInt(0xff)), bMaskDiv.constInt(10)));
		var pMaskDiv = makeProgram([], [bMaskDiv.finish("mask_div", I32, Ordinary)]);
		expect(IrIntFieldRanges.run(pMaskDiv) == 1, "masked non-negative div rewrites to UnsignedDiv");
		expect(IrRows.count(pMaskDiv.functions[0], IrOpcode.UnsignedDiv) == 1
			&& IrRows.count(pMaskDiv.functions[0], IrOpcode.Div) == 0,
			"mask_div has UnsignedDiv and no signed Div");
		expect(IrIntFieldRanges.run(pMaskDiv) == 0, "mask_div rewrite is idempotent");

		// Positive: non-negative bounded field / 100 -> UnsignedDiv.
		var lcgDiv = lcgProgram(1, 29573, 100, 42, false, true);
		expect(IrIntFieldRanges.run(lcgDiv) == 1, "LCG field div must rewrite to UnsignedDiv");
		expect(IrRows.count(lcgDiv.functions[1], IrOpcode.UnsignedDiv) == 1
			&& IrRows.count(lcgDiv.functions[1], IrOpcode.Div) == 0,
			"LCG div gen has UnsignedDiv and no signed Div");

		// Negative: growing field div (`(rnd * 3877 + 29573) / 100`) overflows int32_t and keeps signed Div.
		var growingDiv = lcgProgram(3877, 29573, 100, 42, false, true);
		expect(IrIntFieldRanges.run(growingDiv) == 0, "overflowing growing field div must keep signed Div");

		// Positive: loop-carried non-negative phi `i = (i + 1) / 3` -> UnsignedDiv.
		var bLoopDiv = new IrBuilder();
		var entryD = bLoopDiv.currentBlock();
		var headerD = bLoopDiv.createBlock(), bodyD = bLoopDiv.createBlock(), exitD = bLoopDiv.createBlock();
		var zeroD = bLoopDiv.constInt(0);
		var condD = bLoopDiv.argument("cond", Bool);
		bLoopDiv.jump(headerD);
		bLoopDiv.select(headerD);
		var phiD = bLoopDiv.phi(I32, []);
		var stepD = bLoopDiv.div(bLoopDiv.add(phiD, bLoopDiv.constInt(1)), bLoopDiv.constInt(3));
		bLoopDiv.branch(condD, bodyD, exitD);
		bLoopDiv.select(bodyD);
		bLoopDiv.jump(headerD);
		bLoopDiv.select(exitD);
		bLoopDiv.returnValue(stepD);
		var fnLoopDiv = bLoopDiv.finish("phi_div", I32, Ordinary);
		var editDiv = IrBodyEdit.openCopy(fnLoopDiv.body), thawedDiv = editDiv.acquire();
		var phiRowDiv = thawedDiv.firstRow(headerD.id);
		thawedDiv.addPhiInput(phiRowDiv, entryD.id, IrValueId.of(zeroD.id));
		thawedDiv.addPhiInput(phiRowDiv, bodyD.id, IrValueId.of(stepD.id));
		var pLoopDiv = makeProgram([], [IrFunction.ofOwnedBody(editDiv.publish(true), fnLoopDiv)]);
		expect(IrIntFieldRanges.run(pLoopDiv) == 1, "loop-carried non-negative phi div rewrites to UnsignedDiv");
		expect(IrRows.count(pLoopDiv.functions[0], IrOpcode.UnsignedDiv) == 1
			&& IrRows.count(pLoopDiv.functions[0], IrOpcode.Div) == 0,
			"phi_div has UnsignedDiv and no signed Div");

		// Negative: negative dividend keeps signed Div.
		var bNegDivend = new IrBuilder(), negX = bNegDivend.argument("x", I32);
		bNegDivend.returnValue(bNegDivend.div(negX, bNegDivend.constInt(3)));
		var pNegDivend = makeProgram([], [bNegDivend.finish("neg_divend", I32, Ordinary)]);
		expect(IrIntFieldRanges.run(pNegDivend) == 0, "unknown-sign dividend must keep signed Div");

		// Negative: divisor <= 0 keeps signed Div.
		var negDivisor = lcgProgram(3877, 29573, -100, 42, false, true);
		expect(IrIntFieldRanges.run(negDivisor) == 0, "negative divisor must keep signed Div");
		var zeroDivisor = lcgProgram(3877, 29573, 0, 42, false, true);
		expect(IrIntFieldRanges.run(zeroDivisor) == 0, "zero divisor must keep signed Div");

		// Negative: F64 Div stays Div even when operands are non-negative constants.
		var bF64Div = new IrBuilder();
		bF64Div.returnValue(bF64Div.div(bF64Div.constFloat(10.0), bF64Div.constFloat(3.0)));
		var pF64Div = makeProgram([], [bF64Div.finish("f64_div", F64, Ordinary)]);
		expect(IrIntFieldRanges.run(pF64Div) == 0, "F64 Div must never rewrite to UnsignedDiv");
		expect(IrRows.count(pF64Div.functions[0], IrOpcode.Div) == 1, "F64 Div retained");

		// Negative: reflectively written field keeps signed Div.
		var reflDiv = lcgProgram(3877, 29573, 100, 42, true, true);
		expect(IrIntFieldRanges.run(reflDiv) == 0, "reflectively written field must keep signed Div");

		// Negative: overflowing arithmetic keeps signed Div.
		var ovfDiv = lcgProgram(100000, 1, 100, 42, false, true);
		expect(IrIntFieldRanges.run(ovfDiv) == 0, "overflowing LCG must keep signed Div");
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

	static function verifyExactIntFloatAdd():Void {
		// Positive: (IntToFloat(a) + IntToFloat(b)) + 1.0 folds to I64 adds + single Int64ToFloat.
		var b = new IrBuilder(),
			a = b.argument("a", I32),
			c = b.argument("c", I32),
			fa = b.intToFloat(a),
			fc = b.intToFloat(c),
			sum = b.add(b.add(fa, fc), b.constFloat(1.0));
		b.returnValue(sum);
		var result = reduce(b.finish("exact_i64_add", F64, Ordinary));
		expect(IrRows.count(result, IrOpcode.Int64ToFloat) == 2 && IrRows.count(result, IrOpcode.IntToInt64) == 2,
			"exact i32->f64 additions lower to i64 adds before Int64ToFloat");
		var f64Adds = 0;
		for (row in IrRows.of(result, IrOpcode.Add))
			if (result.body.valueType(result.body.output(row)).match(F64))
				f64Adds++;
		expect(f64Adds == 0, "no F64 Add remains in exact_i64_add");
		expect(reduce(result) == result, "exact_i64_add is idempotent");

		// Negative: non-integer constant stays F64 Add.
		var bNonInt = new IrBuilder(), x = bNonInt.argument("x", I32);
		bNonInt.returnValue(bNonInt.add(bNonInt.intToFloat(x), bNonInt.constFloat(1.5)));
		var fNonInt = bNonInt.finish("non_int_const", F64, Ordinary);
		expect(reduce(fNonInt) == fNonInt, "non-integer constant must stay F64 Add");

		// Negative: constant > INT32_MAX stays F64 Add.
		var bBig = new IrBuilder(), y = bBig.argument("y", I32);
		bBig.returnValue(bBig.add(bBig.intToFloat(y), bBig.constFloat(2147483648.0)));
		var fBig = bBig.finish("big_const", F64, Ordinary);
		expect(reduce(fBig) == fBig, "constant exceeding INT32_MAX must stay F64 Add");

		// Negative: arbitrary F64 + 1.0 stays F64 Add.
		var bF64 = new IrBuilder(), z = bF64.argument("z", F64);
		bF64.returnValue(bF64.add(z, bF64.constFloat(1.0)));
		var fF64 = bF64.finish("f64_add", F64, Ordinary);
		expect(reduce(fF64) == fF64, "arbitrary F64 + 1.0 must stay F64 Add");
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
