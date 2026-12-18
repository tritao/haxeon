import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrPosition;
import compiler.ir.IrVerifier;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.passes.arrays.IrBoundsCheckElimination;

class IrBoundsCheckEliminationMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function makeProgram(functions:Array<IrFunction>):IrProgram {
		var program = new IrProgram(functions[0].name);
		program.natives = [
			{
				name: "__array_alloc_i32",
				library: "haxeon_runtime",
				symbol: "__array_alloc_i32",
				arguments: [I32],
				result: Array(I32)
			},
			{
				name: "__array_pop_i32",
				library: "haxeon_runtime",
				symbol: "__array_pop_i32",
				arguments: [Array(I32)],
				result: I32
			},
			{
				name: "__array_resize_i32",
				library: "haxeon_runtime",
				symbol: "__array_resize_i32",
				arguments: [Array(I32), I32],
				result: Void
			}
		];
		program.functions = functions;
		return program;
	}

	static function countChecks(fn:IrFunction):{checked:Int, unchecked:Int} {
		var body = fn.encodedBody();
		var checked = 0, unchecked = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				if (op == IrOpcode.ArrayGet || op == IrOpcode.ArraySet) {
					if (body.aux(row) == IrBoundsCheckElimination.UNCHECKED_AUX)
						unchecked++;
					else
						checked++;
				}
				row = body.nextRow(row);
			}
		}
		return {checked: checked, unchecked: unchecked};
	}

	static function unsignedLess(b:IrBuilder, a:IrValue, c:IrValue):IrValue {
		var out = b.freshValue("ult", Bool);
		b.rowsIn(b.currentBlock()).binary(IrOpcode.UnsignedLess, out, a, c, IrPosition.ofInt(0));
		return out;
	}

	static function runPass(fn:IrFunction):IrFunction
		return IrBoundsCheckElimination.rewriteBody(fn, new IrPassScratch());

	static function makeHelperOpaque():IrFunction {
		var b = new IrBuilder();
		var _arr = b.argument("arr", Array(I32));
		b.returnValue(b.constInt(0));
		return b.finish("opaque", I32, Ordinary);
	}

	/** Helper that builds `[10, 20, 30, 40]` and calls `target` with extra int args. */
	static function makeDriver(targetName:String, extraInts:Array<Int>):IrFunction {
		var b = new IrBuilder();
		var arr = b.call("__array_alloc_i32", [b.constInt(4)], Array(I32));
		b.arraySet(arr, b.constInt(0), b.constInt(10));
		b.arraySet(arr, b.constInt(1), b.constInt(20));
		b.arraySet(arr, b.constInt(2), b.constInt(30));
		b.arraySet(arr, b.constInt(3), b.constInt(40));
		var callArgs = [arr];
		for (v in extraInts)
			callArgs.push(b.constInt(v));
		var res = b.call(targetName, callArgs, I32);
		b.returnValue(res);
		return b.finish("main", I32, Ordinary);
	}

	static function verifyAndRun(fn:IrFunction, extraFunctions:Array<IrFunction>, driver:IrFunction,
			expectedResult:Int, label:String):Void {
		var fns = [driver, fn].concat(extraFunctions);
		var prog = makeProgram(fns);
		IrVerifier.verify(prog);
		var interp = new IrInterpreter(prog);
		var got:Dynamic = interp.run("main", []);
		expect(got == expectedResult, '$label: expected $expectedResult, got $got');
	}

	// ---- Positive tests (MUST eliminate) ----

	static function testCountedLoopPostIncrement():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		var len = b.arraySize(arr);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		var cond = b.less(i, len);
		b.branch(cond, bodyBlock, exit);

		b.select(bodyBlock);
		var elem = b.arrayGet(arr, i, I32);
		b.arraySet(arr, i, b.add(elem, one));
		var nextSum = b.add(sum, elem);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var raw = b.finish("sum_post", I32, Ordinary);
		raw.freeze(new IrBodyBuilder());
		var before = IrBodyCodec.encode(raw);
		var fn = runPass(raw);
		expect(before.compare(IrBodyCodec.encode(raw)) == 0, "frozen input function must not be mutated");
		var c = countChecks(fn);
		expect(c.checked == 0 && c.unchecked == 2, 'post-inc loop: expected 0 checked / 2 unchecked, got $c');
		verifyAndRun(fn, [], makeDriver("sum_post", []), 100, "sum_post");
	}

	static function testCountedLoopPreIncrement():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var minusOne = b.constInt(-1);
		var zero = b.constInt(0);
		var one = b.constInt(1);
		var len = b.arraySize(arr);
		b.jump(header);

		b.select(header);
		var phiInputs:Array<IrPhiInput> = [{block: entry.id, value: minusOne}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var phi = b.phi(I32, phiInputs);
		var sum = b.phi(I32, sumInputs);
		var i = b.add(phi, one);
		var cond = b.less(i, len);
		b.branch(cond, bodyBlock, exit);

		b.select(bodyBlock);
		var elem = b.arrayGet(arr, i, I32);
		var nextSum = b.add(sum, elem);
		b.jump(header);

		phiInputs.push({block: bodyBlock.id, value: i});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("sum_pre", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 0 && c.unchecked == 1, 'pre-inc loop: expected 0 checked / 1 unchecked, got $c');
		verifyAndRun(fn, [], makeDriver("sum_pre", []), 100, "sum_pre");
	}

	static function testCountedLoopGuardedLimit():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var n = b.argument("n", I32);
		var preheader = b.createBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();
		var bail = b.createBlock();

		var len = b.arraySize(arr);
		var ok = b.lessEqual(n, len);
		b.branch(ok, preheader, bail);

		b.select(bail);
		b.returnValue(b.constInt(-1));

		b.select(preheader);
		var zero = b.constInt(0);
		var one = b.constInt(1);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: preheader.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: preheader.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, n), bodyBlock, exit);

		b.select(bodyBlock);
		var elem = b.arrayGet(arr, i, I32);
		var nextSum = b.add(sum, elem);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("sum_guarded_n", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 0 && c.unchecked == 1, 'guarded n loop: expected 0 checked / 1 unchecked, got $c');
		verifyAndRun(fn, [], makeDriver("sum_guarded_n", [3]), 60, "sum_guarded_n");
	}

	static function testCountedLoopLengthMinusOne():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		var limit = b.sub(b.arraySize(arr), one);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, limit), bodyBlock, exit);

		b.select(bodyBlock);
		var elem = b.arrayGet(arr, i, I32);
		var nextSum = b.add(sum, elem);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("sum_len_minus_1", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 0 && c.unchecked == 1, 'len-1 loop: expected 0 checked / 1 unchecked, got $c');
		verifyAndRun(fn, [], makeDriver("sum_len_minus_1", []), 60, "sum_len_minus_1");
	}

	static function testDominatedExplicitGuard():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var idx = b.argument("idx", I32);
		var checkUpper = b.createBlock();
		var inBounds = b.createBlock();
		var outOfBounds = b.createBlock();

		// if (idx < 0) goto outOfBounds else checkUpper
		b.branch(b.less(idx, b.constInt(0)), outOfBounds, checkUpper);

		b.select(checkUpper);
		var len = b.arraySize(arr);
		b.branch(b.less(idx, len), inBounds, outOfBounds);

		b.select(inBounds);
		b.returnValue(b.arrayGet(arr, idx, I32));

		b.select(outOfBounds);
		b.returnValue(b.constInt(-1));

		var fn = runPass(b.finish("guarded_get", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 0 && c.unchecked == 1, 'explicit guard: expected 0 checked / 1 unchecked, got $c');
		verifyAndRun(fn, [], makeDriver("guarded_get", [2]), 30, "guarded_get_ok");
		verifyAndRun(fn, [], makeDriver("guarded_get", [-1]), -1, "guarded_get_neg");
		verifyAndRun(fn, [], makeDriver("guarded_get", [4]), -1, "guarded_get_oob");
	}

	static function testDominatedUnsignedGuard():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var idx = b.argument("idx", I32);
		var inBounds = b.createBlock();
		var outOfBounds = b.createBlock();

		var len = b.arraySize(arr);
		b.branch(unsignedLess(b, idx, len), inBounds, outOfBounds);

		b.select(inBounds);
		b.returnValue(b.arrayGet(arr, idx, I32));

		b.select(outOfBounds);
		b.returnValue(b.constInt(-1));

		var fn = runPass(b.finish("unsigned_guard", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 0 && c.unchecked == 1, 'unsigned guard: expected 0 checked / 1 unchecked, got $c');
		verifyAndRun(fn, [], makeDriver("unsigned_guard", [1]), 20, "unsigned_guard");
	}

	static function testConstIndexOnAlloc():Void {
		var b = new IrBuilder();
		var arr = b.call("__array_alloc_i32", [b.constInt(4)], Array(I32));
		b.arraySet(arr, b.constInt(0), b.constInt(11));
		b.arraySet(arr, b.constInt(3), b.constInt(31));
		var a = b.arrayGet(arr, b.constInt(0), I32);
		var c = b.arrayGet(arr, b.constInt(3), I32);
		b.returnValue(b.add(a, c));

		var fn = runPass(b.finish("const_alloc", I32, Ordinary));
		var counts = countChecks(fn);
		expect(counts.checked == 0 && counts.unchecked == 4,
			'const alloc: expected 0 checked / 4 unchecked, got $counts');
		var prog = makeProgram([fn]);
		IrVerifier.verify(prog);
		var interp = new IrInterpreter(prog);
		var got:Dynamic = interp.run("const_alloc", []);
		expect(got == 42, 'const_alloc: expected 42, got $got');
	}

	static function testConstIndexOnGuardedLength():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var ok = b.createBlock();
		var fail = b.createBlock();

		// if (arr.length < 3) goto fail else ok
		b.branch(b.less(b.arraySize(arr), b.constInt(3)), fail, ok);

		b.select(ok);
		b.returnValue(b.arrayGet(arr, b.constInt(2), I32));

		b.select(fail);
		b.returnValue(b.constInt(-1));

		var fn = runPass(b.finish("const_guarded_len", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 0 && c.unchecked == 1, 'const guarded len: expected 0 checked / 1 unchecked, got $c');
		verifyAndRun(fn, [], makeDriver("const_guarded_len", []), 30, "const_guarded_len");
	}

	static function testSameBlockRedundantAccess():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var idx = b.argument("idx", I32);
		var v = b.arrayGet(arr, idx, I32);
		var v2 = b.add(v, b.constInt(5));
		b.arraySet(arr, idx, v2);
		b.returnValue(b.arrayGet(arr, idx, I32));

		var fn = runPass(b.finish("redundant_same_block", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 1 && c.unchecked == 2, 'same block redundant: expected 1 checked / 2 unchecked, got $c');
		verifyAndRun(fn, [], makeDriver("redundant_same_block", [2]), 35, "redundant_same_block");
	}

	// ---- Negative tests / soundness counterexamples (MUST NOT eliminate) ----

	static function testNoElimCallInsideLoop():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		var len = b.arraySize(arr);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, len), bodyBlock, exit);

		b.select(bodyBlock);
		b.call("opaque", [arr], I32);
		var elem = b.arrayGet(arr, i, I32);
		var nextSum = b.add(sum, elem);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var raw = b.finish("loop_with_call", I32, Ordinary);
		var fn = runPass(raw);
		expect(fn == raw, "unchanged function should return same IrFunction reference (zero copy)");
		var c = countChecks(fn);
		expect(c.checked == 1 && c.unchecked == 0, 'loop with call MUST NOT eliminate: got $c');
		verifyAndRun(fn, [makeHelperOpaque()], makeDriver("loop_with_call", []), 100, "loop_with_call");
	}

	static function testNoElimPopInsideLoop():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		var len = b.arraySize(arr);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		b.branch(b.less(i, len), bodyBlock, exit);

		b.select(bodyBlock);
		b.call("__array_pop_i32", [arr], I32);
		b.arrayGet(arr, i, I32);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});

		b.select(exit);
		b.returnValue(zero);

		var fn = runPass(b.finish("loop_with_pop", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 1 && c.unchecked == 0, 'loop with pop MUST NOT eliminate: got $c');
		IrVerifier.verify(makeProgram([fn]));
	}

	static function testNoElimResizeInsideLoop():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		var len = b.arraySize(arr);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		b.branch(b.less(i, len), bodyBlock, exit);

		b.select(bodyBlock);
		b.call("__array_resize_i32", [arr, zero], Void);
		b.arrayGet(arr, i, I32);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});

		b.select(exit);
		b.returnValue(zero);

		var fn = runPass(b.finish("loop_with_resize", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 1 && c.unchecked == 0, 'loop with resize MUST NOT eliminate: got $c');
		IrVerifier.verify(makeProgram([fn]));
	}

	static function testNoElimNegativeStart():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var start = b.constInt(-1);
		var one = b.constInt(1);
		var len = b.arraySize(arr);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: start}];
		var i = b.phi(I32, iInputs);
		b.branch(b.less(i, len), bodyBlock, exit);

		b.select(bodyBlock);
		b.arrayGet(arr, i, I32);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});

		b.select(exit);
		b.returnValue(b.constInt(0));

		var fn = runPass(b.finish("neg_start_loop", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 1 && c.unchecked == 0, 'negative start MUST NOT eliminate: got $c');
		IrVerifier.verify(makeProgram([fn]));
	}

	static function testNoElimOffByOneLessEqual():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		var len = b.arraySize(arr);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		b.branch(b.lessEqual(i, len), bodyBlock, exit);

		b.select(bodyBlock);
		b.arrayGet(arr, i, I32);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});

		b.select(exit);
		b.returnValue(zero);

		var fn = runPass(b.finish("off_by_one", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 1 && c.unchecked == 0, 'off-by-one <= length MUST NOT eliminate: got $c');
		IrVerifier.verify(makeProgram([fn]));
	}

	static function testNoElimUnguardedIndex():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var idx = b.argument("idx", I32);
		b.returnValue(b.arrayGet(arr, idx, I32));

		var fn = runPass(b.finish("unguarded", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 1 && c.unchecked == 0, 'unguarded index MUST NOT eliminate: got $c');
		verifyAndRun(fn, [], makeDriver("unguarded", [0]), 10, "unguarded");
	}

	static function testNoElimStepGreaterThanOne():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var two = b.constInt(2);
		var len = b.arraySize(arr);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, len), bodyBlock, exit);

		b.select(bodyBlock);
		var elem = b.arrayGet(arr, i, I32);
		var nextSum = b.add(sum, elem);
		var nextI = b.add(i, two);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("step_two", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 1 && c.unchecked == 0, 'step > 1 MUST NOT eliminate (overflow risk): got $c');
		verifyAndRun(fn, [], makeDriver("step_two", []), 40, "step_two");
	}

	static function testNoElimCallBetweenGuardAndAccess():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var idx = b.argument("idx", I32);
		var inBounds = b.createBlock();
		var outOfBounds = b.createBlock();

		var len = b.arraySize(arr);
		b.branch(unsignedLess(b, idx, len), inBounds, outOfBounds);

		b.select(inBounds);
		b.call("opaque", [arr], I32);
		b.returnValue(b.arrayGet(arr, idx, I32));

		b.select(outOfBounds);
		b.returnValue(b.constInt(-1));

		var fn = runPass(b.finish("guard_then_call", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 1 && c.unchecked == 0, 'call between guard and access MUST NOT eliminate: got $c');
		verifyAndRun(fn, [makeHelperOpaque()], makeDriver("guard_then_call", [1]), 20, "guard_then_call");
	}

	static function testNoElimConstOutOfBoundsOnAlloc():Void {
		var b = new IrBuilder();
		var arr = b.call("__array_alloc_i32", [b.constInt(2)], Array(I32));
		b.returnValue(b.arrayGet(arr, b.constInt(2), I32));

		var fn = runPass(b.finish("const_oob_alloc", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 1 && c.unchecked == 0, 'const OOB on alloc MUST NOT eliminate: got $c');
		IrVerifier.verify(makeProgram([fn]));
	}

	static function testNoElimBottomTestedSelfLoop():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var entry = b.currentBlock();
		var loopBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		var len = b.arraySize(arr);
		b.jump(loopBlock);

		b.select(loopBlock);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var elem = b.arrayGet(arr, i, I32);
		var nextI = b.add(i, one);
		b.branch(b.less(i, len), loopBlock, exit);

		iInputs.push({block: loopBlock.id, value: nextI});

		b.select(exit);
		b.returnValue(elem);

		var fn = runPass(b.finish("bottom_tested", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 1 && c.unchecked == 0, 'bottom-tested self loop MUST NOT eliminate: got $c');
		IrVerifier.verify(makeProgram([fn]));
	}

	static function testNoElimOnlyUpperBound():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var idx = b.argument("idx", I32);
		var yes = b.createBlock();
		var no = b.createBlock();

		b.branch(b.less(idx, b.arraySize(arr)), yes, no);

		b.select(yes);
		b.returnValue(b.arrayGet(arr, idx, I32));

		b.select(no);
		b.returnValue(b.constInt(-1));

		var fn = runPass(b.finish("only_upper", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 1 && c.unchecked == 0, 'only upper bound (missing idx >= 0) MUST NOT eliminate: got $c');
		IrVerifier.verify(makeProgram([fn]));
	}

	static function testDescendingLoopPostDecrement():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		var start = b.sub(b.arraySize(arr), one);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: start}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.lessEqual(zero, i), bodyBlock, exit);

		b.select(bodyBlock);
		var elem = b.arrayGet(arr, i, I32);
		var nextSum = b.add(sum, elem);
		var nextI = b.sub(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("desc_post", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 0 && c.unchecked == 1, 'descending post-dec loop: expected 0/1, got $c');
		verifyAndRun(fn, [], makeDriver("desc_post", []), 100, "desc_post");
	}

	static function testNoElimDescendingOffByOne():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		var start = b.arraySize(arr); // off-by-one: arr[arr.length]
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: start}];
		var i = b.phi(I32, iInputs);
		b.branch(b.lessEqual(zero, i), bodyBlock, exit);

		b.select(bodyBlock);
		var _elem = b.arrayGet(arr, i, I32);
		var nextI = b.sub(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});

		b.select(exit);
		b.returnValue(zero);

		var fn = runPass(b.finish("desc_off_by_one", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 1 && c.unchecked == 0, 'descending off-by-one MUST NOT eliminate: got $c');
		IrVerifier.verify(makeProgram([fn]));
	}

	static function testOffsetIndexPlusOne():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		var limit = b.sub(b.arraySize(arr), one);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		var sum = b.phi(I32, sumInputs);
		b.branch(b.less(i, limit), bodyBlock, exit);

		b.select(bodyBlock);
		var nextI = b.add(i, one);
		var elem = b.arrayGet(arr, nextI, I32);
		var nextSum = b.add(sum, elem);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});
		sumInputs.push({block: bodyBlock.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("offset_plus_one", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 0 && c.unchecked == 1, 'offset i+1 in 0..len-1: expected 0/1, got $c');
		verifyAndRun(fn, [], makeDriver("offset_plus_one", []), 90, "offset_plus_one");
	}

	static function testNoElimOffsetPlusOneFullLength():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		var len = b.arraySize(arr);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		b.branch(b.less(i, len), bodyBlock, exit);

		b.select(bodyBlock);
		var nextI = b.add(i, one);
		var _elem = b.arrayGet(arr, nextI, I32);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});

		b.select(exit);
		b.returnValue(zero);

		var fn = runPass(b.finish("offset_oob", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 1 && c.unchecked == 0, 'offset i+1 in 0..len MUST NOT eliminate: got $c');
		IrVerifier.verify(makeProgram([fn]));
	}

	static function testNoElimObjectEqualInsideLoop():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var objA = b.argument("a", Obj(SymbolTable.intern("Foo")));
		var objB = b.argument("b", Obj(SymbolTable.intern("Foo")));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0);
		var one = b.constInt(1);
		var len = b.arraySize(arr);
		b.jump(header);

		b.select(header);
		var iInputs:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iInputs);
		b.branch(b.less(i, len), bodyBlock, exit);

		b.select(bodyBlock);
		// Obj == Obj may invoke user __compare which could shrink arr!
		var _eq = b.equal(objA, objB);
		var _elem = b.arrayGet(arr, i, I32);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: bodyBlock.id, value: nextI});

		b.select(exit);
		b.returnValue(zero);

		var fn = runPass(b.finish("obj_eq_loop", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 1 && c.unchecked == 0, 'Obj == Obj in loop MUST NOT eliminate: got $c');
		IrVerifier.verify(makeProgram([fn]));
	}

	public static function main():Void {
		testCountedLoopPostIncrement();
		testCountedLoopPreIncrement();
		testCountedLoopGuardedLimit();
		testCountedLoopLengthMinusOne();
		testDominatedExplicitGuard();
		testDominatedUnsignedGuard();
		testConstIndexOnAlloc();
		testConstIndexOnGuardedLength();
		testSameBlockRedundantAccess();
		testDescendingLoopPostDecrement();
		testOffsetIndexPlusOne();
		testNoElimCallInsideLoop();
		testNoElimPopInsideLoop();
		testNoElimResizeInsideLoop();
		testNoElimNegativeStart();
		testNoElimOffByOneLessEqual();
		testNoElimUnguardedIndex();
		testNoElimStepGreaterThanOne();
		testNoElimCallBetweenGuardAndAccess();
		testNoElimConstOutOfBoundsOnAlloc();
		testNoElimBottomTestedSelfLoop();
		testNoElimOnlyUpperBound();
		testNoElimDescendingOffByOne();
		testNoElimOffsetPlusOneFullLength();
		testNoElimObjectEqualInsideLoop();
		Sys.println("IR_BCE_TESTS_OK");
	}
}
