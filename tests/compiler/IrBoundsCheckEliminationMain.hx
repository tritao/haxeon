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
			},
			{
				name: "__array_index_of_i32",
				library: "haxeon_runtime",
				symbol: "__array_index_of_i32",
				arguments: [Array(I32), I32],
				result: I32
			},
			{
				name: "__array_index_of_any",
				library: "haxeon_runtime",
				symbol: "__array_index_of_any",
				arguments: [Array(I32), Dyn],
				result: I32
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

	static function testDominatingAccessAcrossBlocks():Void {
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var idx = b.argument("idx", I32);
		var writeBlock = b.createBlock();
		var done = b.createBlock();

		var first = b.arrayGet(arr, idx, I32);
		b.branch(b.less(first, b.constInt(100)), writeBlock, done);

		b.select(writeBlock);
		b.arraySet(arr, idx, b.add(first, b.constInt(1)));
		b.jump(done);

		b.select(done);
		b.returnValue(b.arrayGet(arr, idx, I32));

		var fn = runPass(b.finish("dom_cross_block", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 1 && c.unchecked == 2, 'dominating access across blocks: expected 1/2, got $c');
		verifyAndRun(fn, [], makeDriver("dom_cross_block", [1]), 21, "dom_cross_block");
	}

	static function testNoElimDominatingAccessWithDiamondPop():Void {
		// B0 dominates B3, but side branch B1 calls __array_pop_i32! MUST NOT eliminate B3's check.
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var idx = b.argument("idx", I32);
		var shrink = b.createBlock();
		var keep = b.createBlock();
		var merge = b.createBlock();

		var first = b.arrayGet(arr, idx, I32);
		b.branch(b.less(first, b.constInt(15)), shrink, keep);

		b.select(shrink);
		b.call("__array_pop_i32", [arr], I32);
		b.jump(merge);

		b.select(keep);
		b.jump(merge);

		b.select(merge);
		b.returnValue(b.arrayGet(arr, idx, I32));

		var fn = runPass(b.finish("dom_diamond_pop", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 2 && c.unchecked == 0,
			'diamond pop between dominating access and merge MUST NOT eliminate: got $c');
		IrVerifier.verify(makeProgram([fn]));
	}

	static function testBitAndMaskBoundedAndPhiLoop():Void {
		// Power-of-2 table probing: arr.length != 0, mask = arr.length - 1, slot = phi(h & mask, (slot + 1) & mask).
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var hash = b.argument("hash", I32);
		var pre = b.createBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var step = b.createBlock();
		var exit = b.createBlock();
		var empty = b.createBlock();

		var len = b.arraySize(arr);
		var zero = b.constInt(0);
		var one = b.constInt(1);
		b.branch(b.equal(len, zero), empty, pre);

		b.select(empty);
		b.returnValue(b.constInt(-1));

		b.select(pre);
		var mask = b.sub(len, one);
		var initSlot = b.bitAnd(hash, mask);
		b.jump(header);

		b.select(header);
		var slotInputs:Array<IrPhiInput> = [{block: pre.id, value: initSlot}];
		var slot = b.phi(I32, slotInputs);
		b.jump(bodyBlock);

		b.select(bodyBlock);
		var val = b.arrayGet(arr, slot, I32);
		b.branch(b.equal(val, b.constInt(30)), exit, step);

		b.select(step);
		var nextSlot = b.bitAnd(b.add(slot, one), mask);
		b.jump(header);
		slotInputs.push({block: step.id, value: nextSlot});

		b.select(exit);
		b.arraySet(arr, slot, b.constInt(99));
		b.returnValue(slot);

		var fn = runPass(b.finish("mask_probe", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 0 && c.unchecked == 2,
			'bitmask probing loop + dominating exit write: expected 0/2, got $c');
		verifyAndRun(fn, [], makeDriver("mask_probe", [-7]), 2, "mask_probe");
	}

	static function testNoElimBitAndMaskZeroLength():Void {
		// Without proving arr.length >= 1, `arr.length - 1` can be -1 (`hash & -1 == hash`, OOB/negative)!
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var hash = b.argument("hash", I32);
		var mask = b.sub(b.arraySize(arr), b.constInt(1));
		var slot = b.bitAnd(hash, mask);
		b.returnValue(b.arrayGet(arr, slot, I32));

		var fn = runPass(b.finish("mask_unchecked_len", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 1 && c.unchecked == 0, 'unproven arr.length >= 1 mask MUST NOT eliminate: got $c');
		IrVerifier.verify(makeProgram([fn]));
	}

	static function testMultiBackEdgeAndStepWithMargin():Void {
		// 1. Multi-back-edge loop (one back-edge keeps `i`, another increments `i + 1`).
		var b = new IrBuilder();
		var arr = b.argument("arr", Array(I32));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var stay = b.createBlock();
		var advance = b.createBlock();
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
		var elem = b.arrayGet(arr, i, I32);
		var nextSum = b.add(sum, elem);
		b.branch(b.less(nextSum, zero), stay, advance);

		b.select(stay);
		b.jump(header);

		b.select(advance);
		var nextI = b.add(i, one);
		b.jump(header);

		iInputs.push({block: stay.id, value: i});
		iInputs.push({block: advance.id, value: nextI});
		sumInputs.push({block: stay.id, value: nextSum});
		sumInputs.push({block: advance.id, value: nextSum});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("multi_back_edge", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 0 && c.unchecked == 1, 'multi back-edge loop: expected 0/1, got $c');
		verifyAndRun(fn, [], makeDriver("multi_back_edge", []), 100, "multi_back_edge");

		// 2. Step 2 with explicit margin `i < arr.length - 1` (overflow-free: i <= INT32_MAX - 2 -> i + 2 <= INT32_MAX).
		var b2 = new IrBuilder();
		var arr2 = b2.argument("arr", Array(I32));
		var e2 = b2.currentBlock(), h2 = b2.createBlock(), bd2 = b2.createBlock(), ex2 = b2.createBlock();
		var z2 = b2.constInt(0), o2 = b2.constInt(1), t2 = b2.constInt(2);
		var lim2 = b2.sub(b2.arraySize(arr2), o2);
		b2.jump(h2);

		b2.select(h2);
		var i2In:Array<IrPhiInput> = [{block: e2.id, value: z2}];
		var s2In:Array<IrPhiInput> = [{block: e2.id, value: z2}];
		var i2 = b2.phi(I32, i2In), s2 = b2.phi(I32, s2In);
		b2.branch(b2.less(i2, lim2), bd2, ex2);

		b2.select(bd2);
		var v0 = b2.arrayGet(arr2, i2, I32);
		var v1 = b2.arrayGet(arr2, b2.add(i2, o2), I32);
		var ns2 = b2.add(s2, b2.add(v0, v1));
		var ni2 = b2.add(i2, t2);
		b2.jump(h2);
		i2In.push({block: bd2.id, value: ni2});
		s2In.push({block: bd2.id, value: ns2});

		b2.select(ex2);
		b2.returnValue(s2);

		var fn2 = runPass(b2.finish("step_two_margin", I32, Ordinary));
		var c2 = countChecks(fn2);
		expect(c2.checked == 0 && c2.unchecked == 2, 'step 2 with len-1 margin: expected 0/2, got $c2');
		verifyAndRun(fn2, [], makeDriver("step_two_margin", []), 100, "step_two_margin");

		// 3. Step 4 with insufficient margin `len - 2` (4 - 1 = 3 > 2, overflow risk -> MUST NOT eliminate!).
		var b3 = new IrBuilder();
		var arr3 = b3.argument("arr", Array(I32));
		var e3 = b3.currentBlock(), h3 = b3.createBlock(), bd3 = b3.createBlock(), ex3 = b3.createBlock();
		var z3 = b3.constInt(0), two3 = b3.constInt(2), four3 = b3.constInt(4);
		var lim3 = b3.sub(b3.arraySize(arr3), two3);
		b3.jump(h3);
		b3.select(h3);
		var i3In:Array<IrPhiInput> = [{block: e3.id, value: z3}];
		var i3 = b3.phi(I32, i3In);
		b3.branch(b3.less(i3, lim3), bd3, ex3);
		b3.select(bd3);
		b3.arrayGet(arr3, i3, I32);
		i3In.push({block: bd3.id, value: b3.add(i3, four3)});
		b3.jump(h3);
		b3.select(ex3);
		b3.returnValue(z3);
		var fn3 = runPass(b3.finish("step_four_short_margin", I32, Ordinary));
		var c3 = countChecks(fn3);
		expect(c3.checked == 1 && c3.unchecked == 0, 'step 4 with len-2 margin MUST NOT eliminate: got $c3');
		IrVerifier.verify(makeProgram([fn3]));
	}

	static function testGuardedSecondArrayAndNonShrinkingCalls():Void {
		// 1. Inside `for (i in 0...a.length)`, `if (i < b.length) b[i]` proves `i >= 0` from outer loop + upper guard.
		var b = new IrBuilder();
		var a = b.argument("a", Array(I32));
		var arrB = b.argument("b", Array(I32));
		var entry = b.currentBlock();
		var header = b.createBlock();
		var bodyBlock = b.createBlock();
		var thenBlock = b.createBlock();
		var latch = b.createBlock();
		var exit = b.createBlock();

		var zero = b.constInt(0), one = b.constInt(1);
		var lenA = b.arraySize(a), lenB = b.arraySize(arrB);
		b.jump(header);

		b.select(header);
		var iIn:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var sumIn:Array<IrPhiInput> = [{block: entry.id, value: zero}];
		var i = b.phi(I32, iIn), sum = b.phi(I32, sumIn);
		b.branch(b.less(i, lenA), bodyBlock, exit);

		b.select(bodyBlock);
		b.call("__array_index_of_i32", [a, one], I32); // non-shrinking runtime call
		b.branch(b.less(i, lenB), thenBlock, latch);

		b.select(thenBlock);
		var bv = b.arrayGet(arrB, i, I32);
		var added = b.add(sum, bv);
		b.jump(latch);

		b.select(latch);
		var merged = b.phi(I32, [{block: bodyBlock.id, value: sum}, {block: thenBlock.id, value: added}]);
		var nextI = b.add(i, one);
		b.jump(header);
		iIn.push({block: latch.id, value: nextI});
		sumIn.push({block: latch.id, value: merged});

		b.select(exit);
		b.returnValue(sum);

		var fn = runPass(b.finish("guarded_second_arr", I32, Ordinary));
		var c = countChecks(fn);
		expect(c.checked == 0 && c.unchecked == 1,
			'guarded second array in loop with index_of_i32: expected 0/1, got $c');
		IrVerifier.verify(makeProgram([fn]));

		// 2. `__array_index_of_any` MUST remain conservatively blocking!
		var b2 = new IrBuilder();
		var arr2 = b2.argument("arr", Array(I32));
		var e2 = b2.currentBlock(), h2 = b2.createBlock(), bd2 = b2.createBlock(), ex2 = b2.createBlock();
		var z2 = b2.constInt(0), o2 = b2.constInt(1), l2 = b2.arraySize(arr2);
		b2.jump(h2);
		b2.select(h2);
		var i2In:Array<IrPhiInput> = [{block: e2.id, value: z2}];
		var i2 = b2.phi(I32, i2In);
		b2.branch(b2.less(i2, l2), bd2, ex2);
		b2.select(bd2);
		b2.call("__array_index_of_any", [arr2, b2.constNull(Dyn)], I32);
		b2.arrayGet(arr2, i2, I32);
		i2In.push({block: bd2.id, value: b2.add(i2, o2)});
		b2.jump(h2);
		b2.select(ex2);
		b2.returnValue(z2);
		var fn2 = runPass(b2.finish("index_of_any_blocks", I32, Ordinary));
		var c2 = countChecks(fn2);
		expect(c2.checked == 1 && c2.unchecked == 0, '__array_index_of_any MUST block BCE: got $c2');
		IrVerifier.verify(makeProgram([fn2]));
	}

	/**
	 * `for (i in 0...limit) for (j in i + 1...n) sum += a[j]`, with `n` the array's length: the inner counter starts one past the outer.
	 * When the outer limit is no array's length, `i + 1` is not known to be no overflow, and the check stays.
	 */
	static function testInnerLoopFromNextIndex():Void {
		for (bounded in [true, false]) {
			var b = new IrBuilder();
			var arr = b.argument("arr", Array(I32)), given = b.argument("limit", I32);
			var entry = b.currentBlock(),
				outer = b.createBlock(),
				enter = b.createBlock(),
				inner = b.createBlock(),
				access = b.createBlock(),
				next = b.createBlock(),
				exit = b.createBlock();
			var one = b.constInt(1), from = b.constInt(-1), zero = b.constInt(0), size = b.arraySize(arr);
			b.jump(outer);
			b.select(outer);
			var outerInputs:Array<IrPhiInput> = [{block: entry.id, value: from}],
				totals:Array<IrPhiInput> = [{block: entry.id, value: zero}];
			var before = b.phi(I32, outerInputs), total = b.phi(I32, totals), i = b.add(before, one);
			b.branch(b.less(i, bounded ? size : given), enter, exit);
			b.select(enter);
			b.jump(inner);
			b.select(inner);
			var innerInputs:Array<IrPhiInput> = [{block: enter.id, value: i}],
				sums:Array<IrPhiInput> = [{block: enter.id, value: total}];
			var last = b.phi(I32, innerInputs), sum = b.phi(I32, sums), j = b.add(last, one);
			b.branch(b.less(j, size), access, next);
			b.select(access);
			var added = b.add(sum, b.arrayGet(arr, j, I32));
			innerInputs.push({block: access.id, value: j});
			sums.push({block: access.id, value: added});
			b.jump(inner);
			b.select(next);
			outerInputs.push({block: next.id, value: i});
			totals.push({block: next.id, value: sum});
			b.jump(outer);
			b.select(exit);
			b.returnValue(total);
			var fn = IrBoundsCheckElimination.rewriteBody(b.finish("pairs", I32, Ordinary), new IrPassScratch());
			var checks = countChecks(fn);
			expect(bounded ? checks.unchecked == 1 && checks.checked == 0 : checks.checked == 1,
				'inner loop from i + 1 (bounded=$bounded): ${checks.checked} checked, ${checks.unchecked} unchecked');
			var driver = new IrBuilder(), values = driver.call("__array_alloc_i32", [driver.constInt(3)], Array(I32));
			for (index in 0...3)
				driver.arraySet(values, driver.constInt(index), driver.constInt(index + 1));
			driver.returnValue(driver.call("pairs", [values, driver.constInt(3)], I32));
			var program = makeProgram([driver.finish("main", I32, Ordinary), fn]);
			IrVerifier.verify(program);
			var got:Dynamic = new IrInterpreter(program).run("main", []);
			expect(got == 8, 'inner loop from i + 1: gave $got');
		}
	}

	public static function main():Void {
		testInnerLoopFromNextIndex();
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
		testDominatingAccessAcrossBlocks();
		testNoElimDominatingAccessWithDiamondPop();
		testBitAndMaskBoundedAndPhiLoop();
		testNoElimBitAndMaskZeroLength();
		testMultiBackEdgeAndStepWithMargin();
		testGuardedSecondArrayAndNonShrinkingCalls();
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
